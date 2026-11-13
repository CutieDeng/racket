// quic-openssl: rkttls QUIC mode (R10) against OpenSSL's TLS for third-party QUIC stacks
// (SSL_set_quic_tls_cbs, OpenSSL 3.5 and later), in memory: handshake bytes move per encryption level
// as a QUIC stack would carry them in CRYPTO frames. Both directions (rkttls client to OpenSSL server
// and OpenSSL client to rkttls server), each TLS 1.3 cipher suite, a HelloRetryRequest (OpenSSL server
// accepting only X25519MLKEM768), resumption with the other side's tickets, and 0-RTT both ways. Checked per handshake:
// both finish, the secret each side installs for reading equals the one the other installs for writing
// at the Handshake and Application levels, transport parameters arrive both ways, ALPN is h3.
// usage: quic-openssl server.crt server.key ca.crt     (without OpenSSL 3.5 it reports a skip)
#include "rkttls.h"
#include <openssl/ssl.h>
#include <openssl/err.h>
#include <openssl/core_dispatch.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#if OPENSSL_VERSION_NUMBER < 0x30500000L
int main(void) { printf("quic-openssl: skip (%s has no SSL_set_quic_tls_cbs)\n", OPENSSL_VERSION_TEXT); return 0; }
#else

static int cases, failures;
static void result(const char *name, const char *why, const char *detail) {
    cases++;
    if (why) { failures++; printf("FAIL %s: %s\n", name, why); }
    else printf("ok   %s%s%s%s\n", name, detail ? " (" : "", detail ? detail : "", detail ? ")" : "");
}

typedef struct { uint8_t *p; size_t n, off; } bytes_q;
static void q_put(bytes_q *q, const uint8_t *p, size_t n) { q->p = realloc(q->p, q->n + n); memcpy(q->p + q->n, p, n); q->n += n; }
static void q_free(bytes_q *q) { free(q->p); memset(q, 0, sizeof *q); }

// what each side handed out, in the same shape for both implementations
typedef struct {
    uint8_t rsec[4][48], wsec[4][48]; size_t rlen[4], wlen[4];
    uint8_t ptp[1024]; size_t ptp_len; int done, alert;
} seen;

// ---- the OpenSSL side
typedef struct {
    SSL *ssl; int rlevel, wlevel, rcd_level; int ch_psk;   // ch_psk: OpenSSL's ClientHello carried pre_shared_key
    bytes_q in[4];      // CRYPTO data for OpenSSL, per level
    bytes_q out[4];     // CRYPTO data from OpenSSL, per level
    seen s;
} ossl_side;
static int has_ext(const unsigned char *c, size_t n, unsigned type) {   // c: a ClientHello message
    if (n < 4 + 2 + 32 + 1 || c[0] != 1) return 0;
    size_t i = 4 + 2 + 32; i += 1 + c[i]; if (i + 2 > n) return 0; i += 2 + ((size_t)c[i] << 8 | c[i + 1]); if (i + 1 > n) return 0; i += 1 + c[i];
    if (i + 2 > n) return 0; size_t end = i + 2 + ((size_t)c[i] << 8 | c[i + 1]); i += 2;
    while (i + 4 <= end && end <= n) { unsigned et = (unsigned)c[i] << 8 | c[i + 1]; size_t l = (size_t)c[i + 2] << 8 | c[i + 3]; if (et == type) return 1; i += 4 + l; }
    return 0;
}
static int cb_send(SSL *ssl, const unsigned char *buf, size_t len, size_t *consumed, void *arg) {
    ossl_side *o = arg; (void)ssl; if (o->wlevel == 0 && o->out[0].n == 0 && has_ext(buf, len, 41)) o->ch_psk = 1;
    q_put(&o->out[o->wlevel], buf, len); *consumed = len; return 1;
}
static int cb_recv(SSL *ssl, const unsigned char **buf, size_t *bytes_read, void *arg) {
    ossl_side *o = arg; (void)ssl; bytes_q *q = &o->in[o->rlevel]; static const unsigned char none[1];
    o->rcd_level = o->rlevel;
    if (q->off < q->n) { *buf = q->p + q->off; *bytes_read = q->n - q->off; } else { *buf = none; *bytes_read = 0; }
    return 1;
}
static int cb_release(SSL *ssl, size_t bytes_read, void *arg) { ossl_side *o = arg; (void)ssl; o->in[o->rcd_level].off += bytes_read; return 1; }
static int cb_secret(SSL *ssl, uint32_t level, int direction, const unsigned char *secret, size_t len, void *arg) {
    ossl_side *o = arg; (void)ssl; if (level > 3 || len > 48) return 0;
    if (direction) { memcpy(o->s.wsec[level], secret, len); o->s.wlen[level] = len; o->wlevel = (int)level; }
    else { memcpy(o->s.rsec[level], secret, len); o->s.rlen[level] = len; o->rlevel = (int)level; }
    return 1;
}
static int cb_tp(SSL *ssl, const unsigned char *p, size_t n, void *arg) { ossl_side *o = arg; (void)ssl; if (n <= sizeof o->s.ptp) { memcpy(o->s.ptp, p, n); o->s.ptp_len = n; } return 1; }
static int cb_alert(SSL *ssl, unsigned char code, void *arg) { ossl_side *o = arg; (void)ssl; o->s.alert = code; return 1; }
static const OSSL_DISPATCH quic_cbs[] = {
    { OSSL_FUNC_SSL_QUIC_TLS_CRYPTO_SEND, (void (*)(void))cb_send },
    { OSSL_FUNC_SSL_QUIC_TLS_CRYPTO_RECV_RCD, (void (*)(void))cb_recv },
    { OSSL_FUNC_SSL_QUIC_TLS_CRYPTO_RELEASE_RCD, (void (*)(void))cb_release },
    { OSSL_FUNC_SSL_QUIC_TLS_YIELD_SECRET, (void (*)(void))cb_secret },
    { OSSL_FUNC_SSL_QUIC_TLS_GOT_TRANSPORT_PARAMS, (void (*)(void))cb_tp },
    { OSSL_FUNC_SSL_QUIC_TLS_ALERT, (void (*)(void))cb_alert },
    { 0, NULL } };

static const uint8_t RTP[] = { 0x01, 0x04, 0x80, 0x00, 0x75, 0x30, 0x0f, 0x04, 0xde, 0xad, 0xbe, 0xef };   // rkttls side
static const uint8_t OTP[] = { 0x01, 0x04, 0x80, 0x00, 0xea, 0x60, 0x04, 0x04, 0x80, 0x20, 0x00, 0x00 };   // OpenSSL side

static int alpn_select(SSL *ssl, const unsigned char **out, unsigned char *outlen, const unsigned char *in, unsigned int inlen, void *arg) {
    (void)ssl; (void)arg;
    for (unsigned i = 0; i < inlen; i += 1u + in[i]) if (in[i] == 2 && i + 3 <= inlen && !memcmp(in + i + 1, "h3", 2)) { *out = in + i + 1; *outlen = 2; return SSL_TLSEXT_ERR_OK; }
    return SSL_TLSEXT_ERR_ALERT_FATAL;
}

// ---- the rkttls side
typedef struct { rkttls *t; bytes_q out[4]; seen s; int keep_session_data, early_offers, early_accepted, early_rejected; } rk_side;
static void rk_drain(rk_side *r) {
    rkttls_quic_event ev;
    while (rkttls_quic_next_event(r->t, &ev)) {
        int l = ev.level;
        switch (ev.kind) {
        case RKTTLS_QEV_SET_READ_SECRET: memcpy(r->s.rsec[l], ev.data, ev.len); r->s.rlen[l] = ev.len; break;
        case RKTTLS_QEV_SET_WRITE_SECRET: memcpy(r->s.wsec[l], ev.data, ev.len); r->s.wlen[l] = ev.len; break;
        case RKTTLS_QEV_WRITE_DATA: q_put(&r->out[l], ev.data, ev.len); break;
        case RKTTLS_QEV_PEER_TRANSPORT_PARAMS: if (ev.len <= sizeof r->s.ptp) { memcpy(r->s.ptp, ev.data, ev.len); r->s.ptp_len = ev.len; }
            if (r->keep_session_data) rkttls_quic_set_session_data(r->t, ev.data, ev.len); break;
        case RKTTLS_QEV_HANDSHAKE_DONE: r->s.done = 1; break;
        case RKTTLS_QEV_EARLY_DATA: r->early_offers++; break;
        case RKTTLS_QEV_EARLY_DATA_ACCEPTED: r->early_accepted++; break;
        case RKTTLS_QEV_EARLY_DATA_REJECTED: r->early_rejected++; break;
        }
    }
}

// move bytes both ways until neither side has anything to send; 1 when both finished
static int run(rk_side *r, ossl_side *o, int ossl_is_client, char *why, size_t wl) {
    for (int round = 0; round < 64; round++) {
        int moved = 0;
        int hr = SSL_do_handshake(o->ssl);
        if (hr == 1) o->s.done = 1;
        else { int e = SSL_get_error(o->ssl, hr); if (e != SSL_ERROR_WANT_READ) { snprintf(why, wl, "OpenSSL SSL_do_handshake: error %d, %s, alert %d", e, ERR_reason_error_string(ERR_peek_last_error()), o->s.alert); ERR_clear_error(); return -1; } }
        if (o->s.done) { unsigned char b[1]; size_t n; SSL_read_ex(o->ssl, b, 0, &n); ERR_clear_error(); }   // post-handshake CRYPTO data (tickets)
        for (int l = 0; l < 4; l++) if (o->out[l].n) {
            if (rkttls_quic_input(r->t, l, o->out[l].p, o->out[l].n) != RKTTLS_OK) { snprintf(why, wl, "rkttls: %s (alert %d)", rkttls_error_string(r->t), rkttls_alert_sent(r->t)); return -1; }
            q_free(&o->out[l]); moved = 1; rk_drain(r);
        }
        rk_drain(r);
        for (int l = 0; l < 4; l++) if (r->out[l].n) { q_put(&o->in[l], r->out[l].p, r->out[l].n); q_free(&r->out[l]); moved = 1; }
        if (!moved && r->s.done && o->s.done) return 1;
        if (!moved && round > 2 && !(o->s.done && !r->s.done)) break;
    }
    (void)ossl_is_client;
    snprintf(why, wl, "stuck: rkttls done %d, OpenSSL done %d", r->s.done, o->s.done); return 0;
}

static int compare(const seen *a, const seen *b, const uint8_t *a_tp, size_t a_tpl, const uint8_t *b_tp, size_t b_tpl, char *why, size_t wl) {
    for (int l = 2; l <= 3; l++) {
        if (!a->wlen[l] || a->wlen[l] != b->rlen[l] || memcmp(a->wsec[l], b->rsec[l], a->wlen[l])) { snprintf(why, wl, "level %d: rkttls write secret != OpenSSL read secret", l); return 0; }
        if (!b->wlen[l] || b->wlen[l] != a->rlen[l] || memcmp(b->wsec[l], a->rsec[l], b->wlen[l])) { snprintf(why, wl, "level %d: OpenSSL write secret != rkttls read secret", l); return 0; }
    }
    if (a->ptp_len != b_tpl || memcmp(a->ptp, b_tp, b_tpl)) { snprintf(why, wl, "rkttls got other transport parameters than OpenSSL set"); return 0; }
    if (b->ptp_len != a_tpl || memcmp(b->ptp, a_tp, a_tpl)) { snprintf(why, wl, "OpenSSL got other transport parameters than rkttls set"); return 0; }
    return 1;
}

static const char *cert_file, *key_file, *ca_file;

static SSL_CTX *ossl_server_ctx(const char *suites, const char *groups) {
    SSL_CTX *c = SSL_CTX_new(TLS_server_method());
    SSL_CTX_use_certificate_chain_file(c, cert_file); SSL_CTX_use_PrivateKey_file(c, key_file, SSL_FILETYPE_PEM);
    SSL_CTX_set_alpn_select_cb(c, alpn_select, NULL);
    if (suites) SSL_CTX_set_ciphersuites(c, suites);
    if (groups) SSL_CTX_set1_groups_list(c, groups);
    return c;
}

// rkttls client -> OpenSSL server
static void rk_client_case_early(const char *name, rkttls_ctx *cc, SSL_CTX *sc, int want_suite, int want_hrr, int want_resumed, int early, int want_early);
static void rk_client_case(const char *name, rkttls_ctx *cc, SSL_CTX *sc, int want_suite, int want_hrr, int want_resumed) {
    rk_client_case_early(name, cc, sc, want_suite, want_hrr, want_resumed, 0, 0);
}
// early: both sides enable 0-RTT; want_early: 1 = rkttls offers it and both sides use the same level-1 secret
static void rk_client_case_early(const char *name, rkttls_ctx *cc, SSL_CTX *sc, int want_suite, int want_hrr, int want_resumed, int early, int want_early) {
    rk_side r = { 0 }; ossl_side o = { 0 }; char why[300] = "", detail[200] = "";
    r.t = rkttls_new_quic(cc, "localhost"); r.keep_session_data = early;
    o.ssl = SSL_new(sc); SSL_set_accept_state(o.ssl);
    // OpenSSL: SSL_set_quic_tls_early_data_enabled only after SSL_set_quic_tls_cbs (it needs the QUIC TLS object)
    if (!r.t || !SSL_set_quic_tls_cbs(o.ssl, quic_cbs, &o) || !SSL_set_quic_tls_transport_params(o.ssl, OTP, sizeof OTP)
        || (early && (!SSL_set_quic_tls_early_data_enabled(o.ssl, 1) || rkttls_quic_set_early_data(r.t, 1) != RKTTLS_OK))
        || rkttls_quic_set_transport_params(r.t, RTP, sizeof RTP) != RKTTLS_OK || rkttls_quic_start(r.t) != RKTTLS_OK) snprintf(why, sizeof why, "setup failed");
    else { rk_drain(&r); for (int l = 0; l < 4; l++) if (r.out[l].n) { q_put(&o.in[l], r.out[l].p, r.out[l].n); q_free(&r.out[l]); } }
    if (!why[0] && run(&r, &o, 0, why, sizeof why) == 1 && compare(&r.s, &o.s, RTP, sizeof RTP, OTP, sizeof OTP, why, sizeof why)) {
        const char *cipher = rkttls_cipher_name(r.t), *ocipher = SSL_get_cipher_name(o.ssl);
        if (strcmp(rkttls_alpn_selected(r.t), "h3")) snprintf(why, sizeof why, "ALPN %s", rkttls_alpn_selected(r.t));
        else if (strcmp(cipher, ocipher)) snprintf(why, sizeof why, "suites differ: %s / %s", cipher, ocipher);
        else if (want_suite && SSL_CIPHER_get_protocol_id(SSL_get_current_cipher(o.ssl)) != want_suite) snprintf(why, sizeof why, "suite %s", ocipher);
        else if (rkttls_hrr(r.t) != want_hrr) snprintf(why, sizeof why, "HelloRetryRequest %d, want %d", rkttls_hrr(r.t), want_hrr);
        else if (rkttls_resumed(r.t) != want_resumed || SSL_session_reused(o.ssl) != want_resumed) snprintf(why, sizeof why, "resumed: rkttls %d, OpenSSL %d, want %d", rkttls_resumed(r.t), SSL_session_reused(o.ssl), want_resumed);
        else if (want_early && (r.early_offers != 1 || r.early_accepted != 1 || !r.s.wlen[1] || r.s.wlen[1] != o.s.rlen[1] || memcmp(r.s.wsec[1], o.s.rsec[1], r.s.wlen[1])))
            snprintf(why, sizeof why, "0-RTT: offered %d, accepted %d, rejected %d, level-1 secret %zu / %zu bytes%s", r.early_offers, r.early_accepted, r.early_rejected, r.s.wlen[1], o.s.rlen[1],
                     r.s.wlen[1] && r.s.wlen[1] == o.s.rlen[1] ? " differ" : "");
        else if (want_early && SSL_get_early_data_status(o.ssl) != SSL_EARLY_DATA_ACCEPTED) snprintf(why, sizeof why, "OpenSSL early data status %d", SSL_get_early_data_status(o.ssl));
        else snprintf(detail, sizeof detail, "%s, %s%s%s%s", cipher, rkttls_group_name(r.t), want_hrr ? ", after HRR" : "", want_resumed ? ", resumed" : "", want_early ? ", 0-RTT accepted, level-1 secrets equal" : "");
    }
    result(name, why[0] ? why : NULL, detail);
    for (int l = 0; l < 4; l++) { q_free(&o.in[l]); q_free(&o.out[l]); q_free(&r.out[l]); }
    SSL_set_shutdown(o.ssl, SSL_SENT_SHUTDOWN | SSL_RECEIVED_SHUTDOWN); rkttls_free(r.t); SSL_free(o.ssl);
}

// OpenSSL client -> rkttls server; *sess in: a session to resume, out: the session after the handshake.
// Both cases mark the OpenSSL connection shut down before SSL_free: QUIC closes the connection itself,
// and SSL_free of a connection not shut down removes its session from the cache as not resumable.
static void ossl_client_case_early(const char *name, rkttls_ctx *sctx, SSL_CTX *cc, SSL_SESSION **sess, int want_resumed, int want_hrr, int early, int want_early);
static void ossl_client_case(const char *name, rkttls_ctx *sctx, SSL_CTX *cc, SSL_SESSION **sess, int want_resumed, int want_hrr) {
    ossl_client_case_early(name, sctx, cc, sess, want_resumed, want_hrr, 0, 0);
}
static void ossl_client_case_early(const char *name, rkttls_ctx *sctx, SSL_CTX *cc, SSL_SESSION **sess, int want_resumed, int want_hrr, int early, int want_early) {
    rk_side r = { 0 }; ossl_side o = { 0 }; char why[300] = "", detail[200] = "";
    r.t = rkttls_new_quic(sctx, NULL);
    o.ssl = SSL_new(cc); SSL_set_connect_state(o.ssl);
    SSL_set_tlsext_host_name(o.ssl, "localhost"); SSL_set1_host(o.ssl, "localhost");
    static const unsigned char alpn[] = { 2, 'h', '3' }; SSL_set_alpn_protos(o.ssl, alpn, sizeof alpn);
    if (!r.t || !SSL_set_quic_tls_cbs(o.ssl, quic_cbs, &o) || !SSL_set_quic_tls_transport_params(o.ssl, OTP, sizeof OTP)
        || rkttls_quic_set_transport_params(r.t, RTP, sizeof RTP) != RKTTLS_OK) snprintf(why, sizeof why, "setup failed");
    if (*sess && !SSL_set_session(o.ssl, *sess)) snprintf(why, sizeof why, "SSL_set_session failed");
    // OpenSSL client: 0-RTT only after SSL_set_quic_tls_cbs and SSL_set_session, with a session whose
    // max_early_data is 0xffffffff (ossl_quic_tls_set_early_data_enabled); without one it returns 0
    if (early) { if (!SSL_set_quic_tls_early_data_enabled(o.ssl, 1) && want_early) snprintf(why, sizeof why, "OpenSSL refused 0-RTT for the session from rkttls");
                 ERR_clear_error(); rkttls_quic_set_early_data(r.t, 1); }
    if (!why[0] && run(&r, &o, 1, why, sizeof why) == 1 && compare(&r.s, &o.s, RTP, sizeof RTP, OTP, sizeof OTP, why, sizeof why)) {
        const unsigned char *a; unsigned al; SSL_get0_alpn_selected(o.ssl, &a, &al);
        if (al != 2 || memcmp(a, "h3", 2) || strcmp(rkttls_alpn_selected(r.t), "h3")) snprintf(why, sizeof why, "ALPN");
        else if (SSL_get_verify_result(o.ssl) != X509_V_OK) snprintf(why, sizeof why, "OpenSSL did not verify rkttls's certificate");
        else if (rkttls_resumed(r.t) != want_resumed || SSL_session_reused(o.ssl) != want_resumed) snprintf(why, sizeof why, "resumed: rkttls %d, OpenSSL %d, want %d; OpenSSL ClientHello %s pre_shared_key", rkttls_resumed(r.t), SSL_session_reused(o.ssl), want_resumed, o.ch_psk ? "with" : "without");
        else if (rkttls_hrr(r.t) != want_hrr) snprintf(why, sizeof why, "rkttls HelloRetryRequest %d, want %d", rkttls_hrr(r.t), want_hrr);
        else if (want_early && (r.early_accepted != 1 || !o.s.wlen[1] || o.s.wlen[1] != r.s.rlen[1] || memcmp(o.s.wsec[1], r.s.rsec[1], o.s.wlen[1])))
            snprintf(why, sizeof why, "0-RTT: rkttls accepted %d, rejected %d, level-1 secret OpenSSL %zu / rkttls %zu bytes", r.early_accepted, r.early_rejected, o.s.wlen[1], r.s.rlen[1]);
        else {
            SSL_SESSION *s = SSL_get1_session(o.ssl);
            if (!want_resumed && !(s && SSL_SESSION_has_ticket(s))) snprintf(why, sizeof why, "OpenSSL client got no ticket from rkttls");
            if (*sess) SSL_SESSION_free(*sess);
            *sess = s;
            snprintf(detail, sizeof detail, "%s, %s%s%s%s", rkttls_cipher_name(r.t), SSL_group_to_name(o.ssl, SSL_get_negotiated_group(o.ssl)), want_hrr ? ", after HRR" : "", want_resumed ? ", resumed" : ", ticket received", want_early ? ", 0-RTT accepted, level-1 secrets equal" : "");
        }
    }
    result(name, why[0] ? why : NULL, detail);
    for (int l = 0; l < 4; l++) { q_free(&o.in[l]); q_free(&o.out[l]); q_free(&r.out[l]); }
    SSL_set_shutdown(o.ssl, SSL_SENT_SHUTDOWN | SSL_RECEIVED_SHUTDOWN); rkttls_free(r.t); SSL_free(o.ssl);
}

int main(int argc, char **argv) {
    if (argc < 4) { fprintf(stderr, "usage: quic-openssl server.crt server.key ca.crt\n"); return 2; }
    cert_file = argv[1]; key_file = argv[2]; ca_file = argv[3];
    printf("quic-openssl: %s\n", OpenSSL_version(OPENSSL_VERSION));
    rkttls_ctx *cc = rkttls_ctx_new_client(ca_file, 1, "h3");
    rkttls_ctx *sc = rkttls_ctx_new_server(cert_file, key_file, "h3");
    if (rkttls_ctx_error(cc) || rkttls_ctx_error(sc)) { fprintf(stderr, "rkttls ctx\n"); return 2; }

    static const struct { const char *suite; int id; } suites[] = {
        { "TLS_AES_128_GCM_SHA256", 0x1301 }, { "TLS_AES_256_GCM_SHA384", 0x1302 }, { "TLS_CHACHA20_POLY1305_SHA256", 0x1303 } };
    for (int i = 0; i < 3; i++) {
        SSL_CTX *s = ossl_server_ctx(suites[i].suite, "X25519:P-256"); SSL_CTX_set_num_tickets(s, 0);
        char name[120]; snprintf(name, sizeof name, "rkttls client -> OpenSSL server, %s", suites[i].suite);
        rk_client_case(name, cc, s, suites[i].id, 0, 0); SSL_CTX_free(s);
    }
    { SSL_CTX *s = ossl_server_ctx(NULL, "X25519MLKEM768"); SSL_CTX_set_num_tickets(s, 0);
      rk_client_case("rkttls client -> OpenSSL server accepting only X25519MLKEM768: HelloRetryRequest", cc, s, 0, 1, 0); SSL_CTX_free(s); }
    {   // resumption with OpenSSL's ticket (a fresh client context so no older ticket is around)
        rkttls_ctx *cc2 = rkttls_ctx_new_client(ca_file, 1, "h3"); SSL_CTX *s = ossl_server_ctx(NULL, "X25519:P-256");
        rk_client_case("rkttls client -> OpenSSL server, full handshake, takes a ticket", cc2, s, 0, 0, 0);
        rk_client_case("rkttls client -> OpenSSL server, resumes with OpenSSL's ticket", cc2, s, 0, 0, 1);
        SSL_CTX_free(s); rkttls_ctx_free(cc2);
    }
    {   // 0-RTT with OpenSSL's ticket
        rkttls_ctx *cc2 = rkttls_ctx_new_client(ca_file, 1, "h3"); SSL_CTX *s = ossl_server_ctx(NULL, "X25519:P-256");
        rk_client_case_early("rkttls client -> OpenSSL server with 0-RTT on, takes a ticket", cc2, s, 0, 0, 0, 1, 0);
        rk_client_case_early("rkttls client -> OpenSSL server: 0-RTT with OpenSSL's ticket", cc2, s, 0, 0, 1, 1, 1);
        SSL_CTX_free(s); rkttls_ctx_free(cc2);
    }
    {
        SSL_CTX *c = SSL_CTX_new(TLS_client_method());
        SSL_CTX_load_verify_locations(c, ca_file, NULL); SSL_CTX_set_verify(c, SSL_VERIFY_PEER, NULL);
        SSL_CTX_set_session_cache_mode(c, SSL_SESS_CACHE_CLIENT);
        SSL_SESSION *sess = NULL;
        ossl_client_case("OpenSSL client -> rkttls server, verifies rkttls's certificate, takes a ticket", sc, c, &sess, 0, 0);
        ossl_client_case("OpenSSL client -> rkttls server, resumes with rkttls's ticket", sc, c, &sess, 1, 0);
        if (sess) SSL_SESSION_free(sess);
        SSL_CTX_free(c);
        // 0-RTT with rkttls's ticket (a server context of its own: rkttls_quic_set_early_data on the connection
        // decides whether its tickets allow 0-RTT)
        c = SSL_CTX_new(TLS_client_method());
        SSL_CTX_load_verify_locations(c, ca_file, NULL); SSL_CTX_set_verify(c, SSL_VERIFY_PEER, NULL);
        SSL_CTX_set_session_cache_mode(c, SSL_SESS_CACHE_CLIENT); sess = NULL;
        ossl_client_case_early("OpenSSL client -> rkttls server with 0-RTT on, takes a ticket", sc, c, &sess, 0, 0, 1, 0);
        ossl_client_case_early("OpenSSL client -> rkttls server: 0-RTT with rkttls's ticket", sc, c, &sess, 1, 0, 1, 1);
        if (sess) SSL_SESSION_free(sess);
        SSL_CTX_free(c);
        // a key share only for P-384, which rkttls does not support: rkttls asks for X25519
        c = SSL_CTX_new(TLS_client_method());
        SSL_CTX_load_verify_locations(c, ca_file, NULL); SSL_CTX_set_verify(c, SSL_VERIFY_PEER, NULL);
        SSL_CTX_set1_groups_list(c, "P-384:X25519"); sess = NULL;
        ossl_client_case("OpenSSL client with a P-384 key share -> rkttls server: HelloRetryRequest", sc, c, &sess, 0, 1);
        if (sess) SSL_SESSION_free(sess);
        SSL_CTX_free(c);
    }
    rkttls_ctx_free(cc); rkttls_ctx_free(sc);
    printf("quic-openssl: %d/%d cases ok\n", cases - failures, cases);
    return failures ? 1 : 0;
}
#endif
