#lang racket/base

;; High-performance seedable pseudo-random generators, backed by the
;; built-in rktrandom subsystem (librktrandom). These are for
;; simulation, sampling, and randomized algorithms: deterministic
;; given a seed, NOT cryptographically secure. For secrets, use
;; `crypto-random-bytes` from `racket/crypto`.
;;
;; Scalar draws are served from a per-generator buffer refilled by
;; one C call per 8 KB, so a draw costs a few nanoseconds; bulk
;; fills go straight to the target byte string. A generator's stream
;; is not synchronized across concurrent callers (use one generator
;; per thread/place, created via `rgen-jump!`-separated states,
;; `rgen-fork`, or distinct `#:stream`s), while internal buffer
;; invariants remain memory- and type-safe even under races.

(require '#%linklet
         (for-syntax racket/base)
         racket/fixnum
         racket/flonum
         racket/performance-hint
         racket/unsafe/ops)

(provide rgen?
         rgen-algorithm
         rgen-algorithms
         make-rgen
         rgen-copy
         rgen-bytes!
         rgen-bytes
         rgen-u64
         rgen-fixnum
         rgen-integer
         rgen-real
         rgen-boolean
         rgen-normal
         rgen-exponential
         rgen-f64-bytes!
         rgen-normal-bytes!
         rgen-exponential-bytes!
         rgen-bounded-bytes!
         rgen-flvector
         rgen-flvector!
         rgen-fxvector
         rgen-jump!
         rgen-long-jump!
         rgen-fork
         rgen-shuffle!
         rgen-shuffle
         rgen-ref
         rgen-weighted-index
         current-rgen
         rktrandom-available?)

;; ----------------------------------------
;; primitive table

(define rktrandom-table
  (or (primitive-table '#%rktrandom)
      (error '#%rktrandom "rktrandom not supported by host")))

(define (prim n) (hash-ref rktrandom-table n))

(define rktrandom_state_size (prim 'rktrandom_state_size))
(define rktrandom_init       (prim 'rktrandom_init))
(define rktrandom_init_int   (prim 'rktrandom_init_int))
(define rktrandom_fill       (prim 'rktrandom_fill))
(define rktrandom_jump       (prim 'rktrandom_jump))
(define rktrandom_long_jump  (prim 'rktrandom_long_jump))
(define rktrandom_fill_f64     (prim 'rktrandom_fill_f64))
(define rktrandom_fill_normal  (prim 'rktrandom_fill_normal))
(define rktrandom_fill_exp     (prim 'rktrandom_fill_exp))
(define rktrandom_fill_bounded (prim 'rktrandom_fill_bounded))
;; Chez-level refills: C fill into a scratch byte string, then an
;; unboxed convert into an flvector (see io.sls); scalar flonum draws
;; then reduce to `unsafe-flvector-ref`, which the compiler unboxes
;; at inlined call sites.
(define rgen-refill-f64!    (prim 'rgen-refill-f64!))
(define rgen-refill-normal! (prim 'rgen-refill-normal!))
(define rgen-refill-exp!    (prim 'rgen-refill-exp!))

(define rktrandom-available?
  (let ([p (hash-ref rktrandom-table 'rktrandom-available? #f)])
    (or (not p) (and (p) #t))))

(define algorithm-ids
  (hasheq 'xoshiro256++   (hash-ref rktrandom-table 'RKTRANDOM_XOSHIRO256PP)
          'xoshiro256**   (hash-ref rktrandom-table 'RKTRANDOM_XOSHIRO256SS)
          'xoroshiro128++ (hash-ref rktrandom-table 'RKTRANDOM_XOROSHIRO128PP)
          'sfc64          (hash-ref rktrandom-table 'RKTRANDOM_SFC64)
          'pcg64-dxsm     (hash-ref rktrandom-table 'RKTRANDOM_PCG64DXSM)
          'philox4x64     (hash-ref rktrandom-table 'RKTRANDOM_PHILOX4X64)))

(define (rgen-algorithms) (hash-keys algorithm-ids))

;; ----------------------------------------
;; generator objects

(define BUF-SIZE 8192)  ; word-stream buffer, bytes
(define DBUF-LEN 512)   ; scalar uniform/normal/exponential buffers, flvector slots

;; Pre-allocated full-length empty sentinels ensure `buf`, `ubuf`,
;; `nbuf`, and `ebuf` are NEVER `#f` at any point in a generator's
;; lifetime. Even if uncoordinated parallel threads or concurrent
;; `rgen-copy` calls race on a fresh generator (where fixnum position
;; stores have no store-store fence on weak memory architectures),
;; `unsafe-bytes-ref` and `unsafe-flvector-ref` always index a valid
;; buffer of at least `BUF-SIZE` bytes / `DBUF-LEN` flonums.
(define empty-word-buf (make-bytes BUF-SIZE 0))
(define empty-f64-buf  (make-flvector DBUF-LEN 0.0))

;; `pos` is the next unread byte offset in `buf`; BUF-SIZE = empty.
;; `ubuf`/`nbuf`/`ebuf` are lazily allocated flvectors of C-generated
;; uniform, normal, and exponential variates for the scalar draws.
;; Refill conversions allocate a short-lived local scratch byte string
;; (once per 512 draws) so concurrent callers cannot clobber each
;; other's intermediate bytes.
(struct rgen (alg            ; symbol
              id             ; int generator id
              state          ; state byte string
              [buf #:mutable]  ; bytes of length BUF-SIZE
              [pos #:mutable]  ; fixnum in [0, BUF-SIZE], multiple of 8
              [ubuf #:mutable] ; flvector of length DBUF-LEN
              [upos #:mutable] ; fixnum in [0, DBUF-LEN]
              [nbuf #:mutable] ; flvector of length DBUF-LEN
              [npos #:mutable] ; fixnum in [0, DBUF-LEN]
              [ebuf #:mutable] ; flvector of length DBUF-LEN
              [epos #:mutable]) ; fixnum in [0, DBUF-LEN]
  #:authentic
  #:reflection-name 'random-generator)

(define (make-rgen-struct alg id state)
  (rgen alg id state
        empty-word-buf BUF-SIZE
        empty-f64-buf  DBUF-LEN
        empty-f64-buf  DBUF-LEN
        empty-f64-buf  DBUF-LEN))

;; After any state-level reposition (jump, fork), buffered draws no
;; longer belong to the stream: drop them.
(define (rgen-drop-buffers! g)
  (set-rgen-pos! g BUF-SIZE)
  (set-rgen-upos! g DBUF-LEN)
  (set-rgen-npos! g DBUF-LEN)
  (set-rgen-epos! g DBUF-LEN))

(define (rgen-algorithm g)
  (unless (rgen? g) (raise-argument-error 'rgen-algorithm "rgen?" g))
  (rgen-alg g))

(define WIDE-FIXNUM? (fixnum? 1152921504606846975)) ; 2^60 - 1
(define MAX-INTPTR (if WIDE-FIXNUM? #x7FFFFFFFFFFFFFFF #x7FFFFFFF))
(define MAX-U256-PLUS-1 (arithmetic-shift 1 256))
(define MIN-DIRECT-BIG-SEED (+ MAX-INTPTR 1))

(define (integer-seed->bytes seed)
  (cond
    [(and (<= MIN-DIRECT-BIG-SEED seed) (< seed MAX-U256-PLUS-1))
     (define bs (make-bytes 32 0))
     (for ([i (in-range 32)])
       (bytes-set! bs i (bitwise-and (arithmetic-shift seed (* -8 i)) 255)))
     bs]
    [else
     ;; Hash sign + full-precision hex digits so negative integers
     ;; (including -2^255), small integers paired with wide streams,
     ;; and bignums >= 2^256 never truncate bits or collide.
     (sha256-bytes
      (bytes-append #"rktrandom-int-seed:"
                    (string->bytes/utf-8 (number->string seed 16))))]))

(define (make-rgen [seed #f]
                   #:algorithm [alg 'xoshiro256++]
                   #:stream [stream 0])
  (define id (hash-ref algorithm-ids alg
                       (lambda ()
                         (raise-argument-error 'make-rgen "(or/c 'xoshiro256++ 'xoshiro256** 'xoroshiro128++ 'sfc64 'pcg64-dxsm 'philox4x64)" alg))))
  (unless (exact-nonnegative-integer? stream)
    (raise-argument-error 'make-rgen "exact-nonnegative-integer?" stream))
  (define state (make-bytes (hash-ref rktrandom-table 'RKTRANDOM_STATE_SIZE) 0))
  (cond
    ;; Nonnegative integer seeds and streams fitting signed intptr_t
    ;; take the splitmix64-expansion path on both CS and BC, matching
    ;; C-level rktrandom_init_int across fixnum/bignum boundaries.
    [(and (exact-integer? seed)
          (<= 0 seed MAX-INTPTR)
          (<= stream MAX-INTPTR))
     (rktrandom_init_int id state seed stream)
     (make-rgen-struct alg id state)]
    [else
     (define seed-bytes
       (cond
         [(not seed)
          ;; fresh unpredictable stream from the crypto subsystem
          ((dynamic-require 'racket/private/crypto-core 'crypto-random-bytes) 32)]
         [(bytes? seed)
          (unless (= (bytes-length seed) 32)
            (raise-argument-error 'make-rgen "a 32-byte string" seed))
          seed]
         [(exact-integer? seed)
          (integer-seed->bytes seed)]
         [else
          (raise-argument-error 'make-rgen "(or/c #f exact-integer? (and/c bytes? 32-byte))" seed)]))
     (rgen-init-with id alg state seed-bytes stream)]))

(define (rgen-init-with id alg state seed-bytes stream)
  (define-values (seed* seq*)
    (cond
      [(<= stream MAX-INTPTR)
       (values seed-bytes stream)]
      [else
       ;; Fold full-precision stream bits into the 256-bit seed via
       ;; SHA-256 and pass the low fixnum-safe bits as `seq*`.
       (values (sha256-bytes
                (bytes-append #"rktrandom-stream:"
                              seed-bytes
                              #":"
                              (string->bytes/utf-8 (number->string stream 16))))
               (bitwise-and stream #x3FFFFFFF))]))
  (rktrandom_init id state seed* 0 seq*)
  (make-rgen-struct alg id state))

(define (rgen-copy g)
  (unless (rgen? g) (raise-argument-error 'rgen-copy "rgen?" g))
  (define (copy-word-buf b p)
    (if (eq? b empty-word-buf)
        (values empty-word-buf BUF-SIZE)
        (values (bytes-copy b)
                (if (and (fixnum? p) (fx>= p 0) (fx<= p BUF-SIZE) (fx= 0 (fxand p 7)))
                    p
                    BUF-SIZE))))
  (define (copy-f64-buf v p)
    (if (eq? v empty-f64-buf)
        (values empty-f64-buf DBUF-LEN)
        (values (flvector-copy v)
                (if (and (fixnum? p) (fx>= p 0) (fx<= p DBUF-LEN))
                    p
                    DBUF-LEN))))
  (define state* (bytes-copy (rgen-state g)))
  (define-values (buf* pos*) (copy-word-buf (rgen-buf g) (rgen-pos g)))
  (define-values (ubuf* upos*) (copy-f64-buf (rgen-ubuf g) (rgen-upos g)))
  (define-values (nbuf* npos*) (copy-f64-buf (rgen-nbuf g) (rgen-npos g)))
  (define-values (ebuf* epos*) (copy-f64-buf (rgen-ebuf g) (rgen-epos g)))
  (rgen (rgen-alg g) (rgen-id g) state*
        buf* pos*
        ubuf* upos*
        nbuf* npos*
        ebuf* epos*))

;; ----------------------------------------
;; bulk fill

;; The fill primitives write `end - start` bytes at `start` of `bstr`
;; without a check of their own on Racket CS, so every exported
;; function that passes a caller's byte string and range checks them
;; here first.
(define (check-fill-range who g bstr start end)
  (unless (rgen? g) (raise-argument-error who "rgen?" g))
  (unless (and (bytes? bstr) (not (immutable? bstr)))
    (raise-argument-error who "(and/c bytes? (not/c immutable?))" bstr))
  (unless (exact-nonnegative-integer? start)
    (raise-argument-error who "exact-nonnegative-integer?" start))
  (unless (exact-nonnegative-integer? end)
    (raise-argument-error who "exact-nonnegative-integer?" end))
  (define len (bytes-length bstr))
  (unless (<= start len)
    (raise-range-error who "byte string" "starting " start bstr 0 len))
  (unless (<= start end len)
    (raise-range-error who "byte string" "ending " end bstr start len 0)))

(define (rgen-bytes! g bstr [start 0] [end (if (bytes? bstr) (bytes-length bstr) 0)])
  (check-fill-range 'rgen-bytes! g bstr start end)
  (rktrandom_fill (rgen-id g) (rgen-state g) bstr start end)
  (void))

(define (rgen-bytes g n)
  (unless (rgen? g) (raise-argument-error 'rgen-bytes "rgen?" g))
  (unless (exact-nonnegative-integer? n)
    (raise-argument-error 'rgen-bytes "exact-nonnegative-integer?" n))
  (define bs (make-bytes n))
  (rgen-bytes! g bs)
  bs)

;; ----------------------------------------
;; buffered scalar draws
;;
;; The word buffer is consumed in 8-byte steps; a refill is one C
;; call. The hot draws live inside `begin-encourage-inline`, so
;; cross-module call sites get the body inlined at compile time:
;; the call disappears, and for the flonum draws the compiler can
;; keep the result unboxed in the caller's floating-point context.
;; Fast paths are deliberately single-path (refill first, then an
;; unconditional read) -- a two-way join before the read would
;; defeat the unboxing.

;; Refill helpers fill the buffer BEFORE publishing it into `g`, so
;; `empty-word-buf` and `empty-f64-buf` remain unmodified and pointer
;; publication is store-store fenced before `pos` resets to 0.
(define (rgen-refill-words! g)
  (define cur (rgen-buf g))
  (define fresh? (eq? cur empty-word-buf))
  (define buf (if fresh? (make-bytes BUF-SIZE) cur))
  (rktrandom_fill (rgen-id g) (rgen-state g) buf 0 BUF-SIZE)
  (when fresh?
    (set-rgen-buf! g buf))
  (set-rgen-pos! g 0)
  0)

(define (rgen-refill-u! g)
  (define cur (rgen-ubuf g))
  (define fresh? (eq? cur empty-f64-buf))
  (define flv (if fresh? (make-flvector DBUF-LEN) cur))
  (define scratch (make-bytes (* DBUF-LEN 8)))
  (rgen-refill-f64! (rgen-id g) (rgen-state g) scratch flv)
  (when fresh?
    (set-rgen-ubuf! g flv))
  (set-rgen-upos! g 0)
  0)

(define (rgen-refill-n! g)
  (define cur (rgen-nbuf g))
  (define fresh? (eq? cur empty-f64-buf))
  (define flv (if fresh? (make-flvector DBUF-LEN) cur))
  (define scratch (make-bytes (* DBUF-LEN 8)))
  (rgen-refill-normal! (rgen-id g) (rgen-state g) scratch flv)
  (when fresh?
    (set-rgen-nbuf! g flv))
  (set-rgen-npos! g 0)
  0)

(define (rgen-refill-e! g)
  (define cur (rgen-ebuf g))
  (define fresh? (eq? cur empty-f64-buf))
  (define flv (if fresh? (make-flvector DBUF-LEN) cur))
  (define scratch (make-bytes (* DBUF-LEN 8)))
  (rgen-refill-exp! (rgen-id g) (rgen-state g) scratch flv)
  (when fresh?
    (set-rgen-ebuf! g flv))
  (set-rgen-epos! g 0)
  0)

;; Full 64-bit draw as an exact integer (allocates a bignum when the
;; top bits are set; prefer rgen-fixnum/rgen-real in hot code).
(define (rgen-u64 g)
  (unless (rgen? g) (raise-argument-error 'rgen-u64 "rgen?" g))
  (let* ([p0 (rgen-pos g)]
         [p (if (and (unsafe-fx>= p0 0)
                     (unsafe-fx<= p0 (- BUF-SIZE 8))
                     (unsafe-fx= 0 (unsafe-fxand p0 7)))
                p0
                (rgen-refill-words! g))]
         [buf (rgen-buf g)])
    (set-rgen-pos! g (unsafe-fx+ p 8))
    (define (b k) (unsafe-bytes-ref buf (unsafe-fx+ p k)))
    (bitwise-ior
     (unsafe-fxior (b 0)
                   (unsafe-fxior (unsafe-fxlshift (b 1) 8)
                                 (unsafe-fxior (unsafe-fxlshift (b 2) 16)
                                               (unsafe-fxlshift (b 3) 24))))
     (arithmetic-shift
      (unsafe-fxior (b 4)
                    (unsafe-fxior (unsafe-fxlshift (b 5) 8)
                                  (unsafe-fxior (unsafe-fxlshift (b 6) 16)
                                                (unsafe-fxlshift (b 7) 24))))
      32))))


(begin-encourage-inline

  ;; 56 uniform random bits as a nonnegative fixnum on 64-bit builds
  ;; (28 bits on 32-bit builds).
  (define (rgen-fixnum g)
    (unless (rgen? g) (raise-argument-error 'rgen-fixnum "rgen?" g))
    (let* ([p0 (rgen-pos g)]
           [p (if (and (unsafe-fx>= p0 0)
                       (unsafe-fx<= p0 (- BUF-SIZE 8))
                       (unsafe-fx= 0 (unsafe-fxand p0 7)))
                  p0
                  (rgen-refill-words! g))]
           [buf (rgen-buf g)])
      (set-rgen-pos! g (unsafe-fx+ p 8))
      (if WIDE-FIXNUM?
          (unsafe-fxior
           (unsafe-fxior (unsafe-bytes-ref buf p)
                         (unsafe-fxior (unsafe-fxlshift (unsafe-bytes-ref buf (unsafe-fx+ p 1)) 8)
                                       (unsafe-fxior (unsafe-fxlshift (unsafe-bytes-ref buf (unsafe-fx+ p 2)) 16)
                                                     (unsafe-fxlshift (unsafe-bytes-ref buf (unsafe-fx+ p 3)) 24))))
           (unsafe-fxior (unsafe-fxlshift (unsafe-bytes-ref buf (unsafe-fx+ p 4)) 32)
                         (unsafe-fxior (unsafe-fxlshift (unsafe-bytes-ref buf (unsafe-fx+ p 5)) 40)
                                       (unsafe-fxlshift (unsafe-bytes-ref buf (unsafe-fx+ p 6)) 48))))
          (unsafe-fxior (unsafe-bytes-ref buf p)
                        (unsafe-fxior (unsafe-fxlshift (unsafe-bytes-ref buf (unsafe-fx+ p 1)) 8)
                                      (unsafe-fxior (unsafe-fxlshift (unsafe-bytes-ref buf (unsafe-fx+ p 2)) 16)
                                                    (unsafe-fxlshift (unsafe-fxand (unsafe-bytes-ref buf (unsafe-fx+ p 3)) #xF) 24)))))))

  ;; 60 uniform random bits (internal; used by rgen-integer on 64-bit builds).
  (define (rgen-fixnum60 g)
    (let* ([p0 (rgen-pos g)]
           [p (if (and (unsafe-fx>= p0 0)
                       (unsafe-fx<= p0 (- BUF-SIZE 8))
                       (unsafe-fx= 0 (unsafe-fxand p0 7)))
                  p0
                  (rgen-refill-words! g))]
           [buf (rgen-buf g)])
      (set-rgen-pos! g (unsafe-fx+ p 8))
      (unsafe-fxior
       (unsafe-fxior
        (unsafe-fxior (unsafe-bytes-ref buf p)
                      (unsafe-fxior (unsafe-fxlshift (unsafe-bytes-ref buf (unsafe-fx+ p 1)) 8)
                                    (unsafe-fxior (unsafe-fxlshift (unsafe-bytes-ref buf (unsafe-fx+ p 2)) 16)
                                                  (unsafe-fxlshift (unsafe-bytes-ref buf (unsafe-fx+ p 3)) 24))))
        (unsafe-fxior (unsafe-fxlshift (unsafe-bytes-ref buf (unsafe-fx+ p 4)) 32)
                      (unsafe-fxior (unsafe-fxlshift (unsafe-bytes-ref buf (unsafe-fx+ p 5)) 40)
                                    (unsafe-fxlshift (unsafe-bytes-ref buf (unsafe-fx+ p 6)) 48))))
       (unsafe-fxlshift (unsafe-fxand (unsafe-bytes-ref buf (unsafe-fx+ p 7)) #xF) 56))))

  ;; Uniform [0,1) with 53 random bits, served unboxed from the
  ;; C-filled flvector buffer.
  (define (rgen-real g)
    (unless (rgen? g) (raise-argument-error 'rgen-real "rgen?" g))
    (let* ([p0 (rgen-upos g)]
           [p (if (and (unsafe-fx>= p0 0) (unsafe-fx< p0 DBUF-LEN))
                  p0
                  (rgen-refill-u! g))]
           [ubuf (rgen-ubuf g)])
      (set-rgen-upos! g (unsafe-fx+ p 1))
      (unsafe-flvector-ref ubuf p))))

;; Unbiased uniform integer in [0,n): masked rejection for n below
;; 2^60 on 64-bit builds (average < 2 draws), wide path otherwise.
(define (rgen-integer g n)
  (unless (rgen? g) (raise-argument-error 'rgen-integer "rgen?" 0 g n))
  (cond
    [(and WIDE-FIXNUM? (fixnum? n) (unsafe-fx<= n 1152921504606846975)) ; 2^60-1
     (unless (unsafe-fx> n 0)
       (raise-argument-error 'rgen-integer "exact-positive-integer?" 1 g n))
     (define k (integer-length (unsafe-fx- n 1)))
     (define mask
       (if (unsafe-fx= k 60)
           1152921504606846975
           (unsafe-fx- (unsafe-fxlshift 1 k) 1)))
     (let loop ()
       (define v (unsafe-fxand (rgen-fixnum60 g) mask))
       (if (unsafe-fx< v n) v (loop)))]
    [(and (exact-integer? n) (positive? n))
     ;; wide path: assemble ceil(bits/chunk) draws, reject
     (define chunk (if WIDE-FIXNUM? 56 28))
     (define bits (integer-length (- n 1)))
     (define bit-mask (- (arithmetic-shift 1 bits) 1))
     (let loop ()
       (define v (let build ([acc 0] [got 0])
                   (if (>= got bits)
                       (bitwise-and acc bit-mask)
                       (build (bitwise-ior (arithmetic-shift acc chunk) (rgen-fixnum g))
                              (+ got chunk)))))
       (if (< v n) v (loop)))]
    [else
     (raise-argument-error 'rgen-integer "exact-positive-integer?" 1 g n)]))

(begin-encourage-inline
  (define (rgen-boolean-fair g)
    (let* ([p0 (rgen-pos g)]
           [p (if (and (unsafe-fx>= p0 0)
                       (unsafe-fx<= p0 (- BUF-SIZE 8))
                       (unsafe-fx= 0 (unsafe-fxand p0 7)))
                  p0
                  (rgen-refill-words! g))]
           [buf (rgen-buf g)])
      (set-rgen-pos! g (unsafe-fx+ p 8))
      (unsafe-fx< (unsafe-fxand (unsafe-bytes-ref buf p) 1) 1)))

  (define rgen-boolean
    (case-lambda
      [(g)
       (unless (rgen? g) (raise-argument-error 'rgen-boolean "rgen?" g))
       (rgen-boolean-fair g)]
      [(g p)
       (unless (rgen? g) (raise-argument-error 'rgen-boolean "rgen?" 0 g p))
       (cond
         [(not p) (rgen-boolean-fair g)]
         [(real? p) (fl< (rgen-real g) (real->double-flonum p))]
         [else (raise-argument-error 'rgen-boolean "(or/c #f real?)" 1 g p)])])))

;; ----------------------------------------
;; fused distribution fills
;;
;; Whole vectors of variates in one C call: no per-element FFI, no
;; user-side composition. Byte-string variants write native-endian
;; doubles (or little-endian uint64s for the bounded fill) and are
;; the zero-copy fast path; the flvector/fxvector variants copy out
;; of an internal chunk with scaling fused into the copy loop.

(define (check-f64-span who start end)
  (unless (and (fixnum? start) (fixnum? end)
               (fx<= start end)
               (fx= 0 (fxand (fx- end start) 7)))
    (raise-arguments-error who "byte range must be nonempty-ok and a multiple of 8"
                           "start" start "end" end)))

(define (rgen-f64-bytes! g bstr [start 0] [end (if (bytes? bstr) (bytes-length bstr) 0)])
  (check-fill-range 'rgen-f64-bytes! g bstr start end)
  (check-f64-span 'rgen-f64-bytes! start end)
  (rktrandom_fill_f64 (rgen-id g) (rgen-state g) bstr start end)
  (void))

(define (rgen-normal-bytes! g bstr [start 0] [end (if (bytes? bstr) (bytes-length bstr) 0)])
  (check-fill-range 'rgen-normal-bytes! g bstr start end)
  (check-f64-span 'rgen-normal-bytes! start end)
  (rktrandom_fill_normal (rgen-id g) (rgen-state g) bstr start end)
  (void))

(define (rgen-exponential-bytes! g bstr [start 0] [end (if (bytes? bstr) (bytes-length bstr) 0)])
  (check-fill-range 'rgen-exponential-bytes! g bstr start end)
  (check-f64-span 'rgen-exponential-bytes! start end)
  (rktrandom_fill_exp (rgen-id g) (rgen-state g) bstr start end)
  (void))

(define (rgen-bounded-bytes! g bound bstr [start 0] [end (if (bytes? bstr) (bytes-length bstr) 0)])
  (check-fill-range 'rgen-bounded-bytes! g bstr start end)
  (check-f64-span 'rgen-bounded-bytes! start end)
  (unless (and (fixnum? bound) (fx> bound 0))
    (raise-argument-error 'rgen-bounded-bytes! "positive fixnum" bound))
  (rktrandom_fill_bounded (rgen-id g) (rgen-state g) bstr start end bound)
  (void))

;; Fills `flv` with variates; scaling (mu/sigma, rate) is fused into
;; the copy loop. Works through a bounded scratch chunk so peak extra
;; memory stays at 64 KB regardless of vector size.
(define SCRATCH-DOUBLES 8192)

(define (rgen-flvector! g flv
                        [dist 'uniform]
                        #:mu [mu 0.0] #:sigma [sigma 1.0] #:rate [rate 1.0])
  (unless (rgen? g) (raise-argument-error 'rgen-flvector! "rgen?" g))
  (unless (flvector? flv) (raise-argument-error 'rgen-flvector! "flvector?" flv))
  (unless (real? mu) (raise-argument-error 'rgen-flvector! "real?" mu))
  (unless (real? sigma) (raise-argument-error 'rgen-flvector! "real?" sigma))
  (unless (real? rate) (raise-argument-error 'rgen-flvector! "real?" rate))
  (define n (flvector-length flv))
  (define fill
    (case dist
      [(uniform) rktrandom_fill_f64]
      [(normal) rktrandom_fill_normal]
      [(exponential) rktrandom_fill_exp]
      [else (raise-argument-error 'rgen-flvector! "(or/c 'uniform 'normal 'exponential)" dist)]))
  (define mu* (real->double-flonum mu))
  (define sigma* (real->double-flonum sigma))
  (define inv-rate (fl/ 1.0 (real->double-flonum rate)))
  (define scratch (make-bytes (* 8 (min n SCRATCH-DOUBLES))))
  (define big? (system-big-endian?))
  (let loop ([done 0])
    (when (fx< done n)
      (define m (fxmin (fx- n done) SCRATCH-DOUBLES))
      (fill (rgen-id g) (rgen-state g) scratch 0 (fx* m 8))
      (for ([i (in-range m)])
        (define x (floating-point-bytes->real scratch big? (fx* i 8) (fx* (fx+ i 1) 8)))
        (unsafe-flvector-set!
         flv (fx+ done i)
         (case dist
           [(uniform) x]
           [(normal) (fl+ mu* (fl* sigma* x))]
           [else (fl* inv-rate x)])))
      (loop (fx+ done m))))
  (void))

(define (rgen-flvector g n
                       [dist 'uniform]
                       #:mu [mu 0.0] #:sigma [sigma 1.0] #:rate [rate 1.0])
  (unless (rgen? g) (raise-argument-error 'rgen-flvector "rgen?" g))
  (unless (exact-nonnegative-integer? n)
    (raise-argument-error 'rgen-flvector "exact-nonnegative-integer?" n))
  (unless (memq dist '(uniform normal exponential))
    (raise-argument-error 'rgen-flvector "(or/c 'uniform 'normal 'exponential)" dist))
  (unless (real? mu) (raise-argument-error 'rgen-flvector "real?" mu))
  (unless (real? sigma) (raise-argument-error 'rgen-flvector "real?" sigma))
  (unless (real? rate) (raise-argument-error 'rgen-flvector "real?" rate))
  (define flv (make-flvector n))
  (rgen-flvector! g flv dist #:mu mu #:sigma sigma #:rate rate)
  flv)

;; Uniform integers in [0,bound) as an fxvector; bound is limited to
;; 2^60-1 on 64-bit builds so every element reads back as a fixnum.
(define (rgen-fxvector g n bound)
  (unless (rgen? g) (raise-argument-error 'rgen-fxvector "rgen?" 0 g n bound))
  (unless (exact-nonnegative-integer? n)
    (raise-argument-error 'rgen-fxvector "exact-nonnegative-integer?" 1 g n bound))
  (unless (and (fixnum? bound) (fx> bound 0)
               (or (not WIDE-FIXNUM?) (fx<= bound 1152921504606846975)))
    (raise-argument-error 'rgen-fxvector "positive fixnum < 2^60" 2 g n bound))
  (define fxv (make-fxvector n))
  (define scratch (make-bytes (* 8 (min n SCRATCH-DOUBLES))))
  (let loop ([done 0])
    (when (fx< done n)
      (define m (fxmin (fx- n done) SCRATCH-DOUBLES))
      (rktrandom_fill_bounded (rgen-id g) (rgen-state g) scratch 0 (fx* m 8) bound)
      (for ([i (in-range m)])
        (define base (fx* i 8))
        (unsafe-fxvector-set!
         fxv (fx+ done i)
         (if WIDE-FIXNUM?
             (unsafe-fxior
              (unsafe-fxior (unsafe-bytes-ref scratch base)
                            (unsafe-fxior (unsafe-fxlshift (unsafe-bytes-ref scratch (fx+ base 1)) 8)
                                          (unsafe-fxior (unsafe-fxlshift (unsafe-bytes-ref scratch (fx+ base 2)) 16)
                                                        (unsafe-fxlshift (unsafe-bytes-ref scratch (fx+ base 3)) 24))))
              (unsafe-fxior (unsafe-fxlshift (unsafe-bytes-ref scratch (fx+ base 4)) 32)
                            (unsafe-fxior (unsafe-fxlshift (unsafe-bytes-ref scratch (fx+ base 5)) 40)
                                          (unsafe-fxior (unsafe-fxlshift (unsafe-bytes-ref scratch (fx+ base 6)) 48)
                                                        (unsafe-fxlshift (unsafe-bytes-ref scratch (fx+ base 7)) 56)))))
             (unsafe-fxior (unsafe-bytes-ref scratch base)
                           (unsafe-fxior (unsafe-fxlshift (unsafe-bytes-ref scratch (fx+ base 1)) 8)
                                         (unsafe-fxior (unsafe-fxlshift (unsafe-bytes-ref scratch (fx+ base 2)) 16)
                                                       (unsafe-fxlshift (unsafe-bytes-ref scratch (fx+ base 3)) 24)))))))
      (loop (fx+ done m))))
  fxv)

;; ----------------------------------------
;; buffered scalar variates

(begin-encourage-inline
  (define (rgen-normal-raw g)
    (let* ([p0 (rgen-npos g)]
           [p (if (and (unsafe-fx>= p0 0) (unsafe-fx< p0 DBUF-LEN))
                  p0
                  (rgen-refill-n! g))]
           [nbuf (rgen-nbuf g)])
      (set-rgen-npos! g (unsafe-fx+ p 1))
      (unsafe-flvector-ref nbuf p)))

  (define rgen-normal
    (case-lambda
      [(g)
       (unless (rgen? g) (raise-argument-error 'rgen-normal "rgen?" g))
       (rgen-normal-raw g)]
      [(g mu)
       (unless (rgen? g) (raise-argument-error 'rgen-normal "rgen?" 0 g mu))
       (unless (real? mu) (raise-argument-error 'rgen-normal "real?" 1 g mu))
       (fl+ (real->double-flonum mu) (rgen-normal-raw g))]
      [(g mu sigma)
       (unless (rgen? g) (raise-argument-error 'rgen-normal "rgen?" 0 g mu sigma))
       (unless (real? mu) (raise-argument-error 'rgen-normal "real?" 1 g mu sigma))
       (unless (real? sigma) (raise-argument-error 'rgen-normal "real?" 2 g mu sigma))
       (fl+ (real->double-flonum mu)
            (fl* (real->double-flonum sigma) (rgen-normal-raw g)))]))

  (define (rgen-exponential-raw g)
    (let* ([p0 (rgen-epos g)]
           [p (if (and (unsafe-fx>= p0 0) (unsafe-fx< p0 DBUF-LEN))
                  p0
                  (rgen-refill-e! g))]
           [ebuf (rgen-ebuf g)])
      (set-rgen-epos! g (unsafe-fx+ p 1))
      (unsafe-flvector-ref ebuf p)))

  (define rgen-exponential
    (case-lambda
      [(g)
       (unless (rgen? g) (raise-argument-error 'rgen-exponential "rgen?" g))
       (rgen-exponential-raw g)]
      [(g rate)
       (unless (rgen? g) (raise-argument-error 'rgen-exponential "rgen?" 0 g rate))
       (unless (real? rate) (raise-argument-error 'rgen-exponential "real?" 1 g rate))
       (fl/ (rgen-exponential-raw g) (real->double-flonum rate))])))

;; ----------------------------------------
;; substreams

(define (do-rgen-jump! who g)
  (unless (= 1 (rktrandom_jump (rgen-id g) (rgen-state g)))
    (raise-arguments-error who "generator has no jump function"
                           "algorithm" (rgen-alg g)))
  (rgen-drop-buffers! g))

(define (rgen-jump! g)
  (unless (rgen? g) (raise-argument-error 'rgen-jump! "rgen?" g))
  (do-rgen-jump! 'rgen-jump! g)
  (void))

(define (rgen-long-jump! g)
  (unless (rgen? g) (raise-argument-error 'rgen-long-jump! "rgen?" g))
  (unless (= 1 (rktrandom_long_jump (rgen-id g) (rgen-state g)))
    (raise-arguments-error 'rgen-long-jump! "generator has no long-jump function"
                           "algorithm" (rgen-alg g)))
  (rgen-drop-buffers! g)
  (void))

;; Returns a new generator whose stream is separated from g's by one
;; jump, advancing g past the region the child will use.
(define (rgen-fork g)
  (unless (rgen? g) (raise-argument-error 'rgen-fork "rgen?" g))
  ;; the child restarts from the current state (buffered draws are
  ;; dropped, per the chunk semantics), so there is no need to copy
  ;; the parent's buffers
  (define child (make-rgen-struct (rgen-alg g) (rgen-id g)
                                  (bytes-copy (rgen-state g))))
  (do-rgen-jump! 'rgen-fork g)
  child)

;; ----------------------------------------
;; per-thread default generator
;;
;; Generators are not thread-safe, so the default is one lazily
;; created, OS-entropy-seeded generator per thread (and hence per
;; place); it is not preserved across `thread` creation.

(define current-rgen-cell (make-thread-cell #f #f))

(define (current-rgen)
  (or (thread-cell-ref current-rgen-cell)
      (let ([g (make-rgen)])
        (thread-cell-set! current-rgen-cell g)
        g)))

;; ----------------------------------------
;; collection operations

(define (rgen-shuffle! g vec)
  (unless (rgen? g) (raise-argument-error 'rgen-shuffle! "rgen?" 0 g vec))
  (unless (and (vector? vec) (not (immutable? vec)))
    (raise-argument-error 'rgen-shuffle! "(and/c vector? (not/c immutable?))" 1 g vec))
  (define n (vector-length vec))
  (let loop ([i (- n 1)])
    (when (> i 0)
      (define j (rgen-integer g (+ i 1)))
      (define tmp (vector-ref vec i))
      (vector-set! vec i (vector-ref vec j))
      (vector-set! vec j tmp)
      (loop (- i 1))))
  (void))

(define (rgen-shuffle g lst)
  (unless (rgen? g) (raise-argument-error 'rgen-shuffle "rgen?" 0 g lst))
  (unless (list? lst) (raise-argument-error 'rgen-shuffle "list?" 1 g lst))
  (define vec (list->vector lst))
  (rgen-shuffle! g vec)
  (vector->list vec))

(define (rgen-ref g seq)
  (unless (rgen? g) (raise-argument-error 'rgen-ref "rgen?" 0 g seq))
  (cond
    [(vector? seq)
     (define n (vector-length seq))
     (when (zero? n)
       (raise-argument-error 'rgen-ref "non-empty vector" 1 g seq))
     (vector-ref seq (rgen-integer g n))]
    [(list? seq)
     (when (null? seq)
       (raise-argument-error 'rgen-ref "non-empty list" 1 g seq))
     (list-ref seq (rgen-integer g (length seq)))]
    [(bytes? seq)
     (define n (bytes-length seq))
     (when (zero? n)
       (raise-argument-error 'rgen-ref "non-empty byte string" 1 g seq))
     (bytes-ref seq (rgen-integer g n))]
    [(string? seq)
     (define n (string-length seq))
     (when (zero? n)
       (raise-argument-error 'rgen-ref "non-empty string" 1 g seq))
     (string-ref seq (rgen-integer g n))]
    [else (raise-argument-error 'rgen-ref "(or/c vector? list? bytes? string?)" 1 g seq)]))

;; Draws an index with probability proportional to weights (a vector
;; of nonnegative reals).
(define (rgen-weighted-index g weights)
  (unless (rgen? g) (raise-argument-error 'rgen-weighted-index "rgen?" 0 g weights))
  (unless (vector? weights)
    (raise-argument-error 'rgen-weighted-index "(vectorof (>=/c 0))" 1 g weights))
  (define n (vector-length weights))
  (when (zero? n)
    (raise-argument-error 'rgen-weighted-index "non-empty vector" 1 g weights))
  (define total
    (for/fold ([acc 0.0]) ([w (in-vector weights)])
      (unless (and (real? w) (>= w 0))
        (raise-argument-error 'rgen-weighted-index "(vectorof (>=/c 0))" 1 g weights))
      (fl+ acc (real->double-flonum w))))
  (define x (fl* (rgen-real g) total))
  (let loop ([i 0] [acc 0.0])
    (define acc* (fl+ acc (real->double-flonum (vector-ref weights i))))
    (if (or (fl< x acc*) (= i (- n 1)))
        i
        (loop (+ i 1) acc*))))
