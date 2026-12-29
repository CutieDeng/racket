#lang racket/base

;; Key exchange and signatures for the TLS engine, over rktcrypto: ECDHE
;; key generation and shared-secret derivation with peer public-value
;; validation (RFC 8446 §4.2.8.2, RFC 7748), finite-field DH over the
;; RFC 7919 / RFC 3526 groups only, signature scheme selection, signing and
;; signature verification with a certificate's public key.
;;
;; Randomness: ECDHE key generation draws from the `random` procedure it is
;; given. Finite-field DH key generation and ECDSA / RSA-PSS signing draw
;; randomness inside the C library; the machine reaches them only through
;; procedures in its configuration, whose defaults are `dh-generate` and
;; `sign` below, so a test can substitute recorded values.

(require "../rktcrypto-ffi.rkt"
         "../rktcrypto-x509.rkt"
         "../rktcrypto-verify.rkt"
         "codec.rkt")

(provide (all-defined-out))

;; =====================================================================
;; ECDHE
;; =====================================================================
(define ECDHE-GROUPS (list GROUP-X25519 GROUP-P256 GROUP-P384 GROUP-P521))
(define (ecdhe-group? g) (and (memv g ECDHE-GROUPS) #t))

;; group -> (list p b field-bytes), for point validation; the C routines take
;; fixed-size buffers and do not check curve membership
(define nist-curves
  (hash GROUP-P256 (list (- (+ (- (expt 2 256) (expt 2 224)) (expt 2 192) (expt 2 96)) 1)
                         #x5ac635d8aa3a93e7b3ebbd55769886bc651d06b0cc53b0f63bce3c3e27d2604b 32)
        GROUP-P384 (list (- (+ (- (- (expt 2 384) (expt 2 128)) (expt 2 96)) (expt 2 32)) 1)
                         #xb3312fa7e23ee7e4988e056be3f82d19181d9c6efe8141120314088f5013875ac656398d8a2ed19d2a85c8edd3ec2aef 48)
        GROUP-P521 (list (- (expt 2 521) 1)
                         #x051953eb9618e1c9a1f929a21a0b68540eea2da725b99b315f3b8b489918ef109e156193951ec7e937b1652c0bd3bb1bf073573df883d2c34f1ef451fd46b503f00 66)))
(define (bytes->nat bs) (for/fold ([n 0]) ([b (in-bytes bs)]) (+ (* n 256) b)))

;; the peer's public value must have the group's exact encoding and, on the
;; NIST curves, lie on the curve (public data; exact arithmetic)
(define (check-peer-public group pub)
  (define (bad) (tls-fail ALERT-ILLEGAL-PARAMETER "invalid peer key share"))
  (cond
    [(= group GROUP-X25519) (unless (= (bytes-length pub) 32) (bad))]
    [(hash-ref nist-curves group #f)
     => (lambda (c)
          (define p (car c)) (define b (cadr c)) (define n (caddr c))
          (unless (and (= (bytes-length pub) (+ 1 (* 2 n))) (= (bytes-ref pub 0) 4)) (bad))
          (define x (bytes->nat (subbytes pub 1 (+ 1 n))))
          (define y (bytes->nat (subbytes pub (+ 1 n))))
          (unless (and (< x p) (< y p)
                       (= (modulo (* y y) p) (modulo (+ (* x x x) (* -3 x) b) p)))
            (bad)))]
    [else (bad)]))

;; -> (values private public); `random` : n -> bytes. P-256 and P-521
;; scalars are rejection-sampled into [1, n-1] through the public-key
;; routine's success; P-521 clears the top 7 bits first.
(define (ecdhe-generate group random)
  (case group
    [(#x001d) (let ([priv (random 32)] [pub (make-bytes 32)])
                (rktcrypto_x25519 pub priv (bytes-append (bytes 9) (make-bytes 31 0)))
                (values priv pub))]
    [(#x0017) (let loop ()
                (define priv (random 32))
                (define pub (make-bytes 65))
                (if (eqv? 1 (rktcrypto_p256_pubkey pub priv)) (values priv pub) (loop)))]
    [(#x0018) (let loop ()
                (define priv (random 48))
                (define pub (make-bytes 97))
                (if (eqv? 1 (rktcrypto_p384_pubkey pub priv)) (values priv pub) (loop)))]
    [(#x0019) (let loop ()
                (define priv (random 66))
                (bytes-set! priv 0 (bitwise-and (bytes-ref priv 0) 1))
                (define pub (make-bytes 133))
                (if (eqv? 1 (rktcrypto_p521_pubkey pub priv)) (values priv pub) (loop)))]
    [else (error 'ecdhe-generate "unsupported group ~a" group)]))

;; the shared secret; fails with illegal_parameter on an invalid peer value
(define (ecdhe-shared group priv peer)
  (check-peer-public group peer)
  (define (derive n f name)
    (define out (make-bytes n))
    (unless (eqv? 1 (f out priv peer)) (tls-fail ALERT-ILLEGAL-PARAMETER (format "~a key agreement failed" name)))
    out)
  (case group
    [(#x001d)
     (define out (derive 32 rktcrypto_x25519 "x25519"))
     ;; RFC 8446 §7.4.2: abort on an all-zero shared secret (low-order point)
     (when (zero? (bytes->nat out)) (tls-fail ALERT-ILLEGAL-PARAMETER "invalid peer key share"))
     out]
    [(#x0017) (derive 32 rktcrypto_p256_ecdh "P-256")]
    [(#x0018) (derive 48 rktcrypto_p384_ecdh "P-384")]
    [(#x0019) (derive 66 rktcrypto_p521_ecdh "P-521")]
    [else (tls-fail ALERT-ILLEGAL-PARAMETER "unsupported key exchange group")]))

;; =====================================================================
;; Finite-field DH (TLS 1.2 DHE)
;; =====================================================================
;; A group is its prime as big-endian bytes, generator 2. Only well-known
;; safe primes are accepted from a peer: RFC 7919 ffdhe2048/3072/4096 and
;; RFC 3526 MODP groups 14/15/16 (what libssl's automatic DH sends when the
;; client advertises no named groups) and group 18, which SSH asks for by
;; name (diffie-hellman-group18-sha512). Both families are defined by a
;; formula over a transcendental constant,
;;   RFC 7919: p = 2^b - 2^(b-64) + (floor(2^(b-130) e)  + X) 2^64 - 1
;;   RFC 3526: p = 2^b - 2^(b-64) + (floor(2^(b-130) pi) + X) 2^64 - 1
;; and are computed once from those formulas (checked byte-for-byte against
;; rktcrypto_dh.c and OpenSSL's built-in groups). Custom primes are refused
;; rather than tested: the arithmetic in C takes whatever prime it is given,
;; so this whitelist is the whole policy.
;; Each series below returns floor(2^bits x) in fixed point rather than an exact rational: a rational
;; sum carries a denominator as large as the product of every term's, which made the 8192-bit prime
;; cost about 0.6 s to derive, in the key exchange's own path. In fixed point each term is one bignum
;; division by a small integer, and the guard bits absorb that division's truncation: the error is
;; under one unit in the last place per term, a few thousand in all, against a guard of 2^200.
(define series-guard 200)
(define (floor-2^n*x n x-series)
  ;; floor(2^n x); the fractional part is checked to be well away from an integer
  (define v (x-series (+ n series-guard)))
  (define f (arithmetic-shift v (- series-guard)))
  (define frac (- v (arithmetic-shift f series-guard)))
  (define margin (arithmetic-shift 1 (- series-guard 60)))
  (unless (< margin frac (- (arithmetic-shift 1 series-guard) margin))
    (error 'dh-prime "ambiguous floor"))
  f)
(define (e-series bits)                          ; floor(2^bits sum 1/k!), a few ulps low
  (let loop ([k 1] [term (arithmetic-shift 1 bits)] [acc (arithmetic-shift 1 bits)])
    (if (zero? term)
        acc
        (let ([next (quotient term k)]) (loop (add1 k) next (+ acc next))))))
(define (pi-series bits)                         ; Machin: 16 atan(1/5) - 4 atan(1/239)
  ;; floor(2^bits atan(1/x)), each term 2^bits / ((2k+1) x^(2k+1)) with the power carried along
  (define (atan-inv x)
    (define x2 (* x x))
    (let loop ([k 0] [pow (quotient (arithmetic-shift 1 bits) x)] [acc 0])
      (if (zero? pow)
          acc
          (let ([term (quotient pow (+ (* 2 k) 1))])
            (loop (add1 k) (quotient pow x2) (if (even? k) (+ acc term) (- acc term)))))))
  (- (* 16 (atan-inv 5)) (* 4 (atan-inv 239))))
(define dh-primes (make-hash))                   ; (family . bits) -> prime bytes; a pure cache
(define (dh-prime family bits)
  (hash-ref! dh-primes (cons family bits)
             (lambda ()
               (define-values (series X)
                 (case family
                   [(ffdhe) (values e-series (case bits [(2048) 560316] [(3072) 2625351] [(4096) 5736041]))]
                   [(modp) (values pi-series (case bits [(2048) 124476] [(3072) 1690314] [(4096) 240904] [(8192) 4743158]))]))
               (define p (+ (- (expt 2 bits) (expt 2 (- bits 64)))
                            (* (+ (floor-2^n*x (- bits 130) series) X) (expt 2 64))
                            -1))
               (define out (make-bytes (quotient bits 8)))
               (let loop ([i (sub1 (bytes-length out))] [n p])
                 (when (>= i 0) (bytes-set! out i (bitwise-and n 255)) (loop (sub1 i) (arithmetic-shift n -8))))
               out)))
(define (ffdhe-prime bits) (dh-prime 'ffdhe bits))
;; the prime of an RFC 7919 named group id, or #f
(define (named-group->prime g)
  (case g [(#x0100) (ffdhe-prime 2048)] [(#x0101) (ffdhe-prime 3072)] [(#x0102) (ffdhe-prime 4096)] [else #f]))
(define (strip-leading-zeros bs)
  (let loop ([i 0])
    (if (and (< i (sub1 (bytes-length bs))) (zero? (bytes-ref bs i))) (loop (add1 i)) (subbytes bs i))))
;; p, g as sent by a server -> the prime, or #f when it is not a listed group
(define (dh-group-of p g)
  (define p* (strip-leading-zeros p))
  (define bits (* 8 (bytes-length p*)))
  (and (memv bits '(2048 3072 4096))
       (equal? (strip-leading-zeros g) (bytes 2))
       (or (equal? p* (dh-prime 'ffdhe bits)) (equal? p* (dh-prime 'modp bits)))
       p*))
;; private exponent size per prime size (RFC 7919 §5.2: twice the security level). The prime can be of any size, since an
;; SSH server chooses the group in the group exchange; between two of the RFC's sizes, the larger one's exponent is taken
(define (dh-privbits p)
  (define n (bytes-length p))
  (cond [(<= n 256) 225] [(<= n 384) 275] [(<= n 512) 325] [(<= n 768) 375] [else 400]))

;; -> (values private public); randomness is drawn in C
(define (dh-generate prime)
  (define priv (make-bytes 64))
  (define pub (make-bytes (bytes-length prime)))
  (define-values (ok privlen)
    (rktcrypto_dh_keygen prime (bytes-length prime) (bytes 2) 1 (dh-privbits prime) priv pub))
  (unless (eqv? ok 1) (error 'dh-generate "DH key generation failed"))
  (values (subbytes priv 0 privlen) pub))
;; the premaster secret Z with leading zero bytes stripped (RFC 5246 §8.1.2)
(define (dh-shared prime priv peer)
  (define out (make-bytes (bytes-length prime)))
  (unless (eqv? 1 (rktcrypto_dh_derive prime (bytes-length prime) priv (bytes-length priv)
                                       peer (bytes-length peer) out))
    (tls-fail ALERT-ILLEGAL-PARAMETER "invalid DH public value"))
  (strip-leading-zeros out))

;; =====================================================================
;; Signatures
;; =====================================================================
;; a private key is (cons type data): 'rsa (PKCS#1 DER), 'p256/'p384/'p521
;; (scalar), 'ed25519 (seed); what rktcrypto-x509's loaders return
(define (key-type key) (car key))

;; what we list in signature_algorithms
(define SIG-SCHEMES
  (list SIG-ECDSA-P256-SHA256 SIG-ECDSA-P384-SHA384
        SIG-RSA-PSS-RSAE-SHA256 SIG-RSA-PSS-RSAE-SHA384 SIG-RSA-PSS-RSAE-SHA512
        SIG-RSA-PKCS1-SHA256 SIG-RSA-PKCS1-SHA384 SIG-RSA-PKCS1-SHA512
        SIG-ECDSA-P521-SHA512 SIG-ED25519))

;; the schemes our key can sign with, in preference order; TLS 1.3 RSA
;; keys sign with RSA-PSS only (RFC 8446 §4.2.3), TLS 1.2 ones also PKCS#1
(define (key-sig-schemes key version)
  (case (key-type key)
    [(rsa) (if (eq? version 'tls13)
               (list SIG-RSA-PSS-RSAE-SHA256 SIG-RSA-PSS-RSAE-SHA384 SIG-RSA-PSS-RSAE-SHA512)
               (list SIG-RSA-PSS-RSAE-SHA256 SIG-RSA-PKCS1-SHA256 SIG-RSA-PSS-RSAE-SHA384
                     SIG-RSA-PKCS1-SHA384 SIG-RSA-PSS-RSAE-SHA512 SIG-RSA-PKCS1-SHA512))]
    [(p256) (list SIG-ECDSA-P256-SHA256)]
    [(p384) (list SIG-ECDSA-P384-SHA384)]
    [(p521) (list SIG-ECDSA-P521-SHA512)]
    [(ed25519) (list SIG-ED25519)]
    [else (error 'key-sig-schemes "unsupported private key type ~a" (key-type key))]))
;; the scheme to sign with given the peer's signature_algorithms (`offered`,
;; a list) or none (#f: TLS 1.2 peers without the extension get the RFC 5246
;; default family; SHA-1 is not offered, so SHA-256 PKCS#1 for RSA keys)
(define (choose-sig-scheme key version offered)
  (or (choose-sig-scheme/maybe key version offered)
      (tls-fail ALERT-HANDSHAKE-FAILURE "peer accepts no signature scheme for our key")))
;; the same, #f when the peer accepts none (a client then sends no certificate)
(define (choose-sig-scheme/maybe key version offered)
  (define prefs (key-sig-schemes key version))
  (cond
    [(list? offered) (for/first ([s (in-list prefs)] #:when (memv s offered)) s)]
    [(and (eq? version 'tls12) (eq? (key-type key) 'rsa)) SIG-RSA-PKCS1-SHA256]
    [else (car prefs)]))

;; raw r || s -> DER ECDSA-Sig-Value
(define (raw->ecdsa-der raw fb)
  (define (der-int b)
    (define v (let strip ([i 0])
                (if (and (< i (sub1 (bytes-length b))) (zero? (bytes-ref b i))) (strip (add1 i)) (subbytes b i))))
    (define v2 (if (>= (bytes-ref v 0) #x80) (bytes-append (bytes 0) v) v))
    (bytes-append (bytes #x02 (bytes-length v2)) v2))
  (define r (der-int (subbytes raw 0 fb)))
  (define s (der-int (subbytes raw fb (* 2 fb))))
  (define n (+ (bytes-length r) (bytes-length s)))
  (bytes-append (if (< n 128) (bytes #x30 n) (bytes #x30 #x81 n)) r s))   ; long form past 127 (P-521)

(define RSA-MAX-BYTES 2048)   ; RKTCRYPTO_RSA_MAX_BYTES: a signature is as long as the modulus

;; a signature with `key` under `scheme`; randomness (ECDSA nonce, PSS salt)
;; is drawn in C
(define (sign key scheme content)
  (define (ecdsa f size)
    (define sig (make-bytes (* 2 size)))
    (unless (eqv? 1 (f sig content (bytes-length content) (cdr key)))
      (error 'sign "ECDSA signing failed"))
    (raw->ecdsa-der sig size))
  (case (key-type key)
    [(rsa)
     (define-values (pss alg)
       (case scheme
         [(#x0804) (values 1 SHA256)] [(#x0805) (values 1 SHA384)] [(#x0806) (values 1 SHA512)]
         [(#x0401) (values 0 SHA256)] [(#x0501) (values 0 SHA384)] [(#x0601) (values 0 SHA512)]
         [else (error 'sign "unsupported RSA signature scheme ~x" scheme)]))
     (define kd (cdr key))
     (define sig (make-bytes RSA-MAX-BYTES))
     (define n (rktcrypto_rsa_sign_msg pss alg kd (bytes-length kd) content (bytes-length content) sig))
     (when (zero? n) (error 'sign "RSA signing failed"))
     (subbytes sig 0 n)]
    [(p256) (ecdsa rktcrypto_p256_ecdsa_sign 32)]
    [(p384) (ecdsa rktcrypto_p384_ecdsa_sign 48)]
    [(p521) (ecdsa rktcrypto_p521_ecdsa_sign 66)]
    [(ed25519)
     (define sig (make-bytes 64))
     (rktcrypto_ed25519_sign sig content (bytes-length content) (cdr key))
     sig]
    [else (error 'sign "unsupported private key type ~a" (key-type key))]))

;; the curve a TLS 1.3 ECDSA scheme is bound to (RFC 8446 §4.2.3), or #f
(define (scheme-curve scheme)
  (case scheme [(#x0403) 'p256] [(#x0503) 'p384] [(#x0603) 'p521] [else #f]))

;; the public key of a certificate (DER)
(define (certificate-public-key der) (certificate-pub (parse-certificate der)))

;; Does `sig` verify over `content` under `scheme` with `pub` (a pubkey from
;; rktcrypto-x509)? #f also for a scheme that does not fit the key.
(define (signature-valid? scheme pub content sig)
  (with-handlers ([exn:tls:verify? (lambda (e) #f)])
    (verify-signature-over scheme pub content sig)))

;; is `pub` an EC key on `curve` ('p256 / 'p384 / 'p521)?
(define (pubkey-on-curve? pub curve)
  (and (eq? (pubkey-type pub) 'ec) (eq? (pubkey-ec-curve pub) curve)))
