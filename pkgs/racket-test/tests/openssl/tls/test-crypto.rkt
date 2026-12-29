#lang racket/base

;; Unit tests for openssl/private/tls/crypto: X25519 against RFC 7748 and
;; RFC 8448, ECDHE agreement on every curve with peer validation, the
;; finite-field DH group whitelist and agreement, signature scheme choice,
;; and signing / verification with each key type the engine supports.

(require rackunit
         racket/file
         racket/runtime-path
         openssl/private/tls/crypto
         openssl/private/tls/codec
         openssl/private/rktcrypto-ffi
         openssl/private/rktcrypto-x509)

(define-runtime-path fixtures "..")
(define (fixture name) (file->bytes (build-path fixtures name)))
(define (hex->bytes s)
  (define clean (regexp-replace* #rx"[^0-9a-fA-F]" s ""))
  (apply bytes (for/list ([i (in-range 0 (string-length clean) 2)])
                 (string->number (substring clean i (+ i 2)) 16))))
(define-syntax-rule (failure-of expr)
  (with-handlers ([tls-failure? tls-failure-alert]) expr 'no-failure))
(define (fixed-random bs) (lambda (n) (unless (= n (bytes-length bs)) (error 'fixed-random "~a" n)) (bytes-copy bs)))

;; ---- X25519 (RFC 7748 §6.1) ----
(define alice-priv (hex->bytes "77076d0a7318a57d3c16c17251b26645df4c2f87ebc0992ab177fba51db92c2a"))
(define alice-pub (hex->bytes "8520f0098930a754748b7ddcb43ef75a0dbf3a0d26381af4eba4a98eaa9b4e6a"))
(define bob-priv (hex->bytes "5dab087e624a8a4b79e17f8b83800ee66f3bb1292618b6fd1c2f8b27ff88e0eb"))
(define bob-pub (hex->bytes "de9edb7d7b7dc1b4d35b61c2ece435373f8343c85b78674dadfc7e146f882b4f"))
(define shared (hex->bytes "4a5d9d5ba4ce2de1728e3bf480350f25e07e21c947d19e3376f09b3c1e161742"))
(let-values ([(priv pub) (ecdhe-generate GROUP-X25519 (fixed-random alice-priv))])
  (check-equal? priv alice-priv)
  (check-equal? pub alice-pub))
(check-equal? (ecdhe-shared GROUP-X25519 alice-priv bob-pub) shared)
(check-equal? (ecdhe-shared GROUP-X25519 bob-priv alice-pub) shared)
;; RFC 8448 §3 client share
(let-values ([(priv pub) (ecdhe-generate GROUP-X25519
                                         (fixed-random (hex->bytes "49af42ba7f7994852d713ef2784bcbcaa7911de26adc5642cb634540e7ea5005")))])
  (check-equal? pub (hex->bytes "99381de560e4bd43d23d8e435a7dbafeb3c06e51c13cae4d5413691e529aaf2c"))
  (check-equal? (ecdhe-shared GROUP-X25519 priv (hex->bytes "c9828876112095fe66762bdbf7c672e156d6cc253b833df1dd69b1b04e751f0f"))
                (hex->bytes "8bd4054fb55b9d63fdfbacf9f04b9f0d35e6d63f537563efd46272900f89492d")))
(check-equal? (failure-of (ecdhe-shared GROUP-X25519 alice-priv (make-bytes 31 1))) ALERT-ILLEGAL-PARAMETER)
(check-equal? (failure-of (ecdhe-shared GROUP-X25519 alice-priv (make-bytes 32 0))) ALERT-ILLEGAL-PARAMETER)  ; low-order point

;; ---- NIST curves: agreement and peer validation ----
(for ([g (list GROUP-P256 GROUP-P384 GROUP-P521)]
      [plen '(65 97 133)])
  (define-values (a-priv a-pub) (ecdhe-generate g random-bytes))
  (define-values (b-priv b-pub) (ecdhe-generate g random-bytes))
  (check-equal? (bytes-length a-pub) plen)
  (check-equal? (bytes-ref a-pub 0) 4)
  (check-equal? (ecdhe-shared g a-priv b-pub) (ecdhe-shared g b-priv a-pub))
  (check-equal? (failure-of (check-peer-public g a-pub)) 'no-failure)
  (check-equal? (failure-of (check-peer-public g (subbytes a-pub 1))) ALERT-ILLEGAL-PARAMETER)
  ;; a point off the curve: flip one bit of y
  (let ([bad (bytes-copy a-pub)])
    (bytes-set! bad (sub1 plen) (bitwise-xor 1 (bytes-ref bad (sub1 plen))))
    (check-equal? (failure-of (check-peer-public g bad)) ALERT-ILLEGAL-PARAMETER)
    (check-equal? (failure-of (ecdhe-shared g a-priv bad)) ALERT-ILLEGAL-PARAMETER))
  (let ([bad (bytes-copy a-pub)])
    (bytes-set! bad 0 2)
    (check-equal? (failure-of (check-peer-public g bad)) ALERT-ILLEGAL-PARAMETER)))
(check-equal? (failure-of (check-peer-public #x0100 (make-bytes 256 1))) ALERT-ILLEGAL-PARAMETER)
(check-equal? (failure-of (ecdhe-shared #x0100 #"" (make-bytes 256 1))) ALERT-ILLEGAL-PARAMETER)
(check-true (ecdhe-group? GROUP-P384))
(check-false (ecdhe-group? GROUP-FFDHE2048))
;; P-256 private scalars come from the random source (rejection sampling keeps a valid one)
(let-values ([(priv pub) (ecdhe-generate GROUP-P256 (fixed-random (make-bytes 32 1)))])
  (check-equal? priv (make-bytes 32 1)))
(let-values ([(priv pub) (ecdhe-generate GROUP-P521 (fixed-random (make-bytes 66 1)))])
  (check-equal? (bytes-ref priv 0) 1))

;; ---- finite-field DH ----
(define p2048 (ffdhe-prime 2048))
(check-equal? (bytes-length p2048) 256)
(check-equal? (subbytes p2048 0 24) (hex->bytes "FFFFFFFF FFFFFFFF ADF85458 A2BB4A9A AFDC5620 273D3CF1"))
(check-equal? (subbytes p2048 248) (hex->bytes "FFFFFFFF FFFFFFFF"))
(check-equal? (subbytes (ffdhe-prime 3072) 0 24) (hex->bytes "FFFFFFFF FFFFFFFF ADF85458 A2BB4A9A AFDC5620 273D3CF1"))
(check-equal? (bytes-length (ffdhe-prime 4096)) 512)
(check-equal? (subbytes (dh-prime 'modp 2048) 0 24) (hex->bytes "FFFFFFFF FFFFFFFF C90FDAA2 2168C234 C4C6628B 80DC1CD1"))
(check-equal? (named-group->prime GROUP-FFDHE2048) p2048)
(check-equal? (named-group->prime GROUP-FFDHE4096) (ffdhe-prime 4096))
(check-false (named-group->prime GROUP-X25519))
(check-equal? (dh-group-of p2048 (bytes 2)) p2048)
(check-equal? (dh-group-of (bytes-append (bytes 0) p2048) (bytes 0 2)) p2048)        ; leading zeros stripped
(check-equal? (dh-group-of (dh-prime 'modp 3072) (bytes 2)) (dh-prime 'modp 3072))
(check-false (dh-group-of p2048 (bytes 5)))
(let ([q (bytes-copy p2048)]) (bytes-set! q 100 0) (check-false (dh-group-of q (bytes 2))))
(check-false (dh-group-of (make-bytes 128 255) (bytes 2)))
(check-equal? (dh-privbits p2048) 225)
(check-equal? (dh-privbits (ffdhe-prime 4096)) 325)
;; also for sizes that only others' groups have
(check-equal? (for/list ([bits '(3072 4600 6144 7680 8184 8192)]) (dh-privbits (make-bytes (quotient bits 8) 255))) '(275 375 375 400 400 400))
(let-values ([(a-priv a-pub) (dh-generate p2048)]
             [(b-priv b-pub) (dh-generate p2048)])
  (check-equal? (bytes-length a-pub) 256)
  (check-true (<= (bytes-length a-priv) 64))
  (check-equal? (dh-shared p2048 a-priv b-pub) (dh-shared p2048 b-priv a-pub))
  (check-true (positive? (bytes-length (dh-shared p2048 a-priv b-pub))))
  (check-equal? (failure-of (dh-shared p2048 a-priv (make-bytes 256 0))) ALERT-ILLEGAL-PARAMETER)
  (check-equal? (failure-of (dh-shared p2048 a-priv (bytes-append (make-bytes 255 0) (bytes 1)))) ALERT-ILLEGAL-PARAMETER)
  (check-equal? (failure-of (dh-shared p2048 a-priv p2048)) ALERT-ILLEGAL-PARAMETER))
(check-equal? (strip-leading-zeros (bytes 0 0 1 0)) (bytes 1 0))
(check-equal? (strip-leading-zeros (bytes 0 0)) (bytes 0))

;; ---- signature schemes ----
(define rsa-key (pem->private-key (fixture "server_key.pem")))
(define rsa8192-key (pem->private-key (fixture "server_rsa8192_key.pem")))
(define p256-key (pem->private-key (fixture "server_ec_key.pem")))
(define p384-key (pem->private-key (fixture "server_p384_key.pem")))
(define p521-key (pem->private-key (fixture "server_p521_key.pem")))
(define ed-key (pem->private-key (fixture "server_ed25519_key.pem")))
(check-equal? (key-type rsa-key) 'rsa)
(check-equal? (key-type p256-key) 'p256)
(check-equal? (key-type ed-key) 'ed25519)
(check-equal? (key-sig-schemes rsa-key 'tls13) '(#x0804 #x0805 #x0806))
(check-equal? (choose-sig-scheme rsa-key 'tls13 '(#x0401 #x0804)) #x0804)
(check-equal? (choose-sig-scheme rsa-key 'tls13 '(#x0806 #x0805)) #x0805)
(check-equal? (failure-of (choose-sig-scheme rsa-key 'tls13 '(#x0401))) ALERT-HANDSHAKE-FAILURE)
(check-equal? (choose-sig-scheme rsa-key 'tls12 '(#x0401)) #x0401)
(check-equal? (choose-sig-scheme rsa-key 'tls12 '(#x0401 #x0804)) #x0804)
(check-equal? (choose-sig-scheme rsa-key 'tls12 #f) #x0401)
(check-equal? (choose-sig-scheme rsa-key 'tls13 #f) #x0804)
(check-equal? (choose-sig-scheme p256-key 'tls12 #f) #x0403)
(check-equal? (choose-sig-scheme p256-key 'tls13 '(#x0804 #x0403)) #x0403)
(check-equal? (failure-of (choose-sig-scheme p256-key 'tls13 '(#x0503))) ALERT-HANDSHAKE-FAILURE)
(check-equal? (choose-sig-scheme ed-key 'tls13 '(#x0807)) #x0807)
(check-equal? (scheme-curve #x0503) 'p384)
(check-false (scheme-curve #x0804))

;; ---- signing and verification ----
(define content (make-bytes 130 #x20))
(for ([key (list rsa-key rsa8192-key p256-key p384-key p521-key ed-key)]
      [cert (list "server_crt.pem" "server_rsa8192_crt.pem" "server_ec_crt.pem" "server_p384_crt.pem" "server_p521_crt.pem" "server_ed25519_crt.pem")])
  (define pub (certificate-public-key (car (pem->der-list (fixture cert)))))
  (for ([scheme (in-list (key-sig-schemes key 'tls12))])
    (define sig (sign key scheme content))
    (check-true (signature-valid? scheme pub content sig) (format "~a ~x" cert scheme))
    (check-false (signature-valid? scheme pub (bytes-append content #"x") sig))
    (let ([bad (bytes-copy sig)])
      (bytes-set! bad 5 (bitwise-xor 1 (bytes-ref bad 5)))
      (check-false (signature-valid? scheme pub content bad)))))
;; a scheme that does not fit the key verifies nothing
(let ([rsa-pub (certificate-public-key (car (pem->der-list (fixture "server_crt.pem"))))]
      [ec-pub (certificate-public-key (car (pem->der-list (fixture "server_ec_crt.pem"))))])
  (check-false (signature-valid? #x0403 rsa-pub content (sign p256-key #x0403 content)))
  (check-false (signature-valid? #x0804 ec-pub content (sign rsa-key #x0804 content)))
  (check-false (signature-valid? #x0503 ec-pub content (sign p256-key #x0403 content)))
  (check-false (signature-valid? #x9999 ec-pub content #"sig")))
;; ECDSA DER encoding
(check-equal? (raw->ecdsa-der (bytes-append (make-bytes 31 0) (bytes 1) (bytes-append (bytes #x80) (make-bytes 31 0))) 32)
              (bytes-append (bytes #x30 #x26 #x02 #x01 #x01 #x02 #x21 #x00 #x80) (make-bytes 31 0)))
(check-equal? (sign ed-key #x0807 content) (sign ed-key #x0807 content))     ; Ed25519 is deterministic
