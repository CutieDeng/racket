#lang racket/base
;; Kerberos encryption types 17 to 20: AES with HMAC-SHA1 (RFC 3961, 3962) and with HMAC-SHA2 (RFC 8009). Older ones
;; are not supported.

(require "der.rkt"
         "../../crypto/util/interface.rkt")

(provide (struct-out krb5-key)
         ENCTYPES
         krb5-encrypt
         krb5-decrypt
         krb5-checksum
         checksum-type
         new-key
         ;; for tests
         n-fold cts-encrypt cts-decrypt)

;; type: number; value: bytes
(struct krb5-key (type value))
(define ENCTYPES '(20 19 18 17))
;; -> (values key-length checksum-length)
(define (sizes type) (case type [(17) (values 16 12)] [(18) (values 32 12)] [(19) (values 16 16)] [(20) (values 32 24)] [else (krb5-fail 'enctype "unsupported encryption type ~a" type)]))
(define (check k) (define-values (n m) (sizes (krb5-key-type k))) (unless (= n (bytes-length (krb5-key-value k))) (malformed)))
(define (new-key c type) (define-values (n m) (sizes type)) (krb5-key type ((ssh-crypto-random-bytes c) n)))
(define (checksum-type key-type) (case key-type [(17) 15] [(18) 16] [(19) 19] [(20) 20]))

(define zero-iv (make-bytes 16 0))

;; ---- CBC with ciphertext stealing, the last two blocks always exchanged (RFC 3962 §5)

(define (cts-encrypt c key bs)
  (define n (bytes-length bs))
  (cond
    [(= n 16) ((ssh-crypto-cbc-encrypt c) key zero-iv bs)]
    [else
     (define tail (let ([r (modulo n 16)]) (if (zero? r) 16 r)))
     (define out ((ssh-crypto-cbc-encrypt c) key zero-iv (bytes-append bs (make-bytes (- 16 tail) 0))))
     (define m (bytes-length out))
     (bytes-append (subbytes out 0 (- m 32)) (subbytes out (- m 16)) (subbytes out (- m 32) (+ (- m 32) tail)))]))
(define (cts-decrypt c key bs)
  (define n (bytes-length bs))
  (cond
    [(< n 16) (malformed)]
    [(= n 16) ((ssh-crypto-cbc-decrypt c) key zero-iv bs)]
    [else
     (define tail (let ([r (modulo n 16)]) (if (zero? r) 16 r)))
     (define cut (- n tail 16))
     (define last-block (subbytes bs cut (+ cut 16)))
     (define stolen (subbytes bs (+ cut 16)))
     ;; decrypting the last block alone gives (previous ciphertext xor padded plaintext), so the bytes behind the tail are
     ;; those of the previous ciphertext
     (define d ((ssh-crypto-cbc-decrypt c) key zero-iv last-block))
     (define previous (bytes-append stolen (subbytes d tail)))
     (subbytes ((ssh-crypto-cbc-decrypt c) key zero-iv (bytes-append (subbytes bs 0 cut) previous last-block)) 0 n)]))

;; ---- key derivation

(define (gcd* a b) (if (zero? b) a (gcd* b (modulo a b))))
;; RFC 3961 §5.1: repeat the input, each time rotated right by 13 bits more, and add up pieces of n bytes in ones'
;; complement
(define (n-fold bs n)
  (define k (bytes-length bs))
  (define total (quotient (* k n) (gcd* k n)))
  (define bits (* 8 k))
  (define v (for/fold ([v 0]) ([b (in-bytes bs)]) (+ (* 256 v) b)))
  (define mask (sub1 (expt 2 bits)))
  (define all
    (for/fold ([a 0]) ([i (quotient total k)])
      (define r (modulo (* 13 i) bits))
      (+ (arithmetic-shift a bits) (bitwise-and mask (bitwise-ior (arithmetic-shift v (- r)) (arithmetic-shift v (- bits r)))))))
  (define size (* 8 n)) (define limit (sub1 (expt 2 size)))
  (define sum (for/fold ([s 0]) ([i (quotient total n)]) (+ s (bitwise-and limit (arithmetic-shift all (* -1 size i))))))
  (define folded (let loop ([s sum]) (if (> s limit) (loop (+ (bitwise-and s limit) (arithmetic-shift s (- size)))) s)))
  (apply bytes (for/list ([i (in-range (sub1 n) -1 -1)]) (bitwise-and 255 (arithmetic-shift folded (* -8 i))))))

;; purpose: #xAA encryption, #x55 integrity of what is encrypted, #x99 checksums
(define (derive c k usage purpose)
  (define key (krb5-key-value k))
  (define constant (bytes-append (integer->integer-bytes usage 4 #f #t) (bytes purpose)))
  (case (krb5-key-type k)
    [(17 18)
     (define first ((ssh-crypto-cbc-encrypt c) key zero-iv (n-fold constant 16)))
     (if (= 16 (bytes-length key)) first (bytes-append first ((ssh-crypto-cbc-encrypt c) key zero-iv first)))]
    [else
     (define-values (hash n) (if (= 19 (krb5-key-type k)) (values 'sha256 16) (values 'sha384 (if (= purpose #xAA) 32 24))))
     (subbytes ((ssh-crypto-hmac c) hash key (bytes-append #"\0\0\0\1" constant #"\0" (integer->integer-bytes (* 8 n) 4 #f #t))) 0 n)]))
(define (mac c k derived bs)
  (define-values (n m) (sizes (krb5-key-type k)))
  (subbytes ((ssh-crypto-hmac c) (case (krb5-key-type k) [(17 18) 'sha1] [(19) 'sha256] [else 'sha384]) derived bs) 0 m))
(define (sha2? k) (memv (krb5-key-type k) '(19 20)))

;; ---- what messages use

(define (krb5-encrypt c k usage plain)
  (check k)
  (define all (bytes-append ((ssh-crypto-random-bytes c) 16) plain))
  (define out (cts-encrypt c (derive c k usage #xAA) all))
  (bytes-append out (mac c k (derive c k usage #x55) (if (sha2? k) (bytes-append zero-iv out) all))))
;; an exception when the key or the data is wrong
(define (krb5-decrypt c k usage bs)
  (check k)
  (define-values (n m) (sizes (krb5-key-type k)))
  (define cut (- (bytes-length bs) m))
  (when (< cut 16) (malformed))
  (define body (subbytes bs 0 cut)) (define tag (subbytes bs cut))
  (define (decrypt) (cts-decrypt c (derive c k usage #xAA) body))
  (define ki (derive c k usage #x55))
  (define (verify covered) (unless ((ssh-crypto-equal? c) tag (mac c k ki covered)) (krb5-fail 'integrity "decryption failed: wrong key or damaged data")))
  (define plain
    (cond [(sha2? k) (verify (bytes-append zero-iv body)) (decrypt)]
          [else (let ([p (decrypt)]) (verify p) p)]))
  (subbytes plain 16))
(define (krb5-checksum c k usage bs) (check k) (mac c k (derive c k usage #x99) bs))
