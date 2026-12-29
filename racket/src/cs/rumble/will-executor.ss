
;; Implements a variant of will executors with polling and a callback
;; for when a will becomes ready

;; A will queue pairs a guardian with its will stacks. Guardian
;; callbacks are called fifo, but will executors are called lifo. The
;; `stacks` table maps a finalized value to a list of finalizers,
;; where each finalizer is an ephemeron pairing a will executor with a
;; will function (so that the function is not retained if the will
;; executor is dropped).
;;
;; Only a collection adds values to a guardian, so `polled` records
;; the `gc-epoch` (see "memory.ss") of the last poll that emptied the
;; guardian; until the next collection, a poll would find nothing and
;; is skipped without taking the global lock.
(define-record-type will-queue
  (fields guardian stacks (mutable polled))
  (sealed #t))

(define-thread-local the-will-queue (make-will-queue (make-guardian) (make-weak-eq-hashtable) -1))
(define-thread-local the-late-will-queue (make-will-queue (make-guardian #t) (make-weak-eq-hashtable) -1))

(define-thread-local late-will-executors-with-pending (make-eq-hashtable))

(define-record-type (will-executor create-will-executor will-executor?)
  (fields queue (mutable ready) notify keep?)
  (sealed #t))

(define (make-will-executor notify)
  (create-will-executor the-will-queue '() notify #f))

;; A "late" will executor corresponds to an ordered guardian. It
;; doesn't need to make any guarantees about order for multiple
;; registrations, so use a fresh guardian each time.
;; A late executor is treated a little specially in `will-register`.
(define make-late-will-executor
  (case-lambda
   [(notify) (make-late-will-executor notify #t)]
   [(notify keep?)
    (create-will-executor the-late-will-queue '() notify keep?)]))

(define/who (will-register executor v proc)
  (check who will-executor? executor)
  (check who (procedure-arity-includes/c 1) proc)
  (with-global-lock
   (let* ([q (will-executor-queue executor)]
          [l (hashtable-ref (will-queue-stacks q) v '())]
          ;; By using an ephemeron pair, if the executor becomes
          ;; unreachable, then we can drop the finalizer procedure. That
          ;; pattern prevents unbreakable cycles by an untrusted process
          ;; that has no access to a will executor that outlives the
          ;; process. But late will executors persist as long as
          ;; a will is registered.
          [e+proc (if (will-executor-keep? executor)
                      (cons executor proc)
                      (ephemeron-cons executor proc))])
     (hashtable-set! (will-queue-stacks q) v (cons e+proc l))
     (when (null? l)
       ((will-queue-guardian q) v))))
  (void))

;; Returns #f or a pair: procedure and value
(define/who (will-try-execute executor)
  (check who will-executor? executor)
  (cond
    [(and (fx= (will-queue-polled (will-executor-queue executor)) gc-epoch)
          (null? (will-executor-ready executor)))
     ;; Read without the lock: a poll that is filling `ready` sets
     ;; `polled` only after it is done, and missing a will that
     ;; another thread is adding now is the same as polling earlier
     #f]
    [else
     (with-global-lock
      (poll-will-queue (will-executor-queue executor))
      (let ([l (will-executor-ready executor)])
        (cond
          [(pair? l)
           (will-executor-ready-set! executor (cdr l))
           (when (and (will-executor-keep? executor)
                      (null? (cdr l)))
             (hashtable-delete! late-will-executors-with-pending executor))
           (car l)]
          [else
           #f])))]))

;; Call with interrupts disabled or from the thread scheduler
(define (poll-will-queue q)
  ;; Poll the guardian (which is shared among will executors)
  ;; for ready values, and add any ready value to the receiving will
  ;; executor
  (unless (fx= (will-queue-polled q) gc-epoch)
    (with-global-lock
     ;; No collection can happen while the global lock is held, so
     ;; the guardian is empty for `epoch` after the loop
     (let ([guardian (will-queue-guardian q)]
           [will-stacks (will-queue-stacks q)]
           [epoch gc-epoch])
       (let loop ()
         (let ([v (guardian)])
           (when v
             (let we-loop ([l (hashtable-ref will-stacks v '())])
               (cond
                 [(pair? l)
                  (let* ([e+proc (car l)]
                         [e (car e+proc)]
                         [proc (cdr e+proc)]
                         [l (cdr l)])
                    (cond
                      [(eq? #!bwp e)
                       ;; The will executor became inaccesible, so continue looking
                       (we-loop l)]
                      [else
                       (cond
                         [(null? l)
                          (hashtable-delete! will-stacks v)]
                         [else
                          ;; Re-finalize for the next will registration
                          (hashtable-set! will-stacks v l)
                          (guardian v)])
                       ((will-executor-notify e))
                       (will-executor-ready-set! e (cons (cons proc v) (will-executor-ready e)))
                       (when (will-executor-keep? e)
                         ;; Ensure that a late will executor stays live
                         ;; in this place as long as there are wills to execute
                         (hashtable-set! late-will-executors-with-pending e #t))]))]
                 [else
                  (hashtable-delete! will-stacks v)]))
             (loop))))
       (will-queue-polled-set! q epoch)))))

(define (poll-will-executors)
  (poll-will-queue the-will-queue)
  (poll-will-queue the-late-will-queue))
