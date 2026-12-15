#lang racket/base

;; Key-derivation functions over the built-in HMAC.
;;
;; HKDF (RFC 5869) and PBKDF2 (RFC 8018) are orchestrated in Racket on
;; top of the C HMAC; the hash compression stays in rktcrypto. PBKDF2
;; with a large iteration count is CPU-bound in this Racket loop; a C
;; inner loop is a planned optimization.

(require racket/contract/base
         "digest.rkt"
         "mac.rkt"
         (prefix-in u: "util.rkt")
         (only-in '#%kernel
                  crypto-argon2id
                  crypto-blake3-init!
                  crypto-digest-ctx-size
                  crypto-digest-update!
                  crypto-digest-final!))

(define (kdf-hash? v)
  (and (memq v (digest-algorithms)) (not (digest-xof? v)) #t))
(define kdf-hash/c (flat-named-contract 'kdf-hash/c kdf-hash?))

;; HKDF-Extract: PRK = HMAC(salt, ikm). An empty salt defaults to a
;; string of hash-length zero bytes, per RFC 5869.
(define (hkdf-extract alg ikm #:salt [salt #""])
  (define s (if (= (bytes-length salt) 0)
                (make-bytes (digest-output-size alg) 0)
                salt))
  (hmac-bytes alg s ikm))

;; HKDF-Expand: OKM = T(1) || T(2) || ... truncated to `length`.
(define (hkdf-expand alg prk length #:info [info #""])
  (define hlen (digest-output-size alg))
  (define n (quotient (+ length hlen -1) hlen))
  (unless (<= n 255)
    (raise-arguments-error 'hkdf-expand "requested length too large"
                           "length" length "maximum" (* 255 hlen)))
  (define out (make-bytes (* n hlen)))
  (let loop ([i 1] [prev #""])
    (when (<= i n)
      (define h (make-hmac alg prk))
      (hmac-update! h prev)
      (hmac-update! h info)
      (hmac-update! h (bytes i))
      (define t (hmac-final! h))
      (bytes-copy! out (* (sub1 i) hlen) t)
      (loop (add1 i) t)))
  (subbytes out 0 length))

;; One-shot HKDF (extract then expand).
(define (hkdf alg ikm #:length length #:salt [salt #""] #:info [info #""])
  (hkdf-expand alg (hkdf-extract alg ikm #:salt salt) length #:info info))

;; PBKDF2-HMAC (RFC 8018).
(define (pbkdf2 alg password salt #:iterations iterations #:length length)
  (define hlen (digest-output-size alg))
  (define blocks (quotient (+ length hlen -1) hlen))
  (define out (make-bytes (* blocks hlen)))
  (for ([blk (in-range 1 (add1 blocks))])
    (define int-be (bytes (arithmetic-shift blk -24)
                          (bitwise-and (arithmetic-shift blk -16) #xff)
                          (bitwise-and (arithmetic-shift blk -8) #xff)
                          (bitwise-and blk #xff)))
    (define u1 (let ([h (make-hmac alg password)])
                 (hmac-update! h salt)
                 (hmac-update! h int-be)
                 (hmac-final! h)))
    (define acc (bytes-copy u1))
    (let loop ([i 2] [prev u1])
      (when (<= i iterations)
        (define u (hmac-bytes alg password prev))
        (for ([j (in-range hlen)])
          (bytes-set! acc j (bitwise-xor (bytes-ref acc j) (bytes-ref u j))))
        (loop (add1 i) u)))
    (bytes-copy! out (* (sub1 blk) hlen) acc))
  (subbytes out 0 length))

;; Argon2id (RFC 9106): memory-hard password hashing. The defaults
;; follow the RFC's second recommended option (memory-constrained):
;; 3 iterations, 64 MiB, 4 lanes. Increase them for stronger hashing.
(define (argon2id password salt
                  #:iterations [iterations 3]
                  #:memory [memory (* 64 1024)]      ; kibibytes -> 64 MiB
                  #:parallelism [parallelism 4]
                  #:length [length 32]
                  #:secret [secret #""]
                  #:ad [ad #""])
  (crypto-argon2id password salt secret ad iterations memory parallelism length))

;; The derive-key mode of BLAKE3: the context string selects the key
;; words, and the key material is the input. A string context is
;; encoded as UTF-8, as the specification says for a context that is
;; not ASCII.
(define (blake3-derive-key context key-material #:length [length 32])
  (define context-bytes (if (string? context)
                            (string->bytes/utf-8 context)
                            context))
  ;; allocated first, so that a length that cannot be allocated fails
  ;; before the key material is hashed
  (define out (make-bytes length))
  (u:call-with-secret-bytes
   (crypto-digest-ctx-size 'blake3)
   (lambda (ctx)
     (crypto-blake3-init! 'derive-key ctx context-bytes)
     (crypto-digest-update! 'blake3 ctx key-material 0 (bytes-length key-material))
     (crypto-digest-final! 'blake3 ctx out 0 length)
     out)))

(provide kdf-hash/c
         (contract-out
          [blake3-derive-key (->* ((or/c string? bytes?) bytes?)
                                  (#:length exact-positive-integer?)
                                  bytes?)]
          [argon2id (->* (bytes? bytes?)
                         (#:iterations exact-positive-integer?
                          #:memory exact-positive-integer?
                          #:parallelism exact-positive-integer?
                          #:length exact-positive-integer?
                          #:secret bytes?
                          #:ad bytes?)
                         bytes?)]
          [hkdf (->* (kdf-hash/c bytes? #:length exact-positive-integer?)
                     (#:salt bytes? #:info bytes?)
                     bytes?)]
          [hkdf-extract (->* (kdf-hash/c bytes?) (#:salt bytes?) bytes?)]
          [hkdf-expand (->* (kdf-hash/c bytes? exact-positive-integer?)
                            (#:info bytes?) bytes?)]
          [pbkdf2 (-> kdf-hash/c bytes? bytes?
                      #:iterations exact-positive-integer?
                      #:length exact-positive-integer?
                      bytes?)]))
