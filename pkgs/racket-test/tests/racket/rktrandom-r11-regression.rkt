#lang racket/base

;; Regression tests for r11-rktrandom F2-F5 across CS and BC:
;; - F2: Philox4x64 rgen-fork / rgen-jump! must not overlap buffered block words (up to 24 bytes)
;; - F3: Large integer seeds (2^200 vs 2^201, >= 2^256, negative seeds), 32-byte seeds
;;       differing in bytes 24..31, and wide #:stream selectors must not drop bits
;; - F4: Concurrent green threads, parallel threads, and futures sharing an rgen (including
;;       rgen-copy, rgen-fork, scalar draws, and distribution fills) must remain memory-safe
;;       and type-safe (never segfaulting with invalid memory reference or returning +nan.0)
;; - F5: (rgen-boolean g #f) must work as documented (fair coin), and invalid arguments
;;       across rgen procedures must raise clean contract errors named for the called export

(require racket/random/generator
         racket/flonum
         racket/fixnum
         racket/future
         rackunit)

(define (assert cond-val msg . args)
  (check-true (and cond-val #t) (apply format msg args)))

(define (assert-contract-exn expected-who thunk)
  (define prefix (format "^~a: contract violation" expected-who))
  (with-handlers ([exn:fail:contract?
                   (lambda (e)
                     (assert (regexp-match? (regexp prefix) (exn-message e))
                             "expected error from ~a, got: ~a"
                             expected-who (exn-message e)))])
    (thunk)
    (fail (format "expected contract exception from ~a, but call succeeded" expected-who))))

(when rktrandom-available?
  ;; ------------------------------------------------------------
  ;; [1/5] F2: Philox4x64 rgen-fork & rgen-jump! non-overlap
  ;; ------------------------------------------------------------
  (printf "[1/5] Checking F2: Philox4x64 rgen-fork and rgen-jump! buffered-word non-overlap...\n")
  (for ([prefix-len (in-list '(1 7 8 9 15 16 23 24 25 31 32 40))])
    ;; Test bulk bytes draw (leaves PHILOX_POS in 1, 2, 3, or 4) followed by rgen-fork
    (define g (make-rgen 101 #:algorithm 'philox4x64))
    (define ref-g (make-rgen 101 #:algorithm 'philox4x64))
    (void (rgen-bytes g prefix-len))
    (void (rgen-bytes ref-g prefix-len))

    (define c1 (rgen-fork g))
    (define c2 (rgen-fork g))

    ;; c1 must seamlessly continue ref-g's stream from right after prefix-len
    (define c1-out (rgen-bytes c1 64))
    (define ref-out (rgen-bytes ref-g 64))
    (assert (equal? c1-out ref-out)
            "philox child stream diverged after ~a-byte prefix" prefix-len)

    ;; Parent g and second child c2 must share ZERO 8-byte blocks or 24-byte prefixes with c1 or each other
    (define g-out (rgen-bytes g 64))
    (define c2-out (rgen-bytes c2 64))
    (assert (not (equal? (subbytes g-out 0 8) (subbytes c1-out 0 8)))
            "philox parent overlapped c1 in first 8 bytes after ~a-byte prefix" prefix-len)
    (assert (not (equal? (subbytes g-out 0 24) (subbytes c1-out 0 24)))
            "philox parent overlapped c1 in first 24 bytes after ~a-byte prefix" prefix-len)
    (assert (not (equal? (subbytes c2-out 0 8) (subbytes c1-out 0 8)))
            "philox c2 overlapped c1 in first 8 bytes after ~a-byte prefix" prefix-len)
    (assert (not (equal? (subbytes g-out 0 8) (subbytes c2-out 0 8)))
            "philox parent overlapped c2 in first 8 bytes after ~a-byte prefix" prefix-len))

  ;; Also check rgen-f64-bytes! (1 double = 1 Philox word, PHILOX_POS = 1) + rgen-jump!
  (let ([g1 (make-rgen 77 #:algorithm 'philox4x64)]
        [g2 (make-rgen 77 #:algorithm 'philox4x64)])
    (rgen-f64-bytes! g1 (make-bytes 8)) ; consumes 1 word of block 1, leaves 3 words buffered
    (rgen-f64-bytes! g2 (make-bytes 32)) ; consumes all 4 words of block 1, leaves PHILOX_POS = 4
    (rgen-jump! g1)
    (rgen-jump! g2)
    ;; Both were on counter block 1 before jump, so jumping by 2^64 blocks lands both on [1, 1, 0, 0]
    ;; with empty buffer -> identical post-jump streams!
    (assert (equal? (rgen-bytes g1 64) (rgen-bytes g2 64))
            "philox rgen-jump! after partial block did not match jump after full block"))

  ;; ------------------------------------------------------------
  ;; [2/5] F3: Full-width seeding across all algorithms
  ;; ------------------------------------------------------------
  (printf "[2/5] Checking F3: 256-bit / bignum seeds and wide streams across all 6 algorithms...\n")
  (for ([alg (in-list (rgen-algorithms))])
    (define (sample seed [stream 0])
      (define g (make-rgen seed #:algorithm alg #:stream stream))
      (for/list ([i (in-range 4)]) (rgen-u64 g)))

    ;; 2^200 vs 2^201 (bits 192..255, i.e., sd[3])
    (assert (not (equal? (sample (expt 2 200)) (sample (expt 2 201))))
            "~a dropped seed bits at 2^200 vs 2^201" alg)

    ;; Seeds >= 2^256 (bignums beyond 32 bytes)
    (assert (not (equal? (sample (expt 2 300)) (sample (expt 2 301))))
            "~a dropped seed bits at 2^300 vs 2^301" alg)
    (assert (not (equal? (sample (expt 2 256)) (sample 0)))
            "~a collided 2^256 with 0" alg)

    ;; Negative seeds including -2^255
    (assert (not (equal? (sample (- (expt 2 255))) (sample (expt 2 256))))
            "~a collided -2^255 with 2^256" alg)
    (assert (not (equal? (sample (- (expt 2 255))) (sample (expt 2 255))))
            "~a collided -2^255 with +2^255" alg)
    (assert (not (equal? (sample -1) (sample 1)))
            "~a collided -1 with +1" alg)

    ;; 32-byte seeds differing only in the last 8 bytes (bytes 24..31)
    (define b1 (make-bytes 32 0))
    (define b2 (make-bytes 32 0))
    (bytes-set! b1 25 1)
    (bytes-set! b2 25 2)
    (assert (not (equal? (sample b1) (sample b2)))
            "~a ignored bytes 24..31 of 32-byte seed" alg)

    ;; Wide #:stream values (bit 63 and >= 2^128)
    (assert (not (equal? (sample 1 (expt 2 63)) (sample 1 0)))
            "~a ignored stream bit 63" alg)
    (assert (not (equal? (sample 1 (expt 2 140)) (sample 1 (expt 2 141))))
            "~a dropped stream bits above 2^128" alg))

  ;; ------------------------------------------------------------
  ;; [3/5] F4: Memory & value safety under parallel threads & futures
  ;; ------------------------------------------------------------
  (printf "[3/5] Checking F4: Concurrent parallel threads & futures sharing generators...\n")
  ;; 3a. Futures sharing fresh generators (previously produced +nan.0 in rgen-real!)
  (for ([round (in-range 250)])
    (define g (make-rgen round))
    (define fs
      (for/list ([k (in-range 4)])
        (future
         (lambda ()
           (for ([i (in-range 1500)])
             (define fx (rgen-fixnum g))
             (define u (rgen-real g))
             (define nrm (rgen-normal g))
             (define ex (rgen-exponential g))
             (define b (rgen-boolean g))
             (unless (and (fixnum? fx) (>= fx 0)
                          (flonum? u) (fl>= u 0.0) (fl< u 1.0)
                          (flonum? nrm) (not (fl= nrm +nan.0))
                          (flonum? ex) (fl>= ex 0.0) (not (fl= ex +nan.0))
                          (boolean? b))
               (error 'f4-futures
                      (format "corrupted draw: fx=~s u=~s nrm=~s ex=~s b=~s"
                              fx u nrm ex b))))))))
    (for-each touch fs))

  ;; 3b. Parallel OS threads sharing fresh generators + concurrent rgen-copy / rgen-fork / rgen-jump!
  (let ()
    (define pool (make-parallel-thread-pool 4))
    (define shared-g (box (make-rgen 0)))
    (define stop? (box #f))
    (define err-box (box #f))
    (define (record-err! e) (set-box! err-box e))

    (define workers
      (list
       (thread #:pool pool
               (lambda ()
                 (with-handlers ([exn? record-err!])
                   (let loop ()
                     (unless (unbox stop?)
                       (define g (unbox shared-g))
                       (define u (rgen-real g))
                       (unless (and (flonum? u) (fl>= u 0.0) (fl< u 1.0))
                         (error 'f4-parallel (format "bad real ~s" u)))
                       (void (rgen-fixnum g))
                       (void (rgen-u64 g))
                       (void (rgen-normal g))
                       (void (rgen-exponential g))
                       (void (rgen-boolean g))
                       (loop))))))
       (thread #:pool pool
               (lambda ()
                 (with-handlers ([exn? record-err!])
                   (let loop ()
                     (unless (unbox stop?)
                       (define c (rgen-copy (unbox shared-g)))
                       (define u (rgen-real c))
                       (unless (and (flonum? u) (fl>= u 0.0) (fl< u 1.0))
                         (error 'f4-copy (format "bad copied real ~s" u)))
                       (void (rgen-fixnum c))
                       (void (rgen-normal c))
                       (void (rgen-exponential c))
                       (loop))))))
       (thread #:pool pool
               (lambda ()
                 (with-handlers ([exn? record-err!])
                   (let loop ([n 0])
                     (unless (unbox stop?)
                       (define g (unbox shared-g))
                       (when (zero? (modulo n 8))
                         (rgen-jump! g))
                       (define f (rgen-fork g))
                       (void (rgen-fixnum f))
                       (define u (rgen-real f))
                       (unless (and (flonum? u) (fl>= u 0.0) (fl< u 1.0))
                         (error 'f4-fork (format "bad forked real ~s" u)))
                       (loop (add1 n)))))))))

    (for ([i (in-range 1 8000)] #:unless (unbox err-box))
      (set-box! shared-g (make-rgen i)))

    (set-box! stop? #t)
    (for-each thread-wait workers)
    (parallel-thread-pool-close pool)
    (when (unbox err-box)
      (raise (unbox err-box))))

  ;; ------------------------------------------------------------
  ;; [4/5] F5: rgen-boolean with #f and real probabilities
  ;; ------------------------------------------------------------
  (printf "[4/5] Checking F5: (rgen-boolean g #f) and probability contract checks...\n")
  (let ([g1 (make-rgen 555)]
        [g2 (make-rgen 555)])
    ;; (rgen-boolean g #f) must behave identically to (rgen-boolean g)
    (define seq1 (for/list ([i (in-range 256)]) (rgen-boolean g1)))
    (define seq2 (for/list ([i (in-range 256)]) (rgen-boolean g2 #f)))
    (assert (equal? seq1 seq2)
            "(rgen-boolean g #f) did not match (rgen-boolean g)")
    (assert (and (member #t seq2) (member #f seq2))
            "(rgen-boolean g #f) did not produce both #t and #f")

    ;; Extreme and biased probabilities
    (for ([i (in-range 64)])
      (assert (eq? #f (rgen-boolean g1 0.0)) "p=0.0 returned #t")
      (assert (eq? #t (rgen-boolean g1 1.0)) "p=1.0 returned #f"))
    (define trues
      (for/sum ([i (in-range 10000)])
        (if (rgen-boolean g1 0.25) 1 0)))
    (assert (< 2100 trues 2900) "p=0.25 count out of expected range: ~a" trues))

  ;; ------------------------------------------------------------
  ;; [5/5] Boundary & argument-check hygiene across rgen exports
  ;; ------------------------------------------------------------
  (printf "[5/5] Checking argument validation and 60-bit bound edge cases...\n")
  (let ([g (make-rgen 888)])
    ;; Near-2^60 fixnum bounds in rgen-integer (tests k=60 mask without fixnum overflow)
    (for ([bound (in-list (list 1
                                (expt 2 59)
                                (add1 (expt 2 59))
                                (sub1 (expt 2 60))
                                (expt 2 60)
                                (add1 (expt 2 60))))])
      (for ([i (in-range 32)])
        (define v (rgen-integer g bound))
        (assert (and (exact-nonnegative-integer? v) (< v bound))
                "rgen-integer out of [0, ~a): ~a" bound v)))

    ;; Clean contract errors with public procedure names
    (assert-contract-exn 'rgen-algorithm (lambda () (rgen-algorithm 'bad)))
    (assert-contract-exn 'rgen-copy (lambda () (rgen-copy 'bad)))
    (assert-contract-exn 'rgen-u64 (lambda () (rgen-u64 'bad)))
    (assert-contract-exn 'rgen-fixnum (lambda () (rgen-fixnum 'bad)))
    (assert-contract-exn 'rgen-integer (lambda () (rgen-integer 'bad 10)))
    (assert-contract-exn 'rgen-real (lambda () (rgen-real 'bad)))
    (assert-contract-exn 'rgen-boolean (lambda () (rgen-boolean 'bad)))
    (assert-contract-exn 'rgen-boolean (lambda () (rgen-boolean g 'not-a-prob)))
    (assert-contract-exn 'rgen-normal (lambda () (rgen-normal 'bad)))
    (assert-contract-exn 'rgen-exponential (lambda () (rgen-exponential 'bad)))
    (assert-contract-exn 'rgen-flvector! (lambda () (rgen-flvector! 'bad (flvector))))
    (assert-contract-exn 'rgen-flvector (lambda () (rgen-flvector 'bad 0)))
    (assert-contract-exn 'rgen-fxvector (lambda () (rgen-fxvector 'bad 0 5)))
    (assert-contract-exn 'rgen-jump! (lambda () (rgen-jump! 'bad)))
    (assert-contract-exn 'rgen-long-jump! (lambda () (rgen-long-jump! 'bad)))
    (assert-contract-exn 'rgen-fork (lambda () (rgen-fork 'bad)))
    (assert-contract-exn 'rgen-shuffle! (lambda () (rgen-shuffle! 'bad (vector 1))))
    (assert-contract-exn 'rgen-shuffle! (lambda () (rgen-shuffle! g #(1))))
    (assert-contract-exn 'rgen-shuffle (lambda () (rgen-shuffle 'bad '())))
    (assert-contract-exn 'rgen-ref (lambda () (rgen-ref 'bad #(1))))
    (assert-contract-exn 'rgen-ref (lambda () (rgen-ref g #())))
    (assert-contract-exn 'rgen-weighted-index (lambda () (rgen-weighted-index 'bad #(1.0))))
    (with-handlers ([exn:fail:contract?
                     (lambda (e)
                       (assert (regexp-match? #rx"^rgen-fork: generator has no jump function"
                                              (exn-message e))
                               "expected rgen-fork error on sfc64, got: ~a"
                               (exn-message e)))])
      (rgen-fork (make-rgen 1 #:algorithm 'sfc64))
      (error 'rktrandom-r11-regression "expected rgen-fork on sfc64 to fail")))

  (displayln "All 5 r11-rktrandom regression checks passed!"))

(module+ test
  (module config info
    (define timeout 300)))
