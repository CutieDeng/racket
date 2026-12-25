// engine: two engine-mode endpoints (no sockets) joined by in-memory "wires". Ciphertext is
// delivered in pseudo-random chunk sizes, and one byte at a time during the handshake, so records
// and handshake messages are split across rkttls_input calls. Every call is checked against the
// engine contract: RKTTLS_WANT_READ only while the output buffer is empty (INTERFACE-REQUIREMENTS R1).
// Cases: full handshake, 4 MiB echo, close_notify vs end of input (R4), ticket resumption, X25519MLKEM768,
// a record cut short by end of input, input back-pressure (at most two records held), and contract C1
// (rkttls_write before the handshake completes fails with RKTTLS_E_STATE and sends nothing).
// R3: trust anchors handed over as PEM or DER bytes, none at all, unparsable ones counted, and the
// context refusing changes once a connection exists. A handshake message over the limit of the context.
// usage: engine server.crt server.key ca.crt
#include "rkttls.h"
#include "rktcrypto.h"
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static int cases, failures, contract_violations;
static void result(const char *name, const char *why, const char *detail) {
    cases++;
    if (why) { failures++; printf("FAIL %s: %s\n", name, why); }
    else printf("ok   %s%s%s%s\n", name, detail ? " (" : "", detail ? detail : "", detail ? ")" : "");
}
static uint32_t rng = 2463534242u;
static size_t rnd(size_t max) { rng ^= rng << 13; rng ^= rng >> 17; rng ^= rng << 5; return 1 + rng % max; }

typedef struct { uint8_t *p; size_t n, cap; } wire;
static void wire_from(rkttls *t, wire *w) {   // take everything the endpoint has queued
    while (rkttls_output_pending(t)) {
        if (w->n + 65536 > w->cap) { w->cap = (w->n + 65536) * 2; w->p = realloc(w->p, w->cap); }
        w->n += (size_t)rkttls_output(t, w->p + w->n, 65536);
    }
}
static void wire_to(wire *w, rkttls *t, size_t chunk) {   // hand at most `chunk` bytes to the endpoint
    size_t k = w->n < chunk ? w->n : chunk; if (!k) return;
    long taken = rkttls_input(t, w->p, k);
    if (taken > 0) { memmove(w->p, w->p + taken, w->n - (size_t)taken); w->n -= (size_t)taken; }
}
static int check(rkttls *t, int r) { if (r == RKTTLS_WANT_READ && rkttls_output_pending(t)) contract_violations++; return r; }

typedef struct { rkttls *c, *s; wire c2s, s2c; } link_t;
static void pump(link_t *k, size_t maxchunk) {
    wire_from(k->c, &k->c2s); wire_from(k->s, &k->s2c);
    wire_to(&k->c2s, k->s, rnd(maxchunk)); wire_to(&k->s2c, k->c, rnd(maxchunk));
}
static int handshake(link_t *k, size_t maxchunk) {
    for (long i = 0; i < 200000; i++) {
        int rc = check(k->c, rkttls_handshake(k->c)), rs = check(k->s, rkttls_handshake(k->s));
        if (rc == RKTTLS_ERROR || rs == RKTTLS_ERROR) return 0;
        if (rc == RKTTLS_OK && rs == RKTTLS_OK && !k->c2s.n && !k->s2c.n && !rkttls_output_pending(k->c) && !rkttls_output_pending(k->s)) return 1;
        pump(k, maxchunk);
    }
    return 0;
}
static int link_open(link_t *k, rkttls_ctx *sc, rkttls_ctx *cc, size_t maxchunk) {
    memset(k, 0, sizeof *k);
    k->s = rkttls_new_engine(sc, NULL); k->c = rkttls_new_engine(cc, "localhost");
    return k->s && k->c && handshake(k, maxchunk);
}
static void link_close(link_t *k) { rkttls_free(k->c); rkttls_free(k->s); free(k->c2s.p); free(k->s2c.p); }

// client -> server -> client, n bytes, random chunks up to maxchunk
static const char *echo(link_t *k, size_t n, size_t maxchunk) {
    uint8_t *src = malloc(n), *mid = malloc(n), *got = malloc(n); const char *why = NULL;
    for (size_t i = 0; i < n; i++) src[i] = (uint8_t)(i * 2654435761u >> 13);
    size_t sent = 0, at_s = 0, echoed = 0, back = 0;
    for (long i = 0; back < n; i++) {
        if (i > 10000000) { why = "no progress"; break; }
        long r;
        if (sent < n && (r = rkttls_write(k->c, src + sent, n - sent)) > 0) sent += (size_t)r; else if (sent < n && r == RKTTLS_ERROR) { why = "client write failed"; break; }
        r = check(k->s, (int)rkttls_read(k->s, mid + at_s, n - at_s)); if (r > 0) at_s += (size_t)r; else if (r == RKTTLS_ERROR || r == RKTTLS_CLOSED || r == RKTTLS_EOF) { why = "server read failed"; break; }
        if (echoed < at_s && (r = rkttls_write(k->s, mid + echoed, at_s - echoed)) > 0) echoed += (size_t)r; else if (echoed < at_s && r == RKTTLS_ERROR) { why = "server write failed"; break; }
        r = check(k->c, (int)rkttls_read(k->c, got + back, n - back)); if (r > 0) back += (size_t)r; else if (r == RKTTLS_ERROR || r == RKTTLS_CLOSED || r == RKTTLS_EOF) { why = "client read failed"; break; }
        pump(k, maxchunk);
    }
    if (!why && memcmp(src, got, n)) why = "echoed data differs";
    free(src); free(mid); free(got);
    return why;
}

// P5: stand-ins for rktcrypto_tls13_selftest (0 = pass, else the failing step)
extern int (*rkttls_test_tls13_selftest)(void);
static int st_pass(void) { return 0; }
static int st_step1(void) { return 1; }
static int st_step12(void) { return 12; }

// a ClientHello whose header names 2^24 - 1 bytes, sent for as long as the server takes it
static void handshake_limit_case(const char *cert, const char *key) {
    rkttls_ctx *sc = rkttls_ctx_new_server(cert, key, NULL); rkttls *s = rkttls_new_engine(sc, NULL); char why[120] = "";
    static uint8_t rec[5 + 16384]; rec[0] = 22; rec[1] = 3; rec[2] = 1; rec[3] = 0x40; size_t sent = 0; int r = RKTTLS_WANT_READ;
    for (int i = 0; i < 1000 && r == RKTTLS_WANT_READ; i++) {
        memset(rec + 5, 0, 4); if (!i) { rec[5] = 1; rec[6] = rec[7] = rec[8] = 0xff; }
        for (size_t at = 0; at < sizeof rec && r == RKTTLS_WANT_READ; r = rkttls_handshake(s)) { long k = rkttls_input(s, rec + at, sizeof rec - at); if (k < 0) break; at += (size_t)k; sent += (size_t)k; }
    }
    if (r != RKTTLS_ERROR || rkttls_alert_sent(s) != 50) snprintf(why, sizeof why, "rc %d, alert %d after %zu bytes", r, rkttls_alert_sent(s), sent);
    else if (sent > sizeof rec) snprintf(why, sizeof why, "refused only after %zu bytes", sent);
    result("ClientHello of 2^24 - 1 bytes -> decode_error with its first record", why[0] ? why : NULL, NULL);
    rkttls_free(s); rkttls_ctx_free(sc);
}

int main(int argc, char **argv) {
    if (argc < 4) { fprintf(stderr, "usage: engine server.crt server.key ca.crt\n"); return 2; }
    rkttls_ctx *sc = rkttls_ctx_new_server(argv[1], argv[2], "h1"), *cc = rkttls_ctx_new_client(argv[3], 1, "h1"), *cq = rkttls_ctx_new_client(argv[3], 1, "h1");
    if (rkttls_ctx_error(sc) || rkttls_ctx_error(cc) || rkttls_ctx_error(cq)) { fprintf(stderr, "ctx error\n"); return 2; }
    rkttls_ctx_set_pq_eager(cq, 1);
    link_t k; char d[200]; static char d_[200];
    handshake_limit_case(argv[1], argv[2]);

    if (!link_open(&k, sc, cc, 1)) result("handshake, one byte per rkttls_input", rkttls_error_string(k.c)[0] ? rkttls_error_string(k.c) : rkttls_error_string(k.s), NULL);
    else {
        snprintf(d, sizeof d, "%s, %s, alpn %s", rkttls_cipher_name(k.c), rkttls_group_name(k.c), rkttls_alpn_selected(k.c));
        result("handshake, one byte per rkttls_input", NULL, d);
        const char *why = echo(&k, 64 * 1024, 1);
        result("64 KiB echo, one byte per rkttls_input", why, NULL);
        why = echo(&k, 4u << 20, 20000);
        result("4 MiB echo, chunks of 1..20000 bytes", why, NULL);
        int r = rkttls_shutdown(k.c), closed = 0;
        for (int i = 0; i < 1000 && !closed; i++) {
            pump(&k, 1000);
            uint8_t x[16]; long g = rkttls_read(k.s, x, sizeof x);
            if (g == RKTTLS_CLOSED) closed = 1; else if (g == RKTTLS_ERROR || g > 0) break;
        }
        result("close_notify -> RKTTLS_CLOSED", r == RKTTLS_ERROR ? "shutdown failed" : !closed ? "server did not see close_notify"
               : rkttls_peer_close_notify(k.s) != 1 || rkttls_alert_received(k.s) != 0 ? "peer_close_notify / alert_received not set" : NULL, NULL);
    }
    link_close(&k);

    if (!link_open(&k, sc, cc, 300)) result("resumed handshake", "handshake failed", NULL);
    else result("resumed handshake", rkttls_resumed(k.c) ? NULL : "did not resume", NULL);
    link_close(&k);

    if (!link_open(&k, sc, cq, 700)) result("X25519MLKEM768 handshake", "handshake failed", NULL);
    else result("X25519MLKEM768 handshake", strcmp(rkttls_group_name(k.c), "X25519MLKEM768") ? "other group negotiated" : NULL, NULL);
    link_close(&k);

    // a record cut short: the server has sent data, the client gets only part of it, then end of input
    if (!link_open(&k, sc, cc, 5000)) result("end of input inside a record", "handshake failed", NULL);
    else {
        uint8_t msg[100] = { 0 }, x[200]; rkttls_write(k.s, msg, sizeof msg); wire_from(k.s, &k.s2c);
        rkttls_input(k.c, k.s2c.p, 20); rkttls_input_eof(k.c);
        long g = RKTTLS_WANT_READ; for (int i = 0; i < 10 && g != RKTTLS_ERROR && g != RKTTLS_CLOSED; i++) g = rkttls_read(k.c, x, sizeof x);
        result("end of input inside a record", g == RKTTLS_ERROR && strstr(rkttls_error_string(k.c), "EOF inside a record") && rkttls_error_code(k.c) == RKTTLS_E_IO ? NULL : "not reported as RKTTLS_E_IO", rkttls_error_string(k.c));
    }
    link_close(&k);

    // R4: the transport ends at a record boundary without close_notify
    if (!link_open(&k, sc, cc, 5000)) result("end of input without close_notify -> RKTTLS_EOF", "handshake failed", NULL);
    else {
        uint8_t msg[100] = { 0 }, x[200]; rkttls_write(k.s, msg, sizeof msg); wire_from(k.s, &k.s2c);
        while (k.s2c.n) wire_to(&k.s2c, k.c, 100000);
        rkttls_input_eof(k.c);
        long got = 0, g = 0; for (int i = 0; i < 10 && (g = rkttls_read(k.c, x, sizeof x)) > 0; i++) got += g;
        result("end of input without close_notify -> RKTTLS_EOF", got == 100 && g == RKTTLS_EOF && !rkttls_peer_close_notify(k.c) ? NULL : "not RKTTLS_EOF after the data", NULL);
    }
    link_close(&k);

    // C1: no application data before the handshake completes; the connection stays usable
    {
        const char *name = "C1  rkttls_write before and during the handshake";
        memset(&k, 0, sizeof k);
        k.s = rkttls_new_engine(sc, NULL); k.c = rkttls_new_engine(cc, "localhost");
        const char *why = NULL;
        if (rkttls_write(k.c, "x", 1) != RKTTLS_ERROR || rkttls_error_code(k.c) != RKTTLS_E_STATE || rkttls_output_pending(k.c)) why = "write before the handshake not refused";
        else if (rkttls_handshake(k.c) != RKTTLS_WANT_WRITE) why = "handshake did not start after the refused write";
        else {
            wire_from(k.c, &k.c2s); size_t sent_before = k.c2s.n;
            if (rkttls_write(k.c, "x", 1) != RKTTLS_ERROR || rkttls_error_code(k.c) != RKTTLS_E_STATE || rkttls_output_pending(k.c)) why = "write during the handshake not refused";
            else if (!handshake(&k, 1000)) why = "handshake failed after the refused writes";
            else if ((why = echo(&k, 1000, 1000)) == NULL && k.c2s.n != 0) why = "stray output";
            (void)sent_before;
        }
        result(name, why, why ? NULL : "RKTTLS_E_STATE, nothing queued, handshake and echo then succeed");
        link_close(&k);
    }

    // back-pressure: with nothing processed, rkttls_input takes at most two records' worth
    if (!link_open(&k, sc, cc, 5000)) result("input back-pressure", "handshake failed", NULL);
    else {
        static uint8_t big[200000]; long total = 0, t;
        while ((t = rkttls_input(k.c, big, sizeof big)) > 0) total += t;
        snprintf(d, sizeof d, "%ld bytes taken before processing", total);
        result("input back-pressure", total > 0 && total <= 2 * (5 + 16384 + 256) ? NULL : "unbounded input", d);
    }
    link_close(&k);

    // R3: trust anchors from memory
    {
        static char pem[65536]; size_t pl = 0; FILE *f = fopen(argv[3], "rb"); if (f) { pl = fread(pem, 1, sizeof pem - 1, f); fclose(f); }
        static uint8_t der[16384]; intptr_t dl = 0;
        const char *b = strstr(pem, "-----BEGIN CERTIFICATE-----"), *e = b ? strstr(b, "-----END CERTIFICATE-----") : NULL;
        if (b && e) { b += strlen("-----BEGIN CERTIFICATE-----"); dl = rktcrypto_base64_decode((const uint8_t *)b, (intptr_t)(e - b), der); }
        rkttls_ctx *cm = rkttls_ctx_new_client(NULL, 1, "h1"), *cd = rkttls_ctx_new_client(NULL, 1, "h1"), *cn = rkttls_ctx_new_client(NULL, 1, "h1"), *cg = rkttls_ctx_new_client(NULL, 1, NULL);
        long added = rkttls_ctx_add_trust_pem(cm, pem, pl);
        if (added != 1 || !link_open(&k, sc, cm, 3000)) result("R3  trust anchor from PEM bytes", added != 1 ? "add_trust_pem did not add one certificate" : rkttls_error_string(k.c), NULL);
        else result("R3  trust anchor from PEM bytes", NULL, "chain verified");
        long late = rkttls_ctx_add_trust_pem(cm, pem, pl);
        result("R3  context read-only after the first connection", late == -1 && rkttls_ctx_trust_count(cm) == 1 ? NULL : "anchor added after rkttls_new", NULL);
        link_close(&k);
        int d = dl > 0 ? rkttls_ctx_add_trust_der(cd, der, (size_t)dl) : -2;
        if (d != 1 || !link_open(&k, sc, cd, 3000)) result("R3  trust anchor from DER bytes", d != 1 ? "add_trust_der failed" : rkttls_error_string(k.c), NULL);
        else result("R3  trust anchor from DER bytes", NULL, "chain verified");
        link_close(&k);
        int ok = link_open(&k, sc, cn, 3000);
        result("R3  verification with no trust anchor", ok ? "handshake succeeded" : rkttls_error_code(k.c) == RKTTLS_E_CERT_UNTRUSTED ? NULL : "wrong error code", rkttls_error_string(k.c));
        link_close(&k);
        static const char bogus[] = "-----BEGIN CERTIFICATE-----\nMIIBAAAA\n-----END CERTIFICATE-----\n";
        static char mixed[70000]; size_t ml = (size_t)snprintf(mixed, sizeof mixed, "%s%.*s", bogus, (int)pl, pem);
        long a1 = rkttls_ctx_add_trust_pem(cg, mixed, ml); int a2 = rkttls_ctx_add_trust_der(cg, (const uint8_t *)"\x30\x03\x02\x01\x01", 5);
        snprintf(d_, sizeof d_, "added %ld, garbage DER %d, count %ld, skipped %ld", a1, a2, rkttls_ctx_trust_count(cg), rkttls_ctx_trust_skipped(cg));
        result("R3  unparsable certificates skipped and counted", a1 == 1 && a2 == 0 && rkttls_ctx_trust_count(cg) == 1 && rkttls_ctx_trust_skipped(cg) == 2 ? NULL : d_, d_);
        rkttls_ctx_free(cm); rkttls_ctx_free(cd); rkttls_ctx_free(cn); rkttls_ctx_free(cg);
        // X5: a block whose base64 does not decode is skipped and counted, and the blocks after it still load
        rkttls_ctx *cb = rkttls_ctx_new_client(NULL, 1, NULL), *ce = rkttls_ctx_new_client(NULL, 1, NULL);
        static const char badb64[] = "-----BEGIN CERTIFICATE-----\n!!!!\n-----END CERTIFICATE-----\n";
        static char seq[140000]; size_t sl = (size_t)snprintf(seq, sizeof seq, "%.*s%s%.*s%.*s", (int)pl, pem, badb64, (int)pl, pem, (int)pl, pem);
        long b1 = rkttls_ctx_add_trust_pem(cb, seq, sl);
        snprintf(d_, sizeof d_, "added %ld, count %ld, skipped %ld", b1, rkttls_ctx_trust_count(cb), rkttls_ctx_trust_skipped(cb));
        result("X5  PEM block that does not decode: skipped, counted, later blocks loaded", b1 == 3 && rkttls_ctx_trust_skipped(cb) == 1 ? NULL : d_, d_);
        // X6: END marker inside the BEGIN line: no huge allocation, no lasting error, the next call still works
        static const char endin[] = "-----BEGIN CERTIFICATE-----END CERTIFICATE-----\n";
        long e1 = rkttls_ctx_add_trust_pem(ce, endin, sizeof endin - 1);
        long e2 = rkttls_ctx_add_trust_pem(ce, pem, pl);
        snprintf(d_, sizeof d_, "first %ld, then %ld, ctx error %s", e1, e2, rkttls_ctx_error(ce) ? rkttls_ctx_error(ce) : "none");
        result("X6  END marker inside the BEGIN line", e1 == 0 && e2 == 1 && !rkttls_ctx_error(ce) ? NULL : d_, d_);
        rkttls_ctx_free(cb); rkttls_ctx_free(ce);
    }

    // R3 (review): a server context from PEM bytes in memory, and a second certificate added from memory
    {
        static char chain[65536], key[16384], oc[65536], ok_[16384]; size_t cl = 0, kl = 0, ocl = 0, okl = 0; FILE *f;
        if ((f = fopen(argv[1], "rb"))) { cl = fread(chain, 1, sizeof chain, f); fclose(f); }
        if ((f = fopen(argv[2], "rb"))) { kl = fread(key, 1, sizeof key, f); fclose(f); }
        char other_crt[512], other_key[512]; snprintf(other_crt, sizeof other_crt, "%.*s/other.crt", (int)(strrchr(argv[1], '/') - argv[1]), argv[1]);
        snprintf(other_key, sizeof other_key, "%.*s/other.key", (int)(strrchr(argv[1], '/') - argv[1]), argv[1]);
        if ((f = fopen(other_crt, "rb"))) { ocl = fread(oc, 1, sizeof oc, f); fclose(f); }
        if ((f = fopen(other_key, "rb"))) { okl = fread(ok_, 1, sizeof ok_, f); fclose(f); }
        rkttls_ctx *sm = rkttls_ctx_new_server_pem(chain, cl, key, kl, "h1");
        int added = sm && !rkttls_ctx_error(sm) ? rkttls_ctx_add_cert_pem(sm, oc, ocl, ok_, okl) : 0;
        if (!sm || rkttls_ctx_error(sm) || !added) result("R3  server context from PEM bytes", sm && rkttls_ctx_error(sm) ? rkttls_ctx_error(sm) : "not created", NULL);
        else if (!link_open(&k, sm, cc, 3000)) result("R3  server context from PEM bytes", rkttls_error_string(k.c), NULL);
        else result("R3  server context from PEM bytes", NULL, "handshake ok");
        link_close(&k);
        rkttls_ctx *sb = rkttls_ctx_new_server_pem(chain, cl, "-----BEGIN PRIVATE KEY-----\nAAAA\n-----END PRIVATE KEY-----\n", 58, NULL);
        result("R3  unusable key in memory refused", sb && rkttls_ctx_error(sb) ? NULL : "accepted", sb ? rkttls_ctx_error(sb) : NULL);
        rkttls_ctx_free(sm); rkttls_ctx_free(sb);
    }

    // P1 (review): a 255-byte ALPN protocol name works end to end (ASan build: no overflow of the selected name);
    // a 256-byte name, an empty name and an empty list are refused when the context is made
    {
        static char a255[256], a256[257]; memset(a255, 'p', 255); memset(a256, 'q', 256);
        rkttls_ctx *s1 = rkttls_ctx_new_server(argv[1], argv[2], a255), *c1 = rkttls_ctx_new_client(argv[3], 1, a255);
        if (rkttls_ctx_error(s1) || rkttls_ctx_error(c1)) result("P1  255-byte ALPN name", rkttls_ctx_error(s1) ? rkttls_ctx_error(s1) : rkttls_ctx_error(c1), NULL);
        else if (!link_open(&k, s1, c1, 3000)) result("P1  255-byte ALPN name", rkttls_error_string(k.c), NULL);
        else result("P1  255-byte ALPN name", strcmp(rkttls_alpn_selected(k.c), a255) || strcmp(rkttls_alpn_selected(k.s), a255) ? "selected name differs" : NULL, "selected on both ends");
        link_close(&k);
        static const char *bad[] = { a256, "h2,,http/1.1", "", ",h2" };
        int refused = 0; char why[160] = "";
        for (int i = 0; i < 4; i++) {
            rkttls_ctx *sb = rkttls_ctx_new_server(argv[1], argv[2], bad[i]), *cb = rkttls_ctx_new_client(NULL, 0, bad[i]);
            if (rkttls_ctx_error(sb) && rkttls_ctx_error(cb)) refused++; else if (!why[0]) snprintf(why, sizeof why, "list %d accepted", i);
            rkttls_ctx_free(sb); rkttls_ctx_free(cb);
        }
        result("P1  invalid ALPN lists refused by both constructors", refused == 4 ? NULL : why, NULL);
        rkttls_ctx_free(s1); rkttls_ctx_free(c1);
    }

    // P4 (review): verification without a server name fails before anything is sent; without verification it proceeds
    {
        rkttls_ctx *cv = rkttls_ctx_new_client(argv[3], 1, NULL), *cnv = rkttls_ctx_new_client(NULL, 0, NULL);
        rkttls *t = rkttls_new_engine(cv, NULL); int r = rkttls_handshake(t);
        snprintf(d_, sizeof d_, "rc %d, code %d, %zu bytes queued: %s", r, rkttls_error_code(t), rkttls_output_pending(t), rkttls_error_string(t));
        result("P4  verification with no server name", r == RKTTLS_ERROR && rkttls_error_code(t) == RKTTLS_E_CERT_HOSTNAME && rkttls_output_pending(t) == 0 ? NULL : d_, d_);
        rkttls_free(t);
        t = rkttls_new_engine(cnv, NULL); r = rkttls_handshake(t);
        result("ok  no verification, no server name: ClientHello sent", r == RKTTLS_WANT_WRITE && rkttls_output_pending(t) > 0 ? NULL : "no ClientHello", NULL);
        rkttls_free(t); rkttls_ctx_free(cv); rkttls_ctx_free(cnv);
    }

    // P5 (review): rkttls_selftest fails when any step of rktcrypto_tls13_selftest fails (it returns the step number)
    {
        int (*orig)(void) = rkttls_test_tls13_selftest; int verdict[3];
        rkttls_test_tls13_selftest = st_pass; verdict[0] = rkttls_selftest();
        rkttls_test_tls13_selftest = st_step1; verdict[1] = rkttls_selftest();
        rkttls_test_tls13_selftest = st_step12; verdict[2] = rkttls_selftest();
        rkttls_test_tls13_selftest = orig;
        snprintf(d_, sizeof d_, "pass -> %d, step 1 fails -> %d, step 12 fails -> %d", verdict[0], verdict[1], verdict[2]);
        result("P5  selftest verdict follows the tls13 selftest", verdict[0] == 1 && verdict[1] == 0 && verdict[2] == 0 ? NULL : d_, d_);
    }

    result("contract: WANT_READ only with an empty output buffer", contract_violations ? "violated" : NULL, NULL);
    rkttls_ctx_free(sc); rkttls_ctx_free(cc); rkttls_ctx_free(cq);
    printf("engine: %d/%d cases ok\n", cases - failures, cases);
    return failures ? 1 : 0;
}
