// negative: feed rkttls non-conforming handshake input and check that each case is rejected with
// the expected error and alert (ROADMAP §2 #7-#13; Phase 1 item 4). Two kinds of cases:
//   fake peer:   one end of a socketpair is an rkttls endpoint, the other is this program, which
//                writes hand-built plaintext records (ClientHello, ServerHello, HelloRetryRequest)
//                and reads the endpoint's reply; the alert is checked while it is still unencrypted.
//   two engines: rkttls on both ends; the test-only rkttls_test_send_raw (-DRKTTLS_TESTING) injects
//                a record a conforming peer never sends, and the alert is seen as "peer alert N".
//   certificate paths and tickets: two rkttls endpoints over a test PKI from test/mkpki.sh (#14 #15 #16 #18).
// usage: negative CERTS_DIR PKI_DIR    (CERTS_DIR = test/certs; PKI_DIR = output of test/mkpki.sh)
#include "rkttls.h"
#include "rktcrypto.h"
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

int rkttls_test_send_raw(rkttls *t, int type, const void *data, size_t n);
int rkttls_test_request_key_update(rkttls *t);
int rkttls_test_cache_alias(rkttls_ctx *c, const char *from, const char *to);
void rkttls_test_client_no_rsl(rkttls_ctx *c, int on);
int rkttls_test_ee_ext_seen(const rkttls *t, int ext);

enum { A_UNEXPECTED_MESSAGE = 10, A_RECORD_OVERFLOW = 22, A_ILLEGAL_PARAMETER = 47, A_DECODE_ERROR = 50, A_NO_APPLICATION_PROTOCOL = 120 };
enum { G_P256 = 0x0017, G_X25519 = 0x001d, G_X448 = 0x001e, G_MLKEM = 0x11ec };
static const uint8_t HRR_RANDOM[32] = { 0xCF,0x21,0xAD,0x74,0xE5,0x9A,0x61,0x11,0xBE,0x1D,0x8C,0x02,0x1E,0x65,0xB8,0x91,
                                        0xC2,0xA2,0x11,0x16,0x7A,0xBB,0x8C,0x5E,0x07,0x9E,0x09,0xE2,0xC8,0xA8,0x33,0x9C };
static int cases, failures;
static uint8_t x25519_pub[32];   // a valid X25519 public key for the fake peer's shares

static void result(const char *name, const char *why, const char *detail) {
    cases++;
    if (why) { failures++; printf("FAIL %s: %s\n", name, why); }
    else printf("ok   %s%s%s%s\n", name, detail ? " (" : "", detail ? detail : "", detail ? ")" : "");
}

// ---------------------------------------------------------------- byte builder
typedef struct { uint8_t b[16384]; size_t n; } bb;
static void b8(bb *x, unsigned v) { x->b[x->n++] = (uint8_t)v; }
static void b16(bb *x, unsigned v) { b8(x, v >> 8); b8(x, v); }
static void b24(bb *x, unsigned v) { b8(x, v >> 16); b8(x, v >> 8); b8(x, v); }
static void bput(bb *x, const void *p, size_t n) { memcpy(x->b + x->n, p, n); x->n += n; }
static size_t mark16(bb *x) { size_t at = x->n; b16(x, 0); return at; }
static void fix16(bb *x, size_t at) { size_t v = x->n - at - 2; x->b[at] = (uint8_t)(v >> 8); x->b[at + 1] = (uint8_t)v; }
static size_t mark24(bb *x) { size_t at = x->n; b24(x, 0); return at; }
static void fix24(bb *x, size_t at) { size_t v = x->n - at - 3; x->b[at] = (uint8_t)(v >> 16); x->b[at + 1] = (uint8_t)(v >> 8); x->b[at + 2] = (uint8_t)v; }
static void ext(bb *x, unsigned type, const bb *body) { b16(x, type); b16(x, (unsigned)body->n); bput(x, body->b, body->n); }
static unsigned rd16(const uint8_t *p) { return (unsigned)p[0] << 8 | p[1]; }

// ---------------------------------------------------------------- sockets and records
static int pair(int fd[2]) {
    if (socketpair(AF_UNIX, SOCK_STREAM, 0, fd)) return 0;
    for (int i = 0; i < 2; i++) {
        fcntl(fd[i], F_SETFL, fcntl(fd[i], F_GETFL) | O_NONBLOCK);
#ifdef SO_NOSIGPIPE
        int one = 1; setsockopt(fd[i], SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof one);
#endif
    }
    return 1;
}
static int wait_fd(int fd, short ev, int ms) { struct pollfd p = { fd, ev, 0 }; return poll(&p, 1, ms) > 0; }
static int send_all(int fd, const uint8_t *p, size_t n) {
    while (n) {
        ssize_t w = write(fd, p, n);
        if (w > 0) { p += w; n -= (size_t)w; continue; }
        if (w < 0 && errno == EAGAIN && wait_fd(fd, POLLOUT, 1000)) continue;
        return 0;
    }
    return 1;
}
static int send_rec(int fd, int type, const uint8_t *body, size_t n) {
    uint8_t h[5] = { (uint8_t)type, 3, 3, (uint8_t)(n >> 8), (uint8_t)n };
    return send_all(fd, h, 5) && send_all(fd, body, n);
}
static int recv_n(int fd, uint8_t *p, size_t n) {
    while (n) {
        ssize_t r = read(fd, p, n);
        if (r > 0) { p += r; n -= (size_t)r; continue; }
        if (r < 0 && errno == EAGAIN && wait_fd(fd, POLLIN, 1000)) continue;
        return 0;
    }
    return 1;
}
typedef struct { int type; uint8_t body[20000]; size_t n; } rec_t;
static rec_t R;   // the record most recently read by the fake peer
static int recv_rec(int fd) {
    uint8_t h[5]; if (!recv_n(fd, h, 5)) return 0;
    R.type = h[0]; R.n = (size_t)h[3] << 8 | h[4];
    return R.n <= sizeof R.body && recv_n(fd, R.body, R.n);
}
static int recv_rec_skip_ccs(int fd) { do { if (!recv_rec(fd)) return 0; } while (R.type == 20); return 1; }

// run the rkttls endpoint until it needs input or fails
static int pump(rkttls *t, int fd) {
    int r = RKTTLS_WANT_WRITE;
    for (int k = 0; k < 200 && r == RKTTLS_WANT_WRITE; k++) { r = rkttls_handshake(t); if (r == RKTTLS_WANT_WRITE) wait_fd(fd, POLLOUT, 100); }
    return r;
}
// the endpoint must fail with `msg` in its error string; the fake peer must then read alert `alert`
static void expect_reject(const char *name, rkttls *t, int peer_fd, int r, const char *msg, int alert) {
    char why[300] = "";
    if (r != RKTTLS_ERROR) snprintf(why, sizeof why, "endpoint returned %d, not RKTTLS_ERROR", r);
    else if (!strstr(rkttls_error_string(t), msg)) snprintf(why, sizeof why, "error \"%s\" lacks \"%s\"", rkttls_error_string(t), msg);
    else if (!recv_rec_skip_ccs(peer_fd)) snprintf(why, sizeof why, "no alert record after \"%s\"", rkttls_error_string(t));
    else if (R.type != 21 || R.n != 2 || R.body[1] != alert)
        snprintf(why, sizeof why, "record type %d alert %d, want alert %d", R.type, R.n == 2 ? R.body[1] : -1, alert);
    else if (rkttls_alert_sent(t) != alert) snprintf(why, sizeof why, "rkttls_alert_sent %d, want %d", rkttls_alert_sent(t), alert);
    else if (rkttls_error_code(t) != (alert == A_NO_APPLICATION_PROTOCOL ? RKTTLS_E_ALPN : RKTTLS_E_PROTOCOL))
        snprintf(why, sizeof why, "rkttls_error_code %d", rkttls_error_code(t));
    char detail[200]; snprintf(detail, sizeof detail, "%s; alert %d", rkttls_error_string(t), alert);
    result(name, why[0] ? why : NULL, detail);
}

// ---------------------------------------------------------------- fake server: ClientHello in, ServerHello out
typedef struct { uint8_t sid[32]; size_t sid_len; int has_psk, has_sni; uint8_t cookie[64]; size_t cookie_len; uint8_t ks[4096]; size_t ks_len; } chinfo;
static int read_client_hello(int fd, chinfo *ci) {
    if (!recv_rec_skip_ccs(fd) || R.type != 22 || R.n < 4 || R.body[0] != 1) return 0;
    const uint8_t *p = R.body + 4; size_t i = 2 + 32;
    memset(ci, 0, sizeof *ci);
    ci->sid_len = p[i]; memcpy(ci->sid, p + i + 1, ci->sid_len); i += 1 + ci->sid_len;
    i += 2 + rd16(p + i); i += 1 + p[i];
    size_t end = i + 2 + rd16(p + i); i += 2;
    while (i + 4 <= end) {
        unsigned et = rd16(p + i), ln = rd16(p + i + 2); i += 4;
        if (et == 41) ci->has_psk = 1;
        if (et == 0) ci->has_sni = 1;
        if (et == 44 && ln >= 2 && ln - 2 <= sizeof ci->cookie) { ci->cookie_len = ln - 2; memcpy(ci->cookie, p + i + 2, ci->cookie_len); }
        if (et == 51 && ln <= sizeof ci->ks) { memcpy(ci->ks, p + i, ln); ci->ks_len = ln; }
        i += ln;
    }
    return 1;
}
typedef struct {
    int hrr, group;                    // HRR: selected group (0 = none); ServerHello: server share group (X25519 only)
    const uint8_t *sid; size_t sid_len;
    const uint8_t *cookie; size_t cookie_len;
    int dup_versions, trailing;        // supported_versions twice; bytes after the extension list
} shopts;
static void build_sh(bb *m, const shopts *o) {
    b8(m, 2); size_t L = mark24(m); b16(m, 0x0303);
    if (o->hrr) bput(m, HRR_RANDOM, 32); else { uint8_t rnd[32]; rktcrypto_random_bytes(rnd, 0, 32); bput(m, rnd, 32); }
    b8(m, (unsigned)o->sid_len); bput(m, o->sid, o->sid_len); b16(m, 0x1301); b8(m, 0);
    size_t E = mark16(m); bb e;
    e.n = 0; b16(&e, 0x0304); ext(m, 43, &e); if (o->dup_versions) ext(m, 43, &e);
    if (o->group) { e.n = 0; b16(&e, (unsigned)o->group); if (!o->hrr) { b16(&e, 32); bput(&e, x25519_pub, 32); } ext(m, 51, &e); }
    if (o->cookie) { e.n = 0; b16(&e, (unsigned)o->cookie_len); bput(&e, o->cookie, o->cookie_len); ext(m, 44, &e); }
    for (int k = 0; k < o->trailing; k++) b8(m, 0);
    fix16(m, E); fix24(m, L);
}

typedef void (*client_fake)(const char *name, rkttls *c, int cfd, int fd);
static void client_case(const char *name, rkttls_ctx *cc, client_fake fake) {
    int fd[2]; if (!pair(fd)) { result(name, "socketpair failed", NULL); return; }
    rkttls *c = rkttls_new(cc, fd[0], "localhost");
    int r = pump(c, fd[0]);
    if (r != RKTTLS_WANT_READ) result(name, "client did not send its ClientHello", NULL);
    else fake(name, c, fd[0], fd[1]);
    rkttls_free(c); close(fd[0]); close(fd[1]);
}
static void sh_reply(int fd, const chinfo *ci, shopts o) { bb m; m.n = 0; if (!o.sid) { o.sid = ci->sid; o.sid_len = ci->sid_len; } build_sh(&m, &o); send_rec(fd, 22, m.b, m.n); }

static void c_sid_echo(const char *name, rkttls *c, int cfd, int fd) {    // #7
    chinfo ci; read_client_hello(fd, &ci); uint8_t sid[32]; memcpy(sid, ci.sid, 32); sid[0] ^= 1;
    sh_reply(fd, &ci, (shopts){ .group = G_X25519, .sid = sid, .sid_len = 32 });
    expect_reject(name, c, fd, pump(c, cfd), "legacy_session_id_echo", A_ILLEGAL_PARAMETER);
}
static void c_dup_ext(const char *name, rkttls *c, int cfd, int fd) {     // #8
    chinfo ci; read_client_hello(fd, &ci); sh_reply(fd, &ci, (shopts){ .group = G_X25519, .dup_versions = 1 });
    expect_reject(name, c, fd, pump(c, cfd), "duplicate extension", A_ILLEGAL_PARAMETER);
}
static void c_trailing(const char *name, rkttls *c, int cfd, int fd) {    // #8, extension block framing
    chinfo ci; read_client_hello(fd, &ci); sh_reply(fd, &ci, (shopts){ .group = G_X25519, .trailing = 2 });
    expect_reject(name, c, fd, pump(c, cfd), "trailing bytes", A_DECODE_ERROR);
}
static void c_sh_spans_key_change(const char *name, rkttls *c, int cfd, int fd) {   // #10
    chinfo ci; read_client_hello(fd, &ci);
    bb m; m.n = 0; shopts o = { .group = G_X25519, .sid = ci.sid, .sid_len = ci.sid_len }; build_sh(&m, &o);
    b8(&m, 8); b8(&m, 0); b8(&m, 0); b8(&m, 2);   // the start of an EncryptedExtensions header in the same record
    send_rec(fd, 22, m.b, m.n);
    expect_reject(name, c, fd, pump(c, cfd), "precedes a key change", A_UNEXPECTED_MESSAGE);
}
static void c_hrr_same_group(const char *name, rkttls *c, int cfd, int fd) {   // #12: the client already sent an X25519 share
    chinfo ci; read_client_hello(fd, &ci); sh_reply(fd, &ci, (shopts){ .hrr = 1, .group = G_X25519 });
    expect_reject(name, c, fd, pump(c, cfd), "already sent", A_ILLEGAL_PARAMETER);
}
static void c_hrr_no_change(const char *name, rkttls *c, int cfd, int fd) {    // §4.1.4: neither key_share nor cookie
    chinfo ci; read_client_hello(fd, &ci); sh_reply(fd, &ci, (shopts){ .hrr = 1 });
    expect_reject(name, c, fd, pump(c, cfd), "would not change", A_ILLEGAL_PARAMETER);
}
static void c_sh_group_after_hrr(const char *name, rkttls *c, int cfd, int fd) {   // #12, §4.2.8
    chinfo ci; read_client_hello(fd, &ci); sh_reply(fd, &ci, (shopts){ .hrr = 1, .group = G_MLKEM });
    if (pump(c, cfd) != RKTTLS_WANT_READ || !read_client_hello(fd, &ci)) { result(name, "no ClientHello2 after HRR", NULL); return; }
    sh_reply(fd, &ci, (shopts){ .group = G_X25519 });   // HRR asked for X25519MLKEM768
    expect_reject(name, c, fd, pump(c, cfd), "ServerHello selects a group", A_ILLEGAL_PARAMETER);
}
static void c_cookie_hrr(const char *name, rkttls *c, int cfd, int fd) {   // HRR with only a cookie is valid
    static const uint8_t cookie[] = "rkttls-test-cookie";
    chinfo ch1, ch2; read_client_hello(fd, &ch1);
    sh_reply(fd, &ch1, (shopts){ .hrr = 1, .cookie = cookie, .cookie_len = sizeof cookie - 1 });
    int r = pump(c, cfd);
    if (r != RKTTLS_WANT_READ || !read_client_hello(fd, &ch2)) { result(name, r == RKTTLS_ERROR ? rkttls_error_string(c) : "no ClientHello2", NULL); return; }
    if (ch2.cookie_len != sizeof cookie - 1 || memcmp(ch2.cookie, cookie, ch2.cookie_len)) result(name, "ClientHello2 does not echo the cookie", NULL);
    else if (ch2.ks_len != ch1.ks_len || memcmp(ch2.ks, ch1.ks, ch1.ks_len)) result(name, "ClientHello2 key_share differs from ClientHello1", NULL);
    else result(name, NULL, "cookie echoed, key_share unchanged");
}
static void c_ccs_bad(const char *name, rkttls *c, int cfd, int fd) {   // §5: change_cipher_spec is the single byte 0x01
    chinfo ci; read_client_hello(fd, &ci); uint8_t two[2] = { 1, 1 }; send_rec(fd, 20, two, 2);
    expect_reject(name, c, fd, pump(c, cfd), "change_cipher_spec", A_UNEXPECTED_MESSAGE);
}

// ---------------------------------------------------------------- fake client: ClientHello out
typedef struct {
    const uint8_t *random;                  // 32 bytes; NULL = fixed default
    int ks_x448, ks_x25519, ks_p256;        // key_share entries
    int gr_p256;                            // supported_groups also lists P-256 (X25519 always)
    const char *alpn;
    int dup_versions, psk_not_last, trailing;
} chopts;
static const uint8_t CH_RANDOM[32] = { 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31, 32 };
static const uint8_t CH_SID[32] = { 0xA5 };
static void build_ch(bb *m, const chopts *o) {
    b8(m, 1); size_t L = mark24(m); b16(m, 0x0303); bput(m, o->random ? o->random : CH_RANDOM, 32);
    b8(m, 32); bput(m, CH_SID, 32); b16(m, 6); b16(m, 0x1301); b16(m, 0x1302); b16(m, 0x1303); b8(m, 1); b8(m, 0);
    size_t E = mark16(m); bb e;
    e.n = 0; b8(&e, 2); b16(&e, 0x0304); ext(m, 43, &e); if (o->dup_versions) ext(m, 43, &e);
    e.n = 0; { size_t l = mark16(&e); b16(&e, G_X25519); if (o->gr_p256) b16(&e, G_P256); fix16(&e, l); } ext(m, 10, &e);
    e.n = 0; { size_t l = mark16(&e); b16(&e, 0x0403); b16(&e, 0x0804); fix16(&e, l); } ext(m, 13, &e);
    e.n = 0; { size_t l = mark16(&e);
        if (o->ks_x448) { b16(&e, G_X448); b16(&e, 56); for (int k = 0; k < 56; k++) b8(&e, 0x42); }
        if (o->ks_x25519) { b16(&e, G_X25519); b16(&e, 32); bput(&e, x25519_pub, 32); }
        if (o->ks_p256) { b16(&e, G_P256); b16(&e, 65); b8(&e, 4); for (int k = 0; k < 64; k++) b8(&e, 0x11); }
        fix16(&e, l); } ext(m, 51, &e);
    e.n = 0; b8(&e, 1); b8(&e, 1); ext(m, 45, &e);
    if (o->alpn) { e.n = 0; size_t l = mark16(&e); b8(&e, (unsigned)strlen(o->alpn)); bput(&e, o->alpn, strlen(o->alpn)); fix16(&e, l); ext(m, 16, &e); }
    if (o->psk_not_last) {
        e.n = 0; size_t il = mark16(&e); b16(&e, 7); bput(&e, "garbage", 7); b16(&e, 0); b16(&e, 0); fix16(&e, il);
        size_t bl = mark16(&e); b8(&e, 32); for (int k = 0; k < 32; k++) b8(&e, 0); fix16(&e, bl);
        ext(m, 41, &e);
        e.n = 0; ext(m, 21, &e);   // padding after pre_shared_key
    }
    for (int k = 0; k < o->trailing; k++) b8(m, 0);
    fix16(m, E); fix24(m, L);
}
static void send_ch(int fd, chopts o, const uint8_t *extra, size_t extra_len) {
    bb m; m.n = 0; build_ch(&m, &o); if (extra) bput(&m, extra, extra_len); send_rec(fd, 22, m.b, m.n);
}

typedef void (*server_fake)(const char *name, rkttls *s, int sfd, int fd);
static void server_case(const char *name, rkttls_ctx *sc, server_fake fake) {
    int fd[2]; if (!pair(fd)) { result(name, "socketpair failed", NULL); return; }
    rkttls *s = rkttls_new(sc, fd[0], NULL);
    fake(name, s, fd[0], fd[1]);
    rkttls_free(s); close(fd[0]); close(fd[1]);
}
static void s_dup_ext(const char *name, rkttls *s, int sfd, int fd) {   // #8
    send_ch(fd, (chopts){ .ks_x25519 = 1, .dup_versions = 1 }, NULL, 0);
    expect_reject(name, s, fd, pump(s, sfd), "duplicate extension", A_ILLEGAL_PARAMETER);
}
static void s_psk_not_last(const char *name, rkttls *s, int sfd, int fd) {   // #9
    send_ch(fd, (chopts){ .ks_x25519 = 1, .psk_not_last = 1 }, NULL, 0);
    expect_reject(name, s, fd, pump(s, sfd), "not the last extension", A_ILLEGAL_PARAMETER);
}
static void s_trailing(const char *name, rkttls *s, int sfd, int fd) {
    send_ch(fd, (chopts){ .ks_x25519 = 1, .trailing = 3 }, NULL, 0);
    expect_reject(name, s, fd, pump(s, sfd), "trailing bytes", A_DECODE_ERROR);
}
static void s_ch_spans_key_change(const char *name, rkttls *s, int sfd, int fd) {   // #10
    static const uint8_t extra[4] = { 20, 0, 0, 32 };   // the start of a Finished header in the ClientHello record
    send_ch(fd, (chopts){ .ks_x25519 = 1 }, extra, sizeof extra);
    expect_reject(name, s, fd, pump(s, sfd), "precedes a key change", A_UNEXPECTED_MESSAGE);
}
static void s_alpn(const char *name, rkttls *s, int sfd, int fd) {   // #13
    send_ch(fd, (chopts){ .ks_x25519 = 1, .alpn = "zz" }, NULL, 0);
    expect_reject(name, s, fd, pump(s, sfd), "no ALPN protocol in common", A_NO_APPLICATION_PROTOCOL);
}
static int read_server_hello(int fd, int *is_hrr, unsigned *group) {
    if (!recv_rec_skip_ccs(fd) || R.type != 22 || R.n < 4 + 38 || R.body[0] != 2) return 0;
    const uint8_t *p = R.body + 4; *is_hrr = !memcmp(p + 2, HRR_RANDOM, 32); *group = 0;
    size_t i = 34; i += 1 + p[i]; i += 3; size_t end = i + 2 + rd16(p + i); i += 2;
    while (i + 4 <= end) { unsigned et = rd16(p + i), ln = rd16(p + i + 2); i += 4; if (et == 51 && ln >= 2) *group = rd16(p + i); i += ln; }
    return 1;
}
static void s_alpn_lenient(const char *name, rkttls *s, int sfd, int fd) {
    send_ch(fd, (chopts){ .ks_x25519 = 1, .alpn = "zz" }, NULL, 0);
    int r = pump(s, sfd), hrr; unsigned g;
    if (r == RKTTLS_ERROR) result(name, rkttls_error_string(s), NULL);
    else if (!read_server_hello(fd, &hrr, &g) || hrr) result(name, "no ServerHello", NULL);
    else result(name, NULL, "ServerHello sent without ALPN");
}
// ClientHello1 offers only an X448 share: the server must answer with an HRR for X25519
static int hrr_first(const char *name, rkttls *s, int sfd, int fd) {
    send_ch(fd, (chopts){ .ks_x448 = 1, .gr_p256 = 1 }, NULL, 0);
    int r = pump(s, sfd), hrr; unsigned g;
    if (r != RKTTLS_WANT_READ || !read_server_hello(fd, &hrr, &g) || !hrr || g != G_X25519) {
        result(name, r == RKTTLS_ERROR ? rkttls_error_string(s) : "no HelloRetryRequest for X25519", NULL); return 0; }
    return 1;
}
static const uint8_t OTHER_RANDOM[32] = { 9 };
static void s_ch2_random(const char *name, rkttls *s, int sfd, int fd) {   // #12
    if (!hrr_first(name, s, sfd, fd)) return;
    send_ch(fd, (chopts){ .ks_x25519 = 1, .gr_p256 = 1, .random = OTHER_RANDOM }, NULL, 0);
    expect_reject(name, s, fd, pump(s, sfd), "ClientHello2 differs", A_ILLEGAL_PARAMETER);
}
static void s_ch2_wrong_share(const char *name, rkttls *s, int sfd, int fd) {   // #12, §4.2.8
    if (!hrr_first(name, s, sfd, fd)) return;
    send_ch(fd, (chopts){ .ks_p256 = 1, .gr_p256 = 1 }, NULL, 0);
    expect_reject(name, s, fd, pump(s, sfd), "not the one HelloRetryRequest asked for", A_ILLEGAL_PARAMETER);
}
static void s_ch2_two_shares(const char *name, rkttls *s, int sfd, int fd) {   // #12, §4.2.8
    if (!hrr_first(name, s, sfd, fd)) return;
    send_ch(fd, (chopts){ .ks_x25519 = 1, .ks_p256 = 1, .gr_p256 = 1 }, NULL, 0);
    expect_reject(name, s, fd, pump(s, sfd), "not the one HelloRetryRequest asked for", A_ILLEGAL_PARAMETER);
}
static void s_ch2_ok(const char *name, rkttls *s, int sfd, int fd) {
    if (!hrr_first(name, s, sfd, fd)) return;
    send_ch(fd, (chopts){ .ks_x25519 = 1, .gr_p256 = 1 }, NULL, 0);
    int r = pump(s, sfd), hrr; unsigned g;
    if (r == RKTTLS_ERROR) result(name, rkttls_error_string(s), NULL);
    else if (!read_server_hello(fd, &hrr, &g) || hrr || g != G_X25519) result(name, "no ServerHello for X25519", NULL);
    else result(name, NULL, "ServerHello after a conforming ClientHello2");
}

// ---------------------------------------------------------------- two engines
static int handshake(rkttls *c, int fc, rkttls *s, int fs) {
    for (int k = 0; k < 20000; k++) {
        if (rkttls_handshake_done(c) && rkttls_handshake_done(s)) return 1;
        int rc = rkttls_handshake(c), rs = rkttls_handshake(s);
        if (rc == RKTTLS_ERROR || rs == RKTTLS_ERROR) return 0;
        if (rc != RKTTLS_OK && rs != RKTTLS_OK) { struct pollfd p[2] = { { fc, POLLIN, 0 }, { fs, POLLIN, 0 } }; poll(p, 2, 50); }
    }
    return 0;
}
// read from `t` until `want` bytes arrived or it fails; returns bytes read, or -1 on failure.
// `sender` (may be NULL) is flushed on every round: a 16 KB record does not fit a socketpair buffer.
static long read_all(rkttls *t, int fd, size_t want, rkttls *sender) {
    static uint8_t buf[65536]; size_t got = 0;
    for (int k = 0; k < 2000 && got < want; k++) {
        if (sender) rkttls_flush(sender);
        long r = rkttls_read(t, buf, sizeof buf);
        if (r > 0) { got += (size_t)r; continue; }
        if (r == RKTTLS_ERROR || r == RKTTLS_CLOSED || r == RKTTLS_EOF) return -1;
        wait_fd(fd, POLLIN, 50);
    }
    return (long)got;
}
typedef void (*engine_case)(const char *name, rkttls *c, int fc, rkttls *s, int fs);
static void engines(const char *name, rkttls_ctx *sc, rkttls_ctx *cc, engine_case f) {
    int fd[2]; if (!pair(fd)) { result(name, "socketpair failed", NULL); return; }
    rkttls *s = rkttls_new(sc, fd[0], NULL), *c = rkttls_new(cc, fd[1], "localhost");
    if (!handshake(c, fd[1], s, fd[0])) result(name, "handshake failed", rkttls_error_string(c));
    else f(name, c, fd[1], s, fd[0]);
    rkttls_free(c); rkttls_free(s); close(fd[0]); close(fd[1]);
}
static void e_inner_max(const char *name, rkttls *c, int fc, rkttls *s, int fs) {   // 2^14 + 1 inner bytes: allowed
    static uint8_t data[16384]; memset(data, 'x', sizeof data);
    if (rkttls_test_send_raw(c, 23, data, sizeof data) == RKTTLS_ERROR) { result(name, "send failed", NULL); return; }
    long got = read_all(s, fs, sizeof data, c);
    if (got != (long)sizeof data) result(name, got < 0 ? rkttls_error_string(s) : "short read", NULL);
    else result(name, NULL, "16384 bytes in one record accepted");
}
static void e_inner_overflow(const char *name, rkttls *c, int fc, rkttls *s, int fs) {   // #11: 2^14 + 2 inner bytes
    static uint8_t data[16385]; memset(data, 'x', sizeof data);
    if (rkttls_test_send_raw(c, 23, data, sizeof data) == RKTTLS_ERROR) { result(name, "send failed", NULL); return; }
    long got = read_all(s, fs, 1, c);
    char why[300] = "";
    if (got >= 0) snprintf(why, sizeof why, "server accepted the record");
    else if (!strstr(rkttls_error_string(s), "inner plaintext longer")) snprintf(why, sizeof why, "server error \"%s\"", rkttls_error_string(s));
    else if (read_all(c, fc, 1, NULL) >= 0 || !strstr(rkttls_error_string(c), "peer alert 22")) snprintf(why, sizeof why, "client saw \"%s\", want peer alert 22", rkttls_error_string(c));
    else if (rkttls_error_code(s) != RKTTLS_E_PROTOCOL || rkttls_alert_sent(s) != 22 || rkttls_error_code(c) != RKTTLS_E_PEER_ALERT || rkttls_alert_received(c) != 22)
        snprintf(why, sizeof why, "codes: server %d/sent %d, client %d/received %d", rkttls_error_code(s), rkttls_alert_sent(s), rkttls_error_code(c), rkttls_alert_received(c));
    result(name, why[0] ? why : NULL, rkttls_error_string(s));
}
static void e_keyupdate_spans(const char *name, rkttls *c, int fc, rkttls *s, int fs) {   // #10 after the handshake
    static const uint8_t data[9] = { 24, 0, 0, 1, 0, 4, 0, 0, 0 };   // KeyUpdate, then the start of a NewSessionTicket header
    if (rkttls_test_send_raw(c, 22, data, sizeof data) == RKTTLS_ERROR) { result(name, "send failed", NULL); return; }
    long got = read_all(s, fs, 1, c);
    char why[300] = "";
    if (got >= 0) snprintf(why, sizeof why, "server accepted the record");
    else if (!strstr(rkttls_error_string(s), "precedes a key change")) snprintf(why, sizeof why, "server error \"%s\"", rkttls_error_string(s));
    else if (read_all(c, fc, 1, NULL) >= 0 || !strstr(rkttls_error_string(c), "peer alert 10")) snprintf(why, sizeof why, "client saw \"%s\", want peer alert 10", rkttls_error_string(c));
    else if (rkttls_error_code(s) != RKTTLS_E_PROTOCOL || rkttls_alert_sent(s) != 10 || rkttls_error_code(c) != RKTTLS_E_PEER_ALERT || rkttls_alert_received(c) != 10)
        snprintf(why, sizeof why, "codes: server %d/sent %d, client %d/received %d", rkttls_error_code(s), rkttls_alert_sent(s), rkttls_error_code(c), rkttls_alert_received(c));
    result(name, why[0] ? why : NULL, rkttls_error_string(s));
}
// The client asks for a key update 30000 times and reads nothing; the server only reads. An answer
// that the server has not been able to send stands for every request that arrives meanwhile
// (RFC 8446 4.6.3), so its pending output stays at one KeyUpdate record instead of growing by one
// record for each request.
static void e_keyupdate_flood(const char *name, rkttls *c, int fc, rkttls *s, int fs) {
    static uint8_t buf[4096]; size_t peak = 0; char why[300] = "", ok[100];
    for (int i = 0; i < 30000 && !why[0]; i++) {
        if (rkttls_test_request_key_update(c) == RKTTLS_ERROR) { snprintf(why, sizeof why, "client send failed: %s", rkttls_error_string(c)); break; }
        long g = rkttls_read(s, buf, sizeof buf);
        if (g == RKTTLS_ERROR) { snprintf(why, sizeof why, "server error \"%s\"", rkttls_error_string(s)); break; }
        size_t p = rkttls_output_pending(s); if (p > peak) peak = p;
    }
    if (!why[0] && peak > 1024) snprintf(why, sizeof why, "server holds %zu bytes of unsent KeyUpdate answers", peak);
    snprintf(ok, sizeof ok, "peak pending output %zu bytes", peak);
    result(name, why[0] ? why : NULL, ok);
}

// ---------------------------------------------------------------- certificate paths and tickets
typedef struct { rkttls *c, *s; int fd[2]; } conn_t;
static int conn_open(conn_t *k, rkttls_ctx *sc, rkttls_ctx *cc, const char *sni) {
    k->c = k->s = NULL; if (!pair(k->fd)) return 0;
    k->s = rkttls_new(sc, k->fd[0], NULL); k->c = rkttls_new(cc, k->fd[1], sni);
    return k->s && k->c && handshake(k->c, k->fd[1], k->s, k->fd[0]);
}
static void conn_close(conn_t *k) { rkttls_free(k->c); rkttls_free(k->s); close(k->fd[0]); close(k->fd[1]); }
// a round trip, so the client also consumes the server's NewSessionTicket
static int exchange(conn_t *k) {
    static const uint8_t msg[] = "rkttls-exchange";   // 16 bytes with the NUL
    if (rkttls_write(k->c, msg, sizeof msg) != (long)sizeof msg || read_all(k->s, k->fd[0], sizeof msg, NULL) != (long)sizeof msg) return 0;
    if (rkttls_write(k->s, msg, sizeof msg) != (long)sizeof msg) return 0;
    return read_all(k->c, k->fd[1], sizeof msg, NULL) == (long)sizeof msg;
}
static const char *certs_dir, *pki_dir;
static const char *cpath(const char *file) { static char b[8][512]; static int i; i = (i + 1) % 8; snprintf(b[i], sizeof b[i], "%s/%s", certs_dir, file); return b[i]; }
static const char *ppath(const char *file) { static char b[8][512]; static int i; i = (i + 1) % 8; snprintf(b[i], sizeof b[i], "%s/%s", pki_dir, file); return b[i]; }

// a handshake between a server presenting `chain` and a client trusting `trust` must end as expected;
// on failure the client reports want_code and the server receives want_alert
static void path_case(const char *name, const char *chain, const char *key, const char *trust, const char *sni,
                      const char *want_err, int want_code, int want_alert) {
    rkttls_ctx *sc = rkttls_ctx_new_server(chain, key, NULL), *cc = rkttls_ctx_new_client(trust, 1, NULL);
    if (rkttls_ctx_error(sc) || rkttls_ctx_error(cc)) { result(name, rkttls_ctx_error(sc) ? rkttls_ctx_error(sc) : rkttls_ctx_error(cc), NULL); rkttls_ctx_free(sc); rkttls_ctx_free(cc); return; }
    conn_t k; int ok = conn_open(&k, sc, cc, sni);
    if (!ok && k.s)   // let the server read the client's alert
        for (int i = 0; i < 100 && rkttls_handshake(k.s) != RKTTLS_ERROR; i++) wait_fd(k.fd[0], POLLIN, 50);
    char why[300] = "", detail[200] = "";
    if (!want_err) { if (!ok) snprintf(why, sizeof why, "handshake failed: %s", rkttls_error_string(k.c)); else snprintf(detail, sizeof detail, "verified"); }
    else if (ok) snprintf(why, sizeof why, "handshake succeeded, want \"%s\"", want_err);
    else if (!strstr(rkttls_error_string(k.c), want_err)) snprintf(why, sizeof why, "client error \"%s\", want \"%s\"", rkttls_error_string(k.c), want_err);
    else if (rkttls_error_code(k.c) != want_code) snprintf(why, sizeof why, "client error code %d, want %d", rkttls_error_code(k.c), want_code);
    else if (rkttls_alert_received(k.s) != want_alert) snprintf(why, sizeof why, "server received alert %d, want %d", rkttls_alert_received(k.s), want_alert);
    else snprintf(detail, sizeof detail, "%s; code %d; server got alert %d", rkttls_error_string(k.c), want_code, want_alert);
    result(name, why[0] ? why : NULL, detail);
    conn_close(&k); rkttls_ctx_free(sc); rkttls_ctx_free(cc);
}

// #16: a ticket obtained for localhost, offered by the client for other.test, must not resume
static void ticket_sni_cases(void) {
    rkttls_ctx *sc = rkttls_ctx_new_server(cpath("server.crt"), cpath("server.key"), NULL);
    rkttls_ctx_add_cert(sc, cpath("other.crt"), cpath("other.key"));
    rkttls_ctx *cc = rkttls_ctx_new_client(cpath("ca.crt"), 1, NULL);
    conn_t k; const char *n1 = "ok  ticket resumes under its own server name", *n2 = "#16 ticket for localhost offered for other.test";
    if (!conn_open(&k, sc, cc, "localhost") || !exchange(&k)) { result(n1, "first connection failed", NULL); result(n2, "first connection failed", NULL); conn_close(&k); goto out; }
    conn_close(&k);
    if (!rkttls_test_cache_alias(cc, "localhost", "other.test")) { result(n2, "no cached ticket to copy", NULL); goto out; }
    int ok = conn_open(&k, sc, cc, "other.test");
    if (!ok) result(n2, rkttls_error_string(k.c), NULL);
    else result(n2, rkttls_resumed(k.c) ? "resumed under other.test without its certificate" : NULL, "full handshake, other.test certificate verified");
    conn_close(&k);
    ok = conn_open(&k, sc, cc, "localhost");
    result(n1, !ok ? rkttls_error_string(k.c) : !rkttls_resumed(k.c) ? "did not resume" : NULL, "resumed");
    conn_close(&k);
out:
    rkttls_ctx_free(sc); rkttls_ctx_free(cc);
}

// P3 (review): the server answers record_size_limit (28) only when the ClientHello carried it (RFC 8446 §4.2)
static void rsl_cases(void) {
    for (int no_rsl = 1; no_rsl >= 0; no_rsl--) {
        const char *name = no_rsl ? "P3  no record_size_limit in EE when the client sent none" : "ok  record_size_limit in EE when the client sent it";
        rkttls_ctx *sc = rkttls_ctx_new_server(cpath("server.crt"), cpath("server.key"), NULL), *cc = rkttls_ctx_new_client(cpath("ca.crt"), 1, NULL);
        rkttls_test_client_no_rsl(cc, no_rsl);
        conn_t k;
        if (!conn_open(&k, sc, cc, "localhost")) result(name, rkttls_error_string(k.c), NULL);
        else { int seen = rkttls_test_ee_ext_seen(k.c, 28);
               result(name, seen == !no_rsl ? NULL : seen ? "server sent record_size_limit unrequested" : "server did not answer record_size_limit", NULL); }
        conn_close(&k); rkttls_ctx_free(sc); rkttls_ctx_free(cc);
    }
}

// X4: SNI is sent for a DNS name, also one that begins like an IPv4 address, and not for IP literals (RFC 6066 §3)
static void sni_cases(void) {
    static const struct { const char *name; int want_sni; } cs[] = {
        { "1.2.3.4.example.com", 1 }, { "1.2.3.4abc", 1 }, { "1.2.3.4", 0 }, { "::1", 0 }, { "localhost", 1 } };
    rkttls_ctx *cc = rkttls_ctx_new_client(NULL, 0, NULL);
    for (size_t i = 0; i < sizeof cs / sizeof cs[0]; i++) {
        char name[96]; snprintf(name, sizeof name, "X4  SNI for %s: %s", cs[i].name, cs[i].want_sni ? "sent" : "not sent");
        int fd[2]; pair(fd); rkttls *c = rkttls_new(cc, fd[0], cs[i].name); chinfo ci;
        if (pump(c, fd[0]) != RKTTLS_WANT_READ || !read_client_hello(fd[1], &ci)) result(name, "no ClientHello", NULL);
        else result(name, ci.has_sni != cs[i].want_sni ? (ci.has_sni ? "server_name sent" : "server_name missing") : NULL, NULL);
        rkttls_free(c); close(fd[0]); close(fd[1]);
    }
    rkttls_ctx_free(cc);
}

// #18: the cache key used to be the first 95 bytes of the name
static void ticket_cache_key_cases(void) {
    char pre95[96], long96[97];
    memset(pre95, 'a', 59); pre95[59] = '.'; memset(pre95 + 60, 'b', 30); memcpy(pre95 + 90, ".test", 6);   // 95 bytes
    snprintf(long96, sizeof long96, "%sx", pre95);                                                            // 96 bytes
    rkttls_ctx *sc = rkttls_ctx_new_server(cpath("server.crt"), cpath("server.key"), NULL);
    rkttls_ctx *cc = rkttls_ctx_new_client(NULL, 0, NULL);   // no verification: the names need no certificate
    const char *n1 = "#18 ticket for a 96-byte name not offered to its 95-byte prefix", *n2 = "#18 ticket for a 96-byte name resumes";
    conn_t k;
    if (!conn_open(&k, sc, cc, long96) || !exchange(&k)) { result(n1, "first connection failed", NULL); result(n2, "first connection failed", NULL); conn_close(&k); goto out; }
    conn_close(&k);
    {   // the 95-byte name, against a fake server that only reads the ClientHello
        int fd[2]; pair(fd); rkttls *c = rkttls_new(cc, fd[0], pre95); chinfo ci;
        if (pump(c, fd[0]) != RKTTLS_WANT_READ || !read_client_hello(fd[1], &ci)) result(n1, "no ClientHello", NULL);
        else result(n1, ci.has_psk ? "pre_shared_key offered under the 95-byte name" : NULL, "no pre_shared_key in the ClientHello");
        rkttls_free(c); close(fd[0]); close(fd[1]);
    }
    int ok = conn_open(&k, sc, cc, long96);
    result(n2, !ok ? rkttls_error_string(k.c) : !rkttls_resumed(k.c) ? "did not resume" : NULL, "resumed");
    conn_close(&k);
out:
    rkttls_ctx_free(sc); rkttls_ctx_free(cc);
}

int main(int argc, char **argv) {
    if (argc < 3) { fprintf(stderr, "usage: negative CERTS_DIR PKI_DIR\n"); return 2; }
    certs_dir = argv[1]; pki_dir = argv[2];
    signal(SIGPIPE, SIG_IGN);
    { uint8_t priv[32] = { 7 }, base[32] = { 9 }; rktcrypto_x25519(x25519_pub, priv, base); }
    rkttls_ctx *sc = rkttls_ctx_new_server(cpath("server.crt"), cpath("server.key"), "h1");
    rkttls_ctx *sl = rkttls_ctx_new_server(cpath("server.crt"), cpath("server.key"), "h1");
    rkttls_ctx *cc = rkttls_ctx_new_client(cpath("ca.crt"), 1, "h1");
    if (rkttls_ctx_error(sc) || rkttls_ctx_error(sl) || rkttls_ctx_error(cc)) { fprintf(stderr, "ctx: %s %s %s\n", rkttls_ctx_error(sc), rkttls_ctx_error(sl), rkttls_ctx_error(cc)); return 2; }
    rkttls_ctx_set_alpn_lenient(sl, 1);

    printf("-- client side (fake server)\n");
    client_case("#7  ServerHello legacy_session_id_echo differs", cc, c_sid_echo);
    client_case("#8  ServerHello duplicate supported_versions", cc, c_dup_ext);
    client_case("#8  ServerHello bytes after the extension list", cc, c_trailing);
    client_case("#10 ServerHello and more handshake bytes in one record", cc, c_sh_spans_key_change);
    client_case("#12 HRR names a group whose share was already sent", cc, c_hrr_same_group);
    client_case("#12 HRR with neither key_share nor cookie", cc, c_hrr_no_change);
    client_case("#12 ServerHello group differs from the HRR group", cc, c_sh_group_after_hrr);
    client_case("ok  HRR with only a cookie (ClientHello2 echoes it)", cc, c_cookie_hrr);
    client_case("§5  change_cipher_spec record of two bytes", cc, c_ccs_bad);
    printf("-- server side (fake client)\n");
    server_case("#8  ClientHello duplicate supported_versions", sc, s_dup_ext);
    server_case("#9  pre_shared_key is not the last extension", sc, s_psk_not_last);
    server_case("#8  ClientHello bytes after the extension list", sc, s_trailing);
    server_case("#10 ClientHello and more handshake bytes in one record", sc, s_ch_spans_key_change);
    server_case("#13 no ALPN protocol in common", sc, s_alpn);
    server_case("ok  no ALPN protocol in common, lenient server", sl, s_alpn_lenient);
    server_case("#12 ClientHello2 with a different random", sc, s_ch2_random);
    server_case("#12 ClientHello2 key share for another group", sc, s_ch2_wrong_share);
    server_case("#12 ClientHello2 with two key shares", sc, s_ch2_two_shares);
    server_case("ok  conforming ClientHello2 after HRR", sc, s_ch2_ok);
    printf("-- two engines (rkttls_test_send_raw)\n");
    engines("ok  inner plaintext of 2^14 + 1 bytes", sc, cc, e_inner_max);
    engines("#11 inner plaintext of 2^14 + 2 bytes", sc, cc, e_inner_overflow);
    engines("#10 KeyUpdate and more handshake bytes in one record", sc, cc, e_keyupdate_spans);
    engines("T2  KeyUpdate requests from a peer that does not read", sc, cc, e_keyupdate_flood);
    printf("-- certificate paths and tickets\n");
    path_case("ok  peer sends 10 certificates (above the old limit of 8)", ppath("chain10.crt"), cpath("server.key"), cpath("ca.crt"), "localhost", NULL, 0, -1);
    path_case("#14 peer sends 17 certificates", ppath("chain17.crt"), cpath("server.key"), cpath("ca.crt"), "localhost", "longer than 16 certificates", RKTTLS_E_CERT_BAD, 42);
    path_case("#15 first candidate issuer chains to an untrusted root", ppath("chain-cross.crt"), ppath("leaf.key"), ppath("rootA.crt"), "localhost", NULL, 0, -1);
    path_case("#15 first candidate issuer is expired", ppath("chain-expired.crt"), ppath("leaf.key"), ppath("rootA.crt"), "localhost", NULL, 0, -1);
    path_case("R5  no path to the trusted root", ppath("chain-cross.crt"), ppath("leaf.key"), ppath("rootC.crt"), "localhost", "not trusted", RKTTLS_E_CERT_UNTRUSTED, 48);
    path_case("R5  leaf certificate expired", ppath("chain-leaf-expired.crt"), ppath("leaf.key"), ppath("rootA.crt"), "localhost", "expired", RKTTLS_E_CERT_EXPIRED, 45);
    path_case("R3  trust anchor whose self-signature is SHA-1", ppath("leafS.crt"), ppath("leaf.key"), ppath("rootS.crt"), "localhost", NULL, 0, -1);
    path_case("ok  leaf signature with SHA-1 is not accepted", ppath("leafSha1.crt"), ppath("leaf.key"), ppath("rootA.crt"), "localhost", "not trusted", RKTTLS_E_CERT_UNTRUSTED, 48);
    path_case("R6  leaf extKeyUsage without serverAuth", ppath("chain-eku-client.crt"), ppath("leaf.key"), ppath("rootA.crt"), "localhost", "extKeyUsage lacks serverAuth", RKTTLS_E_CERT_USAGE, 42);
    path_case("R6  leaf keyUsage without digitalSignature", ppath("chain-ku-ke.crt"), ppath("leaf.key"), ppath("rootA.crt"), "localhost", "lacks digitalSignature", RKTTLS_E_CERT_USAGE, 42);
    path_case("R6  unrecognized critical extension in the leaf", ppath("chain-crit.crt"), ppath("leaf.key"), ppath("rootA.crt"), "localhost", "unrecognized critical extension", RKTTLS_E_CERT_USAGE, 42);
    path_case("R6  intermediate keyUsage without keyCertSign", ppath("chain-nokcs.crt"), ppath("leaf.key"), ppath("rootA.crt"), "localhost", "lacks keyCertSign", RKTTLS_E_CERT_USAGE, 42);
    path_case("R6  pathLen 0 with an intermediate below", ppath("chain-pl0.crt"), ppath("leaf.key"), ppath("rootA.crt"), "localhost", "path length constraint exceeded", RKTTLS_E_CERT_USAGE, 42);
    path_case("ok  pathLen 1 with an intermediate below", ppath("chain-pl1.crt"), ppath("leaf.key"), ppath("rootA.crt"), "localhost", NULL, 0, -1);
    path_case("R6  name constraints permit only example.com", ppath("chain-nc.crt"), ppath("leaf.key"), ppath("rootA.crt"), "localhost", "not permitted by name constraints", RKTTLS_E_CERT_USAGE, 42);
    path_case("ok  name constraints permit localhost", ppath("chain-nc-ok.crt"), ppath("leaf.key"), ppath("rootA.crt"), "localhost", NULL, 0, -1);
    path_case("R6  name constraints exclude localhost", ppath("chain-nc-x.crt"), ppath("leaf.key"), ppath("rootA.crt"), "localhost", "name constraints exclude localhost", RKTTLS_E_CERT_USAGE, 42);
    path_case("R6  intermediate extKeyUsage without serverAuth", ppath("chain-int-eku.crt"), ppath("leaf.key"), ppath("rootA.crt"), "localhost", "does not allow serverAuth", RKTTLS_E_CERT_USAGE, 42);
    path_case("R6  1024-bit RSA leaf", ppath("chain-rsa1024.crt"), ppath("rsa1024.key"), ppath("rootA.crt"), "localhost", "minimum 2048", RKTTLS_E_CERT_BAD, 42);
    path_case("R5  leaf certificate for another name", cpath("server.crt"), cpath("server.key"), cpath("ca.crt"), "wrong.example", "hostname mismatch", RKTTLS_E_CERT_HOSTNAME, 42);
    ticket_sni_cases();
    ticket_cache_key_cases();
    // review fixes X1-X4: trust anchors (rkttls.h: which certificates a trust anchor accepts) and IP literals
    path_case("X1  trust anchor that is not a CA issued the leaf", ppath("leafByPin.crt"), ppath("leaf.key"), ppath("pinL.crt"), "localhost", "trust anchor is not a CA", RKTTLS_E_CERT_USAGE, 42);
    path_case("X1  trust anchor whose keyUsage lacks keyCertSign", ppath("leafByKu.crt"), ppath("leaf.key"), ppath("rootKu.crt"), "localhost", "trust anchor keyUsage lacks keyCertSign", RKTTLS_E_CERT_USAGE, 42);
    path_case("ok  self-issued X.509 v1 root issued the leaf", ppath("leafByV1.crt"), ppath("leaf.key"), ppath("rootV1.crt"), "localhost", NULL, 0, -1);
    path_case("X1  server sends the anchor whose keyUsage lacks keyCertSign", ppath("chain-ku-root.crt"), ppath("leaf.key"), ppath("rootKu.crt"), "localhost", "trust anchor keyUsage lacks keyCertSign", RKTTLS_E_CERT_USAGE, 42);
    path_case("ok  server sends the root that is the trust anchor", ppath("chain-root.crt"), ppath("leaf.key"), ppath("rootA.crt"), "localhost", NULL, 0, -1);
    path_case("X2  expired trust anchor above a valid intermediate", ppath("chain-old-anchor.crt"), ppath("leaf.key"), ppath("rootOld.crt"), "localhost", "trust anchor expired", RKTTLS_E_CERT_EXPIRED, 45);
    path_case("X3  intermediate CA as the only trust anchor", ppath("leaf.crt"), ppath("leaf.key"), ppath("intA.crt"), "localhost", NULL, 0, -1);
    path_case("X3  pinned server certificate as the only trust anchor", ppath("leaf.crt"), ppath("leaf.key"), ppath("leaf.crt"), "localhost", NULL, 0, -1);
    path_case("X4  IPv4 SAN against the name 1.2.3.4.example.com", ppath("chain-ip4.crt"), ppath("leaf.key"), ppath("rootA.crt"), "1.2.3.4.example.com", "hostname mismatch", RKTTLS_E_CERT_HOSTNAME, 42);
    path_case("X4  IPv4 SAN against the name 1.2.3.4abc", ppath("chain-ip4.crt"), ppath("leaf.key"), ppath("rootA.crt"), "1.2.3.4abc", "hostname mismatch", RKTTLS_E_CERT_HOSTNAME, 42);
    path_case("ok  IPv4 literal against the IPv4 SAN", ppath("chain-ip4.crt"), ppath("leaf.key"), ppath("rootA.crt"), "1.2.3.4", NULL, 0, -1);
    path_case("ok  IPv6 literal against the IPv6 SAN", ppath("chain-ip6.crt"), ppath("leaf.key"), ppath("rootA.crt"), "::1", NULL, 0, -1);
    path_case("X4  IPv6 literal against an IPv4 SAN", ppath("chain-ip4.crt"), ppath("leaf.key"), ppath("rootA.crt"), "::1", "hostname mismatch", RKTTLS_E_CERT_HOSTNAME, 42);
    sni_cases();
    rsl_cases();

    rkttls_ctx_free(sc); rkttls_ctx_free(sl); rkttls_ctx_free(cc);
    printf("negative: %d/%d cases ok\n", cases - failures, cases);
    return failures ? 1 : 0;
}
