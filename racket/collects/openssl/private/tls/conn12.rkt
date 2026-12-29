#lang racket/base

;; Shared pieces of a TLS 1.2 connection for the client and server machines:
;; building the record ciphers from a key block, the open phase, the
;; channel-binding material, and re-entering the handshake for a secure
;; renegotiation (RFC 5746). A renegotiation runs a complete handshake over
;; the open connection: its records are protected by the current ciphers
;; until the new ChangeCipherSpec, its transcript starts afresh, and the
;; hello messages carry the previous Finished verify_data in
;; renegotiation_info. The open connection's data stays in the machine's
;; `conn` field while the handshake runs; machine.rkt reads that as the sign
;; that application data may still arrive. A client answers a HelloRequest
;; (client12.rkt); a server renegotiates on tls-input-request-client-auth
;; (server12.rkt); a renegotiation the peer initiates is declined with a
;; no_renegotiation warning, as the old engine did.

(require "codec.rkt"
         "record.rkt"
         "keysched.rkt"
         "core.rkt"
         "../rktcrypto-ffi.rkt")

(provide (all-defined-out))

;; the record cipher for one side ('client or 'server) of a 1.2 suite
(define (make-cipher12 suite keys side etm?)
  (define key (if (eq? side 'client) (keys12-client-key keys) (keys12-server-key keys)))
  (cond
    [(suite12-cbc? suite)
     (cipher12-cbc key (if (eq? side 'client) (keys12-client-mac keys) (keys12-server-mac keys)) (suite12-mac suite) etm?)]
    [else
     (cipher12-aead (suite12-cipher suite) key (if (eq? side 'client) (keys12-client-iv keys) (keys12-server-iv keys)))]))

;; the server certificate for tls-server-end-point binding
(define (server-end-point-der role config peer-certs)
  (define certs (if (eq? role 'client) peer-certs (let ([id (tls-config-identity config)]) (and id (car id)))))
  (and (pair? certs) (car certs)))

;; The open-phase data. cvd / svd: the client and server Finished
;; verify_data of the latest handshake (renegotiation_info, RFC 5746 §3.5
;; and §3.7); ems?: the extended master secret is in use (a renegotiation
;; must keep it: RFC 7627 §5.3 only rules resumption, but notes that
;; renegotiation is insecure without the extension, so this implementation
;; refuses to drop it); secure-reneg?: the peer negotiated RFC 5746;
;; renegotiate: (machine -> machine) answering a HelloRequest (the client),
;; or #f
(struct conn12 (suite master alpn server-name peer-certs ems? secure-reneg? cvd svd renegotiate) #:transparent)

(define (conn12-establish m suite master alpn server-name peer-certs verified? first-finished
                          #:cvd cvd #:svd svd #:ems? ems? #:secure-reneg? secure-reneg?
                          #:client-random client-random #:server-random server-random
                          #:renegotiate [renegotiate #f] #:resumed? [resumed? #f])
  (define role (machine-role m))
  ;; RFC 9266 §4.2: exported keying material binds the channel only when the
  ;; master secret covers the handshake, i.e. with the extended master secret
  (define exporter
    (and ems?
         (let ([alg (suite12-prf suite)])
           (lambda (label context length)
             (exporter12 alg master client-random server-random label context length)))))
  (define binding (tls-binding (suite12-prf suite) #f (server-end-point-der role (machine-config m) peer-certs) first-finished exporter))
  (flush-app-queue
   (become-open m (conn12 suite master alpn server-name peer-certs ems? secure-reneg? cvd svd renegotiate) conn12-on-message
                (tls-established 'tls12 (suite12-id suite) alpn server-name resumed? verified? peer-certs binding))))

;; a renegotiation is in progress: the handshake runs with an open
;; connection's data still in place
(define (conn12-renegotiating? m)
  (and (conn12? (machine-conn m)) (not (eq? (machine-phase m) 'open))))

;; re-enter the handshake: a fresh transcript, the record ciphers kept
(define (conn12-reenter m)
  (struct-copy machine m [transcript (make-transcript #f)] [hs #f]))

;; decline a renegotiation the peer asks for (RFC 5746 §4.2)
(define (conn12-decline m)
  (send-record m CT-ALERT (encode-alert ALERT-LEVEL-WARNING ALERT-NO-RENEGOTIATION)))

;; a received handshake message in the open phase: a HelloRequest to a
;; client starts the renegotiation when both sides negotiated RFC 5746 and
;; is declined otherwise; a ClientHello to a server (a client-initiated
;; renegotiation) is declined; anything else is unexpected
(define (conn12-on-message m raw)
  (define type (handshake-type raw))
  (define c (machine-conn m))
  (cond
    [(and (eq? (machine-role m) 'client) (= type HS-HELLO-REQUEST))
     (check-empty-body (handshake-body raw) "HelloRequest")
     (cond
       [(machine-write-closed? m) m]             ; nothing can be sent any more: ignore it
       [(and (conn12-secure-reneg? c) (conn12-renegotiate c)) ((conn12-renegotiate c) m)]
       [else (conn12-decline m)])]
    [(and (eq? (machine-role m) 'server) (= type HS-CLIENT-HELLO)) (conn12-decline m)]
    [else (tls-fail ALERT-UNEXPECTED-MESSAGE (format "unexpected handshake message ~a on an open TLS 1.2 connection" type))]))
