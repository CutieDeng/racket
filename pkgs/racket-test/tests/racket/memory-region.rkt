#lang racket/base
;; Memory regions (`make-memory-region-custodian`): memory that a
;; region's threads and futures allocate is counted where it was
;; allocated, collections keep it there, and `current-memory-use`
;; reports it without a collection.

(require racket/future)

(define MB (* 1024 1024))
(define errors 0)

(define (gc!) (collect-garbage) (collect-garbage))

(define-syntax-rule (check what expr)
  (unless expr
    (set! errors (add1 errors))
    (eprintf "FAIL: ~a: ~s\n" what 'expr)))

(define (mb n) (/ (round (* 10 (/ n MB))) 10.0))

;; `n` vectors of 128 words (1 KB each on 64-bit), kept
(define (allocate-kb n)
  (for/list ([i n]) (make-vector 128 i)))

(define (in-thread c thunk)
  (define result #f)
  (thread-wait (parameterize ([current-custodian c])
                 (thread (lambda () (set! result (thunk))))))
  result)

(define word-bytes (if (fixnum? (expt 2 40)) 8 4))
(define vector-kb (/ (* 129 word-bytes) 1024))

;; ----------------------------------------
;; A thread's allocation is counted in its custodian's region, and the
;; count follows the live data across collections

(let ()
  (define c (make-memory-region-custodian))
  (check "fresh region is empty" (< (current-memory-use c) MB))
  (define data (in-thread c (lambda () (allocate-kb 10240))))
  (define data-bytes (* 10240 vector-kb 1024))
  (define after (current-memory-use c))
  (check "allocation counted" (>= after data-bytes))
  (check "allocation counted closely" (< after (* 1.3 data-bytes)))
  (gc!)
  (define after-gc (current-memory-use c))
  (check "live data stays in its region" (>= after-gc data-bytes))
  (check "live data stays in its region closely" (< after-gc (* 1.1 data-bytes)))
  (check "data intact" (for/and ([v (in-list data)] [i (in-naturals)])
                         (eqv? (vector-ref v 127) i)))
  (set! data #f)
  (gc!)
  (check "dropped data leaves its region" (< (current-memory-use c) MB))
  (custodian-shutdown-all c))

;; ----------------------------------------
;; Subordinate custodians share the region, unless they have their own,
;; which counts toward the parent's total

(let ()
  (define c (make-memory-region-custodian))
  (define sub (make-custodian c))
  (define own (make-memory-region-custodian c))
  (define d1 (in-thread sub (lambda () (allocate-kb 4096))))
  (define d2 (in-thread own (lambda () (allocate-kb 2048))))
  (gc!)
  (define d1-bytes (* 4096 vector-kb 1024))
  (define d2-bytes (* 2048 vector-kb 1024))
  (define own-use (current-memory-use own))
  (define c-use (current-memory-use c))
  (check "own region counts its own" (and (>= own-use d2-bytes) (< own-use (* 1.1 d2-bytes))))
  (check "parent counts both" (and (>= c-use (+ d1-bytes d2-bytes))
                                   (< c-use (* 1.1 (+ d1-bytes d2-bytes)))))
  (check "data intact" (and (= (length d1) 4096) (= (length d2) 2048)))
  (custodian-shutdown-all c))

;; ----------------------------------------
;; Threads of several regions that take turns on the scheduler each get
;; their own allocation counted

(let ()
  (define cs (for/list ([i 4]) (make-memory-region-custodian)))
  (define results (make-vector 4 #f))
  (define ts
    (for/list ([c (in-list cs)] [j (in-naturals)])
      (parameterize ([current-custodian c])
        (thread (lambda ()
                  (vector-set! results j
                               (for/fold ([l '()]) ([i 100000])
                                 (when (zero? (modulo i 1000)) (sleep 0))
                                 (cons i l))))))))
  (for-each thread-wait ts)
  (gc!)
  (define pair-bytes (* 100000 2 word-bytes))
  (for ([c (in-list cs)] [j (in-naturals)])
    (define use (current-memory-use c))
    (check (format "interleaved region ~a" j)
           (and (>= use pair-bytes) (< use (* 1.2 pair-bytes))))
    (check "list intact" (= (length (vector-ref results j)) 100000)))
  (for-each custodian-shutdown-all cs))

;; ----------------------------------------
;; Data that another custodian's thread keeps alive stays where it was
;; allocated

(let ()
  (define c (make-memory-region-custodian))
  (define data (in-thread c (lambda () (allocate-kb 4096))))
  (custodian-shutdown-all c)
  (gc!)
  (check "data kept by others stays in the region"
         (>= (current-memory-use c) (* 4096 vector-kb 1024)))
  (check "data intact" (= (length data) 4096)))

;; ----------------------------------------
;; Futures and parallel threads allocate in the region of their
;; custodian, whether a future runs in a worker or when touched

(let ()
  (define c (make-memory-region-custodian))
  (define v (in-thread c (lambda ()
                           (touch (future (lambda () (make-vector (* 1024 1024) 0)))))))
  (gc!)
  (check "future's allocation counted" (>= (current-memory-use c) (* 1024 1024 word-bytes)))
  (check "future's result" (= (vector-length v) (* 1024 1024)))
  (custodian-shutdown-all c))

(let ()
  (define c (make-memory-region-custodian))
  (define result #f)
  (thread-wait (parameterize ([current-custodian c])
                 (thread #:pool 'own
                         (lambda () (set! result (allocate-kb 4096))))))
  (gc!)
  (check "parallel thread's allocation counted"
         (>= (current-memory-use c) (* 4096 vector-kb 1024)))
  (check "parallel thread's result" (= (length result) 4096))
  (custodian-shutdown-all c))

;; ----------------------------------------
;; Ordinary custodians are not affected

(let ()
  (define c (make-custodian))
  (define data (in-thread c (lambda () (allocate-kb 1024))))
  (check "ordinary custodian" (exact-nonnegative-integer? (current-memory-use c)))
  (check "data intact" (= (length data) 1024)))

(when (positive? errors)
  (error 'memory-region "~a failures" errors))
(printf "memory-region: all tests passed\n")
