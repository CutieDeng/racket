#lang racket/base
;; quic-crypto (crypto/util/interface.rkt) on rktcrypto, the in-tree C cryptography library, through
;; the FFI bindings in openssl/private/rktcrypto-ffi.rkt.

(require openssl/private/rktcrypto-ffi
         "../util/interface.rkt")

(provide make-rktcrypto-quic-crypto)

(define (hash-id who h)
  (case h
    [(sha256) SHA256]
    [(sha384) SHA384]
    [else (raise-argument-error who "(or/c 'sha256 'sha384)" h)]))

(define (aead-id who a)
  (case a
    [(aes-128-gcm) AEAD-AES128-GCM]
    [(aes-256-gcm) AEAD-AES256-GCM]
    [(chacha20-poly1305) AEAD-CHACHA20-POLY1305]
    [else (raise-argument-error who "(or/c 'aes-128-gcm 'aes-256-gcm 'chacha20-poly1305)" a)]))

(define (make-rktcrypto-quic-crypto)
  (unless rktcrypto-available?
    (raise (exn:fail:unsupported "make-rktcrypto-quic-crypto: librktcrypto is not available in this Racket"
                                 (current-continuation-marks))))
  (quic-crypto
   (lambda (h salt ikm) (tls13-extract (hash-id 'hkdf-extract h) salt ikm))
   (lambda (h secret label context len) (expand-label (hash-id 'expand-label h) secret label context len))
   (lambda (a key nonce aad pt)
     (or (aead-seal (aead-id 'aead-seal a) key nonce aad pt)
         (raise-arguments-error 'aead-seal "rejected (key or nonce length)" "aead" a)))
   (lambda (a key nonce aad ct) (aead-open (aead-id 'aead-open a) key nonce aad ct))
   (lambda (a hp sample)
     (or (quic-hp-mask (aead-id 'hp-mask a) hp sample)
         (raise-arguments-error 'hp-mask "rejected (key or sample length)" "aead" a)))
   random-bytes))
