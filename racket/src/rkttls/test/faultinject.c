// faultinject: make each allocation, and each randomness call, fail in turn and check that the
// library reports it. Linked against a copy of the library built with -DRKTTLS_FAULT_INJECTION,
// whose RK_* calls (src/rkttls_alloc.h) land in the hooks below, and with ASan/UBSan so that a
// write past a failed reservation or a use of a NULL buffer aborts the run.
//
// For each kind K in {alloc, random} and n = 1, 2, ...: the n-th call of kind K fails and one
// scenario runs: server and client contexts from PEM files (ALPN "h1"); a full handshake over a
// socketpair, 64 KiB echoed, close_notify; a second connection resuming from the cached ticket;
// a third connection whose client sends the X25519MLKEM768 share in its first ClientHello; then two
// QUIC-mode handshakes (R10) through the event queues in memory with 0-RTT on, the second resuming from the
// first with 0-RTT accepted.
// Verdict per run:
//   nothing injected, scenario ok          -> n is past the last call of kind K: K is done
//   injected, an API reported it           -> ok (NULL object, ctx error, RKTTLS_ERROR + message)
//   injected, scenario ok                  -> SWALLOWED: the library carried on after the failure
//   API failed with an empty message       -> SILENT
//   data differs / no resumption / no hybrid group -> CORRUPT
//   no progress within the iteration limit -> STALLED
#include "rkttls.h"
#include "rktcrypto.h"
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

// ---------------------------------------------------------------- hooks
enum { K_NONE, K_ALLOC, K_RANDOM };
static int fi_kind; static long fi_target, fi_count, fi_injected;
static int fi_hit(int kind) { if (fi_kind != kind || ++fi_count != fi_target) return 0; fi_injected++; return 1; }
void *rkttls_fi_malloc(size_t n) { return fi_hit(K_ALLOC) ? NULL : malloc(n); }
void *rkttls_fi_calloc(size_t k, size_t n) { return fi_hit(K_ALLOC) ? NULL : calloc(k, n); }
void *rkttls_fi_realloc(void *p, size_t n) { return fi_hit(K_ALLOC) ? NULL : realloc(p, n); }
char *rkttls_fi_strdup(const char *s) { return fi_hit(K_ALLOC) ? NULL : strdup(s); }
int rkttls_fi_random(unsigned char *b, intptr_t s, intptr_t e) { return fi_hit(K_RANDOM) ? 0 : rktcrypto_random_bytes(b, s, e); }

// ---------------------------------------------------------------- scenario
enum { V_OK, V_REPORTED, V_SILENT, V_CORRUPT, V_STALLED };
static const char *rname[] = { "ok", "reported", "SILENT", "CORRUPT", "STALLED" };
static char last_err[200];
static int note(const char *what, const char *msg) {
    int has = msg && *msg;
    snprintf(last_err, sizeof last_err, "%s: %s", what, has ? msg : "(empty message)");
    return has ? V_REPORTED : V_SILENT;
}
// a connection-level failure also records both endpoints' error codes: the endpoint where the failure
// was injected must report RKTTLS_E_NOMEM (allocation) or RKTTLS_E_RANDOM (randomness)
static int conn_err, conn_code[2];
static int cnote(const char *what, rkttls *who, rkttls *c, rkttls *s) {
    conn_err = 1; conn_code[0] = rkttls_error_code(c); conn_code[1] = rkttls_error_code(s);
    return note(what, rkttls_error_string(who));
}
static int fail(int r, const char *what) { snprintf(last_err, sizeof last_err, "%s", what); return r; }

static int mkpair(int fd[2]) {
    if (socketpair(AF_UNIX, SOCK_STREAM, 0, fd)) return -1;
    for (int i = 0; i < 2; i++) {
        fcntl(fd[i], F_SETFL, fcntl(fd[i], F_GETFL) | O_NONBLOCK);
#ifdef SO_NOSIGPIPE
        int one = 1; setsockopt(fd[i], SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof one);
#endif
    }
    return 0;
}
static short ev(int r) { return r == RKTTLS_WANT_WRITE ? POLLOUT : POLLIN; }
static void wait2(int fa, int ra, int fb, int rb) { struct pollfd p[2] = { { fa, ev(ra), 0 }, { fb, ev(rb), 0 } }; poll(p, 2, 50); }

static int handshake(rkttls *c, int fc, rkttls *s, int fs) {
    for (long i = 0; i < 20000; i++) {
        if (rkttls_handshake_done(c) && rkttls_handshake_done(s)) return V_OK;
        // P2 (review): a handshake call that returns OK must not have recorded an error (the endpoint where the
        // allocation failed has to report it itself, not only the peer through the alert)
        int rc = rkttls_handshake(c); if (rc == RKTTLS_ERROR) return cnote("client handshake", c, c, s);
        if (rc == RKTTLS_OK && rkttls_error_code(c)) return fail(V_CORRUPT, "client handshake returned OK after an error");
        int rs = rkttls_handshake(s); if (rs == RKTTLS_ERROR) return cnote("server handshake", s, c, s);
        if (rs == RKTTLS_OK && rkttls_error_code(s)) return fail(V_CORRUPT, "server handshake returned OK after an error");
        if (rc != RKTTLS_OK && rs != RKTTLS_OK) wait2(fc, rc, fs, rs);
    }
    return fail(V_STALLED, "handshake made no progress");
}

// client -> server -> client, n bytes; the client also consumes the server's NewSessionTicket here
static int echo(rkttls *c, int fc, rkttls *s, int fs, size_t n) {
    uint8_t *src = malloc(n), *mid = malloc(n), *got = malloc(n);   // harness memory: not hooked
    size_t sent = 0, at_s = 0, echoed = 0, back = 0; int r = V_OK;
    for (size_t i = 0; i < n; i++) src[i] = (uint8_t)(i * 2654435761u >> 13);
    long guard = 0;
    while (back < n) {
        if (++guard > 200000) { r = fail(V_STALLED, "echo made no progress"); break; }
        int progress = 0; long k;
        if (sent < n) { k = rkttls_write(c, src + sent, n - sent); if (k > 0) { sent += (size_t)k; progress = 1; } else if (k == RKTTLS_ERROR) { r = cnote("client write", c, c, s); break; } }
        k = rkttls_read(s, mid + at_s, n - at_s); if (k > 0) { at_s += (size_t)k; progress = 1; } else if (k == RKTTLS_ERROR || k == RKTTLS_CLOSED) { r = k == RKTTLS_CLOSED ? fail(V_CORRUPT, "server read: unexpected close") : cnote("server read", s, c, s); break; }
        if (echoed < at_s) { k = rkttls_write(s, mid + echoed, at_s - echoed); if (k > 0) { echoed += (size_t)k; progress = 1; } else if (k == RKTTLS_ERROR) { r = cnote("server write", s, c, s); break; } }
        k = rkttls_read(c, got + back, n - back); if (k > 0) { back += (size_t)k; progress = 1; } else if (k == RKTTLS_ERROR || k == RKTTLS_CLOSED) { r = k == RKTTLS_CLOSED ? fail(V_CORRUPT, "client read: unexpected close") : cnote("client read", c, c, s); break; }
        if (!progress) { struct pollfd p[2] = { { fc, POLLIN | POLLOUT, 0 }, { fs, POLLIN | POLLOUT, 0 } }; poll(p, 2, 50); }
    }
    if (r == V_OK && memcmp(src, got, n)) r = fail(V_CORRUPT, "echoed data differs");
    free(src); free(mid); free(got);
    return r;
}

static int closing(rkttls *c, rkttls *s, int fs) {
    int r = rkttls_shutdown(c); if (r == RKTTLS_ERROR) return cnote("client shutdown", c, c, s);
    for (long i = 0; i < 2000; i++) {
        uint8_t x[64]; long k = rkttls_read(s, x, sizeof x);
        if (k == RKTTLS_CLOSED) return V_OK;
        if (k == RKTTLS_ERROR) return cnote("server read at close", s, c, s);
        if (k > 0) return fail(V_CORRUPT, "data after the echo");
        struct pollfd p = { fs, POLLIN, 0 }; poll(&p, 1, 50);
    }
    return fail(V_STALLED, "close_notify not seen");
}

enum { PLAIN, RESUME, HYBRID };
static int connection(rkttls_ctx *sc, rkttls_ctx *cc, int kind) {
    int fd[2]; if (mkpair(fd)) return fail(V_STALLED, "socketpair failed");
    rkttls *s = rkttls_new(sc, fd[0], NULL), *c = rkttls_new(cc, fd[1], "localhost");
    int r;
    if (!s || !c) r = note("rkttls_new", "returned NULL");   // NULL is the documented failure result
    else if ((r = handshake(c, fd[1], s, fd[0])) != V_OK) {}
    else if (kind == RESUME && !rkttls_resumed(c)) r = fail(V_CORRUPT, "second connection did not resume");
    else if (kind == HYBRID && strcmp(rkttls_group_name(c), "X25519MLKEM768")) r = fail(V_CORRUPT, "hybrid group not negotiated");
    else if ((r = echo(c, fd[1], s, fd[0], 64 * 1024)) != V_OK) {}
    else r = closing(c, s, fd[0]);
    rkttls_free(c); rkttls_free(s); close(fd[0]); close(fd[1]);
    return r;
}

// QUIC mode (R10): each WRITE_DATA event goes straight to the other endpoint at its level
static int quic_connection(rkttls_ctx *sc, rkttls_ctx *cc, int kind) {
    static const uint8_t tp[] = { 0x01, 0x02, 0x40, 0x64 };
    rkttls *s = rkttls_new_quic(sc, NULL), *c = rkttls_new_quic(cc, "localhost"); int r = V_OK;
    if (!s || !c) r = note("rkttls_new_quic", "returned NULL");
    else if (rkttls_quic_set_transport_params(c, tp, sizeof tp) != RKTTLS_OK) r = cnote("QUIC client transport parameters", c, c, s);
    else if (rkttls_quic_set_transport_params(s, tp, sizeof tp) != RKTTLS_OK) r = cnote("QUIC server transport parameters", s, c, s);
    else if (rkttls_quic_set_early_data(c, 1) != RKTTLS_OK || rkttls_quic_set_early_data(s, 1) != RKTTLS_OK) r = cnote("QUIC 0-RTT on", c, c, s);
    else if (rkttls_quic_start(c) != RKTTLS_OK) r = cnote("QUIC client start", c, c, s);
    else {
        int done[2] = { 0, 0 }, accepted = 0;
        for (int round = 0; r == V_OK && round < 64; round++) {
            int moved = 0; rkttls_quic_event ev;
            for (int side = 0; side < 2 && r == V_OK; side++) {   // 0: client -> server, 1: server -> client
                rkttls *from = side ? s : c, *to = side ? c : s;
                while (r == V_OK && rkttls_quic_next_event(from, &ev)) {
                    if (ev.kind == RKTTLS_QEV_HANDSHAKE_DONE) { done[side] = 1; moved = 1; }
                    else if (ev.kind == RKTTLS_QEV_EARLY_DATA_ACCEPTED && side == 0) accepted = 1;
                    else if (ev.kind == RKTTLS_QEV_PEER_TRANSPORT_PARAMS && side == 0 && rkttls_quic_set_session_data(c, ev.data, ev.len) != RKTTLS_OK)
                        r = cnote("QUIC client session data", c, c, s);
                    else if (ev.kind == RKTTLS_QEV_WRITE_DATA) {
                        moved = 1;
                        if (rkttls_quic_input(to, ev.level, ev.data, ev.len) != RKTTLS_OK) r = cnote(side ? "QUIC client handshake" : "QUIC server handshake", to, c, s);
                    }
                }
            }
            if (!moved) break;
        }
        if (r == V_OK && !(done[0] && done[1])) r = fail(V_STALLED, "QUIC handshake made no progress");
        else if (r == V_OK && kind == RESUME && !rkttls_resumed(c)) r = fail(V_CORRUPT, "second QUIC connection did not resume");
        else if (r == V_OK && kind == RESUME && !accepted) r = fail(V_CORRUPT, "second QUIC connection: 0-RTT not accepted");
    }
    rkttls_free(c); rkttls_free(s);
    return r;
}

static char ca_pem[65536]; static size_t ca_pem_len;   // read once by main, outside the hooks
static int scenario(const char *crt, const char *key, const char *ca) {
    rkttls_ctx *sc = rkttls_ctx_new_server(crt, key, "h1");
    rkttls_ctx *cc = rkttls_ctx_new_client(ca, 1, "h1");
    rkttls_ctx *cq = rkttls_ctx_new_client(NULL, 1, "h1");   // anchors from memory (R3)
    long cq_added = cq ? rkttls_ctx_add_trust_pem(cq, ca_pem, ca_pem_len) : 0;
    const char *e; int r;
    if ((e = rkttls_ctx_error(sc))) r = note("server ctx", e);
    else if ((e = rkttls_ctx_error(cc))) r = note("client ctx", e);
    else if ((e = rkttls_ctx_error(cq))) r = note("client ctx (hybrid)", e);
    else if (cq_added != 1) r = note("client trust from memory", "add_trust_pem did not add the anchor");
    else {
        rkttls_ctx_set_pq_eager(cq, 1);
        if ((r = connection(sc, cc, PLAIN)) == V_OK && (r = connection(sc, cc, RESUME)) == V_OK && (r = connection(sc, cq, HYBRID)) == V_OK
            && (r = quic_connection(sc, cc, PLAIN)) == V_OK)
            r = quic_connection(sc, cc, RESUME);
    }
    rkttls_ctx_free(sc); rkttls_ctx_free(cc); rkttls_ctx_free(cq);
    return r;
}

// ---------------------------------------------------------------- driver
typedef struct { char msg[200]; long count; } tally_t;
static void tally_add(tally_t *t, int *nt, const char *m) {
    for (int i = 0; i < *nt; i++) if (!strcmp(t[i].msg, m)) { t[i].count++; return; }
    if (*nt < 64) { snprintf(t[*nt].msg, sizeof t[*nt].msg, "%s", m); t[*nt].count = 1; (*nt)++; }
}

int main(int argc, char **argv) {
    if (argc < 4) { fprintf(stderr, "usage: faultinject server.crt server.key ca.crt\n"); return 2; }
    signal(SIGPIPE, SIG_IGN);
    { FILE *f = fopen(argv[3], "rb"); if (!f) { perror(argv[3]); return 2; } ca_pem_len = fread(ca_pem, 1, sizeof ca_pem, f); fclose(f); }
    fi_kind = K_NONE;
    int r0 = scenario(argv[1], argv[2], argv[3]);
    if (r0 != V_OK) { printf("baseline (no injection) failed: %s: %s\n", rname[r0], last_err); return 1; }
    printf("baseline: 5 connections ok (full, resumed, X25519MLKEM768; QUIC full, QUIC resumed with 0-RTT)\n");
    int bad = 0;
    static const struct { int kind; const char *name; } kinds[] = { { K_ALLOC, "allocation" }, { K_RANDOM, "randomness" } };
    for (int ki = 0; ki < 2; ki++) {
        tally_t tally[64]; int nt = 0; long reported = 0;
        for (long n = 1; n < 100000; n++) {
            fi_kind = kinds[ki].kind; fi_target = n; fi_count = 0; fi_injected = 0; last_err[0] = 0; conn_err = 0;
            int r = scenario(argv[1], argv[2], argv[3]);
            long calls = fi_count, injected = fi_injected; fi_kind = K_NONE;
            if (!injected) {
                if (r == V_OK) { printf("%s: %ld calls per scenario; %ld failures injected, %ld reported\n", kinds[ki].name, calls, n - 1, reported); }
                else { printf("FAIL %s n=%ld: %s without an injected failure: %s\n", kinds[ki].name, n, rname[r], last_err); bad++; }
                break;
            }
            if (r == V_REPORTED) {
                int want = kinds[ki].kind == K_ALLOC ? RKTTLS_E_NOMEM : RKTTLS_E_RANDOM;
                if (conn_err && conn_code[0] != want && conn_code[1] != want) {
                    printf("FAIL %s call #%ld: error codes client %d / server %d, want %d on one side (%s)\n", kinds[ki].name, n, conn_code[0], conn_code[1], want, last_err);
                    bad++; continue;
                }
                reported++; tally_add(tally, &nt, last_err); continue;
            }
            printf("FAIL %s call #%ld: %s%s%s\n", kinds[ki].name, n, r == V_OK ? "SWALLOWED (scenario completed)" : rname[r], r == V_OK ? "" : ": ", r == V_OK ? "" : last_err);
            bad++;
        }
        for (int i = 0; i < nt; i++) printf("    %5ld x %s\n", tally[i].count, tally[i].msg);
    }
    printf("%s\n", bad ? "faultinject: FAILED" : "faultinject: all injected failures reported");
    return bad ? 1 : 0;
}
