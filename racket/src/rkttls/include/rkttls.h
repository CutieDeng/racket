// rkttls.h -- TLS 1.3 (RFC 8446) connection layer on top of librktcrypto.
// Non-blocking, single-threaded friendly: every call returns RKTTLS_WANT_READ /
// RKTTLS_WANT_WRITE when the socket would block; call again when ready.
#pragma once
#include <stddef.h>
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif
enum { RKTTLS_CLOSED = 0, RKTTLS_OK = 1, RKTTLS_ERROR = -1, RKTTLS_WANT_READ = -2, RKTTLS_WANT_WRITE = -3 };

typedef struct rkttls_ctx rkttls_ctx;
typedef struct rkttls rkttls;

// server: default certificate chain (leaf first) + private key; alpn = comma-separated list in server preference order (or NULL)
rkttls_ctx *rkttls_ctx_new_server(const char *cert_chain_pem, const char *key_pem, const char *alpn);
// additional certificate for SNI-based selection (matched against its SAN); 1 ok, 0 error
int         rkttls_ctx_add_cert(rkttls_ctx *ctx, const char *cert_chain_pem, const char *key_pem);
// client: trust bundle PEM (NULL + verify=0 -> no verification); alpn = comma-separated list to offer
rkttls_ctx *rkttls_ctx_new_client(const char *ca_bundle_pem, int verify_peer, const char *alpn);
void        rkttls_ctx_set_tickets(rkttls_ctx *ctx, int enable);     // server: issue session tickets (default on); client: use cached tickets (default on)
void        rkttls_ctx_set_pq_eager(rkttls_ctx *ctx, int enable);    // client: send the X25519MLKEM768 key share in the first ClientHello (default: only after HRR)
void        rkttls_ctx_set_alpn_lenient(rkttls_ctx *ctx, int enable); // server: continue without ALPN when the client's list has no protocol in common
                                                                     //   with ours (default off: fail with no_application_protocol, RFC 7301 §3.2)
void        rkttls_ctx_free(rkttls_ctx *ctx);
const char *rkttls_ctx_error(const rkttls_ctx *ctx);   // non-NULL after a failed ctx_new (static string)

rkttls *rkttls_new(rkttls_ctx *ctx, int fd, const char *server_name /* client: SNI + hostname check + ticket cache key; NULL ok */);
void    rkttls_free(rkttls *t);                        // closes nothing; caller owns the fd

int   rkttls_handshake(rkttls *t);                     // OK | WANT_* | ERROR
long  rkttls_read(rkttls *t, void *buf, size_t n);     // >0 bytes | CLOSED (close_notify / clean EOF) | WANT_* | ERROR
long  rkttls_write(rkttls *t, const void *buf, size_t n); // >0 bytes accepted (buffered+flushed as far as possible) | WANT_WRITE | ERROR
                                                       // sends use MSG_NOSIGNAL where the platform has it: a closed peer gives ERROR, not SIGPIPE
int   rkttls_flush(rkttls *t);                         // OK when no encrypted output is pending | WANT_WRITE | ERROR
int   rkttls_shutdown(rkttls *t);                      // queue close_notify and flush; OK | WANT_WRITE | ERROR

int         rkttls_handshake_done(const rkttls *t);
int         rkttls_resumed(const rkttls *t);           // 1 if the handshake used a PSK (session ticket)
int         rkttls_hrr(const rkttls *t);               // 1 if a HelloRetryRequest happened
const char *rkttls_error_string(const rkttls *t);
const char *rkttls_cipher_name(const rkttls *t);
const char *rkttls_alpn_selected(const rkttls *t);     // "" if none
const char *rkttls_group_name(const rkttls *t);
const char *rkttls_sni(const rkttls *t);               // server: name received (or "")
uint64_t    rkttls_records_in(const rkttls *t);
uint64_t    rkttls_records_out(const rkttls *t);

// ---- engine mode: no I/O inside the library (INTERFACE-REQUIREMENTS R1)
// The caller moves ciphertext between the connection and its transport: rkttls_input() hands over
// bytes received, rkttls_output() takes bytes to send. rkttls_handshake/read/write/shutdown/flush
// keep their meaning; RKTTLS_WANT_READ means "more input needed" and is returned only while the
// output buffer is empty, RKTTLS_WANT_WRITE means "output waiting to be taken". A call that returns
// data or OK may also have queued output: drain rkttls_output_pending() after every call.
// No function blocks or calls back; rkttls_input only copies, so each call does bounded work.
rkttls *rkttls_new_engine(rkttls_ctx *ctx, const char *server_name);
long    rkttls_input(rkttls *t, const void *buf, size_t n);   // bytes taken, 0..n (at most two records are held) | ERROR
void    rkttls_input_eof(rkttls *t);                          // the transport reached end of file
size_t  rkttls_output_pending(const rkttls *t);               // ciphertext bytes waiting
long    rkttls_output(rkttls *t, void *buf, size_t n);        // bytes copied out (0 when nothing waits)

int rkttls_selftest(void);                             // 1 ok: rktcrypto tls13 KATs + unit checks
void rkttls_counters(uint64_t out[6]);                 // sends, send_eagain, recvs, recv_eagain, recv_bytes, send_bytes (process-wide, thread-safe)
#ifdef __cplusplus
}
#endif
