#lang racket/base

(module+ test
  (require rackunit
           racket/intset
           racket/ipmap
           racket/list
           racket/port)

  ;; ------------------------------------------------------------
  ;; 1. Argument & container contract checks (M4) + empty sequence
  ;; ------------------------------------------------------------
  (test-case "intset empty sequence"
    (check-equal? (for/list ([x intset-empty]) x) '())
    (check-equal? (for/list ([x (in-intset intset-empty)]) x) '()))

  (test-case "intset container, key, and procedure checks"
    (check-exn exn:fail:contract? (lambda () (intset-empty? 'foo)))
    (check-exn exn:fail:contract? (lambda () (intset-member? 'foo 3)))
    (check-exn exn:fail:contract? (lambda () (intset-add 'foo 3)))
    (check-exn exn:fail:contract? (lambda () (intset-remove 'foo 3)))
    (check-exn exn:fail:contract? (lambda () (intset-union 'foo 'foo)))
    (check-exn exn:fail:contract? (lambda () (intset-union 'foo intset-empty)))
    (check-exn exn:fail:contract? (lambda () (intset-union intset-empty 'foo)))
    (check-exn exn:fail:contract? (lambda () (intset-union* 'foo)))
    (check-exn exn:fail:contract? (lambda () (intset-union* (intset 1) 'foo)))
    (check-exn exn:fail:contract? (lambda () (intset-intersect 'foo 'foo)))
    (check-exn exn:fail:contract? (lambda () (intset-intersect 'foo intset-empty)))
    (check-exn exn:fail:contract? (lambda () (intset-intersect (intset 1) 'foo)))
    (check-exn exn:fail:contract? (lambda () (intset-difference 'foo 'foo)))
    (check-exn exn:fail:contract? (lambda () (intset-difference (intset 1) 'foo)))
    (check-exn exn:fail:contract? (lambda () (intset-subset? 'foo 'foo)))
    (check-exn exn:fail:contract? (lambda () (intset-subset? intset-empty 'foo)))
    (check-exn exn:fail:contract? (lambda () (intset-subset? (intset 1) 'foo)))
    (check-exn exn:fail:contract? (lambda () (intset-count 'foo)))
    (check-exn exn:fail:contract? (lambda () (intset-min 'foo)))
    (check-exn exn:fail:contract? (lambda () (intset-max 'foo)))
    (check-exn exn:fail:contract? (lambda () (intset->list 'foo)))
    (check-exn exn:fail:contract? (lambda () (in-intset 'foo)))
    (check-exn exn:fail:contract? (lambda () (intset-foldr 'foo cons '())))
    (check-exn exn:fail:contract? (lambda () (intset-foldl 'foo cons '())))
    (check-exn exn:fail:contract? (lambda () (intset-foldr intset-empty 'not-proc '())))
    (check-exn exn:fail:contract? (lambda () (intset-foldr intset-empty (lambda (x) x) '())))
    (check-exn exn:fail:contract? (lambda () (intset-foldl intset-empty 'not-proc '())))
    (check-exn exn:fail:contract? (lambda () (intset-foldl intset-empty (lambda (x) x) '())))
    (check-exn exn:fail:contract? (lambda () (list->intset 'not-a-list)))
    (check-exn exn:fail:contract? (lambda () (list->intset '(1 -2 3))))
    (check-exn exn:fail:contract? (lambda () (intset 1 'bad)))
    (check-exn exn:fail:contract? (lambda () (intset -1))))

  (test-case "ipmap container, key, and procedure checks"
    (check-exn exn:fail:contract? (lambda () (ipmap-empty? 'foo)))
    (check-exn exn:fail:contract? (lambda () (ipmap-ref 'foo 1 'none)))
    (check-exn exn:fail:contract? (lambda () (ipmap-has-key? 'foo 1)))
    (check-exn exn:fail:contract? (lambda () (ipmap-set 'foo 1 'a)))
    (check-exn exn:fail:contract? (lambda () (ipmap-set/absent 'foo 1 'a)))
    (check-exn exn:fail:contract? (lambda () (ipmap-remove 'foo 1)))
    (check-exn exn:fail:contract? (lambda () (ipmap-update 'foo 1 add1 0)))
    (check-exn exn:fail:contract? (lambda () (ipmap-count 'foo)))
    (check-exn exn:fail:contract? (lambda () (ipmap-union 'foo 'foo)))
    (check-exn exn:fail:contract? (lambda () (ipmap-union 'foo ipmap-empty)))
    (check-exn exn:fail:contract? (lambda () (ipmap-union ipmap-empty 'foo)))
    (check-exn exn:fail:contract? (lambda () (ipmap-union* 'foo)))
    (check-exn exn:fail:contract? (lambda () (ipmap-union* (ipmap 1 'a) 'foo)))
    (check-exn exn:fail:contract? (lambda () (ipmap-union-with (lambda (a b) a) 'foo ipmap-empty)))
    (check-exn exn:fail:contract? (lambda () (ipmap-union-with (lambda (a b) a) ipmap-empty 'foo)))
    (check-exn exn:fail:contract? (lambda () (ipmap-union-with 'not-proc ipmap-empty ipmap-empty)))
    (check-exn exn:fail:contract? (lambda () (ipmap-union-with (lambda (x) x) ipmap-empty ipmap-empty)))
    (check-exn exn:fail:contract? (lambda () (ipmap-intersect 'foo 'foo)))
    (check-exn exn:fail:contract? (lambda () (ipmap-intersect 'foo ipmap-empty)))
    (check-exn exn:fail:contract? (lambda () (ipmap-intersect (ipmap 1 'a) 'foo)))
    (check-exn exn:fail:contract? (lambda () (ipmap-intersect-with (lambda (a b) a) 'foo ipmap-empty)))
    (check-exn exn:fail:contract? (lambda () (ipmap-intersect-with 'not-proc ipmap-empty ipmap-empty)))
    (check-exn exn:fail:contract? (lambda () (ipmap-intersect-with (lambda (x) x) ipmap-empty ipmap-empty)))
    (check-exn exn:fail:contract? (lambda () (ipmap-difference 'foo 'foo)))
    (check-exn exn:fail:contract? (lambda () (ipmap-difference (ipmap 1 'a) 'foo)))
    (check-exn exn:fail:contract? (lambda () (ipmap-map-values (lambda (k v) v) 'foo)))
    (check-exn exn:fail:contract? (lambda () (ipmap-map-values 'not-proc ipmap-empty)))
    (check-exn exn:fail:contract? (lambda () (ipmap-map-values (lambda (x) x) ipmap-empty)))
    (check-exn exn:fail:contract? (lambda () (ipmap-filter (lambda (k v) #t) 'foo)))
    (check-exn exn:fail:contract? (lambda () (ipmap-filter 'not-proc ipmap-empty)))
    (check-exn exn:fail:contract? (lambda () (ipmap-filter (lambda (x) #t) ipmap-empty)))
    (check-exn exn:fail:contract? (lambda () (ipmap-min-entry 'foo)))
    (check-exn exn:fail:contract? (lambda () (ipmap-max-entry 'foo)))
    (check-exn exn:fail:contract? (lambda () (ipmap-keys 'foo)))
    (check-exn exn:fail:contract? (lambda () (ipmap-values 'foo)))
    (check-exn exn:fail:contract? (lambda () (ipmap->list 'foo)))
    (check-exn exn:fail:contract? (lambda () (in-ipmap 'foo)))
    (check-exn exn:fail:contract? (lambda () (in-ipmap-keys 'foo)))
    (check-exn exn:fail:contract? (lambda () (in-ipmap-values 'foo)))
    (check-exn exn:fail:contract? (lambda () (ipmap-foldr 'foo (lambda (k v a) a) '())))
    (check-exn exn:fail:contract? (lambda () (ipmap-foldr ipmap-empty 'not-proc '())))
    (check-exn exn:fail:contract? (lambda () (ipmap-foldr ipmap-empty (lambda (k v) k) '())))
    (check-exn exn:fail:contract? (lambda () (ipmap-update ipmap-empty 1 'not-proc 0)))
    (check-exn exn:fail:contract? (lambda () (ipmap-update ipmap-empty 1 (lambda (a b) a) 0)))
    (check-exn exn:fail:contract? (lambda () (ipmap 1)))
    (check-exn exn:fail:contract? (lambda () (ipmap -1 'a)))
    (check-exn exn:fail:contract? (lambda () (list->ipmap 'not-a-list)))
    (check-exn exn:fail:contract? (lambda () (list->ipmap '(not-a-pair))))
    (check-exn exn:fail:contract? (lambda () (list->ipmap '((-1 . a))))))

  ;; ------------------------------------------------------------
  ;; 2. Mutable value identity, nested mutability, cycles & hash laws (M3)
  ;; ------------------------------------------------------------
  (test-case "ipmap preserves mutable value identity, cyclic values, and hash invariants"
    (define b1 (box 10))
    (define b2 (box 10))
    (define m1 (ipmap-set ipmap-empty 7 b1))
    (define m2 (ipmap-set ipmap-empty 7 b2))
    (check-true (eq? (ipmap-ref m1 7) b1))
    (check-true (eq? (ipmap-ref m2 7) b2))
    (check-false (eq? m1 m2))
    (check-false (equal-always? m1 m2))
    (check-true (equal? m1 m2))
    (check-equal? (equal-hash-code m1) (equal-hash-code m2))
    (check-equal? (equal-secondary-hash-code m1) (equal-secondary-hash-code m2))

    ;; Same mutable box at same key still interns to eq?
    (check-true (eq? m1 (ipmap-set ipmap-empty 7 b1)))

    ;; Mutating b1 does not affect m2 and keeps equal?/hash-code coherent
    (set-box! b1 99)
    (check-equal? (unbox (ipmap-ref m2 7)) 10)
    (check-false (equal? m1 m2))
    (define m99 (ipmap 7 (box 99)))
    (check-true (equal? m1 m99))
    (check-equal? (equal-hash-code m1) (equal-hash-code m99))
    (check-equal? (equal-secondary-hash-code m1) (equal-secondary-hash-code m99))

    ;; Nested mutable box inside immutable list
    (define nb1 (box 'x))
    (define nb2 (box 'x))
    (define nm1 (ipmap 3 (list 'wrap nb1)))
    (define nm2 (ipmap 3 (list 'wrap nb2)))
    (check-true (eq? (cadr (ipmap-ref nm2 3)) nb2))
    (check-false (eq? nm1 nm2))
    (check-true (equal? nm1 nm2))

    ;; union-with & map-values returning fresh mutable object with equal content
    (define ub1 (box 5))
    (define ub2 (box 5))
    (define um (ipmap-union-with (lambda (_a _b) ub2) (ipmap 1 ub1) (ipmap 1 'ignored)))
    (check-true (eq? (ipmap-ref um 1) ub2))
    (define ub3 (box 5))
    (define mm (ipmap-map-values (lambda (_k _v) ub3) um))
    (check-true (eq? (ipmap-ref mm 1) ub3))

    ;; Immutable vs mutable string with equal characters
    (define ms (string #\a #\b #\c))
    (define sm-imm (ipmap 0 "abc"))
    (define sm-mut (ipmap 0 ms))
    (check-true (eq? (ipmap-ref sm-mut 0) ms))
    (check-false (eq? sm-imm sm-mut))
    (check-false (equal-always? sm-imm sm-mut))
    (check-true (equal? sm-imm sm-mut))
    (check-equal? (equal-hash-code sm-imm) (equal-hash-code sm-mut))
    (check-equal? (equal-secondary-hash-code sm-imm) (equal-secondary-hash-code sm-mut))

    ;; Cyclic immutable list & cyclic mutable box back to ipmap
    (define cyc1 (call-with-input-string "#0=(1 . #0#)" read))
    (define cyc2 (call-with-input-string "#0=(1 . #0#)" read))
    (check-true (eq? (ipmap 5 cyc1) (ipmap 5 cyc2)))
    (define cb1 (box #f))
    (define cb2 (box #f))
    (define cm1 (ipmap 5 cb1))
    (define cm2 (ipmap 5 cb2))
    (set-box! cb1 cm1)
    (set-box! cb2 cm2)
    (check-true (equal? cm1 cm2))
    (check-equal? (equal-hash-code cm1) (equal-hash-code cm2))

    ;; Purely immutable structural values still hash-cons to eq?
    (check-true (eq? (ipmap 1 (list 'a "bc" #(2 3)) 9 'ok)
                     (ipmap 9 'ok 1 (cons 'a (list (string->immutable-string (string #\b #\c))
                                                   (vector-immutable 2 3))))))
    (check-true (eq? (ipmap 1 (make-list 64 'k))
                     (ipmap 1 (make-list 64 'k)))))

  ;; ------------------------------------------------------------
  ;; 3. Thread-safety, re-entrancy & break-safety (H1)
  ;; ------------------------------------------------------------
  (struct reentrant-val (id)
    #:property prop:equal+hash
    (list (lambda (a b _rec)
            (sleep 0)
            (define sub-a (ipmap (reentrant-val-id a) 'probe))
            (define sub-b (ipmap (reentrant-val-id b) 'probe))
            (eq? sub-a sub-b))
          (lambda (a _rec)
            (sleep 0)
            (equal-hash-code (intset (reentrant-val-id a))))
          (lambda (a _rec)
            (reentrant-val-id a))))

  (test-case "intset and ipmap concurrent interning, re-entrancy, and break safety"
    (for ([r (in-range 40)])
      (define out (make-vector 8 #f))
      (define ts
        (for/list ([tid (in-range 8)])
          (thread
           (lambda ()
             (vector-set! out tid (ipmap (+ 1000 r) (reentrant-val r)))))))
      (for-each thread-wait ts)
      (for ([tid (in-range 1 8)])
        (check-true (eq? (vector-ref out 0) (vector-ref out tid)))
        (check-true (equal? (vector-ref out 0) (vector-ref out tid)))))

    ;; 8 green threads x 400 rounds tight loop (engine fuel preemption inside intern)
    (define rounds 400)
    (define nthreads 8)
    (define race-failures 0)
    (for ([r (in-range rounds)])
      (define base (* r 64))
      (define out (make-vector nthreads #f))
      (define ts
        (for/list ([tid (in-range nthreads)])
          (thread
           (lambda ()
             (define s
               (if (even? tid)
                   (for/fold ([acc intset-empty]) ([i (in-range 64)])
                     (intset-add acc (+ base i)))
                   (for/fold ([acc intset-empty]) ([i (in-range 63 -1 -1)])
                     (intset-add acc (+ base i)))))
             (define m
               (if (even? tid)
                   (for/fold ([acc ipmap-empty]) ([i (in-range 64)])
                     (ipmap-set acc (+ base i) (list 'v (modulo i 7))))
                   (for/fold ([acc ipmap-empty]) ([i (in-range 63 -1 -1)])
                     (ipmap-set acc (+ base i) (list 'v (modulo i 7))))))
             (vector-set! out tid (cons s m))))))
      (for-each thread-wait ts)
      (define s0 (car (vector-ref out 0)))
      (define m0 (cdr (vector-ref out 0)))
      (for ([tid (in-range 1 nthreads)])
        (define p (vector-ref out tid))
        (unless (and (eq? s0 (car p))
                     (equal? s0 (car p))
                     (eq? m0 (cdr p))
                     (equal? m0 (cdr p)))
          (set! race-failures (add1 race-failures)))))
    (check-equal? race-failures 0 "concurrent threads produced non-eq?/non-equal? canonical sets or maps")

    ;; Break safety: interrupting worker threads mid-churn must never wedge the lock
    (for ([i (in-range 30)])
      (define t
        (thread
         (lambda ()
           (with-handlers ([exn:break? void])
             (for ([k (in-range 5000)])
               (intset (+ (* i 10000) k) (+ (* i 10000) k 1))
               (ipmap (+ (* i 10000) k) (list k)))))))
      (sleep 0.0005)
      (break-thread t)
      (thread-wait t))
    (check-true (eq? (intset 100 200) (intset 200 100)))
    (check-true (eq? (ipmap 100 'ok) (ipmap 100 'ok))))

  ;; Kill safety: a thread killed, shut down by its custodian, or suspended
  ;; while inside the intern critical section must not leave the table locked.
  ;; (The semaphore-based lock hung the next construction on the first round.)
  (test-case "intset and ipmap survive killing or suspending an interning thread"
    (define (completes-promptly? thunk)
      (and (sync/timeout 10 (thread thunk)) #t))
    ;; Breaks sent to a thread that keeps calling intern-count (which drives
    ;; whole-table migrations) must not leave the table needing that thread:
    ;; intern-count from another thread must still finish.
    (define go-on? #t)
    (define park (make-semaphore 0))
    ;; created with breaks disabled: a break of the storm that arrives before the thread
    ;; body runs would otherwise end it with an unhandled break ("user break" on stderr)
    (define counter
      (parameterize-break #f
        (thread
         (lambda ()
           (let loop ()
             (when go-on?
               (with-handlers ([exn:break? void])
                 (parameterize-break #t
                   (intset-intern-count)
                   (ipmap-intern-count)))
               (loop)))
           (semaphore-wait park)))))
    (define storm-end (+ (current-inexact-milliseconds) 3000))
    (let loop ()
      (when (< (current-inexact-milliseconds) storm-end)
        (break-thread counter)
        (sleep 0)
        (loop)))
    (set! go-on? #f)
    (check-true (completes-promptly? (lambda () (intset-intern-count) (ipmap-intern-count)))
                "intern-count blocked after breaks escaped a migration")
    (semaphore-post park)
    (thread-wait counter)
    ;; Returns #t when a construction still completes after disturbing an
    ;; interning thread on round `round`.
    (define (round-ok? kind round)
      (define c (make-custodian))
      (define w
        (parameterize ([current-custodian c])
          (thread
           (lambda ()
             (let loop ([k 0])
               (if (eq? kind 'intset)
                   (intset k (+ k 1) (* 7 k))
                   (ipmap-set (ipmap k (list k)) (+ k 3) "x"))
               (loop (add1 k)))))))
      (sleep (/ (random 3) 1000.0))
      (case (modulo round 3)
        [(0) (kill-thread w)]
        [(1) (custodian-shutdown-all c)]
        [else (thread-suspend w)])
      (define ok?
        (completes-promptly?
         (lambda ()
           (intset 4000000 (+ 4000001 round))
           (ipmap (+ 5000000 round) 'v))))
      (custodian-shutdown-all c)
      ok?)
    ;; stop at the first blocked round instead of waiting out every timeout
    (define blocked
      (for*/first ([kind (in-list '(intset ipmap))]
                   [round (in-range 60)]
                   #:unless (round-ok? kind round))
        (list kind round)))
    (check-false blocked "construction blocked after killing an interning thread")
    ;; A migration is advanced a few buckets per table operation by whichever
    ;; thread operates next; killing or suspending a thread that is driving one
    ;; (intern-count) must not stop it, and constructions during a migration
    ;; must stay canonical.
    (define keep (for/list ([i (in-range 60000)])
                   (cons (intset i (+ i 9000000)) (ipmap i (list i)))))
    (define made (make-vector 2000 #f))
    (define lost 0)
    (define migrations-ok?
      (for/and ([round (in-range 24)])
        (define t (thread (lambda ()
                            (if (even? round) (intset-intern-count) (ipmap-intern-count)))))
        (define builder
          (thread (lambda ()
                    (for ([i (in-range 2000)])
                      (define v (cons (intset (+ 8000000 i) (+ 8000001 i))
                                      (ipmap (+ 8000000 i) 'x)))
                      (define old (vector-ref made i))
                      (cond
                        [(not old) (vector-set! made i v)]
                        [(not (and (eq? (car old) (car v)) (eq? (cdr old) (cdr v))))
                         (set! lost (add1 lost))])))))
        (sleep (/ (random 6) 1000.0))
        (if (zero? (modulo round 3)) (thread-suspend t) (kill-thread t))
        (and (sync/timeout 10 builder)
             (completes-promptly? (lambda () (intset-intern-count) (ipmap-intern-count))))))
    (check-true migrations-ok? "intern-count or construction blocked after disturbing a migration")
    (check-true (for/and ([i (in-range 0 60000 997)])
                  (and (eq? (car (list-ref keep i)) (intset (+ i 9000000) i))
                       (eq? (cdr (list-ref keep i)) (ipmap i (list i))))))
    (check-equal? lost 0 "a construction during a migration was not canonical")
    ;; The count is of the nodes that the collector has not reclaimed, so two
    ;; calls agree only when no collection falls between them: with nothing
    ;; constructed in between, the second is at most the first, and both
    ;; cover the nodes that `keep` holds.
    (let* ([c1 (intset-intern-count)]
           [c2 (intset-intern-count)])
      (check-true (<= c2 c1) "the count grew with no construction in between")
      (check-true (>= c2 (length keep)) "the count lost nodes that are still referenced"))
    (check-true (eq? (intset 100 300) (intset 300 100)))
    (check-true (eq? (ipmap 300 'ok) (ipmap 300 'ok))))

  ;; ------------------------------------------------------------
  ;; 4. Bounded intern-table size & GC reclamation (WITHOUT calling intern-count first!)
  ;; ------------------------------------------------------------
  (test-case "intset and ipmap intern tables reclaim dead entries automatically"
    ;; Part A: streaming churn of 200k transient sets/maps (never calling intern-count)
    (collect-garbage)
    (collect-garbage)
    (define mem-before (current-memory-use))
    (for ([i (in-range 200000)])
      (void (intset (+ i 1000000) (+ i 2000000)))
      (void (ipmap (+ i 1000000) i)))
    (collect-garbage)
    (collect-garbage)
    (define mem-stream (current-memory-use))
    (define stream-mb (/ (max 0 (- mem-stream mem-before)) (* 1024.0 1024.0)))
    (check-true (< stream-mb 8.0)
                (format "streaming churn retained ~a MB before intern-count" stream-mb))

    ;; Part B: spike-then-drop of 60k simultaneously live sets/maps, followed by 1 normal op
    (define held
      (for/vector ([i (in-range 60000)])
        (cons (intset (+ i 5000000) (+ i 6000000))
              (ipmap (+ i 5000000) i))))
    (check-equal? (vector-length held) 60000)
    (set! held #f)
    (collect-garbage)
    (collect-garbage)
    ;; A single ordinary operation (without calling intern-count!) detects survivor mortality & shrinks
    (void (intset 7 8))
    (void (ipmap 7 'ok))
    (collect-garbage)
    (collect-garbage)
    (define mem-spike-after (current-memory-use))
    (define spike-mb (/ (max 0 (- mem-spike-after mem-before)) (* 1024.0 1024.0)))
    (check-true (< spike-mb 8.0)
                (format "post-spike table retained ~a MB after 1 op" spike-mb))
    (check-equal? (intset-intern-count) 0)
    (check-equal? (ipmap-intern-count) 0))

  ;; ------------------------------------------------------------
  ;; 5. High-bit keys (no 30-bit truncation quadratic collision) & differential check
  ;; ------------------------------------------------------------
  (test-case "high-bit keys avoid 30-bit truncation quadratic blowup"
    (define t0 (current-inexact-monotonic-milliseconds))
    (define big-s
      (for/fold ([s intset-empty]) ([i (in-range 6000)])
        (intset-add s (arithmetic-shift i 30))))
    (define big-m
      (for/fold ([m ipmap-empty]) ([i (in-range 6000)])
        (ipmap-set m (arithmetic-shift i 30) i)))
    (define elapsed (- (current-inexact-monotonic-milliseconds) t0))
    (check-equal? (intset-count big-s) 6000)
    (check-equal? (ipmap-count big-m) 6000)
    (check-true (< elapsed 1500.0)
                (format "high-bit insertion took ~a ms (quadratic collision regression)" elapsed)))

  (test-case "randomized differential check against hash/list model"
    (define rng (vector->pseudo-random-generator #(101 202 303 404 505 606)))
    (define (rk)
      (parameterize ([current-pseudo-random-generator rng])
        (case (random 3)
          [(0) (random 32)]
          [(1) (arithmetic-shift (random 32) 30)]
          [else (+ (arithmetic-shift (random 16) 65) (random 16))])))
    (let loop ([step 0] [s1 intset-empty] [h1 (hash)] [m1 ipmap-empty] [mh1 (hash)])
      (when (< step 800)
        (define k (rk))
        (define op (parameterize ([current-pseudo-random-generator rng]) (random 5)))
        (define-values (s1* h1* m1* mh1*)
          (case op
            [(0 1)
             (define v (list 'val (modulo step 5)))
             (values (intset-add s1 k) (hash-set h1 k #t)
                     (ipmap-set m1 k v) (hash-set mh1 k v))]
            [(2)
             (values (intset-remove s1 k) (hash-remove h1 k)
                     (ipmap-remove m1 k) (hash-remove mh1 k))]
            [(3)
             (define k2 (rk))
             (define s2 (intset k k2))
             (define h2 (hash k #t k2 #t))
             (define m2 (ipmap k 'u1 k2 'u2))
             (define mh2 (hash k 'u1 k2 'u2))
             (values (intset-union s1 s2)
                     (for/fold ([acc h1]) ([ek (in-hash-keys h2)]) (hash-set acc ek #t))
                     (ipmap-union m1 m2)
                     (for/fold ([acc mh2]) ([(ek ev) (in-hash mh1)]) (hash-set acc ek ev)))]
            [else
             (define k2 (rk))
             (define s2 (intset k k2))
             (define h2 (hash k #t k2 #t))
             (define m2 (ipmap k 'u1 k2 'u2))
             (define mh2 (hash k 'u1 k2 'u2))
             (values (intset-difference s1 s2)
                     (for/fold ([acc h1]) ([ek (in-hash-keys h2)]) (hash-remove acc ek))
                     (ipmap-difference m1 m2)
                     (for/fold ([acc mh1]) ([ek (in-hash-keys mh2)]) (hash-remove acc ek)))]))
        (check-equal? (intset->list s1*) (sort (hash-keys h1*) <))
        (check-true (eq? s1* (list->intset (hash-keys h1*))))
        (check-equal? (ipmap->list m1*)
                      (sort (for/list ([(ek ev) (in-hash mh1*)]) (cons ek ev))
                            < #:key car))
        (check-true (eq? m1* (list->ipmap (for/list ([(ek ev) (in-hash mh1*)]) (cons ek ev)))))
        (loop (add1 step) s1* h1* m1* mh1*))))

  (module config info
    (define timeout 300)))

