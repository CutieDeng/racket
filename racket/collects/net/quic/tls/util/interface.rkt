#lang racket/base
;; The TLS 1.3 handshake as QUIC uses it (RFC 9001 §4), as an interface: structs of procedures that a
;; component builds (tls/component/rkttls.rkt) and the caller passes explicitly. The TLS side does no
;; I/O and holds no timers: handshake bytes go in per encryption level, and everything TLS has for
;; QUIC comes out as events, taken one at a time.
;;
;; level: 'initial | '0rtt | 'handshake | '1rtt
;; Failures raise exn:fail:quic (wire/util/error.rkt) with the code to send in CONNECTION_CLOSE:
;; CRYPTO_ERROR + the TLS alert (RFC 9001 §4.8), or INTERNAL_ERROR.

(provide (struct-out quic-tls)
         (struct-out tls-session)
         (struct-out tls-event)
         (struct-out tls-info))

;; One TLS configuration (certificates, trust anchors, ALPN, session tickets) for many connections.
;; role: 'client | 'server
;; new-session: (#:server-name string-or-#f      client: SNI, certificate name check, ticket cache key
;;               #:transport-params bytes         this endpoint's, encoded (wire/util/transport-params.rkt)
;;               #:early-data? boolean            0-RTT: client offers it with a ticket that allows it;
;;                                                server accepts it
;;               #:early-data-context bytes-or-#f server: 0-RTT is accepted only for tickets issued under
;;                                                the same context (what 0-RTT depends on)
;;              ) -> tls-session
(struct quic-tls (role new-session))

;; start:            -> void. Client: queues the ClientHello. Server: nothing.
;; input:            level bytes -> void. CRYPTO frame data of that level, in order of offset.
;; next-event:       -> tls-event or #f when there is none
;; set-session-data: bytes -> void. Client: stored with the tickets this connection receives and given
;;                   back in the 'early-data event when one of them is used (the server's transport
;;                   parameters that 0-RTT must respect, RFC 9000 §7.4.1); at most 1024 bytes.
;; info:             -> tls-info
;; close:            -> void. Releases the session; later calls raise. Idempotent.
(struct tls-session (start input next-event set-session-data info close))

;; kind:
;;   'read-secret / 'write-secret  level, suite (0x1301..0x1303), data = the traffic secret
;;   'write-data                   level, data = handshake bytes to send in CRYPTO frames of that level
;;   'peer-transport-params        data = the peer's encoded transport parameters
;;   'handshake-done               the handshake completed (client: Finished sent; server: received)
;;   'early-data                   client offers 0-RTT: suite = the ticket's, data = its session data
;;   'early-data-accepted / 'early-data-rejected
;; level, suite, data: #f when the kind has none
(struct tls-event (kind level suite data) #:transparent)

;; alpn: the agreed protocol (string); suite: 0x1301..0x1303 or #f; group: key exchange group name;
;; resumed?: the handshake used a session ticket
(struct tls-info (alpn suite group resumed?) #:transparent)
