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
    (check-true (eq? (ipmap 5 cyc1) (ipmap 5 cyc1)))
    (check-true (equal? (ipmap 5 cyc1) (ipmap 5 cyc2)))
    (check-true (equal-always? (ipmap 5 cyc1) (ipmap 5 cyc2)))
    (check-equal? (equal-always-hash-code (ipmap 5 cyc1)) (equal-always-hash-code (ipmap 5 cyc2)))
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
  ;; 2b. A map returns the value that was stored in it, not one that is
  ;;     `equal-always?` to it and was stored elsewhere. Only plain
  ;;     immutable data may be shared by content.
  ;; ------------------------------------------------------------
  (struct point (x y) #:transparent)
  (struct tagged (id note)
    #:property prop:equal+hash
    (list (lambda (a b rec) (rec (tagged-id a) (tagged-id b)))
          (lambda (a rec) (rec (tagged-id a)))
          (lambda (a rec) (rec (tagged-id a)))))

  (test-case "ipmap returns the stored value for equal-always? values"
    (define mv (vector 1 2 3))
    (define iv (vector-immutable 1 2 3))
    (define (watch v log!)
      (chaperone-vector v (lambda (vec i x) (log!) x) (lambda (vec i x) x)))
    (define touched 0)
    (define (log!) (set! touched (add1 touched)))
    (define pairs
      (list (list (watch mv log!) mv)
            (list mv (watch mv log!))
            (list (watch mv log!) (watch mv log!))
            (list (watch iv log!) iv)
            (list iv (watch iv log!))
            (list (list 'in (watch iv log!)) (list 'in iv))
            (list (list 'in iv) (list 'in (watch iv log!)))
            (list (list 'in mv) (list 'in mv))
            (list (chaperone-box (box-immutable 1) (lambda (b v) v) (lambda (b v) v)) (box-immutable 1))
            (list (point 1 2) (point 1 2))
            (list (list (point 1 2)) (list (point 1 2)))
            (list (chaperone-struct (point 1 2) point-x (lambda (s v) (log!) v)) (point 1 2))
            (list (tagged 1 'first) (tagged 1 'second))))
    ;; plain immutable data can be replaced by a copy, which has no chaperone in it
    (define (copy-of? got v)
      (and (or (equal? v iv) (equal? v '(in #(1 2 3))) (equal? v #&1))
           (not (impersonator? got))
           (equal? got v)
           (or (not (pair? got)) (not (impersonator? (cadr got))))))
    (define (plain? v) (copy-of? v v))
    (define (same? got v)
      (if (plain? v) (copy-of? got v) (eq? got v)))
    (for ([p (in-list pairs)])
      (define a (car p))
      (define b (cadr p))
      (check-true (equal-always? a b))
      ;; `ma` stays reachable, so its nodes stay in the intern table
      (define ma (ipmap 5 a))
      (define mb (ipmap 5 b))
      (set! touched 0)
      (define got (ipmap-ref mb 5))
      (check-true (same? got b))
      (when (vector? b) (vector-ref got 0))
      (when (eq? b mv) (check-equal? touched 0))
      (check-true (same? (ipmap-ref ma 5) a))
      ;; replacing a value by one that is equal to it
      (check-true (same? (ipmap-ref (ipmap-set ma 5 b) 5) b))
      (check-true (same? (ipmap-ref (ipmap-update ma 5 (lambda (_) b)) 5) b))
      (check-true (same? (ipmap-ref (ipmap-map-values (lambda (_k _v) b) ma) 5) b))
      (check-true (same? (ipmap-ref (ipmap-union-with (lambda (_a _b) b) ma mb) 5) b))
      (check-true (same? (ipmap-ref (ipmap-intersect-with (lambda (_a _b) b) ma mb) 5) b))
      (check-true (same? (ipmap-ref (ipmap-union ma mb) 5) a))
      (check-true (same? (ipmap-ref (ipmap-intersect ma mb) 5) a))
      (check-true (same? (ipmap-ref (list->ipmap (list (cons 5 b))) 5) b))
      ;; storing the same value again gives the same map
      (check-true (eq? mb (ipmap-set mb 5 b)))
      (check-true (eq? mb (ipmap 5 b)))
      ;; the maps are still equal, with equal hash codes, also as a part of
      ;; larger maps
      (for ([ma (in-list (list ma (ipmap-set ma 9 'x)))]
            [mb (in-list (list mb (ipmap-set mb 9 'x)))])
        (check-true (equal? ma mb))
        (check-true (equal-always? ma mb))
        (check-equal? (equal-hash-code ma) (equal-hash-code mb))
        (check-equal? (equal-secondary-hash-code ma) (equal-secondary-hash-code mb))
        (check-equal? (equal-always-hash-code ma) (equal-always-hash-code mb))
        (check-equal? (equal-always-secondary-hash-code ma) (equal-always-secondary-hash-code mb))
        (check-equal? (hash-ref (hash ma 'found) mb #f) 'found)
        (check-equal? (hash-ref (hashalw ma 'found) mb #f) 'found)
        (check-false (equal? ma (ipmap-set mb 5 'other)))
        (check-false (equal-always? ma (ipmap-set mb 5 'other))))))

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
      (define vals (for/vector ([tid (in-range 8)]) (reentrant-val r)))
      (define out (make-vector 8 #f))
      (define ts
        (for/list ([tid (in-range 8)])
          (thread
           (lambda ()
             (vector-set! out tid (ipmap (+ 1000 r) (vector-ref vals tid)))))))
      (for-each thread-wait ts)
      (for ([tid (in-range 8)])
        (check-true (eq? (vector-ref vals tid) (ipmap-ref (vector-ref out tid) (+ 1000 r))))
        (check-true (equal? (vector-ref out 0) (vector-ref out tid)))
        (check-true (equal-always? (vector-ref out 0) (vector-ref out tid)))))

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

  ;; Nodes whose public hash codes are equal, or equal values at one key,
  ;; can be constructed. They must not end up in one bucket: the time for
  ;; `n` of them has to stay near the time for `n` ordinary ones (it was 80
  ;; times as much for the first family).
  (define (colliding i) ; all have the same 30-bit fold
    (define b (arithmetic-shift i 15))
    (+ (bitwise-xor 12345 b) (arithmetic-shift b 30)))

  ;; not shared by content: too big
  (define (big-vector i)
    (vector->immutable-vector (build-vector 401 (lambda (j) (if (= j 200) i j)))))
  (define (big-integer i)
    ;; the hash code skips some of the digits of such an integer
    (+ (expt 2 20000) (* i (expt 2 8000))))

  ;; the time to call `make` on the first `n` indices and to keep the results,
  ;; without garbage collection
  (define (time-of n make)
    (define (now) (- (current-process-milliseconds) (current-gc-milliseconds)))
    (collect-garbage)
    (define t0 (now))
    (define kept (for/vector #:length n ([i (in-range n)]) (make i)))
    (define t (- (now) t0))
    (check-equal? (vector-length kept) n)
    t)

  (test-case "constructed collisions do not make interning quadratic"
    (define n 32768)
    (check-equal? 1 (let ([codes (for/hasheqv ([i (in-range 100)])
                                   (values (equal-hash-code (intset (colliding i))) #t))])
                      (hash-count codes)))
    ;; values for which the public hash codes of the maps are the same
    (define (same-code name make-value)
      (check-equal? 1 (hash-count (for/hasheqv ([i (in-range 100)])
                                    (values (equal-always-hash-code (ipmap 0 (make-value i))) #t)))
                    name)
      ;; the time to make the values does not count
      (define vals (build-vector n make-value))
      (cons name (lambda (i) (ipmap 0 (vector-ref vals i) 1 'v))))
    ;; Sets {a, b, c, d} of the shape ((a b) (c d)) where the sum of `b` and
    ;; `c`, or of the order of creation of their nodes, is constant. A hash
    ;; code that combines two subtrees with the same two factors at each
    ;; level is the same for all of them, whatever the factors are.
    (define A (expt 2 20))
    (define B (expt 2 21))
    (define (mirrored-halves)
      (define a (ipmap 1 'v))
      (define d (ipmap (+ A B) 'v))
      (define bs (for/vector #:length n ([i (in-range n)]) (ipmap (+ A i) 'v)))
      (define cs (for/vector #:length n ([i (in-range n)]) (ipmap (+ B i) 'v)))
      (define lefts (for/vector #:length n ([b (in-vector bs)]) (ipmap-union a b)))
      (define rights (for/vector #:length n ([c (in-vector cs)]) (ipmap-union c d)))
      (lambda (i) (ipmap-union (vector-ref lefts i) (vector-ref rights (- n i 1)))))
    ;; each family is a function from an index to a value to keep
    (define families
      (list (cons "intset keys" (lambda (i) (intset (colliding i))))
            (cons "intset pairs" (lambda (i) (intset (colliding (quotient i 128))
                                                     (colliding (+ 8192 (remainder i 128))))))
            (cons "intset constant sum" (lambda (i) (intset 1 (+ A i) (+ B (- n i)) (+ A B))))
            (cons "intset constant sum, deeper"
                  (lambda (i) (intset 1 (+ A i) (+ B (- n i)) (+ A B)
                                      (* 4 B) (+ (* 4 B) A i) (+ (* 4 B) B (- n i)) (+ (* 4 B) A B))))
            (cons "ipmap mirrored union" (mirrored-halves))
            (cons "ipmap keys" (lambda (i) (ipmap (colliding i) 'v)))
            (cons "ipmap values" (lambda (i) (ipmap 0 (colliding i) 1 'v)))
            (cons "symbols of one name" (lambda (i) (ipmap 0 (string->uninterned-symbol "s") 1 'v)))
            (cons "equal structs" (lambda (i) (ipmap 0 (point 1 2) 1 'v)))
            (cons "nested maps" (lambda (i) (ipmap 0 (ipmap 0 (point 1 2)))))
            (cons "nested sets" (lambda (i) (ipmap 0 (intset i))))
            (same-code "boxes" (lambda (i) (box-immutable (colliding i))))
            (same-code "vectors" (lambda (i) (vector-immutable (colliding i))))
            (same-code "big vectors" big-vector)
            (same-code "big integers" big-integer)))
    (define (reference i) (ipmap (* i 7919) i (+ 1 (* i 7919)) i))
    (for ([family (in-list families)])
      ;; all digits of a big integer are used when many have the same code
      (define factor (if (equal? (car family) "big integers") 60 8))
      ;; the clock counts milliseconds, and other processes disturb it
      (check-true (for/or ([try (in-range 3)])
                    (< (time-of n (cdr family)) (* factor (max 20 (time-of n reference)))))
                  (format "~a: more than ~a times the time of ordinary keys" (car family) factor))))

  (test-case "similar values do not make interning quadratic"
    (define n 32768)
    (for ([make-value (in-list (list (lambda (i) i)
                                     (lambda (i) (integer->char (+ 256 i)))
                                     (lambda (i) (exact->inexact i))
                                     (lambda (i) (vector-immutable 'x i))
                                     (lambda (i) (bytes->immutable-bytes
                                                  (integer->integer-bytes i 4 #f)))
                                     (lambda (i) (string->immutable-string
                                                  (string (integer->char (+ 256 i)))))))])
      (check-true
       (for/or ([try (in-range 3)])
         ;; a new instance of the module, because values that have similar hash
         ;; codes share a bucket most likely while the table is small
         (define ipmap
           (parameterize ([current-namespace (make-base-empty-namespace)])
             (dynamic-require 'racket/ipmap 'ipmap)))
         (define t (time-of n (lambda (i) (ipmap 0 (make-value i)))))
         (< t (* 8 (max 20 (time-of n (lambda (i) (ipmap (* i 7919) i (+ 1 (* i 7919)) i)))))))
       (format "values like ~s" (make-value 1)))))

  ;; more equal values at one key than are shared by content: maps with the
  ;; same value are still the same map
  (test-case "ipmap is canonical for each of many equal values at one key"
    ;; The buckets depend on random seeds, and a value whose two buckets
    ;; are the same one is most likely while the table is small, so use a
    ;; new instance of the module, with a small table, in each round.
    (for ([round (in-range 12)])
      (define-values (ipmap ipmap-ref)
        (parameterize ([current-namespace (make-base-empty-namespace)])
          (values (dynamic-require 'racket/ipmap 'ipmap)
                  (dynamic-require 'racket/ipmap 'ipmap-ref))))
      (define vals
        (append (for/list ([i 700]) (if (even? i) (tagged 1 i) (list (tagged 1 i))))
                (for/list ([i 100]) (string->uninterned-symbol "s"))
                ;; numbers with the same `equal-always-hash-code`
                (for/list ([i 100]) (colliding i))))
      (define maps (for/list ([v (in-list vals)]) (ipmap 0 v 7 'x)))
      (check-true (for/and ([v (in-list vals)] [m (in-list maps)])
                    (and (eq? m (ipmap 0 v 7 'x)) (eq? v (ipmap-ref m 0))))
                  (format "round ~a" round)))
    ;; every kind of number is found again after more than 16 of the same hash
    (define crowd (for/list ([i 40]) (ipmap 3 (tagged 1 i))))
    (for ([make (in-list (list (lambda () (expt 3 100)) (lambda () (expt 3 10000)) (lambda () (/ (expt 3 10000) 7)) (lambda () (- (expt 3 100)))
                               (lambda () (/ (expt 3 100) 7)) (lambda () (/ (expt 3 100) -7))
                               (lambda () (sqrt 2.0)) (lambda () (- (sqrt 2.0))) (lambda () (- 0.0))
                               (lambda () (/ 0.0 0.0)) (lambda () (/ 1.0 0.0))
                               (lambda () (make-rectangular (expt 3 100) 1/2))
                               (lambda () (make-rectangular 0.0 (sqrt 2.0)))
                               (lambda () (integer->char 955))))])
      (define v (make))
      (define m (ipmap 3 v))
      (check-true (eq? m (ipmap 3 (make))) (format "~s" v))
      (check-true (eqv? v (ipmap-ref m 3))))
    (check-false (eq? (ipmap 3 0.0) (ipmap 3 -0.0)))
    (check-false (eq? (ipmap 3 1.0) (ipmap 3 1)))
    (check-equal? (length crowd) 40)

    (define vals (for/list ([i 3000]) (if (even? i) (tagged 1 i) (list (tagged 1 i)))))
    (define maps (for/list ([v (in-list vals)]) (ipmap 0 v 7 'x)))
    (check-true (for/and ([v (in-list vals)] [m (in-list maps)])
                  (and (eq? m (ipmap 0 v 7 'x)) (eq? v (ipmap-ref m 0)))))
    (collect-garbage)
    (ipmap-intern-count)
    (check-true (for/and ([v (in-list vals)] [m (in-list maps)]) (eq? m (ipmap 7 'x 0 v))))
    (check-true (equal? (car maps) (list-ref maps 2998)))
    (check-true (equal-always? (cadr maps) (list-ref maps 2999)))
    ;; when most are gone, a value that is still in use keeps its node
    (define kept (list-ref maps 2998))
    (define kept-val (list-ref vals 2998))
    (set! maps #f)
    (set! vals #f)
    (collect-garbage)
    (ipmap-intern-count)
    (check-true (eq? kept (ipmap 0 kept-val 7 'x))))

  (test-case "ipmap shares a node for numbers exactly when they are eqv?"
    (define (nan . bs) (floating-point-bytes->real (apply bytes bs) #f))
    (define nans ; different bits, but all `eqv?`
      (list +nan.0
            (- (vector-ref (vector +nan.0) 0))
            (nan 1 0 0 0 0 0 248 127)
            (nan 0 0 0 0 0 0 248 255)
            (nan 255 255 255 255 255 255 255 127)))
    (check-true (for*/and ([a (in-list nans)] [b (in-list nans)]) (eqv? a b)))
    (check-true (> (length (remove-duplicates
                            (for/list ([a (in-list nans)]) (real->floating-point-bytes a 8))))
                   1))
    (define reals
      (append nans
              (list 0 1 -1 (expt 2 70) (- (expt 2 70)) (+ (expt 2 70) 1) 1/2 -1/2 1/3
                    0.0 -0.0 1.0 -1.0 0.5 1.2e19 +inf.0 -inf.0 4.9e-324)
              (if (single-flonum-available?)
                  (map real->single-flonum (append nans (list 0.0 -0.0 1.0 0.5 +inf.0)))
                  '())))
    (define (numbers) ; a new copy of each one that is not a fixnum
      (append (for/list ([x (in-list reals)]) (if (exact? x) (/ (* x 3) 3) x))
              (for*/list ([x (in-list (append nans (list 0 1 1/2 0.0 -0.0 1.0)))]
                          [y (in-list (append nans (list 1 1/2 0.0 -0.0 1.0)))])
                (make-rectangular x y))))
    (define as (numbers))
    (define bs (numbers))
    (for ([wrap (in-list (list values list vector-immutable box-immutable
                               (lambda (v) (cons 'a (vector-immutable (box-immutable v))))))])
      (define maps-a (for/list ([a (in-list as)]) (ipmap 3 (wrap a) 8 'x)))
      (define maps-b (for/list ([b (in-list bs)]) (ipmap 3 (wrap b) 8 'x)))
      (check-equal? (for*/list ([(a ma) (in-parallel as maps-a)]
                                [(b mb) (in-parallel bs maps-b)]
                                #:unless (eq? (eqv? a b) (eq? ma mb)))
                      (wrap (cons a b)))
                    '())))

  ;; Which maps are the same map depends on the keys and values only, not on
  ;; the other maps that are or were in use.
  (test-case "sharing of ipmap nodes does not depend on other nodes"
    (define makers
      ;; name, function from an index to a value, whether an equal value gives
      ;; the same map
      (list (list 'box (lambda (i) (box-immutable (colliding i))) #t)
            (list 'vector (lambda (i) (vector-immutable (colliding i))) #t)
            (list 'big-vector big-vector #f)
            (list 'big-integer big-integer #t)
            (list 'struct (lambda (i) (tagged 1 i)) #f)))
    (for* ([maker (in-list makers)]
           [round (in-range 5)])
      (define make (cadr maker))
      (define shared? (caddr maker))
      (define key (+ 100 round))
      (define vals (for/vector ([i 60]) (make i)))
      (define maps (for/vector ([v (in-vector vals)]) (ipmap key v)))
      (define (check when)
        (for ([v (in-vector vals)] [m (in-vector maps)] #:when m)
          (check-true (eq? m (ipmap key v)) (format "~a ~a: same value" (car maker) when))
          (check-true (eqv? v (ipmap-ref m key)) (format "~a ~a: value" (car maker) when))))
      (define (check-copy i when)
        (define copy (make i))
        (define m (ipmap key copy))
        (check-equal? (eq? m (vector-ref maps i)) shared? (format "~a ~a: copy" (car maker) when))
        (unless shared?
          (check-true (eq? copy (ipmap-ref m key)) (format "~a ~a: copy value" (car maker) when)))
        m)
      (check "all in use")
      (define copies (list (check-copy 0 "all in use") (check-copy 50 "all in use")))
      (for ([i (in-range (* 12 round))])
        (vector-set! maps i #f)
        (vector-set! vals i #f))
      (collect-garbage)
      (define copy (check-copy 55 "some dropped"))
      (check "some dropped")
      (ipmap-intern-count)
      (check "after a sweep")
      (check-equal? (length (cons copy copies)) 3)))

  (test-case "many equal values at one key do not affect other ipmaps"
    (define n 100000)
    ;; in a new instance of the module: bytes per map with `crowd` equal
    ;; values at one key
    (define (bytes-per-map crowd)
      (define-values (ipmap ipmap-ref intern-count)
        (parameterize ([current-namespace (make-base-empty-namespace)])
          (values (dynamic-require 'racket/ipmap 'ipmap)
                  (dynamic-require 'racket/ipmap 'ipmap-ref)
                  (dynamic-require 'racket/ipmap 'ipmap-intern-count))))
      (define others (for/list ([i (in-range crowd)]) (ipmap 0 (point 1 2))))
      (define vals (for/vector #:length n ([i (in-range n)]) (point 1 i)))
      (define maps (make-vector n #f))
      (define (memory-use)
        (intern-count)
        (collect-garbage)
        (collect-garbage)
        (current-memory-use))
      (define before (memory-use))
      (for ([i (in-range n)] [v (in-vector vals)])
        (vector-set! maps i (ipmap (add1 i) v)))
      (define after (memory-use))
      (check-equal? (length others) crowd)
      (check-true (for/and ([v (in-vector vals)] [m (in-vector maps)] [i (in-naturals 1)])
                    (and (eq? v (ipmap-ref m i))
                         ;; also keeps the module instance in use
                         (eq? m (ipmap i v)))))
      (/ (- after before) n 1.0))
    (define without (bytes-per-map 1))
    (define with (bytes-per-map 100))
    (check-true (< with (* 1.25 without))
                (format "~a bytes per map, ~a without the equal values" with without)))

  (test-case "storing a big value in an ipmap does not visit all of it"
    (define size 100000)
    (define (make i)
      (vector->immutable-vector
       (build-vector size (lambda (j) (list j (if (= j 250) i 'x))))))
    (define vals (for/list ([i (in-range 40)]) (make i)))
    (define other (make -1))
    (check-equal? 1 (hash-count (for/hasheqv ([v (in-list vals)])
                                  (values (equal-always-hash-code v) #t))))
    (define-syntax-rule (cpu-time e)
      (let ()
        (collect-garbage)
        (define t0 (current-process-milliseconds))
        (define result e)
        (define t (- (current-process-milliseconds) t0))
        (check-true (pair? result))
        t))
    ;; visits each element of each value once
    (define (visit-all)
      (for/list ([v (in-list vals)])
        (for/sum ([e (in-vector v)] [o (in-vector other)])
          (if (and (eq? (car e) (car o)) (eq? (cadr e) (cadr o))) 0 1))))
    (check-true (for/or ([try (in-range 3)])
                  (<= (cpu-time (for/list ([v (in-list vals)]) (ipmap 0 v)))
                      (* 2 (max 20 (cpu-time (visit-all))))))
                "more than twice the time to visit all of the values"))

  (test-case "randomized differential check of all ipmap operations, with value identity"
    (define rng (vector->pseudo-random-generator #(11 22 33 44 55 66)))
    (parameterize ([current-pseudo-random-generator rng])
      (define (random-key)
        (case (random 4)
          [(0 1) (random 24)]
          [(2) (arithmetic-shift (random 16) 30)]
          [else (+ (expt 2 (* 29 (add1 (random 4)))) (random 4))]))
      (define mv (vector 0))
      (define (random-value)
        (case (random 6)
          [(0) (random 3)]
          [(1) (point 1 (random 2))]
          [(2) (tagged 1 (random 100))]
          [(3) (chaperone-vector mv (lambda (vec i x) x) (lambda (vec i x) x))]
          [(4) mv]
          [else (box-immutable (point 0 0))]))
      ;; a map and an immutable hash with the same entries
      (define (random-map)
        (for/fold ([m ipmap-empty] [h (hash)]) ([i (random 20)])
          (define k (random-key))
          (define v (random-value))
          (values (ipmap-set m k v) (hash-set h k v))))
      (define (same? m h)
        (and (= (ipmap-count m) (hash-count h))
             (equal? (ipmap-keys m) (sort (hash-keys h) <))
             (for/and ([(k v) (in-hash h)]) (eq? v (ipmap-ref m k)))))
      (for ([round (in-range 1500)])
        (define-values (a ha) (random-map))
        (define-values (b hb)
          (if (zero? (random 4))
              (values (ipmap-remove a 1) (hash-remove ha 1))
              (random-map)))
        (define (second-of x y) y)
        (define (union h1 h2 pick)
          (for/fold ([h h1]) ([(k v) (in-hash h2)])
            (hash-set h k (if (hash-has-key? h1 k) (pick (hash-ref h1 k) v) v))))
        (define (keep? k v) (even? k))
        (define-values (name m h)
          (case (modulo round 9)
            [(0) (values 'set a ha)]
            [(1) (values 'union (ipmap-union a b) (union ha hb (lambda (x y) x)))]
            [(2) (values 'union-with (ipmap-union-with second-of a b) (union ha hb second-of))]
            [(3) (values 'intersect (ipmap-intersect a b)
                         (for/hash ([(k v) (in-hash ha)] #:when (hash-has-key? hb k)) (values k v)))]
            [(4) (values 'intersect-with (ipmap-intersect-with second-of a b)
                         (for/hash ([(k v) (in-hash hb)] #:when (hash-has-key? ha k)) (values k v)))]
            [(5) (values 'difference (ipmap-difference a b)
                         (for/hash ([(k v) (in-hash ha)] #:unless (hash-has-key? hb k)) (values k v)))]
            [(6) (values 'filter (ipmap-filter keep? a)
                         (for/hash ([(k v) (in-hash ha)] #:when (keep? k v)) (values k v)))]
            [(7) (define v (random-value))
                 (values 'map-values (ipmap-map-values (lambda (k old) (if (odd? k) v old)) a)
                         (for/hash ([(k old) (in-hash ha)]) (values k (if (odd? k) v old))))]
            [else (define k (random-key))
                  (define v (random-value))
                  (values 'set/absent (ipmap-set/absent a k v)
                          (if (hash-has-key? ha k) ha (hash-set ha k v)))]))
        (check-true (same? m h) (format "round ~a ~a" round name))
        (check-true (same? a ha) (format "round ~a ~a: argument changed" round name))
        (check-true (eq? m (list->ipmap (hash->list h))) (format "round ~a ~a: not canonical" round name))
        (check-equal? (equal? a b) (equal? ha hb))
        (check-equal? (equal-always? a b) (equal-always? ha hb))
        (when (equal? a b)
          (check-equal? (equal-hash-code a) (equal-hash-code b))))))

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

