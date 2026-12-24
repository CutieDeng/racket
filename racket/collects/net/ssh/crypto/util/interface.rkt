#lang racket/base
;; The cryptographic primitives the SSH engine needs, as an interface: a struct of procedures that a
;; component builds (crypto/component/rktcrypto.rkt) and the caller passes explicitly. Byte strings
;; in, fresh byte strings out.
;;
;; hash: 'sha1 | 'sha256 | 'sha384 | 'sha512
;;   ('sha1 only for hashed host names in known_hosts and for Kerberos, never for signatures)
;; exchange: 'mlkem768x25519 | 'sntrup761x25519 | 'x25519 | 'p256 | 'p384 | 'p521 | 'modp2048 | 'modp4096
;; private key: (cons type data), as openssl/private/rktcrypto-x509.rkt loads them:
;;   'ed25519 seed | 'p256 'p384 'p521 scalar | 'rsa PKCS#1 DER |
;;   'mldsa44-ed25519 two seeds of 32 bytes | 'mldsa87-p384 seed and scalar, joined
;; public key: (list 'ed25519 point) | (list 'p256 / 'p384 / 'p521 uncompressed-point) | (list 'rsa e n) |
;;   (list 'mldsa44-ed25519 / 'mldsa87-p384 both public keys, joined)
;; signature scheme: 'ed25519 | 'ecdsa (with the curve's hash) | 'rsa-sha256 | 'rsa-sha512 (PKCS#1 v1.5) |
;;   'mldsa44-ed25519 | 'mldsa87-p384 (both signatures, joined; valid when both are);
;;   an ECDSA signature is r || s, each as long as the curve's field

(provide (struct-out ssh-crypto))

(struct ssh-crypto
  (random-bytes     ; n -> bytes
   digest           ; hash bytes -> bytes
   hmac             ; hash key bytes -> bytes
   umac             ; bits (64 or 128) key nonce bytes -> tag of bits/8 bytes
   equal?           ; bytes bytes -> boolean, in constant time for equal lengths
   ;; packet protection
   gcm-seal         ; key nonce aad bytes start end -> ciphertext and 16-byte tag
   gcm-open         ; key nonce aad bytes start end (ciphertext and tag) -> plaintext or #f
   ctr-xor          ; key counter-block bytes start end -> bytes
   chachapoly-seal  ; key64 seq packet -> encrypted packet (length included) and tag
   chachapoly-length ; key64 seq bytes start -> the 4 length bytes, decrypted
   chachapoly-open  ; key64 seq bytes start end (encrypted length, body, tag) -> body or #f
   ;; key exchange. generate and respond return public values as sent; a shared secret is #f when the
   ;; peer's value is invalid
   kex-generate     ; exchange -> (values private public)
   kex-shared       ; exchange private peer-public -> secret or #f
   kex-respond      ; exchange peer-public -> (values public secret), or (values #f #f): the server's side
   dh-group         ; bits -> (values prime generator) of a finite-field group it has, or (values #f #f)
   ;; signatures
   public-key       ; private-key -> public key
   sign             ; scheme private-key bytes -> signature
   verify           ; scheme public-key bytes signature -> boolean
   key-problem      ; public-key -> #f, or a string that says why signatures by such a key cannot be made or checked
   bcrypt-pbkdf     ; password salt rounds length -> bytes
   ;; AES in CBC mode without padding, for security keys' PINs and Kerberos, never for SSH packets
   cbc-encrypt      ; key iv bytes -> bytes; whole blocks of 16
   cbc-decrypt))    ; key iv bytes -> bytes
