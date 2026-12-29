#lang racket/base
(require racket/sandbox)

(define (exn:fail:resource:time? x)
  (and (exn:fail:resource? x)
       (eq? 'deep-time (exn:fail:resource-resource x))))

(module+ test
  (require rackunit)

  (define n 1)
  (check-equal?
   (with-deep-time-limit
     n
     (begin (sleep (sub1 n)) 'done))
   'done)
  (check-equal?
   (call-with-values
    (lambda ()
      (with-deep-time-limit
        n
        (kill-thread (current-thread))))
    list)
   null)
  (check-exn
   exn:fail:resource:time?
   (λ ()
     (with-deep-time-limit
      n
      (sleep (add1 n)))))
  (check-exn
   exn:fail:resource:time?
   (λ ()
     (with-deep-time-limit
      n
      (thread (λ () (sleep (add1 n)))))))
  (check-exn
   exn:fail:resource:time?
   (λ ()
     (with-deep-time-limit
      n
      (subprocess (current-output-port) 
                  #f ; because (current-input-port) = /dev/null in DrDr mode
                  (current-error-port)
                  (find-executable-path "cat")))))
  (check-exn
   exn:fail:resource:time?
   (λ ()
     (with-deep-time-limit
      n
      (thread (λ ()
                (thread (λ () (sleep (add1 n)))))))))
  (check-exn
   exn:fail:resource:time?
   (λ ()
     (with-deep-time-limit
      n
      (parameterize ([current-custodian (make-custodian)])
        (thread (λ () (sleep (add1 n)))))))))

;; Limit handlers (suspend instead of stopping), the evaluator's pause
;; interface, and resource exceptions with use and limit; these need
;; custodians that suspend on memory limits
(module+ test
  (define MB (* 1024 1024))
  (define pausing? (and (custodian-memory-accounting-available?)
                        (dynamic-require ''#%kernel 'custodian-limit-evt (lambda () #f))
                        #t))
  ;; CS-only, looked up dynamically so that this module compiles elsewhere
  (define custodian-suspended? (dynamic-require ''#%kernel 'custodian-suspended? (lambda () #f)))
  (define (allocate n) ; keeps n chunks of 100 KB
    (length (for/fold ([acc '()]) ([i (in-range n)]) (cons (make-bytes 100000) acc))))
  (define (resource-exn? resource)
    (lambda (e) (and (exn:fail:resource? e) (eq? resource (exn:fail:resource-resource e)))))

  (when pausing?
    ;; a stopped memory limit reports use and limit; such a limit is
    ;; checked at major collections that happen anyway, so force one
    ;; while the data is held
    (define e (with-handlers ([exn:fail:resource? values])
                (call-with-limits #f 32 (lambda ()
                                          (define l (for/list ([i (in-range 1000)])
                                                      (make-bytes 100000)))
                                          (collect-garbage)
                                          (length l)))))
    (check-pred (resource-exn? 'memory) e)
    (check-equal? (exn:fail:resource-limit e) (* 32 MB))
    (check-true (>= (exn:fail:resource-used e) (* 32 MB)))

    ;; S-T1: the handler raises the limit and the evaluation continues
    (define calls '())
    (check-equal?
     (parameterize ([sandbox-memory-limit-handler
                     (lambda (used limit)
                       (set! calls (cons (list used limit) calls))
                       (* 2 limit))])
       (call-with-limits #f 32 (lambda () (allocate 1000))))
     1000)
    (check-true (pair? calls))
    (for ([c (in-list calls)])
      (check-true (>= (car c) (cadr c))))

    ;; S-T1: the handler declines
    (define e2 (with-handlers ([exn:fail:resource? values])
                 (parameterize ([sandbox-memory-limit-handler (lambda (used limit) #f)])
                   (call-with-limits #f 32 (lambda () (allocate 1000))))))
    (check-pred (resource-exn? 'memory) e2)
    (check-equal? (exn:fail:resource-limit e2) (* 32 MB))
    (check-exn exn:fail:contract?
               (lambda ()
                 (parameterize ([sandbox-memory-limit-handler (lambda (used limit) 'more)])
                   (call-with-limits #f 32 (lambda () (allocate 1000))))))

    ;; S-T2: a time limit suspends, and the handler extends it
    (define time-calls '())
    (check-equal?
     (parameterize ([sandbox-time-limit-handler
                     (lambda (used limit)
                       (set! time-calls (cons (list used limit) time-calls))
                       (* 3 limit))])
       (call-with-limits 0.2 #f (lambda () (sleep 0.4) 'done)))
     'done)
    (check-equal? time-calls '((200 200)))
    (define e3 (with-handlers ([exn:fail:resource? values])
                 (parameterize ([sandbox-time-limit-handler (lambda (used limit) #f)])
                   (call-with-limits 0.2 #f (lambda () (sleep 1) 'done)))))
    (check-pred (resource-exn? 'time) e3)
    (check-equal? (exn:fail:resource-used e3) 200)
    (check-equal? (exn:fail:resource-limit e3) 200)

    ;; S-T2: time spent suspended on the memory limit does not count
    (check-equal?
     (parameterize ([sandbox-memory-limit-handler (lambda (used limit) (sleep 0.6) (* 4 limit))])
       (call-with-limits 0.4 32 (lambda () (allocate 600) 'done)))
     'done)

    ;; S2: an evaluator that pauses on its per-expression memory limit
    (define (start ev expr)
      (define ch (make-channel))
      (thread (lambda ()
                (channel-put ch (with-handlers ([exn:fail? values]) (ev expr)))))
      ch)
    (define (wait-paused ev)
      (let loop ([n 0])
        (or (evaluator-paused ev)
            (and (< n 2000)
                 (begin (sleep 0.01) (loop (add1 n)))))))
    (define ev (parameterize ([sandbox-memory-limit 512]
                              [sandbox-eval-limits '(30 32)]
                              [sandbox-memory-limit-handler 'pause])
                 (make-evaluator 'racket/base)))
    (check-false (evaluator-paused ev))
    (check-exn exn:fail? (lambda () (evaluator-resume! ev #:memory-limit 64)))
    (define ch (start ev '(length (for/fold ([acc '()]) ([i (in-range 600)])
                                    (cons (make-bytes 100000) acc)))))
    (define state (wait-paused ev))
    (check-true (vector? state))
    (check-equal? (vector-ref state 0) 'memory)
    (check-true (>= (vector-ref state 1) (* 32 MB)))
    (check-equal? (vector-ref state 2) (* 32 MB))
    (check-false (sync/timeout 0.05 ch))
    (check-exn exn:fail:contract? (lambda () (evaluator-resume! ev)))
    (evaluator-resume! ev #:memory-limit 128)
    (check-equal? (sync/timeout 30 ch) 600)
    (check-false (evaluator-paused ev))
    ;; terminating a paused evaluation raises the resource exception
    (define ch2 (start ev '(length (for/fold ([acc '()]) ([i (in-range 2000)])
                                     (cons (make-bytes 100000) acc)))))
    (check-true (vector? (wait-paused ev)))
    (evaluator-terminate! ev)
    (check-pred (resource-exn? 'memory) (sync/timeout 30 ch2))
    (check-true (evaluator-alive? ev))
    (check-equal? (ev '(+ 1 2)) 3)
    (kill-evaluator ev)

    ;; S2: pausing on the time limit
    (define tev (parameterize ([sandbox-eval-limits '(0.3 #f)]
                               [sandbox-time-limit-handler 'pause])
                  (make-evaluator 'racket/base)))
    (define tch (start tev '(begin (sleep 0.6) 'done)))
    (define tstate (wait-paused tev))
    (check-equal? tstate (vector 'time 300 300))
    ;; a new limit is checked as it is installed: finite, in whole
    ;; milliseconds, and larger than the one reached
    (check-exn exn:fail? (lambda () (evaluator-resume! tev #:time-limit +inf.0)))
    (check-exn exn:fail? (lambda () (evaluator-resume! tev #:time-limit 0.3002)))
    (check-equal? (evaluator-paused tev) tstate "still paused after rejected resumes")
    (evaluator-resume! tev #:time-limit 2)
    (check-equal? (sync/timeout 30 tch) 'done)
    (kill-evaluator tev)

    ;; S1: the evaluator's overall memory limit with a handler
    (define gev (parameterize ([sandbox-memory-limit 128]
                               [sandbox-eval-limits #f]
                               [sandbox-memory-limit-handler (lambda (used limit) (* 4 limit))])
                  (make-evaluator 'racket/base)))
    (check-equal? (gev '(length (for/fold ([acc '()]) ([i (in-range 1500)])
                                  (cons (make-bytes 100000) acc))))
                  1500)
    (kill-evaluator gev)

    ;; `(within s thunk)`: the thunk's result or exception, or 'timeout
    (define (within s thunk)
      (define ch (make-channel))
      (define t (thread (lambda ()
                          (channel-put ch (with-handlers ([(lambda (e) #t) values])
                                            (thunk))))))
      (or (sync/timeout s ch)
          (begin (kill-thread t) 'timeout)))
    (define (paused-evaluator global-mb eval-mb)
      (parameterize ([sandbox-memory-limit global-mb]
                     [sandbox-eval-limits (and eval-mb (list 30 eval-mb))]
                     [sandbox-memory-limit-handler 'pause])
        (make-evaluator 'racket/base)))
    (define (allocate-expr n)
      `(length (for/fold ([acc '()]) ([i (in-range ,n)]) (cons (make-bytes 100000) acc))))

    ;; a pause is answered once: right after a resume the evaluator is
    ;; not paused, and a second resume is an error
    (define aev (paused-evaluator 512 32))
    (define ach (start aev (allocate-expr 600)))
    (check-true (vector? (wait-paused aev)))
    (check-true (immutable? (evaluator-paused aev)))
    (evaluator-resume! aev #:memory-limit 256)
    (check-false (evaluator-paused aev))
    (check-exn exn:fail? (lambda () (evaluator-resume! aev #:memory-limit 512)))
    (check-equal? (sync/timeout 30 ach) 600)
    ;; killing a paused evaluator ends the pause
    (define ach2 (start aev (allocate-expr 600)))
    (check-true (vector? (wait-paused aev)))
    (kill-evaluator aev)
    (check-false (evaluator-paused aev))
    (check-equal? (within 5 (lambda () (evaluator-terminate! aev))) (void))
    (check-pred exn:fail? (within 5 (lambda () (evaluator-resume! aev #:memory-limit 64))))
    (check-pred exn:fail? (sync/timeout 5 ach2))

    ;; while the initial program runs, 'pause stops: nothing could resume
    (check-pred (resource-exn? 'time)
                (within 10 (lambda ()
                             (parameterize ([sandbox-eval-limits '(0.2 #f)]
                                            [sandbox-time-limit-handler 'pause])
                               (make-evaluator 'racket/base '(sleep 1))))))

    ;; an evaluation's own limit and the overall limit pause one after
    ;; the other, each reported and answered in turn
    (define bev (paused-evaluator 80 32))
    (define bch (start bev (allocate-expr 1200)))
    (define s1 (wait-paused bev))
    (check-equal? (vector-ref s1 2) (* 32 MB))
    (evaluator-resume! bev #:memory-limit 2048)
    (define s2 (wait-paused bev))
    (check-equal? (vector-ref s2 2) (* 80 MB))
    (evaluator-resume! bev #:memory-limit 4096)
    (check-equal? (sync/timeout 30 bch) 1200)
    (kill-evaluator bev)
    ;; flushing the original plumber does not wait for an evaluator
    ;; that its overall limit paused while it was idle
    (define iev (paused-evaluator 96 #f))
    (iev '(define bg (thread (lambda ()
                               (let loop ([acc '()])
                                 (sleep 0.001)
                                 (loop (cons (make-bytes 100000) acc)))))))
    (check-true (vector? (wait-paused iev)))
    (check-equal? (within 5 (lambda () (plumber-flush-all (current-plumber)))) (void))
    (kill-evaluator iev)

    ;; time while suspended from outside does not count, also for a
    ;; time limit without a handler
    (check-equal?
     (parameterize ([sandbox-memory-limit-handler (lambda (used limit) (sleep 0.6) (* 4 limit))])
       (call-with-limits #f 48
         (lambda ()
           (parameterize ([sandbox-memory-limit-handler #f])
             (call-with-limits 0.4 #f (lambda () (allocate 800)))))))
     800)

    ;; the memory limit triggers while the time handler runs: the
    ;; evaluation stays suspended until the memory handler answers
    (let ()
      (define holder (box #f))
      (define cust (box #f))
      (define counter 0)
      (define mem-log #f)
      (check-equal?
       (parameterize ([sandbox-time-limit-handler
                       (lambda (used limit)
                         ;; only the evaluation reaches the data
                         (define b (unbox holder))
                         (set-box! holder #f)
                         (set-box! b (make-bytes (* 40 MB)))
                         (collect-garbage)
                         (sleep 0.05)
                         (* 10 limit))]
                      [sandbox-memory-limit-handler
                       (lambda (used limit)
                         (define c0 counter)
                         (sleep 0.2)
                         (set! mem-log (list (custodian-suspended? (unbox cust)) (- counter c0)))
                         (* 10 limit))])
         (call-with-limits 0.3 32
           (lambda ()
             (define b (box #f))
             (set-box! holder b)
             (set-box! cust (current-custodian))
             (define t0 (current-inexact-milliseconds))
             (let loop ()
               (set! counter (add1 counter))
               (when (< (- (current-inexact-milliseconds) t0) 1000) (loop)))
             (bytes-length (unbox b)))))
       (* 40 MB))
      (check-equal? mem-log '(#t 0)))

    ;; threads left behind by an evaluation are stopped by its memory
    ;; limit, as without a handler
    (let ()
      (define calls 0)
      (define bg (parameterize ([sandbox-memory-limit-handler
                                 (lambda (used limit) (set! calls (add1 calls)) (* 2 limit))])
                   (call-with-limits #f 32
                     (lambda ()
                       (thread (lambda ()
                                 (let loop ([acc '()])
                                   (sleep 0.001)
                                   (loop (cons (make-bytes 100000) acc)))))))))
      (check-true (and (sync/timeout 20 (thread-dead-evt bg)) #t))
      (check-equal? calls 0))

    ;; a handler runs outside the sandbox
    (let ()
      (define guard (current-security-guard))
      (define seen #f)
      (define hev (parameterize ([sandbox-memory-limit 512]
                                 [sandbox-eval-limits '(30 32)]
                                 [sandbox-memory-limit-handler
                                  (lambda (used limit)
                                    (set! seen (eq? guard (current-security-guard)))
                                    (* 4 limit))])
                    (make-evaluator 'racket/base)))
      (check-equal? (hev (allocate-expr 600)) 600)
      (check-true seen)
      (kill-evaluator hev))

    ;; killing an evaluator with a handler for its overall limit leaves
    ;; no thread behind
    (let ([wc (make-custodian)])
      (parameterize ([current-custodian wc])
        (for ([i (in-range 5)])
          (define ev (parameterize ([sandbox-memory-limit 64]
                                    [sandbox-eval-limits #f]
                                    [sandbox-memory-limit-handler (lambda (u l) (* 2 l))])
                       (make-evaluator 'racket/base)))
          (ev '(+ 1 2))
          (kill-evaluator ev)))
      (sleep 0.1)
      (check-equal? (let loop ([c wc])
                      (for/sum ([v (in-list (custodian-managed-list c (current-custodian)))])
                        (cond [(custodian? v) (loop v)]
                              [(and (thread? v) (not (thread-dead? v))) 1]
                              [else 0])))
                    0)
      (custodian-shutdown-all wc))

    ;; a handler that changes its current custodian does not change the
    ;; supervisor's
    (check-equal? (within 10 (lambda ()
                               (parameterize ([sandbox-memory-limit-handler
                                               (lambda (u l) (current-custodian (make-custodian)) (* 4 l))])
                                 (call-with-limits #f 32 (lambda () (allocate 600))))))
                  600)

    ;; time while an evaluation suspends its own thread counts against its
    ;; time limit: under a handler, and nested in another limit
    (check-pred (resource-exn? 'time)
                (within 10 (lambda ()
                             (parameterize ([sandbox-time-limit-handler (lambda (u l) #f)])
                               (call-with-limits 0.3 #f (lambda () (thread-suspend (current-thread))))))))
    (check-pred (resource-exn? 'time)
                (within 3 (lambda ()
                            (call-with-limits 5 #f
                              (lambda ()
                                (call-with-limits 0.3 #f
                                  (lambda () (thread-suspend (current-thread)))))))))

    ;; host-side threads and custodians under `c`, not counting dead threads
    (define (live-under c)
      (let loop ([c c])
        (for/sum ([v (in-list (custodian-managed-list c (current-custodian)))])
          (cond [(custodian? v) (+ 1 (loop v))]
                [(and (thread? v) (not (thread-dead? v))) 1]
                [else 0]))))
    (define (eventually-zero c)
      (for/or ([i (in-range 50)])
        (collect-garbage)
        (or (zero? (live-under c))
            (begin (sync/timeout 0.1 never-evt) #f))))

    ;; with an overall memory handler, `exit` or an end of input in the
    ;; sandbox leaves no thread or custodian behind
    (for ([how '(exit eof)])
      (define host (make-custodian))
      (define ev (parameterize ([current-custodian host]
                                [sandbox-memory-limit 100]
                                [sandbox-eval-limits #f]
                                [sandbox-memory-limit-handler (lambda (u l) (* 2 l))])
                   (make-evaluator 'racket/base)))
      (with-handlers ([void void]) (ev (if (eq? how 'exit) '(exit) eof)))
      (check-true (eventually-zero host) (format "left after ~a" how))
      (custodian-shutdown-all host))

    ;; a thread that an evaluation leaves behind when it runs out of time
    ;; is under the memory limit as without a handler (it is not suspended
    ;; forever when it reaches the limit)
    (let ()
      (define leftover #f)
      (check-pred (resource-exn? 'time)
                  (within 10 (lambda ()
                               (parameterize ([sandbox-memory-limit-handler (lambda (u l) (* 2 l))])
                                 (call-with-limits 0.2 32
                                   (lambda ()
                                     (set! leftover (thread (lambda () (sleep 0.3) (allocate 1000))))
                                     (sleep 10)))))))
      (check-true (for/or ([i (in-range 50)])
                    (collect-garbage)
                    (or (thread-dead? leftover)
                        (begin (sync/timeout 0.1 never-evt) #f)))
                  "leftover stopped at the limit"))

    ;; when the initial program fails, nothing can answer a 'pause, so a
    ;; thread that it leaves behind is stopped at the overall limit
    (let ()
      (define host (make-custodian))
      (check-pred exn:fail?
                  (with-handlers ([exn:fail? values])
                    (parameterize ([current-custodian host]
                                   [sandbox-memory-limit 40]
                                   [sandbox-eval-limits #f]
                                   [sandbox-memory-limit-handler 'pause])
                      (make-evaluator 'racket/base
                                      '(define t (thread (lambda ()
                                                           (sleep 0.2)
                                                           (let loop ([l '()] [n 0])
                                                             (when (< n 100)
                                                               (loop (cons (make-bytes (* 1024 1024)) l) (add1 n))))
                                                           (sleep 1000))))
                                      '(error 'boom "initial program failed")))))
      (check-true (eventually-zero host) "left after a failed initial program")
      (custodian-shutdown-all host))

    ;; code in a sandbox that shares this library's instance does not get
    ;; the evaluator's supervisor context: a limit handler that it
    ;; installs runs in the sandbox
    (let ()
      (define secret (build-path (find-system-path 'temp-dir)
                                 (format "sandbox-secret-~a" (current-milliseconds))))
      (call-with-output-file secret (lambda (o) (write 'secret o)) #:exists 'truncate)
      (define ev (parameterize ([sandbox-namespace-specs (append (sandbox-namespace-specs) '(racket/sandbox))]
                                [sandbox-memory-limit #f]
                                [sandbox-eval-limits '(10 #f)])
                   (make-evaluator 'racket/base)))
      (define r
        (ev `(begin
               (require racket/sandbox)
               (define seen #f)
               (parameterize ([sandbox-time-limit-handler
                               (lambda (u l)
                                 (set! seen (with-handlers ([exn:fail? exn-message])
                                              (call-with-input-file ,(path->string secret) read)))
                                 #f)])
                 (with-handlers ([void void])
                   (call-with-limits 0.1 #f (lambda () (sleep 1)))))
               seen)))
      (kill-evaluator ev)
      (delete-file secret)
      (check-true (and (string? r) (regexp-match? #rx"access denied" r))
                  (format "handler in the sandbox read the file: ~s" r)))

    ;; an infinite time limit is no time limit, also with a handler, which
    ;; then still raises a memory limit that an evaluation reaches
    (let ()
      (define ev (parameterize ([sandbox-memory-limit #f]
                                [sandbox-eval-limits (list +inf.0 64)]
                                [sandbox-memory-limit-handler (lambda (u l) (* 4 l))])
                   (make-evaluator 'racket/base)))
      (check-equal? (within 20 (lambda ()
                                 (list (ev '(+ 1 2))
                                       (ev '(length (for/list ([i (in-range 1000)])
                                                      (make-bytes 100000)))))))
                    '(3 1000))
      (kill-evaluator ev))))

;; Memory regions (`sandbox-memory-region`): a limit is checked against
;; the memory allocated in the evaluation's region
(module+ test
  (let ()
    (define MB (* 1024 1024))
    (define regions? (and (dynamic-require ''#%kernel 'make-memory-region-custodian (lambda () #f)) #t))
    (define (resource-exn? resource)
      (lambda (e) (and (exn:fail:resource? e) (eq? resource (exn:fail:resource-resource e)))))
    (when regions?
      ;; a per-evaluation limit fires at the same point in repeated runs
      (define (count-at-limit)
        (define ev (parameterize ([sandbox-memory-region #t]
                                  [sandbox-memory-limit #f]
                                  [sandbox-eval-limits (list #f 16)])
                     (make-evaluator 'racket/base)))
        (ev '(define n 0))
        (define e (with-handlers ([exn:fail:resource? values])
                    (ev '(let loop ([kept '()])
                           (set! n (add1 n))
                           (loop (cons (make-bytes 1000) kept))))))
        (begin0
          (list e (ev 'n))
          (kill-evaluator ev)))
      (define r1 (count-at-limit))
      (define r2 (count-at-limit))
      (check-pred (resource-exn? 'memory) (car r1))
      (check-pred (resource-exn? 'memory) (car r2))
      ;; about 1 KB each, with the evaluation's own allocation counted too
      (check-true (< 8000 (cadr r1) 17000) (format "count ~a" (cadr r1)))
      ;; a collection that leaves the region less than 1/16 of its limit
      ;; under it lets it grow 1/16 of the limit (1 MB here) before the next
      ;; check (`region_trigger_after` in Chez Scheme's "region-calc.h"), so
      ;; where the limit fires varies by up to about 1016 of these, plus a
      ;; segment or two before the collection runs
      (check-true (< (abs (- (cadr r1) (cadr r2))) 1200) (format "counts ~a" (list (cadr r1) (cadr r2))))

      ;; a value that the host keeps still counts against the sandbox
      (define ev (parameterize ([sandbox-memory-region #t]
                                [sandbox-memory-limit 40]
                                [sandbox-eval-limits #f])
                   (make-evaluator 'racket/base)))
      (define kept (ev '(make-bytes (* 30 1024 1024))))
      (check-exn exn:fail? (lambda () (ev '(define more (make-bytes (* 20 1024 1024))))))
      (check-false (evaluator-alive? ev))
      (check-equal? (bytes-length kept) (* 30 MB)))))
