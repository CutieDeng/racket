#lang racket/base
;; Something that signs with one key: a key file, an agent, a security key. Signing may block (a
;; security key waits for a touch), so the protocol engine never calls it; whoever runs the engine does,
;; outside the thread that serves the connection.

(require "public.rkt"
         "../../crypto/util/interface.rkt")

(provide (struct-out ssh-signer)
         (struct-out ssh-private)
         private->signer
         check-key-usable)

;; public: ssh-public, a certificate or a plain key; sign: algorithm-name bytes -> signature blob, or an
;; exception; comment: a string to show
(struct ssh-signer (public sign comment))

;; A private key read from a file. key: for ssh-crypto-sign, or #f for a security key, whose private half
;; is in the device; then sk: (list flags key-handle). public: ssh-public
(struct ssh-private (public key sk comment))

;; certificate: an ssh-public with a certificate for this key, or #f. An exception for a key that the library cannot use
(define (private->signer crypto p #:certificate [cert #f])
  (unless (ssh-private-key p) (raise-arguments-error 'private->signer "the private key is in a security key device" "comment" (ssh-private-comment p)))
  (when (and cert (not (equal? (ssh-public-key cert) (ssh-public-key (ssh-private-public p)))))
    (raise-arguments-error 'private->signer "the certificate is for another key" "comment" (ssh-private-comment p)))
  (check-key-usable 'private->signer crypto (ssh-private-public p) (ssh-private-comment p))
  (ssh-signer (or cert (ssh-private-public p))
              (lambda (algorithm data) (make-signature crypto (ssh-private-key p) algorithm data))
              (ssh-private-comment p)))
(define (check-key-usable who crypto public comment)
  (define problem (key-problem crypto public))
  (when problem (raise-arguments-error who problem "key" comment)))
