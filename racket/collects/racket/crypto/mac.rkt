#lang racket/base

;; Message authentication codes over the built-in digests.
;;
;; HMAC (FIPS 198-1 / RFC 2104) is orchestrated in Racket on top of the
;; C digest cores: the performance-critical compression work stays in
;; rktcrypto, so a C HMAC would add nothing. Keys are byte strings.
;;
;; The BLAKE3 MAC is the keyed mode of BLAKE3: the context that
;; `crypto-blake3-init!` makes is an ordinary BLAKE3 digest context,
;; so updating and finishing go through the digest primitives.

(require racket/contract/base
         "digest.rkt"
         (prefix-in u: "util.rkt")
         (only-in '#%kernel
                  crypto-siphash-2-4
                  crypto-siphash-1-3
                  crypto-blake3-init!
                  crypto-digest-ctx-size
                  crypto-digest-update!
                  crypto-digest-final!))

(define (hmac-algorithm? v)
  (and (memq v (digest-algorithms))
       ;; HMAC needs a fixed-size compression, so exclude XOFs:
       (not (digest-xof? v))
       #t))

;; Prepares the key block K0: hash keys longer than the block size,
;; then zero-pad to the block size.
(define (key-block alg key)
  (define bs (digest-block-size alg))
  (define k (if (> (bytes-length key) bs)
                (digest-bytes alg key)
                key))
  (define k0 (make-bytes bs 0))
  (bytes-copy! k0 0 k)
  k0)

(define (xor-block k0 pad)
  (define n (bytes-length k0))
  (define out (make-bytes n))
  (for ([i (in-range n)])
    (bytes-set! out i (bitwise-xor (bytes-ref k0 i) pad)))
  out)

(define (hmac-bytes alg key data
                    #:start [start 0]
                    #:end [end (bytes-length data)])
  (define k0 (key-block alg key))
  (define i-key (xor-block k0 #x36))
  (define o-key (xor-block k0 #x5c))
  (define inner-input (bytes-append i-key (subbytes data start end)))
  (define inner (digest-bytes alg inner-input))
  (begin0
    (digest-bytes alg (bytes-append o-key inner))
    (u:crypto-bytes-clear! k0)
    (u:crypto-bytes-clear! i-key)
    (u:crypto-bytes-clear! o-key)))

;; Incremental HMAC: an inner digest primed with the ipad key block,
;; plus an outer digest primed with the opad key block for the final
;; wrap. Keeping the key material as primed digest midstates (rather
;; than retained key-block bytes) means `hmac-copy` forks a keyed
;; context without re-absorbing either key block, and no raw key
;; block outlives `make-hmac`.
(struct hmac (algorithm inner outer [done? #:mutable])
  #:omit-define-syntaxes)

(define (make-hmac alg key)
  (define k0 (key-block alg key))
  (define i-key (xor-block k0 #x36))
  (define o-key (xor-block k0 #x5c))
  (define inner (make-digest alg))
  (digest-update! inner i-key)
  (define outer (make-digest alg))
  (digest-update! outer o-key)
  (u:crypto-bytes-clear! k0)
  (u:crypto-bytes-clear! i-key)
  (u:crypto-bytes-clear! o-key)
  (hmac alg inner outer #f))

;; An independent fork of the HMAC state. Copying a fresh context
;; amortizes the key-block absorptions over many messages under one
;; key; copying mid-stream forks the MAC of a shared prefix.
(define (hmac-copy h)
  (hmac (hmac-algorithm h)
        (digest-copy (hmac-inner h))
        (digest-copy (hmac-outer h))
        (hmac-done? h)))

(define (hmac-update! h data
                      #:start [start 0]
                      #:end [end (bytes-length data)])
  (when (hmac-done? h)
    (raise-arguments-error 'hmac-update! "HMAC has already been finalized"))
  (digest-update! (hmac-inner h) data #:start start #:end end)
  (void))

(define (hmac-final! h)
  (when (hmac-done? h)
    (raise-arguments-error 'hmac-final! "HMAC has already been finalized"))
  (define outer (hmac-outer h))
  (digest-update! outer (digest-final! (hmac-inner h)))
  (begin0
    (digest-final! outer)
    (set-hmac-done?! h #t)))

;; BLAKE3 keyed mode as a MAC. The key is exactly 32 bytes; a key of
;; another length is an error instead of being hashed first, which
;; would give a result that no other implementation gives.
(define (blake3-key? v)
  (and (bytes? v) (= 32 (bytes-length v))))

;; A tag shorter than 16 bytes is forged with probability above
;; 2^-128, and a shorter output is a prefix of a longer one.
(define (blake3-mac-length? v)
  (and (exact-integer? v) (>= v 16)))

;; `ctx` is the digest context. Unlike the midstates of an HMAC it
;; holds the key itself for as long as the MAC is in use: every parent
;; node and the root are compressed with the key words. Finishing
;; clears it. `done` is a box that holds #t from the moment a call
;; starts to finish the MAC.
(struct blake3-mac (ctx done)
  #:omit-define-syntaxes)

(define (blake3-mac-done? m) (unbox (blake3-mac-done m)))

(define (make-blake3-mac key)
  (define ctx (make-bytes (crypto-digest-ctx-size 'blake3)))
  (crypto-blake3-init! 'keyed ctx key)
  (blake3-mac ctx (box #f)))

;; An independent fork of the MAC state, which is one more copy of the
;; key. The copy of a finished MAC is finished too: a cleared context
;; is all zeros, which the digest primitives take for a hash-mode
;; context, so only the `done` box keeps it from being used. The
;; context is copied before the box is read, so that a finish in
;; another thread cannot give a cleared copy that counts as usable.
(define (blake3-mac-copy m)
  (define ctx (bytes-copy (blake3-mac-ctx m)))
  (blake3-mac ctx (box (blake3-mac-done? m))))

(define (blake3-mac-update! m data
                            #:start [start 0]
                            #:end [end (bytes-length data)])
  (when (blake3-mac-done? m)
    (raise-arguments-error 'blake3-mac-update! "BLAKE3 MAC has already been finalized"))
  (crypto-digest-update! 'blake3 (blake3-mac-ctx m) data start end)
  (void))

;; Only one call finishes a MAC. A check of the box followed by the
;; work would let a second thread pass the check, wait while the first
;; one finishes and clears the context, and then finish the cleared
;; context, which gives a result that depends on neither the key nor
;; the data. `box-cas!` can fail when the box does hold #f, so it is
;; retried until it succeeds or the box holds #t.
(define (claim-finish! m)
  (define b (blake3-mac-done m))
  (let loop ()
    (cond
      [(box-cas! b #f #t) #t]
      [(unbox b) #f]
      [else (loop)])))

(define (blake3-mac-final! m #:length [len 32])
  (define (already-finalized)
    (raise-arguments-error 'blake3-mac-final! "BLAKE3 MAC has already been finalized"))
  (when (blake3-mac-done? m) (already-finalized))
  ;; allocated before the MAC is claimed: a length that cannot be
  ;; allocated leaves the MAC as it was
  (define out (make-bytes len))
  (unless (claim-finish! m) (already-finalized))
  (define ctx (blake3-mac-ctx m))
  (dynamic-wind
   void
   (lambda ()
     (crypto-digest-final! 'blake3 ctx out 0 len)
     out)
   (lambda ()
     (u:crypto-bytes-clear! ctx))))

(define (blake3-mac-bytes key data
                          #:start [start 0]
                          #:end [end (bytes-length data)]
                          #:length [len 32])
  ;; allocated first, so that a length that cannot be allocated fails
  ;; before the data is hashed
  (define out (make-bytes len))
  (u:call-with-secret-bytes
   (crypto-digest-ctx-size 'blake3)
   (lambda (ctx)
     (crypto-blake3-init! 'keyed ctx key)
     (crypto-digest-update! 'blake3 ctx data start end)
     (crypto-digest-final! 'blake3 ctx out 0 len)
     out)))

;; SipHash keyed PRF: an 8-byte MAC keyed by a 16-byte key, for short
;; inputs and hash-flooding-resistant hashing. SipHash-2-4 is the
;; standard choice; SipHash-1-3 trades a margin of security for speed.
(define (siphash-2-4 key data #:start [start 0] #:end [end (bytes-length data)])
  (crypto-siphash-2-4 key data start end))
(define (siphash-1-3 key data #:start [start 0] #:end [end (bytes-length data)])
  (crypto-siphash-1-3 key data start end))

(define hmac-algorithm/c (flat-named-contract 'hmac-algorithm/c hmac-algorithm?))
(define blake3-key/c (flat-named-contract 'blake3-key/c blake3-key?))
(define blake3-mac-length/c (flat-named-contract 'blake3-mac-length/c blake3-mac-length?))

(provide hmac-algorithm/c
         blake3-key/c
         blake3-mac-length/c
         (contract-out
          [blake3-mac? (-> any/c boolean?)]
          [blake3-mac-bytes (->* (blake3-key/c bytes?)
                                 (#:start exact-nonnegative-integer?
                                  #:end exact-nonnegative-integer?
                                  #:length blake3-mac-length/c)
                                 bytes?)]
          [make-blake3-mac (-> blake3-key/c blake3-mac?)]
          [blake3-mac-copy (-> blake3-mac? blake3-mac?)]
          [blake3-mac-update! (->* (blake3-mac? bytes?)
                                   (#:start exact-nonnegative-integer?
                                    #:end exact-nonnegative-integer?)
                                   void?)]
          [blake3-mac-final! (->* (blake3-mac?)
                                  (#:length blake3-mac-length/c)
                                  bytes?)]
          [hmac? (-> any/c boolean?)]
          [hmac-bytes (->* (hmac-algorithm/c bytes? bytes?)
                           (#:start exact-nonnegative-integer?
                            #:end exact-nonnegative-integer?)
                           bytes?)]
          [make-hmac (-> hmac-algorithm/c bytes? hmac?)]
          [hmac-copy (-> hmac? hmac?)]
          [hmac-update! (->* (hmac? bytes?)
                             (#:start exact-nonnegative-integer?
                              #:end exact-nonnegative-integer?)
                             void?)]
          [hmac-final! (-> hmac? bytes?)]
          [siphash-2-4 (->* (bytes? bytes?)
                            (#:start exact-nonnegative-integer?
                             #:end exact-nonnegative-integer?)
                            bytes?)]
          [siphash-1-3 (->* (bytes? bytes?)
                            (#:start exact-nonnegative-integer?
                             #:end exact-nonnegative-integer?)
                            bytes?)]))
