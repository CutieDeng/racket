#lang racket/base
;; The cryptographic primitives the QUIC engine needs, as an interface: a struct of procedures that a
;; component builds (crypto/component/rktcrypto.rkt) and the caller passes explicitly.
;;
;; hash: 'sha256 | 'sha384
;; aead: 'aes-128-gcm | 'aes-256-gcm | 'chacha20-poly1305
;; All arguments and results are byte strings; results are fresh.

(provide (struct-out quic-crypto))

(struct quic-crypto
  (hkdf-extract   ; hash salt ikm -> PRK (RFC 5869 2.2)
   expand-label   ; hash secret label context length -> bytes: HKDF-Expand-Label (RFC 8446 7.1);
                  ;   label without the "tls13 " prefix
   aead-seal      ; aead key nonce aad plaintext -> ciphertext followed by the 16-byte tag
   aead-open      ; aead key nonce aad ciphertext+tag -> plaintext, or #f when authentication fails
   hp-mask        ; aead hp-key sample -> the 5-byte header protection mask (RFC 9001 5.4); sample: 16 bytes
   random-bytes)) ; n -> n bytes from a cryptographically secure generator
