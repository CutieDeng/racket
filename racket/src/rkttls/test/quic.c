// quic: QUIC mode (RFC 9001, INTERFACE-REQUIREMENTS R10). Two rkttls endpoints in QUIC mode exchange
// handshake bytes per encryption level through the event queue, as a QUIC stack would carry them in
// CRYPTO frames; there are no records. Checked: both sides finish, the secrets each side installs for
// reading equal the ones the other installs for writing at every level, transport parameters arrive
// both ways, the ClientHello has an empty legacy_session_id, quic_transport_parameters and no
// record_size_limit, resumption works over QUIC and tickets do not cross between QUIC and TLS over
// TCP, and the failures RFC 9001 asks for: handshake data at the wrong level, no transport parameters,
// a legacy_session_id, no ALPN in common, a TLS KeyUpdate, quic_transport_parameters outside QUIC.
// 0-RTT: accepted (equal level-1 secrets, the session data comes back with the ticket), rejected when the
// server has it off, when the early-data context changed, and for a replayed ClientHello; a QUIC ticket
// whose max_early_data_size is not 0xffffffff is an error.
// The limits of rkttls_ctx_set_handshake_limit and rkttls_ctx_set_early_data_replay, and what a ClientHello2
// may change (RFC 8446 4.1.2), for a server that receives one and for our own client.
// usage: quic server.crt server.key ca.crt
#include "rkttls.h"
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static int cases, failures;
static void result(const char *name, const char *why, const char *detail) {
    cases++;
    if (why) { failures++; printf("FAIL %s: %s\n", name, why); }
    else printf("ok   %s%s%s%s\n", name, detail ? " (" : "", detail ? detail : "", detail ? ")" : "");
}

// ---- one QUIC endpoint as seen by the test: what the event queue handed out
typedef struct {
    rkttls *t;
    uint8_t rsec[4][48], wsec[4][48]; size_t rlen[4], wlen[4]; int suite;
    uint8_t *out[4]; size_t outn[4];          // handshake bytes to send, per level (not yet delivered)
    uint8_t *ch; size_t chn;                  // client: the first level-0 bytes (the ClientHello)
    uint8_t ptp[1024]; size_t ptp_len; int ptp_events, done_events, bad_events;
    uint8_t edata[1024]; size_t edata_len; int early_offers, early_accepted, early_rejected;
    int keep_session_data;
} side;

static void side_init(side *s, rkttls *t) { memset(s, 0, sizeof *s); s->t = t; }
static void side_free(side *s) { rkttls_free(s->t); for (int i = 0; i < 4; i++) free(s->out[i]); free(s->ch); }
static void drain(side *s) {
    rkttls_quic_event ev;
    while (rkttls_quic_next_event(s->t, &ev)) {
        int l = ev.level;
        if (l < 0 || l > 3) { s->bad_events++; continue; }
        switch (ev.kind) {
        case RKTTLS_QEV_SET_READ_SECRET: memcpy(s->rsec[l], ev.data, ev.len); s->rlen[l] = ev.len; s->suite = ev.suite; break;
        case RKTTLS_QEV_SET_WRITE_SECRET: memcpy(s->wsec[l], ev.data, ev.len); s->wlen[l] = ev.len; s->suite = ev.suite; break;
        case RKTTLS_QEV_WRITE_DATA:
            if (l == 0 && !s->ch) { s->ch = malloc(ev.len); memcpy(s->ch, ev.data, ev.len); s->chn = ev.len; }
            s->out[l] = realloc(s->out[l], s->outn[l] + ev.len); memcpy(s->out[l] + s->outn[l], ev.data, ev.len); s->outn[l] += ev.len; break;
        case RKTTLS_QEV_PEER_TRANSPORT_PARAMS: if (ev.len <= sizeof s->ptp) { memcpy(s->ptp, ev.data, ev.len); s->ptp_len = ev.len; } s->ptp_events++;
            if (s->keep_session_data) rkttls_quic_set_session_data(s->t, ev.data, ev.len); break;
        case RKTTLS_QEV_HANDSHAKE_DONE: s->done_events++; break;
        case RKTTLS_QEV_EARLY_DATA: if (ev.len <= sizeof s->edata) { memcpy(s->edata, ev.data, ev.len); s->edata_len = ev.len; } s->early_offers++; break;
        case RKTTLS_QEV_EARLY_DATA_ACCEPTED: s->early_accepted++; break;
        case RKTTLS_QEV_EARLY_DATA_REJECTED: s->early_rejected++; break;
        default: s->bad_events++;
        }
    }
}
// deliver what `from` queued to `to`, level by level (Initial before Handshake before 1-RTT, as packets
// of a level are only readable once its keys are installed); chunk = bytes per rkttls_quic_input call
static int deliver(side *from, side *to, size_t chunk) {
    int moved = 0;
    for (int l = 0; l < 4; l++) {
        size_t off = 0;
        while (off < from->outn[l]) {
            size_t k = from->outn[l] - off; if (k > chunk) k = chunk;
            if (rkttls_quic_input(to->t, l, from->out[l] + off, k) != RKTTLS_OK) { from->outn[l] = 0; return -1; }
            off += k; moved = 1;
        }
        from->outn[l] = 0;
        drain(to);
    }
    return moved;
}
// run the handshake to the end: 1 both done, 0 stuck, -1 an endpoint failed
static int pump(side *c, side *s, size_t chunk) {
    drain(c); drain(s);
    for (int round = 0; round < 32; round++) {
        int a = deliver(c, s, chunk); if (a < 0) return -1;
        int b = deliver(s, c, chunk); if (b < 0) return -1;
        if (!a && !b) return c->done_events && s->done_events;
    }
    return 0;
}

static const uint8_t CTP[] = { 0x01, 0x04, 0x80, 0x00, 0x75, 0x30, 0x04, 0x04, 0x80, 0x10, 0x00, 0x00 };   // client: idle timeout, max_data
static const uint8_t STP[] = { 0x01, 0x04, 0x80, 0x00, 0xea, 0x60, 0x03, 0x02, 0x45, 0xc0 };               // server: idle timeout, max_udp_payload_size
static rkttls_ctx *sctx, *cctx;
static int new_pair(side *c, side *s, rkttls_ctx *cc, rkttls_ctx *sc) {
    rkttls *ct = rkttls_new_quic(cc, "localhost"), *st = rkttls_new_quic(sc, NULL);
    if (!ct || !st) { rkttls_free(ct); rkttls_free(st); return 0; }
    side_init(c, ct); side_init(s, st);
    if (rkttls_quic_set_transport_params(ct, CTP, sizeof CTP) != RKTTLS_OK || rkttls_quic_set_transport_params(st, STP, sizeof STP) != RKTTLS_OK) return 0;
    return rkttls_quic_start(ct) == RKTTLS_OK && rkttls_quic_start(st) == RKTTLS_OK;
}

// ---- ClientHello surgery: c[0..n) is one ClientHello handshake message
static unsigned rd16(const uint8_t *p) { return (unsigned)p[0] << 8 | p[1]; }
static size_t ext_start(const uint8_t *c, size_t n) {   // offset of the 2-byte extensions length
    size_t i = 4 + 2 + 32; i += 1 + c[i]; i += 2 + rd16(c + i); i += 1 + c[i]; return i < n ? i : 0;
}
static const uint8_t *find_ext(const uint8_t *c, size_t n, unsigned type, size_t *len) {
    size_t e = ext_start(c, n); if (!e) return NULL;
    size_t i = e + 2, end = e + 2 + rd16(c + e);
    while (i + 4 <= end) { unsigned et = rd16(c + i), l = rd16(c + i + 2); if (et == type) { *len = l; return c + i + 4; } i += 4 + l; }
    return NULL;
}
static void fix_lengths(uint8_t *c, size_t n, size_t e) {   // 24-bit message length and extensions length
    size_t bl = n - 4; c[1] = (uint8_t)(bl >> 16); c[2] = (uint8_t)(bl >> 8); c[3] = (uint8_t)bl;
    size_t el = n - e - 2; c[e] = (uint8_t)(el >> 8); c[e + 1] = (uint8_t)el;
}
static uint8_t *without_ext(const uint8_t *c, size_t n, unsigned type, size_t *out_n) {
    size_t len; const uint8_t *x = find_ext(c, n, type, &len); if (!x) return NULL;
    size_t at = (size_t)(x - 4 - c), cut = 4 + len; uint8_t *o = malloc(n);
    memcpy(o, c, at); memcpy(o + at, c + at + cut, n - at - cut); *out_n = n - cut;
    fix_lengths(o, *out_n, ext_start(o, *out_n)); return o;
}
static uint8_t *with_session_id(const uint8_t *c, size_t n, size_t *out_n) {   // c has an empty legacy_session_id
    size_t at = 4 + 2 + 32; uint8_t *o = malloc(n + 32);
    memcpy(o, c, at); o[at] = 32; memset(o + at + 1, 0xab, 32); memcpy(o + at + 33, c + at + 1, n - at - 1); *out_n = n + 32;
    fix_lengths(o, *out_n, ext_start(o, *out_n)); return o;
}

// a server endpoint that gets crafted ClientHello bytes: returns the alert it would send, or -1 if it went on
static int server_alert_for(const uint8_t *ch, size_t n, rkttls_ctx *sc) {
    rkttls *st = rkttls_new_quic(sc, NULL); if (!st) return -2;
    rkttls_quic_set_transport_params(st, STP, sizeof STP);
    int r = rkttls_quic_input(st, RKTTLS_LEVEL_INITIAL, ch, n);
    int a = r == RKTTLS_ERROR ? rkttls_alert_sent(st) : -1; rkttls_free(st); return a;
}

static void handshake_case(const char *name, size_t chunk) {
    side c, s; char why[200] = "", detail[200] = "";
    if (!new_pair(&c, &s, cctx, sctx)) { result(name, "setup failed", NULL); return; }
    int r = pump(&c, &s, chunk);
    if (r != 1) snprintf(why, sizeof why, "handshake %s: client %s / server %s", r < 0 ? "failed" : "stuck", rkttls_error_string(c.t), rkttls_error_string(s.t));
    else if (c.done_events != 1 || s.done_events != 1) snprintf(why, sizeof why, "HANDSHAKE_DONE events %d / %d", c.done_events, s.done_events);
    else if (c.bad_events || s.bad_events) snprintf(why, sizeof why, "events with a bad kind or level");
    else {
        for (int l = 2; l <= 3 && !why[0]; l++) {
            if (!c.wlen[l] || c.wlen[l] != s.rlen[l] || memcmp(c.wsec[l], s.rsec[l], c.wlen[l])) snprintf(why, sizeof why, "level %d: client write secret != server read secret", l);
            else if (!s.wlen[l] || s.wlen[l] != c.rlen[l] || memcmp(s.wsec[l], c.rsec[l], s.wlen[l])) snprintf(why, sizeof why, "level %d: server write secret != client read secret", l);
        }
        if (why[0]) {}
        else if (c.rlen[0] || c.wlen[0] || c.rlen[1] || c.wlen[1]) snprintf(why, sizeof why, "secrets for the Initial or 0-RTT level (QUIC derives Initial keys itself)");
        else if (c.ptp_events != 1 || s.ptp_events != 1) snprintf(why, sizeof why, "transport parameter events %d / %d", c.ptp_events, s.ptp_events);
        else if (c.ptp_len != sizeof STP || memcmp(c.ptp, STP, sizeof STP)) snprintf(why, sizeof why, "client got other transport parameters than the server set");
        else if (s.ptp_len != sizeof CTP || memcmp(s.ptp, CTP, sizeof CTP)) snprintf(why, sizeof why, "server got other transport parameters than the client set");
        else if (strcmp(rkttls_alpn_selected(c.t), "h3") || strcmp(rkttls_alpn_selected(s.t), "h3")) snprintf(why, sizeof why, "ALPN %s / %s", rkttls_alpn_selected(c.t), rkttls_alpn_selected(s.t));
        else if (c.suite != 0x1301 || c.wlen[3] != 32) snprintf(why, sizeof why, "suite %#x, secret length %zu", c.suite, c.wlen[3]);
        else snprintf(detail, sizeof detail, "%s, %s, secrets match at levels 2 and 3, transport parameters both ways", rkttls_cipher_name(c.t), rkttls_group_name(c.t));
    }
    result(name, why[0] ? why : NULL, detail);
    side_free(&c); side_free(&s);
}

static void client_hello_case(void) {
    const char *name = "ClientHello: empty legacy_session_id, quic_transport_parameters, ALPN, no record_size_limit";
    side c, s; char why[160] = "";
    if (!new_pair(&c, &s, cctx, sctx)) { result(name, "setup failed", NULL); return; }
    drain(&c); size_t len;
    const uint8_t *tp;
    if (!c.ch || c.ch[0] != 1) snprintf(why, sizeof why, "no ClientHello at the Initial level");
    else if (c.ch[4 + 2 + 32] != 0) snprintf(why, sizeof why, "legacy_session_id of %d bytes", c.ch[4 + 2 + 32]);
    else if (!(tp = find_ext(c.ch, c.chn, 0x39, &len)) || len != sizeof CTP || memcmp(tp, CTP, len)) snprintf(why, sizeof why, "quic_transport_parameters missing or different");
    else if (!find_ext(c.ch, c.chn, 16, &len)) snprintf(why, sizeof why, "no ALPN");
    else if (find_ext(c.ch, c.chn, 28, &len)) snprintf(why, sizeof why, "record_size_limit present");
    else if (c.outn[2] || c.outn[3]) snprintf(why, sizeof why, "data at other levels before the ServerHello");
    result(name, why[0] ? why : NULL, NULL);
    side_free(&c); side_free(&s);
}

static void resumption_case(void) {
    const char *name = "resumption: the second QUIC connection resumes with the ticket from the first";
    rkttls_ctx *cc = rkttls_ctx_new_client(NULL, 0, "h3");   // a fresh ticket cache
    side c, s; char why[200] = "";
    for (int k = 0; k < 2 && !why[0]; k++) {
        if (!new_pair(&c, &s, cc, sctx)) { snprintf(why, sizeof why, "setup failed"); break; }
        if (pump(&c, &s, 1 << 20) != 1) snprintf(why, sizeof why, "connection %d: %s / %s", k + 1, rkttls_error_string(c.t), rkttls_error_string(s.t));
        else if (rkttls_resumed(c.t) != k) snprintf(why, sizeof why, "connection %d: resumed = %d", k + 1, rkttls_resumed(c.t));
        side_free(&c); side_free(&s);
    }
    result(name, why[0] ? why : NULL, why[0] ? NULL : "the ticket travels at the application level");
    rkttls_ctx_free(cc);
}

// a TLS-over-TCP handshake (engine mode) between two contexts; returns 1 on success
static int tls_engine_handshake(rkttls_ctx *cc, rkttls_ctx *sc, int *resumed) {
    rkttls *c = rkttls_new_engine(cc, "localhost"), *s = rkttls_new_engine(sc, NULL); uint8_t buf[65536]; int ok = 0;
    for (int i = 0; i < 64; i++) {
        int rc = rkttls_handshake(c), rs = rkttls_handshake(s);
        long n; while ((n = rkttls_output(c, buf, sizeof buf)) > 0) rkttls_input(s, buf, (size_t)n);
        while ((n = rkttls_output(s, buf, sizeof buf)) > 0) rkttls_input(c, buf, (size_t)n);
        if (rc == RKTTLS_ERROR || rs == RKTTLS_ERROR) break;
        if (rc == RKTTLS_OK && rs == RKTTLS_OK) { ok = 1; break; }
    }
    if (ok) { uint8_t b[16]; rkttls_read(c, b, sizeof b); }   // take the server's NewSessionTicket
    *resumed = rkttls_resumed(c); rkttls_free(c); rkttls_free(s); return ok;
}
static void ticket_separation_case(void) {
    const char *name = "tickets do not cross between QUIC and TLS over TCP";
    rkttls_ctx *cc = rkttls_ctx_new_client(NULL, 0, "h3"); side c, s; char why[160] = ""; int resumed;
    if (!new_pair(&c, &s, cc, sctx) || pump(&c, &s, 1 << 20) != 1) snprintf(why, sizeof why, "QUIC handshake failed");
    side_free(&c); side_free(&s);
    if (!why[0]) { if (!tls_engine_handshake(cc, sctx, &resumed)) snprintf(why, sizeof why, "TLS handshake failed"); else if (resumed) snprintf(why, sizeof why, "TLS resumed with the QUIC ticket"); }
    if (!why[0]) { if (!tls_engine_handshake(cc, sctx, &resumed)) snprintf(why, sizeof why, "second TLS handshake failed"); else if (!resumed) snprintf(why, sizeof why, "TLS did not resume with its own ticket"); }
    if (!why[0]) {   // the client offers its QUIC ticket only on QUIC; the server would refuse a TLS ticket on QUIC anyway
        if (!new_pair(&c, &s, cc, sctx) || pump(&c, &s, 1 << 20) != 1) snprintf(why, sizeof why, "second QUIC handshake failed");
        else if (!rkttls_resumed(c.t)) snprintf(why, sizeof why, "QUIC did not resume with its own ticket");
        side_free(&c); side_free(&s);
    }
    result(name, why[0] ? why : NULL, NULL);
    rkttls_ctx_free(cc);
}

// ---- 0-RTT
static int early_pair(side *c, side *s, rkttls_ctx *cc, rkttls_ctx *sc, int c_early, int s_early, const char *ectx) {
    rkttls *ct = rkttls_new_quic(cc, "localhost"), *st = rkttls_new_quic(sc, NULL);
    if (!ct || !st) { rkttls_free(ct); rkttls_free(st); return 0; }
    side_init(c, ct); side_init(s, st); c->keep_session_data = 1;
    rkttls_quic_set_transport_params(ct, CTP, sizeof CTP); rkttls_quic_set_transport_params(st, STP, sizeof STP);
    if (rkttls_quic_set_early_data(ct, c_early) != RKTTLS_OK || rkttls_quic_set_early_data(st, s_early) != RKTTLS_OK) return 0;
    if (ectx && rkttls_quic_set_early_data_context(st, (const uint8_t *)ectx, strlen(ectx)) != RKTTLS_OK) return 0;
    return rkttls_quic_start(ct) == RKTTLS_OK;
}
// connection 1 takes a ticket; connection 2 tries 0-RTT; want_accept: the outcome expected
static void early_case(const char *name, int s2_early, const char *ectx1, const char *ectx2, int want_accept) {
    rkttls_ctx *cc = rkttls_ctx_new_client(NULL, 0, "h3"); side c, s; char why[200] = "", detail[120] = "";
    if (!early_pair(&c, &s, cc, sctx, 1, 1, ectx1) || pump(&c, &s, 1 << 20) != 1) snprintf(why, sizeof why, "first connection: %s / %s", rkttls_error_string(c.t), rkttls_error_string(s.t));
    else if (c.early_offers) snprintf(why, sizeof why, "0-RTT offered without a ticket");
    side_free(&c); side_free(&s);
    if (!why[0]) {
        if (!early_pair(&c, &s, cc, sctx, 1, s2_early, ectx2)) snprintf(why, sizeof why, "setup failed");
        else {
            drain(&c);
            if (c.early_offers != 1) snprintf(why, sizeof why, "client did not offer 0-RTT");
            else if (c.edata_len != sizeof STP || memcmp(c.edata, STP, sizeof STP)) snprintf(why, sizeof why, "EARLY_DATA did not return the server's transport parameters kept with the ticket");
            else if (c.wlen[1] != 32) snprintf(why, sizeof why, "no level-1 write secret (%zu bytes)", c.wlen[1]);
            else if (pump(&c, &s, 1 << 20) != 1) snprintf(why, sizeof why, "handshake: %s / %s", rkttls_error_string(c.t), rkttls_error_string(s.t));
            else if (!rkttls_resumed(c.t)) snprintf(why, sizeof why, "not resumed");
            else if (want_accept && (c.early_accepted != 1 || s.early_accepted != 1 || c.early_rejected || s.early_rejected)) snprintf(why, sizeof why, "accepted %d/%d rejected %d/%d, want accepted", c.early_accepted, s.early_accepted, c.early_rejected, s.early_rejected);
            else if (want_accept && (s.rlen[1] != 32 || memcmp(c.wsec[1], s.rsec[1], 32))) snprintf(why, sizeof why, "level 1: client write secret != server read secret");
            else if (!want_accept && (c.early_rejected != 1 || s.early_rejected != 1 || c.early_accepted || s.early_accepted || s.rlen[1])) snprintf(why, sizeof why, "accepted %d/%d rejected %d/%d, server level-1 secret %zu bytes, want rejected", c.early_accepted, s.early_accepted, c.early_rejected, s.early_rejected, s.rlen[1]);
            else snprintf(detail, sizeof detail, want_accept ? "level-1 secrets equal, resumed" : "rejected on both sides, resumed with 1-RTT");
        }
        side_free(&c); side_free(&s);
    }
    result(name, why[0] ? why : NULL, detail);
    rkttls_ctx_free(cc);
}
static void early_replay_case(void) {
    const char *name = "0-RTT: the same ClientHello replayed to the server -> 0-RTT rejected the second time";
    rkttls_ctx *cc = rkttls_ctx_new_client(NULL, 0, "h3"); side c, s; char why[200] = "";
    if (!early_pair(&c, &s, cc, sctx, 1, 1, NULL) || pump(&c, &s, 1 << 20) != 1) snprintf(why, sizeof why, "first connection failed");
    side_free(&c); side_free(&s);
    if (!why[0] && early_pair(&c, &s, cc, sctx, 1, 1, NULL)) {
        drain(&c); int outcome[2];
        for (int k = 0; k < 2; k++) {   // two servers get the very same ClientHello bytes
            rkttls *st = rkttls_new_quic(sctx, NULL); rkttls_quic_set_transport_params(st, STP, sizeof STP); rkttls_quic_set_early_data(st, 1);
            side sv; side_init(&sv, st);
            rkttls_quic_input(st, 0, c.ch, c.chn); drain(&sv);
            outcome[k] = sv.early_accepted ? 1 : sv.early_rejected ? 0 : -1; side_free(&sv);
        }
        if (outcome[0] != 1 || outcome[1] != 0) snprintf(why, sizeof why, "outcomes %d then %d, want accepted (1) then rejected (0)", outcome[0], outcome[1]);
    } else if (!why[0]) snprintf(why, sizeof why, "setup failed");
    side_free(&c); side_free(&s);
    result(name, why[0] ? why : NULL, NULL);
    rkttls_ctx_free(cc);
}
static void early_bad_ticket_case(void) {
    const char *name = "QUIC NewSessionTicket with max_early_data_size 0x4000 -> illegal_parameter";
    side c, s; char why[120] = "";
    if (!new_pair(&c, &s, cctx, sctx) || pump(&c, &s, 1 << 20) != 1) snprintf(why, sizeof why, "handshake failed");
    else {
        static const uint8_t nst[] = { 4, 0, 0, 25,  0, 0, 0x1c, 0x20,  0, 0, 0, 1,  0,  0, 4, 1, 2, 3, 4,
                                       0, 8, 0, 42, 0, 4, 0, 0, 0x40, 0 };
        int r = rkttls_quic_input(c.t, 3, nst, sizeof nst);
        if (r != RKTTLS_ERROR || rkttls_alert_sent(c.t) != 47) snprintf(why, sizeof why, "rc %d, alert %d", r, rkttls_alert_sent(c.t));
    }
    side_free(&c); side_free(&s);
    result(name, why[0] ? why : NULL, NULL);
}

static void expect_alert(const char *name, int got, int want) {
    char why[80] = ""; if (got != want) snprintf(why, sizeof why, "alert %d, want %d", got, want);
    result(name, why[0] ? why : NULL, NULL);
}

static void failure_cases(const char *cert, const char *key) {
    side c, s;
    // the ClientHello of a fresh client, for the server-side cases
    if (!new_pair(&c, &s, cctx, sctx)) { result("ClientHello for the server cases", "setup failed", NULL); return; }
    drain(&c); size_t n2; uint8_t *ch2;
    if ((ch2 = without_ext(c.ch, c.chn, 0x39, &n2))) { expect_alert("server: ClientHello without quic_transport_parameters -> missing_extension", server_alert_for(ch2, n2, sctx), 109); free(ch2); }
    if ((ch2 = with_session_id(c.ch, c.chn, &n2))) { expect_alert("server: ClientHello with a legacy_session_id -> illegal_parameter", server_alert_for(ch2, n2, sctx), 47); free(ch2); }
    expect_alert("server: unchanged ClientHello goes through", server_alert_for(c.ch, c.chn, sctx), -1);
    {   // RFC 9001 8.2: a TLS (non-QUIC) server that knows the extension refuses it
        rkttls *ts = rkttls_new_engine(sctx, NULL); uint8_t rec[5 + 4096]; size_t rn = c.chn;
        rec[0] = 22; rec[1] = 3; rec[2] = 1; rec[3] = (uint8_t)(rn >> 8); rec[4] = (uint8_t)rn; memcpy(rec + 5, c.ch, rn);
        rkttls_input(ts, rec, 5 + rn); int r = rkttls_handshake(ts);
        expect_alert("TLS over TCP server: quic_transport_parameters -> unsupported_extension", r == RKTTLS_ERROR ? rkttls_alert_sent(ts) : -1, 110);
        rkttls_free(ts);
    }
    side_free(&c); side_free(&s);

    // ALPN: no protocol in common fails even with alpn_lenient (RFC 9001 8.1)
    rkttls_ctx *sc2 = rkttls_ctx_new_server(cert, key, "hq-interop"); rkttls_ctx_set_alpn_lenient(sc2, 1);
    if (new_pair(&c, &s, cctx, sc2)) { pump(&c, &s, 1 << 20); expect_alert("no ALPN in common -> no_application_protocol (lenient server too)", rkttls_alert_sent(s.t), 120); }
    side_free(&c); side_free(&s); rkttls_ctx_free(sc2);

    // handshake data at the wrong level: the ServerHello flight delivered as Handshake-level data
    if (new_pair(&c, &s, cctx, sctx)) {
        drain(&c); rkttls_quic_input(s.t, 0, c.out[0], c.outn[0]); drain(&s);
        int r = rkttls_quic_input(c.t, 2, s.out[0], s.outn[0]);
        expect_alert("client: ServerHello at the Handshake level -> unexpected_message", r == RKTTLS_ERROR ? rkttls_alert_sent(c.t) : -1, 10);
    }
    side_free(&c); side_free(&s);

    // a TLS KeyUpdate after the handshake (RFC 9001 6)
    if (new_pair(&c, &s, cctx, sctx) && pump(&c, &s, 1 << 20) == 1) {
        uint8_t ku[5] = { 24, 0, 0, 1, 0 }; int r = rkttls_quic_input(c.t, 3, ku, 5);
        expect_alert("client: TLS KeyUpdate -> unexpected_message", r == RKTTLS_ERROR ? rkttls_alert_sent(c.t) : -1, 10);
    } else result("client: TLS KeyUpdate -> unexpected_message", "handshake failed", NULL);
    side_free(&c); side_free(&s);

    // API misuse
    {
        char why[160] = "";
        rkttls_ctx *noalpn = rkttls_ctx_new_client(NULL, 0, NULL);
        if (rkttls_new_quic(noalpn, "localhost")) snprintf(why, sizeof why, "rkttls_new_quic accepted a context without ALPN");
        rkttls_ctx_free(noalpn);
        rkttls *t = rkttls_new_quic(cctx, "localhost");
        if (!why[0] && rkttls_quic_start(t) != RKTTLS_ERROR) snprintf(why, sizeof why, "start without transport parameters");
        else if (!why[0] && rkttls_error_code(t) != RKTTLS_E_STATE) snprintf(why, sizeof why, "code %d after start without transport parameters", rkttls_error_code(t));
        rkttls_quic_set_transport_params(t, CTP, sizeof CTP);
        if (!why[0] && rkttls_quic_start(t) != RKTTLS_OK) snprintf(why, sizeof why, "start failed: %s", rkttls_error_string(t));
        if (!why[0] && rkttls_quic_set_transport_params(t, CTP, sizeof CTP) != RKTTLS_ERROR) snprintf(why, sizeof why, "transport parameters changed after they were sent");
        uint8_t b[8];
        if (!why[0] && (rkttls_handshake(t) != RKTTLS_ERROR || rkttls_read(t, b, 8) != RKTTLS_ERROR || rkttls_write(t, b, 8) != RKTTLS_ERROR || rkttls_input(t, b, 8) != RKTTLS_ERROR))
            snprintf(why, sizeof why, "a record-layer call was accepted on a QUIC connection");
        if (!why[0] && rkttls_error_code(t) != RKTTLS_E_STATE) snprintf(why, sizeof why, "code %d after a record-layer call", rkttls_error_code(t));
        rkttls_quic_event ev; int nev = 0; while (rkttls_quic_next_event(t, &ev)) nev++;
        if (!why[0] && nev != 1) snprintf(why, sizeof why, "%d events after the misuse, want the ClientHello only", nev);
        rkttls_free(t);
        result("API misuse: no ALPN, no transport parameters, record-layer calls -> RKTTLS_E_STATE, connection usable", why[0] ? why : NULL, NULL);
    }
}

// ---- handshake message limit
extern _Atomic int64_t rkttls_test_clock_ms;   // RKTTLS_TESTING: added to the clock of the 0-RTT checks
static int input_header(rkttls *t, size_t len) {   // the 4-byte header of a handshake message of len bytes: -1 taken, else the alert
    uint8_t h[4] = { 1, (uint8_t)(len >> 16), (uint8_t)(len >> 8), (uint8_t)len };
    return rkttls_quic_input(t, 0, h, 4) == RKTTLS_ERROR ? rkttls_alert_sent(t) : -1;
}
static int server_header_alert(rkttls_ctx *sc, size_t len) {
    rkttls *t = rkttls_new_quic(sc, NULL); rkttls_quic_set_transport_params(t, STP, sizeof STP);
    int a = input_header(t, len); rkttls_free(t); return a;
}
static int client_header_alert(rkttls_ctx *cc, size_t len) {
    rkttls *t = rkttls_new_quic(cc, "localhost"); rkttls_quic_set_transport_params(t, CTP, sizeof CTP); rkttls_quic_start(t);
    int a = input_header(t, len); rkttls_free(t); return a;
}
static void handshake_limit_cases(const char *cert, const char *key) {
    expect_alert("handshake limit: a server refuses a ClientHello of 65537 bytes at its header", server_header_alert(sctx, 65537), 50);
    expect_alert("handshake limit: a server waits for a ClientHello of 65536 bytes", server_header_alert(sctx, 65536), -1);
    expect_alert("handshake limit: a client refuses a message of 131073 bytes at its header", client_header_alert(cctx, 131073), 50);
    expect_alert("handshake limit: a client waits for a message of 131072 bytes", client_header_alert(cctx, 131072), -1);
    rkttls_ctx *sc = rkttls_ctx_new_server(cert, key, "h3"); char why[160] = "";
    if (rkttls_ctx_set_handshake_limit(sc, 0) != -1 || rkttls_ctx_set_handshake_limit(sc, (1u << 20) + 1) != -1) snprintf(why, sizeof why, "a limit out of range was taken");
    else if (rkttls_ctx_set_handshake_limit(sc, 200000) != 1) snprintf(why, sizeof why, "the limit was refused");
    else if (server_header_alert(sc, 200000) != -1 || server_header_alert(sc, 200001) != 50) snprintf(why, sizeof why, "the limit set is not the one applied");
    else if (rkttls_ctx_set_handshake_limit(sc, 1000) != -1 || rkttls_ctx_set_early_data_replay(sc, 1, 1) != -1) snprintf(why, sizeof why, "a limit was changed after the first connection");
    result("handshake limit: set per context, before the first connection", why[0] ? why : NULL, NULL);
    rkttls_ctx_free(sc);
}

// everything a client keeps before the server is authenticated goes into its transcript: a message is taken once
static void repeated_message_case(void) {
    static const uint8_t cr[] = { 13, 0, 0, 11, 0, 0, 8, 0, 13, 0, 4, 0, 2, 4, 3 };   // CertificateRequest: signature_algorithms { ecdsa_secp256r1_sha256 }
    const char *name = "client: a second CertificateRequest -> unexpected_message"; char why[160] = "";
    side c, s; rkttls_ctx *cc = rkttls_ctx_new_client(NULL, 0, "h3");
    if (!new_pair(&c, &s, cc, sctx)) { result(name, "setup failed", NULL); return; }
    drain(&c); deliver(&c, &s, 1 << 20);
    size_t ee = s.outn[2] < 4 ? 0 : 4 + ((size_t)s.out[2][1] << 16 | (size_t)s.out[2][2] << 8 | s.out[2][3]); int r;
    if (rkttls_quic_input(c.t, 0, s.out[0], s.outn[0]) != RKTTLS_OK) snprintf(why, sizeof why, "ServerHello: %s", rkttls_error_string(c.t));
    drain(&c);
    if (!why[0] && (!ee || rkttls_quic_input(c.t, 2, s.out[2], ee) != RKTTLS_OK)) snprintf(why, sizeof why, "EncryptedExtensions: %s", rkttls_error_string(c.t));
    if (!why[0] && rkttls_quic_input(c.t, 2, cr, sizeof cr) != RKTTLS_OK) snprintf(why, sizeof why, "the first one: %s", rkttls_error_string(c.t));
    if (!why[0] && ((r = rkttls_quic_input(c.t, 2, cr, sizeof cr)) != RKTTLS_ERROR || rkttls_alert_sent(c.t) != 10)) snprintf(why, sizeof why, "result %d, alert %d", r, rkttls_alert_sent(c.t));
    result(name, why[0] ? why : NULL, NULL);
    side_free(&c); side_free(&s); rkttls_ctx_free(cc);
}

// ---- 0-RTT anti-replay table
// a connection that offers 0-RTT with the ticket of the one before; *ch keeps its ClientHello. 1 accepted, 0 rejected, -1 failed
static int early_round(rkttls_ctx *cc, rkttls_ctx *sc, uint8_t **ch, size_t *chn) {
    side c, s; int r = -1;
    if (early_pair(&c, &s, cc, sc, 1, 1, NULL) && pump(&c, &s, 1 << 20) == 1 && s.early_accepted + s.early_rejected <= 1) r = s.early_accepted;
    if (ch) { *ch = malloc(c.chn); memcpy(*ch, c.ch, c.chn); *chn = c.chn; }
    side_free(&c); side_free(&s); return r;
}
static int early_replay(rkttls_ctx *sc, const uint8_t *ch, size_t chn) {   // the same ClientHello to a new server connection
    rkttls *st = rkttls_new_quic(sc, NULL); side sv; side_init(&sv, st);
    rkttls_quic_set_transport_params(st, STP, sizeof STP); rkttls_quic_set_early_data(st, 1);
    rkttls_quic_input(st, 0, ch, chn); drain(&sv);
    int r = sv.early_accepted ? 1 : sv.early_rejected ? 0 : -1; side_free(&sv); return r;
}
static void replay_many_case(const char *cert, const char *key) {
    const char *name = "0-RTT: 600 tickets used within the window are all accepted, and none twice";
    enum { N = 600 };
    rkttls_ctx *sc = rkttls_ctx_new_server(cert, key, "h3"), *cc = rkttls_ctx_new_client(NULL, 0, "h3");
    static uint8_t *ch[N]; static size_t chn[N]; int acc = 0, rep = 0; char why[160] = "";
    early_round(cc, sc, NULL, NULL);
    for (int i = 0; i < N; i++) acc += early_round(cc, sc, &ch[i], &chn[i]) == 1;
    for (int i = 0; i < N; i++) { rep += early_replay(sc, ch[i], chn[i]) != 0; free(ch[i]); }
    if (acc != N || rep) snprintf(why, sizeof why, "%d of %d accepted, %d replays not rejected", acc, N, rep);
    result(name, why[0] ? why : NULL, NULL);
    rkttls_ctx_free(sc); rkttls_ctx_free(cc);
}
// The first acceptance is at the early edge of the window (the client counts the ticket older than the server does),
// so the age check alone passes for a replay for almost 2 * window more.
static void replay_window_case(const char *cert, const char *key) {
    const char *name = "0-RTT: a replay is rejected at every time after the first acceptance";
    rkttls_ctx *sc = rkttls_ctx_new_server(cert, key, "h3"), *cc = rkttls_ctx_new_client(NULL, 0, "h3");
    uint8_t *ch = NULL; size_t chn = 0; char why[160] = "";
    if (rkttls_ctx_set_early_data_replay(sc, 1000, 10000) != 1) snprintf(why, sizeof why, "setting refused");
    atomic_store(&rkttls_test_clock_ms, 100000); early_round(cc, sc, NULL, NULL);
    atomic_store(&rkttls_test_clock_ms, 100000 - 9000);
    if (!why[0] && early_round(cc, sc, &ch, &chn) != 1) snprintf(why, sizeof why, "0-RTT not accepted 9 s off with a window of 10 s");
    for (int ms = 0; ms <= 60000 && !why[0]; ms += 250) {
        atomic_store(&rkttls_test_clock_ms, 100000 - 9000 + ms);
        if (early_replay(sc, ch, chn) != 0) snprintf(why, sizeof why, "replay accepted %d ms after the original", ms);
    }
    atomic_store(&rkttls_test_clock_ms, 0); free(ch);
    result(name, why[0] ? why : NULL, "window 10 s, tried for 60 s in steps of 250 ms");
    rkttls_ctx_free(sc); rkttls_ctx_free(cc);
}
static void replay_full_case(const char *cert, const char *key) {
    const char *name = "0-RTT: a full table refuses, and accepts again after twice the window";
    rkttls_ctx *sc = rkttls_ctx_new_server(cert, key, "h3"), *cc = rkttls_ctx_new_client(NULL, 0, "h3"); char why[160] = "";
    if (rkttls_ctx_set_early_data_replay(sc, 5, 7200001) != -1 || rkttls_ctx_set_early_data_replay(cc, 5, 1000) != -1) snprintf(why, sizeof why, "a setting that should be refused was taken");
    if (rkttls_ctx_set_early_data_replay(sc, 5, 20000) != 1) snprintf(why, sizeof why, "setting refused");
    early_round(cc, sc, NULL, NULL);
    for (int turn = 0; turn < 40 && !why[0]; turn++) {   // 5 fit, the 6th does not; the ring wraps around
        for (int i = 0; i < 6 && !why[0]; i++) {
            uint8_t *ch; size_t chn; int r = early_round(cc, sc, &ch, &chn);
            if (r != (i < 5)) snprintf(why, sizeof why, "turn %d, ticket %d: %s", turn, i, r == 1 ? "accepted" : "not accepted");
            if (!why[0] && early_replay(sc, ch, chn) != 0) snprintf(why, sizeof why, "turn %d, ticket %d: replay accepted", turn, i);
            free(ch);
        }
        atomic_fetch_add(&rkttls_test_clock_ms, 40001); early_round(cc, sc, NULL, NULL);   // the ticket for the next turn; its own is too old for 0-RTT
    }
    atomic_store(&rkttls_test_clock_ms, 0);
    result(name, why[0] ? why : NULL, "5 entries, 40 turns");
    rkttls_ctx_free(sc);
    sc = rkttls_ctx_new_server(cert, key, "h3"); why[0] = 0;
    if (rkttls_ctx_set_early_data_replay(sc, 0, 10000) != 1) snprintf(why, sizeof why, "setting refused");
    early_round(cc, sc, NULL, NULL);
    if (!why[0] && early_round(cc, sc, NULL, NULL) != 0) snprintf(why, sizeof why, "0-RTT accepted");
    result("0-RTT: 0 entries -> always rejected", why[0] ? why : NULL, NULL);
    rkttls_ctx_free(sc); rkttls_ctx_free(cc);
}

// ---- ClientHello2 (RFC 8446 4.1.2)
// extension `type` of c with another body (NULL: dropped), appended if it is not there; pre_shared_key must not be present
static uint8_t *with_ext(const uint8_t *c, size_t n, unsigned type, const uint8_t *body, size_t len, size_t *out_n) {
    uint8_t *o = malloc(n + 4 + len); size_t l, at = n, cut = 0; const uint8_t *x = find_ext(c, n, type, &l);
    if (x) { at = (size_t)(x - 4 - c); cut = 4 + l; }
    memcpy(o, c, at); size_t m = at;
    if (body) { o[m++] = (uint8_t)(type >> 8); o[m++] = (uint8_t)type; o[m++] = (uint8_t)(len >> 8); o[m++] = (uint8_t)len; memcpy(o + m, body, len); m += len; }
    memcpy(o + m, c + at + cut, n - at - cut); *out_n = m + n - at - cut;
    fix_lengths(o, *out_n, ext_start(o, *out_n)); return o;
}
// ClientHello1 without key shares, so that the server asks for x25519, then `ch2`: the alert, or -1 if it went on
static int second_hello_alert(const uint8_t *ch1, size_t n1, const uint8_t *ch2, size_t n2) {
    rkttls *st = rkttls_new_quic(sctx, NULL); rkttls_quic_set_transport_params(st, STP, sizeof STP); int a = -2;
    if (rkttls_quic_input(st, 0, ch1, n1) == RKTTLS_OK && rkttls_hrr(st)) a = rkttls_quic_input(st, 0, ch2, n2) == RKTTLS_ERROR ? rkttls_alert_sent(st) : -1;
    rkttls_free(st); return a;
}
static void second_hello_cases(void) {
    side c, s; size_t n1, n2, n3, n0, l; rkttls_ctx *cc = rkttls_ctx_new_client(NULL, 0, "h3");   // no ticket, so no pre_shared_key
    if (!new_pair(&c, &s, cc, sctx)) { result("ClientHello2 cases", "setup failed", NULL); return; }
    drain(&c);
    const uint8_t *ks = find_ext(c.ch, c.chn, 51, &l), *x = NULL; uint8_t one[2 + 4 + 32] = { 0, 36, 0, 0x1d, 0, 32 };
    for (size_t i = 2; ks && i + 4 <= l; i += 4 + rd16(ks + i + 2)) if (rd16(ks + i) == 0x1d) x = ks + i + 4;
    if (!x) { result("ClientHello2 cases", "no x25519 share", NULL); side_free(&c); side_free(&s); return; }
    memcpy(one + 6, x, 32);
    static const uint8_t none[2] = { 0, 0 }, ech1[8] = { 1 }, ech2[8] = { 2 }, pad[40] = { 0 }, alpn[] = { 0, 3, 2, 'h', '2' }, v12[] = { 2, 3, 3 },
        groups[] = { 0, 2, 0, 0x1d }, sigs[] = { 0, 2, 4, 3 }, cookie[] = { 0, 1, 7 }, sni[] = { 0, 8, 0, 0, 5, 'o', 't', 'h', 'e', 'r' };
    uint8_t *base = with_ext(c.ch, c.chn, 0xfe0d, ech1, sizeof ech1, &n0);
    uint8_t *ch1 = with_ext(base, n0, 51, none, 2, &n1), *ch2 = with_ext(base, n0, 51, one, sizeof one, &n2), *t, *u;
    expect_alert("ClientHello2: only key_share changed -> goes on", second_hello_alert(ch1, n1, ch2, n2), -1);
    static const struct { const char *what; unsigned type; const uint8_t *body; size_t len; int alert; } m[] = {
        { "padding added -> goes on", 21, pad, sizeof pad, -1 },
        { "another encrypted_client_hello -> goes on", 0xfe0d, ech2, sizeof ech2, -1 },
        { "another ALPN list -> illegal_parameter", 16, alpn, sizeof alpn, 47 },
        { "another server_name -> illegal_parameter", 0, sni, sizeof sni, 47 },
        { "server_name dropped -> illegal_parameter", 0, NULL, 0, 47 },
        { "supported_versions without TLS 1.3 -> illegal_parameter", 43, v12, sizeof v12, 47 },
        { "supported_versions dropped -> illegal_parameter", 43, NULL, 0, 47 },
        { "another supported_groups -> illegal_parameter", 10, groups, sizeof groups, 47 },
        { "another signature_algorithms -> illegal_parameter", 13, sigs, sizeof sigs, 47 },
        { "other transport parameters -> illegal_parameter", 57, STP, sizeof STP, 47 },
        { "a cookie the server did not send -> illegal_parameter", 44, cookie, sizeof cookie, 47 },
        { "early_data -> illegal_parameter", 42, pad, 0, 47 },
        { "an extension the first did not have -> illegal_parameter", 0x4a4a, pad, 1, 47 } };
    for (size_t i = 0; i < sizeof m / sizeof m[0]; i++) {
        char name[120]; snprintf(name, sizeof name, "ClientHello2: %s", m[i].what);
        t = with_ext(ch2, n2, m[i].type, m[i].body, m[i].len, &n3); expect_alert(name, second_hello_alert(ch1, n1, t, n3), m[i].alert); free(t);
    }
    // the extensions in another order: supported_groups dropped and appended again
    const uint8_t *g = find_ext(ch2, n2, 10, &l); size_t gl = l; uint8_t gb[64]; memcpy(gb, g, gl);
    t = with_ext(ch2, n2, 10, NULL, 0, &n3); u = with_ext(t, n3, 10, gb, gl, &n3);
    expect_alert("ClientHello2: extensions in another order -> goes on", second_hello_alert(ch1, n1, u, n3), -1); free(t); free(u);
    u = malloc(n2); memcpy(u, ch2, n2); u[5] = 1; expect_alert("ClientHello2: another legacy_version -> illegal_parameter", second_hello_alert(ch1, n1, u, n2), 47);
    memcpy(u, ch2, n2); u[6] ^= 1; expect_alert("ClientHello2: another random -> illegal_parameter", second_hello_alert(ch1, n1, u, n2), 47);
    memcpy(u, ch2, n2); u[4 + 2 + 32 + 1 + 2 + 1] ^= 1; expect_alert("ClientHello2: other cipher suites -> illegal_parameter", second_hello_alert(ch1, n1, u, n2), 47); free(u);
    free(base); free(ch1); free(ch2); side_free(&c); side_free(&s); rkttls_ctx_free(cc);
}
// our client's own ClientHello2: a ticket that arrives, or is replaced, between the two must not change it
static void own_second_hello_case(int ticket_before) {
    const char *name = ticket_before ? "client: ClientHello2 offers the ticket of ClientHello1, not a newer one" : "client: a ticket that arrives after ClientHello1 is not offered in ClientHello2";
    static const uint8_t hrr[] = { 2, 0, 0, 52, 3, 3, 0xCF,0x21,0xAD,0x74,0xE5,0x9A,0x61,0x11,0xBE,0x1D,0x8C,0x02,0x1E,0x65,0xB8,0x91,0xC2,0xA2,0x11,0x16,0x7A,0xBB,0x8C,0x5E,0x07,0x9E,0x09,0xE2,0xC8,0xA8,0x33,0x9C,
                                   0, 0x13, 1, 0, 0, 12, 0, 43, 0, 2, 3, 4, 0, 51, 0, 2, 0x11, 0xEC };
    rkttls_ctx *cc = rkttls_ctx_new_client(NULL, 0, "h3"); side c, s, c2, s2; char why[200] = "";
    if (ticket_before) { if (!early_pair(&c2, &s2, cc, sctx, 1, 1, NULL) || pump(&c2, &s2, 1 << 20) != 1) snprintf(why, sizeof why, "first connection failed"); side_free(&c2); side_free(&s2); }
    if (!early_pair(&c, &s, cc, sctx, 1, 1, NULL)) snprintf(why, sizeof why, "setup failed");
    drain(&c); size_t n1 = c.outn[0]; uint8_t *ch1 = malloc(n1); memcpy(ch1, c.out[0], n1); c.outn[0] = 0;
    if (!early_pair(&c2, &s2, cc, sctx, 0, 0, NULL) || pump(&c2, &s2, 1 << 20) != 1) snprintf(why, sizeof why, "connection in between failed"); side_free(&c2); side_free(&s2);
    if (!why[0] && rkttls_quic_input(c.t, 0, hrr, sizeof hrr) != RKTTLS_OK) snprintf(why, sizeof why, "HelloRetryRequest: %s", rkttls_error_string(c.t));
    drain(&c); size_t n2 = c.outn[0]; const uint8_t *ch2 = c.out[0];
    if (!why[0]) {
        size_t e1 = ext_start(ch1, n1), e2 = ext_start(ch2, n2), l1, l2;
        if (e1 != e2 || memcmp(ch1 + 4, ch2 + 4, e1 - 4)) snprintf(why, sizeof why, "the part before the extensions differs");
        for (unsigned et = 0; et < 64 && !why[0]; et++) {
            const uint8_t *a = find_ext(ch1, n1, et, &l1), *b = find_ext(ch2, n2, et, &l2);
            if (et == 51) continue;
            if (et == 42) { if (b) snprintf(why, sizeof why, "early_data in ClientHello2"); else if (!a != !ticket_before) snprintf(why, sizeof why, "early_data in ClientHello1: %d", a != NULL); continue; }
            if (!a != !b) snprintf(why, sizeof why, "extension %u is only in ClientHello%d", et, a ? 1 : 2);
            else if (a && et == 41) { if (rd16(a + 2) != rd16(b + 2) || memcmp(a + 4, b + 4, rd16(a + 2))) snprintf(why, sizeof why, "another ticket"); }
            else if (a && (l1 != l2 || memcmp(a, b, l1))) snprintf(why, sizeof why, "extension %u differs", et);
        }
    }
    result(name, why[0] ? why : NULL, NULL);
    free(ch1); side_free(&c); side_free(&s); rkttls_ctx_free(cc);
}

int main(int argc, char **argv) {
    if (argc < 4) { fprintf(stderr, "usage: quic server.crt server.key ca.crt\n"); return 2; }
    sctx = rkttls_ctx_new_server(argv[1], argv[2], "h3");
    cctx = rkttls_ctx_new_client(argv[3], 1, "h3");
    if (rkttls_ctx_error(sctx) || rkttls_ctx_error(cctx)) { fprintf(stderr, "ctx: %s %s\n", rkttls_ctx_error(sctx) ? rkttls_ctx_error(sctx) : "", rkttls_ctx_error(cctx) ? rkttls_ctx_error(cctx) : ""); return 2; }
    handshake_case("handshake, each level's bytes in one call", 1 << 20);
    handshake_case("handshake, one byte per rkttls_quic_input call", 1);
    client_hello_case();
    resumption_case();
    ticket_separation_case();
    early_case("0-RTT accepted", 1, NULL, NULL, 1);
    early_case("0-RTT: server has it off on the second connection -> rejected", 0, NULL, NULL, 0);
    early_case("0-RTT: early-data context changed -> rejected", 1, "h3 settings v1", "h3 settings v2", 0);
    early_case("0-RTT: same early-data context -> accepted", 1, "h3 settings v1", "h3 settings v1", 1);
    early_replay_case();
    early_bad_ticket_case();
    failure_cases(argv[1], argv[2]);
    handshake_limit_cases(argv[1], argv[2]);
    repeated_message_case();
    replay_many_case(argv[1], argv[2]);
    replay_window_case(argv[1], argv[2]);
    replay_full_case(argv[1], argv[2]);
    second_hello_cases();
    own_second_hello_case(0);
    own_second_hello_case(1);
    rkttls_ctx_free(sctx); rkttls_ctx_free(cctx);
    printf("quic: %d/%d cases ok\n", cases - failures, cases);
    return failures ? 1 : 0;
}
