// rkttls.c -- TLS 1.3 connection: record layer, handshake state machine (HelloRetryRequest,
// PSK resumption with stateless tickets, X25519MLKEM768), post-handshake (NewSessionTicket,
// KeyUpdate), SNI certificate selection, ALPN preference lists, record_size_limit.
// Crypto comes from librktcrypto (key schedule, AEAD records, X25519/P-256/ML-KEM, ECDSA/RSA, SHA).
#include "rkttls.h"
#include "rkttls_x509.h"
#include "rktcrypto.h"
#include "rkttls_alloc.h"
#include <errno.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include <sys/socket.h>

// ---- rktasm kernels (asm/rkttls_rec.asm) --------------------------------------------
int      rkttls_ct_eq(const void *a, const void *b, size_t n);
long     rkttls_inner_strip(const uint8_t *inner, size_t n);
uint32_t rkttls_rec_hdr(const uint8_t *p);

enum { CT_CCS = 20, CT_ALERT = 21, CT_HS = 22, CT_APP = 23 };
enum { HS_CLIENT_HELLO = 1, HS_SERVER_HELLO = 2, HS_NEW_SESSION_TICKET = 4, HS_ENCRYPTED_EXT = 8, HS_CERT = 11,
       HS_CERT_REQ = 13, HS_CERT_VERIFY = 15, HS_FINISHED = 20, HS_KEY_UPDATE = 24, HS_MESSAGE_HASH = 254 };
enum { EXT_SNI = 0, EXT_GROUPS = 10, EXT_SIGALGS = 13, EXT_ALPN = 16, EXT_PADDING = 21, EXT_RSL = 28, EXT_PSK = 41, EXT_EARLY_DATA = 42,
       EXT_SUPPORTED_VERSIONS = 43, EXT_COOKIE = 44, EXT_PSK_MODES = 45, EXT_KEY_SHARE = 51, EXT_QUIC_TP = 57,
       EXT_ECH = 0xfe0d };
enum { GROUP_X25519 = 0x001d, GROUP_P256 = 0x0017, GROUP_X25519MLKEM768 = 0x11EC };
enum { SH_X25519 = 1, SH_P256 = 2, SH_MLKEM = 4 };
enum { SUITE_AES128 = 0x1301, SUITE_AES256 = 0x1302, SUITE_CHACHA = 0x1303 };
enum { SS_ECDSA_P256 = 0x0403, SS_ECDSA_P384 = 0x0503, SS_ECDSA_P521 = 0x0603,
       SS_RSA_PSS_SHA256 = 0x0804, SS_RSA_PSS_SHA384 = 0x0805, SS_RSA_PSS_SHA512 = 0x0806,
       SS_RSA_PKCS1_SHA256 = 0x0401, SS_RSA_PKCS1_SHA384 = 0x0501, SS_RSA_PKCS1_SHA512 = 0x0601 };
enum { A_CLOSE_NOTIFY = 0, A_UNEXPECTED_MESSAGE = 10, A_BAD_RECORD_MAC = 20, A_RECORD_OVERFLOW = 22, A_HANDSHAKE_FAILURE = 40,
       A_BAD_CERTIFICATE = 42, A_CERTIFICATE_EXPIRED = 45, A_UNKNOWN_CA = 48, A_DECODE_ERROR = 50, A_DECRYPT_ERROR = 51, A_PROTOCOL_VERSION = 70,
       A_INTERNAL_ERROR = 80, A_ILLEGAL_PARAMETER = 47, A_MISSING_EXTENSION = 109, A_UNSUPPORTED_EXTENSION = 110, A_NO_APPLICATION_PROTOCOL = 120 };
enum { S_INIT, S_WAIT_SH, S_WAIT_EE, S_WAIT_CERT, S_WAIT_CV, S_WAIT_FIN, S_WAIT_CH, S_WAIT_CLIENT_FIN, S_DONE, S_ERROR };

#define MAX_PLAIN 16384
#define MAX_REC (5 + MAX_PLAIN + 256)
#define MAX_PEER_CERTS 16        // certificates accepted in the peer Certificate message (ROADMAP §2 #14)
#define MAX_PATH_CERTS 8         // leaf plus intermediates on a verified path, below the trust anchor
#define MAX_PATH_SIG_CHECKS 64   // signature verifications per path search: bounds a hostile certificate list
#define STR_(x) #x
#define STR(x) STR_(x)
#define MLKEM_PK RKTCRYPTO_MLKEM768_PUBLICKEYBYTES
#define MLKEM_SK RKTCRYPTO_MLKEM768_SECRETKEYBYTES
#define MLKEM_CT RKTCRYPTO_MLKEM768_CIPHERTEXTBYTES
#define TICKET_LIFETIME 7200u
#define KU_RECORD_LIMIT (1ull << 24)
#define MAX_QUIC_TP 4096           // our quic_transport_parameters (R10)
#define MAX_QUIC_HB (1u << 21)     // bytes one rkttls_quic_input call may bring (several messages); hs_peek bounds what stays
#define MAX_HS_LIMIT (1u << 20)    // largest rkttls_ctx_set_handshake_limit
#define SERVER_HS_LIMIT 65536u     // default handshake message limit: a server receives ClientHello and Finished,
#define CLIENT_HS_LIMIT 131072u    //   a client also certificate chains and session tickets
#define MAX_SESSION_DATA 1024      // QUIC: caller's data kept with a ticket (the server's transport parameters)
#define EARLY_WINDOW_MS 10000u     // QUIC 0-RTT, default: client's ticket age within this of the server's (RFC 8446 §8.3)
#define EARLY_ENTRIES 65536u       // QUIC 0-RTT, default: accepted tickets remembered at a time (RFC 8446 §8.1)
#define MAX_EARLY_ENTRIES (1u << 24)
static const uint8_t HRR_RANDOM[32] = { 0xCF,0x21,0xAD,0x74,0xE5,0x9A,0x61,0x11,0xBE,0x1D,0x8C,0x02,0x1E,0x65,0xB8,0x91,
                                        0xC2,0xA2,0x11,0x16,0x7A,0xBB,0x8C,0x5E,0x07,0x9E,0x09,0xE2,0xC8,0xA8,0x33,0x9C };

// ---------------------------------------------------------------- byte buffers
// A failed allocation sets the sticky `oom` flag: later writes to that buffer are no-ops and the
// connection reports internal_error at the next check (send_hs, send_record, recv_record, the
// handshake loop) instead of continuing with truncated data (ROADMAP §2 #1).
// Growing copies into a fresh block and clears the old one: rb/pb/hb/tr hold handshake and
// application plaintext, and realloc would leave a copy in freed memory (ROADMAP §2 #3).
typedef struct { uint8_t *p; size_t n, cap; int oom; } buf_t;
static int buf_reserve(buf_t *b, size_t extra) {
    if (b->oom) return 0;
    if (extra > SIZE_MAX / 4 - b->n) { b->oom = 1; return 0; }
    if (b->n + extra <= b->cap) return 1;
    size_t cap = b->cap ? b->cap : 4096; while (cap < b->n + extra) cap *= 2;
    uint8_t *np = RK_MALLOC(cap); if (!np) { b->oom = 1; return 0; }
    if (b->p) { memcpy(np, b->p, b->n); rktcrypto_secure_clear(b->p, 0, (intptr_t)b->cap); free(b->p); }
    b->p = np; b->cap = cap; return 1;
}
static void buf_free(buf_t *b) { if (b->p) { rktcrypto_secure_clear(b->p, 0, (intptr_t)b->cap); free(b->p); } b->p = NULL; b->n = b->cap = 0; }
static void buf_put(buf_t *b, const void *s, size_t n) { if (buf_reserve(b, n)) { memcpy(b->p + b->n, s, n); b->n += n; } }
static void put8(buf_t *b, unsigned v) { uint8_t c = (uint8_t)v; buf_put(b, &c, 1); }
static void put16(buf_t *b, unsigned v) { uint8_t c[2] = { (uint8_t)(v >> 8), (uint8_t)v }; buf_put(b, c, 2); }
static void put24(buf_t *b, unsigned v) { uint8_t c[3] = { (uint8_t)(v >> 16), (uint8_t)(v >> 8), (uint8_t)v }; buf_put(b, c, 3); }
static void put32(buf_t *b, uint32_t v) { put16(b, v >> 16); put16(b, v & 0xffff); }
static void patch16(buf_t *b, size_t at) { if (b->oom || at + 2 > b->n) return; unsigned v = (unsigned)(b->n - at - 2); b->p[at] = (uint8_t)(v >> 8); b->p[at + 1] = (uint8_t)v; }
static void patch24(buf_t *b, size_t at) { if (b->oom || at + 3 > b->n) return; unsigned v = (unsigned)(b->n - at - 3); b->p[at] = (uint8_t)(v >> 16); b->p[at + 1] = (uint8_t)(v >> 8); b->p[at + 2] = (uint8_t)v; }
static void buf_consume(buf_t *b, size_t n) { if (n >= b->n) b->n = 0; else { memmove(b->p, b->p + n, b->n - n); b->n -= n; } }
// rktcrypto_random_bytes returns 1 on success, 0 when the generator cannot be seeded (ROADMAP §2 #4)
static int rand_fill(void *buf, size_t n) { return RK_RANDOM((unsigned char *)buf, 0, (intptr_t)n) == 1; }
static unsigned rd16(const uint8_t *p) { return (unsigned)p[0] << 8 | p[1]; }
static unsigned rd24(const uint8_t *p) { return (unsigned)p[0] << 16 | (unsigned)p[1] << 8 | p[2]; }
static uint32_t rd32(const uint8_t *p) { return (uint32_t)rd16(p) << 16 | rd16(p + 2); }
// extension framing: ext_begin writes type + length placeholder, returns offset to patch
static size_t ext_begin(buf_t *m, unsigned type) { put16(m, type); size_t at = m->n; put16(m, 0); return at; }
static double now_s(void) { struct timespec ts; clock_gettime(CLOCK_REALTIME, &ts); return (double)ts.tv_sec + ts.tv_nsec * 1e-9; }

typedef struct { int active; uint8_t secret[48]; uint8_t key[32]; uint8_t xkey[1024]; intptr_t key_len, xkey_len; uint8_t iv[12]; uint64_t seq; } dir_t;
typedef struct { cert_entry *chain; long nchain; priv_key key; int scheme; } cert_slot;
typedef struct { char host[256]; int quic; uint8_t ticket[1024]; size_t tlen; uint8_t psk[48]; int hash; uint32_t age_add, lifetime; double recv_time;
                 int suite, early; uint8_t sdata[MAX_SESSION_DATA]; size_t sdata_len; } tcache_t;   // quic: issued on a QUIC connection; early: 0-RTT allowed
// QUIC 0-RTT anti-replay: the tickets accepted lately, oldest first in the ring e[head ..], with hash chains.
// Indices in bucket and next are ring positions + 1, 0 = none. Allocated on the first use, doubled up to max.
typedef struct { int64_t until; uint8_t id[12]; uint32_t next; } replay_entry;
typedef struct { replay_entry *e; uint32_t *bucket, mask, cap, head, n, max; int64_t window; } replay_table;
typedef struct { int kind, level, suite; uint8_t *data; size_t len; } qev_t;   // a queued QUIC event (R10)

struct rkttls_ctx {
    int is_server, verify, tickets, pq_eager, alpn_lenient; char *alpn; const char *err;
    int test_no_rsl;   // test/negative.c (RKTTLS_TESTING): the client leaves out record_size_limit
    cert_slot slots[8]; int nslots;
    cert_entry *trust; long ntrust, trust_skipped;
    _Atomic int frozen;   // set by the first rkttls_new: the context is read-only from then on (R3)
    uint8_t ticket_key[16];
    pthread_mutex_t mu; tcache_t cache[64]; int cache_next;
    size_t hs_limit;       // longest handshake message accepted (rkttls_ctx_set_handshake_limit)
    replay_table replay;   // under mu
};
struct rkttls {
    rkttls_ctx *ctx; int fd, is_server, state, done, closed, close_sent, cert_requested, hrr, resumed, in_ku, ku_resp_pending;
    int engine, in_eof;   // engine mode: no fd; the caller moves ciphertext with rkttls_input / rkttls_output
    int code, alert_sent, alert_recv, peer_close_notify, eof;   // R5 error model; eof: transport ended at a record boundary
    char *sni; char sni_recv[256];
    int suite, aead, hash; intptr_t hl, kl;
    buf_t rb, ob, pb, hb, tr; size_t opos;
    dir_t rd, wr;
    uint8_t hs_secret[48], master[48], c_hs[48], s_hs[48], c_ap_stash[48], res_master[48];
    uint8_t client_random[32], sid[32];
    uint8_t x25519_priv[32], hx25519_priv[32], p256_priv[32]; uint8_t *mlkem_sk; int group;   // hx25519: x25519 half of the hybrid share
    int psk_offered, psk_hash; uint8_t psk[48]; size_t psk_len;
    uint8_t cookie[256]; size_t cookie_len;
    int ch_mask, ch1_mask, hrr_group, reuse_shares;   // key shares in the last / first ClientHello, group named by HRR
    uint8_t ch1_digest[32];               // server: what ClientHello2 must repeat (ch_repeat_digest)
    tcache_t *ch1_ticket;                 // client: the ticket offered in ClientHello1, offered again in ClientHello2
    size_t peer_rsl; int peer_sent_rsl;   // peer_sent_rsl: the ClientHello had record_size_limit
    uint64_t ee_exts;                     // client: extension types < 64 seen in EncryptedExtensions
    const cert_slot *slot;
    char alpn_sel[256]; char err[160];   // alpn_sel: a protocol name of up to 255 bytes, NUL-terminated
    uint64_t rec_in, rec_out;
    // QUIC mode (R10): no record layer; handshake bytes and secrets go through the event queue q_ev
    int quic, q_rlevel, q_wlevel, q_oom, q_tp_sent;   // q_rlevel / q_wlevel: levels of incoming / outgoing handshake bytes
    uint8_t *q_tp; size_t q_tp_len;                    // our quic_transport_parameters
    qev_t *q_ev; size_t q_nev, q_cap, q_head;          // events q_ev[q_head..q_nev) not yet returned
    uint8_t *q_last; size_t q_last_len;                // data of the event returned last, freed at the next call
    int q_early, q_early_offered, q_early_accepted, early_suite;   // 0-RTT: enabled; client offered; accepted; suite of the PSK
    uint8_t *q_sdata; size_t q_sdata_len;              // client: kept with tickets received on this connection
    uint8_t q_ectx[32];                                // server: SHA-256 of the 0-RTT context, in tickets and compared on 0-RTT
};

// first cause wins: a later, more generic failure (e.g. the internal_error alert that follows an
// allocation failure) does not replace it; RKTTLS_E_STATE is not sticky
static void set_code(rkttls *t, int code) { if (!t->code || t->code == RKTTLS_E_STATE) t->code = code; }
static int rand_t(rkttls *t, void *buf, size_t n);
static const char *suite_name(int s) { return s == SUITE_AES128 ? "TLS_AES_128_GCM_SHA256" : s == SUITE_AES256 ? "TLS_AES_256_GCM_SHA384" : s == SUITE_CHACHA ? "TLS_CHACHA20_POLY1305_SHA256" : "none"; }

// ---------------------------------------------------------------- ALPN lists ("h2,http/1.1")
static int alpn_nth(const char *list, int n, const char **p, size_t *len) {
    if (!list) return 0;
    const char *s = list;
    for (int i = 0;; i++) { const char *e = strchr(s, ','); size_t l = e ? (size_t)(e - s) : strlen(s); if (i == n) { if (!l) return 0; *p = s; *len = l; return 1; } if (!e) return 0; s = e + 1; }
}
// RFC 7301 §3.1: every protocol name is 1..255 bytes and the encoded list fits its 16-bit length
static int alpn_list_ok(const char *list) {
    size_t total = 0;
    for (const char *s = list;;) {
        const char *e = strchr(s, ','); size_t l = e ? (size_t)(e - s) : strlen(s);
        if (l == 0 || l > 255) return 0;
        total += 1 + l; if (total > 65535) return 0;
        if (!e) return 1;
        s = e + 1;
    }
}
static const char *ctx_set_alpn(rkttls_ctx *c, const char *alpn) {   // NULL or the error
    if (!alpn) return NULL;
    if (!alpn_list_ok(alpn)) return "invalid ALPN list (comma-separated protocol names of 1-255 bytes)";
    return (c->alpn = RK_STRDUP(alpn)) ? NULL : "out of memory";
}
static int alpn_has(const char *list, const uint8_t *proto, size_t plen) {
    const char *p; size_t l; for (int i = 0; alpn_nth(list, i, &p, &l); i++) if (l == plen && !memcmp(p, proto, plen)) return 1; return 0;
}

// ---------------------------------------------------------------- contexts
static int server_scheme(int key_type) {
    switch (key_type) { case KEY_EC_P256: return SS_ECDSA_P256; case KEY_EC_P384: return SS_ECDSA_P384; case KEY_EC_P521: return SS_ECDSA_P521; case KEY_RSA: return SS_RSA_PSS_SHA256; default: return 0; }
}
// a certificate chain and its key, from files (paths) or from memory (PEM bytes)
static int ctx_add_slot(rkttls_ctx *c, const char *chain_path, const char *chain_pem, size_t chain_len,
                        const char *key_path, const char *key_pem, size_t key_len) {
    if (c->nslots >= 8) { c->err = "too many certificates"; return 0; }
    cert_slot *s = &c->slots[c->nslots];
    long skipped = 0;
    s->nchain = chain_path ? pem_read_certs(chain_path, &s->chain, &skipped) : pem_parse_certs(chain_pem, chain_len, &s->chain, &skipped);
    if (s->nchain <= 0) { if (s->nchain == 0) free(s->chain); s->chain = NULL; s->nchain = 0; c->err = "cannot read certificate chain"; return 0; }
    if (!(key_path ? priv_key_load(&s->key, key_path) : priv_key_parse(&s->key, key_pem, key_len))) {
        cert_entries_free(s->chain, s->nchain); s->chain = NULL; s->nchain = 0; c->err = "cannot read private key"; return 0; }
    s->scheme = server_scheme(s->key.type);
    c->nslots++; return 1;
}
int rkttls_ctx_add_cert(rkttls_ctx *c, const char *cert_pem, const char *key_pem) { return ctx_add_slot(c, cert_pem, NULL, 0, key_pem, NULL, 0); }
int rkttls_ctx_add_cert_pem(rkttls_ctx *c, const char *chain_pem, size_t chain_len, const char *key_pem, size_t key_len) {
    return ctx_add_slot(c, NULL, chain_pem, chain_len, NULL, key_pem, key_len);
}
static rkttls_ctx *server_ctx(void) {
    rkttls_ctx *c = RK_CALLOC(1, sizeof *c); if (!c) return NULL;
    c->is_server = 1; c->tickets = 1; c->hs_limit = SERVER_HS_LIMIT; pthread_mutex_init(&c->mu, NULL);
    c->replay.max = EARLY_ENTRIES; c->replay.window = EARLY_WINDOW_MS;
    if (!rand_fill(c->ticket_key, 16)) c->err = "random source failed";
    return c;
}
rkttls_ctx *rkttls_ctx_new_server(const char *cert_pem, const char *key_pem, const char *alpn) {
    rkttls_ctx *c = server_ctx(); if (!c || c->err) return c;
    if (!rkttls_ctx_add_cert(c, cert_pem, key_pem)) return c;
    c->err = ctx_set_alpn(c, alpn);
    return c;
}
rkttls_ctx *rkttls_ctx_new_server_pem(const char *chain_pem, size_t chain_len, const char *key_pem, size_t key_len, const char *alpn) {
    rkttls_ctx *c = server_ctx(); if (!c || c->err) return c;
    if (!rkttls_ctx_add_cert_pem(c, chain_pem, chain_len, key_pem, key_len)) return c;
    c->err = ctx_set_alpn(c, alpn);
    return c;
}
rkttls_ctx *rkttls_ctx_new_client(const char *ca_pem, int verify, const char *alpn) {
    rkttls_ctx *c = RK_CALLOC(1, sizeof *c); if (!c) return NULL;
    c->verify = verify; c->tickets = 1; c->hs_limit = CLIENT_HS_LIMIT; pthread_mutex_init(&c->mu, NULL);
    if (ca_pem) { c->ntrust = pem_read_certs(ca_pem, &c->trust, &c->trust_skipped); if (c->ntrust < 0) { c->ntrust = 0; c->err = "cannot read CA bundle"; return c; } }
    // with ca_pem NULL the anchors may come later from rkttls_ctx_add_trust_*; without any, verification fails closed
    if (ca_pem && verify && c->ntrust <= 0) { c->err = "verification requested but no trusted certificates"; return c; }
    c->err = ctx_set_alpn(c, alpn);
    return c;
}
// ---- trust anchors from memory (INTERFACE-REQUIREMENTS R3)
static int trust_append(rkttls_ctx *c, cert_entry *e, long n) {   // takes ownership of e[0..n) and of the array
    cert_entry *na = RK_REALLOC(c->trust, (size_t)(c->ntrust + n) * sizeof *na);
    if (!na) { cert_entries_free(e, n); c->err = "out of memory"; return 0; }
    memcpy(na + c->ntrust, e, (size_t)n * sizeof *e); free(e);
    c->trust = na; c->ntrust += n; return 1;
}
long rkttls_ctx_add_trust_pem(rkttls_ctx *c, const char *pem, size_t len) {
    if (!c || c->err || atomic_load_explicit(&c->frozen, memory_order_relaxed)) return -1;
    cert_entry *e = NULL; long n = pem_parse_certs(pem, len, &e, &c->trust_skipped);
    if (n < 0) { c->err = "out of memory"; return -1; }
    if (n == 0) { free(e); return 0; }
    return trust_append(c, e, n) ? n : -1;
}
int rkttls_ctx_add_trust_der(rkttls_ctx *c, const uint8_t *der, size_t len) {
    if (!c || c->err || atomic_load_explicit(&c->frozen, memory_order_relaxed)) return -1;
    cert_entry *e = RK_MALLOC(sizeof *e); if (!e) { c->err = "out of memory"; return -1; }
    int r = der_cert_entry(der, len, e);
    if (r <= 0) { free(e); if (r == 0) c->trust_skipped++; else c->err = "out of memory"; return r; }
    return trust_append(c, e, 1) ? 1 : -1;
}
long rkttls_ctx_trust_count(const rkttls_ctx *c) { return c->ntrust; }
long rkttls_ctx_trust_skipped(const rkttls_ctx *c) { return c->trust_skipped; }
void rkttls_ctx_set_tickets(rkttls_ctx *c, int e) { c->tickets = e; }
void rkttls_ctx_set_pq_eager(rkttls_ctx *c, int e) { c->pq_eager = e; }
void rkttls_ctx_set_alpn_lenient(rkttls_ctx *c, int e) { c->alpn_lenient = e; }
int rkttls_ctx_set_handshake_limit(rkttls_ctx *c, size_t bytes) {
    if (!c || bytes < 1 || bytes > MAX_HS_LIMIT || atomic_load_explicit(&c->frozen, memory_order_relaxed)) return -1;
    c->hs_limit = bytes; return 1;
}
int rkttls_ctx_set_early_data_replay(rkttls_ctx *c, size_t entries, uint32_t window_ms) {
    if (!c || !c->is_server || entries > MAX_EARLY_ENTRIES || window_ms > TICKET_LIFETIME * 1000u || atomic_load_explicit(&c->frozen, memory_order_relaxed)) return -1;
    c->replay.max = (uint32_t)entries; c->replay.window = window_ms; return 1;
}
const char *rkttls_ctx_error(const rkttls_ctx *c) { return c ? c->err : "null ctx"; }
void rkttls_ctx_free(rkttls_ctx *c) {
    if (!c) return;
    for (int i = 0; i < c->nslots; i++) { cert_entries_free(c->slots[i].chain, c->slots[i].nchain); priv_key_free(&c->slots[i].key); }
    cert_entries_free(c->trust, c->ntrust); free(c->alpn); free(c->replay.e); free(c->replay.bucket); pthread_mutex_destroy(&c->mu);
    rktcrypto_secure_clear((unsigned char *)c, 0, (intptr_t)sizeof *c); free(c);   // ticket key, cached PSKs
}

// ---------------------------------------------------------------- connection
static void drop_ch1_ticket(rkttls *t) {   // holds a PSK
    if (t->ch1_ticket) { rktcrypto_secure_clear((unsigned char *)t->ch1_ticket, 0, (intptr_t)sizeof *t->ch1_ticket); free(t->ch1_ticket); t->ch1_ticket = NULL; }
}
rkttls *rkttls_new(rkttls_ctx *ctx, int fd, const char *sni) {
    if (!ctx || ctx->err) return NULL;
    atomic_store_explicit(&ctx->frozen, 1, memory_order_relaxed);   // no trust changes once connections exist
    rkttls *t = RK_CALLOC(1, sizeof *t); if (!t) return NULL;
    t->ctx = ctx; t->fd = fd; t->is_server = ctx->is_server;
    t->state = ctx->is_server ? S_WAIT_CH : S_INIT; t->peer_rsl = MAX_PLAIN + 1;
    // a NULL sni silently skips the hostname check, so a failed copy must fail the connection
    t->alert_sent = t->alert_recv = -1;
    if (sni && !(t->sni = RK_STRDUP(sni))) { rkttls_free(t); return NULL; }
    if (!buf_reserve(&t->rb, MAX_REC + 64) || !buf_reserve(&t->ob, 2 * MAX_REC)) { rkttls_free(t); return NULL; }
    return t;
}
void rkttls_free(rkttls *t) {
    if (!t) return;
    buf_free(&t->rb); buf_free(&t->ob); buf_free(&t->pb); buf_free(&t->hb); buf_free(&t->tr); free(t->sni);
    for (size_t i = t->q_head; i < t->q_nev; i++) if (t->q_ev[i].data) { rktcrypto_secure_clear(t->q_ev[i].data, 0, (intptr_t)t->q_ev[i].len); free(t->q_ev[i].data); }
    free(t->q_ev); free(t->q_tp); free(t->q_sdata);
    if (t->q_last) { rktcrypto_secure_clear(t->q_last, 0, (intptr_t)t->q_last_len); free(t->q_last); }
    if (t->mlkem_sk) { rktcrypto_secure_clear(t->mlkem_sk, 0, MLKEM_SK + MLKEM_PK); free(t->mlkem_sk); }
    drop_ch1_ticket(t);
    rktcrypto_secure_clear((unsigned char *)t, 0, (intptr_t)sizeof *t); free(t);   // traffic and handshake secrets live in *t
}
int rkttls_handshake_done(const rkttls *t) { return t->done; }
int rkttls_resumed(const rkttls *t) { return t->resumed; }
int rkttls_hrr(const rkttls *t) { return t->hrr; }
const char *rkttls_error_string(const rkttls *t) { return t->err; }
const char *rkttls_cipher_name(const rkttls *t) { return suite_name(t->suite); }
const char *rkttls_alpn_selected(const rkttls *t) { return t->alpn_sel; }
const char *rkttls_sni(const rkttls *t) { return t->sni_recv; }
const char *rkttls_group_name(const rkttls *t) { return t->group == GROUP_X25519 ? "x25519" : t->group == GROUP_P256 ? "secp256r1" : t->group == GROUP_X25519MLKEM768 ? "X25519MLKEM768" : "none"; }
uint64_t rkttls_records_in(const rkttls *t) { return t->rec_in; }
uint64_t rkttls_records_out(const rkttls *t) { return t->rec_out; }

// ---------------------------------------------------------------- raw I/O
// Process-wide counters, updated from every thread that drives a connection: relaxed atomics
// (ROADMAP §2 #5). errno is saved right after each system call, before anything else can change it.
static _Atomic uint64_t g_sends, g_send_eagain, g_recvs, g_recv_eagain, g_recv_bytes, g_send_bytes;
static void count(_Atomic uint64_t *c, uint64_t v) { atomic_fetch_add_explicit(c, v, memory_order_relaxed); }
void rkttls_counters(uint64_t out[6]) {
    _Atomic uint64_t *c[6] = { &g_sends, &g_send_eagain, &g_recvs, &g_recv_eagain, &g_recv_bytes, &g_send_bytes };
    for (int i = 0; i < 6; i++) out[i] = atomic_load_explicit(c[i], memory_order_relaxed);
}
// With MSG_NOSIGNAL a peer that has closed yields EPIPE instead of SIGPIPE killing the process
// (ROADMAP §2 #6). Where it does not exist the caller has to set SO_NOSIGPIPE or ignore SIGPIPE.
#ifdef MSG_NOSIGNAL
#define SEND_FLAGS MSG_NOSIGNAL
#else
#define SEND_FLAGS 0
#endif
static int flush_out(rkttls *t) {
    if (t->quic) return RKTTLS_OK;   // QUIC: output goes through the event queue
    if (t->engine) return t->opos < t->ob.n ? RKTTLS_WANT_WRITE : RKTTLS_OK;   // output waits for rkttls_output
    while (t->opos < t->ob.n) {
        ssize_t w = send(t->fd, t->ob.p + t->opos, t->ob.n - t->opos, SEND_FLAGS); int e = errno; count(&g_sends, 1);
        if (w > 0) { t->opos += (size_t)w; count(&g_send_bytes, (uint64_t)w); continue; }
        if (w < 0 && (e == EAGAIN || e == EWOULDBLOCK)) { count(&g_send_eagain, 1); if (t->opos) { buf_consume(&t->ob, t->opos); t->opos = 0; } return RKTTLS_WANT_WRITE; }
        if (w < 0 && e == EINTR) continue;
        snprintf(t->err, sizeof t->err, "send: %s", strerror(e)); set_code(t, RKTTLS_E_IO); return RKTTLS_ERROR;
    }
    t->ob.n = 0; t->opos = 0; return RKTTLS_OK;
}
static int fill_in(rkttls *t) {
    if (t->engine) return t->in_eof ? RKTTLS_EOF : RKTTLS_WANT_READ;   // input arrives through rkttls_input
    if (!buf_reserve(&t->rb, 4096)) { if (!t->err[0]) snprintf(t->err, sizeof t->err, "out of memory"); set_code(t, RKTTLS_E_NOMEM); t->state = S_ERROR; return RKTTLS_ERROR; }
    ssize_t r = recv(t->fd, t->rb.p + t->rb.n, t->rb.cap - t->rb.n, 0); int e = errno; count(&g_recvs, 1);
    if (r > 0) { t->rb.n += (size_t)r; count(&g_recv_bytes, (uint64_t)r); return RKTTLS_OK; }
    if (r == 0) return RKTTLS_EOF;   // transport end of file; whether that is clean depends on close_notify (R4)
    if (e == EAGAIN || e == EWOULDBLOCK) { count(&g_recv_eagain, 1); return RKTTLS_WANT_READ; }
    if (e == EINTR) return RKTTLS_WANT_READ;
    snprintf(t->err, sizeof t->err, "recv: %s", strerror(e)); set_code(t, RKTTLS_E_IO); return RKTTLS_ERROR;
}

// ---------------------------------------------------------------- keys & transcript
static void set_traffic(rkttls *t, dir_t *d, const uint8_t *secret) {
    memcpy(d->secret, secret, (size_t)t->hl);
    rktcrypto_tls13_traffic_keys(t->hash, secret, d->key, t->kl, d->iv, 12);
    d->key_len = t->kl;
    intptr_t xs = rktcrypto_aead_expanded_key_size(t->aead);
    if (xs > 0 && xs <= (intptr_t)sizeof d->xkey && rktcrypto_aead_expand_key(t->aead, d->key, t->kl, d->xkey, xs)) d->xkey_len = xs; else d->xkey_len = 0;
    d->seq = 0; d->active = 1;
}
// ---- QUIC event queue (R10). WRITE_DATA for the level of the last queued, not yet returned event is
// appended to it. A failed allocation sets q_oom, reported as out of memory by the caller.
static int quic_queue(rkttls *t, int kind, int level, int suite, const uint8_t *data, size_t len) {
    if (t->q_oom) return 0;
    if (kind == RKTTLS_QEV_WRITE_DATA && t->q_nev > t->q_head) {
        qev_t *e = &t->q_ev[t->q_nev - 1];
        if (e->kind == kind && e->level == level) {
            uint8_t *np = RK_MALLOC(e->len + len); if (!np) { t->q_oom = 1; return 0; }
            memcpy(np, e->data, e->len); memcpy(np + e->len, data, len);
            rktcrypto_secure_clear(e->data, 0, (intptr_t)e->len); free(e->data); e->data = np; e->len += len;
            return 1;
        }
    }
    if (t->q_nev == t->q_cap) {
        size_t nc = t->q_cap ? 2 * t->q_cap : 8; qev_t *na = RK_REALLOC(t->q_ev, nc * sizeof *na);
        if (!na) { t->q_oom = 1; return 0; }
        t->q_ev = na; t->q_cap = nc;
    }
    uint8_t *copy = NULL;
    if (len) { if (!(copy = RK_MALLOC(len))) { t->q_oom = 1; return 0; } memcpy(copy, data, len); }
    t->q_ev[t->q_nev++] = (qev_t){ kind, level, suite, copy, len };
    return 1;
}
// Start using a traffic secret: the record keys of one direction, or in QUIC mode an event for the caller.
static void install_secret(rkttls *t, int write, int level, const uint8_t *secret) {
    if (!t->quic) { set_traffic(t, write ? &t->wr : &t->rd, secret); return; }
    quic_queue(t, write ? RKTTLS_QEV_SET_WRITE_SECRET : RKTTLS_QEV_SET_READ_SECRET, level, t->suite, secret, (size_t)t->hl);
    if (write) t->q_wlevel = level; else t->q_rlevel = level;
}
static const uint8_t *dir_key(const dir_t *d, intptr_t *len) { if (d->xkey_len) { *len = d->xkey_len; return d->xkey; } *len = d->key_len; return d->key; }
static void thash(rkttls *t, uint8_t *out) { rktcrypto_tls13_transcript_hash(t->hash, t->tr.p, 0, (intptr_t)t->tr.n, out); }
// HRR: replace the transcript with message_hash(ClientHello1)
static void transcript_hrr_reset(rkttls *t) {
    uint8_t h[48]; thash(t, h);
    t->tr.n = 0; uint8_t hdr[4] = { HS_MESSAGE_HASH, 0, 0, (uint8_t)t->hl }; buf_put(&t->tr, hdr, 4); buf_put(&t->tr, h, (size_t)t->hl);
}
static int choose_suite_params(rkttls *t, int suite) {
    t->suite = suite;
    switch (suite) {
    case SUITE_AES128: t->aead = RKTCRYPTO_AEAD_AES128_GCM; t->hash = RKTCRYPTO_SHA256; break;
    case SUITE_AES256: t->aead = RKTCRYPTO_AEAD_AES256_GCM; t->hash = RKTCRYPTO_SHA384; break;
    case SUITE_CHACHA: t->aead = RKTCRYPTO_AEAD_CHACHA20_POLY1305; t->hash = RKTCRYPTO_SHA256; break;
    default: return 0;
    }
    t->hl = rktcrypto_digest_size(t->hash); t->kl = rktcrypto_aead_key_size(t->aead);
    return 1;
}
static int suite_hash(int suite) { return suite == SUITE_AES256 ? RKTCRYPTO_SHA384 : RKTCRYPTO_SHA256; }
static void empty_hash(int hash, uint8_t *out) { rktcrypto_tls13_transcript_hash(hash, (const uint8_t *)"", 0, 0, out); }
// early secret from a PSK (or zeros); binder key derivation for resumption PSKs
static void derive_early(int hash, const uint8_t *psk, size_t psklen, uint8_t *early) { rktcrypto_tls13_extract(hash, NULL, 0, psklen ? psk : NULL, (intptr_t)psklen, early); }
static void psk_binder(int hash, const uint8_t *psk, size_t psklen, const uint8_t *th, uint8_t *out) {
    uint8_t early[48], eh[48], bk[48], fk[48]; intptr_t hl = rktcrypto_digest_size(hash);
    derive_early(hash, psk, psklen, early); empty_hash(hash, eh);
    rktcrypto_tls13_derive_secret(hash, early, (const uint8_t *)"res binder", 10, eh, bk);
    rktcrypto_tls13_finished_key(hash, bk, fk); rktcrypto_tls13_verify_data(hash, fk, th, out); (void)hl;
}
static void derive_handshake(rkttls *t, const uint8_t *ecdhe, size_t elen) {
    uint8_t early[48], derived[48], eh[48], th[48];
    empty_hash(t->hash, eh);
    derive_early(t->hash, t->psk, t->resumed ? t->psk_len : 0, early);
    rktcrypto_tls13_derive_secret(t->hash, early, (const uint8_t *)"derived", 7, eh, derived);
    rktcrypto_tls13_extract(t->hash, derived, t->hl, ecdhe, (intptr_t)elen, t->hs_secret);
    thash(t, th);
    rktcrypto_tls13_derive_secret(t->hash, t->hs_secret, (const uint8_t *)"c hs traffic", 12, th, t->c_hs);
    rktcrypto_tls13_derive_secret(t->hash, t->hs_secret, (const uint8_t *)"s hs traffic", 12, th, t->s_hs);
    rktcrypto_tls13_derive_secret(t->hash, t->hs_secret, (const uint8_t *)"derived", 7, eh, derived);
    rktcrypto_tls13_extract(t->hash, derived, t->hl, NULL, 0, t->master);
}
static void derive_app(rkttls *t, uint8_t *c_ap, uint8_t *s_ap) {
    uint8_t th[48]; thash(t, th);
    rktcrypto_tls13_derive_secret(t->hash, t->master, (const uint8_t *)"c ap traffic", 12, th, c_ap);
    rktcrypto_tls13_derive_secret(t->hash, t->master, (const uint8_t *)"s ap traffic", 12, th, s_ap);
}
// After the handshake: the ephemeral key-exchange private keys and the handshake-stage secrets are
// not used again. res_master (tickets), master (future exporter) and the traffic secrets stay.
static void clear_handshake_secrets(rkttls *t) {
    drop_ch1_ticket(t);
    rktcrypto_secure_clear(t->x25519_priv, 0, (intptr_t)sizeof t->x25519_priv);
    rktcrypto_secure_clear(t->hx25519_priv, 0, (intptr_t)sizeof t->hx25519_priv);
    rktcrypto_secure_clear(t->p256_priv, 0, (intptr_t)sizeof t->p256_priv);
    if (t->mlkem_sk) { rktcrypto_secure_clear(t->mlkem_sk, 0, MLKEM_SK + MLKEM_PK); free(t->mlkem_sk); t->mlkem_sk = NULL; }
    rktcrypto_secure_clear(t->hs_secret, 0, (intptr_t)sizeof t->hs_secret);
    rktcrypto_secure_clear(t->c_hs, 0, (intptr_t)sizeof t->c_hs); rktcrypto_secure_clear(t->s_hs, 0, (intptr_t)sizeof t->s_hs);
    rktcrypto_secure_clear(t->c_ap_stash, 0, (intptr_t)sizeof t->c_ap_stash);
    rktcrypto_secure_clear(t->psk, 0, (intptr_t)sizeof t->psk); t->psk_len = 0;
}
static void derive_res_master(rkttls *t) { uint8_t th[48]; thash(t, th); rktcrypto_tls13_derive_secret(t->hash, t->master, (const uint8_t *)"res master", 10, th, t->res_master); }
static void finished_verify_data(rkttls *t, const uint8_t *base, uint8_t *out) {
    uint8_t fk[48], th[48]; rktcrypto_tls13_finished_key(t->hash, base, fk); thash(t, th); rktcrypto_tls13_verify_data(t->hash, fk, th, out);
}
static int key_update_dir(rkttls *t, dir_t *d) {
    uint8_t ns[48]; if (!rktcrypto_tls13_expand_label(t->hash, d->secret, t->hl, (const uint8_t *)"traffic upd", 11, NULL, 0, ns, t->hl)) return 0;
    set_traffic(t, d, ns); return 1;
}

// ---------------------------------------------------------------- key exchange
static void x25519_pub(const uint8_t *priv, uint8_t *pub) { static const uint8_t base[32] = { 9 }; rktcrypto_x25519(pub, priv, base); }
// generate our share for `group`, append to `m`
static int gen_share(rkttls *t, int group, buf_t *m) {
    uint8_t pub[MLKEM_PK + 32];
    if (group == GROUP_X25519 && t->reuse_shares) { x25519_pub(t->x25519_priv, pub); buf_put(m, pub, 32); return 1; }
    if (group == GROUP_P256 && t->reuse_shares) { if (!rktcrypto_p256_pubkey(pub, t->p256_priv)) return 0; buf_put(m, pub, 65); return 1; }
    if (group == GROUP_X25519) { do { if (!rand_t(t, t->x25519_priv, 32)) return 0; x25519_pub(t->x25519_priv, pub); } while (!memcmp(pub, (uint8_t[32]){0}, 32)); buf_put(m, pub, 32); return 1; }
    if (group == GROUP_P256) { do { if (!rand_t(t, t->p256_priv, 32)) return 0; } while (!rktcrypto_p256_pubkey(pub, t->p256_priv)); buf_put(m, pub, 65); return 1; }
    if (group == GROUP_X25519MLKEM768) {
        if (t->reuse_shares && t->mlkem_sk) { memcpy(pub, t->mlkem_sk + MLKEM_SK, MLKEM_PK); x25519_pub(t->hx25519_priv, pub + MLKEM_PK); buf_put(m, pub, MLKEM_PK + 32); return 1; }
        if (!t->mlkem_sk && !(t->mlkem_sk = RK_MALLOC(MLKEM_SK + MLKEM_PK))) { set_code(t, RKTTLS_E_NOMEM); return 0; }   // secret key, then public key
        if (!rktcrypto_mlkem768_keypair(pub, t->mlkem_sk)) return 0;
        memcpy(t->mlkem_sk + MLKEM_SK, pub, MLKEM_PK);
        do { if (!rand_t(t, t->hx25519_priv, 32)) return 0; x25519_pub(t->hx25519_priv, pub + MLKEM_PK); } while (!memcmp(pub + MLKEM_PK, (uint8_t[32]){0}, 32));
        buf_put(m, pub, MLKEM_PK + 32); return 1;
    }
    return 0;
}
// client: shared secret from the server's share
static int client_shared(rkttls *t, const uint8_t *peer, size_t plen, uint8_t *out, size_t *olen) {
    switch (t->group) {
    case GROUP_X25519: if (plen != 32 || !rktcrypto_x25519(out, t->x25519_priv, peer)) return 0; *olen = 32; return 1;
    case GROUP_P256: if (plen != 65 || !rktcrypto_p256_ecdh(out, t->p256_priv, peer)) return 0; *olen = 32; return 1;
    case GROUP_X25519MLKEM768:
        if (plen != MLKEM_CT + 32 || !t->mlkem_sk) return 0;
        if (!rktcrypto_mlkem768_decaps(out, peer, t->mlkem_sk)) return 0;
        if (!rktcrypto_x25519(out + 32, t->hx25519_priv, peer + MLKEM_CT)) return 0;
        *olen = 64; return 1;
    }
    return 0;
}
// server: respond to the client's share: our share appended to `m`, shared secret to out.
// 1 ok, 0 unusable peer share, -1 local failure (randomness or memory)
static int server_shared(rkttls *t, const uint8_t *peer, size_t plen, buf_t *m, uint8_t *out, size_t *olen) {
    uint8_t pub[MLKEM_CT + 32];
    switch (t->group) {
    case GROUP_X25519: if (plen != 32) return 0; if (!gen_share(t, GROUP_X25519, m)) return -1; if (!rktcrypto_x25519(out, t->x25519_priv, peer)) return 0; *olen = 32; return 1;
    case GROUP_P256: if (plen != 65) return 0; if (!gen_share(t, GROUP_P256, m)) return -1; if (!rktcrypto_p256_ecdh(out, t->p256_priv, peer)) return 0; *olen = 32; return 1;
    case GROUP_X25519MLKEM768:
        if (plen != MLKEM_PK + 32) return 0;
        if (!rktcrypto_mlkem768_encaps(pub, out, peer)) return 0;
        do { if (!rand_t(t, t->hx25519_priv, 32)) return -1; x25519_pub(t->hx25519_priv, pub + MLKEM_CT); } while (!memcmp(pub + MLKEM_CT, (uint8_t[32]){0}, 32));
        if (!rktcrypto_x25519(out + 32, t->hx25519_priv, peer + MLKEM_PK)) return 0;
        buf_put(m, pub, MLKEM_CT + 32); *olen = 64; return 1;
    }
    return 0;
}
static int group_supported(unsigned g) { return g == GROUP_X25519 || g == GROUP_P256 || g == GROUP_X25519MLKEM768; }

// ---------------------------------------------------------------- record send
static int send_record(rkttls *t, int type, const uint8_t *data, size_t n);
static int fatal(rkttls *t, int desc, const char *msg);
static int maybe_key_update(rkttls *t) {
    if (!t->done || t->in_ku || t->wr.seq < KU_RECORD_LIMIT) return RKTTLS_OK;
    t->in_ku = 1; uint8_t m[5] = { HS_KEY_UPDATE, 0, 0, 1, 0 }; int r = send_record(t, CT_HS, m, 5); t->in_ku = 0;
    if (r != RKTTLS_OK) return r;
    return key_update_dir(t, &t->wr) ? RKTTLS_OK : RKTTLS_ERROR;
}
// no alert from here: send_record is also how alerts go out
static int record_nomem(rkttls *t) { if (!t->err[0]) snprintf(t->err, sizeof t->err, "out of memory"); set_code(t, RKTTLS_E_NOMEM); t->state = S_ERROR; return RKTTLS_ERROR; }
static int send_record(rkttls *t, int type, const uint8_t *data, size_t n) {
    // QUIC: handshake bytes become WRITE_DATA at the current write level; no alert or change_cipher_spec
    // records are sent (RFC 9001 4.8, 8.4): the caller reports rkttls_alert_sent in CONNECTION_CLOSE
    if (t->quic) { if (type == CT_HS && !quic_queue(t, RKTTLS_QEV_WRITE_DATA, t->q_wlevel, 0, data, n)) return record_nomem(t); return RKTTLS_OK; }
    if (type == CT_APP) t->ku_resp_pending = 0;   // a later KeyUpdate request needs its own answer before more data
    size_t maxp = t->peer_rsl > 1 && t->peer_rsl - 1 < MAX_PLAIN ? t->peer_rsl - 1 : MAX_PLAIN;
    do {
        size_t chunk = n > maxp ? maxp : n;
        if (t->wr.active) {
            uint8_t inner[MAX_PLAIN + 1]; memcpy(inner, data, chunk); inner[chunk] = (uint8_t)type;
            if (!buf_reserve(&t->ob, 5 + chunk + 1 + 16)) return record_nomem(t);
            intptr_t kl; const uint8_t *k = dir_key(&t->wr, &kl);
            intptr_t rl = rktcrypto_tls13_record_seal(t->aead, k, kl, t->wr.iv, 12, t->wr.seq, inner, (intptr_t)chunk + 1, t->ob.p + t->ob.n);
            if (rl <= 0) return fatal(t, A_INTERNAL_ERROR, "record seal failed");
            t->ob.n += (size_t)rl; t->wr.seq++;
        } else {
            uint8_t h[5] = { (uint8_t)type, 3, 3, (uint8_t)(chunk >> 8), (uint8_t)chunk };
            buf_put(&t->ob, h, 5); buf_put(&t->ob, data, chunk); if (t->ob.oom) return record_nomem(t);
        }
        t->rec_out++; data += chunk; n -= chunk;
        if (type == CT_APP) { int r = maybe_key_update(t); if (r != RKTTLS_OK) return r; }
    } while (n > 0);
    return RKTTLS_OK;
}
static int send_alert(rkttls *t, int level, int desc) { uint8_t a[2] = { (uint8_t)level, (uint8_t)desc }; return send_record(t, CT_ALERT, a, 2); }
static int alert_code(int desc) {   // the error code a fatal alert implies unless a more specific one was recorded
    switch (desc) {
    case A_INTERNAL_ERROR: return RKTTLS_E_INTERNAL;
    case A_HANDSHAKE_FAILURE: case A_PROTOCOL_VERSION: return RKTTLS_E_HANDSHAKE;
    case A_NO_APPLICATION_PROTOCOL: return RKTTLS_E_ALPN;
    case A_UNKNOWN_CA: return RKTTLS_E_CERT_UNTRUSTED;
    case A_CERTIFICATE_EXPIRED: return RKTTLS_E_CERT_EXPIRED;
    case A_BAD_CERTIFICATE: return RKTTLS_E_CERT_BAD;
    default: return RKTTLS_E_PROTOCOL;
    }
}
static int fatal(rkttls *t, int desc, const char *msg) {
    if (msg != t->err && (!t->err[0] || t->code == RKTTLS_E_STATE)) snprintf(t->err, sizeof t->err, "%s", msg);
    set_code(t, alert_code(desc));
    if (t->state != S_ERROR) { t->state = S_ERROR; t->alert_sent = desc; send_alert(t, 2, desc); flush_out(t); }
    return RKTTLS_ERROR;
}
static int nomem(rkttls *t) { set_code(t, RKTTLS_E_NOMEM); return fatal(t, A_INTERNAL_ERROR, "out of memory"); }
static int rand_t(rkttls *t, void *buf, size_t n) { if (rand_fill(buf, n)) return 1; set_code(t, RKTTLS_E_RANDOM); return 0; }
// extension types seen in one message: RFC 8446 §4.2 forbids a type appearing twice (ROADMAP §2 #8)
typedef struct { uint16_t t[64]; int n; } extset;
static int ext_seen(extset *s, unsigned et) {   // 1 duplicate, -1 more than 64 extensions, 0 new
    for (int k = 0; k < s->n; k++) if (s->t[k] == et) return 1;
    if (s->n == (int)(sizeof s->t / sizeof s->t[0])) return -1;
    s->t[s->n++] = (uint16_t)et; return 0;
}
static int ext_dup_fatal(rkttls *t, int d) { return d > 0 ? fatal(t, A_ILLEGAL_PARAMETER, "duplicate extension") : fatal(t, A_DECODE_ERROR, "too many extensions"); }
static int group_mask(int g) { return g == GROUP_X25519 ? SH_X25519 : g == GROUP_P256 ? SH_P256 : g == GROUP_X25519MLKEM768 ? SH_MLKEM : 0; }
// SHA-256 of what ClientHello2 must repeat from ClientHello1 (RFC 8446 §4.1.2): everything up to the extensions,
// p[0..fixed), and every extension except those the client may change after our HelloRetryRequest, which has no
// cookie: key_share, pre_shared_key, early_data (dropped) and padding. encrypted_client_hello is left out as well: a
// client that uses it seals the second ClientHello anew. The extensions, exts[0..n) already checked for framing and
// duplicates, count in the order of their types, so a client that sends them in another order is not refused.
static void ch_repeat_digest(const uint8_t *p, size_t fixed, const uint8_t *exts, size_t n, uint8_t out[32]) {
    uint8_t in[(1 + 64) * 36]; size_t m = 0, i = 0;
    rktcrypto_digest_oneshot(RKTCRYPTO_SHA256, p, 0, (intptr_t)fixed, in, 0, 32); m = 32;
    while (i + 4 <= n) {
        unsigned et = rd16(exts + i); size_t ln = rd16(exts + i + 2); const uint8_t *e = exts + i; i += 4 + ln;
        if (et == EXT_KEY_SHARE || et == EXT_PSK || et == EXT_EARLY_DATA || et == EXT_PADDING || et == EXT_ECH) continue;
        size_t at = m; while (at > 32 && rd16(in + at - 34) > et) at -= 34;   // entries of 34 bytes: type, digest
        memmove(in + at + 34, in + at, m - at); in[at] = (uint8_t)(et >> 8); in[at + 1] = (uint8_t)et;
        rktcrypto_digest_oneshot(RKTCRYPTO_SHA256, e, 0, (intptr_t)(4 + ln), in + at + 2, 0, 32); m += 34;
    }
    rktcrypto_digest_oneshot(RKTCRYPTO_SHA256, in, 0, (intptr_t)m, out, 0, 32);
}
// RFC 8446 §5.1: handshake messages must not span a key change; the message before one must end its record (#10)
static const char KEY_CHANGE_ALIGN[] = "handshake data after a message that precedes a key change";
static int conn_oom(const rkttls *t) { return t->rb.oom || t->ob.oom || t->pb.oom || t->hb.oom || t->tr.oom || t->q_oom; }
static int send_hs(rkttls *t, const buf_t *m) {
    if (m->oom) return nomem(t);
    buf_put(&t->tr, m->p, m->n); if (t->tr.oom) return nomem(t);
    return send_record(t, CT_HS, m->p, m->n);
}
// send a handshake message and free its buffer; RKTTLS_ERROR when that failed or the connection is in error
static int send_hs_free(rkttls *t, buf_t *m) {
    int r = send_hs(t, m); free(m->p); m->p = NULL;
    return r == RKTTLS_ERROR || t->state == S_ERROR ? RKTTLS_ERROR : r;
}
static int send_ccs(rkttls *t) { if (t->quic) return RKTTLS_OK; uint8_t ccs = 1; int r = send_record(t, CT_CCS, &ccs, 1); return r == RKTTLS_ERROR || t->state == S_ERROR ? RKTTLS_ERROR : r; }

// ---------------------------------------------------------------- record receive
static int on_alert(rkttls *t, const uint8_t *p, size_t n) {
    if (n < 2) return fatal(t, A_DECODE_ERROR, "short alert");
    t->alert_recv = p[1];
    if (p[1] == A_CLOSE_NOTIFY) { t->closed = 1; t->peer_close_notify = 1; return RKTTLS_CLOSED; }
    snprintf(t->err, sizeof t->err, "peer alert %d (level %d)", p[1], p[0]); set_code(t, RKTTLS_E_PEER_ALERT); t->state = S_ERROR; return RKTTLS_ERROR;
}
static int recv_record(rkttls *t) {
    if (t->rb.n < 5) return RKTTLS_WANT_READ;
    uint32_t h = rkttls_rec_hdr(t->rb.p); int type = (int)(h >> 16); size_t len = h & 0xffff;
    if (len > MAX_PLAIN + 256) return fatal(t, A_RECORD_OVERFLOW, "record too large");
    if ((!t->rd.active || type == CT_CCS) && len > MAX_PLAIN) return fatal(t, A_RECORD_OVERFLOW, "plaintext record longer than 2^14 bytes");   // §5.1
    if (t->rb.n < 5 + len) return RKTTLS_WANT_READ;
    const uint8_t *rec = t->rb.p; int r = RKTTLS_OK;
    t->rec_in++;
    if (type == CT_CCS) {   // §5: dropped if it is the single byte 0x01 between the first ClientHello and the peer Finished
        if (len != 1 || rec[5] != 1 || t->done || (t->is_server && t->state == S_WAIT_CH && !t->hrr)) r = fatal(t, A_UNEXPECTED_MESSAGE, "unexpected change_cipher_spec");
    }
    else if (t->rd.active) {
        if (type != CT_APP) r = fatal(t, A_UNEXPECTED_MESSAGE, "plaintext record after keys");
        else {
            uint8_t inner[MAX_PLAIN + 256]; intptr_t kl; const uint8_t *k = dir_key(&t->rd, &kl);
            intptr_t il = rktcrypto_tls13_record_open(t->aead, k, kl, t->rd.iv, 12, t->rd.seq, rec, (intptr_t)(5 + len), inner);
            if (il < 0) r = fatal(t, A_BAD_RECORD_MAC, "record authentication failed");
            else if (il > MAX_PLAIN + 1) r = fatal(t, A_RECORD_OVERFLOW, "inner plaintext longer than 2^14 + 1 bytes");   // §5.4 (#11)
            else {
                t->rd.seq++;
                long idx = rkttls_inner_strip(inner, (size_t)il);
                if (idx < 0) r = fatal(t, A_UNEXPECTED_MESSAGE, "empty inner plaintext");
                else {
                    int ct = inner[idx]; size_t pl = (size_t)idx;
                    if (ct == CT_HS) { buf_put(&t->hb, inner, pl); if (t->hb.oom) r = nomem(t); }
                    else if (ct == CT_APP) { if (!t->done) r = fatal(t, A_UNEXPECTED_MESSAGE, t->is_server ? "early data not supported" : "application data before the server Finished"); else { buf_put(&t->pb, inner, pl); if (t->pb.oom) r = nomem(t); } }
                    else if (ct == CT_ALERT) r = on_alert(t, inner, pl);
                    else r = fatal(t, A_UNEXPECTED_MESSAGE, "bad inner content type");
                }
            }
        }
    } else {
        if (type == CT_HS) { buf_put(&t->hb, rec + 5, len); if (t->hb.oom) r = nomem(t); }
        else if (type == CT_ALERT) r = on_alert(t, rec + 5, len);
        else r = fatal(t, A_UNEXPECTED_MESSAGE, "unexpected plaintext record type");
    }
    buf_consume(&t->rb, 5 + len);
    return r;
}
// a message longer than the context's limit is refused once its header is here, so that a peer that is not
// authenticated yet makes a connection hold at most the limit, not the 2^24 bytes the length field can name
static int hs_peek(rkttls *t, int *type, const uint8_t **body, size_t *blen) {
    if (t->hb.n < 4) return 0;
    size_t l = rd24(t->hb.p + 1); if (l > t->ctx->hs_limit) return -1;
    if (t->hb.n < 4 + l) return 0;
    *type = t->hb.p[0]; *body = t->hb.p + 4; *blen = l; return 1;
}
static int hs_pending(rkttls *t) { int type; const uint8_t *body; size_t blen; return hs_peek(t, &type, &body, &blen) != 0; }   // a whole message, or one too long
static void hs_consume(rkttls *t, size_t blen, int to_transcript) { if (to_transcript) buf_put(&t->tr, t->hb.p, 4 + blen); buf_consume(&t->hb, 4 + blen); }

// ---------------------------------------------------------------- CertificateVerify
static const char CV_CTX_SERVER[] = "TLS 1.3, server CertificateVerify";
static size_t cv_content(rkttls *t, uint8_t *out) {
    memset(out, 0x20, 64); memcpy(out + 64, CV_CTX_SERVER, sizeof CV_CTX_SERVER);
    size_t n = 64 + sizeof CV_CTX_SERVER; thash(t, out + n); return n + (size_t)t->hl;
}
// sig holds RKTCRYPTO_RSA_MAX_BYTES: an RSA signature is as long as the modulus
static size_t sign_cv(const cert_slot *s, const uint8_t *content, size_t clen, uint8_t *sig) {
    const priv_key *k = &s->key; uint8_t rs[132];
    switch (k->type) {
    case KEY_EC_P256: if (!rktcrypto_p256_ecdsa_sign(rs, content, (intptr_t)clen, k->ec_priv)) return 0; return ecdsa_fixed_to_der(rs, 32, sig);
    case KEY_EC_P384: if (!rktcrypto_p384_ecdsa_sign(rs, content, (intptr_t)clen, k->ec_priv)) return 0; return ecdsa_fixed_to_der(rs, 48, sig);
    case KEY_EC_P521: if (!rktcrypto_p521_ecdsa_sign(rs, content, (intptr_t)clen, k->ec_priv)) return 0; return ecdsa_fixed_to_der(rs, 66, sig);
    case KEY_RSA: { intptr_t n = rktcrypto_rsa_sign_msg(1, RKTCRYPTO_SHA256, k->rsa_pkcs1, (intptr_t)k->rsa_pkcs1_len, content, (intptr_t)clen, sig); return n > 0 ? (size_t)n : 0; }
    default: return 0;
    }
}
static int verify_cv(const x509_cert *c, int scheme, const uint8_t *content, size_t clen, const uint8_t *sig, size_t slen) {
    uint8_t fixed[132];
    switch (scheme) {
    case SS_ECDSA_P256: return c->key_type == KEY_EC_P256 && ecdsa_der_to_fixed(sig, slen, fixed, 32) && rktcrypto_p256_ecdsa_verify(fixed, content, (intptr_t)clen, c->pub);
    case SS_ECDSA_P384: return c->key_type == KEY_EC_P384 && ecdsa_der_to_fixed(sig, slen, fixed, 48) && rktcrypto_p384_ecdsa_verify(fixed, content, (intptr_t)clen, c->pub);
    case SS_ECDSA_P521: return c->key_type == KEY_EC_P521 && ecdsa_der_to_fixed(sig, slen, fixed, 66) && rktcrypto_p521_ecdsa_verify(fixed, content, (intptr_t)clen, c->pub);
    case SS_RSA_PSS_SHA256: case SS_RSA_PSS_SHA384: case SS_RSA_PSS_SHA512: {
        int alg = scheme == SS_RSA_PSS_SHA256 ? RKTCRYPTO_SHA256 : scheme == SS_RSA_PSS_SHA384 ? RKTCRYPTO_SHA384 : RKTCRYPTO_SHA512;
        return c->key_type == KEY_RSA && rktcrypto_rsa_verify_msg(1, alg, c->rsa_n, (intptr_t)c->rsa_n_len, c->rsa_e, (intptr_t)c->rsa_e_len, content, (intptr_t)clen, sig, (intptr_t)slen); }
    default: return 0;
    }
}
// Certificate path building (ROADMAP §2 #15): depth-first over the certificates the peer sent,
// backtracking when a candidate issuer leads nowhere (issued by an untrusted root, expired, bad
// signature) instead of committing to the first whose name matches. Paths hold at most
// MAX_PATH_CERTS certificates below the anchor; at most MAX_PATH_SIG_CHECKS signatures are checked.
typedef struct {
    rkttls *t; x509_cert *certs; int n; int64_t now; int sig_budget;
    const x509_cert *path[MAX_PATH_CERTS];      // path[0] is the leaf
    int policy_code; char policy_why[160];      // the first path that reached an anchor but failed a check below
} path_search;
static void path_reject(path_search *ps, int code, const char *why);
// RFC 5280 checks that depend on the whole path (INTERFACE-REQUIREMENTS R6), run when a path of `len`
// certificates reaches `anchor`. last_is_anchor: path[len-1] is itself in the trust store.
static int path_policy(path_search *ps, int len, const x509_cert *anchor, int last_is_anchor) {
    const x509_cert *leaf = ps->path[0];
    int last_int = last_is_anchor ? len - 2 : len - 1;   // path[1..last_int] are intermediates
    char why[160] = ""; int code = RKTTLS_E_CERT_USAGE;
    if (leaf->unknown_critical) snprintf(why, sizeof why, "leaf certificate has an unrecognized critical extension");
    else if (leaf->has_ku && !(leaf->ku & X509_KU_DIGITAL_SIGNATURE)) snprintf(why, sizeof why, "leaf keyUsage lacks digitalSignature");
    else if (leaf->has_eku && !leaf->eku_server && !leaf->eku_any) snprintf(why, sizeof why, "leaf extKeyUsage lacks serverAuth");
    for (int i = 0; i < len && !why[0]; i++) {
        int bits = x509_rsa_bits(ps->path[i]);
        if (ps->path[i]->key_type == KEY_RSA && bits < 2048) { snprintf(why, sizeof why, "RSA key of %d bits in the chain (minimum 2048)", bits); code = RKTTLS_E_CERT_BAD; }
    }
    if (!why[0] && anchor->key_type == KEY_RSA && x509_rsa_bits(anchor) < 2048) { snprintf(why, sizeof why, "trust anchor RSA key shorter than 2048 bits"); code = RKTTLS_E_CERT_BAD; }
    for (int i = 1; i <= last_int && !why[0]; i++) {
        const x509_cert *x = ps->path[i];
        if (x->unknown_critical) snprintf(why, sizeof why, "intermediate certificate has an unrecognized critical extension");
        else if (x->has_ku && !(x->ku & X509_KU_KEY_CERT_SIGN)) snprintf(why, sizeof why, "intermediate keyUsage lacks keyCertSign");
        else if (x->has_eku && !x->eku_server && !x->eku_any) snprintf(why, sizeof why, "intermediate extKeyUsage does not allow serverAuth");
        else if (x->path_len >= 0 && i - 1 > x->path_len) snprintf(why, sizeof why, "path length constraint exceeded");
    }
    if (!why[0] && anchor->path_len >= 0 && last_int > anchor->path_len) snprintf(why, sizeof why, "path length constraint of the trust anchor exceeded");
    for (int i = 1; i <= last_int && !why[0]; i++) x509_name_constraints_ok(ps->path[i], leaf, why, sizeof why);
    if (!why[0]) x509_name_constraints_ok(anchor, leaf, why, sizeof why);
    if (!why[0]) return 1;
    path_reject(ps, code, why);
    return 0;
}
static void path_reject(path_search *ps, int code, const char *why) {   // keep the first reason for the report
    if (!ps->policy_code) { ps->policy_code = code; snprintf(ps->policy_why, sizeof ps->policy_why, "%s", why); }
}
// a trust anchor ends a path only while valid; one that issued the last certificate must be able to issue
// certificates: a CA (basicConstraints cA), or a self-issued v1 certificate (v1 has no extensions), and its
// keyUsage, if present, must include keyCertSign, also when the peer sent the anchor in its chain. Only a leaf
// that is itself in the trust store (pinning) needs no CA bit (rkttls.h, trust anchors).
static int anchor_usable(path_search *ps, const x509_cert *a, int as_issuer) {
    if (!x509_time_valid(a, ps->now)) { path_reject(ps, RKTTLS_E_CERT_EXPIRED, "trust anchor expired or not yet valid"); return 0; }
    if (!as_issuer) return 1;
    if (!a->is_ca && !(a->version == 1 && x509_name_eq(a, a))) { path_reject(ps, RKTTLS_E_CERT_USAGE, "trust anchor is not a CA"); return 0; }
    if (a->has_ku && !(a->ku & X509_KU_KEY_CERT_SIGN)) { path_reject(ps, RKTTLS_E_CERT_USAGE, "trust anchor keyUsage lacks keyCertSign"); return 0; }
    return 1;
}
static int path_sig_ok(path_search *ps, const x509_cert *child, const x509_cert *issuer) {
    if (ps->sig_budget <= 0) return 0;
    ps->sig_budget--; return x509_verify_signature(child, issuer);
}
static int path_from(path_search *ps, const x509_cert *cur, unsigned used, int len) {   // len: certificates on the path
    rkttls_ctx *c = ps->t->ctx;
    ps->path[len - 1] = cur;
    for (long i = 0; i < c->ntrust; i++) {   // a path that reaches an anchor must also pass path_policy, else keep searching
        const x509_cert *a = &c->trust[i].cert;
        // the peer sent the anchor itself: past the leaf it issued path[len-2], so it must be able to issue
        if (a->der_len == cur->der_len && memcmp(a->der, cur->der, a->der_len) == 0) { if (anchor_usable(ps, a, len > 1) && path_policy(ps, len, a, 1)) return 1; continue; }
        if (x509_name_eq(a, cur) && path_sig_ok(ps, cur, a) && anchor_usable(ps, a, 1) && path_policy(ps, len, a, 0)) return 1;
    }
    if (len >= MAX_PATH_CERTS) return 0;
    for (int i = 0; i < ps->n; i++) {
        const x509_cert *x = &ps->certs[i];
        if ((used >> i & 1u) || !x->is_ca || !x509_name_eq(x, cur) || !x509_time_valid(x, ps->now)) continue;
        if (path_sig_ok(ps, cur, x) && path_from(ps, x, used | 1u << i, len + 1)) return 1;
    }
    return 0;
}
static int verify_chain(rkttls *t, x509_cert *certs, int n) {
    int64_t now = (int64_t)time(NULL);
    if (n < 1) return 0;
    if (!x509_time_valid(&certs[0], now)) { snprintf(t->err, sizeof t->err, "certificate expired or not yet valid"); set_code(t, RKTTLS_E_CERT_EXPIRED); return 0; }
    if (t->sni && !x509_hostname_match(&certs[0], t->sni)) { snprintf(t->err, sizeof t->err, "hostname mismatch"); set_code(t, RKTTLS_E_CERT_HOSTNAME); return 0; }
    if (t->ctx->ntrust == 0) { snprintf(t->err, sizeof t->err, "no trust anchors configured"); set_code(t, RKTTLS_E_CERT_UNTRUSTED); return 0; }
    path_search ps = { .t = t, .certs = certs, .n = n, .now = now, .sig_budget = MAX_PATH_SIG_CHECKS };
    if (path_from(&ps, &certs[0], 1u, 1)) return 1;
    if (ps.policy_code) { snprintf(t->err, sizeof t->err, "%s", ps.policy_why); set_code(t, ps.policy_code); return 0; }
    snprintf(t->err, sizeof t->err, ps.sig_budget > 0 ? "certificate chain not trusted" : "certificate chain not trusted (path search limit reached)");
    set_code(t, RKTTLS_E_CERT_UNTRUSTED);
    return 0;
}

// ---------------------------------------------------------------- session tickets
#ifdef RKTTLS_TESTING
_Atomic int64_t rkttls_test_clock_ms;   // test/quic.c: added to steady_ms
#endif
// ticket = nonce(12) || AEAD(key=ctx->ticket_key, aad="rkttls", pt = hash(1) psk(hl) created(8) age_add(4) lifetime(4) sni(32))
// sni = SHA-256 of the server name the ticket was issued under: a ticket resumes only under that name,
// since a resumed handshake presents no certificate for the new name (ROADMAP §2 #16)
// QUIC (R10): the digest also covers the transport, so a ticket issued on a QUIC connection does not
// resume TLS over TCP and the other way round
static void sni_digest(const rkttls *t, uint8_t out[32]) {
    uint8_t in[sizeof t->sni_recv + 5]; size_t n = strlen(t->sni_recv); memcpy(in, t->sni_recv, n);
    if (t->quic) { memcpy(in + n, "\0quic", 5); n += 5; }
    rktcrypto_digest_oneshot(RKTCRYPTO_SHA256, in, 0, (intptr_t)n, out, 0, 32);
}
// ticket plaintext: hash(1) psk(hl) created(8) age_add(4) lifetime(4) sni(32) suite(2) early(1) early_ctx(32) created_ms(8)
// created_ms: steady_ms(), for the 0-RTT age; tickets do not outlive the context (its key), so the clock is the same
#define TICKET_TAIL (2 + 1 + 32 + 8)
#define TICKET_PT_MAX (1 + 48 + 16 + 32 + TICKET_TAIL)
// milliseconds of a clock that is never set back, or -1
static int64_t steady_ms(void) {
    struct timespec ts;
#ifdef CLOCK_BOOTTIME
    if (clock_gettime(CLOCK_BOOTTIME, &ts)) return -1;   // Linux: also counts while the machine is suspended
#else
    if (clock_gettime(CLOCK_MONOTONIC, &ts)) return -1;
#endif
    int64_t ms = (int64_t)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
#ifdef RKTTLS_TESTING
    ms += atomic_load(&rkttls_test_clock_ms);
#endif
    return ms;
}
static size_t ticket_make(rkttls *t, uint32_t age_add, const uint8_t *psk, uint8_t *out) {
    uint8_t pt[TICKET_PT_MAX]; size_t n = 0; pt[n++] = (uint8_t)t->hash; memcpy(pt + n, psk, (size_t)t->hl); n += (size_t)t->hl;
    uint64_t created = (uint64_t)time(NULL); for (int i = 7; i >= 0; i--) pt[n++] = (uint8_t)(created >> (8 * i));
    for (int i = 3; i >= 0; i--) pt[n++] = (uint8_t)(age_add >> (8 * i));
    for (int i = 3; i >= 0; i--) pt[n++] = (uint8_t)(TICKET_LIFETIME >> (8 * i));
    sni_digest(t, pt + n); n += 32;
    pt[n++] = (uint8_t)(t->suite >> 8); pt[n++] = (uint8_t)t->suite;
    pt[n++] = (uint8_t)(t->quic && t->q_early); memcpy(pt + n, t->q_ectx, 32); n += 32;
    uint64_t ms = (uint64_t)steady_ms(); for (int i = 7; i >= 0; i--) pt[n++] = (uint8_t)(ms >> (8 * i));
    if (!rand_t(t, out, 12)) { rktcrypto_secure_clear(pt, 0, (intptr_t)sizeof pt); return 0; }
    int ok = rktcrypto_aead_seal(RKTCRYPTO_AEAD_AES128_GCM, t->ctx->ticket_key, 16, out, 12, (const uint8_t *)"rkttls", 0, 6, pt, 0, (intptr_t)n, out, 12);
    rktcrypto_secure_clear(pt, 0, (intptr_t)sizeof pt);   // holds the PSK
    return ok ? 12 + n + 16 : 0;
}
typedef struct { int suite, early; uint8_t ectx[32]; int64_t created_ms; } ticket_info;
static int ticket_open(rkttls *t, const uint8_t *tk, size_t tlen, int *hash, uint8_t *psk, size_t *psklen, uint32_t *age_add, ticket_info *ti) {
    uint8_t pt[TICKET_PT_MAX]; if (tlen < 12 + 16 + 1 + 32 + 16 + 32 + TICKET_TAIL || tlen > 12 + 16 + sizeof pt) return 0;
    if (!rktcrypto_aead_open(RKTCRYPTO_AEAD_AES128_GCM, t->ctx->ticket_key, 16, tk, 12, (const uint8_t *)"rkttls", 0, 6, tk, 12, (intptr_t)tlen, pt, 0)) return 0;
    size_t n = tlen - 12 - 16; *hash = pt[0]; intptr_t hl = rktcrypto_digest_size(*hash); if (hl <= 0 || n != 1 + (size_t)hl + 16 + 32 + TICKET_TAIL) { rktcrypto_secure_clear(pt, 0, (intptr_t)sizeof pt); return 0; }
    memcpy(psk, pt + 1, (size_t)hl); *psklen = (size_t)hl;
    uint64_t created = 0; for (int i = 0; i < 8; i++) created = created << 8 | pt[1 + hl + i];
    *age_add = rd32(pt + 1 + hl + 8); uint32_t life = rd32(pt + 1 + hl + 12);
    uint8_t sd[32]; sni_digest(t, sd); int same_name = memcmp(sd, pt + 1 + hl + 16, 32) == 0;
    const uint8_t *x = pt + 1 + hl + 16 + 32;
    ti->suite = (int)rd16(x); ti->early = x[2]; memcpy(ti->ectx, x + 3, 32);
    uint64_t ms = 0; for (int i = 0; i < 8; i++) ms = ms << 8 | x[35 + i];
    ti->created_ms = (int64_t)ms;
    rktcrypto_secure_clear(pt, 0, (intptr_t)sizeof pt);
    uint64_t now = (uint64_t)time(NULL); return same_name && now >= created && now - created < life;
}
// QUIC 0-RTT anti-replay (RFC 8446 §8.1, §8.3): 1 when the ticket's age, client_ms by the client's count, is
// within `window` of ours and this ticket (its random nonce) had no accepted 0-RTT in the last 2 * window, and
// records it. A replay is the same ClientHello byte for byte, since the binder covers the age, so the age check
// passes for it from client_ms - window to client_ms + window after the ticket was made and at no other time: an
// entry is needed for 2 * window after its acceptance and not longer. For this to hold, both checks use one reading
// of the clock, taken under the lock. A full table refuses 0-RTT (the handshake goes on without it) rather than
// forget an entry early. -1: out of memory.
static int replay_grow(replay_table *r) {   // 1 grown, 0 at its maximum, -1 out of memory
    uint32_t cap = r->cap ? r->cap * 2 : 64, nb = 64;
    if (cap > r->max) cap = r->max;
    if (cap <= r->n) return 0;
    while (nb < cap) nb *= 2;
    replay_entry *e = RK_MALLOC(cap * sizeof *e); uint32_t *b = RK_CALLOC(nb, sizeof *b);
    if (!e || !b) { free(e); free(b); return -1; }
    for (uint32_t i = 0; i < r->n; i++) {
        e[i] = r->e[(r->head + i) % r->cap];
        uint32_t *h = &b[rd32(e[i].id) & (nb - 1)]; e[i].next = *h; *h = i + 1;
    }
    free(r->e); free(r->bucket); r->e = e; r->bucket = b; r->mask = nb - 1; r->cap = cap; r->head = 0;
    return 1;
}
static int replay_check_and_record(rkttls_ctx *c, const uint8_t id[12], int64_t created_ms, int64_t client_ms) {
    replay_table *r = &c->replay; int ok = 0, g;
    pthread_mutex_lock(&c->mu);
    int64_t now = steady_ms(), d = client_ms - (now - created_ms);
    if (now < 0 || created_ms < 0 || d > r->window || d < -r->window) goto done;
    while (r->n && r->e[r->head].until <= now) {   // expired entries, oldest first: each is the last of its chain
        uint32_t *l = &r->bucket[rd32(r->e[r->head].id) & r->mask];
        while (*l != r->head + 1) l = &r->e[*l - 1].next;
        *l = r->e[r->head].next; r->head = (r->head + 1) % r->cap; r->n--;
    }
    if (r->n) for (uint32_t i = r->bucket[rd32(id) & r->mask]; i; i = r->e[i - 1].next) if (!memcmp(r->e[i - 1].id, id, 12)) goto done;
    if (r->n == r->cap && (g = replay_grow(r)) <= 0) { ok = g; goto done; }
    { uint32_t at = (r->head + r->n) % r->cap, *h = &r->bucket[rd32(id) & r->mask]; replay_entry *e = &r->e[at];
      memcpy(e->id, id, 12); e->until = now + 2 * r->window + 1; e->next = *h; *h = at + 1; r->n++; ok = 1; }
done:
    pthread_mutex_unlock(&c->mu);
    return ok;
}
static int send_new_session_ticket(rkttls *t) {
    uint8_t nonce[8] = { 0 }, psk[48], ticket[1024]; uint32_t age_add; if (!rand_t(t, &age_add, 4)) return RKTTLS_ERROR;
    if (!rktcrypto_tls13_expand_label(t->hash, t->res_master, t->hl, (const uint8_t *)"resumption", 10, nonce, 8, psk, t->hl)) return RKTTLS_ERROR;
    size_t tl = ticket_make(t, age_add, psk, ticket); rktcrypto_secure_clear(psk, 0, (intptr_t)sizeof psk); if (!tl) return RKTTLS_ERROR;
    buf_t m = { 0 }; put8(&m, HS_NEW_SESSION_TICKET); size_t L = m.n; put24(&m, 0);
    put32(&m, TICKET_LIFETIME); put32(&m, age_add); put8(&m, 8); buf_put(&m, nonce, 8); put16(&m, (unsigned)tl); buf_put(&m, ticket, tl);
    if (t->quic && t->q_early) { put16(&m, 8); put16(&m, EXT_EARLY_DATA); put16(&m, 4); put32(&m, 0xffffffffu); }   // RFC 9001 4.6.1
    else put16(&m, 0);
    patch24(&m, L); if (m.oom) { free(m.p); set_code(t, RKTTLS_E_NOMEM); return RKTTLS_ERROR; } int r = send_record(t, CT_HS, m.p, m.n); free(m.p); return r;
}
static void cache_store(rkttls *t, const uint8_t *ticket, size_t tlen, const uint8_t *psk, uint32_t age_add, uint32_t lifetime, int early) {
    rkttls_ctx *c = t->ctx; if (tlen > sizeof c->cache[0].ticket) return;
    const char *host = t->sni ? t->sni : "";
    // keyed by the full name: a truncated key let a ticket for one name be offered to another (ROADMAP §2 #18)
    if (strlen(host) >= sizeof c->cache[0].host) return;   // longer than any DNS name: not cached
    pthread_mutex_lock(&c->mu);
    tcache_t *e = NULL; for (int i = 0; i < 64; i++) if (c->cache[i].tlen && c->cache[i].quic == t->quic && !strcmp(c->cache[i].host, host)) { e = &c->cache[i]; break; }
    if (!e) { e = &c->cache[c->cache_next]; c->cache_next = (c->cache_next + 1) % 64; }
    snprintf(e->host, sizeof e->host, "%s", host); e->quic = t->quic; memcpy(e->ticket, ticket, tlen); e->tlen = tlen; memcpy(e->psk, psk, (size_t)t->hl); e->hash = t->hash;
    e->age_add = age_add; e->lifetime = lifetime; e->recv_time = now_s();
    e->suite = t->suite; e->early = early && t->quic;
    e->sdata_len = t->q_sdata && t->q_sdata_len <= sizeof e->sdata ? t->q_sdata_len : 0; if (e->sdata_len) memcpy(e->sdata, t->q_sdata, e->sdata_len);
    pthread_mutex_unlock(&c->mu);
}
static int cache_lookup(rkttls *t, tcache_t *out) {
    rkttls_ctx *c = t->ctx; const char *host = t->sni ? t->sni : ""; int found = 0;
    pthread_mutex_lock(&c->mu);
    for (int i = 0; i < 64; i++) if (c->cache[i].tlen && c->cache[i].quic == t->quic && !strcmp(c->cache[i].host, host)) {
        if (now_s() - c->cache[i].recv_time < c->cache[i].lifetime) { *out = c->cache[i]; found = 1; } else c->cache[i].tlen = 0;
        break; }
    pthread_mutex_unlock(&c->mu); return found;
}

// ---------------------------------------------------------------- ClientHello
static int build_client_hello(rkttls *t, int share_mask) {
    buf_t m = { 0 }; tcache_t tk; int use_psk = 0;
    // ClientHello2 repeats the first (RFC 8446 §4.1.2), so it offers the ticket of the first, not a newer one: the
    // order of the suites depends on it
    if (t->hrr) { if (t->ch1_ticket) { tk = *t->ch1_ticket; use_psk = 1; } }
    else if (t->ctx->tickets && cache_lookup(t, &tk)) {
        if (!(t->ch1_ticket = RK_MALLOC(sizeof tk))) { rktcrypto_secure_clear(tk.psk, 0, (intptr_t)sizeof tk.psk); return nomem(t); }
        *t->ch1_ticket = tk; use_psk = 1;
    }
    if (!t->hrr && (!rand_t(t, t->client_random, 32) || !rand_t(t, t->sid, 32))) return fatal(t, A_INTERNAL_ERROR, "random source failed");
    t->ch_mask = share_mask; if (!t->hrr) t->ch1_mask = share_mask;
    put8(&m, HS_CLIENT_HELLO); size_t L = m.n; put24(&m, 0);
    put16(&m, 0x0303); buf_put(&m, t->client_random, 32);
    if (t->quic) put8(&m, 0); else { put8(&m, 32); buf_put(&m, t->sid, 32); }   // QUIC: no middlebox compatibility (RFC 9001 8.4)
    // offer the suite(s) matching a resumable PSK first
    put16(&m, 6);
    if (use_psk && tk.hash == RKTCRYPTO_SHA384) { put16(&m, SUITE_AES256); put16(&m, SUITE_AES128); put16(&m, SUITE_CHACHA); }
    else { put16(&m, SUITE_AES128); put16(&m, SUITE_AES256); put16(&m, SUITE_CHACHA); }
    put8(&m, 1); put8(&m, 0);
    size_t E = m.n; put16(&m, 0);
    if (t->sni) { uint8_t ip[16]; int is_ip = x509_ip_literal(t->sni, ip) != 0;   // RFC 6066 §3: no IP literals in SNI
        if (!is_ip) { size_t sl = strlen(t->sni); size_t x = ext_begin(&m, EXT_SNI); put16(&m, (unsigned)(sl + 3)); put8(&m, 0); put16(&m, (unsigned)sl); buf_put(&m, t->sni, sl); patch16(&m, x); } }
    { size_t x = ext_begin(&m, EXT_GROUPS); put16(&m, 6); put16(&m, GROUP_X25519MLKEM768); put16(&m, GROUP_X25519); put16(&m, GROUP_P256); patch16(&m, x); }
    { static const unsigned sa[] = { SS_ECDSA_P256, SS_RSA_PSS_SHA256, SS_RSA_PKCS1_SHA256, SS_ECDSA_P384, SS_RSA_PSS_SHA384, SS_RSA_PKCS1_SHA384, SS_ECDSA_P521, SS_RSA_PSS_SHA512, SS_RSA_PKCS1_SHA512 };
      unsigned ns = sizeof sa / sizeof sa[0]; size_t x = ext_begin(&m, EXT_SIGALGS); put16(&m, 2 * ns); for (unsigned i = 0; i < ns; i++) put16(&m, sa[i]); patch16(&m, x); }
    { size_t x = ext_begin(&m, EXT_SUPPORTED_VERSIONS); put8(&m, 2); put16(&m, 0x0304); patch16(&m, x); }
    if (!t->ctx->test_no_rsl && !t->quic) { size_t x = ext_begin(&m, EXT_RSL); put16(&m, MAX_PLAIN + 1); patch16(&m, x); }
    if (t->ctx->alpn) { size_t x = ext_begin(&m, EXT_ALPN); size_t ll = m.n; put16(&m, 0); const char *p; size_t l; for (int i = 0; alpn_nth(t->ctx->alpn, i, &p, &l); i++) { put8(&m, (unsigned)l); buf_put(&m, p, l); } patch16(&m, ll); patch16(&m, x); }
    if (t->quic) { size_t x = ext_begin(&m, EXT_QUIC_TP); buf_put(&m, t->q_tp, t->q_tp_len); patch16(&m, x); t->q_tp_sent = 1; }
    if (t->cookie_len) { size_t x = ext_begin(&m, EXT_COOKIE); put16(&m, (unsigned)t->cookie_len); buf_put(&m, t->cookie, t->cookie_len); patch16(&m, x); }
    { size_t x = ext_begin(&m, EXT_KEY_SHARE); size_t ll = m.n; put16(&m, 0);
      if (share_mask & SH_MLKEM) { put16(&m, GROUP_X25519MLKEM768); size_t kl = m.n; put16(&m, 0); if (!gen_share(t, GROUP_X25519MLKEM768, &m)) { free(m.p); return fatal(t, A_INTERNAL_ERROR, "ML-KEM keygen failed"); } patch16(&m, kl); }
      if (share_mask & SH_X25519) { put16(&m, GROUP_X25519); put16(&m, 32); if (!gen_share(t, GROUP_X25519, &m)) { free(m.p); return fatal(t, A_INTERNAL_ERROR, "random source failed"); } }
      if (share_mask & SH_P256) { put16(&m, GROUP_P256); put16(&m, 65); if (!gen_share(t, GROUP_P256, &m)) { free(m.p); return fatal(t, A_INTERNAL_ERROR, "random source failed"); } }
      patch16(&m, ll); patch16(&m, x); }
    // psk_dhe_ke, also without a ticket: a server sends none to a client that names no mode (RFC 8446 §4.2.9)
    { size_t x = ext_begin(&m, EXT_PSK_MODES); put8(&m, 1); put8(&m, 1); patch16(&m, x); }
    size_t binders_at = 0; intptr_t bhl = 0;
    // QUIC 0-RTT (RFC 9001 4.6.1): only in the first ClientHello, with a ticket that allows it
    int early = use_psk && t->quic && t->q_early && tk.early && !t->hrr;
    if (use_psk) {
        bhl = rktcrypto_digest_size(tk.hash);
        if (early) { size_t x = ext_begin(&m, EXT_EARLY_DATA); patch16(&m, x); }
        uint32_t obf = (uint32_t)((now_s() - tk.recv_time) * 1000.0) + tk.age_add;
        size_t x = ext_begin(&m, EXT_PSK); size_t il = m.n; put16(&m, 0); put16(&m, (unsigned)tk.tlen); buf_put(&m, tk.ticket, tk.tlen); put32(&m, obf); patch16(&m, il);
        binders_at = m.n; put16(&m, (unsigned)(bhl + 1)); put8(&m, (unsigned)bhl); for (intptr_t i = 0; i < bhl; i++) put8(&m, 0);
        patch16(&m, x);
        memcpy(t->psk, tk.psk, (size_t)bhl); t->psk_len = (size_t)bhl; t->psk_hash = tk.hash; t->psk_offered = 1;
    }
    patch16(&m, E); patch24(&m, L);
    if (m.oom) { free(m.p); return nomem(t); }   // the binder below is written into m.p at a fixed offset
    if (use_psk) {   // binder = HMAC(finished_key(binder_key), Transcript-Hash(tr || CH up to the binders list))
        buf_t tmp = { 0 }; buf_put(&tmp, t->tr.p, t->tr.n); buf_put(&tmp, m.p, binders_at);
        if (tmp.oom) { free(tmp.p); free(m.p); return nomem(t); }
        uint8_t th[48], b[48]; rktcrypto_tls13_transcript_hash(tk.hash, tmp.p, 0, (intptr_t)tmp.n, th); free(tmp.p);
        psk_binder(tk.hash, tk.psk, (size_t)bhl, th, b); memcpy(m.p + binders_at + 3, b, (size_t)bhl);
    }
    int r = send_hs_free(t, &m);
    if (r == RKTTLS_ERROR || !early) return r;
    // client_early_traffic_secret = Derive-Secret(early secret of the PSK, "c e traffic", ClientHello) (RFC 8446 §7.1)
    uint8_t es[48], th[48], cets[48];
    derive_early(tk.hash, tk.psk, (size_t)bhl, es);
    rktcrypto_tls13_transcript_hash(tk.hash, t->tr.p, 0, (intptr_t)t->tr.n, th);
    rktcrypto_tls13_derive_secret(tk.hash, es, (const uint8_t *)"c e traffic", 11, th, cets);
    t->q_early_offered = 1; t->early_suite = tk.suite;
    quic_queue(t, RKTTLS_QEV_EARLY_DATA, RKTTLS_LEVEL_EARLY, tk.suite, tk.sdata, tk.sdata_len);
    quic_queue(t, RKTTLS_QEV_SET_WRITE_SECRET, RKTTLS_LEVEL_EARLY, tk.suite, cets, (size_t)bhl);
    rktcrypto_secure_clear(es, 0, (intptr_t)sizeof es); rktcrypto_secure_clear(cets, 0, (intptr_t)sizeof cets);
    rktcrypto_secure_clear(tk.psk, 0, (intptr_t)sizeof tk.psk);
    return r;
}

// ---------------------------------------------------------------- client state machine
static int client_step(rkttls *t) {
    int type; const uint8_t *body; size_t blen; int r;
    if (t->state == S_INIT && t->ctx->verify && !t->sni) {   // rkttls.h: verification needs the server name
        snprintf(t->err, sizeof t->err, "certificate verification needs a server name (rkttls_new server_name is NULL)");
        set_code(t, RKTTLS_E_CERT_HOSTNAME); t->state = S_ERROR; return RKTTLS_ERROR;
    }
    if (t->state == S_INIT) { if ((r = build_client_hello(t, SH_X25519 | SH_P256 | (t->ctx->pq_eager ? SH_MLKEM : 0))) != RKTTLS_OK) return r; t->state = S_WAIT_SH; }
    for (;;) {
        // a failed allocation while handling the previous message (transcript, saved leaf, queued event)
        // is reported before the next message uses that data: one input can hold a whole flight (QUIC)
        if (conn_oom(t)) return nomem(t);
        int hp = hs_peek(t, &type, &body, &blen);
        if (hp < 0) return fatal(t, A_DECODE_ERROR, "handshake message too long");
        if (hp == 0) return RKTTLS_WANT_READ;
        switch (t->state) {
        case S_WAIT_SH: {
            if (type != HS_SERVER_HELLO) return fatal(t, A_UNEXPECTED_MESSAGE, "expected ServerHello");
            const uint8_t *p = body; size_t n = blen;
            if (n < 35) return fatal(t, A_DECODE_ERROR, "short ServerHello");
            if (rd16(p) != 0x0303) return fatal(t, A_PROTOCOL_VERSION, "bad legacy version");
            int is_hrr = memcmp(p + 2, HRR_RANDOM, 32) == 0;
            size_t i = 34, sl = p[i++]; if (i + sl + 3 > n) return fatal(t, A_DECODE_ERROR, "bad session id");
            size_t sid_len = t->quic ? 0 : 32;
            if (sl != sid_len || memcmp(p + i, t->sid, sid_len)) return fatal(t, A_ILLEGAL_PARAMETER, "legacy_session_id_echo differs from ClientHello");   // §4.1.3 (#7)
            i += sl; int suite = (int)rd16(p + i); i += 2; if (p[i++] != 0) return fatal(t, A_DECODE_ERROR, "compression");
            if (t->hrr && suite != t->suite) return fatal(t, A_ILLEGAL_PARAMETER, "cipher suite changed after HRR");
            if (!choose_suite_params(t, suite)) return fatal(t, A_HANDSHAKE_FAILURE, "unsupported cipher suite");
            if (i + 2 > n) return fatal(t, A_DECODE_ERROR, "missing extensions");
            size_t el = rd16(p + i); i += 2; if (i + el != n) return fatal(t, A_DECODE_ERROR, "extension length");
            int have_ver = 0, psk_sel = -1, group = 0; const uint8_t *peer = NULL; size_t plen = 0; const uint8_t *cookie = NULL; size_t clen = 0;
            extset seen = { .n = 0 };
            while (el >= 4) {
                unsigned et = rd16(p + i), ln = rd16(p + i + 2); i += 4; el -= 4; if (ln > el) return fatal(t, A_DECODE_ERROR, "extension overflow");
                { int d = ext_seen(&seen, et); if (d) return ext_dup_fatal(t, d); }
                if (et == EXT_SUPPORTED_VERSIONS) { if (ln != 2 || rd16(p + i) != 0x0304) return fatal(t, A_PROTOCOL_VERSION, "not TLS 1.3"); have_ver = 1; }
                else if (et == EXT_KEY_SHARE) {
                    if (is_hrr) { if (ln != 2) return fatal(t, A_DECODE_ERROR, "HRR key share"); group = (int)rd16(p + i); }
                    else { if (ln < 4) return fatal(t, A_DECODE_ERROR, "key share"); group = (int)rd16(p + i); plen = rd16(p + i + 2); if (plen + 4 != ln) return fatal(t, A_DECODE_ERROR, "key share len"); peer = p + i + 4; } }
                else if (et == EXT_PSK) { if (ln != 2) return fatal(t, A_DECODE_ERROR, "psk ext"); psk_sel = (int)rd16(p + i); }
                else if (et == EXT_COOKIE) { if (ln < 2 || rd16(p + i) + 2 != ln || ln - 2 > sizeof t->cookie) return fatal(t, A_DECODE_ERROR, "cookie"); cookie = p + i + 2; clen = ln - 2; }
                i += ln; el -= ln;
            }
            if (el) return fatal(t, A_DECODE_ERROR, "trailing bytes after the extensions");
            if (!have_ver) return fatal(t, A_PROTOCOL_VERSION, "server did not negotiate TLS 1.3");
            if (is_hrr) {
                if (t->hrr) return fatal(t, A_UNEXPECTED_MESSAGE, "second HelloRetryRequest");
                int mask;
                if (group) {
                    if (!group_supported((unsigned)group)) return fatal(t, A_ILLEGAL_PARAMETER, "HRR requests an unsupported group");
                    mask = group_mask(group);
                    if (mask & t->ch1_mask) return fatal(t, A_ILLEGAL_PARAMETER, "HRR requests a group whose key share was already sent");   // §4.2.8 (#12)
                } else if (!cookie) return fatal(t, A_ILLEGAL_PARAMETER, "HRR would not change the ClientHello");   // §4.1.4
                else mask = t->ch1_mask;   // cookie only: ClientHello2 repeats the same key shares
                t->hrr = 1; t->hrr_group = group; if (cookie) { memcpy(t->cookie, cookie, clen); t->cookie_len = clen; }
                if (t->q_early_offered) {   // the second ClientHello carries no early_data: 0-RTT is rejected
                    t->q_early_offered = 0; quic_queue(t, RKTTLS_QEV_EARLY_DATA_REJECTED, RKTTLS_LEVEL_EARLY, 0, NULL, 0); }
                transcript_hrr_reset(t);                       // tr := message_hash(CH1)
                hs_consume(t, blen, 1);                        // append HRR
                t->reuse_shares = !group;
                r = build_client_hello(t, mask); t->reuse_shares = 0; if (r != RKTTLS_OK) return r;
                return flush_out(t) == RKTTLS_ERROR ? RKTTLS_ERROR : RKTTLS_WANT_READ;
            }
            if (psk_sel >= 0) { if (!t->psk_offered || psk_sel != 0 || suite_hash(suite) != t->psk_hash) return fatal(t, A_ILLEGAL_PARAMETER, "bad PSK selection"); t->resumed = 1; }
            if (!peer) return fatal(t, A_MISSING_EXTENSION, "no key share");
            if (!(group_mask(group) & t->ch_mask)) return fatal(t, A_ILLEGAL_PARAMETER, "ServerHello selects a group we sent no key share for");
            if (t->hrr_group && group != t->hrr_group) return fatal(t, A_ILLEGAL_PARAMETER, "ServerHello group differs from HelloRetryRequest");   // §4.2.8 (#12)
            t->group = group; uint8_t shared[64]; size_t slen;
            if (!client_shared(t, peer, plen, shared, &slen)) return fatal(t, A_HANDSHAKE_FAILURE, "bad key share");
            hs_consume(t, blen, 1);
            derive_handshake(t, shared, slen); rktcrypto_secure_clear(shared, 0, (intptr_t)sizeof shared);
            if (t->hb.n) return fatal(t, A_UNEXPECTED_MESSAGE, KEY_CHANGE_ALIGN);   // ServerHello precedes a key change
            // both directions switch to the handshake keys now (as Go establishHandshakeKeys does), after the one
            // middlebox-compatibility CCS: an alert we send while checking the server flight is then encrypted
            // under the keys the server reads with; it used to go out in plaintext, which the server cannot accept
            if (send_ccs(t) == RKTTLS_ERROR) return RKTTLS_ERROR;
            install_secret(t, 1, RKTTLS_LEVEL_HANDSHAKE, t->c_hs); install_secret(t, 0, RKTTLS_LEVEL_HANDSHAKE, t->s_hs);
            t->state = S_WAIT_EE; break; }
        case S_WAIT_EE: {
            if (type != HS_ENCRYPTED_EXT) return fatal(t, A_UNEXPECTED_MESSAGE, "expected EncryptedExtensions");
            if (blen < 2 || rd16(body) + 2 != blen) return fatal(t, A_DECODE_ERROR, "EE length");
            size_t i = 2, el = blen - 2; extset seen = { .n = 0 }; int have_tp = 0;
            while (el >= 4) { unsigned et = rd16(body + i), ln = rd16(body + i + 2); i += 4; el -= 4; if (ln > el) return fatal(t, A_DECODE_ERROR, "EE ext overflow");
                { int d = ext_seen(&seen, et); if (d) return ext_dup_fatal(t, d); }
                if (et < 64) t->ee_exts |= (uint64_t)1 << et;
                if (et == EXT_ALPN && ln >= 3) { size_t pl = body[i + 2]; if (pl + 3 > ln || pl >= sizeof t->alpn_sel || !alpn_has(t->ctx->alpn, body + i + 3, pl)) return fatal(t, A_NO_APPLICATION_PROTOCOL, "server chose an ALPN we did not offer"); memcpy(t->alpn_sel, body + i + 3, pl); t->alpn_sel[pl] = 0; }
                else if (et == EXT_RSL && ln == 2) { size_t v = rd16(body + i); if (v < 64) return fatal(t, A_ILLEGAL_PARAMETER, "record_size_limit"); t->peer_rsl = v < MAX_PLAIN + 1 ? v : MAX_PLAIN + 1; }
                else if (et == EXT_QUIC_TP) {   // RFC 9001 8.2: only in QUIC; outside QUIC an implementation that knows it refuses it
                    if (!t->quic) return fatal(t, A_UNSUPPORTED_EXTENSION, "quic_transport_parameters outside QUIC");
                    if (!quic_queue(t, RKTTLS_QEV_PEER_TRANSPORT_PARAMS, RKTTLS_LEVEL_HANDSHAKE, 0, body + i, ln)) return nomem(t);
                    have_tp = 1; }
                else if (et == EXT_EARLY_DATA) {   // the server accepts 0-RTT (RFC 8446 §4.2.10)
                    if (!t->q_early_offered) return fatal(t, A_UNSUPPORTED_EXTENSION, "early_data accepted but not offered");
                    if (ln != 0) return fatal(t, A_DECODE_ERROR, "early_data in EncryptedExtensions is not empty");
                    t->q_early_accepted = 1; }
                i += ln; el -= ln; }
            if (el) return fatal(t, A_DECODE_ERROR, "trailing bytes after the EE extensions");
            if (t->quic && !have_tp) return fatal(t, A_MISSING_EXTENSION, "server sent no quic_transport_parameters");   // RFC 9001 8.2
            if (t->quic && !t->alpn_sel[0]) return fatal(t, A_NO_APPLICATION_PROTOCOL, "server selected no ALPN protocol (required in QUIC)");   // 8.1
            if (t->q_early_accepted && (!t->resumed || t->suite != t->early_suite)) return fatal(t, A_ILLEGAL_PARAMETER, "0-RTT accepted without the ticket's PSK and cipher suite");
            if (t->q_early_offered && !quic_queue(t, t->q_early_accepted ? RKTTLS_QEV_EARLY_DATA_ACCEPTED : RKTTLS_QEV_EARLY_DATA_REJECTED, RKTTLS_LEVEL_EARLY, t->early_suite, NULL, 0)) return nomem(t);
            hs_consume(t, blen, 1); t->state = t->resumed ? S_WAIT_FIN : S_WAIT_CERT; break; }
        case S_WAIT_CERT: {
            if (type == HS_CERT_REQ) {   // §4.3.2: at most one; each is kept in the transcript before the server is authenticated
                if (t->cert_requested) return fatal(t, A_UNEXPECTED_MESSAGE, "second CertificateRequest");
                t->cert_requested = 1; hs_consume(t, blen, 1); break; }
            if (type != HS_CERT) return fatal(t, A_UNEXPECTED_MESSAGE, "expected Certificate");
            if (blen < 4) return fatal(t, A_DECODE_ERROR, "Certificate length");
            size_t i = 1 + body[0]; if (i + 3 > blen) return fatal(t, A_DECODE_ERROR, "cert context");
            size_t ll = rd24(body + i); i += 3; if (i + ll != blen) return fatal(t, A_DECODE_ERROR, "cert list length");
            x509_cert certs[MAX_PEER_CERTS]; int n = 0;
            while (ll > 0) {
                if (n == MAX_PEER_CERTS) return fatal(t, A_BAD_CERTIFICATE, "peer certificate list longer than " STR(MAX_PEER_CERTS) " certificates");   // #14
                if (ll < 3) return fatal(t, A_DECODE_ERROR, "cert entry");
                size_t cl = rd24(body + i); i += 3; ll -= 3; if (cl + 2 > ll) return fatal(t, A_DECODE_ERROR, "cert entry length");
                if (!x509_parse(&certs[n], body + i, cl)) return fatal(t, A_BAD_CERTIFICATE, "cannot parse certificate");
                n++; i += cl; ll -= cl; size_t xl = rd16(body + i); i += 2; ll -= 2; if (xl > ll) return fatal(t, A_DECODE_ERROR, "cert ext length"); i += xl; ll -= xl;
            }
            if (n == 0) return fatal(t, A_BAD_CERTIFICATE, "empty certificate list");
            if (t->ctx->verify && !verify_chain(t, certs, n))
                return fatal(t, t->code == RKTTLS_E_CERT_EXPIRED ? A_CERTIFICATE_EXPIRED : t->code == RKTTLS_E_CERT_UNTRUSTED ? A_UNKNOWN_CA : A_BAD_CERTIFICATE, t->err);
            t->pb.n = 0; buf_put(&t->pb, certs[0].der, certs[0].der_len);   // leaf kept for CertificateVerify (pb is idle during the handshake)
            hs_consume(t, blen, 1); t->state = S_WAIT_CV; break; }
        case S_WAIT_CV: {
            if (type != HS_CERT_VERIFY) return fatal(t, A_UNEXPECTED_MESSAGE, "expected CertificateVerify");
            if (blen < 4) return fatal(t, A_DECODE_ERROR, "CV length");
            int scheme = (int)rd16(body); size_t sl = rd16(body + 2); if (sl + 4 != blen) return fatal(t, A_DECODE_ERROR, "CV sig length");
            uint8_t content[64 + sizeof CV_CTX_SERVER + 48]; size_t cl = cv_content(t, content);
            x509_cert leaf; if (!x509_parse(&leaf, t->pb.p, t->pb.n)) return fatal(t, A_INTERNAL_ERROR, "leaf reparse");
            if (!verify_cv(&leaf, scheme, content, cl, body + 4, sl)) { set_code(t, RKTTLS_E_CERT_BAD); return fatal(t, A_DECRYPT_ERROR, "CertificateVerify signature invalid"); }
            t->pb.n = 0;
            hs_consume(t, blen, 1); t->state = S_WAIT_FIN; break; }
        case S_WAIT_FIN: {
            if (type != HS_FINISHED) return fatal(t, A_UNEXPECTED_MESSAGE, "expected Finished");
            uint8_t vd[48]; finished_verify_data(t, t->s_hs, vd);
            if (blen != (size_t)t->hl || !rkttls_ct_eq(vd, body, (size_t)t->hl)) return fatal(t, A_DECRYPT_ERROR, "server Finished mismatch");
            hs_consume(t, blen, 1);
            if (t->hb.n) return fatal(t, A_UNEXPECTED_MESSAGE, KEY_CHANGE_ALIGN);   // server Finished precedes a key change
            uint8_t c_ap[48], s_ap[48]; derive_app(t, c_ap, s_ap);
            if (t->cert_requested) { buf_t m = { 0 }; put8(&m, HS_CERT); put24(&m, 4); put8(&m, 0); put24(&m, 0); if (send_hs_free(t, &m) == RKTTLS_ERROR) return RKTTLS_ERROR; }
            { buf_t m = { 0 }; uint8_t cvd[48]; finished_verify_data(t, t->c_hs, cvd); put8(&m, HS_FINISHED); put24(&m, (unsigned)t->hl); buf_put(&m, cvd, (size_t)t->hl); if (send_hs_free(t, &m) == RKTTLS_ERROR) return RKTTLS_ERROR; }
            derive_res_master(t);
            install_secret(t, 1, RKTTLS_LEVEL_APPLICATION, c_ap); install_secret(t, 0, RKTTLS_LEVEL_APPLICATION, s_ap);
            rktcrypto_secure_clear(c_ap, 0, (intptr_t)sizeof c_ap); rktcrypto_secure_clear(s_ap, 0, (intptr_t)sizeof s_ap);
            t->state = S_DONE; t->done = 1; t->tr.n = 0; clear_handshake_secrets(t);
            if (t->quic) quic_queue(t, RKTTLS_QEV_HANDSHAKE_DONE, RKTTLS_LEVEL_APPLICATION, 0, NULL, 0);
            return flush_out(t); }
        default: return fatal(t, A_INTERNAL_ERROR, "bad client state");
        }
    }
}

// ---------------------------------------------------------------- server state machine
static const cert_slot *select_slot(rkttls *t) {
    rkttls_ctx *c = t->ctx;
    if (t->sni_recv[0]) for (int i = 0; i < c->nslots; i++) if (x509_hostname_match(&c->slots[i].chain[0].cert, t->sni_recv)) return &c->slots[i];
    return &c->slots[0];
}
static int server_step(rkttls *t) {
    int type; const uint8_t *body; size_t blen;
    for (;;) {
        if (conn_oom(t)) return nomem(t);   // as in client_step
        int hp = hs_peek(t, &type, &body, &blen);
        if (hp < 0) return fatal(t, A_DECODE_ERROR, "handshake message too long");
        if (hp == 0) return RKTTLS_WANT_READ;
        switch (t->state) {
        case S_WAIT_CH: {
            if (type != HS_CLIENT_HELLO) return fatal(t, A_UNEXPECTED_MESSAGE, "expected ClientHello");
            const uint8_t *p = body; size_t n = blen, i;
            if (n < 35) return fatal(t, A_DECODE_ERROR, "short ClientHello");
            i = 2 + 32; size_t sl = p[i++]; if (sl > 32 || i + sl + 2 > n) return fatal(t, A_DECODE_ERROR, "session id");
            const uint8_t *sid = p + i; i += sl;
            size_t csl = rd16(p + i); i += 2; if (csl % 2 || i + csl + 1 > n) return fatal(t, A_DECODE_ERROR, "cipher suites");
            const uint8_t *suites = p + i; i += csl;
            size_t cml = p[i++]; if (i + cml + 2 > n) return fatal(t, A_DECODE_ERROR, "compression"); i += cml; size_t fixed_len = i;
            size_t el = rd16(p + i); i += 2; if (i + el != n) return fatal(t, A_DECODE_ERROR, "extensions length");
            int have_13 = 0, psk_modes_ok = 0; const uint8_t *shX = NULL, *shP = NULL, *shM = NULL; size_t lX = 0, lP = 0, lM = 0;
            int grp_x = 0, grp_p = 0, grp_m = 0; const uint8_t *sigalgs = NULL; size_t sigalgs_len = 0;
            const uint8_t *alpn = NULL; size_t alpn_len = 0; const uint8_t *pskext = NULL; size_t pskext_len = 0; size_t binders_off = 0;
            t->sni_recv[0] = 0; extset seen = { .n = 0 }; int nshares = 0;
            const uint8_t *peer_tp = NULL; size_t peer_tp_len = 0; int have_tp = 0, have_early = 0, ch_early = 0;
            while (el >= 4) {
                unsigned et = rd16(p + i), ln = rd16(p + i + 2); i += 4; el -= 4; if (ln > el) return fatal(t, A_DECODE_ERROR, "extension overflow");
                { int d = ext_seen(&seen, et); if (d) return ext_dup_fatal(t, d); }
                if (et == EXT_PSK && ln != el) return fatal(t, A_ILLEGAL_PARAMETER, "pre_shared_key is not the last extension");   // §4.2.11 (#9)
                const uint8_t *e = p + i;
                if (et == EXT_SUPPORTED_VERSIONS && ln >= 3) { size_t vl = e[0]; for (size_t j = 1; j + 1 < ln && j < vl + 1; j += 2) if (rd16(e + j) == 0x0304) have_13 = 1; }
                else if (et == EXT_KEY_SHARE && ln >= 2) { size_t kl = rd16(e), j = 2; while (j + 4 <= ln && j + 4 <= kl + 2) { unsigned g = rd16(e + j), gl = rd16(e + j + 2); j += 4; if (j + gl > ln) break; nshares++;
                        if (g == GROUP_X25519 && gl == 32) { shX = e + j; lX = gl; } else if (g == GROUP_P256 && gl == 65) { shP = e + j; lP = gl; } else if (g == GROUP_X25519MLKEM768 && gl == MLKEM_PK + 32) { shM = e + j; lM = gl; } j += gl; } }
                else if (et == EXT_GROUPS && ln >= 2) { size_t gl = rd16(e); for (size_t j = 2; j + 1 < ln && j < gl + 2; j += 2) { unsigned g = rd16(e + j); if (g == GROUP_X25519) grp_x = 1; else if (g == GROUP_P256) grp_p = 1; else if (g == GROUP_X25519MLKEM768) grp_m = 1; } }
                else if (et == EXT_SIGALGS && ln >= 2) { sigalgs = e + 2; sigalgs_len = rd16(e); if (sigalgs_len + 2 > ln) sigalgs_len = ln - 2; }
                else if (et == EXT_ALPN && ln >= 2) { alpn = e + 2; alpn_len = rd16(e); if (alpn_len + 2 > ln) alpn_len = ln - 2; }
                else if (et == EXT_SNI && ln >= 5) { size_t ll = rd16(e); if (e[2] == 0 && ll + 2 <= ln) { size_t nl = rd16(e + 3); if (nl + 5 <= ln && nl < sizeof t->sni_recv) { memcpy(t->sni_recv, e + 5, nl); t->sni_recv[nl] = 0; } } }
                else if (et == EXT_RSL && ln == 2) { size_t v = rd16(e); if (v < 64) return fatal(t, A_ILLEGAL_PARAMETER, "record_size_limit"); t->peer_rsl = v < MAX_PLAIN + 1 ? v : MAX_PLAIN + 1; t->peer_sent_rsl = 1; }
                else if (et == EXT_PSK_MODES && ln >= 2) { size_t ml = e[0]; for (size_t j = 1; j < ln && j < ml + 1; j++) if (e[j] == 1) psk_modes_ok = 1; }
                else if (et == EXT_PSK) { pskext = e; pskext_len = ln; if (ln >= 2) { size_t il = rd16(e); if (il + 2 <= ln) binders_off = (size_t)(e + 2 + il - p) + 4; } }
                else if (et == EXT_QUIC_TP) {   // RFC 9001 8.2: only in QUIC; outside QUIC an implementation that knows it refuses it
                    if (!t->quic) return fatal(t, A_UNSUPPORTED_EXTENSION, "quic_transport_parameters outside QUIC");
                    peer_tp = e; peer_tp_len = ln; have_tp = 1; }
                else if (et == EXT_EARLY_DATA) { ch_early = 1; have_early = t->quic; }   // TLS over TCP: no 0-RTT, the extension is ignored
                i += ln; el -= ln;
            }
            if (el) return fatal(t, A_DECODE_ERROR, "trailing bytes after the extensions");
            if (t->hrr) {
                uint8_t h[32]; ch_repeat_digest(p, fixed_len, p + fixed_len + 2, n - fixed_len - 2, h);
                if (memcmp(h, t->ch1_digest, 32)) return fatal(t, A_ILLEGAL_PARAMETER, "ClientHello2 differs from ClientHello1");   // §4.1.2 (#12)
                if (ch_early) return fatal(t, A_ILLEGAL_PARAMETER, "early_data in ClientHello2");
            }
            if (!have_13) return fatal(t, A_PROTOCOL_VERSION, "client does not offer TLS 1.3");
            if (t->quic && sl) return fatal(t, A_ILLEGAL_PARAMETER, "legacy_session_id in a QUIC ClientHello");   // RFC 9001 8.4
            if (t->quic && !have_tp) return fatal(t, A_MISSING_EXTENSION, "client sent no quic_transport_parameters");   // 8.2
            if (t->hrr) {
                const uint8_t *asked = t->hrr_group == GROUP_X25519 ? shX : t->hrr_group == GROUP_P256 ? shP : shM;
                if (nshares != 1 || !asked) return fatal(t, A_ILLEGAL_PARAMETER, "ClientHello2 key_share is not the one HelloRetryRequest asked for");   // §4.2.8
            }
            // ---- PSK resumption attempt (first identity only)
            int suite = 0; t->resumed = 0;
            ticket_info psk_ti = { 0 }; uint32_t psk_obf = 0, psk_age_add = 0; const uint8_t *psk_tid = NULL;   // the accepted ticket, for 0-RTT
            if (pskext && psk_modes_ok && t->ctx->tickets && pskext_len >= 2 && binders_off) {
                size_t il = rd16(pskext); const uint8_t *id = pskext + 2;
                if (il >= 6) { size_t tl = rd16(id); if (tl + 6 <= il) {
                    int th_alg; uint8_t psk[48]; size_t psklen; uint32_t age_add;
                    if (ticket_open(t, id + 2, tl, &th_alg, psk, &psklen, &age_add, &psk_ti)) {
                        // a suite with the ticket's hash, in our preference order
                        static const int pref[] = { SUITE_AES128, SUITE_CHACHA, SUITE_AES256 };
                        for (int k = 0; k < 3 && !suite; k++) if (suite_hash(pref[k]) == th_alg) for (size_t j = 0; j < csl; j += 2) if ((int)rd16(suites + j) == pref[k]) { suite = pref[k]; break; }
                        if (suite) {
                            const uint8_t *bl = pskext + 2 + il; size_t bll = (size_t)(pskext + pskext_len - bl);
                            intptr_t hl = rktcrypto_digest_size(th_alg);
                            if (bll >= 3 && bl[2] == hl && bll >= 3 + (size_t)hl) {
                                buf_t tmp = { 0 }; buf_put(&tmp, t->tr.p, t->tr.n); buf_put(&tmp, t->hb.p, binders_off);
                                if (tmp.oom) { free(tmp.p); rktcrypto_secure_clear(psk, 0, (intptr_t)sizeof psk); return nomem(t); }
                                uint8_t th[48], b[48]; rktcrypto_tls13_transcript_hash(th_alg, tmp.p, 0, (intptr_t)tmp.n, th); free(tmp.p);
                                psk_binder(th_alg, psk, psklen, th, b);
                                if (rkttls_ct_eq(b, bl + 3, (size_t)hl)) { memcpy(t->psk, psk, psklen); t->psk_len = psklen; t->resumed = 1;
                                    psk_obf = rd32(id + 2 + tl); psk_age_add = age_add; psk_tid = id + 2; }
                                else suite = 0;
                            } else suite = 0;
                        }
                    } rktcrypto_secure_clear(psk, 0, (intptr_t)sizeof psk); } }
            }
            if (!suite) { static const int pref[] = { SUITE_AES128, SUITE_CHACHA, SUITE_AES256 };
                for (int k = 0; k < 3 && !suite; k++) for (size_t j = 0; j < csl; j += 2) if ((int)rd16(suites + j) == pref[k]) { suite = pref[k]; break; } }
            if (!suite) return fatal(t, A_HANDSHAKE_FAILURE, "no common cipher suite");
            // ---- key share / HelloRetryRequest
            const uint8_t *peer = NULL; size_t plen = 0; int group = 0;
            if (shM) { group = GROUP_X25519MLKEM768; peer = shM; plen = lM; } else if (shX) { group = GROUP_X25519; peer = shX; plen = lX; } else if (shP) { group = GROUP_P256; peer = shP; plen = lP; }
            if (!peer) {
                if (t->hrr) return fatal(t, A_HANDSHAKE_FAILURE, "no usable key share after HelloRetryRequest");
                int want = grp_x ? GROUP_X25519 : grp_p ? GROUP_P256 : grp_m ? GROUP_X25519MLKEM768 : 0;
                if (!want) return fatal(t, A_HANDSHAKE_FAILURE, "no common group");
                t->hrr = 1; t->hrr_group = want; ch_repeat_digest(p, fixed_len, p + fixed_len + 2, n - fixed_len - 2, t->ch1_digest); choose_suite_params(t, suite);
                hs_consume(t, blen, 1); transcript_hrr_reset(t);
                buf_t m = { 0 }; put8(&m, HS_SERVER_HELLO); size_t L = m.n; put24(&m, 0); put16(&m, 0x0303); buf_put(&m, HRR_RANDOM, 32); put8(&m, (unsigned)sl); buf_put(&m, sid, sl);
                put16(&m, (unsigned)suite); put8(&m, 0); size_t E = m.n; put16(&m, 0);
                { size_t x = ext_begin(&m, EXT_SUPPORTED_VERSIONS); put16(&m, 0x0304); patch16(&m, x); }
                { size_t x = ext_begin(&m, EXT_KEY_SHARE); put16(&m, (unsigned)want); patch16(&m, x); }
                patch16(&m, E); patch24(&m, L); if (send_hs_free(t, &m) == RKTTLS_ERROR || send_ccs(t) == RKTTLS_ERROR) return RKTTLS_ERROR;
                { int r = flush_out(t); if (r == RKTTLS_ERROR) return r; }
                break;   // wait for ClientHello2
            }
            if (t->hrr && suite != t->suite) return fatal(t, A_ILLEGAL_PARAMETER, "cipher suite changed in ClientHello2");
            choose_suite_params(t, suite); t->group = group;
            // ---- QUIC 0-RTT: accepted only with 0-RTT on, a ticket that allows it under the same 0-RTT context and suite,
            // a ticket age within the window, and a ticket whose 0-RTT was not accepted before (RFC 8446 §8, RFC 9001 4.6)
            int early_ok = 0;
            if (have_early && t->resumed && t->q_early && psk_ti.early && psk_tid && !t->hrr && psk_ti.suite == suite && !memcmp(psk_ti.ectx, t->q_ectx, 32)) {
                early_ok = replay_check_and_record(t->ctx, psk_tid, psk_ti.created_ms, (int64_t)(uint32_t)(psk_obf - psk_age_add));
                if (early_ok < 0) return nomem(t);
            }
            t->q_early_accepted = early_ok;
            // ---- certificate slot and signature scheme (full handshake only)
            t->slot = select_slot(t);
            if (!t->resumed) { int ok = 0; for (size_t j = 0; j + 1 < sigalgs_len; j += 2) if ((int)rd16(sigalgs + j) == t->slot->scheme) ok = 1;
                if (!ok) return fatal(t, A_HANDSHAKE_FAILURE, "client does not accept our signature scheme"); }
            // ---- ALPN: our preference order
            t->alpn_sel[0] = 0;
            if (alpn && t->ctx->alpn) { const char *op; size_t ol; for (int k = 0; !t->alpn_sel[0] && alpn_nth(t->ctx->alpn, k, &op, &ol); k++) { size_t j = 0; while (j < alpn_len) { size_t pl = alpn[j]; if (j + 1 + pl > alpn_len) break; if (pl == ol && !memcmp(alpn + j + 1, op, pl)) { memcpy(t->alpn_sel, op, ol); t->alpn_sel[ol] = 0; break; } j += 1 + pl; } } }
            if (alpn && t->ctx->alpn && !t->alpn_sel[0] && !t->ctx->alpn_lenient)
                return fatal(t, A_NO_APPLICATION_PROTOCOL, "no ALPN protocol in common");   // RFC 7301 §3.2 (#13)
            if (t->quic && !t->alpn_sel[0]) return fatal(t, A_NO_APPLICATION_PROTOCOL, "no ALPN protocol agreed (required in QUIC)");   // RFC 9001 8.1
            if (t->quic && !t->q_tp) return fatal(t, A_INTERNAL_ERROR, "QUIC transport parameters not set");
            uint8_t sid_copy[32]; memcpy(sid_copy, sid, sl);
            if (t->quic && !quic_queue(t, RKTTLS_QEV_PEER_TRANSPORT_PARAMS, RKTTLS_LEVEL_INITIAL, 0, peer_tp, peer_tp_len)) return nomem(t);
            hs_consume(t, blen, 1);
            if (early_ok) {   // client_early_traffic_secret over the ClientHello just added to the transcript
                uint8_t es[48], th[48], cets[48];
                derive_early(t->hash, t->psk, t->psk_len, es); thash(t, th);
                rktcrypto_tls13_derive_secret(t->hash, es, (const uint8_t *)"c e traffic", 11, th, cets);
                quic_queue(t, RKTTLS_QEV_SET_READ_SECRET, RKTTLS_LEVEL_EARLY, suite, cets, (size_t)t->hl);
                quic_queue(t, RKTTLS_QEV_EARLY_DATA_ACCEPTED, RKTTLS_LEVEL_EARLY, suite, NULL, 0);
                rktcrypto_secure_clear(es, 0, (intptr_t)sizeof es); rktcrypto_secure_clear(cets, 0, (intptr_t)sizeof cets);
            } else if (have_early) quic_queue(t, RKTTLS_QEV_EARLY_DATA_REJECTED, RKTTLS_LEVEL_EARLY, suite, NULL, 0);
            if (t->hb.n) return fatal(t, A_UNEXPECTED_MESSAGE, KEY_CHANGE_ALIGN);   // ClientHello precedes a key change
            // ---- ServerHello
            uint8_t shared[64]; size_t slen;
            { buf_t m = { 0 }; uint8_t rnd[32]; if (!rand_t(t, rnd, 32)) return fatal(t, A_INTERNAL_ERROR, "random source failed");
              put8(&m, HS_SERVER_HELLO); size_t L = m.n; put24(&m, 0); put16(&m, 0x0303); buf_put(&m, rnd, 32); put8(&m, (unsigned)sl); buf_put(&m, sid_copy, sl);
              put16(&m, (unsigned)suite); put8(&m, 0); size_t E = m.n; put16(&m, 0);
              { size_t x = ext_begin(&m, EXT_SUPPORTED_VERSIONS); put16(&m, 0x0304); patch16(&m, x); }
              if (t->resumed) { size_t x = ext_begin(&m, EXT_PSK); put16(&m, 0); patch16(&m, x); }
              { size_t x = ext_begin(&m, EXT_KEY_SHARE); put16(&m, (unsigned)group); size_t kl = m.n; put16(&m, 0);
                { int ss = server_shared(t, peer, plen, &m, shared, &slen);
                  if (ss <= 0) { free(m.p); return ss < 0 ? fatal(t, A_INTERNAL_ERROR, "random source failed") : fatal(t, A_HANDSHAKE_FAILURE, "bad client key share"); } }
                patch16(&m, kl); patch16(&m, x); }
              patch16(&m, E); patch24(&m, L); if (send_hs_free(t, &m) == RKTTLS_ERROR) return RKTTLS_ERROR; }
            derive_handshake(t, shared, slen); rktcrypto_secure_clear(shared, 0, (intptr_t)sizeof shared);
            if (send_ccs(t) == RKTTLS_ERROR) return RKTTLS_ERROR;
            install_secret(t, 1, RKTTLS_LEVEL_HANDSHAKE, t->s_hs); install_secret(t, 0, RKTTLS_LEVEL_HANDSHAKE, t->c_hs);
            // ---- EncryptedExtensions
            { buf_t m = { 0 }; put8(&m, HS_ENCRYPTED_EXT); size_t L = m.n; put24(&m, 0); size_t E = m.n; put16(&m, 0);
              if (t->alpn_sel[0]) { size_t al = strlen(t->alpn_sel); size_t x = ext_begin(&m, EXT_ALPN); put16(&m, (unsigned)(al + 1)); put8(&m, (unsigned)al); buf_put(&m, t->alpn_sel, al); patch16(&m, x); }
              if (t->peer_sent_rsl && !t->quic) { size_t x = ext_begin(&m, EXT_RSL); put16(&m, MAX_PLAIN + 1); patch16(&m, x); }
              if (t->quic) { size_t x = ext_begin(&m, EXT_QUIC_TP); buf_put(&m, t->q_tp, t->q_tp_len); patch16(&m, x); t->q_tp_sent = 1; }
              if (early_ok) { size_t x = ext_begin(&m, EXT_EARLY_DATA); patch16(&m, x); }
              patch16(&m, E); patch24(&m, L); if (send_hs_free(t, &m) == RKTTLS_ERROR) return RKTTLS_ERROR; }
            if (!t->resumed) {
                { buf_t m = { 0 }; put8(&m, HS_CERT); size_t L = m.n; put24(&m, 0); put8(&m, 0); size_t LL = m.n; put24(&m, 0);
                  for (long k = 0; k < t->slot->nchain; k++) { put24(&m, (unsigned)t->slot->chain[k].der_len); buf_put(&m, t->slot->chain[k].der, t->slot->chain[k].der_len); put16(&m, 0); }
                  patch24(&m, LL); patch24(&m, L); if (send_hs_free(t, &m) == RKTTLS_ERROR) return RKTTLS_ERROR; }
                { uint8_t content[64 + sizeof CV_CTX_SERVER + 48]; size_t cl = cv_content(t, content); uint8_t sig[RKTCRYPTO_RSA_MAX_BYTES]; size_t sn = sign_cv(t->slot, content, cl, sig);
                  if (!sn) return fatal(t, A_INTERNAL_ERROR, "signing failed");
                  buf_t m = { 0 }; put8(&m, HS_CERT_VERIFY); put24(&m, (unsigned)(4 + sn)); put16(&m, (unsigned)t->slot->scheme); put16(&m, (unsigned)sn); buf_put(&m, sig, sn); if (send_hs_free(t, &m) == RKTTLS_ERROR) return RKTTLS_ERROR; }
            }
            { buf_t m = { 0 }; uint8_t vd[48]; finished_verify_data(t, t->s_hs, vd); put8(&m, HS_FINISHED); put24(&m, (unsigned)t->hl); buf_put(&m, vd, (size_t)t->hl); if (send_hs_free(t, &m) == RKTTLS_ERROR) return RKTTLS_ERROR; }
            { uint8_t s_ap[48]; derive_app(t, t->c_ap_stash, s_ap); install_secret(t, 1, RKTTLS_LEVEL_APPLICATION, s_ap); rktcrypto_secure_clear(s_ap, 0, (intptr_t)sizeof s_ap); }
            t->state = S_WAIT_CLIENT_FIN;
            { int r = flush_out(t); if (r == RKTTLS_ERROR) return r; }
            break; }
        case S_WAIT_CLIENT_FIN: {
            if (type == HS_CERT) return fatal(t, A_UNEXPECTED_MESSAGE, "client certificates not supported");
            if (type != HS_FINISHED) return fatal(t, A_UNEXPECTED_MESSAGE, "expected client Finished");
            uint8_t vd[48]; finished_verify_data(t, t->c_hs, vd);
            if (blen != (size_t)t->hl || !rkttls_ct_eq(vd, body, (size_t)t->hl)) return fatal(t, A_DECRYPT_ERROR, "client Finished mismatch");
            hs_consume(t, blen, 1);
            if (t->hb.n) return fatal(t, A_UNEXPECTED_MESSAGE, KEY_CHANGE_ALIGN);   // client Finished precedes a key change
            derive_res_master(t);
            install_secret(t, 0, RKTTLS_LEVEL_APPLICATION, t->c_ap_stash);
            t->state = S_DONE; t->done = 1; t->tr.n = 0; clear_handshake_secrets(t);
            if (t->quic) quic_queue(t, RKTTLS_QEV_HANDSHAKE_DONE, RKTTLS_LEVEL_APPLICATION, 0, NULL, 0);
            if (t->ctx->tickets && send_new_session_ticket(t) != RKTTLS_OK) return fatal(t, A_INTERNAL_ERROR, "ticket");
            return flush_out(t); }
        default: return fatal(t, A_INTERNAL_ERROR, "bad server state");
        }
    }
}

// the record-layer calls on a QUIC connection: misuse, the connection stays usable
static int quic_only_misuse(rkttls *t, const char *who) {
    if (!t->code || t->code == RKTTLS_E_STATE) { t->code = RKTTLS_E_STATE; snprintf(t->err, sizeof t->err, "%s on a QUIC connection", who); }
    return RKTTLS_ERROR;
}
int rkttls_handshake(rkttls *t) {
    if (t->quic) return quic_only_misuse(t, "rkttls_handshake");
    if (t->state == S_ERROR) return RKTTLS_ERROR;
    if (t->done) return flush_out(t);
    for (;;) {
        int r = flush_out(t); if (r != RKTTLS_OK) return r;
        r = t->is_server ? server_step(t) : client_step(t);
        // some send_hs/send_ccs results inside the steps are not checked, and hs_consume cannot fail:
        // a failure they recorded is reported here rather than at a later, unrelated call
        if (r != RKTTLS_ERROR && t->state == S_ERROR) return RKTTLS_ERROR;
        if (r != RKTTLS_ERROR && conn_oom(t)) return nomem(t);
        if (r != RKTTLS_WANT_READ) return r;
        r = flush_out(t); if (r != RKTTLS_OK) return r;
        for (;;) {
            r = recv_record(t);
            if (r == RKTTLS_OK) { if (hs_pending(t)) break; continue; }
            if (r == RKTTLS_WANT_READ) { r = fill_in(t); if (r == RKTTLS_OK) continue; if (r == RKTTLS_EOF) { snprintf(t->err, sizeof t->err, "connection closed during handshake"); set_code(t, RKTTLS_E_IO); t->state = S_ERROR; return RKTTLS_ERROR; } return r; }
            if (r == RKTTLS_CLOSED) { snprintf(t->err, sizeof t->err, "close_notify during handshake"); set_code(t, RKTTLS_E_PEER_ALERT); t->state = S_ERROR; }
            return RKTTLS_ERROR;
        }
    }
}

// ---------------------------------------------------------------- post-handshake messages
static int process_post_hs(rkttls *t) {
    int type; const uint8_t *body; size_t blen;
    for (;;) {
        if (conn_oom(t)) return nomem(t);   // as in client_step
        int hp = hs_peek(t, &type, &body, &blen); if (hp < 0) return fatal(t, A_DECODE_ERROR, "post-handshake message too long"); if (hp == 0) return RKTTLS_OK;
        if (type == HS_NEW_SESSION_TICKET) {
            if (!t->is_server && t->ctx->tickets && blen >= 13) {
                uint32_t life = rd32(body), age_add = rd32(body + 4); size_t nl = body[8];
                if (9 + nl + 2 <= blen) { const uint8_t *nonce = body + 9; size_t tl = rd16(body + 9 + nl); const uint8_t *tk = body + 11 + nl;
                    if (11 + nl + tl <= blen && tl > 0) { uint8_t psk[48]; int early = 0;
                        size_t x = 11 + nl + tl;   // extensions: early_data allows 0-RTT; in QUIC its value must be 0xffffffff (RFC 9001 4.6.1)
                        if (x + 2 <= blen) { size_t el = rd16(body + x), i = x + 2; if (i + el > blen) return fatal(t, A_DECODE_ERROR, "NewSessionTicket extensions");
                            while (i + 4 <= x + 2 + el) { unsigned et = rd16(body + i), ln = rd16(body + i + 2); i += 4; if (i + ln > x + 2 + el) return fatal(t, A_DECODE_ERROR, "NewSessionTicket extension");
                                if (et == EXT_EARLY_DATA) { if (ln != 4) return fatal(t, A_DECODE_ERROR, "early_data in NewSessionTicket");
                                    if (t->quic && rd32(body + i) != 0xffffffffu) return fatal(t, A_ILLEGAL_PARAMETER, "QUIC ticket with max_early_data_size other than 0xffffffff");
                                    early = 1; }
                                i += ln; } }
                        if (rktcrypto_tls13_expand_label(t->hash, t->res_master, t->hl, (const uint8_t *)"resumption", 10, nonce, (intptr_t)nl, psk, t->hl)) cache_store(t, tk, tl, psk, age_add, life > 604800 ? 604800 : life, early);
                        rktcrypto_secure_clear(psk, 0, (intptr_t)sizeof psk); } }
            }
        } else if (type == HS_KEY_UPDATE) {
            if (t->quic) return fatal(t, A_UNEXPECTED_MESSAGE, "TLS KeyUpdate on a QUIC connection");   // RFC 9001 6
            if (blen != 1 || body[0] > 1) return fatal(t, A_DECODE_ERROR, "KeyUpdate");
            int req = body[0]; hs_consume(t, blen, 0);
            if (t->hb.n) return fatal(t, A_UNEXPECTED_MESSAGE, KEY_CHANGE_ALIGN);   // KeyUpdate precedes a key change
            if (!key_update_dir(t, &t->rd)) return fatal(t, A_INTERNAL_ERROR, "key update");
            // RFC 8446 4.6.3: a side that receives several requests while it sends nothing answers with a
            // single update. An answer that is still in the output buffer, with no application data queued
            // after it, is that update; without this a peer that requests and never reads grows the buffer.
            if (req && !(t->ku_resp_pending && t->opos < t->ob.n)) {
                uint8_t m[5] = { HS_KEY_UPDATE, 0, 0, 1, 0 }; send_record(t, CT_HS, m, 5); if (!key_update_dir(t, &t->wr)) return fatal(t, A_INTERNAL_ERROR, "key update");
                t->ku_resp_pending = 1; }
            continue;
        } else return fatal(t, A_UNEXPECTED_MESSAGE, "unexpected post-handshake message");
        hs_consume(t, blen, 0);
    }
}

// ---------------------------------------------------------------- application data
long rkttls_read(rkttls *t, void *buf, size_t n) {
    if (t->quic) return quic_only_misuse(t, "rkttls_read");
    if (t->state == S_ERROR) return RKTTLS_ERROR;
    if (!t->done) { int r = rkttls_handshake(t); if (r != RKTTLS_OK) return r; }
    for (;;) {
        if (t->pb.n) { size_t k = n < t->pb.n ? n : t->pb.n; memcpy(buf, t->pb.p, k); buf_consume(&t->pb, k); return (long)k; }
        if (t->closed) return RKTTLS_CLOSED;
        if (t->eof) return RKTTLS_EOF;
        int r = recv_record(t);
        if (r == RKTTLS_OK) { if (t->hb.n && (r = process_post_hs(t)) != RKTTLS_OK) return r; if (t->state == S_ERROR) return RKTTLS_ERROR; if (t->ob.n) { r = flush_out(t); if (r == RKTTLS_ERROR) return r; } continue; }
        if (r == RKTTLS_WANT_READ) {
            // engine mode: WANT_READ only with an empty output buffer, so pending output is reported first
            if (t->ob.n) { r = flush_out(t); if (r == RKTTLS_ERROR || (t->engine && r == RKTTLS_WANT_WRITE)) return r; }
            r = fill_in(t);
            if (r == RKTTLS_OK) continue;
            // R4: end of input at a record boundary without close_notify may be a truncation (RFC 8446 §6.1),
            // so it is reported as RKTTLS_EOF, distinct from RKTTLS_CLOSED; inside a record it is an error
            if (r == RKTTLS_EOF) { if (t->rb.n == 0) { t->eof = 1; return RKTTLS_EOF; } snprintf(t->err, sizeof t->err, "EOF inside a record"); set_code(t, RKTTLS_E_IO); t->state = S_ERROR; return RKTTLS_ERROR; }
            return r;
        }
        return r;
    }
}
long rkttls_write(rkttls *t, const void *buf, size_t n) {
    if (t->quic) return quic_only_misuse(t, "rkttls_write");
    if (t->state == S_ERROR) return RKTTLS_ERROR;
    if (!t->done) {   // C1: no application data before the handshake completes; the connection stays usable
        if (!t->code || t->code == RKTTLS_E_STATE) { t->code = RKTTLS_E_STATE; snprintf(t->err, sizeof t->err, "rkttls_write before the handshake completed"); }
        return RKTTLS_ERROR;
    }
    if (t->ob.n - t->opos) { int r = flush_out(t); if (r == RKTTLS_ERROR) return r; if (t->ob.n - t->opos > 256 * 1024) return RKTTLS_WANT_WRITE; }
    if (n == 0) return 0;
    size_t chunk = n > MAX_PLAIN ? MAX_PLAIN : n;
    int r = send_record(t, CT_APP, (const uint8_t *)buf, chunk); if (r != RKTTLS_OK) return r;
    r = flush_out(t); if (r == RKTTLS_ERROR) return r;
    return (long)chunk;
}
int rkttls_flush(rkttls *t) { return flush_out(t); }
int rkttls_shutdown(rkttls *t) {
    if (t->quic) return quic_only_misuse(t, "rkttls_shutdown");
    if (t->state == S_ERROR) return RKTTLS_ERROR;
    if (!t->close_sent) { t->close_sent = 1; send_alert(t, 1, A_CLOSE_NOTIFY); }
    return flush_out(t);
}

// ---------------------------------------------------------------- engine mode (INTERFACE-REQUIREMENTS R1)
// The same connection object without an fd: flush_out and fill_in above do no I/O, and the caller
// moves ciphertext. rkttls_input only copies (all protocol work happens in handshake/read/write),
// and buffers at most MAX_INPUT_BUFFERED bytes, so every call does bounded work.
#define MAX_INPUT_BUFFERED (2 * MAX_REC)
rkttls *rkttls_new_engine(rkttls_ctx *ctx, const char *sni) {
    rkttls *t = rkttls_new(ctx, -1, sni);
    if (t) t->engine = 1;
    return t;
}
long rkttls_input(rkttls *t, const void *buf, size_t n) {
    if (t->quic) return quic_only_misuse(t, "rkttls_input");
    if (!t->engine || t->state == S_ERROR) return RKTTLS_ERROR;
    if (t->in_eof) return 0;
    size_t room = t->rb.n < MAX_INPUT_BUFFERED ? MAX_INPUT_BUFFERED - t->rb.n : 0, k = n < room ? n : room;
    if (k == 0) return 0;
    if (!buf_reserve(&t->rb, k)) return record_nomem(t);
    memcpy(t->rb.p + t->rb.n, buf, k); t->rb.n += k; count(&g_recv_bytes, k);
    return (long)k;
}
void rkttls_input_eof(rkttls *t) { t->in_eof = 1; }

// ---------------------------------------------------------------- errors (INTERFACE-REQUIREMENTS R5)
int rkttls_error_code(const rkttls *t) { return t->code; }
int rkttls_alert_sent(const rkttls *t) { return t->alert_sent; }
int rkttls_alert_received(const rkttls *t) { return t->alert_recv; }
int rkttls_peer_close_notify(const rkttls *t) { return t->peer_close_notify; }
size_t rkttls_output_pending(const rkttls *t) { return t->ob.n - t->opos; }
long rkttls_output(rkttls *t, void *buf, size_t n) {
    if (t->quic) return quic_only_misuse(t, "rkttls_output");
    if (!t->engine) return RKTTLS_ERROR;
    size_t k = t->ob.n - t->opos; if (k > n) k = n;
    if (k) { memcpy(buf, t->ob.p + t->opos, k); t->opos += k; count(&g_send_bytes, k); }
    if (t->opos == t->ob.n) t->ob.n = t->opos = 0;
    else if (t->opos > t->ob.cap / 2) { buf_consume(&t->ob, t->opos); t->opos = 0; }
    return (long)k;
}

// ---------------------------------------------------------------- self test
#ifdef RKTTLS_TESTING
int (*rkttls_test_tls13_selftest)(void) = rktcrypto_tls13_selftest;   // test/engine.c replaces it
# define TLS13_SELFTEST() rkttls_test_tls13_selftest()
#else
# define TLS13_SELFTEST() rktcrypto_tls13_selftest()
#endif
// ---------------------------------------------------------------- QUIC mode (INTERFACE-REQUIREMENTS R10)
// The handshake state machines above run unchanged; in QUIC mode send_record queues handshake bytes as
// WRITE_DATA at q_wlevel, install_secret queues the secrets, and rkttls_quic_input feeds hb directly.
rkttls *rkttls_new_quic(rkttls_ctx *ctx, const char *sni) {
    if (!ctx || !ctx->alpn) return NULL;   // RFC 9001 8.1: QUIC needs ALPN
    rkttls *t = rkttls_new(ctx, -1, sni); if (!t) return NULL;
    t->quic = 1; t->engine = 1; t->q_rlevel = t->q_wlevel = RKTTLS_LEVEL_INITIAL;
    buf_free(&t->rb); buf_free(&t->ob);   // no records
    return t;
}
int rkttls_quic_set_transport_params(rkttls *t, const uint8_t *p, size_t n) {
    if (!t->quic) return quic_only_misuse(t, "rkttls_quic_set_transport_params on a non-QUIC connection");
    if (t->q_tp_sent || n > MAX_QUIC_TP) {
        if (!t->code || t->code == RKTTLS_E_STATE) { t->code = RKTTLS_E_STATE; snprintf(t->err, sizeof t->err, t->q_tp_sent ? "transport parameters already sent" : "transport parameters longer than " STR(MAX_QUIC_TP) " bytes"); }
        return RKTTLS_ERROR;
    }
    uint8_t *copy = RK_MALLOC(n ? n : 1); if (!copy) { set_code(t, RKTTLS_E_NOMEM); snprintf(t->err, sizeof t->err, "out of memory"); return RKTTLS_ERROR; }
    memcpy(copy, p, n); free(t->q_tp); t->q_tp = copy; t->q_tp_len = n;
    return RKTTLS_OK;
}
// run the state machine on what hb holds; RKTTLS_OK unless it failed
static int quic_run(rkttls *t) {
    int r = t->done ? process_post_hs(t) : t->is_server ? server_step(t) : client_step(t);
    if (r != RKTTLS_ERROR && t->state == S_ERROR) return RKTTLS_ERROR;
    if (r != RKTTLS_ERROR && conn_oom(t)) return nomem(t);
    if (r == RKTTLS_ERROR) return r;
    if (t->done && t->hb.n) return process_post_hs(t) == RKTTLS_ERROR ? RKTTLS_ERROR : RKTTLS_OK;
    return RKTTLS_OK;
}
int rkttls_quic_start(rkttls *t) {
    if (!t->quic) return quic_only_misuse(t, "rkttls_quic_start on a non-QUIC connection");
    if (t->state == S_ERROR) return RKTTLS_ERROR;
    if (t->is_server) return RKTTLS_OK;
    if (t->state != S_INIT || !t->q_tp) {
        if (!t->code || t->code == RKTTLS_E_STATE) { t->code = RKTTLS_E_STATE; snprintf(t->err, sizeof t->err, t->q_tp ? "rkttls_quic_start called twice" : "QUIC transport parameters not set"); }
        return RKTTLS_ERROR;
    }
    return quic_run(t);
}
int rkttls_quic_input(rkttls *t, int level, const uint8_t *data, size_t n) {
    if (!t->quic) return quic_only_misuse(t, "rkttls_quic_input on a non-QUIC connection");
    if (t->state == S_ERROR) return RKTTLS_ERROR;
    if (!t->is_server && t->state == S_INIT) {
        if (!t->code || t->code == RKTTLS_E_STATE) { t->code = RKTTLS_E_STATE; snprintf(t->err, sizeof t->err, "rkttls_quic_input before rkttls_quic_start"); }
        return RKTTLS_ERROR;
    }
    // RFC 9001 4.1.3: handshake data must arrive at the level the handshake is at
    if (level != t->q_rlevel) return fatal(t, A_UNEXPECTED_MESSAGE, "handshake data at the wrong encryption level");
    if (n > MAX_QUIC_HB - t->hb.n) return fatal(t, A_DECODE_ERROR, "handshake message too long");
    buf_put(&t->hb, data, n); if (t->hb.oom) return nomem(t);
    return quic_run(t);
}
// 0-RTT (RFC 9001 4.6): client offers it with a ticket that allows it; server accepts it and issues tickets allowing it
int rkttls_quic_set_early_data(rkttls *t, int enable) {
    if (!t->quic) return quic_only_misuse(t, "rkttls_quic_set_early_data on a non-QUIC connection");
    if (t->is_server ? t->state != S_WAIT_CH || t->hrr : t->state != S_INIT) {
        if (!t->code || t->code == RKTTLS_E_STATE) { t->code = RKTTLS_E_STATE; snprintf(t->err, sizeof t->err, "rkttls_quic_set_early_data after the handshake started"); }
        return RKTTLS_ERROR;
    }
    t->q_early = enable != 0; return RKTTLS_OK;
}
int rkttls_quic_set_session_data(rkttls *t, const uint8_t *p, size_t n) {
    if (!t->quic || t->is_server) return quic_only_misuse(t, "rkttls_quic_set_session_data outside a QUIC client");
    if (n > MAX_SESSION_DATA) { if (!t->code || t->code == RKTTLS_E_STATE) { t->code = RKTTLS_E_STATE; snprintf(t->err, sizeof t->err, "session data longer than " STR(MAX_SESSION_DATA) " bytes"); } return RKTTLS_ERROR; }
    uint8_t *copy = RK_MALLOC(n ? n : 1); if (!copy) { set_code(t, RKTTLS_E_NOMEM); snprintf(t->err, sizeof t->err, "out of memory"); return RKTTLS_ERROR; }
    memcpy(copy, p, n); free(t->q_sdata); t->q_sdata = copy; t->q_sdata_len = n;
    return RKTTLS_OK;
}
int rkttls_quic_set_early_data_context(rkttls *t, const uint8_t *p, size_t n) {
    if (!t->quic || !t->is_server) return quic_only_misuse(t, "rkttls_quic_set_early_data_context outside a QUIC server");
    rktcrypto_digest_oneshot(RKTCRYPTO_SHA256, p, 0, (intptr_t)n, t->q_ectx, 0, 32);
    return RKTTLS_OK;
}

int rkttls_quic_next_event(rkttls *t, rkttls_quic_event *ev) {
    if (t->q_last) { rktcrypto_secure_clear(t->q_last, 0, (intptr_t)t->q_last_len); free(t->q_last); t->q_last = NULL; t->q_last_len = 0; }
    memset(ev, 0, sizeof *ev);
    if (t->q_head >= t->q_nev) { t->q_head = t->q_nev = 0; return 0; }
    qev_t *e = &t->q_ev[t->q_head++];
    ev->kind = e->kind; ev->level = e->level; ev->suite = e->suite; ev->data = e->data; ev->len = e->len;
    t->q_last = e->data; t->q_last_len = e->len; e->data = NULL;
    if (t->q_head == t->q_nev) t->q_head = t->q_nev = 0;
    return 1;
}

int rkttls_selftest(void) {
    int r = TLS13_SELFTEST();   // 0 = all steps passed, else the number of the failing step
    uint8_t a[16] = { 1 }, b[16] = { 1 }; if (!rkttls_ct_eq(a, b, 16)) return 0; b[15] = 2; if (rkttls_ct_eq(a, b, 16)) return 0;
    uint8_t inner[8] = { 1, 2, 3, 23, 0, 0, 0, 0 }; if (rkttls_inner_strip(inner, 8) != 3) return 0; if (rkttls_inner_strip(inner + 4, 4) != -1) return 0;
    uint8_t hdr[5] = { 23, 3, 3, 0x12, 0x34 }; if (rkttls_rec_hdr(hdr) != ((23u << 16) | 0x1234)) return 0;
    // ML-KEM round trip
    uint8_t pk[MLKEM_PK], sk[MLKEM_SK], ct[MLKEM_CT], s1[32], s2[32];
    if (!rktcrypto_mlkem768_keypair(pk, sk) || !rktcrypto_mlkem768_encaps(ct, s1, pk) || !rktcrypto_mlkem768_decaps(s2, ct, sk) || memcmp(s1, s2, 32)) return 0;
    return r == 0;
}

#ifdef RKTTLS_TESTING
// test/negative.c only: one record of the given content type whose inner plaintext is exactly
// n + 1 bytes, sealed under the current write key, without fragmentation or size limits.
int rkttls_test_send_raw(rkttls *t, int type, const void *data, size_t n) {
    if (!t->wr.active) return RKTTLS_ERROR;
    uint8_t *inner = malloc(n + 1); if (!inner) return RKTTLS_ERROR;
    memcpy(inner, data, n); inner[n] = (uint8_t)type;
    if (!buf_reserve(&t->ob, 5 + n + 1 + 16)) { free(inner); return record_nomem(t); }
    intptr_t kl; const uint8_t *k = dir_key(&t->wr, &kl);
    intptr_t rl = rktcrypto_tls13_record_seal(t->aead, k, kl, t->wr.iv, 12, t->wr.seq, inner, (intptr_t)n + 1, t->ob.p + t->ob.n);
    free(inner); if (rl <= 0) return RKTTLS_ERROR;
    t->ob.n += (size_t)rl; t->wr.seq++;
    return flush_out(t);
}
// test/negative.c only: a KeyUpdate that asks the peer for one of its own (the library itself sends
// only the form that does not ask), followed by this side's own key change
int rkttls_test_request_key_update(rkttls *t) {
    static const uint8_t m[5] = { HS_KEY_UPDATE, 0, 0, 1, 1 };
    int r = rkttls_test_send_raw(t, CT_HS, m, 5);
    if (r == RKTTLS_ERROR || !key_update_dir(t, &t->wr)) return RKTTLS_ERROR;
    return r;
}
// the client leaves record_size_limit out of its ClientHello
void rkttls_test_client_no_rsl(rkttls_ctx *c, int on) { c->test_no_rsl = on; }
// 1 when the client saw extension type ext (< 64) in the server's EncryptedExtensions
int rkttls_test_ee_ext_seen(const rkttls *t, int ext) { return ext >= 0 && ext < 64 && (t->ee_exts >> ext & 1); }
// copy the cached ticket of `from` to `to`, so the client offers it under another server name
int rkttls_test_cache_alias(rkttls_ctx *c, const char *from, const char *to) {
    int ok = 0; pthread_mutex_lock(&c->mu);
    for (int i = 0; i < 64; i++) if (c->cache[i].tlen && !strcmp(c->cache[i].host, from)) {
        tcache_t *e = &c->cache[c->cache_next]; c->cache_next = (c->cache_next + 1) % 64;
        if (e != &c->cache[i]) { *e = c->cache[i]; snprintf(e->host, sizeof e->host, "%s", to); ok = 1; }
        break; }
    pthread_mutex_unlock(&c->mu); return ok;
}
#endif
