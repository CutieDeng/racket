// rkttls.h -- TLS 1.3 (RFC 8446) connection layer on top of librktcrypto.
// Non-blocking, single-threaded friendly: every call returns RKTTLS_WANT_READ /
// RKTTLS_WANT_WRITE when the socket would block; call again when ready.
#pragma once
#include <stddef.h>
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif
enum { RKTTLS_CLOSED = 0, RKTTLS_OK = 1, RKTTLS_ERROR = -1, RKTTLS_WANT_READ = -2, RKTTLS_WANT_WRITE = -3, RKTTLS_EOF = -4 };

typedef struct rkttls_ctx rkttls_ctx;
typedef struct rkttls rkttls;

// server: default certificate chain (leaf first) + private key; alpn = comma-separated list in server preference order (or NULL)
rkttls_ctx *rkttls_ctx_new_server(const char *cert_chain_pem, const char *key_pem, const char *alpn);
// additional certificate for SNI-based selection (matched against its SAN); 1 ok, 0 error
int         rkttls_ctx_add_cert(rkttls_ctx *ctx, const char *cert_chain_pem, const char *key_pem);
// server: the same from memory, PEM bytes that need not be NUL-terminated (the caller reads the files, e.g. so that
// a Racket security guard and current-directory apply); the key bytes are copied and the copy cleared after parsing
rkttls_ctx *rkttls_ctx_new_server_pem(const char *chain_pem, size_t chain_len, const char *key_pem, size_t key_len, const char *alpn);
int         rkttls_ctx_add_cert_pem(rkttls_ctx *ctx, const char *chain_pem, size_t chain_len, const char *key_pem, size_t key_len);
// alpn (both sides): comma-separated protocol names of 1-255 bytes each (RFC 7301 §3.1); another list, such as
// "h2,,http/1.1" or a name of 256 bytes, makes the context constructor fail (rkttls_ctx_error)
// client: ca_bundle_pem = path of a PEM file of trust anchors, or NULL (then add them with rkttls_ctx_add_trust_*;
// verify=1 without any anchor fails every handshake); alpn = comma-separated list to offer
rkttls_ctx *rkttls_ctx_new_client(const char *ca_bundle_pem, int verify_peer, const char *alpn);
// client: trust anchors from memory (INTERFACE-REQUIREMENTS R3), e.g. system roots the caller has loaded.
// Add them before the first rkttls_new on the context; from then on it is read-only and these return -1.
// Unparsable certificates (from files or memory) are skipped and counted, also PEM blocks whose base64 does not
// decode; out of memory sets rkttls_ctx_error.
// Which certificates a trust anchor accepts: every certificate in the trust store ends a path, whether it is a
// self-signed root or not (like OpenSSL's X509_V_FLAG_PARTIAL_CHAIN, or Go's Roots pool):
//  - an anchor that issued the last certificate of the path must be a CA (basicConstraints cA, or a self-issued
//    X.509 v1 certificate), with keyCertSign in its keyUsage if it has one, and valid at the time of the handshake;
//  - a certificate the peer sent that is itself in the trust store (pinning a server or intermediate certificate)
//    ends the path there and must be valid. As the leaf it need not be a CA, and it does not make its key a
//    certificate issuer; above the leaf it issued the certificate below it, so the rule above applies (a server
//    that sends the anchor in its chain gets the same checks as one that does not).
// The RFC 5280 checks on the path below the anchor (key usage, EKU, pathLen, name constraints) apply either way.
int         rkttls_ctx_add_trust_der(rkttls_ctx *ctx, const uint8_t *der, size_t len);  // 1 added | 0 unparsable | -1 refused or out of memory
long        rkttls_ctx_add_trust_pem(rkttls_ctx *ctx, const char *pem, size_t len);     // certificates added | -1 refused or out of memory
long        rkttls_ctx_trust_count(const rkttls_ctx *ctx);
long        rkttls_ctx_trust_skipped(const rkttls_ctx *ctx);
void        rkttls_ctx_set_tickets(rkttls_ctx *ctx, int enable);     // server: issue session tickets (default on); client: use cached tickets (default on)
void        rkttls_ctx_set_pq_eager(rkttls_ctx *ctx, int enable);    // client: send the X25519MLKEM768 key share in the first ClientHello (default: only after HRR)
void        rkttls_ctx_set_alpn_lenient(rkttls_ctx *ctx, int enable); // server: continue without ALPN when the client's list has no protocol in common
                                                                     //   with ours (default off: fail with no_application_protocol, RFC 7301 §3.2)
// limits, set before the first connection of the context; 1 ok | -1 refused (out of range, a connection exists, wrong side)
//  - handshake_limit: the longest handshake message accepted, in bytes (1 to 1048576). A connection fails with
//    decode_error as soon as the header of a longer one arrives, so a peer that has not authenticated makes it buffer
//    no more than this. Default 65536 for a server context, 131072 for a client context (certificate chains).
//  - early_data_replay (server, QUIC 0-RTT): window_ms is how far the ticket age the client reports may be from the
//    server's count (0 to 7200000, default 10000); entries is how many accepted tickets are remembered at a time (0 to
//    16777216, default 65536, 24 bytes each plus 4 to 8 for the index, allocated as they are needed). An entry lives for
//    twice the window, after which the age check refuses a replay. While the table is full 0-RTT is refused and the
//    handshake goes on without it, so at most entries / (2 * window_ms) per millisecond are accepted; 0 entries: no 0-RTT.
//    A larger window accepts clients with a longer round trip or a worse clock, and needs more entries.
int         rkttls_ctx_set_handshake_limit(rkttls_ctx *ctx, size_t bytes);
int         rkttls_ctx_set_early_data_replay(rkttls_ctx *ctx, size_t entries, uint32_t window_ms);
void        rkttls_ctx_free(rkttls_ctx *ctx);
const char *rkttls_ctx_error(const rkttls_ctx *ctx);   // non-NULL after a failed ctx_new (static string)

// client: with verification on (verify_peer = 1), server_name is required: with NULL the first rkttls_handshake
// fails with RKTTLS_E_CERT_HOSTNAME before anything is sent, since there would be no name to check the certificate
// against. server_name is sent as SNI (not when it is an IPv4 or IPv6 literal, RFC 6066 §3), checked against the
// certificate (a literal against its iPAddress entries, a name against its dNSName entries) and keys the ticket cache
rkttls *rkttls_new(rkttls_ctx *ctx, int fd, const char *server_name /* client: SNI + hostname check + ticket cache key; server: unused, pass NULL */);
void    rkttls_free(rkttls *t);                        // closes nothing; caller owns the fd

int   rkttls_handshake(rkttls *t);                     // OK | WANT_* | ERROR
long  rkttls_read(rkttls *t, void *buf, size_t n);     // >0 bytes | CLOSED | EOF | WANT_* | ERROR
                                                       //   CLOSED: the peer sent close_notify (rkttls_peer_close_notify() = 1)
                                                       //   EOF: the transport ended at a record boundary without close_notify;
                                                       //        a length-delimited protocol must treat it as a possible truncation
                                                       //        (RFC 8446 §6.1); inside a record it is ERROR with RKTTLS_E_IO
// Contract (INTERFACE-REQUIREMENTS C1): no application data leaves before the handshake has completed.
// rkttls_write fails with RKTTLS_E_STATE until then (the connection stays usable) and there is no 0-RTT,
// so when a handshake fails, none of the caller's data has been sent.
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

// ---- QUIC mode (RFC 9001; INTERFACE-REQUIREMENTS R10). TLS 1.3 without the record layer: handshake
// bytes go in and out per encryption level (QUIC CRYPTO frames), and the traffic secrets are handed
// to the caller, which protects QUIC packets itself (rktcrypto_quic_hp_mask, rktcrypto_aead_*).
// Interface: an event queue (as Go crypto/tls QUICConn), so no call blocks or calls back.
//  - The context must have ALPN; the handshake fails with no_application_protocol unless one is
//    agreed (RFC 9001 8.1), also with rkttls_ctx_set_alpn_lenient.
//  - Both sides must set transport parameters before the handshake (client: before
//    rkttls_quic_start; server: before the ClientHello arrives). The peer's arrive as an event;
//    a peer that sends none fails the handshake with missing_extension (8.2). Their content is
//    the caller's business.
//  - No middlebox compatibility: legacy_session_id is empty, no change_cipher_spec (8.4); no
//    record_size_limit. A TLS KeyUpdate message is an error (6): QUIC updates keys itself.
//  - 0-RTT (4.6), off unless rkttls_quic_set_early_data(t, 1) before the handshake. Server: tickets it
//    issues allow 0-RTT (max_early_data_size 0xffffffff); it accepts 0-RTT for a ticket that allows it,
//    issued under the same early-data context (rkttls_quic_set_early_data_context: what 0-RTT depends
//    on, such as the transport parameters and application settings) and cipher suite, whose age the
//    client reports within a window of the server's count, and whose 0-RTT was not accepted within twice
//    that window before (rkttls_ctx_set_early_data_replay): a replayed ClientHello never gets 0-RTT; a new
//    ClientHello with the same ticket gets it again after that time. Client: with a ticket that allows it, the first ClientHello offers
//    0-RTT; EARLY_DATA hands back the session data stored with that ticket (rkttls_quic_set_session_data
//    on the connection that received it: the server's transport parameters, which 0-RTT must respect,
//    RFC 9000 7.4.1), then SET_WRITE_SECRET at level 1. The outcome arrives as EARLY_DATA_ACCEPTED or
//    EARLY_DATA_REJECTED (after a HelloRetryRequest, always rejected); after a rejection the caller
//    sends that data again at the Application level. No EndOfEarlyData in QUIC.
//  - No alerts are sent. After RKTTLS_ERROR, rkttls_alert_sent() is the alert to report as a QUIC
//    CONNECTION_CLOSE with error code 0x0100 + alert (4.8); rkttls_error_code/string as usual.
//  - Session tickets (NewSessionTicket at the application level) resume later QUIC connections of
//    the same context; tickets from QUIC and from TLS over TCP are not used for each other.
//  - rkttls_handshake/read/write/shutdown/input/output fail with RKTTLS_E_STATE on a QUIC connection.
enum { RKTTLS_LEVEL_INITIAL = 0, RKTTLS_LEVEL_EARLY = 1, RKTTLS_LEVEL_HANDSHAKE = 2, RKTTLS_LEVEL_APPLICATION = 3 };   // QUIC encryption levels
enum { RKTTLS_QEV_NONE = 0,
       RKTTLS_QEV_SET_READ_SECRET,       // level, suite, data = secret (32 or 48 bytes): decrypt packets of that level from now on
       RKTTLS_QEV_SET_WRITE_SECRET,      // level, suite, data = secret: encrypt packets of that level from now on
       RKTTLS_QEV_WRITE_DATA,            // level, data = handshake bytes to send in CRYPTO frames of that level
       RKTTLS_QEV_PEER_TRANSPORT_PARAMS, // data = the peer's quic_transport_parameters extension body
       RKTTLS_QEV_HANDSHAKE_DONE,        // the handshake completed (client: after its Finished; server: after the client's)
       RKTTLS_QEV_EARLY_DATA,            // client offers 0-RTT: data = the session data kept with the ticket, suite = the ticket's suite
       RKTTLS_QEV_EARLY_DATA_ACCEPTED,   // 0-RTT accepted (server: after SET_READ_SECRET at level 1)
       RKTTLS_QEV_EARLY_DATA_REJECTED }; // 0-RTT offered and not accepted
typedef struct { int kind, level, suite; const uint8_t *data; size_t len; } rkttls_quic_event;   // suite: 0x1301..0x1303
rkttls *rkttls_new_quic(rkttls_ctx *ctx, const char *server_name);              // NULL if out of memory or the context has no ALPN
int     rkttls_quic_set_transport_params(rkttls *t, const uint8_t *p, size_t n); // OK | ERROR (n > 4096, already sent, out of memory)
int     rkttls_quic_start(rkttls *t);                                            // client: queue the ClientHello; server: no-op. OK | ERROR
int     rkttls_quic_input(rkttls *t, int level, const uint8_t *data, size_t n);  // CRYPTO frame data of `level`, in order; runs the handshake. OK | ERROR
int     rkttls_quic_next_event(rkttls *t, rkttls_quic_event *ev);                // 1 = *ev filled, 0 = queue empty; ev->data valid until the next call or rkttls_free
int     rkttls_quic_set_early_data(rkttls *t, int enable);                       // before the handshake (client: before start). OK | ERROR
int     rkttls_quic_set_session_data(rkttls *t, const uint8_t *p, size_t n);     // client: kept with tickets this connection receives (n <= 1024). OK | ERROR
int     rkttls_quic_set_early_data_context(rkttls *t, const uint8_t *p, size_t n); // server: 0-RTT needs the same context as the ticket. OK | ERROR

// ---- UDP for QUIC (src/rkttls_udp.c; used by collects/net/quic): datagram sockets with ECN marks and
// the don't-fragment bit, which Racket's udp ports cannot set (RFC 9000 13.4, 14). family: 4 or 6;
// ip: 4 or 16 bytes. Sockets are non-blocking and close-on-exec; IPv6 sockets are IPv6-only; IPv4
// sockets set DF (Linux IP_PMTUDISC_PROBE, macOS IP_DONTFRAG), IPv6 ones IPV6_DONTFRAG. Errors are
// -errno; RKTTLS_UDP_AGAIN when a call would block. No call blocks except rkttls_udp_resolve.
#define RKTTLS_UDP_AGAIN (-100000)
int         rkttls_udp_open(int family, const uint8_t *ip, int port);              // bound socket, or error
int         rkttls_udp_local(int fd, uint8_t *ip, int *port);                       // family of the bound address, or error
int         rkttls_udp_set_ecn(int fd, int family, int ecn);                        // ECN codepoint of what is sent from now on: 0 not ECT, 1 ECT(1), 2 ECT(0), 3 CE
long        rkttls_udp_send(int fd, int family, const uint8_t *ip, int port, const uint8_t *data, size_t n);   // bytes sent, or error
long        rkttls_udp_recv(int fd, uint8_t *data, size_t cap, uint8_t *ip, int *family, int *port, int *ecn); // bytes, or error (-EMSGSIZE: longer than cap, dropped); ip: 16 bytes of room
int         rkttls_udp_close(int fd);
int         rkttls_udp_resolve(const char *host, int port, int family, uint8_t *ip, int *out_family); // getaddrinfo (blocks); family 0: either. 0, or an EAI_ code
const char *rkttls_udp_strerror(long code);
const char *rkttls_udp_resolve_strerror(int code);

// ---- errors (INTERFACE-REQUIREMENTS R5): what failed, after a call returned RKTTLS_ERROR. Per connection;
// the first cause is kept (a following internal_error alert does not replace "out of memory").
enum {
    RKTTLS_E_NONE = 0,
    RKTTLS_E_IO,             // send/recv failed, or the transport ended inside a record or during the handshake
    RKTTLS_E_PEER_ALERT,     // the peer sent a fatal alert (or close_notify during the handshake): rkttls_alert_received()
    RKTTLS_E_PROTOCOL,       // the peer broke the protocol; we sent the alert in rkttls_alert_sent()
    RKTTLS_E_HANDSHAKE,      // no acceptable version, cipher suite, group, signature scheme or key share
    RKTTLS_E_ALPN,           // no ALPN protocol in common, or the server chose one we did not offer
    RKTTLS_E_CERT_UNTRUSTED, // no path from the peer's certificate to a trust anchor
    RKTTLS_E_CERT_EXPIRED,   // the leaf certificate, or the trust anchor that ends the path, is outside its validity period
    RKTTLS_E_CERT_HOSTNAME,  // the leaf certificate does not match the server name, or verification is on and no server name was given
    RKTTLS_E_CERT_USAGE,     // key usage, extended key usage, basic constraints, path length or name constraints
    RKTTLS_E_CERT_BAD,       // unparsable certificate, empty or oversized list, invalid CertificateVerify signature
    RKTTLS_E_STATE,          // API misuse such as rkttls_write before the handshake completed; the connection stays usable
    RKTTLS_E_RANDOM,         // the random generator could not be seeded
    RKTTLS_E_NOMEM,          // a memory allocation failed
    RKTTLS_E_INTERNAL        // any other local failure
};
#define RKTTLS_E_IS_CERT(c) ((c) >= RKTTLS_E_CERT_UNTRUSTED && (c) <= RKTTLS_E_CERT_BAD)
int rkttls_error_code(const rkttls *t);        // RKTTLS_E_*; meaningful after RKTTLS_ERROR
int rkttls_alert_sent(const rkttls *t);        // description of the fatal alert we sent, -1 if none
int rkttls_alert_received(const rkttls *t);    // description of the last alert received (0 = close_notify), -1 if none
int rkttls_peer_close_notify(const rkttls *t); // 1 once the peer's close_notify has been received

int rkttls_selftest(void);                             // 1 ok: rktcrypto tls13 KATs + unit checks
void rkttls_counters(uint64_t out[6]);                 // sends, send_eagain, recvs, recv_eagain, recv_bytes, send_bytes (process-wide, thread-safe)
#ifdef __cplusplus
}
#endif
