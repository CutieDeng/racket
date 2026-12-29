#lang racket/base
(require racket/fixnum
         "config.rkt"
         "place-local.rkt"
         "place-object.rkt"
         "check.rkt"
         "internal-error.rkt"
         "host.rkt"
         "parameter.rkt"
         "atomic.rkt"
         "custodian-object.rkt"
         "thread.rkt"
         (submod "thread.rkt" for-future)
         (submod "custodian.rkt" for-future)
         (submod "semaphore.rkt" for-future)
         "sync.rkt"
         "evt.rkt"
         "future-object.rkt"
         "future-id.rkt"
         "future-lock.rkt"
         "future-logging.rkt"
         "error.rkt"
         (only-in '#%paramz
                  parameterization-key)
         (only-in '#%unsafe
                  unsafe-vector*-ref
                  unsafe-vector*-set!
                  unsafe-vector*-cas!
                  unsafe-call-with-composable-continuation/no-wind
                  unsafe-abort-current-continuation/no-wind))

;; See "README.txt" for some general information about this
;; implementation of futures.

(provide init-future-place!
         futures-enabled?
         future
         future?
         would-be-future
         touch
         thread/parallel
         make-parallel-thread-pool
         parallel-thread-pool-close
         parallel-thread-pool?
         future-block
         future-start-foreign
         future-end-foreign
         future-end-foreign-after-reset
         mutex-acquire/shutdown-continues
         current-future-prompt
         currently-running-future
         reset-future-logs-for-tracing!
         mark-future-trace-end!
         set-processor-count!
         poll-parallel-thread-will-executor)

(module+ for-place
  (provide set-place-future-procs!
           kill-future-schedulers))

(module+ for-fsemaphore
  (provide future*-lock
           set-future*-state!
           future-maybe-notify-stop
           future-suspend
           future-notify-dependent
           wakeup-this-place
           future-unblock
           call-in-future))

(define (init-future-place!)
  (init-future-logging-place!)
  (init-parallel-thread-will-executor!))

(define (futures-enabled?)
  (threaded?))

;; ----------------------------------------

(struct future-evt (future wait-done?)
  #:property prop:evt (poller (lambda (fe poll-ctx)
                                (define f (future-evt-future fe))
                                (lock-acquire (future*-lock f))
                                (define s (future*-state f))
                                (lock-release (future*-lock f))
                                (cond
                                  [(if (future-evt-wait-done? fe)
                                       (not (eq? s 'done))
                                       (or (eq? s 'running)
                                           (fsemaphore-waiter? s)))
                                   (values #f fe)]
                                  [else (values '(#t) #f)]))))

(define-place-local fsemaphore-wait-poll #f)

(define (create-future thunk cust would-be?)
  (define id (get-next-id))
  (log-future 'create #:data id)
  (future* id
           (make-lock) ; lock
           cust
           #f          ; parallel
           (and would-be? 'would-be)
           thunk
           #f          ; prev
           #f          ; next
           #f          ; results
           #f          ; state
           #hasheq()   ; dependents
           #f          ; suspend-pthread-id
           #f          ; suspend-timestamp
           #f))        ; worker

(define (future? v)
  (future*? v))

(define (current-future-in-future-thread) ; includes would-be futures
  (define f (current-future))
  (and f
       (or (in-future-thread?)
           (eq? (future*-kind f) 'would-be))
       f))

(define (current-parallel-future-in-racket-thread)
  (define f (current-future))
  (and f
       (let ([t (current-thread/in-racket)])
         (and t (future*-parallel f)))
       f))

(define future-scheduler-prompt-tag (make-continuation-prompt-tag 'future-scheduler))
(define future-start-prompt-tag (make-continuation-prompt-tag 'future-start))

(define (current-future-prompt)
  (define f (current-future))
  (cond
    [(not f)
     ;; can happen just after changing from 'would-be to 'was if something
     ;; prompt-related precipitated the block
     #f]
    [(future*-parallel f)
     ;; in a parallel thread, the future sees the full continuation,
     ;; whether it's running in a future pthread or as a Racket thread
     #f]
    [else
     future-scheduler-prompt-tag]))

;; called with lock on f held;
;; in a non-main pthread, caller is responsible for logging 'end-work;
;; in a non-mail thread, calls `(end-uninterruptible)` just before starting thunk
(define (run-future f
                    #:was-blocked? [was-blocked? #f]
                    #:as-unblock? [as-unblock? #f])
  (assert (or (not (future*-state f))
              (and (or (eq? (future*-state f) 'blocked)
                       (future? (future*-state f)))
                   (in-racket-thread?))))
  (assert (not (future-scheduled? f)))
  (set-future*-state! f (if as-unblock?
                            #f ; like an unscheduled future
                            'running))
  (define thunk (future*-thunk f))
  (assert thunk)
  (set-future*-thunk! f #f)
  (lock-release (future*-lock f))
  (when was-blocked?
    (when (logging-futures?)
      (define prim-name (continuation-current-primitive* thunk))
      (log-future (if as-unblock? 'sync 'block) (future*-id f)
                  #:timestamp (if (future*-kind f)
                                  (current-inexact-milliseconds)
                                  (future*-suspend-timestamp f))
                  #:pthread-id (and (not (future*-kind f))
                                    (future*-suspend-pthread-id f))
                  #:prim-name prim-name)
      (log-future (if as-unblock? 'sync 'result) (future*-id f)
                  #:prim-name prim-name)))
  (unless (eq? (future*-kind f) 'was)
    (log-future 'start-work (future*-id f)))
  (define (finish! results state)
    (start-uninterruptible)
    (lock-acquire (future*-lock f))
    (future-maybe-notify-stop f)
    (set-future*-results! f results)
    (set-future*-state! f state)
    (define deps (future*-dependents f))
    (set-future*-dependents! f #hasheq())
    (lock-release (future*-lock f))
    ;; stay in uninterrupted mode here, because we need to make sure
    ;; that dependents get rescheduled
    (future-notify-dependents deps f)
    (wakeup-racket-thread f)
    (end-uninterruptible)
    (log-future 'complete (future*-id f)))
  (cond
    [(current-future-in-future-thread)
     (define p (future*-parallel f))
     (when p
       (set-engine-thread-cell-state! (parallel*-cells p)))
     ;; An attempt to escape will cause the future to block, so
     ;; we only need to handle success
     (call-with-values (lambda ()
                         (call-with-continuation-prompt
                          (lambda ()
                            ;; The engine's first prefix is in uninterruptible mode, so
                            ;; it schedules `expire-future-engine`; drop that, because
                            ;; stopping here would capture the call of `thunk` (an older
                            ;; continuation) and nest it in each suspend
                            (flush-end-atomic-callbacks!)
                            (end-uninterruptible) ; balances start in `run-future-in-worker`
                            (thunk))
                          future-start-prompt-tag
                          (lambda args (void))))
                       (lambda results
                         (finish! results 'done)))]
    [as-unblock?
     ;; result is ignored, and will not block, but might suspend
     ;; to be rescheduled to run in a future pthread
     (current-future f)
     (set-engine-thread-cell-state! (parallel*-cells (future*-parallel f)))
     ;; unblock thread's start has `future-start-prompt-tag` prompt:
     (thunk)]
    [(and (eq? (future*-kind f) 'would-be)
          ;; if we're in a parallel thread, don't try to track would-be blocking
          (not (current-future)))
     ;; Similar to `(current-future-in-future-thread)` case, but retries
     ;; excplitily if the future blocks
     (call-with-values (lambda ()
                         (call-with-continuation-prompt
                          (lambda ()
                            (current-future f)
                            (begin0
                              (thunk)
                              ;; If the future was blocked, then this part of its
                              ;; continuation may be running in a parallel thread,
                              ;; which must keep its own future
                              (when (eq? (current-future) f)
                                (current-future #f))))
                          future-start-prompt-tag
                          (lambda args
                            ;; Blocked as a would-be future; `(current-future)` has been
                            ;; reset to #f, and `future-kind` set to 'was, and we can retry immediately
                            (touch f))))
                       (lambda results
                         (when (eq? (future*-state f) 'running)
                           (finish! results 'done)
                           (log-future 'end-work (future*-id f)))))]
    [else
     ;; No need for the future prompt tag
     (dynamic-wind
      (lambda () (void))
      (lambda ()
        (with-continuation-mark
         currently-running-future-key f
         (call-with-values thunk
                           (lambda results
                             (finish! results 'done)))))
      (lambda ()
        (unless (eq? (future*-state f) 'done)
          (finish! #f 'aborted))
        (log-future 'end-work (future*-id f))))]))

(define/who (future thunk)
  (check who (procedure-arity-includes/c 0) thunk)
  (cond
    [(not (futures-enabled?))
     (would-be-future thunk)]
    [else     
     (define me-f (current-future))
     (when (and me-f (future*-parallel me-f)) (future-block)) ; note: don't block plain futures
     (define cust (future-custodian me-f))
     ;; not needed in a future pthread, where a plain future is running
     ;; already with the same custodian, but needed in a would-be future
     (when (and cust (or (not me-f) (in-racket-thread?)))
       (maybe-start-scheduler)
       (set-custodian-sync-futures?! cust #t))
     (when (and me-f (future*-parallel me-f)) (future-unblock))
     (define f (create-future thunk cust #f))
     (when cust
       (schedule-future! f))
     f]))

(define/who (would-be-future thunk)
  (check who (procedure-arity-includes/c 0) thunk)
  (define me-f (current-future))
  (when (and me-f (future*-parallel me-f)) (future-block)) ; note: don't block plain futures
  (ensure-place-wakeup-handle)
  (define cust (future-custodian me-f))
  (when (and me-f (future*-parallel me-f)) (future-unblock))
  (define f (create-future thunk cust #t))
  f)

;; not allowed in a future pthread for a parallel thread; a parallel
;; thread's future has no custodian of its own, so use the thread's
(define (future-custodian me-f)
  (assert (or (not me-f) (not (future*-parallel me-f)) (in-racket-thread?)))
  (if (and me-f (not (future*-parallel me-f)))
      (future*-custodian me-f)
      (thread-representative-custodian (current-thread/in-racket))))

(define (custodian-shut-down?/other-pthread* c)
  ;; parallel thread futures have no custodian of their own
  (and c (custodian-shut-down?/other-pthread c)))

(define/who (make-parallel-thread-pool [n pthread-count])
  (check who exact-positive-integer? n)
  (make-phantom-bytes (* n 1024)) ; intended to make sure that `n` is reasonable
  (create-parallel-thread-pool 'make-parallel-thread-pool n +inf.0 (current-custodian) #f))

(define (create-parallel-thread-pool who n capacity cust own?)
  (or (atomically
       (define s (start-scheduler n #t))
       (set-place-schedulers! current-place (hash-set (place-schedulers current-place) s #t))
       (define pool (parallel-thread-pool s capacity 0 #f))
       (cond
         [own?
          ;; leave custodian shutdown to thread; thread will need a will to ensure
          ;; pool shutdown if the thread is GCed, but that's up to `thread/parallel`
          pool]
         [(not cust)
          pool]
         [else
          (define cref (custodian-register-pool cust pool (lambda (pool c)
                                                            (do-parallel-thread-pool-close pool))))
          (set-parallel-thread-pool-custodian-reference! pool cref)
          (cond
            [cref pool]
            [else
             ;; custodian is shut down, so don't leave the workers behind
             (do-parallel-thread-pool-close pool)
             #f])]))
      (raise-custodian-is-shut-down who cust)))

(define/who (parallel-thread-pool-close pool)
  (check who parallel-thread-pool? pool)
  (atomically
   (do-parallel-thread-pool-close pool)))

;; Call in atomic mode or in scheduler thread:
(define (do-parallel-thread-pool-close pool)
  (define s (parallel-thread-pool-scheduler pool))
  (host:mutex-acquire (scheduler-mutex s))
  (set-parallel-thread-pool-capacity! pool 0)
  (host:mutex-release (scheduler-mutex s))
  (thread-pool-departure pool 0)
  (unsafe-custodian-unregister pool (parallel-thread-pool-custodian-reference pool)))

(define-place-local parallel-thread-will-executor (host:make-late-will-executor void))

(define (init-parallel-thread-will-executor!)
  (set! parallel-thread-will-executor (host:make-will-executor void)))

;; Called in scheduler thread:
(define (poll-parallel-thread-will-executor)
  (cond
    [(host:will-try-execute parallel-thread-will-executor)
     => (lambda (p)
          ((car p) (cdr p))
          (poll-parallel-thread-will-executor))]))

(define (thread/parallel thunk [pool-in 'own] [keep-result? #f])
  (define who 'thread)
  (check who (procedure-arity-includes/c 0) thunk)
  (check who (lambda (v) (or (eq? v 'own) (parallel-thread-pool? v)))
         #:contract "(or/c #f 'own parallel-thread-pool?)"
         pool-in)
  (check who (lambda (v) (or (not v) (eq? v 'results))) #:contract "(or/c #f 'results)" keep-result?)
  (cond
    [(not (futures-enabled?))
     (thread thunk)]
    [else
     (define cust (current-custodian))
     (define pool (if (eq? pool-in 'own)
                      (create-parallel-thread-pool 'thread 1 1 cust #t)
                      pool-in))
     (define paramz (current-parameterization))
     (define break-enabled (inheritable-break-enabled-cell))
     (define thunk-in-prompt
       (lambda ()
         ;; Use the default prompt tag inside a prompt with
         ;; `future-start-prompt-tag` so that capturing the
         ;; continuation (as far as clients can tell) does
         ;; not capture its futureness, and also so that
         ;; continuation-mark actions generally complete local
         ;; to the future
         (call-with-continuation-prompt
          (lambda ()
            (with-continuation-mark
              parameterization-key paramz
              (with-continuation-mark
                break-enabled-key break-enabled
                (begin
                  (check-for-break)
                  (if keep-result?
                      (thunk)
                      (begin
                        (thunk)
                        (void)))))))
          (default-continuation-prompt-tag)
          no-results-on-abort-handler)))
     (define me-f (create-future thunk-in-prompt #f #f))
     (define pool-closed? #f)
     ;; The thread is accessible through its custodian as soon as it is
     ;; registered, and another thread (or an asynchronous callback) can
     ;; shut down or suspend the custodian right after that. So, the
     ;; thread, its future, and the future's place in the pool become
     ;; visible in one step.
     (define (connect-to-future! th cells) ; in atomic mode
       (set-future*-parallel! me-f (parallel* pool th #t cells))
       (cond
         [(enter-pool! pool)
          (define departure-box (box pool))
          (thread-init-kill-callback! th (lambda ()
                                           (future-external-stop me-f)
                                           (set-box! departure-box #f)
                                           (thread-pool-departure pool -1)))
          (thread-push-suspend+resume-callbacks! (lambda () (future-external-stop me-f))
                                                 (lambda () (future-external-resume me-f))
                                                 th)
          ;; if the thread becomes unreachable, need an explicit termination
          ;; to exit the pool (which will maybe cause the pool to be shut down)
          (host:will-register parallel-thread-will-executor departure-box parallel-thread-unreachable)
          ;; start, unless the custodian is suspended, in which case
          ;; resuming the thread starts it
          (thread-update-custodian-pause! th)
          (unless (thread-suspended? th)
            (future-external-resume me-f))]
         [else
          (set! pool-closed? #t)
          (do-kill-thread th)]))
     (define th
       ;; an own pool is closed if its thread cannot be created (for
       ;; example, because the custodian is shut down)
       (with-handlers* ([(lambda (e) (eq? pool-in 'own))
                         (lambda (e)
                           (atomically (do-parallel-thread-pool-close pool))
                           (raise e))])
       (do-make-thread who
                       #:name (object-name thunk)
                       #:break-enabled-cell parallel-break-disabled-cell
                       #:custodian cust
                       #:schedule? #f
                       #:keep-result? keep-result?
                       #:when-registered connect-to-future!
                       (lambda ()
                         (let loop ()
                           (call-with-continuation-prompt
                            (lambda () (touch-blocked me-f))
                            future-start-prompt-tag
                            (lambda args
                              (loop))))))))
     (when pool-closed?
       (raise-arguments-error who "the parallel thread pool has been closed"))
     th]))

;; called in scheduler thread
(define (parallel-thread-unreachable departure-box)
  (define pool (unbox departure-box))
  (when pool (thread-pool-departure pool -1)))

;; in Racket thread
;; used to implement `fsemaphore-wait` when not in a future
(define (call-in-future thunk)
  (define me-f
    (cond
      [(futures-enabled?)
       (define me-f (create-future thunk #f #f))
       (define pool
         (atomically
          (or fsemaphore-wait-poll
              (let ([pool (create-parallel-thread-pool 'call-in-future 1 +inf.0 #f #f)])
                (set! fsemaphore-wait-poll pool)
                pool))))
       (set-future*-parallel! me-f (parallel* pool #f #t #f))
       ;; the current thread waits for the future to be done
       (set-future*-dependents! me-f (hash-set (future*-dependents me-f) 'place #t))
       me-f]
      [else (would-be-future thunk)]))
  (dynamic-wind
    (lambda ()
      (atomically
       (thread-push-kill-callback! (lambda () (future-external-stop me-f)))
       (thread-push-suspend+resume-callbacks! (lambda () (future-external-stop me-f))
                                              (lambda () (future-external-resume me-f)))
       ;; in the same atomic step, since the callbacks could otherwise
       ;; stop or start the future, too
       (future-external-resume me-f)))
    (lambda ()
      (sync (future-evt me-f #t)))
    (lambda ()
      (atomically
       (future-external-stop me-f)
       (thread-pop-suspend+resume-callbacks!)
       (thread-pop-kill-callback!)))))

;; When two futures interact, we may need to adjust both;
;; to keep locks ordered, take lock of future with the
;; lower ID, first; beware that the two futures may be
;; the same (in which case we're headed for a circular
;; dependency)
(define (lock-acquire-both f)
  (define me-f (current-future-in-future-thread))
  (cond
    [(or (not me-f)
         (eq? me-f f))
     (lock-acquire (future*-lock f))]
    [((future*-id me-f) . < . (future*-id f))
     (lock-acquire (future*-lock me-f))
     (lock-acquire (future*-lock f))]
    [else
     (lock-acquire (future*-lock f))
     (lock-acquire (future*-lock me-f))]))

(define (lock-release-both f)
  (lock-release-current)
  (lock-release (future*-lock f)))

(define (lock-release-current)
  (define me-f (current-future-in-future-thread))
  (when me-f
    (lock-release (future*-lock me-f))))

(define/who (touch f)
  (check who future*? f)
  (lock-acquire-both f)
  (define s (future*-state f))
  (cond
    [(eq? s 'done)
     (lock-release-both f)
     (apply values (future*-results f))]
    [(eq? s 'aborted)
     (lock-release-both f)
     (raise (exn:fail (error-message->string
                       'touch
                       "future previously aborted")
                      (current-continuation-marks)))]
    [(let ([cf (current-future-in-future-thread)])
       (and cf (future*-parallel cf)))
     ;; We're in a `thread/parallel` future pthread, but since `f` is
     ;; some other future, it must be one that can be referenced directly,
     ;; and it's managed by the scheduler for `future`-created futures;
     ;; block so that the future is handled in a Racket thread, where
     ;; `(current-future)` is still the parallel thread's future, but the
     ;; cases below apply; `future-block` takes the current future's lock
     (lock-release-both f)
     (future-block)
     (begin0
       (touch f)
       (future-barrier-exit))]
    [(eq? s 'blocked)
     (cond
       [(current-future-in-future-thread)
        ;; Can't run a blocked future in a future pthread
        (dependent-on-future f)]
       [else
        ;; Lock on f is held (and no current future to lock)
        (run-future f #:was-blocked? #t)
        (apply values (future*-results f))])]
    [(eq? s #f)
     (cond
       [(current-future-in-future-thread)
        ;; Need to wait on `f`, so deschedule current one;
        ;; we may pick `f` next the queue (or maybe later)
        (dependent-on-future f)]
       [(future*-kind f) ; => not scheduled
        (lock-release-current)
        ;; Lock on f is held
        (run-future f)
        (apply values (future*-results f))]
       [else
        ;; Can't be a parallel thread future, so since it isn't blocked,
        ;; it must be scheduled or has a shut down custodian
        (try-deschedule-future? f)
        (run-future f)
        (apply values (future*-results f))])]
    [(eq? s 'running)
     (cond
       [(current-future-in-future-thread)
        ;; Stop working on this one until `f` is done
        (dependent-on-future f)]
       [else
        ;; Have to wait until it's not running anywhere
        (wait-while-in-progress f)
        (touch f)])]
    [(future? s)
     (cond
       [(current-future-in-future-thread)
        ;; Waiting on `s` on, so give up on the current future for now
        (dependent-on-future f)]
       [else
        (lock-release (future*-lock f))
        (define in-progress-f (find-in-progress s))
        (cond
          [in-progress-f
           ;; `f` may be able to continue in a future pthread later
           (wait-while-in-progress in-progress-f)
           (touch f)]
          [else
           (lock-acquire (future*-lock f))
           (cond
             [(eq? (future*-state f) s)
              ;; A Racket thread is needed, so continue `f` here. It
              ;; starts by touching `s` again, which gets `s` moving, and
              ;; an exception from `s` is then raised in the continuation
              ;; of `f`. When `s` completes, it finds that `f` is no
              ;; longer waiting on it.
              (run-future f)
              (apply values (future*-results f))]
             [else
              (lock-release (future*-lock f))
              (touch f)])])])]
    [(fsemaphore-waiter? s) ; => dependent on fsemaphore
     (cond
       [(current-future-in-future-thread)
        ;; Lots to wait on, so give up on the current future for now
        (dependent-on-future f)]
       [else
        ;; Wait until fsemaphore post succeeds for the future, then try again;
        ;; a future pthread may start running the future again before this
        ;; thread notices the post, so completion must wake up the place, too
        (wait-while-in-progress f)
        (touch f)])]
    [else
     (lock-release (future*-lock f))
     (internal-error "unrecognized future state")]))

;; called in a Racket thread with the lock held on `f`, which is running
;; in a future pthread or waiting for an fsemaphore; releases the lock
(define (wait-while-in-progress f)
  (set-future*-dependents! f (hash-set (future*-dependents f) 'place #t))
  (lock-release (future*-lock f))
  (log-future 'touch-pause (future*-id f))
  (sync (future-evt f #f))
  (log-future 'touch-resume (future*-id f)))

;; called in a Racket thread without locks; looks for the future that a
;; chain of waiting futures starting with `f` ultimately waits on, and
;; returns it with its lock held if it makes progress without the help of
;; a Racket thread, or returns #f if not (or if the chain is a cycle)
(define (find-in-progress f)
  (let loop ([f f] [seen (list f)])
    (lock-acquire (future*-lock f))
    (define s (future*-state f))
    (cond
      [(or (eq? s 'running)
           (fsemaphore-waiter? s))
       f]
      [else
       (lock-release (future*-lock f))
       (and (future? s)
            (not (memq s seen))
            (loop s (cons s seen)))])))

;; called in a Racket thread for a parallel thread to start running `f`,
;; which has gotten blocked in its future pthread
(define/who (touch-blocked f)
  (lock-acquire (future*-lock f))
  (define s (future*-state f))
  (cond
    [(eq? s 'blocked)
     (run-future f #:was-blocked? #t #:as-unblock? #t)]
    [(eq? s 'done)
     (lock-release (future*-lock f))
     (apply values (future*-results f))]
    [(eq? s 'aborted)
     (lock-release (future*-lock f))
     #f]
    [else
     ;; the future is not blocked; suspend and get resumed if/when
     ;; needed again; make sure we deschedule while still in atomic
     ;; mode (via the future locks' uninterruptible mode), so that
     ;; the thread is definitely descheduled and can be reshceduled by
     ;; the future via `wakeup-racket-thread`
     ((thread-deschedule! #:last-step (lambda () (lock-release (future*-lock f)))
                          (current-thread/in-racket) #f 'future))
     ;; only reason we should get rescheduled is `wakeup-racket-thread`
     ;; or (if that one is skipped by a stop request) `future-external-resume`
     (touch-blocked f)]))

;; called in a future pthread;
;; called with lock held for both `f` and the current future
(define (dependent-on-future f)
  ;; in a future pthread, so set up a dependency and on `f` and
  ;; bail out, so the current future pthread can do other things;
  ;; note that `me-f` might be the same as `f`, in which case we'll
  ;; create a circular dependency
  (define me-f (current-future))
  (set-future*-dependents! f (hash-set (future*-dependents f) me-f #t))
  (set-future*-state! me-f f)
  (on-transition-to-unfinished)
  (unless (eq? me-f f)
    (lock-release (future*-lock f)))
  ;; almost the same as being blocked, but when `f` completes,
  ;; it will reschedule `me-f`
  (future-suspend f)
  ;; on return from `future-suspend`, no locks are held
  (touch f))

;; called in a future pthread, in a Racket thread running a would-be future,
;; or in a Racket thread is that is a future's unblock thread;
;; can be called from Rumble layer
(define (future-block)
  (start-uninterruptible)
  (define me-f (current-future-in-future-thread))
  (cond
    [me-f
     (lock-acquire (future*-lock me-f))
     (end-uninterruptible) ; future lock covers it at this point
     (future-maybe-notify-stop me-f)
     (set-future*-state! me-f 'blocked)
     (on-transition-to-unfinished)
     (future-suspend)]
    [else
     (end-uninterruptible)]))

;; called in a Racket thread running a would-be future or as an unblock thread;
;; only does something if the thread matches the future's unblock thread
(define (future-unblock)
  (when (not-atomic-mode?)
    (define me-f (current-parallel-future-in-racket-thread))
    (when (and me-f
               ;; if the thread is being suspended or killed, then it's
               ;; about to be swapped out, and it can continue here (if
               ;; at all) after that
               (not (future-stop? me-f)))
      (assert (continuation-prompt-available? future-start-prompt-tag))
      (lock-acquire (future*-lock me-f))
      (assert (eq? (future*-state me-f) #f))
      ;; Breaks are disabled for the rest of the move, so the Racket thread
      ;; cannot raise a break after the future is in the queue. The future
      ;; continues with this cell in place, so a break check before it
      ;; continues must use the cell that applies after `future-unblock`.
      (define break-cell (current-break-enabled-cell))
      (with-continuation-mark
          break-enabled-key parallel-break-disabled-cell
          (future-suspend #:reschedule? #t
                          #:break-enabled-cell break-cell
                          #:reschedule (lambda ()
                                         (current-future #f)
                                         ;; back to start, which will suspend and then
                                         ;; loop to potentially (if resumed) unblock again
                                         (unsafe-abort-current-continuation/no-wind future-start-prompt-tag (void))))))))

;; called with lock held on the current future, which implies
;; that `(current-atomic)` has been incremented, too
(define (future-suspend [touching-f #f]
                        #:reschedule? [reschedule? #f]
                        #:reschedule [reschedule #f]
                        #:break-enabled-cell [break-cell #f])
  (define me-f (current-future))
  (define th (let ([p (future*-parallel me-f)])
               (and p (parallel*-thread p))))
  (define pending-break (and th (thread-pending-break th)))
  (unsafe-call-with-composable-continuation/no-wind
   (lambda (k)
     (cond
       [(eqv? (current-atomic) 1)
        (set-future*-thunk! me-f (cond
                                   [(not th)
                                    (lambda ()
                                      (k (void)))]
                                   [(in-future-thread?)
                                    (lambda ()
                                      ;; check for break on apply in Racket thread,
                                      ;; since `no-wind` won't check automatically
                                      (call-in-continuation k check-for-break))]
                                   [else
                                    (lambda ()
                                      ;; Check for a break that was sent while the future
                                      ;; was in the queue, because the future might wait
                                      ;; before it checks otherwise. An earlier break is
                                      ;; one that the Racket thread has not delivered, so
                                      ;; checking again would just move back there.
                                      (if (eq? pending-break (thread-pending-break th))
                                          (k (void))
                                          (call-in-continuation
                                           k
                                           (lambda ()
                                             (if break-cell
                                                 (with-continuation-mark
                                                     break-enabled-key break-cell
                                                     (check-for-break))
                                                 (check-for-break))))))]))]
       [else
        ;; extra atomicity is from `start-uninterrupted`s
        (internal-error "attempting to suspend a future in uninterruptible mode")])
     ;; no future-scheduler swap out from here on:
     (unless (in-racket-thread?)
       (when (future*-parallel me-f)
         (current-swapping-out-future me-f)))
     (define timestamp (and (not (future*-kind me-f))
                            (current-inexact-milliseconds)))
     (when timestamp
       ;; delay 'block/'sync to make sure it's worth computing `(continuation-current-primitive* k)`
       (set-future*-suspend-pthread-id! me-f (get-pthread-id))
       (set-future*-suspend-timestamp! me-f timestamp))
     (when reschedule?
       (schedule-future! me-f))
     (unless (in-racket-thread?)
       ;; drop an `expire-future-engine` callback, which would only
       ;; stop the engine on the way out
       (flush-end-atomic-callbacks!))
     ;; Release lock and go out of atomic mode:
     (lock-release (future*-lock me-f))
     (when touching-f
       (log-future 'touch (future*-id me-f) #:data (future*-id touching-f)
                   #:timestamp (or timestamp
                                   (current-inexact-milliseconds))))
     (when timestamp
       (log-future 'suspend (future*-id me-f) #:timestamp timestamp))
     (cond
       [reschedule
        (reschedule)]
       [(future*-kind me-f)
        (current-future #f)
        (set-future*-kind! me-f 'was)
        (unsafe-abort-current-continuation/no-wind future-start-prompt-tag (void))]
       [else
        (wakeup-racket-thread me-f)
        (unsafe-abort-current-continuation/no-wind future-scheduler-prompt-tag (void))]))
   future-start-prompt-tag))

;; Set in a future pthread while it swaps out its current future, and
;; cleared when the pthread's run of that future ends. Each pthread has
;; its own, so another pthread of the same pool that swaps out its own
;; future does not suppress break checks or check-ins here.
(define current-swapping-out-future (make-pthread-parameter #f))

(define (future-swapping-out? f)
  (eq? (current-swapping-out-future) f))

;; in future's own pthread and in uninterrupted mode
(define (wakeup-racket-thread me-f)
  (define p (future*-parallel me-f))
  (when p
    ;; if the future is stopped, then `future-external-resume` takes
    ;; care of the thread
    (unless (parallel*-stop? p)
      (define th (parallel*-thread p))
      (when th
        (assert (in-future-thread?))
        (set-engine-thread-cell-state! #f)
        (host:post-as-asynchronous-scheduler-callback
         (lambda ()
           ;; in atomic mode and in arbitrary Racket thread selected by scheduler
           (cond
             [(thread-descheduled? th)
              ;; If the thread wasn't descheduled most recently by its future,
              ;; then the Racket thread could still have noticed the waiting
              ;; future thread early, ran it, and then get descheduled for some
              ;; other good reason
              (when (eq? 'future (thread-interrupt-callback th))
                (set-thread-interrupt-callback! th #f)
                (unless (or (is-thread-dead? th)
                            (thread-suspended? th))
                  (thread-reschedule! th)))]
             [else
              ;; Racket thread should be on its way back to `touch-blocked` or
              ;; already noticed the reader future; in the former case, it will
              ;; check on the future without needing to be rescheduled
              (void)])))))))

;; in atomic mode in Racket thread when an unblocking thread is killed or suspended;
;; the future can be in any state on entry; it ends up descheduled, not running, and
;; not waiting for an fsemaphore; see `parallel*` in "future-object.rkt"
(define (future-external-stop f)
  (cond
    [(futures-enabled?)
     (lock-acquire (future*-lock f))
     (cond
       [(try-deschedule-future? f)
        (set-parallel*-stop?! (future*-parallel f) #t)
        (lock-release (future*-lock f))]
       [else
        (set-parallel*-stop?! (future*-parallel f) #t)
        (let loop ()
          (define s (future*-state f))
          (cond
            [(eq? s 'running)
             (lock-release (future*-lock f))
             (drain-async-callbacks)
             ;; relying on the fact that an asychornous callback post
             ;; will also wake up the place
             (sleep-this-place #f)
             (lock-acquire (future*-lock f))
             (loop)]
            [(fsemaphore-waiter? s)
             ;; If the future continues later, it will wait again
             (set-future*-state! f #f)
             (lock-release (future*-lock f))
             ((fsemaphore-waiter-remove! s) s)]
            [else
             (lock-release (future*-lock f))]))])]
    [else
     ;; used by `call-in-future` on a would-be future
     (when (eq? (future*-state f) 'running)
       (set-future*-state! f 'stop))]))

;; lock on f is held
(define (future-maybe-notify-stop f)
  (define p (future*-parallel f))
  (when (and p
             (parallel*-stop? p)
             (eq? (future*-state f) 'running))
    (wakeup-this-place)))

;; in atomic mode in Racket thread when an unblocking thread is resumed or started;
;; does nothing if the future is not stopped
(define (future-external-resume f)
  (cond
    [(futures-enabled?)
     (define p (future*-parallel f))
     (lock-acquire (future*-lock f))
     (when (parallel*-stop? p)
       (set-parallel*-stop?! p #f)
       (cond
         [(not (future*-state f))
          ;; without a thunk, the Racket thread is running the future
          (when (future*-thunk f)
            (schedule-future! f))]
         [else
          ;; Blocked or done. The future may have queued a reschedule
          ;; already, or maybe it skipped the reschedule due to
          ;; `parallel*-stop?` being set; clear the interrupt callback so
          ;; the thread can be rescheduled
          (define th (parallel*-thread p))
          (when (and th (eq? 'future (thread-interrupt-callback th)))
            (set-thread-interrupt-callback! th #f))]))
     (lock-release (future*-lock f))]
    [else
     ;; used by `call-in-future` on a would-be future
     (when (eq? (future*-state f) 'stop)
       (set-future*-state! f 'running))]))

;; ----------------------------------------

(define pthread-count 1)

;; Called by io layer
(define (set-processor-count! n)
  (set! pthread-count n))

(struct scheduler ([workers #:mutable]
                   [futures-head #:mutable]
                   [futures-tail #:mutable]
                   mutex   ; guards futures chain; see "future-lock.rkt" for discipline
                   cond    ; signaled when chain goes from empty to non-empty
                   round-robin ; #f or 'round
                   [capacity #:mutable])
  #:authentic)

(struct worker (id
                [pthread #:mutable]
                current-future-box ; reports current or claimed future (for access external to pthread)
                [state #:mutable]
                status-vec ; see `worker-ping` and `worker-foreign`
                [exit #:mutable]) ; escape procedure to exit the pthread
  #:authentic)

;; A worker's status is
;;  * whether the thread should check in with the scheduler, which is
;;    changed only with the scheduler lock held; and
;;  * whether the thread is in a foreign call:
;;     - #f           : no
;;     - FOREIGN      : yes
;;     - FOREIGN+PING : yes, and it must check in right after, because a
;;                      shutdown did not wait
;;     - ABANDONED    : yes, and it must exit right after, because its
;;                      place is done
;;    Only the worker changes #f to FOREIGN or changes a state to #f. Another
;;    pthread makes the other changes with the scheduler lock held.
;; Every foreign call in a future changes the status, so the status has a
;; cache line (up to 128 bytes) of its own, and it uses immediate values
;; and macros to avoid the garbage collector's write barrier.
(define FOREIGN 1)
(define FOREIGN+PING 2)
(define ABANDONED 3)
(define STATUS-VEC-LEN 34)
(define PING-POS 16)
(define FOREIGN-POS 17)
(define-syntax-rule (worker-ping w)
  (unsafe-vector*-ref (worker-status-vec w) PING-POS))
(define-syntax-rule (set-worker-ping! w v)
  (unsafe-vector*-set! (worker-status-vec w) PING-POS v))
(define-syntax-rule (worker-foreign w)
  (unsafe-vector*-ref (worker-status-vec w) FOREIGN-POS))
(define-syntax-rule (set-worker-foreign! w v)
  (unsafe-vector*-set! (worker-status-vec w) FOREIGN-POS v))
(define-syntax-rule (worker-foreign-cas! w old-v new-v)
  (unsafe-vector*-cas! (worker-status-vec w) FOREIGN-POS old-v new-v))

;; A thread that waits for workers is woken up when a worker checks in,
;; but not when a worker starts a foreign call, since that would make
;; every foreign call slower; so, it looks again after this many
;; milliseconds
(define FOREIGN-POLL-INTERVAL 1.0)

(define current-scheduler
  (case-lambda
    [() (place-future-scheduler current-place)]
    [(s) (set-place-future-scheduler! current-place s)]))

(define (future-scheduler f)
  (define p (future*-parallel f))
  (if p
      (parallel-thread-pool-scheduler (parallel*-pool p))
      (current-scheduler)))

(define (make-worker id)
  (worker id
          #f         ; pthread
          (box #f)   ; current-future-box
          #f         ; state
          (make-vector STATUS-VEC-LEN #f)
          #f))       ; exit

;; called in a Racket thread, where uninterruptible mode is enough to
;; be atomic; unlike `atomically`, it does not block a would-be future
;; and it leaves a parallel thread in its Racket thread, so that its
;; caller can finish there
(define (maybe-start-scheduler)
  (start-uninterruptible)
  (unless (current-scheduler)
    (current-scheduler (start-scheduler pthread-count #f)))
  (end-uninterruptible))

;; called in atomic mode in a Racket thread
(define (start-scheduler pthread-count round-robin?)
  (ensure-place-wakeup-handle)
  (define s (scheduler '()
                       #f  ; futures-head
                       #f  ; futures-tail
                       (host:make-mutex)
                       (host:make-condition)
                       (and round-robin? 'round)
                       pthread-count))
  (define workers
    (for/list ([id (in-range 1 (add1 pthread-count))])
      (define w (make-worker id))
      (start-worker w s)
      w))
  (set-scheduler-workers! s workers)
  s)

;; called in atomic mode
(define (kill-future-schedulers)
  (define s (current-scheduler))
  (when s
    (kill-future-scheduler s #:for-parallel? #f)
    (current-scheduler #f))
  (for ([s (in-hash-keys (place-schedulers current-place))])
    (kill-future-scheduler s))
  (set-place-schedulers! current-place (hasheq)))

;; called in atomic mode
(define (kill-future-scheduler s #:for-parallel? [for-parallel? #t])
  (scheduler-sync-for-shutdown s 'exit-request))

;; lock on f is held
(define (future-scheduled? f)
  (or (future*-prev f)
      (future*-next f)
       (and (not (future*-kind f))
            (eq? f (scheduler-futures-head (future-scheduler f))))))

;; in atomic mode; takes a place in the pool for a new parallel thread,
;; or returns #f if the pool is closed
(define (enter-pool! pool)
  (define s (parallel-thread-pool-scheduler pool))
  (host:mutex-acquire (scheduler-mutex s))
  (define capacity (sub1 (parallel-thread-pool-capacity pool)))
  (define ok? (capacity . >= . 0))
  (when ok?
    (set-parallel-thread-pool-capacity! pool capacity)
    (set-parallel-thread-pool-swimmers! pool (add1 (parallel-thread-pool-swimmers pool))))
  (host:mutex-release (scheduler-mutex s))
  ok?)

;; called in any pthread
;; holding the lock for f or a unique reference to f
;; (see "future-lock.rkt" for more on lock discipline)
(define (schedule-future! f
                          #:front? [front? #f])
  (start-uninterruptible)
  (assert (not (future-scheduled? f)))
  (assert (future*-thunk f))
  (assert (not (future*-state f)))
  (assert (not (future-stop? f)))
  (when (future*-parallel f)
    (increment-place-parallel-count! 1))
  (define s (future-scheduler f))
  (host:mutex-acquire (scheduler-mutex s))
  (define old (if front?
                  (scheduler-futures-head s)
                  (scheduler-futures-tail s)))
  (cond
    [(not old)
     (set-scheduler-futures-head! s f)
     (set-scheduler-futures-tail! s f)]
    [front?
     (set-future*-next! f old)
     (set-future*-prev! old f)
     (set-scheduler-futures-head! s f)]
    [else
     (set-future*-prev! f old)
     (set-future*-next! old f)
     (set-scheduler-futures-tail! s f)])
  (host:condition-signal (scheduler-cond s))
  (host:mutex-release (scheduler-mutex s))
  (end-uninterruptible))

;; called with lock on f held, but not the queue lock; with `to-run?`,
;; a worker takes the future to run it, so the place's parallel count
;; doesn't change, and the scheduler's capacity changes in the same step
;; (since other workers change it, too)
(define (try-deschedule-future? f #:to-run? [to-run? #f])
  (define s (future-scheduler f))
  (host:mutex-acquire (scheduler-mutex s))
  (define ok?
    (cond
      [(or (future*-prev f)
           (future*-next f))
       (if (future*-prev f)
           (set-future*-next! (future*-prev f) (future*-next f))
           (set-scheduler-futures-head! s (future*-next f)))
       (if (future*-next f)
           (set-future*-prev! (future*-next f) (future*-prev f))
           (set-scheduler-futures-tail! s (future*-prev f)))
       (set-future*-prev! f #f)
       (set-future*-next! f #f)
       #t]
      [(eq? f (scheduler-futures-head s))
       (set-scheduler-futures-head! s #f)
       (set-scheduler-futures-tail! s #f)
       #t]
      [else
       #f]))
  (when (and ok? to-run?)
    (set-scheduler-capacity! s (- (scheduler-capacity s) 1)))
  (host:mutex-release (scheduler-mutex s))
  (when (and ok? (not to-run?) (future*-parallel f))
    (when (increment-place-parallel-count! -1)
      (wakeup-this-place)))
  ok?)

;; called in any pthread
;; called maybe holding an fsemaphore lock, but nothing else
(define (future-notify-dependents deps done-f)
  (for ([f (in-hash-keys deps)])
    (cond
      [(eq? f 'place) (wakeup-this-place)]
      [else (future-notify-dependent f done-f)])))

;; called in any pthread
;; called maybe holding an fsemaphore lock, but nothing else;
;; `waiting-on` is the future that is done or the `fsemaphore-waiter` that
;; is posted; returns #f without changing the future if it is not (or no
;; longer) waiting on `waiting-on`
(define (future-notify-dependent f waiting-on)
  (lock-acquire (future*-lock f))
  (cond
    [(or (not (eq? (future*-state f) waiting-on))
         (future-stop? f))
     (lock-release (future*-lock f))
     #f]
    [else
     (when (fsemaphore-waiter? waiting-on)
       (set-fsemaphore-waiter-granted?! waiting-on #t))
     (set-future*-state! f #f)
     (unless (future*-kind f)
       (schedule-future! f #:front? #t))
     ;; a Racket thread that is waiting in `touch` can run the future
     ;; now, which matters if all future pthreads are busy
     (define touched? (hash-ref (future*-dependents f) 'place #f))
     (lock-release (future*-lock f))
     (on-transition-to-unfinished)
     (when (or touched? (future*-kind f))
       (wakeup-this-place))
     #t]))

;; called in atomic mode in Racket thread or scheduling thread;
;; close a schduler when its thread pool will never have new work
(define (thread-pool-departure pool delta)
  (define s (parallel-thread-pool-scheduler pool))
  (host:mutex-acquire (scheduler-mutex s))
  (define swimmers (+ (parallel-thread-pool-swimmers pool) delta))
  (set-parallel-thread-pool-swimmers! pool swimmers)
  (define capacity (parallel-thread-pool-capacity pool))
  (host:mutex-release (scheduler-mutex s))
  (when (and (zero? swimmers)
             (zero? capacity))
    (kill-future-scheduler s)
    (set-place-schedulers! current-place (hash-remove (place-schedulers current-place) s))))

;; ----------------------------------------

(define-syntax-rule (keep-trying e)
  (let loop () (unless e (loop))))

(define (start-worker w s)
  (define th
    (host:fork-pthread/exit
     (lambda (exit)
       (current-thread/in-racket #f)
       (current-future 'worker)
       (set-worker-exit! w exit)
       (host:mutex-acquire (scheduler-mutex s))
       (let loop ()
         (cond
           [(eq? (worker-state w) 'exit-request)
            (set-worker-state! w 'exited)
            ;; Wake up before releasing the lock, because the place can be
            ;; gone as soon as the `'exited` state is visible
            (wakeup-this-place)
            (host:mutex-release (scheduler-mutex s))]
           [(scheduler-futures-head s)
            => (lambda (f)
                 (worker-check-in w)
                 ;; set with the scheduler lock held, so that a shutdown of
                 ;; the custodian of `f` either waits for this worker or is
                 ;; noticed by `maybe-run-future-in-worker`
                 (set-box! (worker-current-future-box w) f)
                 ;; give up scheduler lock in the hope of claiming f
                 (host:mutex-release (scheduler-mutex s))
                 (lock-acquire (future*-lock f))
                 (cond
                   [(try-deschedule-future? f #:to-run? #t)
                    ;; run the future
                    (maybe-run-future-in-worker f w s)
                    (set-box! (worker-current-future-box w) #f)
                    ;; look for more work
                    (host:mutex-acquire (scheduler-mutex s))
                    (set-scheduler-capacity! s (+ (scheduler-capacity s) 1))
                    (loop)]
                   [else
                    ;; future was claimed by someone else before
                    ;; we could deschedule it
                    (lock-release (future*-lock f))
                    (set-box! (worker-current-future-box w) #f)
                    (host:mutex-acquire (scheduler-mutex s))
                    (loop)]))]
           [else
            (worker-check-in w)
            ;; wait for work
            (host:condition-wait (scheduler-cond s) (scheduler-mutex s))
            (loop)])))))
  (set-worker-pthread! w th))

;; called with lock on f
(define (maybe-run-future-in-worker f w s)
  ;; Don't start the future if the custodian is shut down,
  ;; because we may have transitioned from 'pending to
  ;; 'running without an intervening check
  (cond
    [(or (custodian-shut-down?/other-pthread* (future*-custodian f))
         (future-stop? f))
     (future-maybe-notify-stop f)
     (set-future*-state! f #f)
     (on-transition-to-unfinished)
     (when (future*-parallel f)
       (when (increment-place-parallel-count! -1)
         (wakeup-this-place)))
     (lock-release (future*-lock f))]
    [else
     (run-future-in-worker f w s)]))

(define (run-future-in-worker f w s)
  (current-future f)
  (set-future*-worker! f w)
  ;; The future allocates in the memory region of its custodian or
  ;; parallel thread (see `make-memory-region-custodian`), and the
  ;; worker in no region
  (define memory-region (future-memory-region f))
  (unless (eqv? memory-region 0)
    (host:set-allocation-region! memory-region))
  ;; If we didn't need to check custodians, could be just
  ;;   (call-with-continuation-prompt
  ;;     (lambda () (run-future f))
  ;;     future-scheduler-prompt-tag
  ;;     void)
  ;; But use an engine so we can periodically check that the future is
  ;; still supposed to run.
  ;; We take advantage of `current-atomic` to disable interruptions,
  ;; both directly here and in the implementation of
  ;; `unsafe-{start, end}-uninterruptible`, so this is an example where
  ;; "atomic" really means "uninterruptible".
  (define e (make-engine (lambda ()
                           ;; includes balancing `(end-uninterruptible)` at start of thunk
                           (run-future f))
                         future-scheduler-prompt-tag
                         void
                         (make-engine-thread-cell-state break-enabled-default-cell
                                                        #t)
                         #t))
  (start-uninterruptible)
  (call-with-engine-completion
   (lambda (done)
     (let loop ([e e])
       (e TICKS
          (lambda ()
            (cond
              [(not-atomic-mode?)
               ;; not on the way out of `finish!` or `future-suspend`
               (when (and (eq? (future*-state f) 'running)
                          (not (future-swapping-out? f)))
                 (check-in-running-future f w s))]
              [else
               ;; Expired in an uninterruptible region: check when the
               ;; region ends, or else a loop whose period divides `TICKS`
               ;; can expire in the region every time and never be stopped
               (add-end-atomic-callback! expire-future-engine)]))
          (lambda (e results leftover-ticks)
            (cond
              [e (loop e)]
              [else
               ;; Done --- completed or suspended (e.g., blocked)
               (flush-end-atomic-callbacks!)
               (when (future*-parallel f)
                 (when (increment-place-parallel-count! -1)
                   (wakeup-this-place)))
               (done (void))]))))))
  (unless (eqv? memory-region 0)
    (host:set-allocation-region! 0))
  (log-future 'end-work (future*-id f))
  (current-future 'worker)
  (current-swapping-out-future #f))

;; A parallel thread's future has no custodian; its thread has the region
(define (future-memory-region f)
  (define c (future*-custodian f))
  (cond
    [c (custodian-memory-region c)]
    [else
     (define p (future*-parallel f))
     (define th (and p (parallel*-thread p)))
     (if (thread? th)
         (thread-memory-region th)
         0)]))

;; in a future pthread, as an end-atomic callback
(define (expire-future-engine)
  (when (future*? (current-future))
    (engine-timeout)))

;; in a future pthread, as the prefix of the engine running `f`
(define (check-in-running-future f w s)
  ;; Check in for termination request
  (define-values (exit? shut-down?)
    (cond
      [(worker-ping w)
       (host:mutex-acquire (scheduler-mutex s))
       (define exit? (eq? (worker-state w) 'exit-request))
       (define shut-down? (custodian-shut-down?/other-pthread* (future*-custodian f)))
       (worker-check-in w)
       (host:mutex-release (scheduler-mutex s))
       (values exit? shut-down?)]
      [else (values #f #f)]))
  (when (or exit?
            shut-down?
            (future-stop? f))
    (lock-acquire (future*-lock f))
    (future-maybe-notify-stop f)
    (set-future*-state! f #f)
    (on-transition-to-unfinished)
    (future-suspend))
  (when (scheduler-round-robin s)
    (check-for-break)
    (host:mutex-acquire (scheduler-mutex s))
    (define others? (and (scheduler-futures-head s)
                         (zero? (scheduler-capacity s))))
    (host:mutex-release (scheduler-mutex s))
    (when others?
      (lock-acquire (future*-lock f))
      (future-maybe-notify-stop f)
      (define stop? (future-stop? f))
      (set-future*-state! f #f)
      (future-suspend
       #:reschedule? (not stop?)
       #:reschedule (lambda ()
                      (set-engine-thread-cell-state! #f)
                      (unsafe-abort-current-continuation/no-wind future-scheduler-prompt-tag (void))))
      (void))))

;; in atomic mode
(define (scheduler-sync-for-shutdown s request #:wait? [wait? #t])
  ;; Make sure all futures that are running in a future pthread
  ;; have had a chance to notice a custodian shutdown or a
  ;; future-scheduler shutdown. For a future-scheduler shutdown,
  ;; wait until every worker has exited, because the place's
  ;; resources (such as its wakeup handle) may be released next.
  ;; Don't wait for a foreign call (including a call of a digest or
  ;; cryptography primitive), because the call may take arbitrarily
  ;; long, and it may even need something from the current thread, such
  ;; as the result of an asynchronous callback. A worker in a foreign
  ;; call isn't running Racket code or using the place's resources, and
  ;; it checks in or exits before it does so again, except that a call
  ;; in uninterruptible mode is followed by the rest of that mode. The
  ;; same applies to a worker that waits for an uninterruptible lock,
  ;; since the current thread may hold the lock.
  (host:mutex-acquire (scheduler-mutex s))
  (for ([w (in-list (scheduler-workers s))])
    (unless (eq? (worker-state w) 'exited)
      ;; a callback in the loop below can shut down a custodian while
      ;; the workers are asked to exit; don't lose the exit request
      (unless (eq? (worker-state w) 'exit-request)
        (set-worker-state! w request))
      (set-worker-ping! w #t)))
  ;; Wake up idle threads so they check in:
  (host:condition-broadcast (scheduler-cond s))
  (host:mutex-release (scheduler-mutex s))
  (when wait?
    (wait-for-workers s request)))

;; in atomic mode
;; When a worker sets `state`, it must broadcast
;; a wakeup for this loop's benefit
(define (wait-for-workers s request)
  (let loop ()
    (host:mutex-acquire (scheduler-mutex s))
    (define done? (for/and ([w (in-list (scheduler-workers s))])
                    (cond
                      [(eq? (worker-state w) 'exited) #t]
                      [(eq? request 'cust-request)
                       (or (eq? (worker-state w) 'cust)
                           (not (worker-in-shut-down-custodian? w))
                           (tell-worker-in-foreign! w FOREIGN+PING))]
                      [else (tell-worker-in-foreign! w ABANDONED)])))
    ;; anything that a worker did with the place's resources is complete
    (memory-order-acquire)
    (host:mutex-release (scheduler-mutex s))
    (unless done?
      (drain-async-callbacks)
      ;; relying on the fact that an asychornous callback post
      ;; will also wake up the place
      (sleep-this-place (+ (current-inexact-monotonic-milliseconds)
                           FOREIGN-POLL-INTERVAL))
      (loop))))

;; scheduler lock is held; when a worker leaves a future, it checks in
;; before it looks for more work, so a change is not missed
(define (worker-in-shut-down-custodian? w)
  (define f (unbox (worker-current-future-box w)))
  (and f
       (custodian-shut-down?/other-pthread* (future*-custodian f))))

;; in atomic mode
;; Nothing needs to wait when the process is about to exit; the futures
;; are only asked to stop, so that they cannot delay the exit
(define (futures-sync-for-shutdown process-exit?)
  (when (current-scheduler)
    (scheduler-sync-for-shutdown (current-scheduler) 'cust-request
                                 #:wait? (not process-exit?))))

;; scheduler lock is held; returns #f if the worker is not in a foreign
;; call, and otherwise makes `future-end-foreign` notice `new-state`
(define (tell-worker-in-foreign! w new-state)
  (define state (worker-foreign w))
  (cond
    [(not state) #f]
    [(or (eqv? state new-state) (eqv? state ABANDONED)) #t]
    [(worker-foreign-cas! w state new-state) #t]
    [else (tell-worker-in-foreign! w new-state)])) ; changed or spurious failure

;; Called around a foreign call or a similar wait, during which the
;; current pthread runs no Racket code; `future-start-foreign` returns
;; #f or a value to pass to `future-end-foreign`; nothing in between can
;; suspend the future or raise an exception, except for a failure that is
;; followed by `future-end-foreign-after-reset`. The call may be in
;; uninterruptible mode already. A shutdown doesn't wait for the call in
;; that case, either, and the future checks in at the end of the mode.
;; There is no status for a parallel thread, because no shutdown would
;; use it: shutting down the thread's custodian kills the thread, and
;; `future-external-stop` waits until its future has stopped, so the
;; workers of its pool are idle by the time that they are asked to exit.
(define (future-start-foreign)
  (define f (current-future))
  (cond
    [(and (future*? f) (not (future*-parallel f)) (in-future-thread?))
     (define w (future*-worker f))
     (start-uninterruptible)
     ;; anything that the worker did with the place's resources must be
     ;; complete when another pthread sees the new state
     (memory-order-release)
     (set-worker-foreign! w FOREIGN)
     w]
    [else #f]))

(define (future-end-foreign w)
  (unless (worker-foreign-cas! w FOREIGN #f)
    (future-end-foreign/slow w void))
  (end-uninterruptible))

;; Called before raising an exception when a failure such as an invalid
;; memory reference may have skipped `future-end-foreign`
(define (future-end-foreign-after-reset)
  (define f (current-future))
  (when (and (future*? f) (not (future*-parallel f)) (in-future-thread?))
    (define w (future*-worker f))
    ;; no Racket code runs in the pthread during a foreign call, so
    ;; the call must have failed if there's still a mark for it
    (when (worker-foreign w)
      (future-end-foreign w))))

;; `before-exit` is called if the worker must exit
(define (future-end-foreign/slow w before-exit)
  (cond
    [(worker-foreign-cas! w FOREIGN #f) (void)]
    [(worker-foreign-cas! w FOREIGN+PING #f)
     ;; check in before continuing
     (add-end-atomic-callback! expire-future-engine)]
    [(eqv? ABANDONED (worker-foreign w))
     (before-exit)
     (host:set-allocation-region! 0)
     ((worker-exit w))]
    [else (future-end-foreign/slow w before-exit)])) ; spurious failure

;; in uninterruptible mode; acquires a mutex that the program can hold
;; while it shuts down a custodian, so the shutdown must not wait for a
;; future that waits for the mutex
(define (mutex-acquire/shutdown-continues m)
  (unless (host:mutex-acquire m #f)
    (define w (future-start-foreign))
    (host:mutex-acquire m)
    (when w
      (unless (worker-foreign-cas! w FOREIGN #f)
        (future-end-foreign/slow w (lambda () (host:mutex-release m))))
      (end-uninterruptible))))

;; called by the worker, and scheduler lock is held
(define (worker-check-in w)
  (set-worker-ping! w #f)
  (when (eq? (worker-state w) 'cust-request)
    (set-worker-state! w 'cust)
    (wakeup-this-place)))

;; in atomic mode
;; While we're trying to finish up futures, some of them
;; may be blocked waiting for async callbacks. No new ones
;; will get posted since we've set the ping flag, so we
;; only have to drain once.
(define (drain-async-callbacks)
  (define callbacks (host:poll-async-callbacks))
  (for ([callback (in-list callbacks)])
    (if (box? callback)
        ((unbox callback))
        (callback))))

;; ----------------------------------------

;; called in a GCing pthread with all other pthreads stopped: maps a
;; custodian to the pthreads running its futures and to its futures that
;; wait in the scheduler's queue (whose continuations the queue would
;; otherwise reach first, for the place's root custodian)
(define (scheduler-add-thread-custodian-mapping! s ht)
  (define (future-custodian f)
    (or (future*-custodian f)
        (let ([p (future*-parallel f)])
          (and p
               (let ([th (parallel*-thread p)])
                 (and (thread? th)
                      (thread-representative-custodian th)))))))
  (define (add! c v)
    (hash-set! ht c (cons v (hash-ref ht c null))))
  (when s
    (for ([w (in-list (scheduler-workers s))])
      (define f (unbox (worker-current-future-box w)))
      (when f
        (define c (future-custodian f))
        (when c
          (add! c (worker-pthread w)))))
    (let loop ([f (scheduler-futures-head s)])
      (when f
        (define c (future-custodian f))
        (when c
          (add! c f))
        (loop (future*-next f))))))

;; ----------------------------------------

(define (reset-future-logs-for-tracing!)
  (atomically
   (flush-future-log)))

(define (mark-future-trace-end!)
  (log-future 'stop-trace #f))

;; ----------------------------------------

;; When a future changes from a state where the main thread may be
;; waiting for it, then make sure there's a wakeup signal
(define (on-transition-to-unfinished)
  (define me-f (current-future))
  (when (and me-f (in-future-thread?))
    (wakeup-this-place)))

(define wakeup-this-place (lambda () (void)))
(define sleep-this-place (lambda (timeout-at) (void)))
(define ensure-place-wakeup-handle (lambda () (void)))

(define (set-place-future-procs! wakeup sleep* ensure)
  (set! wakeup-this-place wakeup)
  (set! sleep-this-place sleep*)
  (set! ensure-place-wakeup-handle ensure))

;; tell "atomic.rkt" layer how to block:
(void (set-future-block! future-block future-unblock))

;; tell "custodian.rkt" how to sync and map pthreads to custodians:
(void (set-custodian-future-callbacks! futures-sync-for-shutdown
                                       scheduler-add-thread-custodian-mapping!))

;; tell "thread.rkt" layer how to maybe extract a thread from `(current-future)`:
(void (set-future->thread! (lambda (f)
                             (define p (future*-parallel f))
                             (and p (parallel*-thread p)))
                           future-swapping-out?))

(void (set-future-can-take-lock?! future*-parallel))
