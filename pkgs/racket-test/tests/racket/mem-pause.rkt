#lang racket/base
;; Custodian memory limits: what is charged, how late a limit is noticed,
;; and what happens to threads and custodian boxes when it is. Seeded
;; from the probe used to write the feat-mem-pause design (E-items);
;; the T-items assert the feat-mem-pause behavior as it lands.
;;
;; Runs in its own process and peaks around 1.2 GB:
;;   racket mem-pause.rkt --baseline     report every E-item once
;;   racket mem-pause.rkt --e8 N         E8 N times per combination, with distribution
;;   racket mem-pause.rkt --e8-host-heap MB ...  E8 while the host retains MB
;;   racket mem-pause.rkt --r4-bench    cost of bounding the overshoot (see `r4-bench`)
;;   racket mem-pause.rkt --only ID ...  report only the named E-items
;; Each item gives up after 20 s; past the 1.2 GB safety valve the item
;; is reclaimed and reported as `safety-valve`.

(require racket/list
         racket/string
         racket/place)

;; The memory-region and pausing custodian primitives exist only in
;; the CS implementation; they are looked up dynamically so that this
;; module compiles on every implementation, and the tests run where
;; the primitives are present.
(define pausing? (and (dynamic-require ''#%kernel 'custodian-limit-evt (lambda () #f)) #t))
(define-syntax-rule (define-cs-primitives id ...)
  (define-values (id ...)
    (values (dynamic-require ''#%kernel 'id
                             (lambda () (lambda args (error 'id "not available on this implementation"))))
            ...)))
(define-cs-primitives custodian-account-root! custodian-limit-evt custodian-memory-limits
  custodian-resume-all custodian-set-memory-limit! custodian-shutdown-reason
  custodian-suspend-all custodian-suspended?)

(define (skip!)
  (printf "mem-pause: skipped, no pausing custodians on ~a\n" (system-type 'vm)))

(define MB (* 1024 1024))
(define SAFETY (* 1200 MB))
(define MAX-S 20)

(define (gc!) (collect-garbage) (collect-garbage) (collect-garbage))
(define (mb n) (quotient n MB))

(define (row id what . kvs)
  (printf "~a  ~a\n    ~a\n" id what
          (string-join (let loop ([kvs kvs])
                         (if (null? kvs)
                             null
                             (cons (format "~a=~a" (car kvs) (cadr kvs)) (loop (cddr kvs)))))
                       "  "))
  (flush-output))

;; Waits until `c` is shut down or suspended, `t` is dead, the time
;; limit, or the safety valve; returns (values outcome ms peak-bytes)
(define (watch c t)
  (define t0 (current-inexact-milliseconds))
  (let loop ([peak 0])
    (define m (current-memory-use))
    (define pk (max peak m))
    (define (done how) (values how (round (- (current-inexact-milliseconds) t0)) pk))
    (cond
      [(custodian-shut-down? c) (done 'limit-shutdown)]
      [(custodian-suspended? c) (done 'limit-suspend)]
      [(thread-dead? t) (done 'thread-ended)]
      [(> m SAFETY) (custodian-shutdown-all c) (kill-thread t) (done 'safety-valve)]
      [(> (- (current-inexact-milliseconds) t0) (* 1000 MAX-S))
       (custodian-shutdown-all c) (kill-thread t) (done 'timeout)]
      [else (sync/timeout 0.005 never-evt) (loop pk)])))

(define (limited-custodian limit-mb [action 'shutdown])
  (define c (make-custodian))
  (custodian-limit-memory c (* limit-mb MB) c action)
  c)

(define (in-custodian c make-thread thunk)
  (parameterize ([current-custodian c])
    (make-thread thunk)))

(define (grow! b) (set-box! b (cons (make-bytes 100000) (unbox b))))

;; R7, collection by collection: what a running limited thread's data,
;; reachable only through its continuation marks, is charged to (the
;; limit never triggers; it keeps accounting on); in MB per collection
(define (mark-charges rounds)
  (define c (make-custodian))
  (custodian-limit-memory c (* 4000 MB) c)
  (define out (make-channel))
  (in-custodian c thread
                (lambda ()
                  (with-continuation-mark 'k (for/list ([i (in-range 800)]) (make-bytes 100000))
                    (let ([r (for/list ([i (in-range rounds)])
                               (collect-garbage)
                               (mb (current-memory-use c)))])
                      (channel-put out (cons (length (continuation-mark-set-first #f 'k)) r))))))
  (begin0
    (cdr (channel-get out))
    (custodian-shutdown-all c)))

;; `mark-charges` in a new place, after some major collections there.
;; The place body is at this module's level, which is cheap to
;; instantiate in the place (unlike the test submodule)
(define (mark-charges-in-place rounds)
  (define pl (place ch
                    (define rounds (place-channel-get ch))
                    (for ([i (in-range 6)]) (collect-garbage))
                    (place-channel-put ch (mark-charges rounds))))
  (place-channel-put pl rounds)
  (begin0
    (place-channel-get pl)
    (place-wait pl)))

;; ----------------------------------------
;; E-items (current behavior)

;; E1: allocations reachable only from the limited thread
(define (e1)
  (gc!)
  (define base (current-memory-use))
  (define c (limited-custodian 64))
  (define t (in-custodian c thread (lambda () (let loop ([acc '()]) (loop (cons (make-bytes 100000) acc))))))
  (define-values (how ms peak) (watch c t))
  (row "E1" "allocations reachable only from the limited thread, limit 64 MB"
       'outcome how 'ms ms 'peak-over-base-MB (mb (- peak base)) 'thread-dead (thread-dead? t)))

;; E2: allocations stored in a plain box that the host holds
(define (e2)
  (gc!)
  (define store (box '()))
  (define base (current-memory-use))
  (define c (limited-custodian 64))
  (define t (in-custodian c thread (lambda () (let loop () (grow! store) (loop)))))
  (define-values (how ms peak) (watch c t))
  (row "E2" "allocations stored in a plain box the host holds, limit 64 MB"
       'outcome how 'ms ms 'peak-over-base-MB (mb (- peak base)))
  (set-box! store '()))

;; E3: `thread/suspend-to-kill` under a limit, then resumed with a new custodian
(define (e3)
  (gc!)
  (define c (limited-custodian 64))
  (define result (make-channel))
  (define t (in-custodian c thread/suspend-to-kill
                          (lambda ()
                            (let loop ([acc '()] [n 0])
                              (if (< n 3000)
                                  (loop (cons (make-bytes 100000) acc) (add1 n))
                                  (channel-put result (list 'done (length acc))))))))
  (define-values (how ms peak) (watch c t))
  (row "E3a" "thread/suspend-to-kill under limit 64 MB"
       'outcome how 'ms ms 'thread-dead (thread-dead? t) 'thread-running (thread-running? t))
  (define c2 (limited-custodian 768))
  (thread-resume t c2)
  (row "E3b" "same thread resumed with a new custodian (limit 768 MB)"
       'result (sync/timeout MAX-S result) 'new-custodian-shut-down (custodian-shut-down? c2))
  (custodian-shutdown-all c2))

;; E6: allocations stored in a custodian box of the limited custodian,
;; held strongly by the host
(define (e6)
  (gc!)
  (define c (limited-custodian 64))
  (define cb (make-custodian-box c (box '())))
  (define t (in-custodian c thread
                          (lambda ()
                            (let loop ()
                              (define b (custodian-box-value cb))
                              (when b (grow! b))
                              (loop)))))
  (define-values (how ms peak) (watch c t))
  (row "E6" "allocations stored in a custodian box of the limited custodian, held by the host"
       'outcome how 'ms ms))

;; E7: E6 + `thread/suspend-to-kill`: the shutdown clears the box
(define (e7)
  (gc!)
  (define c (limited-custodian 64))
  (define cb (make-custodian-box c (box '())))
  (define done (make-channel))
  (define t (in-custodian c thread/suspend-to-kill
                          (lambda ()
                            (let loop ([n 0])
                              (cond
                                [(>= n 9000) (channel-put done (list 'done n))]
                                [(custodian-box-value cb)
                                 => (lambda (b) (grow! b) (loop (add1 n)))]
                                [else (channel-put done (list 'page-data-gone-after n))])))))
  (define-values (how ms peak) (watch c t))
  (row "E7a" "E6 + thread/suspend-to-kill, after the limit"
       'outcome how 'thread-dead (thread-dead? t)
       'box-value (if (custodian-box-value cb) 'present 'cleared))
  (define c2 (make-custodian))
  (thread-resume t c2)
  (row "E7b" "the thread resumed with a new custodian sees" 'result (sync/timeout MAX-S done))
  (custodian-shutdown-all c2))

;; E16: a running limited thread whose data is reachable only through
;; its own continuation marks; E16a (local variable) is the control
(define p (make-parameter #f))
(define e16-trials
  (list (list "E16a" "data in a local variable"
              (lambda ()
                (define b (box '()))
                (let loop () (grow! b) (loop) (void (unbox b)))))
        (list "E16b" "data only in a continuation mark"
              (lambda ()
                (with-continuation-mark 'k (box '())
                  (let loop () (grow! (continuation-mark-set-first #f 'k)) (loop) (void)))))
        (list "E16c" "data only through parameterize"
              (lambda ()
                (parameterize ([p (box '())])
                  (let loop () (grow! (p)) (loop) (void)))))))

(define (e16 [ids '("E16a" "E16b" "E16c")])
  (for ([trial (in-list e16-trials)]
        #:when (member (car trial) ids))
    (gc!)
    (define c (limited-custodian 64))
    (define t (in-custodian c thread (caddr trial)))
    (define-values (how ms peak) (watch c t))
    (row (car trial) (format "running limited thread, limit 64 MB: ~a" (cadr trial))
         'outcome how 'ms ms)))

;; E8: retained at detection, relative to the limit; only a 'suspend
;; limit schedules the collections that check it (R4), so a 'shutdown
;; limit shows the overshoot without that
(define (e8-once lim obj [action 'suspend])
  (gc!)
  (define c (limited-custodian lim action))
  (define count (box 0))
  (define cap (quotient (* 1000 MB) obj))
  (define t (in-custodian c thread/suspend-to-kill
                          (lambda ()
                            (let loop ([acc '()] [n 0])
                              (set-box! count n)
                              (when (< n cap)
                                (loop (cons (make-bytes obj) acc) (add1 n)))))))
  (define-values (how ms peak) (watch c t))
  (define retained (* (unbox count) obj))
  (kill-thread t)
  (custodian-shutdown-all c)
  (values how ms retained))

(define e8-combinations '((64 100000) (64 1000) (256 100000) (256 1000)))

(define (ratio retained lim) (/ (round (* 100 (/ retained (* lim MB)))) 100.0))

(define e8-actions '(shutdown suspend))

(define (e8)
  (for* ([action (in-list e8-actions)]
         [combo (in-list e8-combinations)])
    (define-values (how ms retained) (e8-once (car combo) (cadr combo) action))
    (row "E8" (format "retained at detection, ~a limit ~a MB, objects of ~a B" action (car combo) (cadr combo))
         'outcome how 'ms ms 'retained-MB (mb retained) 'ratio-to-limit (ratio retained (car combo)))))

(define (e8-distribution n)
  (for* ([action (in-list e8-actions)]
         [combo (in-list e8-combinations)])
    (define lim (car combo))
    (define runs (for/list ([i (in-range n)])
                   (define-values (how ms retained) (e8-once lim (cadr combo) action))
                   (list how ms (ratio retained lim))))
    (define ratios (sort (map caddr runs) <))
    (define mss (sort (map cadr runs) <))
    (define outcomes (remove-duplicates (map car runs)))
    (define (median l) (list-ref l (quotient (length l) 2)))
    (row "E8" (format "~a runs, ~a limit ~a MB, objects of ~a B" n action lim (cadr combo))
         'outcomes outcomes
         'ratio-min (first ratios) 'ratio-median (median ratios) 'ratio-max (last ratios)
         'ms-median (median mss) 'ms-max (last mss)
         'ratios ratios)))

;; E8 against the host's own live heap: without R4 (a 'shutdown limit),
;; the next major GC (where limits are checked) is scheduled relative to
;; the live size, so the overshoot depends on how much the host retains,
;; not on the limit
(define (e8-host-heap ballast-mbs)
  (for ([ballast-mb (in-list ballast-mbs)])
    (define ballast (for/list ([i (in-range (* 10 ballast-mb))]) (make-bytes 100000)))
    (gc!)
    (for* ([action (in-list e8-actions)]
           [combo (in-list e8-combinations)])
      (define-values (how ms retained) (e8-once (car combo) (cadr combo) action))
      (row "E8h" (format "host retains ~a MB, ~a limit ~a MB, objects of ~a B" ballast-mb action (car combo) (cadr combo))
           'outcome how 'ms ms 'retained-MB (mb retained) 'ratio-to-limit (ratio retained (car combo))))
    (void (length ballast))))

;; R4 cost: a thread keeps `live-mb` of data in a ring and allocates
;; `total-mb` in 100 KB chunks while the host retains `ballast-mb`; the
;; thread's custodian has a 'suspend limit of `limit-mb` (or none), since
;; only a 'suspend limit schedules checks. Reports time and major
;; collections; compare runs with PLT_ACCOUNTING_TRIGGER=off.
(define (count-majors-during thunk)
  (define r (make-log-receiver (current-logger) 'debug 'GC))
  (define v (thunk))
  (let loop ([n 0])
    (define m (sync/timeout 0 r))
    (cond
      [(not m) (values v n)]
      [else
       (define d (vector-ref m 2))
       (loop (if (and (struct? d)
                      (let ([fields (struct->vector d)])
                        (and ((vector-length fields) . > . 1)
                             (eq? 'major (vector-ref fields 1)))))
                 (add1 n)
                 n))])))

(define (r4-churn ballast-mb limit-mb live-mb total-mb)
  (define ballast (for/list ([i (in-range (* 10 ballast-mb))]) (make-bytes 100000)))
  (gc!)
  (define c (make-custodian))
  (when limit-mb (custodian-limit-memory c (* limit-mb MB) c 'suspend))
  (define-values (ms majors)
    (count-majors-during
     (lambda ()
       (define t0 (current-inexact-milliseconds))
       (define t (in-custodian c thread
                               (lambda ()
                                 (define ring (make-vector (* 10 live-mb) #f))
                                 (for ([i (in-range (* 10 total-mb))])
                                   (vector-set! ring (modulo i (vector-length ring)) (make-bytes 100000))))))
       (sync t)
       (round (- (current-inexact-milliseconds) t0)))))
  (row "R4" (format "churn: host +~a MB, 'suspend limit ~a, live ~a MB, allocate ~a MB" ballast-mb (or limit-mb 'none) live-mb total-mb)
       'trigger (or (getenv "PLT_ACCOUNTING_TRIGGER") 'on)
       'suspended (custodian-suspended? c) 'ms ms 'majors majors)
  (custodian-shutdown-all c)
  (void (length ballast)))

(define (r4-bench)
  (r4-churn 500 #f 50 4000)
  (r4-churn 500 1024 50 4000)
  (r4-churn 500 64 50 4000)
  (define ballast (for/list ([i (in-range 5000)]) (make-bytes 100000)))
  (for ([combo (in-list e8-combinations)])
    (define-values (v majors) (count-majors-during (lambda () (call-with-values (lambda () (apply e8-once combo)) list))))
    (row "R4" (format "detection, host +500 MB, 'suspend limit ~a MB, objects of ~a B" (car combo) (cadr combo))
         'trigger (or (getenv "PLT_ACCOUNTING_TRIGGER") 'on)
         'ms (cadr v) 'retained-MB (mb (caddr v)) 'ratio-to-limit (ratio (caddr v) (car combo)) 'majors majors))
  (void (length ballast)))

;; ----------------------------------------

(define e-items
  (list (cons "E1" e1) (cons "E2" e2) (cons "E3" e3) (cons "E6" e6) (cons "E7" e7)
        (cons "E16a" (lambda () (e16 '("E16a"))))
        (cons "E16b" (lambda () (e16 '("E16b"))))
        (cons "E16c" (lambda () (e16 '("E16c"))))
        (cons "E8" e8)))

(module+ main
  (define args (vector->list (current-command-line-arguments)))
  (printf "Racket ~a [~a], ~a\n" (version) (system-type 'vm) (system-type 'machine))
  (cond
    [(not pausing?) (skip!)]
    [(member "--e8" args)
     => (lambda (l) (e8-distribution (string->number (cadr l))))]
    [(member "--r4-bench" args) (r4-bench)]
    [(member "--e8-host-heap" args)
     => (lambda (l) (e8-host-heap (map string->number (cdr l))))]
    [(member "--only" args)
     => (lambda (l)
          (for ([id (in-list (cdr l))])
            ((cdr (or (assoc id e-items) (error 'mem-pause "unknown item: ~a" id))))))]
    [else
     (for ([item (in-list e-items)])
       ((cdr item)))]))

;; ----------------------------------------
;; T-items (feat-mem-pause): run with `raco test mem-pause.rkt`

(module+ test
  (require rackunit
           ffi/unsafe/atomic
           compiler/find-exe)
  (unless pausing? (skip!))
  (when pausing?

  (define (wait-until pred [max-s MAX-S])
    (define deadline (+ (current-inexact-milliseconds) (* 1000 max-s)))
    (let loop ()
      (cond
        [(pred) #t]
        [(> (current-inexact-milliseconds) deadline) #f]
        [else (sync/timeout 0.005 never-evt) (loop)])))

  ;; A thread that allocates `n` chunks of 100 KB and keeps them, then
  ;; reports how many it kept; `progress` holds the count so far
  (define (start-allocator c n progress result)
    (parameterize ([current-custodian c])
      (thread (lambda ()
                (let loop ([acc '()] [i 0])
                  (set-box! progress i)
                  (if (< i n)
                      (loop (cons (make-bytes 100000) acc) (add1 i))
                      (channel-put result (length acc))))))))

  ;; T1, T2, T3: a 'suspend limit suspends instead of shutting down;
  ;; raising the limit and resuming lets the thread finish with its data
  (let ()
    (gc!)
    (define c (make-custodian))
    (define cb (make-custodian-box c 'page-data))
    (custodian-limit-memory c (* 64 MB) c 'suspend)
    (define evt (custodian-limit-evt c))
    (define progress (box 0))
    (define result (make-channel))
    (define t (start-allocator c 3000 progress result))
    (define v (sync/timeout MAX-S evt))
    (check-true (vector? v) "T3: the limit event becomes ready")
    (check-equal? (vector-ref v 0) 'memory)
    (check-true (>= (vector-ref v 1) (* 64 MB)) "T3: used >= limit")
    (check-equal? (vector-ref v 2) (* 64 MB))
    (check-eq? (vector-ref v 3) c)
    (check-false (thread-running? t) "T3: the thread is stopped when the event is ready")
    (check-false (custodian-shut-down? c) "T1: not shut down")
    (check-false (thread-dead? t) "T1: thread alive")
    (check-true (custodian-suspended? c) "T1: suspended")
    (check-equal? (custodian-box-value cb) 'page-data "T1: custodian box keeps its value")
    (define stopped-at (unbox progress))
    (sleep 0.05)
    (check-equal? (unbox progress) stopped-at "T1: no progress while suspended")
    (check-equal? (custodian-memory-limits c) (list (list (* 64 MB) 'suspend c #f)))
    (custodian-set-memory-limit! c (* 512 MB) 'suspend)
    (check-false (sync/timeout 0 evt) "re-arming makes the event unready")
    (custodian-resume-all c)
    (check-equal? (sync/timeout MAX-S result) 3000 "T2: the thread finishes with all its data")
    (custodian-shutdown-all c))

  ;; T4: without re-arming, a triggered limit does not trigger again;
  ;; after re-arming, it triggers again
  (let ()
    (gc!)
    (define c (make-custodian))
    (custodian-limit-memory c (* 64 MB) c 'suspend)
    (define evt (custodian-limit-evt c))
    (define progress (box 0))
    (define result (make-channel))
    (define t (start-allocator c 5000 progress result))
    (define v1 (sync/timeout MAX-S evt))
    (check-true (vector? v1))
    ;; resume without re-arming: the thread runs on past the old limit
    (define p1 (unbox progress))
    (custodian-resume-all c)
    (check-true (wait-until (lambda () (> (unbox progress) (+ p1 500)))) "T4: runs on")
    (gc!)
    (check-false (custodian-suspended? c) "T4: no second trigger without re-arming")
    (check-eq? (sync/timeout 0 evt) v1 "T4: still the first trigger")
    ;; re-arm
    (custodian-set-memory-limit! c (* 256 MB) 'suspend)
    (define v2 (sync/timeout MAX-S evt))
    (check-true (vector? v2) "T4: second trigger")
    (check-false (eq? v1 v2))
    (check-true (>= (vector-ref v2 1) (* 256 MB)))
    (custodian-shutdown-all c)
    (check-eq? (custodian-shutdown-reason c) 'explicit)
    (check-eq? (sync/timeout 0 evt) v2 "ready after shutdown"))

  ;; A subordinate's trigger makes a custodian's event ready when the
  ;; event covers subordinates; by default, it covers only the
  ;; custodian's own limits
  (let ()
    (gc!)
    (define parent (make-custodian))
    (define c (make-custodian parent))
    (custodian-limit-memory c (* 32 MB) c 'suspend)
    (define progress (box 0))
    (define t (start-allocator c 3000 progress (make-channel)))
    (define v (sync/timeout MAX-S (custodian-limit-evt c)))
    (check-true (vector? v))
    (check-eq? (sync/timeout 0 (custodian-limit-evt parent #t)) v)
    (check-false (sync/timeout 0 (custodian-limit-evt parent)))
    (check-false (sync/timeout 0 (custodian-limit-evt parent #f)))
    (custodian-set-memory-limit! c (* 2048 MB) 'suspend)
    (check-false (sync/timeout 0 (custodian-limit-evt parent #t)))
    (check-false (sync/timeout 0 (custodian-limit-evt c)))
    (custodian-shutdown-all parent))

  ;; T9: a suspended custodian's threads can be killed and the custodian
  ;; shut down at once; other custodians keep working meanwhile
  (let ()
    (gc!)
    (define c (make-custodian))
    (custodian-limit-memory c (* 64 MB) c 'suspend)
    (define progress (box 0))
    (define t (start-allocator c 3000 progress (make-channel)))
    (define t2 (parameterize ([current-custodian c]) (thread (lambda () (sync never-evt)))))
    (check-true (vector? (sync/timeout MAX-S (custodian-limit-evt c))))
    (define other (make-custodian))
    (define other-count (box 0))
    (parameterize ([current-custodian other])
      (thread (lambda () (let loop () (set-box! other-count (add1 (unbox other-count))) (sleep 0) (loop)))))
    (define n0 (unbox other-count))
    (sleep 0.05)
    (check-true (> (unbox other-count) n0) "T9: another custodian keeps running")
    (define t0 (current-inexact-milliseconds))
    (kill-thread t)
    (check-true (thread-dead? t))
    (custodian-shutdown-all c)
    (check-true (thread-dead? t2))
    (check-true (< (- (current-inexact-milliseconds) t0) 100) "T9: < 100 ms")
    (custodian-shutdown-all other))

  ;; D3: a single allocation at or above a 'suspend limit suspends the
  ;; allocating thread before the allocation; it proceeds after resuming
  (let ()
    (define c (make-custodian))
    (custodian-limit-memory c (* 16 MB) c 'suspend)
    (define result (make-channel))
    (define t (parameterize ([current-custodian c])
                (thread (lambda () (channel-put result (bytes-length (make-bytes (* 32 MB))))))))
    (define v (sync/timeout MAX-S (custodian-limit-evt c)))
    (check-true (vector? v) "D3: the large allocation triggers the limit")
    (check-true (>= (vector-ref v 1) (* 32 MB)))
    (check-false (thread-running? t))
    (check-false (sync/timeout 0.05 result) "D3: the allocation waits")
    (custodian-set-memory-limit! c (* 128 MB) 'suspend)
    (custodian-resume-all c)
    (check-equal? (sync/timeout MAX-S result) (* 32 MB) "D3: allocation completes")
    (custodian-shutdown-all c))

  ;; T5: memory use at the check that notices a 'suspend limit exceeds
  ;; the limit by at most max(16 MB, limit / 10), whatever the host's
  ;; heap size
  (for ([ballast-mb '(0 300)])
    (define ballast (for/list ([i (in-range (* 10 ballast-mb))]) (make-bytes 100000)))
    (for ([combo (in-list e8-combinations)])
      (define lim (* (car combo) MB))
      (define-values (how ms retained) (e8-once (car combo) (cadr combo) 'suspend))
      (check-equal? how 'limit-suspend)
      (check-true (<= retained (+ lim (max (* 16 MB) (quotient lim 10))))
                  (format "T5: limit ~a MB, objects of ~a B, host +~a MB: retained ~a MB"
                          (car combo) (cadr combo) ballast-mb (mb retained))))
    (void (length ballast)))

  ;; T10: data reachable only through a running thread's marks
  (for ([id '("E16b" "E16c")])
    (gc!)
    (define c (limited-custodian 64))
    (define t (in-custodian c thread (caddr (assoc id e16-trials))))
    (define-values (how ms peak) (watch c t))
    (check-equal? how 'limit-shutdown (format "T10: ~a" id)))

  ;; T10 in a place other than the main one, where the thread object is
  ;; not in the static generation: charged at every collection
  (let ([charges (mark-charges-in-place 8)])
    (check-true (andmap (lambda (m) (>= m 70)) charges)
                (format "T10 in a place: ~a MB" charges)))

  ;; Suspending or shutting down a custodian whose parallel thread is
  ;; allocating large objects (each checked against immediate limits)
  ;; does not deadlock, whether by a call or by a 'suspend limit
  (for ([stop! (list custodian-suspend-all custodian-shutdown-all)])
    (define c (make-custodian))
    (define n (box 0))
    (in-custodian c (lambda (thunk) (thread #:pool 'own thunk))
                  (lambda ()
                    (let loop ([keep #f])
                      (set-box! n (add1 (unbox n)))
                      (loop (make-bytes 100000)))))
    (check-true (wait-until (lambda () (> (unbox n) 100))))
    (for ([i (in-range 20)])
      (stop! c)
      (define n0 (unbox n))
      (sleep 0.005)
      (check-equal? (unbox n) n0 "a stopped parallel thread does not advance")
      (custodian-resume-all c))
    (custodian-shutdown-all c))
  (let ()
    (gc!)
    (define c (limited-custodian 64 'suspend))
    (define n (box 0))
    (define p (in-custodian c (lambda (thunk) (thread #:pool 'own thunk))
                            (lambda ()
                              (let loop ([keep #f])
                                (set-box! n (add1 (unbox n)))
                                (loop (make-bytes 8192))))))
    (check-true (wait-until (lambda () (> (unbox n) 100))))
    (define a (start-allocator c 3000 (box 0) (make-channel)))
    (check-true (vector? (sync/timeout MAX-S (custodian-limit-evt c #f)))
                "the limit triggers while a parallel thread allocates")
    (check-false (thread-running? p))
    (check-false (thread-running? a))
    (custodian-shutdown-all c))

  ;; A parallel thread's memory is charged to its custodian also while
  ;; it runs in a pthread, with its own pool or a shared one
  (for ([pool (list 'own (make-parallel-thread-pool 1))])
    (gc!)
    (define c (limited-custodian 64 'suspend))
    (define n (box 0))
    (define t (in-custodian c (lambda (thunk) (thread #:pool pool thunk))
                            (lambda ()
                              (let loop ([acc '()] [i 0])
                                (set-box! n i)
                                (if (< i 1000)
                                    (loop (cons (make-bytes 100000) acc) (add1 i))
                                    (let spin ([k 0]) (if (eq? k -1) (length acc) (spin (add1 k)))))))))
    (check-true (vector? (sync/timeout MAX-S (custodian-limit-evt c #f)))
                (format "a parallel thread's limit triggers (pool ~a)" pool))
    (check-false (thread-running? t))
    (check-true (< (unbox n) 1000))
    (custodian-shutdown-all c)
    (unless (eq? pool 'own) (parallel-thread-pool-close pool)))

  ;; A parallel thread created under a suspended custodian does not run
  ;; until the custodian is resumed
  (for ([pool (list (make-parallel-thread-pool 4) 'own)])
    (define c (make-custodian))
    (custodian-suspend-all c)
    (define ran (make-vector 200 #f))
    (define ts (in-custodian c (lambda (thunk)
                                 (for/list ([i (in-range 200)])
                                   (thread #:pool pool (lambda () (vector-set! ran i #t)))))
                             void))
    (sleep 0.2)
    (check-equal? (for/sum ([v (in-vector ran)]) (if v 1 0)) 0
                  (format "none ran while suspended (pool ~a)" pool))
    (custodian-resume-all c)
    (check-true (wait-until (lambda () (for/and ([v (in-vector ran)]) v)))
                (format "all ran after the resume (pool ~a)" pool))
    (custodian-shutdown-all c)
    (unless (eq? pool 'own) (parallel-thread-pool-close pool)))

  ;; A custodian without a superior cannot be suspended, since nothing
  ;; could resume it; in a fresh process, whose initial custodian is the
  ;; root
  (for ([expr '((custodian-suspend-all (current-custodian))
                (custodian-limit-memory (current-custodian) 1000000000 (current-custodian) 'suspend))])
    (define-values (sp out in err)
      (subprocess #f #f (current-error-port) (find-exe) "-l" "racket/base" "-e"
                  (format "~s" `(exit (with-handlers ([exn:fail:contract? (lambda (e) 0)]) ,expr 1)))))
    (close-output-port in)
    (check-true (and (sync/timeout MAX-S sp) #t) (format "~s returns" expr))
    (check-equal? (subprocess-status sp) 0 (format "~s is rejected" expr))
    (close-input-port out))

  ;; A custodian just below its 'suspend limit does not make every
  ;; collection a major one while the program allocates only
  ;; short-lived objects
  (let ()
    (gc!)
    (define c (limited-custodian 64 'suspend))
    (define cb (make-custodian-box c (for/list ([i (in-range 600)]) (make-bytes 100000))))
    (in-custodian c thread (lambda () (sync never-evt)))
    (gc!)
    (define-values (v majors)
      (count-majors-during
       (lambda ()
         (for ([i (in-range (* 1024 1024))])
           (void (make-bytes 1000))))))
    (check-true (< majors 5) (format "~a major collections for 1 GB of garbage" majors))
    (check-false (custodian-suspended? c))
    (void (custodian-box-value cb))
    (custodian-shutdown-all c))

  ;; A trigger that is queued but not yet acted on when its limit is
  ;; replaced is dropped
  (let ()
    (define c (make-custodian))
    (define cb (make-custodian-box c (make-bytes (* 20 MB))))
    (in-custodian c thread (lambda () (let loop () (sleep 0.01) (loop))))
    (custodian-limit-memory c MB c 'suspend)
    (start-atomic)
    (collect-garbage) ; queues the trigger; the scheduler cannot act on it yet
    (custodian-set-memory-limit! c (* 500 MB) 'suspend)
    (end-atomic)
    (sleep 0.05)
    (check-false (custodian-suspended? c) "a replaced limit does not suspend")
    (check-false (sync/timeout 0 (custodian-limit-evt c)))
    (check-equal? (custodian-memory-limits c) (list (list (* 500 MB) 'suspend c #t)))
    (void (custodian-box-value cb))
    (custodian-shutdown-all c))

  ;; A 'suspend limit armed after the custodian's data exists and after
  ;; a major collection still bounds the overshoot (R4)
  (let ()
    (gc!)
    (define c (make-custodian))
    (define go (make-semaphore))
    (define count (box 0))
    (define t (in-custodian c thread
                            (lambda ()
                              (define acc (for/list ([i (in-range 560)]) (make-bytes 100000)))
                              (set-box! count 560)
                              (semaphore-wait go)
                              (let loop ([acc acc] [n 560])
                                (set-box! count n)
                                (when (< n 6000)
                                  (loop (cons (make-bytes 100000) acc) (add1 n)))))))
    (check-true (wait-until (lambda () (= (unbox count) 560))))
    (collect-garbage)
    (custodian-limit-memory c (* 64 MB) c 'suspend)
    (semaphore-post go)
    (check-true (wait-until (lambda () (or (custodian-suspended? c) (thread-dead? t)))))
    (define retained (* (unbox count) 100000))
    (check-true (custodian-suspended? c))
    (check-true (<= retained (* 80 MB)) (format "armed late: retained ~a MB" (mb retained)))
    (custodian-shutdown-all c))

  ;; A 'suspend limit on a custodian with nothing to account for does
  ;; not cause major collections
  (let ()
    (gc!)
    (define-values (v0 base-majors)
      (count-majors-during (lambda () (length (for/list ([i (in-range 3000)]) (make-bytes 100000))))))
    (gc!)
    (define c (limited-custodian 32 'suspend))
    (define-values (v1 majors)
      (count-majors-during (lambda () (length (for/list ([i (in-range 3000)]) (make-bytes 100000))))))
    (check-true (<= majors (+ base-majors 2))
                (format "~a major collections, ~a without the limit" majors base-majors))
    (custodian-shutdown-all c))

  ;; An account root is charged to its custodian, itself included, and
  ;; not also to a superior custodian that holds it: whether it is
  ;; copied (vectors), marked in place (large vectors), or the cdr of a
  ;; pair that the superior holds
  (let ()
    (define (charges make-roots make-holder)
      (define P (make-custodian))
      (define C (make-custodian P))
      (custodian-limit-memory P (* 4000 MB) P) ; keeps accounting on
      ;; only `P` holds the roots (through `hb`), so that the main
      ;; thread does not reach them first
      (define hb (let ([roots (make-roots)])
                   (for ([v (in-list roots)]) (custodian-account-root! C v))
                   (make-custodian-box P (make-holder roots))))
      (begin0
        (for/list ([i (in-range 4)])
          (collect-garbage)
          (define p (current-memory-use P))
          (define c (current-memory-use C))
          (cons (- p c) c))
        (void (custodian-box-value hb))
        (custodian-shutdown-all P)))
    (define (check-charges what rs size)
      (for ([r (in-list rs)])
        (check-true (< (car r) (quotient size 10))
                    (format "~a: ~a KB charged to the holder directly" what (quotient (car r) 1024)))
        (check-true (>= (cdr r) size)
                    (format "~a: ~a KB charged to the root's custodian" what (quotient (cdr r) 1024)))))
    (check-charges "copied vectors"
                   (charges (lambda () (for/list ([i 10]) (make-vector 100000 0))) list->vector)
                   (* 10 8 100000))
    (check-charges "vectors marked in place"
                   (charges (lambda () (for/list ([i 3]) (make-vector 400000 0))) list->vector)
                   (* 3 8 400000))
    (check-charges "cdr of a held pair"
                   (charges (lambda () (list (cons (make-bytes (* 8 MB)) '())))
                            (lambda (roots) (cons 1 (car roots))))
                   (* 8 MB))))
  )
