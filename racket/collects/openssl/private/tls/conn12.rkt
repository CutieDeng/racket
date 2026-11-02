#lang racket/base

;; Shared pieces of a TLS 1.2 connection for the client and server machines:
;; building the record ciphers from a key block, the open phase, and the
;; channel-binding material. The open phase declines renegotiation with a
;; no_renegotiation warning (RFC 5746 §4); in-connection renegotiation is
;; the port driver's job (design §12 Q3).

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

;; conn12 is the open-phase data; renegotiation would use master/suite, kept
;; for when the driver drives it
(struct conn12 (suite master alpn server-name peer-certs) #:transparent)

(define (conn12-establish m suite master alpn server-name peer-certs verified? first-finished #:resumed? [resumed? #f])
  (define role (machine-role m))
  (define binding (tls-binding (suite12-prf suite) #f (server-end-point-der role (machine-config m) peer-certs) first-finished))
  (flush-app-queue
   (become-open m (conn12 suite master alpn server-name peer-certs) conn12-on-message
                (tls-established 'tls12 (suite12-id suite) alpn server-name resumed? verified? peer-certs binding))))

;; a received handshake message in the open phase: a HelloRequest (server ->
;; client) or a ClientHello (client -> server) is a renegotiation attempt,
;; declined here with a warning; anything else is unexpected
(define (conn12-on-message m raw)
  (define type (handshake-type raw))
  (cond
    [(or (= type HS-HELLO-REQUEST) (= type HS-CLIENT-HELLO))
     (send-record m CT-ALERT (encode-alert ALERT-LEVEL-WARNING ALERT-NO-RENEGOTIATION))]
    [else (tls-fail ALERT-UNEXPECTED-MESSAGE (format "unexpected handshake message ~a on an open TLS 1.2 connection" type))]))
