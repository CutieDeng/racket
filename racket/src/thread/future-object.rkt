#lang racket/base
(require "host.rkt"
         "parameter.rkt")

(provide (struct-out future*)
         (struct-out parallel-thread-pool)

         (struct-out parallel*)
         (struct-out fsemaphore-waiter)
         future-stop?

         currently-running-future-key
         currently-running-future)

;; ----------------------------------------

;; See "future-lock.rkt" for information on locking rules
(struct future* (id
                 lock
                 custodian          ; don't run in future pthread if custodian is shut down
                 [parallel #:mutable] ; #f for a normal future, a `parallel` record for a future implementing a parallel thread
                 [kind #:mutable]   ; #f, 'would-be, or 'was
                 [thunk #:mutable]  ; thunk or continuation
                 [prev #:mutable]   ; queue previous
                 [next #:mutable]   ; queue next
                 [results #:mutable] ; may have (cons <mutex> <condition>) to go with a stop request
                 [state #:mutable]  ; #f (could run), 'running, 'blocked, 'done, 'aborted, or a future or `fsemaphore-waiter` waiting on
                 [dependents #:mutable] ; futures that are blocked on this one
                 [suspend-pthread-id #:mutable] ; for delayed logging
                 [suspend-timestamp #:mutable] ; got delayed logging
                 [worker #:mutable]) ; most recent worker to run the future; only that worker uses it
  #:authentic
  #:reflection-name 'future)

(struct parallel-thread-pool (scheduler
                              [capacity #:mutable]
                              [swimmers #:mutable]
                              [custodian-reference #:mutable])
  #:authentic
  #:reflection-name 'parallel-thread-pool)

;; A future that implements a parallel thread is run alternately by a
;; future pthread and by the Racket thread that represents the parallel
;; thread. The combination of `state`, `thunk`, and `stop?` tells which
;; one is next, and these rules make sure that the future is never
;; forgotten:
;;
;;  * State #f with a thunk means that a future pthread runs the thunk
;;    next. The future is in its pool's queue if and only if `stop?` is
;;    #f. State #f without a thunk means that the Racket thread has
;;    taken the thunk and is running.
;;
;;  * When `stop?` is set, then nothing puts the future in the queue or
;;    changes its state, except that a future pthread that is running
;;    the future brings it to a different state. In particular, a
;;    notification doesn't apply to a stopped future.
;;
;;  * Only `future-external-stop` sets `stop?`, and it returns after the
;;    future is out of the queue, not running, and not waiting for an
;;    fsemaphore; in place of waiting, it has state #f and will wait
;;    again when it runs.
;;
;;  * Only `future-external-resume` clears `stop?`, and it restores the
;;    first rule by adding the future to the queue if needed. A future
;;    starts out stopped, so it's also started that way.
(struct parallel* (pool               ; futures scheduler that manages the future, #f implies `(current-scheduler)`
                   thread             ; a Racket thread or #f
                   [stop? #:mutable]
                   cells))            ; thread cells

;; State of a future that waits for an fsemaphore, a new one for each
;; wait. A post applies only if the waiter is still the future's state,
;; so a post cannot be given to a future that has stopped waiting.
(struct fsemaphore-waiter (future
                           [granted? #:mutable] ; changed with the future's lock held
                           remove!) ; given the waiter, takes it out of the queue; called without the future's lock
  #:authentic)

(define (future-stop? f)
  (define p (future*-parallel f))
  (and p (parallel*-stop? p)))

;; ----------------------------------------

(define currently-running-future-key (gensym 'future))

(define (currently-running-future)
  (define f (current-future))
  (cond
    [(and f (not (future*-parallel f))) f]
    [else
     ;; a parallel thread's own future is not reported, but it may be
     ;; running a future that it touched
     (continuation-mark-set-first
      #f
      currently-running-future-key
      #f
      (unsafe-root-continuation-prompt-tag))]))
