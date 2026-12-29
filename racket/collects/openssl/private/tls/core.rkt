#lang racket/base

;; The machine value and what every role module shares: the configuration,
;; the inputs a caller gives, the events the machine returns, sessions, and
;; the helpers that send records, change keys, move between states and
;; close the connection.
;;
;; A machine is immutable. Role modules (client13.rkt, ...) express each
;; protocol state as a handler procedure stored in the machine; a transition
;; returns a new machine with the next handler. Bytes to send and events
;; accumulate in the machine during one step and are drained by `tls-step`
;; (machine.rkt).

(require "codec.rkt"
         "record.rkt"
         "keysched.rkt"
         "crypto.rkt"
         "../rktcrypto-ffi.rkt")

(provide (all-defined-out))

;; =====================================================================
;; Configuration
;; =====================================================================
(struct tls-config
  (versions         ; '(tls13 tls12), '(tls13) or '(tls12), in preference order
   suites13         ; TLS 1.3 cipher suite ids, offer / preference order
   suites12         ; TLS 1.2 cipher suite ids, offer / preference order
   groups           ; named groups for key exchange, preference order; the first gets a key share
   sig-schemes      ; signature schemes we accept and offer
   alpn             ; protocols (bytes), preference order
   alpn-required?   ; server: fail the handshake when the client offers ALPN and nothing matches
   server-name      ; client: the host name for SNI and session lookup, or #f
   identity         ; (cons cert-ders private-key) or #f: our certificate chain and key
   sni-select       ; server: (string -> identity-or-#f) or #f
   session          ; client: a tls-session13 to offer for resumption, or #f
   ticket12         ; client: a TLS 1.2 session ticket to offer, or #f
   ticket-key       ; server: 32 bytes protecting self-contained tickets, or #f (no tickets)
   ocsp-request?    ; client: ask for a stapled OCSP response
   ocsp-staple      ; server: the OCSP response DER to staple, or #f
   client-cert      ; server: #f, 'request or 'require
   client-ca-names  ; server: DER names for certificate_authorities
   client-auth-limit ; client: how many requests for its certificate on the open connection it signs for (+inf.0: any number)
   handshake-limit  ; the longest handshake message accepted, in bytes after its header (+inf.0: any length)
   keylog?          ; produce tls-keylog events
   random-bytes     ; n -> bytes
   now              ; -> inexact milliseconds
   sign             ; key scheme content -> signature
   dh-generate)     ; prime -> (values private public)
  #:transparent)

;; how many CertificateRequests on the open connection a client signs for by
;; default: far more than any known use (a server asks once, when a request
;; needs the client's identity), and few enough that a server cannot keep the
;; client signing
(define default-client-auth-limit 100)
(define default-handshake-limit HANDSHAKE-MAX-LENGTH)

(define (make-tls-config #:versions [versions '(tls13 tls12)]
                         #:suites13 [suites13 SUITES13]
                         #:suites12 [suites12 SUITES12]
                         #:groups [groups ECDHE-GROUPS]
                         #:sig-schemes [sig-schemes SIG-SCHEMES]
                         #:alpn [alpn '()]
                         #:alpn-required? [alpn-required? #f]
                         #:server-name [server-name #f]
                         #:identity [identity #f]
                         #:sni-select [sni-select #f]
                         #:session [session #f]
                         #:ticket12 [ticket12 #f]
                         #:ticket-key [ticket-key #f]
                         #:ocsp-request? [ocsp-request? #f]
                         #:ocsp-staple [ocsp-staple #f]
                         #:client-cert [client-cert #f]
                         #:client-ca-names [client-ca-names '()]
                         #:client-auth-limit [client-auth-limit default-client-auth-limit]
                         #:handshake-limit [handshake-limit default-handshake-limit]
                         #:keylog? [keylog? #f]
                         #:random-bytes [rnd random-bytes]
                         #:now [now current-inexact-milliseconds]
                         #:sign [sgn sign]
                         #:dh-generate [dhg dh-generate])
  (tls-config versions suites13 suites12 groups sig-schemes alpn alpn-required? server-name identity
              sni-select session ticket12 ticket-key ocsp-request? ocsp-staple client-cert client-ca-names
              client-auth-limit handshake-limit keylog? rnd now sgn dhg))

;; =====================================================================
;; Sessions, inputs, decisions, events
;; =====================================================================
;; a resumable TLS 1.3 session, as handed out in a tls-session-ticket event
;; and given back in a configuration
(struct tls-session13 (suite psk ticket issued-ms age-add lifetime alpn server-name peer-certs)
  #:transparent)
;; a resumable TLS 1.2 session (RFC 5077): the opaque ticket plus what both
;; sides need to resume -- the master secret, the suite and the extended-
;; master-secret flag -- and the originally authenticated chain. The server's
;; ticket is self-contained (ticket.rkt), so it recovers the same values.
(struct tls-session12 (ticket master suite ems? alpn server-name peer-certs) #:transparent)
;; a client offers a session only when its ticket leaves room for the rest
;; of the ClientHello (SESSION-TICKET-MAX, codec.rkt); a session with a
;; larger ticket is treated as no session
(define (session-offerable? s)
  (<= (bytes-length (if (tls-session13? s) (tls-session13-ticket s) (tls-session12-ticket s)))
      SESSION-TICKET-MAX))

(struct tls-input-bytes (bytes) #:transparent)
(struct tls-input-decide (decision) #:transparent)
(struct tls-input-send (bytes) #:transparent)
(struct tls-input-close () #:transparent)
(struct tls-input-key-update (request-peer?) #:transparent)
(struct tls-input-request-client-auth (require?) #:transparent)
;; the driver gives the connection up for a reason of its own: a fatal
;; alert goes out and the machine closes. Not one of the inputs of the
;; public face (openssl/tls-machine), so not a tls-input? either.
(struct tls-input-abort (alert message) #:transparent)
(define (tls-input? v)
  (or (tls-input-bytes? v) (tls-input-decide? v) (tls-input-send? v) (tls-input-close? v)
      (tls-input-key-update? v) (tls-input-request-client-auth? v)))

(struct tls-accept (verified?) #:transparent)
(struct tls-reject (alert message) #:transparent)

(struct tls-event () #:transparent)
(struct tls-need-input tls-event () #:transparent)
;; the peer's chain has arrived and it has proved possession of the key;
;; the machine waits for a tls-input-decide. `when` is 'handshake,
;; 'post-handshake or 'renegotiation; on resumption the chain is the one
;; stored in the session.
(struct tls-peer-identity tls-event (role version peer-certs resumed? server-name ocsp-staple when)
  #:transparent)
;; channel-binding material: exporter master secret and digest (tls-exporter
;; on TLS 1.3), the server certificate (tls-server-end-point), the first
;; Finished (tls-unique, 1.2), and for a TLS 1.2 connection with the
;; extended master secret its RFC 5705 exporter (tls-exporter on TLS 1.2):
;; (label context-or-#f length) -> bytes, or #f
(struct tls-binding (alg exporter-master server-cert-der tls-unique exporter) #:transparent)
(struct tls-established tls-event (version suite alpn server-name resumed? verified? peer-certs binding)
  #:transparent)
(struct tls-app-data tls-event (bytes) #:transparent)
(struct tls-session-ticket tls-event (session) #:transparent)
(struct tls-key-updated tls-event () #:transparent)
(struct tls-peer-closed tls-event () #:transparent)
;; sent?: we produced the alert (as opposed to receiving it from the peer)
(struct tls-fatal tls-event (alert message sent?) #:transparent)
(struct tls-keylog tls-event (line) #:transparent)
;; a TLS 1.2 server's tls-input-request-client-auth could not renegotiate:
;; reason is 'peer-declined (the client answered the HelloRequest with a
;; no_renegotiation warning) or 'insecure-peer (the client did not negotiate
;; RFC 5746 secure renegotiation); the connection stays open
(struct tls-renegotiation-declined tls-event (reason) #:transparent)

;; =====================================================================
;; The machine
;; =====================================================================
;; phase: 'start (nothing sent yet), 'handshake, 'awaiting-decision, 'open, 'closed
;; state: a symbol naming the current protocol state, for tests and reports
;; on-message: (machine raw-handshake-message) -> machine, for the state
;; on-decision: (machine decision) -> machine
;; on-start: machine -> machine, produces the first flight
;; hs: the role module's handshake data; conn: its open-connection data
;; client-auths: a client's signatures so far for the server's requests on
;; the open connection, over all its renegotiations (count-client-auth)
(struct machine
  (config role version phase state
   reader writer hs-buf transcript
   hs conn pending
   on-message on-decision on-start
   app-queue read-closed? write-closed? ccs-read-cipher client-auths
   outbox events)
  #:transparent)

(define (make-machine config role version reader on-start)
  (machine config role version 'start 'start
           reader plaintext-writer #"" (make-transcript)
           #f #f #f
           #f #f on-start
           '() #f #f #f 0
           '() '()))

;; ---- configuration shortcuts ----
(define (machine-cfg m) (machine-config m))
(define (machine-random m n) ((tls-config-random-bytes (machine-config m)) n))
(define (machine-now m) ((tls-config-now (machine-config m))))

;; ---- accumulation ----
(define (emit m ev) (struct-copy machine m [events (cons ev (machine-events m))]))
(define (emit* m evs) (for/fold ([m m]) ([ev (in-list evs)]) (emit m ev)))
;; `lines` is a thunk: the NSS key log lines are formatted only when a
;; keylog is wanted (formatting them costs more than the key schedule)
(define (emit-keylog m lines)
  (if (tls-config-keylog? (machine-config m))
      (emit* m (map tls-keylog (lines)))
      m))
(define (push-out m bs) (struct-copy machine m [outbox (cons bs (machine-outbox m))]))
;; -> (values machine* out-bytes events)
(define (drain m)
  (values (struct-copy machine m [outbox '()] [events '()])
          (bytes-join (reverse (machine-outbox m)))
          (reverse (machine-events m))))

;; ---- sending ----
;; RFC 8446 §6.1: after our close_notify nothing more goes out (a KeyUpdate
;; answer, a post-handshake flight, a late decision's Finished are dropped)
(define (send-record m type payload)
  (cond
    [(machine-write-closed? m) m]
    [else
     (define-values (recs w) (writer-seal* (machine-writer m) type payload
                                           (tls-config-random-bytes (machine-config m))))
     (for/fold ([m (struct-copy machine m [writer w])]) ([bs (in-list recs)]) (push-out m bs))]))
(define (send-handshake m raw)
  (send-record (struct-copy machine m [transcript (transcript-add (machine-transcript m) raw)])
               CT-HANDSHAKE raw))
(define (send-handshake/no-transcript m raw) (send-record m CT-HANDSHAKE raw))

;; ---- keys ----
(define (set-write-cipher m cipher)
  (struct-copy machine m [writer (writer-with-cipher (machine-writer m) cipher)]))
;; TLS 1.2: install this read cipher when the peer's ChangeCipherSpec arrives
(define (arm-read-cipher m cipher)
  (struct-copy machine m [ccs-read-cipher cipher]))
;; RFC 8446 §5.1: handshake messages must not span a key change
(define (set-read-cipher m cipher)
  (unless (zero? (bytes-length (machine-hs-buf m)))
    (tls-fail ALERT-UNEXPECTED-MESSAGE "handshake message spans a key change"))
  (struct-copy machine m [reader (reader-with-cipher (machine-reader m) cipher)]))

;; ---- transcript ----
(define (add-transcript m raw)
  (struct-copy machine m [transcript (transcript-add (machine-transcript m) raw)]))
(define (transcript-hash-of m) (transcript-hash (machine-transcript m)))

;; ---- state transitions ----
(define (transition m state on-message)
  (struct-copy machine m [phase 'handshake] [state state] [on-message on-message]))
;; stop until the caller decides about `identity` (a tls-peer-identity event)
(define (await-decision m identity on-decision)
  (emit (struct-copy machine m [phase 'awaiting-decision] [state 'awaiting-decision]
                     [pending identity] [on-decision on-decision] [on-message #f])
        identity))
;; the handshake is over: hand the connection to the open-phase handler
(define (become-open m conn on-message established)
  (emit (struct-copy machine m [phase 'open] [state 'open] [conn conn] [hs #f] [pending #f]
                     [on-message on-message] [on-decision #f])
        established))

;; ---- client certificates on the open connection ----
;; A client calls this before it signs in answer to a request the server made
;; on the open connection: a CertificateRequest on TLS 1.3, a renegotiation
;; with one on TLS 1.2. The server can repeat either for as long as the
;; connection lasts, so the number is limited (tls-config's client-auth-limit).
(define (count-client-auth m)
  (define n (add1 (machine-client-auths m)))
  (when (> n (tls-config-client-auth-limit (machine-config m)))
    (tls-fail ALERT-UNEXPECTED-MESSAGE "too many requests for the client's certificate on the open connection"))
  (struct-copy machine m [client-auths n]))

;; ---- closing ----
(define (close-machine m)
  (struct-copy machine m [phase 'closed] [state 'closed] [on-message #f] [on-decision #f]
               [read-closed? #t] [write-closed? #t] [hs #f] [pending #f] [app-queue '()]))
;; our side fails: send the alert (if the write side is still open), report, close
(define (fail-with m alert message)
  (define m1 (if (machine-write-closed? m) m (send-record m CT-ALERT (encode-alert ALERT-LEVEL-FATAL alert))))
  (close-machine (emit m1 (tls-fatal alert message #t))))
;; the peer sent a fatal alert
(define (peer-fatal m alert)
  (close-machine (emit m (tls-fatal alert (format "received ~a" (alert-name alert)) #f))))

;; ---- application data ----
;; `max` bytes per record is the writer's job; this is the open-phase send
(define (send-app-data m bs)
  (if (zero? (bytes-length bs)) m (send-record m CT-APPLICATION-DATA bs)))
(define (flush-app-queue m)
  (define queued (reverse (machine-app-queue m)))
  (for/fold ([m (struct-copy machine m [app-queue '()])]) ([bs (in-list queued)])
    (send-app-data m bs)))
