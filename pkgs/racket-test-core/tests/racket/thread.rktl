

(load-relative "loadtest.rktl")

(Section 'threads)

(define SLEEP-TIME 0.1)

;; ----------------------------------------

(define t (thread (lambda () 8)))
(test #t thread? t)

(arity-test thread 1 1)
(err/rt-test (thread 5) type?)
(err/rt-test (thread (lambda (x) 8)) type?)
(err/rt-test (thread 5 #:keep 8) type?)
(arity-test thread? 1 1)

(test-values (list '() '(#:keep #:pool)) (lambda () (procedure-keywords thread)))

(test #f struct-predicate-procedure? thread?)
(test #f struct-predicate-procedure? evt?)
(test #f struct-type-property-predicate-procedure? evt?)

;; ----------------------------------------
;; Thread sets

(define (test-set-balance as bs cs ds
			  sa sb sc sd
			  a% b% c% d%)
  (when (and (run-unreliable-tests? 'timing)
             (equal? "" Section-prefix))
    (let ([a (box 0)]
          [b (box 0)]
          [c (box 0)]
          [d (box 0)]
          [stop? #f])

      (define (go box s s-amt)
        (parameterize ([current-thread-group s])
          (thread (lambda ()
                    (let loop ()
                      (set-box! box (add1 (unbox box)))
                      (sleep s-amt)
                      (unless stop?
                        (loop)))))))
      
      (go a as sa)
      (go b bs sb)
      (go c cs sc)
      (go d ds sd)

      (sleep SLEEP-TIME)

      (set! stop? #t)

      (let ([va (/ (unbox a) a%)]
            [vb (unbox b)]
            [vc (unbox c)]
            [vd (unbox d)])
        (define (roughly= x y)
          (<= (- (* (- x 1) 0.9) 10) y (+ (* (+ x 1) 1.1) 10)))

        (test #t roughly= vb (* b% va))
        (test #t roughly= vc (* c% va))
        (test #t roughly= vd (* d% va))))))

;; Simple test:
(let ([ts (make-thread-group)])
  (test-set-balance (current-thread-group) ts ts ts
		    0 0 0 0
		    1 1/3 1/3 1/3))

;; Make two sets, should be balanced:
(let ([ts1 (make-thread-group)]
      [ts2 (make-thread-group)])
  (test-set-balance ts1 ts2 ts2 ts1
		    0 0 0 0
		    1 1 1 1))

;; Like first test, but with an explicit "root" set
(let* ([ts1 (make-thread-group)]
       [ts2 (make-thread-group ts1)])
  (test-set-balance ts1 ts2 ts2 ts2
		    0 0 0 0
		    1 1/3 1/3 1/3))

;; Like second test, but with an explicit "root" set
(let* ([ts0 (make-thread-group)]
       [ts1 (make-thread-group ts0)]
       [ts2 (make-thread-group ts0)])
  (test-set-balance ts1 ts2 ts2 ts1
		    0 0 0 0
		    1 1 1 1))

;; Check that suspended threads don't break
;;  scheduling. (The test really continues past this
;;  one, since the threads don't die right away.)
(let* ([ts0 (make-thread-group)]
       [ts1 (make-thread-group ts0)]
       [ts2 (make-thread-group ts0)])
  (test-set-balance ts1 ts2 ts2 ts1
		    0 0 (* SLEEP-TIME 10) (* SLEEP-TIME 10)
		    1 1 0 0))

(arity-test make-thread-group 0 1)
(err/rt-test (make-thread-group 5) type?)
(arity-test thread-group? 1 1)
(test #t thread-group? (make-thread-group))
(test #f thread-group? 5)
(arity-test current-thread-group 0 1)
(err/rt-test (current-thread-group 5))

;; ----------------------------------------

; Should be able to make an arbitrarily deep chain of custodians
; if only the first & last are accssible:
(test #t custodian?
      (let loop ([n 1000][c (current-custodian)])
	(if (zero? n)
	    c
	    (loop (sub1 n) (make-custodian c)))))

(define result 0)
(define th1 0)
(define set-ready
  (let ([s (make-semaphore 1)]
	[r #f])
    (lambda (v)
      (semaphore-wait s)
      (begin0
       r
       (set! r v)
       (semaphore-post s)))))
(define cm (make-custodian))
(define th2 (parameterize ([current-custodian cm])
              (thread 
	       (lambda ()
		 (let ([cm2 (make-custodian cm)])
		   (parameterize ([current-custodian cm2])
		      (set! th1 (thread 
				 (lambda ()
				   (let loop ()
				     (let ([r (set-ready #f)])
				       (sync (system-idle-evt))
				       (set! result (add1 result))
				       (when r (semaphore-post r)))
				     (loop)))))))))))
(define start result)
(let ([r (make-semaphore)])
  (set-ready r)
  (semaphore-wait r))
(test #f eq? start result)
(kill-thread th2)
(set! start result)
(let ([r (make-semaphore)])
  (set-ready r)
  (semaphore-wait r))
(test #f eq? start result)
(test #t thread-running? th1)
(test #f thread-dead? th1)
(test #f custodian-shut-down? cm)
(custodian-shutdown-all cm)
(test #t custodian-shut-down? cm)
(thread-wait th1)
(set! start result)
(test #f thread-running? th1)
(test #t thread-dead? th1)
(sync (system-idle-evt))
(test #t eq? start result)

(let ([kept-going? #f])
  (let ([c (make-custodian)])
    (parameterize ([current-custodian c])
     (thread-wait
      (thread
       (lambda ()
	 (custodian-shutdown-all c)
	 (set! kept-going? #t))))))
  (test #f 'kept-going-after-shutdown? kept-going?))

(err/rt-test (parameterize ([current-custodian cm]) (kill-thread (current-thread)))
	     exn:application:mismatch?)

;; Make sure a custodian is not retained just because there's
;; a limit when it has no managed objects that can contribute
;; to that limit
(unless (eq? 'cgc (system-type 'gc))
  (define c (make-custodian))
  (define b (make-weak-box c))
  (define c2 (make-custodian c))
  (define cb (make-custodian-box c 'ok))
  (define bb (make-weak-box cb))
  (custodian-limit-memory c 10000000 c)
  (set! c #f)
  (set! c2 #f)
  (set! cb #f)
  (for ([i 3])
    (collect-garbage))
  (test #f weak-box-value b)
  (test #f weak-box-value bb))

;; Data that is reachable only through the continuation marks of a
;; running thread is charged to that thread's custodian, even when a
;; major GC happens while the thread is running. This is the CS
;; accounting rule; BC does not charge data held through a
;; parameterization to the thread.
(when (eq? 'chez-scheme (system-type 'vm))
  (define (check-charged-through-marks in-marks)
    (define c (make-custodian))
    (custodian-limit-memory c (* 32 1024 1024) c)
    (define t (parameterize ([current-custodian c])
                (thread
                 (lambda ()
                   (in-marks
                    (lambda (get)
                      ;; at most 300 MB, in case the limit is not noticed
                      (let loop ([n 0])
                        (when (< n 3000)
                          (define b (get))
                          (set-box! b (cons (make-bytes 100000) (unbox b)))
                          (loop (add1 n))))))))))
    (sync t)
    (test #t custodian-shut-down? c))
  (check-charged-through-marks
   (lambda (body)
     (with-continuation-mark 'charged-through-marks (box '())
       (body (lambda () (continuation-mark-set-first #f 'charged-through-marks))))))
  (let ([p (make-parameter #f)])
    (check-charged-through-marks
     (lambda (body)
       (parameterize ([p (box '())])
         (body p))))))

;; Shutdown reasons
(when (eq? 'chez-scheme (system-type 'vm))
  (define c (make-custodian))
  (define sub-c (make-custodian c))
  (test #f custodian-shutdown-reason c)
  (custodian-shutdown-all c)
  (test 'explicit custodian-shutdown-reason c)
  (test 'parent custodian-shutdown-reason sub-c)
  (custodian-shutdown-all c)
  (test 'explicit custodian-shutdown-reason c)
  (err/rt-test (custodian-shutdown-reason 'no) exn:fail:contract?)
  (define mem-c (make-custodian))
  (define mem-sub-c (make-custodian mem-c))
  (custodian-limit-memory mem-c (* 10 1024 1024) mem-c)
  (sync (parameterize ([current-custodian mem-c])
          (thread (lambda ()
                    (let loop ([acc '()] [n 0])
                      (when (< n 3000)
                        (loop (cons (make-bytes 100000) acc) (add1 n))))))))
  (test 'memory custodian-shutdown-reason mem-c)
  (test 'parent custodian-shutdown-reason mem-sub-c))

;; Memory limits as records: query, replace, re-arm, access rule
(when (eq? 'chez-scheme (system-type 'vm))
  (define MB (* 1024 1024))
  (define c (make-custodian))
  (define stop1 (make-custodian))
  (define stop2 (make-custodian))
  ;; a custodian box becomes ready when its custodian is shut down
  (define stop1-box (make-custodian-box stop1 #t))
  (define stop2-box (make-custodian-box stop2 #t))
  (test '() custodian-memory-limits c)
  (custodian-limit-memory c (* 1000 MB))
  (test (list (list (* 1000 MB) 'shutdown c #t)) custodian-memory-limits c)
  ;; replace the limit that stops `c`, add one that stops `stop1`
  (custodian-set-memory-limit! c (* 900 MB))
  (custodian-set-memory-limit! c (* 10 MB) 'shutdown stop1)
  (test (list (list (* 10 MB) 'shutdown stop1 #t)
              (list (* 900 MB) 'shutdown c #t))
        custodian-memory-limits c)
  ;; only a strict ancestor of `c` can change its limits
  (err/rt-test (parameterize ([current-custodian c])
                 (custodian-set-memory-limit! c (* 2000 MB)))
               exn:fail:contract?)
  (err/rt-test (custodian-set-memory-limit! c (* 10 MB) 'stop) exn:fail:contract?)
  (err/rt-test (custodian-limit-memory c (* 10 MB) c 'stop) exn:fail:contract?)
  ;; the 10 MB limit triggers once and stays listed, disarmed
  (define t (parameterize ([current-custodian c])
              (thread (lambda ()
                        (let loop ([acc '()] [n 0])
                          (if (< n 3000)
                              (loop (cons (make-bytes 100000) acc) (add1 n))
                              (sync never-evt)))))))
  (sync stop1-box)
  (test 'memory custodian-shutdown-reason stop1)
  (test #f custodian-shut-down? c)
  (test (list (list (* 10 MB) 'shutdown stop1 #f)
              (list (* 900 MB) 'shutdown c #t))
        custodian-memory-limits c)
  ;; re-arming under a new stop custodian triggers again
  (custodian-set-memory-limit! c (* 20 MB) 'shutdown stop2)
  (collect-garbage)
  (sync/timeout 10 stop2-box)
  (test 'memory custodian-shutdown-reason stop2)
  ;; removing a limit
  (custodian-set-memory-limit! c #f 'shutdown stop2)
  (test (list (list (* 10 MB) 'shutdown stop1 #f)
              (list (* 900 MB) 'shutdown c #t))
        custodian-memory-limits c)
  (custodian-shutdown-all c))

;; Accounting roots: data reachable from a custodian box, or from a value
;; registered with `custodian-account-root!`, is charged to the custodian
;; even when the host also refers to it
(when (eq? 'chez-scheme (system-type 'vm))
  (define (check-charged register!)
    (define c (make-custodian))
    (custodian-limit-memory c (* 32 1024 1024) c)
    (define store (register! c (box '())))
    (sync (parameterize ([current-custodian c])
            (thread (lambda ()
                      (let loop ([n 0])
                        (when (< n 3000)
                          (define b (store))
                          (when b
                            (set-box! b (cons (make-bytes 100000) (unbox b))))
                          (loop (add1 n))))))))
    (test #t custodian-shut-down? c))
  (check-charged (lambda (c b)
                   (define cb (make-custodian-box c b))
                   (lambda () (custodian-box-value cb))))
  (check-charged (lambda (c b)
                   (custodian-account-root! c b)
                   (lambda () b)))
  ;; also when the host keeps `v`, whatever kind of value it is
  (for ([make (list box (lambda (v) (cons v #f)) vector (lambda (v) (lambda () v)))]
        [get (list unbox car (lambda (v) (vector-ref v 0)) (lambda (v) (v)))])
    (define c (make-custodian))
    (custodian-limit-memory c (* 4000 1024 1024) c) ; keeps accounting on
    (define v (make (for/list ([i (in-range 300)]) (make-bytes 100000))))
    (custodian-account-root! c v)
    (collect-garbage)
    (test #t >= (current-memory-use c) (* 25 1024 1024))
    (void (get v))
    (custodian-shutdown-all c))
  (let ([c (make-custodian)])
    (custodian-shutdown-all c)
    (err/rt-test (custodian-account-root! c 'x) exn:fail:contract?)))

;; Suspending and resuming all threads of a custodian
(when (eq? 'chez-scheme (system-type 'vm))
  (define c (make-custodian))
  (define sub-c (make-custodian c))
  (define counts (make-vector 4 0))
  (define (spinner i)
    (lambda ()
      (let loop ()
        (vector-set! counts i (add1 (vector-ref counts i)))
        (sleep 0.001)
        (loop))))
  (define (stays-still? i)
    (define n (vector-ref counts i))
    (sleep 0.05)
    (= n (vector-ref counts i)))
  (define t1 (parameterize ([current-custodian c]) (thread (spinner 1))))
  (define t2 (parameterize ([current-custodian sub-c]) (thread (spinner 2))))
  (sleep 0.02)
  (test #f custodian-suspended? c)
  (custodian-suspend-all c)
  (custodian-suspend-all c) ; idempotent
  (test #t custodian-suspended? c)
  (test #t custodian-suspended? sub-c)
  (test #f thread-running? t1)
  (test #f thread-running? t2)
  (test #f thread-dead? t1)
  (test #t stays-still? 1)
  (test #t stays-still? 2)
  ;; a thread created under a suspended custodian starts suspended
  (define t3 (parameterize ([current-custodian sub-c]) (thread (spinner 3))))
  (test #f thread-running? t3)
  (test #t stays-still? 3)
  ;; `thread-resume` does not undo a custodian's suspension
  (thread-resume t1)
  (test #f thread-running? t1)
  ;; resuming requires a strict superior; suspending requires a manager
  (err/rt-test (parameterize ([current-custodian c]) (custodian-resume-all c))
               exn:fail:contract?)
  (err/rt-test (parameterize ([current-custodian sub-c]) (custodian-suspend-all c))
               exn:fail:contract?)
  (err/rt-test (custodian-suspend-all 'no) exn:fail:contract?)
  ;; `custodian-resume-all` does not undo `thread-suspend`
  (thread-suspend t2)
  (custodian-resume-all c)
  (test #f custodian-suspended? c)
  (test #t thread-running? t1)
  (test #f thread-running? t2)
  (test #t thread-running? t3)
  (test #f stays-still? 1)
  (thread-resume t2)
  (test #t thread-running? t2)
  ;; suspending a subordinate stops only its threads
  (custodian-suspend-all sub-c)
  (test #t thread-running? t1)
  (test #f thread-running? t2)
  (test #f custodian-suspended? c)
  ;; a thread that also has an unsuspended custodian keeps running
  (define other-c (make-custodian))
  (thread-resume t2 other-c)
  (test #t thread-running? t2)
  (test #f thread-running? t3)
  ;; suspend and resume events report the custodian's suspension
  (define s-evt (thread-suspend-evt t1))
  (custodian-suspend-all c)
  (test t1 sync/timeout 1 s-evt)
  (define r-evt (thread-resume-evt t1))
  (custodian-resume-all c)
  (test t1 sync/timeout 1 r-evt)
  (custodian-resume-all sub-c)
  ;; killing threads and shutting down a suspended custodian
  (custodian-suspend-all c)
  (kill-thread t1)
  (test #t thread-dead? t1)
  (custodian-shutdown-all c)
  (test #t thread-dead? t3)
  (test #f thread-dead? t2) ; still managed by `other-c`
  (custodian-shutdown-all other-c)
  (test #t thread-dead? t2)
  (test #f custodian-suspended? (make-custodian)))

;; A thread can suspend its own custodian; it continues when resumed
(when (eq? 'chez-scheme (system-type 'vm))
  (define c (make-custodian))
  (define done (make-semaphore))
  (define t (parameterize ([current-custodian c])
              (thread (lambda ()
                        (custodian-suspend-all c)
                        (semaphore-post done)))))
  (test #f sync/timeout 0.1 done)
  (test #f thread-running? t)
  (custodian-resume-all c)
  (test done sync/timeout 5 done)
  (custodian-shutdown-all c))

;; Parallel threads are suspended with their custodian
(when (and (eq? 'chez-scheme (system-type 'vm))
           ((dynamic-require 'racket/future 'futures-enabled?)))
  (define c (make-custodian))
  (define b (box 0))
  (define t (parameterize ([current-custodian c])
              (thread #:pool 'own
                      (lambda ()
                        (let loop ()
                          (set-box! b (add1 (unbox b)))
                          (loop))))))
  (sleep 0.05)
  (custodian-suspend-all c)
  (sleep 0.05)
  (define n (unbox b))
  (sleep 0.05)
  (test n unbox b)
  (custodian-resume-all c)
  (sleep 0.05)
  (test #t > (unbox b) n)
  (custodian-shutdown-all c))

;; A parallel thread is stopped even when most of its time is spent in
;; uninterruptible regions (a timeout in a region checks again when the
;; region ends; otherwise, a loop whose period divides the engine's
;; ticks is never stopped)
(when (and (eq? 'chez-scheme (system-type 'vm))
           ((dynamic-require 'racket/future 'futures-enabled?)))
  (define start-uninterruptible (dynamic-require 'ffi/unsafe/atomic 'start-uninterruptible))
  (define end-uninterruptible (dynamic-require 'ffi/unsafe/atomic 'end-uninterruptible))
  (for* ([k (in-range 1 10)]
         [how '(kill suspend)])
    (define b (box 0))
    (define t (thread #:pool 'own
                      (lambda ()
                        (let loop ()
                          (start-uninterruptible)
                          (let iloop ([i k]) (unless (eqv? i 0) (iloop (sub1 i))))
                          (end-uninterruptible)
                          (set-box! b (add1 (unbox b)))
                          (loop)))))
    (sleep 0.02)
    (if (eq? how 'kill)
        (kill-thread t)
        (thread-suspend t))
    (define n (unbox b))
    (sleep 0.02)
    (test (list k how n) list k how (unbox b))
    (kill-thread t)))

;; A break that is pending when atomic mode starts is not delivered in
;; atomic mode, even when breaks are enabled there (which checks for a
;; break); it stays pending, and it is delivered after atomic mode ends
(let ()
  (define start-atomic (dynamic-require 'ffi/unsafe/atomic 'start-atomic))
  (define end-atomic (dynamic-require 'ffi/unsafe/atomic 'end-atomic))
  (define (enable-breaks)
    (with-handlers ([exn:break? (lambda (exn) 'break)])
      (parameterize-break #t 'no-break)))
  (for ([depth (in-range 0 4)])
    (define results #f)
    (thread-wait
     (thread
      (lambda ()
        (parameterize-break #f
          (break-thread (current-thread))
          (for ([i (in-range depth)]) (start-atomic))
          (define during (enable-breaks))
          (for ([i (in-range depth)]) (end-atomic))
          (define after (enable-breaks))
          (set! results (list depth during after))))))
    (test (if (eqv? depth 0)
              '(0 break no-break)
              (list depth 'no-break 'break))
          values
          results)))

;; A parallel thread that polls its custodian is stopped by every way of
;; stopping it, including a shutdown of the custodian that it polls
(when (and (eq? 'chez-scheme (system-type 'vm))
           ((dynamic-require 'racket/future 'futures-enabled?)))
  (for* ([poll (list custodian-suspended? custodian-shutdown-reason custodian-memory-limits)]
         [how '(suspend-all thread-suspend kill shutdown)])
    (define c (make-custodian))
    (define b (box 0))
    (define t (parameterize ([current-custodian c])
                (thread #:pool 'own
                        (lambda ()
                          (let loop ()
                            (poll c)
                            (set-box! b (add1 (unbox b)))
                            (loop))))))
    (sleep 0.02)
    (case how
      [(suspend-all) (custodian-suspend-all c)]
      [(thread-suspend) (thread-suspend t)]
      [(kill) (kill-thread t)]
      [(shutdown) (custodian-shutdown-all c)])
    (define n (unbox b))
    (sleep 0.02)
    (test (list (object-name poll) how n) list (object-name poll) how (unbox b))
    (custodian-shutdown-all c)))

;; Suspending and resuming the custodian while its parallel threads are
;; being created runs each thread once (not twice)
(when (and (eq? 'chez-scheme (system-type 'vm))
           ((dynamic-require 'racket/future 'futures-enabled?)))
  (define N 2000)
  (define pool (make-parallel-thread-pool 1))
  (define c (make-custodian))
  (define toggler (thread (lambda ()
                            (let loop ()
                              (custodian-suspend-all c)
                              (custodian-resume-all c)
                              (loop)))))
  (define runs (make-vector N 0))
  (define ths (for/list ([i (in-range N)])
                (parameterize ([current-custodian c])
                  (thread #:pool pool
                          (lambda ()
                            (let loop ()
                              (define old (vector-ref runs i))
                              (unless (vector-cas! runs i old (add1 old))
                                (loop))))))))
  (kill-thread toggler)
  (custodian-resume-all c)
  (test 0 'unfinished (for/sum ([t (in-list ths)])
                        (if (sync/timeout 5 (thread-dead-evt t)) 0 1)))
  (test 0 'ran-twice (for/sum ([v (in-vector runs)]) (if (> v 1) 1 0)))
  (custodian-shutdown-all c)
  (parallel-thread-pool-close pool))

;; A parallel thread whose body finishes while it is suspended
;; terminates when it is resumed
(when (and (eq? 'chez-scheme (system-type 'vm))
           ((dynamic-require 'racket/future 'futures-enabled?)))
  (define pool (make-parallel-thread-pool 2))
  (for* ([how '(thread custodian)]
         [r (in-range 50)])
    (define c (make-custodian))
    (define k (random 200000))
    (define t (parameterize ([current-custodian c])
                (thread #:pool pool (lambda () (let loop ([i 0]) (when (< i k) (loop (add1 i))))))))
    (let loop ([i 0]) (when (< i (random 20000)) (loop (add1 i))))
    (if (eq? how 'thread) (thread-suspend t) (custodian-suspend-all c))
    (sleep 0.001)
    (if (eq? how 'thread) (thread-resume t) (custodian-resume-all c))
    (test (list how r #t) list how r (and (sync/timeout 5 (thread-dead-evt t)) #t))
    (custodian-shutdown-all c))
  (parallel-thread-pool-close pool))

;; A parallel thread with its own pool under a shut-down custodian is an
;; error that leaves no pool behind (each pool has an OS thread)
(when (and (eq? 'chez-scheme (system-type 'vm))
           ((dynamic-require 'racket/future 'futures-enabled?)))
  (define c (make-custodian))
  (custodian-shutdown-all c)
  (for ([i (in-range 3)])
    (err/rt-test (parameterize ([current-custodian c])
                   (thread #:pool 'own void))
                 exn:fail:contract?)))

;; Limit events without a memory trigger
(when (eq? 'chez-scheme (system-type 'vm))
  (define c (make-custodian))
  (test #f sync/timeout 0 (custodian-limit-evt c))
  (custodian-limit-memory c (* 1000 1024 1024) c 'suspend)
  (test (list (list (* 1000 1024 1024) 'suspend c #t)) custodian-memory-limits c)
  (custodian-shutdown-all c)
  ;; no trigger recorded, so still not ready after a shutdown
  (test #f sync/timeout 0 (custodian-limit-evt c)))

;; Limits and suspension: what limited code can see and register, and
;; what a suspended custodian keeps
(when (eq? 'chez-scheme (system-type 'vm))
  (define MB (* 1024 1024))
  ;; a stop custodian is reported only to code that manages it, so code
  ;; under `c` cannot obtain `host` and lift its own limit with it
  (let* ([host (make-custodian)]
         [c (make-custodian host)])
    (custodian-limit-memory c (* 1000 MB) host 'suspend)
    (test (list (list (* 1000 MB) 'suspend host #t)) custodian-memory-limits c)
    (test (list (list (* 1000 MB) 'suspend #f #t))
          'hidden-stop
          (parameterize ([current-custodian c])
            (custodian-memory-limits c)))
    (custodian-shutdown-all host))
  ;; a custodian or place is not an accounting root (it would be walked
  ;; as a subordinate again, or form a cycle)
  (let ([c (make-custodian)])
    (err/rt-test (custodian-account-root! c c) exn:fail:contract?)
    (err/rt-test (custodian-account-root! c (current-custodian)) exn:fail:contract?)
    (err/rt-test (custodian-account-root! c (make-custodian)) exn:fail:contract?)
    (custodian-shutdown-all c))
  ;; a suspended thread that is reachable only through its suspended
  ;; custodian is still there when the custodian is resumed
  (let ([c (make-custodian)]
        [ch (make-channel)]
        [go (make-semaphore)])
    (parameterize ([current-custodian c])
      (thread (lambda () (semaphore-wait go) (channel-put ch 'done))))
    (sleep 0.01)
    (custodian-suspend-all c)
    (semaphore-post go)
    (collect-garbage)
    (collect-garbage)
    (custodian-resume-all c)
    (test 'done sync/timeout 5 ch)
    (custodian-shutdown-all c))
  ;; a thread whose only unsuspended custodian is shut down is suspended
  (let* ([c1 (make-custodian)]
         [c2 (make-custodian)]
         [t (parameterize ([current-custodian c1])
              (thread (lambda () (let loop () (sleep 0.001) (loop)))))])
    (thread-resume t c2)
    (custodian-suspend-all c1)
    (test #t thread-running? t)
    (custodian-shutdown-all c2)
    (test #f thread-running? t)
    (custodian-resume-all c1)
    (test #t thread-running? t)
    (custodian-shutdown-all c1))
  ;; resuming a custodian does not resume a thread that was suspended
  ;; with `thread-suspend`, even one that is resumed along with a thread
  ;; of that custodian
  (let* ([c (make-custodian)]
         [t (parameterize ([current-custodian c])
              (thread (lambda () (sync never-evt))))]
         [b (thread (lambda () (let loop () (sleep 0.001) (loop))))])
    (thread-resume b t)
    (thread-suspend b)
    (custodian-suspend-all c)
    (custodian-resume-all c)
    (test #t thread-running? t)
    (test #f thread-running? b)
    (thread-resume b)
    (test #t thread-running? b)
    (kill-thread b)
    (custodian-shutdown-all c))
  ;; a shut-down custodian is not suspended
  (let ([c (make-custodian)])
    (custodian-suspend-all c)
    (test #t custodian-suspended? c)
    (custodian-shutdown-all c)
    (test #f custodian-suspended? c))
  ;; a custodian whose limits were removed is not retained for them
  (let ([wb (let ([c (make-custodian)])
              (custodian-limit-memory c (* 1000 MB) c 'suspend)
              (parameterize ([current-custodian c])
                (thread (lambda () (sync never-evt))))
              (custodian-set-memory-limit! c #f 'suspend)
              (custodian-shutdown-all c)
              (make-weak-box c))])
    (collect-garbage)
    (collect-garbage)
    (test #f weak-box-value wb)))

(test #t custodian? cm)
(test #f custodian? 1)
(arity-test custodian? 1 1)

(arity-test custodian-shutdown-all 1 1)
(err/rt-test (custodian-shutdown-all 0))

(arity-test make-custodian 0 1)
(err/rt-test (make-custodian 0))

(test (void) kill-thread t)
(arity-test kill-thread 1 1)
(err/rt-test (kill-thread 5) type?)

(arity-test break-thread 1 2)
(err/rt-test (break-thread 5) type?)
(err/rt-test (break-thread (current-thread) 5) type?)

(err/rt-test (break-thread (current-thread)) exn:break?)
(err/rt-test (break-thread (current-thread) 'hang-up) exn:break:hang-up?)
(err/rt-test (break-thread (current-thread) 'terminate) exn:break:terminate?)

(let ([bad? #f])
  (define t
    (thread
     (lambda ()
       (let/ec k
         (parameterize-break #f
           (break-thread (current-thread))
           (k #f)))
       (set! bad? #t))))
  (sync t)
  (test #f 'escape bad?))

(let ([bad? #f])
  (define t
    (thread
     (lambda ()
       (let/cc k
         (parameterize-break #f
           (break-thread (current-thread))
           (k #f)))
       (set! bad? #t))))
  (sync t)
  (test #f 'escape/cc bad?))

(let ([bad? #f])
  (define t
    (thread
     (lambda ()
       (define jump-k #f)
       (parameterize-break #f
         ((let/cc k
            (set! jump-k k)
            void)
          #f))
       (let/cc k
         (parameterize-break #f
           (break-thread (current-thread))
           (jump-k k)))
       (set! bad? #t))))
  (sync t)
  (test #f 'jump-in bad?))


(let ([ex? #f]
      [s (make-semaphore)])
  (define (go)
    (exit-handler (lambda (exn)
                    (set! ex? #t)
                    (kill-thread (current-thread))))
    (error-display-handler void)
    (semaphore-post s)
    (sync (make-semaphore)))

  (define t1 (thread go))
  (semaphore-wait s)
  (test (void) break-thread t1)
  (sync t1)
  (test #f values ex?)

  (define t2 (thread go))
  (semaphore-wait s)
  (test (void) break-thread t2 'hang-up)
  (sync t2)
  (test #t values ex?)
  (set! ex? #f)

  (define t3 (thread go))
  (semaphore-wait s)
  (test (void) break-thread t3 'terminate)
  (sync t3)
  (test #t values ex?)
  (set! ex? #f))

(arity-test thread-wait 1 2)
(err/rt-test (thread-wait 5) type?)

(let ([fail (lambda (keep)
              (thread (parameterize ([current-error-port (open-output-bytes)])
                        (lambda ()
                          (error "fail")))
                      #:keep keep))])
  (test (void) thread-wait (fail #f))
  (test 'no thread-wait (fail #f) (lambda () 'no))
  (test 'no thread-wait (fail 'results) (lambda () 'no))
  (test (void) thread-wait (thread (lambda () 'ok)))
  (test 'ok thread-wait (thread (lambda () 'ok) #:keep 'results))
  (test-values '(ok more) (lambda () (thread-wait (thread (lambda () (values 'ok 'more)) #:keep 'results)))))

(let ()
  (define t (parameterize ([current-error-port (open-output-bytes)])
              (thread #:keep 'results
                      (λ ()
                        (sync (system-idle-evt))
                        1))))
  ;; may be before `t` gets to run at all
  (break-thread t)
  (test 'none thread-wait t (λ () 'none)))

(let ()
  (for ([keep (in-list '(results #f))])
    (define t (thread #:keep keep (lambda () (kill-thread (current-thread)))))
    (test 'ok thread-wait t (lambda () 'ok)))
  (for ([keep (in-list '(results #f))])
    (define t (thread #:keep keep (lambda () (semaphore-wait (make-semaphore)))))
    (sync (system-idle-evt))
    (kill-thread t)
    (test 'ok thread-wait t (lambda () 'ok)))
  (for ([keep (in-list '(results #f))])
    (define c (make-custodian))
    (define t (parameterize ([current-custodian c])
                (thread #:keep keep (lambda () (custodian-shutdown-all c)))))
    (test 'ok thread-wait t (lambda () 'ok)))
  (for ([keep (in-list '(results #f))])
    (define c (make-custodian))
    (define t (parameterize ([current-custodian c])
                (thread #:keep keep (lambda () (semaphore-wait (make-semaphore))))))
    (sync (system-idle-evt))
    (custodian-shutdown-all c)
    (test 'ok thread-wait t (lambda () 'ok))))

(test #t thread-running? (current-thread))
(arity-test thread-running? 1 1)
(err/rt-test (thread-running? 5) type?)

(test #f thread-dead? (current-thread))
(arity-test thread-dead? 1 1)
(err/rt-test (thread-dead? 5) type?)

(arity-test sleep 0 1)
(err/rt-test (sleep 'a) type?)
(err/rt-test (sleep 1+3i) type?)
(err/rt-test (sleep -1.0) type?)

(define s (make-semaphore 1))

(test #t semaphore? s)

(arity-test make-semaphore 0 1)
(err/rt-test (make-semaphore "a") type?)
(err/rt-test (make-semaphore -1) type?)
(err/rt-test (make-semaphore 1.0) type?)
(err/rt-test (make-semaphore (expt 2 64)) exn:fail?)
(arity-test semaphore? 1 1)

(define test-block
  (lambda (block? thunk)
    (let* ([hit? #f]
	   [t (parameterize ([current-custodian (make-custodian)])
		(thread (lambda () (thunk) (set! hit? #t))))])
      (sync (system-idle-evt))
      (begin0 (test block? 'nondeterministic-block-test (not hit?))
	      (kill-thread t)))))

(test #t semaphore-try-wait? s) 
(test #f semaphore-try-wait? s) 
(semaphore-post s) 
(test #t semaphore-try-wait? s) 
(test #f semaphore-try-wait? s) 
(semaphore-post s) 
(test-block #f (lambda () (semaphore-wait s)))
(test-block #t (lambda () (semaphore-wait s)))
(semaphore-post s) 
(test-block #f (lambda () (semaphore-wait/enable-break s)))
(test-block #t (lambda () (semaphore-wait/enable-break s)))

(arity-test semaphore-try-wait? 1 1)
(arity-test semaphore-wait 1 1)
(arity-test semaphore-post 1 1)

(define s (make-semaphore))
(define result 0)
(define t-loop
  (lambda (n m)
    (lambda ()
      (if (zero? n)
	  (begin
	    (set! result m)
	    (semaphore-post s))
	  (thread (t-loop (sub1 n) (add1 m)))))))
(thread (t-loop 25 1))
(semaphore-wait s)
(test 26 'thread-loop result)

; Make sure you can break a semaphore-wait:
'(test 'ok
      'break-semaphore-wait
      (let* ([s1 (make-semaphore 0)]
	     [s2 (make-semaphore 0)]
	     [t (thread (lambda ()
			  (semaphore-post s1)
			  (with-handlers ([exn:break? (lambda (x) (semaphore-post s2))])
			    (semaphore-wait (make-semaphore 0)))))])
	(semaphore-wait s1)
	(sync (system-idle-evt))
	(break-thread t)
	(semaphore-wait s2)
	'ok))

; Make sure two waiters can be released
(test 'ok
      'double-semaphore-wait
      (let* ([s1 (make-semaphore 0)]
	     [s2 (make-semaphore 0)]
	     [go (lambda ()
		   (semaphore-post s2)
		   (semaphore-wait s1)
		   (semaphore-post s2))])
	(thread go) (thread go)
	(semaphore-wait s2) (semaphore-wait s2)
	(semaphore-post s1) (semaphore-post s1)
	(semaphore-wait s2) (semaphore-wait s2)
	'ok))

;; Returns a list of semaphores that are posted, in order,
;;  when there's no work to do.
(define (virtual-clock n-ticks)
  (let ([semas (let loop ([n n-ticks])
                 (if (zero? n)
                     null
                     (cons (make-semaphore) (loop (sub1 n)))))])
    (thread (lambda ()
              (let loop ([semas semas])
                (unless (null? semas)
                  (sync (system-idle-evt))
                  (semaphore-post (car semas))
                  (loop (cdr semas))))))
    (map semaphore-peek-evt semas)))

; Tests inspired by a question from David Tillman
(define (read-line/expire1 port expiration)
  (with-handlers ([exn:break? (lambda (exn) #f)])
    (let ([timer (thread (let ([id (current-thread)])
			   (lambda () 
			     (sync expiration)
			     (break-thread id))))])
      (dynamic-wind
       void
       (lambda () (read-line port))
       (lambda () (kill-thread timer))))))
(define (read-line/expire2 port expiration)
  (let ([done (make-semaphore 0)]
	[result #f])
    (let ([t1 (thread (lambda () 
			(set! result (read-line port))
			(semaphore-post done)))]
	  [t2 (thread (lambda () 
			(sync expiration)
			(semaphore-post done)))])
      (semaphore-wait done)
      (kill-thread t1)
      (kill-thread t2)
      result)))
;; the main thread is special for semaphore blocking,
;;  so we try read-line/expire1 in sub-threads for a couple
;;  of configurations:
(define (read-line/expire3 port expiration)
  (call-in-nested-thread (lambda ()
			   (read-line/expire1 port expiration))))
(define (read-line/expire4 port expiration)
  (let ([v #f])
    (let ([t (thread (lambda ()
		       (set! v (read-line/expire1 port expiration))))])
      (thread-wait t)
      v)))

(define (go read-line/expire)
  (define clock (virtual-clock 3))
  (define p (let ([c 0]
		  [nl-sema (make-semaphore 1)]
		  [ready? #f]
		  [nl? #f])
	      (make-input-port
	       'read-line/expire
	       (lambda (s) 
		 (let ([c (if nl?
			      (if ready?
				  #\newline
				  (wrap-evt nl-sema
					       (lambda (x) 0)))
			      (begin
				(set! nl? #t)
				(semaphore-try-wait? nl-sema)
				(set! ready? #f)
				(thread (lambda ()
					  (sync (cadr clock))
					  (set! ready? #t)
					  (semaphore-post nl-sema)))
				(set! c (add1 c))
				(integer->char c)))])
		   (if c
		       (if (char? c)
			   (begin
			     (bytes-set! s 0 (char->integer c))
			     1)
			   c)
		       0)))
	       #f
	       void)))
  (test #f read-line/expire p (car clock)) ; should get char but not newline
  (test "" read-line/expire p (caddr clock))) ; picks up newline

(go read-line/expire1)
(go read-line/expire2)
(go read-line/expire3)
(go read-line/expire4)

;; Check main thread blocked on a nestee that is blocked, and another
;; thread suspended via `system-idle-evt`. Perform this test through a
;; separate process so that there are no extra threads, such as ones
;; from a test harness.
(let ([self (parameterize ([current-directory (find-system-path 'orig-dir)])
              (find-executable-path (find-system-path 'exec-file) #f))])
  (define-values (sp out in err)
    (subprocess #f #f #f
                self
                "-e"
                (string-append
                 "(define s (make-semaphore))"
                 "(void (thread (lambda () (sync (system-idle-evt)) (semaphore-post s))))"
                 "(void (call-in-nested-thread (lambda () (semaphore-wait s))))"
                 "(display \"ok\")")))
  (close-output-port in)
  (sync sp)
  (test "ok" read-string 100 out)
  (close-input-port out)
  (close-input-port err))

;; Check that a nested thread that is killed by a memory limit while it
;; waits gets out of line, so that a post goes to the next waiter. As
;; above, `system-idle-evt` needs a separate process.
(when (custodian-memory-accounting-available?)
  (let ([self (parameterize ([current-directory (find-system-path 'orig-dir)])
                (find-executable-path (find-system-path 'exec-file) #f))])
    (define-values (sp out in err)
      (subprocess #f #f #f
                  self
                  "-e"
                  (string-append
                   "(define s (make-semaphore))"
                   "(define c (make-custodian))"
                   "(custodian-limit-memory c 50000000 c)"
                   "(define t2 #f)"
                   "(void (thread (lambda ()"
                   "  (sync (system-idle-evt))"
                   "  (set! t2 (thread (lambda () (semaphore-wait s))))"
                   "  (sync (system-idle-evt))"
                   "  (parameterize ([current-custodian c])"
                   "    (thread (lambda ()"
                   "      (define v (for/vector ([i 100]) (make-bytes 1000000 1)))"
                   "      (collect-garbage)"
                   "      (sleep 0.05)"
                   "      (collect-garbage)"
                   "      (semaphore-wait (make-semaphore))"
                   "      (vector-ref v 0)))))))"
                   "(with-handlers ([exn:fail? void])"
                   "  (call-in-nested-thread (lambda () (semaphore-wait s)) c))"
                   "(semaphore-post s)"
                   "(display (if (sync/timeout 10 t2) \"ok\" \"lost\"))")))
    (close-output-port in)
    (sync sp)
    (test "ok" read-string 100 out)
    (close-input-port out)
    (close-input-port err)))

;; Check that a nested thread that is killed or suspended while it waits
;; gets out of line, so that a post goes to another waiter, and that a
;; suspended one continues after it is resumed
(for ([wait (in-list (list semaphore-wait
                           sync
                           (lambda (s) (sync s (make-semaphore)))))]
      [mode (in-list '(semaphore-wait sync sync-two))])
  (let ([s (make-semaphore)]
        [ch (make-channel)])
    (thread (lambda ()
              (define t (channel-get ch))
              (sync (system-idle-evt))
              (kill-thread t)))
    (test 'killed `(nested-killed ,mode)
          (with-handlers ([exn:fail? (lambda (exn) 'killed)])
            (call-in-nested-thread (lambda ()
                                     (channel-put ch (current-thread))
                                     (wait s)))))
    (define w (thread (lambda () (wait s))))
    (sync (system-idle-evt))
    (semaphore-post s)
    (test w `(post-after-nested-killed ,mode) (sync/timeout 5 w))
    (kill-thread w))
  (let ([s (make-semaphore)]
        [ch (make-channel)]
        [result #f])
    (define c
      (thread (lambda ()
                (define t (channel-get ch))
                (sync (system-idle-evt))
                (thread-suspend t)
                (define w (thread (lambda () (wait s))))
                (sync (system-idle-evt))
                (semaphore-post s)
                (set! result (and (sync/timeout 5 w) 'other))
                (thread-resume t)
                (semaphore-post s)
                (unless result
                  (semaphore-post s)))))
    (test 'done `(nested-resumed ,mode)
          (call-in-nested-thread (lambda ()
                                   (channel-put ch (current-thread))
                                   (wait s)
                                   'done)))
    (test c sync c)
    (test 'other `(post-while-nested-suspended ,mode) result)))

;; Make sure queueing works, and check kill/wait interaction:
(let* ([s (make-semaphore)]
       [l null]
       [wait (lambda (who)
	       (thread
		(lambda ()
		  (semaphore-wait s)
		  (set! l (cons who l)))))]
       [pause (lambda () (sync (system-idle-evt)))])
  (wait 0) (pause)
  (wait 1) (pause)
  (wait 2)
  (pause)
  (test null 'queue l)
  (semaphore-post s) (pause)
  (test '(0) 'queue l)
  (semaphore-post s) (pause)
  (test '(1 0) 'queue l)
  (semaphore-post s) (pause)
  (test '(2 1 0) 'queue l)
  
  (set! l null)
  (wait 0) (pause)
  (let ([t (wait 1)])
    (pause)
    (wait 2)
    (pause)
    (test null 'queue l)
    (kill-thread t)
    (semaphore-post s) (pause)
    (test '(0) 'queue l)
    (semaphore-post s) (pause)
    (test '(2 0) 'queue l)
    (semaphore-post s) (pause)
    (test '(2 0) 'queue l)
    (wait 3) (pause)
    (test '(3 2 0) 'queue l)))

;; Nested threads
(test 5 call-in-nested-thread (lambda () 5))

(define (exn:thread? e)
  (and (exn:fail? e) (not (exn:fail:contract? e))))

(err/rt-test (call-in-nested-thread (lambda () (kill-thread (current-thread)))) exn:thread?)
(err/rt-test (call-in-nested-thread (lambda () ((error-escape-handler)))) exn:thread?)
(err/rt-test (call-in-nested-thread (lambda () (raise (box 5)))) box?)

(define output-stream null)
(define (output v)
  (set! output-stream 
	(append output-stream (list v))))
(define (test-stream v)
  (test v 'output-stream output-stream))

(define (chain c)
  (define c1 (make-custodian))
  (define c2 (make-custodian))
  (define c3 (make-custodian))

  (set! output-stream null)
  
  (output 'os)
  (with-handlers ([void (lambda (x) x)])
    (call-in-nested-thread
     (lambda ()
       (output 'ms)
       (begin0
	(dynamic-wind
	 (lambda () (output 'mpre))
	 (lambda ()
	   (let ([t1 (current-thread)])
	     (call-in-nested-thread
	      (lambda ()
		(output 'is)
		(with-handlers ([void (lambda (x) 
					(if (exn:break? x)
					    (output 'ibreak)
					    (output 'iother))
					(raise x))])
		  (let ([get-c (lambda (c)
				 (case c
				   [(1) c1]
				   [(2) c2]
				   [(3) c3]
				   [else c]))])
		    (if (procedure? c)
			(c t1 get-c)
			(custodian-shutdown-all (get-c c)))))
		(output 'ie)
		'inner-result)
	      c2)))
	 (lambda () (output 'mpost)))
	(output 'me)))
     c1)))

(test 'inner-result chain 3)
(test-stream '(os ms mpre is ie mpost me))

(test #t exn:thread? (chain 1))
(test-stream '(os ms mpre is ibreak))

(parameterize-break #f
  (test #t exn:thread? (chain 1))
  (test-stream '(os ms mpre is ie))
  (test (void) 'discard-break
	(with-handlers ([void void])
	  (break-enabled #t)
	  (sleep)
	  'not-void)))

(test #t exn:thread? (chain 2))
(test-stream '(os ms mpre is mpost))

(test #t exn:thread? (chain (lambda (t1 get-c) (kill-thread (current-thread)))))
(test-stream '(os ms mpre is mpost))

(test #t exn:fail:contract? (chain 'wrong))
(test-stream '(os ms mpre is iother mpost))

(test #t exn:break? (chain (let ([t (current-thread)]) (lambda (t1 get-c) (break-thread t)))))
(test-stream '(os ms mpre is ibreak mpost))

(test #t exn:thread? (chain (lambda (t1 get-c) (kill-thread t1))))
(test-stream '(os ms mpre is ibreak))

(parameterize-break #f
  (test #t exn:thread? (let ([t (current-thread)])
			 (chain (lambda (t1 get-c)
				  (custodian-shutdown-all (get-c 1))
				  (test #t thread-running? (current-thread))
				  (test #t thread-running? t)
				  (test #f thread-running? t1)))))
  (test-stream '(os ms mpre is ie))
  (test (void) 'discard-break
	(with-handlers ([void void])
	  (break-enabled #t)
	  (sleep)
	  'not-void)))

(err/rt-test (call-with-continuation-barrier
              (lambda ()
                (let/cc k (call-in-nested-thread (lambda () (k)))) exn:fail:contract:continuation?)))
(test 1 call-with-continuation-prompt (lambda ()
                                        (let/cc k (call-in-nested-thread (lambda () (k 1))))))
(err/rt-test (let/ec k (call-in-nested-thread (lambda () (k)))) exn:fail:contract:continuation?)
(err/rt-test ((call-in-nested-thread (lambda () (let/cc k k)))) exn:fail:contract:continuation?)
(err/rt-test ((call-in-nested-thread (lambda () (let/ec k k)))) exn:fail:contract:continuation?)

(err/rt-test (call-in-nested-thread 5))
(err/rt-test (call-in-nested-thread (lambda (x) 10)))
(err/rt-test (call-in-nested-thread (lambda () 10) 5))

(arity-test call-in-nested-thread 1 2)

(test
 7
 'nested-thread-stack-ownership-test
 (let ()
   (define -k #f)
   (call-in-nested-thread (lambda () 
                            (call-with-continuation-barrier
                             (lambda ()
                               (call-with-continuation-prompt
                                (lambda ()
                                  (with-continuation-mark
                                      'x
                                      'y
                                    (let/cc k
                                      (set! -k k)
                                      (sync (thread (lambda () (k 5))))))))))))
   (call-in-nested-thread (lambda ()
                            (call-with-continuation-prompt
                             (lambda ()
                               (-k 7)))))))

;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;
;; Test wait-multiple:

(let ([s (make-semaphore 1)]
      [s2 (make-semaphore 1)])
  (let ([w (list
	    (sync s s2)
	    (sync s s2))])
    (test #t 'both (or (equal? w (list s s2))
		       (equal? w (list s2 s))))
    (test #f semaphore-try-wait? s)
    (test #f semaphore-try-wait? s2)))

;; same test, but throw in an empty pipe to avoid the
;;  special case for just semaphores:
(let ([s (make-semaphore 1)]
      [s2 (make-semaphore 1)])
  (let-values ([(r w) (make-pipe)])
    (let ([w (list
	      (sync s r s2)
	      (sync s r s2))])
      (test #t 'both (or (equal? w (list s s2))
			 (equal? w (list s2 s))))
      (test #f semaphore-try-wait? s)
      (test #f semaphore-try-wait? s2))))

(require "net-available.rkt")
(when (tcp-localhost-available?)
(define (listen-port x)
  (let-values ([(la lp pa pp) (tcp-addresses x #t)])
    lp))

(let ([s (make-semaphore)]
      [s-t (make-semaphore)]
      [l (tcp-listen 0 5 #t)])
  (let ([t (thread
	    (lambda ()
	      (sync s-t)))]
        [portnum (listen-port l)] ; so parallel tests work ok
	[orig-thread (current-thread)])
    (let-values ([(r w) (make-pipe)])
      
      (define (try-all-blocked* wait)
	(let ([v #f])
	  (let ([bt (thread
		     (lambda ()
		       (with-handlers ([exn:break? (lambda (x) (set! v 'break))])
			 (set! v (wait #f s t l r)))))])
	    (sync (system-idle-evt))
	    (break-thread bt)
            (sync (system-idle-evt)))
	  (test 'break 'broken-wait v)))

      (define (try-all-blocked)
	(test #f sync/timeout 0.05 s t l r))

      (try-all-blocked* sync/timeout)
      (try-all-blocked* sync/timeout/enable-break)
      (parameterize-break #f
	(try-all-blocked* sync/timeout/enable-break))

      (display #\x w)
      (test r sync s t l r)
      (test r sync s t l r)
      (peek-char r)
      (test r sync s t l r)
      (read-char r)
      (try-all-blocked)
	  
      ;; pipe write always available, since no limit:
      (test w sync s t l r w)

      (semaphore-post s)
      (test s sync s t l r)
      (try-all-blocked)

      (semaphore-post s-t)
      (test t sync s t l r)
      (test t sync s t l r)

      (set! t (thread (lambda () (semaphore-wait (make-semaphore)))))
      (let-values ([(cr cw) (tcp-connect "localhost" portnum)])
	(test l sync s t l r)
	(test l sync s t l r)

	(let-values ([(sr sw) (tcp-accept l)])
	  (try-all-blocked)

	  (close-output-port w)
	  (test r sync s t l r)
	  (test r sync s t l r)

	  (set! r cr)
	  (try-all-blocked)

	  (display #\y sw)
	  (flush-output sw)
	  (test cr sync s t l sr cr)
	  (read-char cr)
	  (try-all-blocked)
	  (test sw sync s t l sr cr sw)
	  
	  (display #\z cw)
	  (flush-output cw)
	  (test sr sync s t l sr cr)
	  (read-char sr)
	  (try-all-blocked)
	  (test cw sync s t l sr cr cw)

	  ;; Fill up output buffer:
	  (test sw sync/timeout 0 sw)
	  (test 'ok
                values
                (let retry-loop ([m 5])
                  (cond
                   [(zero? m)
                    ;; Couldn't get the output port filled, which is susipcious
                    'could-not-fill]
                   [else
                    ;; Fill:
                    (let loop ([n 0])
                      (if (and (sync/timeout 0 sw)
                               (positive? (write-bytes-avail (make-bytes 4096 (char->integer #\x)) sw)))
                          (loop (add1 n))
                          n))
                    (if (and (eq? #f (sync/timeout 0 sw sr))
                             (eq? cr (sync sw sr cr)))
                        ;; It worked:
                        'ok
                        ;; Try again:
                        (retry-loop (sub1 m)))])))
	  ;; Flush cr:
	  (let ([s (make-bytes 4096)])
	    (let loop ()
	      (when (and (char-ready? cr)
			 (positive? (read-bytes-avail! s cr)))
		(loop))))

	  (close-output-port sw)
	  (test cr sync cr)
	  (test cr sync s t l sr cr)
	  (test cr sync s t l sr cr)

	  (close-output-port cw)
	  (test sr sync s t l sr)

          (close-input-port sr)
          (close-input-port cr))))
    (tcp-close l))))

;; Test limited pipe output waiting:
(let-values ([(r w) (make-pipe 5000)])
  (test #f sync/timeout 0 r)
  (test w sync/timeout 0 r w)
  (display (make-bytes 4999 (char->integer #\x)) w)
  (test w sync/timeout 0 w)
  (display #\y w)
  (test #f sync/timeout 0 w)
  (test 0 write-bytes-avail* #"hello" w)
  (test r sync/timeout 0 r w)
  (read-char r)
  (test w sync/timeout 0 w)
  (display #\z w)
  (test #f sync/timeout 0 w)
  (read-bytes 5000 r)
  (test #f sync/timeout 0 r)
  (test w sync/timeout 0 r w)
  (display (make-bytes 5000 (char->integer #\x)) w)
  (test r sync/timeout 0 r w)
  (test #f sync/timeout 0 w))

;; ----------------------------------------
;; Suspend and resume

;; Suspend main thread:
(let ([v 17]
      [s (make-semaphore)]
      [t (current-thread)])
  (let ([t2 (thread (lambda () 
		      (thread-suspend t)
		      (test #f thread-running? t)
		      (test #f thread-dead? t)
		      (semaphore-post s)
		      (sync (system-idle-evt))
		      (test 17 values v)
		      (thread-resume t)))])
    (semaphore-wait s)
    (set! v 99)
    (thread-wait t2)))

;; Self-suspend main thread:
(let ([v 19]
      [t (current-thread)])
  (let ([t2 (thread (lambda () 
                      (sync (system-idle-evt))
		      (test 19 values v)
		      (thread-resume t)))])
    (thread-suspend t)
    (set! v 99)
    (thread-wait t2)))

;; Self-suspend child thread:
(let ([v 20])
  (let ([t2 (thread (lambda () 
		      (thread-suspend (current-thread))
		      (set! v 99)))])
    (sync (system-idle-evt))
    (test #f thread-running? t2)
    (test #f thread-dead? t2)
    (thread-resume t2)
    (test 20 values v)
    (thread-wait t2)
    (test #f thread-running? t2)
    (test #t thread-dead? t2)
    (test 99 values v)))

;; Suspend child thread:
(let ([v 17]
      [s (make-semaphore)]
      [t (current-thread)])
  (let ([t2 (thread (lambda () 
		      (semaphore-wait s)
		      (set! v 99)))])
    (thread-suspend t2)
    (test #f thread-dead? t2)
    (test #f thread-running? t2)
    (semaphore-post s)
    (sync (system-idle-evt))
    (test 17 values v)
    (thread-resume t2)
    (thread-wait t2)
    (test #f thread-running? t2)
    (test #t thread-dead? t2)
    (test 99 values v)))

;; Breaking/killing:
(define /dev/null-for-err
  (make-output-port 'dev/null always-evt (lambda (s start end ? ??) (- end start)) void void))
(for-each
 (lambda (sleep0)
   (test (list 'start-sleep0 sleep0) values (list 'start-sleep0 sleep0))
   (let ([goes
	  (lambda (sleep1 sleep2 break-thread)
	    (test (list 'start-goes sleep1 sleep2 break-thread) values (list 'start-goes sleep1 sleep2 break-thread))
	    (test 'external-suspend values 'external-suspend)
	    (let ([v 10])
	      (let ([t2 (parameterize ([current-error-port /dev/null-for-err])
			  (thread
			   (lambda () 
			     (let loop () (when (= v 10) (sleep 0.01) (loop)))
			     (sleep0)
			     (set! v 99))))])
		(sleep1)
		(thread-suspend t2)
		(set! v 20)
		(test (void) break-thread t2)
		(sleep2)
		(test (void) thread-resume t2)
		(test (void) thread-wait t2)
		(test 20 values v)))
	    (test 'self-suspend values 'self-suspend)
	    (let ([v 20])
	      (let ([t2 (parameterize ([current-error-port /dev/null-for-err])
			  (thread (lambda () 
				    (thread-suspend (current-thread))
				    (sleep0)
				    (set! v 99))))])
		(sleep1)
		(break-thread t2)
		(sleep2)
		;; keep trying to resume until the thread stops:
		(let loop ()
		  (unless (sync/timeout 0 t2)
		    (thread-resume t2)
		    (loop)))
		(thread-wait t2)
		(test 20 values v)))
	    (let ([w-block
		   (lambda (post wait)
		     (test (list 'start-w-block post wait) values (list 'start-w-block post wait))
		     ;; Child thread sleeps
		     (let ([v 20])
		       (let ([t2 (parameterize ([current-error-port /dev/null-for-err])
				   (thread (lambda () 
					     (wait)
					     (sleep0)
					     (set! v 99)
					     (fprintf (current-error-port) "Thread shouldn't get here! ~a\n" (break-enabled)))))])
			 (sleep1)
			 (thread-suspend t2)
			 (post)
			 (sleep2)
			 (break-thread t2)
			 (sleep2)
			 (thread-resume t2)
			 (thread-wait t2)
			 (test 20 values v)))
		     (unless (eq? break-thread kill-thread)
		       (wait)
		       ;; Main thread sleeps
		       (let ([v 25]
			     [t (current-thread)]
			     [done (make-semaphore)])
			 (with-handlers ([exn:break?
					  (lambda (x) (semaphore-post done))])
			   (let ([t2 (thread (lambda () 
					       (sleep1)
					       (thread-suspend t)
					       (post)
					       (sleep2)
					       (break-thread t)
					       (sleep2)
					       (thread-resume t)
					       (semaphore-wait done)
					       (test 25 values v)))])
			     (wait)
			     (sleep0)
			     (set! v 99)
			     (fprintf (current-error-port) "Shouldn't get here! ~a\n" (break-enabled)))))))])
	      (test 'sema-block values 'sema-block)
	      (let ([s (make-semaphore)])
		(w-block (lambda () (semaphore-post s))
			 (lambda () (semaphore-wait s))))
	      (for-each
	       (lambda (init)
		 (test (list 'sema-block/enable-break init) values (list 'sema-block/enable-break init))
		 (let ([s (make-semaphore)])
		   (parameterize-break init
		     (w-block (lambda () (semaphore-post s))
			      (lambda () (semaphore-wait/enable-break s))))))
	       '(#t #f))
	      (test 'ch-block values 'ch-block)
	      (let ([ch (make-channel)])
		(w-block (lambda () (thread (lambda () (channel-put ch 10))))
			 (lambda () (sync (make-semaphore) ch))))
	      (for-each
	       (lambda (init)
		 (test (list 'ch-block/enable-break init) values (list 'ch-block/enable-break init))
		 (let ([ch (make-channel)])
		   (parameterize-break #f
		     (w-block (lambda () (thread (lambda () (channel-put ch 10))))
			      (lambda () (sync/timeout/enable-break #f (make-semaphore) ch))))))
	       '(#t #f))))])
     (goes void void break-thread)
     (goes void void kill-thread)
     (goes sleep void break-thread)
     (goes sleep void kill-thread)
     (goes void sleep break-thread)
     (goes void sleep kill-thread)
     (goes sleep sleep break-thread)
     (goes sleep sleep kill-thread)
     (goes (lambda () (sync (system-idle-evt))) void break-thread)
     (goes (lambda () (sync (system-idle-evt))) void kill-thread)
     (goes void (lambda () (sync (system-idle-evt))) break-thread)
     (goes void (lambda () (sync (system-idle-evt))) kill-thread)
     (goes (lambda () (sync (system-idle-evt))) (lambda () (sync (system-idle-evt))) break-thread)
     (goes (lambda () (sync (system-idle-evt))) (lambda () (sync (system-idle-evt))) kill-thread)))
 (list sleep void))

;; Suspend and sleep
(when (run-unreliable-tests? 'timing)
  (let ([done? #f])
    (define t (thread (lambda ()
                        (sleep 0.1)
                        (set! done? #t))))
    (sync (system-idle-evt))
    (thread-suspend t)
    (sleep 0.1)
    (test #f 'suspended-while-sleeping done?)))

;; ----------------------------------------
;;  Simple multi-custodian threads

(let ([go
       (lambda (1st1st? derived?)
	 (let* ([c1 (make-custodian)]
		[c2 (make-custodian (if derived? c1 (current-custodian)))])
	   (let ([t (parameterize ([current-custodian c1])
		      (thread (lambda () (sleep 1000))))])
	     (test #t thread-running? t)
	     (thread-resume t c2)
	     (test #t thread-running? t)
	     (custodian-shutdown-all (if 1st1st? c1 c2))
	     (test (not (and derived? 1st1st?)) thread-running? t)
	     (custodian-shutdown-all (if 1st1st? c1 c2))
	     (test (not (and derived? 1st1st?)) thread-running? t)
	     (custodian-shutdown-all (if 1st1st? c2 c1))
	     (test #f thread-running? t))))])
  (go #t #f)
  (go #f #f)
  (go #t #t)
  (go #f #t))

;; Test collapsing custodians for resume
(let* ([c0 (make-custodian)]
       [c1 (make-custodian c0)]
       [c2 (make-custodian c0)]
       [c3 (make-custodian c0)])
  (let ([t (parameterize ([current-custodian c1])
	     (thread (lambda () (sleep 1000))))])
    (thread-resume t c2)
    (thread-resume t c3)
    (thread-resume t c0)
    (custodian-shutdown-all c0)
    (test #f thread-running? t)))
	     
;; ----------------------------------------
;; Kill versus Suspend

(let* ([v 0]
       [all-ticks (virtual-clock 40)]
       [odd-ticks (let loop ([all-ticks all-ticks][get? #f])
                    (if (null? all-ticks)
                        null
                        (if get?
                            (cons (car all-ticks)
                                  (loop (cdr all-ticks) #f))
                            (loop (cdr all-ticks) #t))))]
       [loop (lambda ()
	       (let loop ()
		 (set! v (add1 v))
                 (unless (null? all-ticks)
                   (sync (car all-ticks))
                   (set! all-ticks (cdr all-ticks))
                   (loop))))]
       [c0 (make-custodian)])
  (let ([try
	 (lambda (resumable?)
	   (let* ([c (parameterize ([current-custodian c0])
		       (make-custodian))]
		  [t (parameterize ([current-custodian c])
		       ((if resumable? thread/suspend-to-kill thread) loop))]
		  [check-inc (lambda (inc?)
			       (let ([v0 v]) 
                                 (sync (car odd-ticks))
                                 (set! odd-ticks (cdr odd-ticks))
				 (test inc? > v v0)))])
	     (test #t thread-running? t)
	     (check-inc #t)
	     (custodian-shutdown-all c)
	     (test #f thread-running? t)
	     (test (not resumable?) thread-dead? t)
	     (test (and resumable? t) sync/timeout 0 (thread-suspend-evt t))
	     (check-inc #f)
	     (let ([r (thread-resume-evt t)])
	       (test #f sync/timeout 0 r)
	       (set! c (make-custodian))
	       (thread-resume t c)
	       (test (and resumable? t) sync/timeout 0 r))
	     (test resumable? thread-running? t)
	     (when resumable?
	       (check-inc #t)
	       (custodian-shutdown-all c)
	       (test #f thread-running? t)
	       (test #f thread-dead? t)
	       (check-inc #f)
	       (set! c (make-custodian))
	       (thread-resume t c)
	       (test #t thread-running? t)
	       (check-inc #t)
	       (kill-thread t)
	       (test #f thread-running? t)
	       (test #f thread-dead? t)
	       (check-inc #f)
	       (thread-resume t)
	       (check-inc #t)
	       (custodian-shutdown-all c)
	       (thread-wait
		(parameterize ([current-custodian c0])
		  (thread (lambda () (thread-resume t (current-thread))))))
	       (check-inc #t)
	       (custodian-shutdown-all c)
	       (test #t thread-running? t)
	       (check-inc #t)
	       (set! c (make-custodian))
	       (thread-resume t c)
	       (custodian-shutdown-all c)
	       (test #t thread-running? t)
	       (check-inc #t)
	       (custodian-shutdown-all c0)
	       (check-inc #f)
	       (thread-resume t (current-thread))
	       (check-inc #t)
	       (custodian-shutdown-all c)
	       (test #t thread-running? t)
	       (check-inc #t)
	       (kill-thread t)
	       (check-inc #f))))])
    (try #f)
    (try #t)))

;; Transitive resume:
(let ([go
       (lambda (thread c-suspend?)
	 (parameterize ([current-custodian (make-custodian)])
	   (letrec ([setup-transitive
		     (lambda (t depth)
		       (if (= depth 0)
			   null
			   (let ([t1 (thread (lambda () (sleep 1000)))]
				 [t2 (thread (lambda () (semaphore-wait (make-semaphore))))])
			     (thread-resume t1 t)
			     (thread-resume t2 t)
			     (append
			      (setup-transitive t1 (sub1 depth))
			      (setup-transitive t2 (sub1 depth))
			      (list t1 t2)))))])
	     (let ([t (thread (lambda () (sleep 10000)))])
	       (let ([threads (cons t (setup-transitive t 5))])
		 (for-each (lambda (t)
			     (test #t thread-running? t))
			   threads)
		 (if c-suspend?
		     (custodian-shutdown-all (current-custodian))
		     (for-each thread-suspend threads))
		 (for-each (lambda (t)
			     (test #f thread-running? t))
			   threads)
		 (test (void) thread-resume t)
		 (for-each (lambda (t)
			     (test (not c-suspend?) thread-running? t))
			   threads)))
	     (custodian-shutdown-all (current-custodian)))))])
  (go thread #f)
  (go thread/suspend-to-kill #t)
  (go thread/suspend-to-kill #f))

(let ([t1 (thread (lambda () (semaphore-wait (make-semaphore))))]
      [t2 (thread (lambda () (semaphore-wait (make-semaphore))))]
      [t3 (thread (lambda () (semaphore-wait (make-semaphore))))])
  (test (void) thread-resume t2 t1)
  (test (void) thread-resume t3 t2)
  (thread-suspend t1)
  (thread-suspend t3)
  (test #f thread-running? t1)
  (test #t thread-running? t2)
  (test #f thread-running? t3)
  (thread-resume t1)
  ;; Thread t3 should not have been resumed...
  (test #f thread-running? t3)
  (thread-resume t2)
  ;; Still, thread t3 should not have been resumed...
  (test #f thread-running? t3)
  (thread-suspend t2)
  (thread-resume t2)
  ;; Now it should be resumed!
  (test #t thread-running? t3)
  (kill-thread t3)
  (thread-suspend t2)
  (thread-resume t2)
  (test #f thread-running? t3))

;; Transitive custodian addition:
(let ([c1 (make-custodian)]
      [c2 (make-custodian)]
      [c3 (make-custodian)])
  (let ([t1 (parameterize ([current-custodian c1])
	      (thread/suspend-to-kill (lambda () (sleep 10000))))]
	[t2 (parameterize ([current-custodian c2])
	      (thread/suspend-to-kill (lambda () (sleep 10000))))])
    (let ([t2-2 (let loop ([n 5][t t2])
		  (if (zero? n)
		      t
		      (loop (sub1 n)
			    (parameterize ([current-custodian c2])
			      (let ([t2 (thread/suspend-to-kill (lambda () (sleep 10000)))])
				(thread-resume t2 t)
				t2)))))])
      (custodian-shutdown-all c2)
      (test #f thread-running? t2)
      (test #f thread-running? t2-2)
      (thread-resume t2)
      (test #f thread-running? t2)
      (test #f thread-running? t2-2)
      (thread-resume t2 t1)
      (test #t thread-running? t2)
      (test #t thread-running? t2-2)
      (thread-resume t1 c3)
      (custodian-shutdown-all c1)
      (test #t thread-running? t1)
      (test #t thread-running? t2)
      (test #t thread-running? t2-2)
      (custodian-shutdown-all c3)
      (test #f thread-running? t1)
      (test #f thread-running? t2)
      (test #f thread-running? t2-2))))

;; Cyclic thread yokes should be ok:
(let* ([c1 (make-custodian)]
       [c2 (make-custodian)]
       [t1 (parameterize ([current-custodian c1])
	     (thread (lambda () (sleep 10000))))]
       [t2 (parameterize ([current-custodian c2])
	     (thread (lambda () (sleep 10000))))])
  (thread-resume t1 t2)
  (thread-resume t2 t1)
  (thread-suspend t1)
  (thread-suspend t2)
  (test #f thread-running? t1)
  (test #f thread-running? t2)
  (thread-resume t1)
  (test #t thread-running? t1)
  (test #t thread-running? t2)
  (thread-suspend t1)
  (thread-suspend t2)
  (test #f thread-running? t1)
  (test #f thread-running? t2)
  (thread-resume t2)
  (test #t thread-running? t1)
  (test #t thread-running? t2)
  (custodian-shutdown-all c1)
  (test #t thread-running? t1)
  (test #t thread-running? t2)
  (custodian-shutdown-all c2)
  (test #f thread-running? t1)
  (test #f thread-running? t2))

;; Attempting to shut down a thread without the managing custodian
(let ([t (thread (lambda () (sync (make-semaphore))))])
  (parameterize ([current-custodian (make-custodian)])
    (err/rt-test (thread-suspend t) exn:fail:contract? #rx"does not solely manage")))

(let ([c1 (make-custodian)]
      [c2 (make-custodian)])
  (define t (parameterize ([current-custodian c1])
              (thread (lambda () (sync (make-semaphore))))))
  (thread-resume t c2)
  (parameterize ([current-custodian c1])
    (err/rt-test (thread-suspend t) exn:fail:contract? #rx"does not solely manage"))
  (parameterize ([current-custodian c2])
    (err/rt-test (thread-suspend t) exn:fail:contract? #rx"does not solely manage"))
  (test (void) thread-suspend t))

;; ----------------------------------------
;; plumbers

(let ()
  (define c (make-plumber))

  (test #t plumber? c)

  (define done 0)

  (define e (plumber-add-flush! c (lambda (e) (set! done (add1 done)))))

  (test #t plumber-flush-handle? e)
  (test #f plumber-flush-handle? c)

  (plumber-flush-handle-remove! e)
  (plumber-flush-handle-remove! e) ; no-op

  (plumber-flush-all c)
  (test 0 values done)

  (define e2 (plumber-add-flush! c (lambda (e) (set! done (add1 done)))))
  (plumber-flush-all c)
  (test 1 values done)

  (plumber-flush-handle-remove! e2)

  (define e3 (plumber-add-flush! c (lambda (e) (set! done (add1 done)))))
  (plumber-flush-all c)
  (test 2 values done)
  (plumber-flush-all c)
  (test 3 values done)

  (plumber-flush-handle-remove! e3)

  (plumber-add-flush! c (lambda (e)
                           (plumber-flush-handle-remove! e)
                           (set! done (add1 done))
                           (plumber-add-flush! c (lambda (e)
                                                   (plumber-flush-handle-remove! e)
                                                   (set! done (add1 done))))))
  (plumber-flush-all c)
  (test 4 values done)
  (plumber-flush-all c)
  (test 5 values done)
  (plumber-flush-all c)
  (test 5 values done)

  (define e5 (plumber-add-flush! c (lambda (e) (error "oops1"))))
  (err/rt-test (plumber-flush-all c) exn:fail?)
  (err/rt-test (plumber-flush-all c) exn:fail?)
  (plumber-flush-handle-remove! e5)
  (test (void) plumber-flush-all c)

  ;; Weak reference:
  (when (regexp-match #rx"3m" (path->bytes (system-library-subpath)))
    (let ([h (plumber-add-flush! c (lambda (e) (set! done (add1 done))) #t)])
      (collect-garbage)
      (plumber-flush-all c)
      (test 6 values done)
      (test #t plumber-flush-handle? h)
      (collect-garbage)
      (plumber-flush-all c)
      (test 6 values done))))

;; Make sure plumbers don't suffer a key-in-value leak:
(unless (eq? 'cgc (system-type 'gc))
  (define p (make-plumber))
  (define fh
    (plumber-add-flush! (current-plumber)
                        (lambda (fh) p)
                        ;; weak:
                        #t))
  (plumber-add-flush! p (lambda (fh2) fh))
  (define wb (make-weak-box p))
  (collect-garbage)
  (test #f weak-box-value wb))

;; ----------------------------------------

;; Check that a terminated thread cleans up ownership
;;  of runstack and mark stack (crashes or doesn't).
;; Also checks that deep runstacks are ok.
(let ()
  (define bye #f)
  (define hi #f)
  (define k #f)
  
  (define s (make-semaphore))
  (define s2 (make-semaphore))
  (define s3 (make-semaphore))
  (define s4 (make-semaphore))
  (define s5 (make-semaphore))
  
  (define t0
    (thread (lambda ()
	      (semaphore-wait s)
	      (semaphore-wait s)
	      (kill-thread t))))

  (define t
    (thread (lambda () 
	      (let loop ([n 4000])
		(with-continuation-mark 'x 10 
		  (dynamic-wind
		      void
		      (lambda ()
			(let ()
			  (if (zero? n)
			      (let ()
				(let/cc x 
				  (set! k x) 
				  (printf "Bye\n")
				  (semaphore-post s)
				  (sync s2 s3 s4 s5))
				(printf "Hi\n"))
			      (loop (sub1 n)))))
		      void))))))
  (semaphore-post s)
  
  (thread-wait t)
  (thread-wait (thread k)))

; ----------------------------------------

(test #f thread-cell-values? 10)
(test #t thread-cell-values? (current-preserved-thread-cell-values))

(let ([c (make-thread-cell 10)]
      [c2 (make-thread-cell -10 #t)]
      [c3 (make-thread-cell 3 #t)])
  (test 10 thread-cell-ref c)
  (test -10 thread-cell-ref c2)
  (let ([orig (current-preserved-thread-cell-values)])
    (test (void) thread-cell-set! c 11)
    (test (void) thread-cell-set! c2 -11)
    (test 11 thread-cell-ref c)
    (test -11 thread-cell-ref c2)
    (test 3 thread-cell-ref c3)
    (let ([check-sub
	   (lambda ()
	     (thread-wait (thread (lambda () 
				    (test 10 thread-cell-ref c)
				    (test -11 thread-cell-ref c2)
				    (test 3 thread-cell-ref c3)
				    (test (void) thread-cell-set! c 12)
				    (test 12 thread-cell-ref c)
				    (test (void) thread-cell-set! c2 -12)
				    (test -12 thread-cell-ref c2)
				    (test (void) thread-cell-set! c3 13)
				    (test 13 thread-cell-ref c3)))))]
	  [post (current-preserved-thread-cell-values)])
      (check-sub)
      (current-preserved-thread-cell-values orig)
      (test 11 thread-cell-ref c)
      (test -10 thread-cell-ref c2)
      (test 3 thread-cell-ref c3)
      (test (void) thread-cell-set! c3 23)
      (test 23 thread-cell-ref c3)
      (current-preserved-thread-cell-values post)
      (test 11 thread-cell-ref c)
      (test -11 thread-cell-ref c2)
      (test 3 thread-cell-ref c3)
      (check-sub)
      (thread-wait (thread (lambda () 
			     (current-preserved-thread-cell-values post)
			     (test 10 thread-cell-ref c)
			     (test -11 thread-cell-ref c2)
			     (test 3 thread-cell-ref c3)
			     (test (void) thread-cell-set! c3 13)
			     (test 13 thread-cell-ref c3)
			     (current-preserved-thread-cell-values post)
			     (test 3 thread-cell-ref c3)))))))


;; ----------------------------------------
;; Check that nested continuations sharing saved runstacks
;;  work properly:

(test '(5050 5050)
      'shared-saved-runstacks
      (parameterize ([current-thread-initial-stack-size 3])
	(let ([ch (make-channel)]
	      [r-ch (make-channel)])
	  (let ([t (thread
		    (lambda ()
		      (define (mk-list put)
			(let loop ([n 100])
			  (if (zero? n)
			      (let/cc k
				(put k)
				null)
			      (cons n (loop (sub1 n))))))
		      (define (sum l)
			(let loop ([l l])
			  (if (null? l)
			      0
			      (+ (car l) (loop (cdr l))))))
		      (let ([c1 #f])
			(let ([l (mk-list (lambda (k)
					    (sum (mk-list (lambda (k) (channel-put ch k))))))])
			  (channel-put r-ch (sum l))))))])
	    (let ([k (channel-get ch)])
	      (list
	       (sync r-ch)
	       (begin
		 (thread (lambda () (k null)))
		 (sync r-ch))))))))

;; --------------------
;; Check BEGIN_ESCAPABLE:

;; Races conditions due to the `sleep' calls here are ok. The
;; intended order will happen often enough for the text to be
;; useful.

(let ([try
       (lambda (break? kill?)
         (let ([t (parameterize ([current-directory (or (current-load-relative-directory)
                                                        (current-directory))])
                    (thread (lambda () 
                              (with-handlers ([exn:break? void])
                                (let loop () (directory-list) (loop))) 
                              (when kill?
                                (let loop () (sleep 0.01) (loop))))))])
           (sleep SLEEP-TIME)
           (when break?
             (break-thread t)
             (when kill?
               (sleep SLEEP-TIME)))
           (when kill?
             (kill-thread t))
           (thread-wait t)))])
  (try #t #f)
  (try #f #t)
  (try #t #t))

; --------------------

;; Make sure shared thread cell is not exposed:
(test #f 'no-breaks (with-handlers ([void (lambda (x) (break-enabled))]) (/ 0)))
(test #t 'no-breaks (with-handlers ([void (lambda (x) (break-enabled #t) (break-enabled))]) (/ 0)))
(test #f 'no-breaks (with-handlers ([void (lambda (x) (break-enabled))]) (/ 0)))
(test #t 'no-breaks (with-handlers ([(lambda (x) (break-enabled #t)) (lambda (x) (break-enabled))]) (/ 0)))
(test #f 'no-breaks (with-handlers ([void (lambda (x) (break-enabled))]) (/ 0)))

; --------------------

;; Make sure that transitive thread-resume keeps a strong link
;; when thread is explicitly suspended (instead of just blocked)
(let ([run
       (lambda (suspend-first?)
         (let ([go (make-semaphore)]
               [done (make-semaphore)])
           (for ([i (in-range 100)])
             (let ([t
                    (thread (lambda ()
                              (semaphore-wait go)
                              (semaphore-post done)))])
               (when suspend-first?
                 (thread-suspend t))
               (thread-resume t (current-thread))
               (thread-suspend t)))
           (let ([me (current-thread)])
             (thread (lambda ()
                       (sync (system-idle-evt))
                       (collect-garbage)
                       (collect-garbage)
                       (thread-resume me)))
             (thread-suspend me))
           (for ([i (in-range 100)])
             (semaphore-post go))
           (for ([i (in-range 100)])
             (semaphore-wait done))
           (test 'resume-worked values 'resume-worked)))])
  (run #f)
  (run #t))

;; Make sure that transitive thread-resume keeps a weak link
;; when thread is blocked
(unless (eq? 'cgc (system-type 'gc))
  (let ([run
         (lambda (suspend-first?)
           (let ([done (make-semaphore)])
             (let ([boxes
                    (for/list ([i (in-range 100)])
                      (let ([t
                             (thread (lambda ()
                                       (semaphore-wait (make-semaphore))
                                       (semaphore-post done)))])
                        (when suspend-first?
                          (sync (system-idle-evt))
                          (thread-suspend t))
                        (thread-resume t (current-thread))
                        (make-weak-box t)))])
               (sync (system-idle-evt))
               (collect-garbage)
               (collect-garbage)
               (test #t > (apply + (map (lambda (b) (if (weak-box-value b)
                                                        0
                                                        1))
                                        boxes))
                     50)
               (test #f sync/timeout 0.0 done))))])
    (run #f)
    (run #t)))

; --------------------

;; Check that the default uncaught-exception handler falls
;; back to the default error escape handler if the current
;; one doesn't escape.
(test 'done
      'error-non-escape-handler
      (begin
        (call-with-continuation-prompt
         (lambda ()
           (parameterize ([error-escape-handler void]
                          [error-display-handler void])
             (raise 'oops))))
        'done))

;; Check that if the current error port is broken,
;; so that the default error display handler fails,
;; then check that an error is logged.
(test #t
      regexp-match? 
      #rx"output port is closed" 
      (let* ([p (open-output-bytes)]
             [l (make-logger)]
             [r (make-log-receiver l 'error)])
        (close-output-port p)
        (call-with-continuation-prompt
         (lambda ()
           (parameterize ([current-error-port p]
                          [current-logger l])
             (raise 'ack))))
        (vector-ref (sync r) 1)))


; --------------------
;; initial prompt uses the default abort handler:

(let ([v #f])
  (sync
   (thread
    (lambda ()
      (abort-current-continuation
       (default-continuation-prompt-tag)
       (lambda () (set! v "yes"))))))
  (test "yes" values v))

; --------------------
;; Make sure that extracting a procedure name for a thread
;; doesn't create trouble:

(for ([i 1000])
  (thread (make-keyword-procedure (lambda (x y) '()))))

;; --------------------
;; Make sure that thread time accounting works:

(let ([t (thread (λ () (let loop () (loop))))])
  (sleep 1)
  (define s (current-process-milliseconds t))
  (kill-thread t)
  (test #t positive? s))

(test #t integer? (current-process-milliseconds))
(test #t integer? (current-process-milliseconds #f))
(test #t integer? (current-process-milliseconds (thread void)))
(test #t integer? (current-process-milliseconds 'subprocesses))
(err/rt-test (current-process-milliseconds 'other))

;; --------------------
;; Check `thread-break` on a thread kiled while it tried to sync:

(let ()
  (define t (thread (lambda () (sync never-evt))))
  (sync (system-idle-evt))
  (kill-thread t)
  (test #t thread-dead? t)
  (sync (system-idle-evt))
  (test (void) break-thread t)
  (test #t thread-dead? t))

;; --------------------
;; Ending a thread that has work for other threads, and ending the main
;; thread; the scheduler sleeps forever in case of a failure, so use
;; another process

(let ()
  (define (check expected-out expected-status name . exprs)
    (define exe (find-system-path 'exec-file))
    ;; `subprocess` needs a file-stream port, `#f` or 'stdout for stderr, and the
    ;; current error port is neither when the suite runs through `quiet.rktl`, so
    ;; take a pipe and copy it along instead
    (define-values (sp o i e)
      (apply subprocess #f #f #f
             (or (find-executable-path exe) exe)
             "-l" "racket/base"
             (let loop ([l exprs])
               (if (null? l)
                   null
                   (list* "-e" (format "~s" (car l)) (loop (cdr l)))))))
    (close-output-port i)
    ;; drain the pipe as it fills, so that a child writing to stderr cannot block
    (define e-copy (thread (lambda () (copy-port e (current-error-port)))))
    (define done? (sync/timeout 30 sp))
    (unless done?
      (subprocess-kill sp #t)
      (sync sp))
    (define r (read-bytes 1000 o))
    (close-input-port o)
    (thread-wait e-copy)
    (close-input-port e)
    (test (list expected-out expected-status) name
          (list (if (eof-object? r) "" (bytes->string/utf-8 r))
                (and done? (subprocess-status sp)))))

  ;; `a` writes for `t` and doesn't return normally
  (for ([end '((kill-thread (current-thread))
               (custodian-shutdown-all c)
               (thread-suspend (current-thread))
               (void))])
    (check "7" 0 (list 'work-before-end end)
           `(begin
              (define-values (i o) (make-pipe))
              (define c (make-custodian))
              (define t (thread (lambda () (sync i) (write (read-byte i)))))
              (define a
                (parameterize ([current-custodian c])
                  (thread (lambda ()
                            (for ([k 5]) (sleep)) ; let `t` poll
                            (write-byte 7 o)
                            ,end))))
              (void (sync t)))))

  ;; the main thread is killed by a thread that then ends
  (for ([other '((void)
                 (thread (lambda () (sync never-evt)))
                 (thread #:pool 'own (lambda () (let loop () (loop)))))])
    (check "" 0 (list 'main-thread-killed other)
           `(begin
              (define main (current-thread))
              (void ,other)
              (void (thread (lambda () (kill-thread main))))
              (sync never-evt)))))

; --------------------
;; regression test for a channel operation that arrives after a
;; `port-commit-peeked` is already waiting on the other side of the
;; channel: a get after a commit with a `channel-put-evt`, or a put
;; after a commit with a channel; neither should get stuck

(for* ([kind (in-list (if (tcp-localhost-available?)
                          '(pipe tcp)
                          '(pipe)))]
       [direction (in-list '(get put))]
       [mode (in-list '(direct sync sync-timeout))]
       [where (in-list '(main thread))])
  (define-values (i o close-all)
    (case kind
      [(pipe)
       (define-values (i o) (make-pipe))
       (values i o (lambda ()
                     (close-input-port i)
                     (close-output-port o)))]
      [(tcp)
       (define l (tcp-listen 0 4 #t))
       (define-values (la lp ra rp) (tcp-addresses l #t))
       (define-values (ci co) (tcp-connect "localhost" lp))
       (define-values (i o) (tcp-accept l))
       (tcp-close l)
       (values i co (lambda ()
                      (close-input-port ci)
                      (close-output-port co)
                      (close-input-port i)
                      (close-output-port o)))]))
  (write-bytes #"0123456789abcdef" o)
  (flush-output o)
  (test #"01234567" peek-bytes 8 0 i)
  (define ch (make-channel))
  (define committed? #f)
  (define c (thread (lambda ()
                      (set! committed?
                            (port-commit-peeked 4
                                                (port-progress-evt i)
                                                (case direction
                                                  [(get) (channel-put-evt ch 'c)]
                                                  [(put) ch])
                                                i)))))
  (sync (system-idle-evt))
  ;; the commit is now waiting; returns 'c on success:
  (define (rendezvous)
    (case direction
      [(get)
       (case mode
         [(direct) (channel-get ch)]
         [(sync) (sync ch)]
         [(sync-timeout) (sync/timeout 3 ch)])]
      [(put)
       (and (case mode
              [(direct) (channel-put ch 'c)]
              [(sync) (sync (channel-put-evt ch 'c))]
              [(sync-timeout) (sync/timeout 3 (channel-put-evt ch 'c))])
            'c)]))
  (define result
    (case where
      [(main)
       ;; if this thread gets stuck, then break it
       (define main-thread (current-thread))
       (define watchdog (thread (lambda ()
                                  (sleep 5)
                                  (break-thread main-thread))))
       (with-handlers ([exn:break? (lambda (exn) 'stuck)])
         (begin0
           (rendezvous)
           (kill-thread watchdog)))]
      [(thread)
       (define result 'stuck)
       (define t (thread (lambda () (set! result (rendezvous)))))
       (sync/timeout 5 t)
       (kill-thread t)
       result]))
  (test 'c `(rendezvous ,kind ,direction ,mode ,where) result)
  (test c sync/timeout 5 c)
  (test #t values committed?)
  (test #"4567" peek-bytes 4 0 i)
  (kill-thread c)
  (close-all))

; --------------------

(report-errs)
