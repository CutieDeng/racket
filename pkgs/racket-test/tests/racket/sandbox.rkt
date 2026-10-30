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
  (define (allocate n) ; keeps n chunks of 100 KB
    (length (for/fold ([acc '()]) ([i (in-range n)]) (cons (make-bytes 100000) acc))))
  (define (resource-exn? resource)
    (lambda (e) (and (exn:fail:resource? e) (eq? resource (exn:fail:resource-resource e)))))

  (when pausing?
    ;; a stopped memory limit reports use and limit
    (define e (with-handlers ([exn:fail:resource? values])
                (call-with-limits #f 32 (lambda () (allocate 1000)))))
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
    (kill-evaluator gev)))
