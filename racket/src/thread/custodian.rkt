#lang racket/base
(require "custodian-object.rkt"
         "memory-region.rkt"
         "memory-region-util.rkt"
         "place-object.rkt"
         "place-local.rkt"
         "check.rkt"
         "internal-error.rkt"
         "atomic.rkt"
         "host.rkt"
         "evt.rkt"
         "semaphore.rkt"
         "parameter.rkt"
         "sink.rkt"
         "exit.rkt"
         "error.rkt")

(provide current-custodian
         make-custodian
         make-memory-region-custodian
         custodian?
         custodian-shutdown-all
         custodian-managed-list
         make-custodian-box
         custodian-box?
         custodian-box-value
         custodian-memory-accounting-available?
         custodian-require-memory
         custodian-limit-memory
         custodian-set-memory-limit!
         custodian-memory-limits
         custodian-account-root!
         custodian-shut-down?
         custodian-shutdown-reason
         custodian-suspend-all
         custodian-resume-all
         custodian-suspended?
         custodian-limit-evt
         custodian-paused-in-chain?
         any-custodian-paused?
         defer-pause-update!
         set-custodian-pause-callback!

         custodian-subordinate?
         custodian-manages-reference?
         custodian-reference->custodian
         unsafe-make-custodian-at-root
         unsafe-custodian-register
         unsafe-custodian-unregister
         custodian-register-thread
         custodian-register-place
         custodian-register-pool
         custodian-register-also
         custodian-shutdown-root-at-exit
         raise-custodian-is-shut-down
         unsafe-add-post-custodian-shutdown
         check-queued-custodian-shutdown
         set-place-custodian-procs!
         set-post-shutdown-action!
         custodian-check-immediate-limit
         set-thread-engine-for-roots!)

(module+ scheduling
  (provide do-custodian-shutdown-all
           set-root-custodian!
           create-custodian
           poll-custodian-will-executor))

(module+ for-future
  (provide set-custodian-future-callbacks!
           current-custodian
           custodian-will-executor
           unsafe-custodian-unregister
           custodian-register-pool
           raise-custodian-is-shut-down))

;; For `(struct custodian ...)`, see "custodian-object.rkt"

(struct custodian-box ([v #:mutable] sema)
  #:property prop:evt (lambda (cb)
                        (wrap-evt (custodian-box-sema cb) (lambda (v) cb))))

(struct willed-callback (proc will late?)
  #:property prop:procedure (struct-field-index proc)
  #:authentic)

(struct at-exit-callback willed-callback ()
  #:authentic)

(struct late-callback (proc)
  #:property prop:procedure (struct-field-index proc)
  #:authentic)

;; Reporting registration in a custodian through this indirection
;; enables GCing custodians that aren't directly referenced, merging
;; the managed objects into the parent. To support multiple moves,
;; `weak-c` can be another reference.
(struct custodian-reference ([weak-c #:mutable])
  #:authentic)

(define-place-local custodian-will-executor (host:make-late-will-executor void #f))

(define/who current-custodian
  (make-parameter root-custodian
                  (lambda (v)
                    (check who custodian? v)
                    v)
                  'current-custodian))

;; To initialize a new place:
(define (set-root-custodian! c)
  (set! root-custodian c)
  (current-custodian c)
  (set! custodian-will-executor (host:make-late-will-executor void #f))
  (set! paused-custodians (make-hasheq))
  (init-custodian-lock!))

(define/who (make-custodian [parent (current-custodian)])
  (check who custodian? parent)
  (do-make-custodian who parent (custodian-memory-region parent) #f))

;; A custodian with its own memory region (see "region-gc.design.md"
;; at the top of the Racket tree): memory that threads allocate while
;; managed by the custodian or its subordinates (other than those with
;; their own region) is counted in the region, and collections keep it
;; there
(define/who (make-memory-region-custodian [parent (current-custodian)])
  (check who custodian? parent)
  ;; the region is a subregion of the parent's, so that it counts
  ;; toward the parent's region and limits
  (do-make-custodian who parent (host:make-memory-region (custodian-memory-region parent)) #t))

(define (do-make-custodian who parent memory-region own-memory-region?)
  (define c (create-custodian parent memory-region own-memory-region?))
  (set-custodian-place! c (custodian-place parent))
  (define cref (do-custodian-register parent c
                                      ;; Retain children procs as long as proc for `c`
                                      (let ([children (custodian-children c)])
                                        (lambda (c)
                                          (reference-sink children)
                                          (do-custodian-shutdown-all c #f 'parent)))
                                      #:weak? #t
                                      #:gc-root? #t))
  (set-custodian-parent-reference! c cref)
  (unless cref (raise-custodian-is-shut-down who parent))
  (host:will-register custodian-will-executor c merge-custodian-into-parent)
  c)

(define (unsafe-make-custodian-at-root)
  (make-custodian root-custodian))

;; The given `callback` will be run in atomic mode.
;; Unless `weak?` is true, the given `obj` is registered with an ordered
;; finalizer; in that case, if `obj` is exposed to safe code, it can
;; have its own finalizers, but weak boxes or hashtable references will
;; not be cleared until the value is explicitly shut down.
;; The `callback-wrapped?` mode is needed to preserve any existing order
;; of finalizer callbacks when a custodian is merged into another.
(define (do-custodian-register cust obj callback
                               #:callback-wrapped? [callback-wrapped? #f]
                               #:at-exit? [at-exit? #f] ; not used if `callback-wrapped?`
                               #:weak? [weak? #f]       ; not used if `callback-wrapped?`
                               #:late? [late? #f]       ; not used if `callback-wrapped?`
                               #:gc-root? [gc-root? #f])
  (lock-custodians)
  (define cref
    (cond
      [(custodian-shut-down? cust) #f]
      [else
       (define we (and (not callback-wrapped?)
                       (not weak?)
                       (if late?
                           ;; caller is responsible for ensuring that a late
                           ;; executor makes sense for `obj` --- especially
                           ;; that it doesn't refer back to itself
                           (host:make-late-will-executor void #f)
                           (host:make-will-executor void))))
       (hash-set! (custodian-children cust)
                  obj
                  (cond
                    [callback-wrapped? callback]
                    [weak? (if late? (late-callback callback) callback)]
                    [at-exit? (at-exit-callback callback we late?)]
                    [else (willed-callback callback we late?)]))
       (when we
         ;; Registering with a will executor that we retain but never
         ;; poll has the effect of turning a semi-weak reference
         ;; (allows other finalizers, but doesn't clear weak boxes)
         ;; into a strong one when there are no other references;
         ;; we're assuming that no wills were previously registered
         ;; so that this one is last on the stack of wills:
         (host:will-register we obj void))
       (when gc-root?
         (host:disable-interrupts)
         (unless (custodian-gc-roots cust)
           (set-custodian-gc-roots! cust (host:unsafe-make-weak-hasheq)))
         (hash-set! (custodian-gc-roots cust) obj #t)
         (check-limit-custodian cust)
         (host:enable-interrupts))
       (or (custodian-self-reference cust)
           (let ([cref (custodian-reference (make-weak-box cust))])
             (set-custodian-self-reference! cust cref)
             cref))]))
  (unlock-custodians)
  cref)

(define (unsafe-custodian-register cust obj callback at-exit? weak? [late? #f])
  (do-custodian-register cust obj callback #:at-exit? at-exit? #:weak? weak? #:late? late?))

(define (custodian-register-thread cust obj callback)
  (do-custodian-register cust obj callback #:weak? #t #:gc-root? #t))

(define (custodian-register-place cust obj callback)
  (do-custodian-register cust obj callback #:weak? #t #:gc-root? #t))

(define (custodian-register-pool cust obj callback)
  (do-custodian-register cust obj callback))

(define (custodian-register-also cref obj callback at-exit? weak?)
  (assert-custodians-locked)
  (define c (custodian-reference->custodian cref))
  (unless (hash-ref (custodian-children c) obj #f)
    (unsafe-custodian-register c obj callback at-exit? weak?)))

(define (unsafe-custodian-unregister obj cref)
  (when cref
    (lock-custodians)
    (define c (custodian-reference->custodian cref))
    (when c
      (unless (custodian-shut-down? c)
        (hash-remove! (custodian-children c) obj))
      (host:disable-interrupts)
      (define gc-roots (custodian-gc-roots c))
      (when gc-roots
        (hash-remove! gc-roots obj)
        (check-limit-custodian c))
      (host:enable-interrupts))
    (unlock-custodians)))

;; Called by scheduler (so atomic) when `c` is unreachable
(define (merge-custodian-into-parent c)
  (lock-custodians)
  (unless (custodian-shut-down? c)
    (define p-cref (custodian-parent-reference c))
    (define parent (custodian-reference->custodian p-cref))
    (define gc-roots (custodian-gc-roots c))
    (unsafe-custodian-unregister c p-cref)
    (for ([(child callback) (in-hash (custodian-children c) #f)])
      (when child
        (define gc-root? (and gc-roots (hash-ref gc-roots child #f) #t))
        (do-custodian-register parent child callback
                               #:gc-root? gc-root?
                               #:callback-wrapped? #t)))
    (release-limit-triggers! c #t)
    (when gc-roots
      ;; Move roots registered with `custodian-account-root!`
      (for ([(v kind) (in-hash gc-roots #f)])
        (when (eq? kind 'account)
          (add-account-root! parent v))))
    (define self-ref (custodian-self-reference c))
    (when self-ref
      (set-custodian-reference-weak-c! self-ref (custodian-self-reference parent)))
    (hash-clear! (custodian-children c))
    (set-custodian-post-shutdown! parent
                                  (append (custodian-post-shutdown c)
                                          (custodian-post-shutdown parent)))
    (set-custodian-post-shutdown! c null)
    (when gc-roots (hash-clear! gc-roots))
    (check-limit-custodian parent))
  (unlock-custodians))
  
;; Called in scheduler thread:
(define (poll-custodian-will-executor)
  (cond
    [(host:will-try-execute custodian-will-executor)
     => (lambda (p)
          ((car p) (cdr p))
          (poll-custodian-will-executor))]))

;; Hook for thread scheduling:
(define post-shutdown-action void)
(define (set-post-shutdown-action! proc)
  (set! post-shutdown-action proc))

(define/who (custodian-shutdown-all c)
  (check who custodian? c)
  (atomically/no-barrier-exit
   (do-custodian-shutdown-all c))
  ;; Set in "thread.rkt" to check whether the current thread
  ;; should be swapped out
  (post-shutdown-action))

;; Does not leave atomic mode, because the process is about to exit; if
;; another thread could run, it would find that everything is shut down,
;; and it might even exit with a different status
(define (custodian-shutdown-root-at-exit)
  (start-atomic)
  (do-custodian-shutdown-all root-custodian #t 'parent))

;; A memory limit that has triggered, waiting for the scheduler to
;; act on it: `limit` belongs to `limit-cust`, `stop` is the custodian
;; to shut down or suspend, and `used` is `limit-cust`'s memory use
(struct limit-trigger (limit-cust limit stop used [sent-wakeup? #:mutable])
  #:authentic)

;; Triggers across all places that have not been acted on. Hold the
;; memory-limit lock and also disable interrupts (or OK as a GC
;; callback) while modifying this list:
(define queued-triggers null)

;; In atomic mode with gc interrupts off, via GC callback, so
;; in an arbitrary host thread but with other threads
;; suspended:
(define (queue-limit-trigger! c limit used)
  (set! queued-triggers (cons (limit-trigger c limit (or (memory-limit-stop limit) c) used #f)
                              queued-triggers))
  ;; We can't send a signal to wake up an arbitrary place, because
  ;; the lock on the place is not always taken with interrupts
  ;; disabled. But we don't need a lock to send a wakeup to the
  ;; initial place, because it's wakeup handle never goeas away.
  ;; When the initial place scans for queued triggers, it sends
  ;; wakes up to other places as needed.
  (place-wakeup-initial))

;; Called in atomic mode by the scheduler
(define (check-queued-custodian-shutdown)
  (when gc-on-check-queue?
    (set! gc-on-check-queue? #f)
    (collect-garbage))
  (cond
    [(null? queued-triggers) #f]
    [else
     (host:disable-interrupts)
     (host:mutex-acquire memory-limit-lock)
     (define queued queued-triggers)
     (set! queued-triggers
           ;; Keep only triggers for custodians owned by other places, and
           ;; not when the place has ended, since it will never act on
           ;; the trigger (which would keep the place reachable)
           (for/list ([tr (in-list queued)]
                      #:unless (custodian-this-place? (limit-trigger-stop tr))
                      #:unless (place-result (custodian-place (limit-trigger-stop tr))))
             (unless (limit-trigger-sent-wakeup? tr)
               ;; Make sure custodian's place is polling for triggers:
               (set-limit-trigger-sent-wakeup?! tr #t)
               (place-wakeup (custodian-place (limit-trigger-stop tr))))
             tr))
     (host:mutex-release memory-limit-lock)
     (host:enable-interrupts)
     (define shut-down-any? #f)
     (for ([tr (in-list (reverse queued))]
           #:when (and (custodian-this-place? (limit-trigger-stop tr))
                       (limit-trigger-current? tr)))
       (case (memory-limit-action (limit-trigger-limit tr))
         [(suspend)
          (do-custodian-suspend-all (limit-trigger-stop tr))]
         [else
          (do-custodian-shutdown-all (limit-trigger-stop tr) #f 'memory)
          (set! shut-down-any? #t)])
       ;; after the action, so that a thread that sees the event
       ;; knows that the custodian is already suspended or shut down
       (record-limit-trigger! tr))
     (when shut-down-any?
       ;; A shutdown in response to a memory limit merits another
       ;; major GC to clean up and reset the expected heap size.
       ;; Otherwise, if another limit is put in place, it will be
       ;; checked (on a major GC) even later, which will set the
       ;; major-GC trigger even higher, and so on. Since the
       ;; scheduler is likely working in the context of a thread
       ;; that was shut down by the custodian, defer the GC to
       ;; the scheduler's next time around.
       (set! gc-on-check-queue? #t))
     #t]))

;; In atomic mode: whether acting on a queued trigger is still wanted.
;; A limit that was replaced or removed after it triggered (for
;; example, raised by a host that saw use approach it) no longer
;; applies, and a stop custodian that was shut down in the meantime
;; needs no action and was not stopped by the limit. A limit whose own
;; custodian was shut down (which clears its limits) still stops its
;; stop custodian, as before the shutdown
(define (limit-trigger-current? tr)
  (lock-custodians)
  (define limit-cust (limit-trigger-limit-cust tr))
  (define current?
    (and (or (custodian-shut-down? limit-cust)
             (memq (limit-trigger-limit tr) (custodian-limits limit-cust)))
         (not (custodian-shut-down? (limit-trigger-stop tr)))
         #t))
  (unlock-custodians)
  current?)

;; Pending GC due to memory-limit custodian shutdown?
(define-place-local gc-on-check-queue? #f)

(define place-ensure-wakeup! (lambda () #f)) ; call before enabling shutdowns
(define place-wakeup-initial void)
(define place-wakeup void)
(define (set-place-custodian-procs! ensure-wakeup! wakeup-initial wakeup)
  (set! place-ensure-wakeup! ensure-wakeup!)
  (set! place-wakeup-initial wakeup-initial)
  (set! place-wakeup wakeup))

(define (custodian-this-place? c)
  (eq? (custodian-place c) current-place))

;; Values whose pause state changes as a shutdown removes a custodian
;; from them are updated after the shutdown is complete
(define-place-local deferred-pause-updates null)
(define-place-local shutdown-depth 0)

;; In atomic mode
(define (defer-pause-update! v)
  (if (zero? shutdown-depth)
      (custodian-pause-callback v)
      (set! deferred-pause-updates (cons v deferred-pause-updates))))

;; In atomic mode (as promised with `custodian-shut-down?`), and not
;; with the custodian lock held.
;; Callbacks take other locks, such as port locks and the rktio lock,
;; and a parallel thread can hold one of those while it waits for the
;; custodian lock. So, the lock is held only to mark the custodian as
;; shut down and to finish the shutdown, not while calling callbacks.
;; Once the custodian is marked, nothing is added to or removed from
;; `custodian-children` until the shutdown finishes. A parallel thread
;; can release a child explicitly before or while its callback is
;; called, so a callback must check for that using the child's own lock.
;; The `reason` is reported by `custodian-shutdown-reason`: 'explicit,
;; 'memory (a memory limit), or 'parent (the custodian is shut down
;; because a managing custodian is shut down, including at exit)
(define (do-custodian-shutdown-all c [only-at-exit? #f] [reason 'explicit])
  (set! shutdown-depth (add1 shutdown-depth))
  ;; make sure that `in-atomic-mode?` is true for callbacks, even when
  ;; the scheduler shuts down a custodian
  (start-uninterruptible)
  (lock-custodians)
  (define already? (custodian-shut-down? c))
  (unless already?
    (set-custodian-reason! c reason)
    (set-custodian-shut-down! c))
  (unlock-custodians)
  (unless already?
    (when (custodian-sync-futures? c)
      (futures-sync-for-custodian-shutdown only-at-exit?))
    (for ([(child callback) (in-hash (custodian-children c) #f)])
      (when child
        (cond
          [(and only-at-exit?
                (custodian? child))
           ;; propagate `only-at-exit?`
           (do-custodian-shutdown-all child #t 'parent)]
          [(or (not only-at-exit?)
               (at-exit-callback? callback))
           (if (procedure-arity-includes? callback 2)
               (callback child c)
               (callback child))])))
    (lock-custodians)
    (hash-clear! (custodian-children c))
    (when (custodian-gc-roots c)
      (hash-clear! (custodian-gc-roots c)))
    (define post-shutdown (custodian-post-shutdown c))
    (set-custodian-post-shutdown! c null)
    (unlock-custodians)
    (for ([proc (in-list post-shutdown)])
      (proc))
    (lock-custodians)
    (let ([sema (custodian-shutdown-sema c)])
      (when sema
        (semaphore-post-all sema)))
    (release-limit-triggers! c)
    (when (custodian-paused? c)
      (hash-remove! paused-custodians c))
    (define p-cref (custodian-parent-reference c))
    (when p-cref
      (unsafe-custodian-unregister c p-cref))
    (host:disable-interrupts)
    (remove-limit-custodian! c)
    (set-custodian-limits! c null)
    ;; The next collection collects the custodian's own region, which
    ;; frees what nothing refers to any more without waiting for a major
    ;; collection
    (when (custodian-own-memory-region? c)
      (host:memory-region-ended! (custodian-memory-region c)))
    ;; Forget the region, so that it can be released once its threads
    ;; and subcustodians are gone; its remaining objects then count
    ;; toward the region above it
    (set-custodian-memory-region! c 0)
    (host:enable-interrupts)
    (unlock-custodians))
  (end-uninterruptible)
  (set! shutdown-depth (sub1 shutdown-depth))
  (when (and (zero? shutdown-depth)
             (pair? deferred-pause-updates))
    (define vs deferred-pause-updates)
    (set! deferred-pause-updates null)
    (update-pause! vs)))

;; Before a primitive takes the custodian lock: move to the parallel
;; thread's Racket thread first, so that the primitive runs before or
;; after a shutdown, which is atomic, and not in the middle of one
(define (custodian-lock-barrier)
  (future-barrier))

(define/who (custodian-shutdown-reason c)
  (check who custodian? c)
  (custodian-lock-barrier)
  (lock-custodians)
  (define reason (custodian-reason c))
  (unlock-custodians)
  reason)

(define (custodian-get-shutdown-sema c)
  (lock-custodians)
  (define sema
    (or (custodian-shutdown-sema c)
        (let ([sema (make-semaphore)])
          (set-custodian-shutdown-sema! c sema)
          sema)))
  (define shut-down? (custodian-shut-down? c))
  (unlock-custodians)
  ;; Not with the lock held, since posting needs atomic mode, which a
  ;; parallel thread cannot enter from uninterruptible mode; it's ok if
  ;; the shutdown posts, too
  (when shut-down?
    (semaphore-post-all sema))
  sema)

(define/who (unsafe-add-post-custodian-shutdown proc [custodian #f])
  (check who (procedure-arity-includes/c 0) proc)
  (check who custodian? #:or-false custodian)
  (define c (or custodian (place-custodian current-place)))
  (unless (and (not (place-parent current-place))
               (eq? c (place-custodian current-place)))
    (lock-custodians)
    (set-custodian-post-shutdown! c (cons proc (custodian-post-shutdown c)))
    (unlock-custodians)))

(define (custodian-subordinate? c super-c)
  (let loop ([p-cref (custodian-parent-reference c)])
    (define p (and p-cref (custodian-reference->custodian p-cref)))
    (cond
      [(eq? p super-c) #t]
      [(not p) #f]
      [else (loop (custodian-parent-reference p))])))

(define (custodian-manages-reference? c cref)
  (define ref-c (custodian-reference->custodian cref))
  (or (eq? c ref-c)
      (custodian-subordinate? ref-c c)))

(define (custodian-reference->custodian cref)
  (define c (custodian-reference-weak-c cref))
  (cond
    [(custodian-reference? c)
     (define next-c (custodian-reference-weak-c c))
     (cond
       [(custodian-reference? next-c)
        ;; shrink the chain
        (set-custodian-reference-weak-c! cref next-c)
        (custodian-reference->custodian cref)]
       [else (weak-box-value next-c)])]
    [else (weak-box-value c)]))

(define/who (custodian-managed-list c super-c)
  (check who custodian? c)
  (check who custodian? super-c)
  (unless (custodian-subordinate? c super-c)
    (raise-arguments-error who "the second custodian does not manage the first custodian"
                           "first custodian" c
                           "second custodian" super-c))
  (lock-custodians)
  (define lst
    (if (custodian-shut-down? c)
        null ; children are not removed until the end of a shutdown
        (for/list ([v (in-hash-keys (custodian-children c) #f)]
                   #:when (and v (not (custodian-box? v))))
          v)))
  (unlock-custodians)
  lst)

;; `kind`: #f for per-custodian accounting, 'region for memory regions
;; (`make-memory-region-custodian`); other kinds are not available
(define/who (custodian-memory-accounting-available? [kind #f])
  (check who (lambda (v) (or (not v) (symbol? v))) #:contract "(or/c #f symbol?)" kind)
  (case kind
    [(#f region) #t]
    [else #f]))

(define/who (custodian-require-memory limit-cust need-amt stop-cust)
  (check who custodian? limit-cust)
  (check who exact-nonnegative-integer? need-amt)
  (check who custodian? stop-cust)
  (raise (exn:fail:unsupported
          (error-message->string 'custodian-require-memory "unsupported")
          (current-continuation-marks))))

;; A memory limit registered on a custodian. A limit is disarmed when
;; it triggers, and it stays in the custodian's list (as reported by
;; `custodian-memory-limits`) until `custodian-set-memory-limit!`
;; replaces it. The `stop` field is #f when the stop custodian is the
;; limit custodian itself. The `armed?` field is changed by the GC
;; callback, so update it only with interrupts disabled.
(struct memory-limit (amount action stop [armed? #:mutable] [fired? #:mutable])
  #:authentic)

(define limit-actions '(shutdown suspend))

(define (check-limit-action who action)
  (unless (memq action limit-actions)
    (raise-argument-error who (if (null? (cdr limit-actions))
                                  "'shutdown"
                                  "(or/c 'shutdown 'suspend)")
                          action)))

;; A custodian without a superior (the root custodian of a place) cannot
;; be suspended: only a strict superior can resume it
(define (check-suspendable who c)
  (unless (custodian-parent c)
    (raise-arguments-error who "cannot suspend a custodian that has no superior"
                           "custodian" c)))

;; The caller's current custodian must be a strict ancestor of `c`, so
;; that code running under `c` cannot extend its own limits
(define (check-strict-ancestor who c)
  (define cc (current-custodian))
  (unless (custodian-subordinate? c cc)
    (raise-arguments-error who "the current custodian is not an ancestor of the given custodian"
                           "custodian" c
                           "current custodian" cc)))

(define/who (custodian-limit-memory limit-cust need-amt [stop-cust limit-cust] [action 'shutdown])
  (check who custodian? limit-cust)
  (check who exact-nonnegative-integer? need-amt)
  (check who custodian? stop-cust)
  (check-limit-action who action)
  (when (eq? action 'suspend)
    (check-suspendable who stop-cust))
  (custodian-lock-barrier)
  (place-ensure-wakeup!)
  (lock-custodians)
  (unless (or (custodian-shut-down? limit-cust)
              (custodian-shut-down? stop-cust))
    (host:disable-interrupts)
    (set-custodian-limits! limit-cust
                                  (cons (memory-limit need-amt
                                                      action
                                                      (if (eq? limit-cust stop-cust)
                                                          #f ; => self
                                                          stop-cust)
                                                      #t
                                                      #f)
                                        (custodian-limits limit-cust)))
    (host:enable-interrupts)
    (update-immediate-limit! limit-cust)
    (check-limit-custodian limit-cust))
  (unlock-custodians))

(define/who (custodian-set-memory-limit! cust amount [action 'shutdown] [stop-cust cust])
  (check who custodian? cust)
  (check who exact-nonnegative-integer? #:or-false amount)
  (check-limit-action who action)
  (check who custodian? stop-cust)
  (when (and amount (eq? action 'suspend))
    (check-suspendable who stop-cust))
  (check-strict-ancestor who cust)
  (custodian-lock-barrier)
  (place-ensure-wakeup!)
  (lock-custodians)
  (unless (custodian-shut-down? cust)
    (define stop (if (eq? stop-cust cust) #f stop-cust))
    (host:disable-interrupts)
    (define-values (kept removed-fired)
      (for/fold ([kept null] [removed-fired 0] #:result (values (reverse kept) removed-fired))
                ([limit (in-list (custodian-limits cust))])
        (cond
          [(eq? (memory-limit-stop limit) stop)
           (values kept (if (memory-limit-fired? limit) (add1 removed-fired) removed-fired))]
          [else (values (cons limit kept) removed-fired)])))
    ;; a limit that would stop a shut-down custodian is not added
    (set-custodian-limits! cust (if (and amount
                                         (not (custodian-shut-down? stop-cust)))
                                    (cons (memory-limit amount action stop #t #f) kept)
                                    kept))
    (host:enable-interrupts)
    (unless (zero? removed-fired)
      (adjust-limit-triggers! cust (- removed-fired) #f))
    (update-immediate-limit! cust)
    (check-limit-custodian cust #t))
  (unlock-custodians))

(define/who (custodian-memory-limits cust)
  (check who custodian? cust)
  (define cc (current-custodian))
  (custodian-lock-barrier)
  (lock-custodians)
  (host:disable-interrupts)
  (define limits
    (for/list ([limit (in-list (custodian-limits cust))])
      (define stop (or (memory-limit-stop limit) cust))
      (list (memory-limit-amount limit)
            (memory-limit-action limit)
            ;; A stop custodian that the current custodian does not
            ;; manage is not revealed: it could be a superior of the
            ;; limited code, which could then lift its own limit
            (and (or (eq? stop cc)
                     (custodian-subordinate? stop cc))
                 stop)
            (memory-limit-armed? limit))))
  (host:enable-interrupts)
  (unlock-custodians)
  limits)

;; With the custodian lock held: the limit for an immediate allocation
;; is the smallest armed limit that stops the custodian itself, kept
;; separately for each action
(define (update-immediate-limit! c)
  (host:disable-interrupts)
  (define (smallest action)
    (for/fold ([limit #f]) ([l (in-list (custodian-limits c))]
                            #:when (and (memory-limit-armed? l)
                                        (not (memory-limit-stop l))
                                        (eq? action (memory-limit-action l))))
      (if (or (not limit) ((memory-limit-amount l) . < . limit))
          (memory-limit-amount l)
          limit)))
  (define limit (smallest 'shutdown))
  (define suspend-limit (smallest 'suspend))
  (host:enable-interrupts)
  (set-custodian-immediate-limit! c limit)
  (set-custodian-immediate-suspend-limit! c suspend-limit))

(define (any-armed-limit? c)
  (for/or ([l (in-list (custodian-limits c))])
    (memory-limit-armed? l)))

(define/who (custodian-account-root! cust v)
  (check who custodian? cust)
  ;; Accounting walks custodians and places as subordinates, so one
  ;; registered here would be walked again or form a cycle
  (check who (lambda (v) (not (or (custodian? v) (place? v))))
         #:contract "(not/c (or/c custodian? place?))"
         v)
  (custodian-lock-barrier)
  (lock-custodians)
  (define ok? (and (not (custodian-shut-down? cust))
                   (begin
                     (add-account-root! cust v)
                     #t)))
  (unlock-custodians)
  (unless ok?
    (raise-custodian-is-shut-down who cust)))

;; ----------------------------------------
;; Suspending all threads of a custodian

;; Custodians suspended with `custodian-suspend-all`, kept reachable so
;; that a suspended custodian is not merged into its parent (which
;; would resume its threads):
(define-place-local paused-custodians (make-hasheq))

;; Set by "thread.rkt"; called in atomic mode for each value managed by
;; a custodian whose suspended state changes (including through a
;; superior), but not with the custodian lock held: stopping a
;; parallel thread waits for it to reach a point where it can stop,
;; and it may need the custodian lock to get there
(define custodian-pause-callback (lambda (v) (void)))
(define (set-custodian-pause-callback! proc)
  (set! custodian-pause-callback proc))

(define (custodian-parent c)
  (define p-cref (custodian-parent-reference c))
  (and p-cref (custodian-reference->custodian p-cref)))

;; In atomic mode: whether any custodian of this place is suspended
(define (any-custodian-paused?)
  (positive? (hash-count paused-custodians)))

;; In atomic mode or with the custodian lock held
(define (custodian-paused-in-chain? c)
  (let loop ([c c])
    (and c
         (or (custodian-paused? c)
             (loop (custodian-parent c))))))

;; With the custodian lock held: the values managed by `c` and its
;; subordinates, consed onto `accum`
(define (managed-in-tree c accum)
  (for/fold ([accum accum]) ([child (in-list (hash-keys (custodian-children c) #f))])
    (cond
      [(not child) accum]
      [(custodian? child) (managed-in-tree child accum)]
      [else (cons child accum)])))

;; In atomic mode, without the custodian lock
(define (update-pause! vs)
  (for ([v (in-list vs)])
    (custodian-pause-callback v)))

;; In atomic mode
(define (do-custodian-suspend-all c)
  (lock-custodians)
  (define vs
    (cond
      [(or (custodian-shut-down? c)
           (custodian-paused? c))
       null]
      [else
       (set-custodian-paused?! c #t)
       (hash-set! paused-custodians c #t)
       (managed-in-tree c null)]))
  (unlock-custodians)
  (update-pause! vs))

;; In atomic mode
(define (do-custodian-resume-all c)
  (lock-custodians)
  (define vs
    (cond
      [(and (not (custodian-shut-down? c))
            (custodian-paused? c))
       (set-custodian-paused?! c #f)
       (hash-remove! paused-custodians c)
       (managed-in-tree c null)]
      [else null]))
  (unlock-custodians)
  (update-pause! vs))

(define (check-manages who c)
  (define cc (current-custodian))
  (unless (or (eq? c cc)
              (custodian-subordinate? c cc))
    (raise-arguments-error who "the current custodian does not manage the given custodian"
                           "custodian" c
                           "current custodian" cc)))

(define/who (custodian-suspend-all c)
  (check who custodian? c)
  (check-manages who c)
  (check-suspendable who c)
  (atomically/no-barrier-exit
   (do-custodian-suspend-all c))
  ;; Set in "thread.rkt" to swap out the current thread if it is
  ;; now suspended
  (post-shutdown-action))

(define/who (custodian-resume-all c)
  (check who custodian? c)
  (check-strict-ancestor who c)
  (atomically
   (do-custodian-resume-all c)))

(define/who (custodian-suspended? c)
  (check who custodian? c)
  (custodian-lock-barrier)
  (lock-custodians)
  (define paused? (and (not (custodian-shut-down? c))
                       (custodian-paused-in-chain? c)))
  (unlock-custodians)
  paused?)

;; ----------------------------------------
;; Limit events

;; State for `custodian-limit-evt`, as two views: the custodian's own
;; limits, and the limits of the custodian and its live subordinates.
;; In a view, `fired` counts triggered and not re-armed limits, `last`
;; is the most recent trigger as reported by the event, and `sema` is
;; posted exactly when the view is ready
(struct limit-view ([sema #:mutable] [posted? #:mutable] [last #:mutable] [fired #:mutable])
  #:authentic)
(struct limit-state (own all)
  #:authentic)

;; With the custodian lock held
(define (get-limit-state c)
  (or (custodian-limit-state c)
      (let ([ls (limit-state (limit-view #f #f #f 0) (limit-view #f #f #f 0))])
        (set-custodian-limit-state! c ls)
        ls)))

(define (view-ready? c v)
  (or (positive? (limit-view-fired v))
      ;; stays ready after the custodian is shut down
      (and (limit-view-last v)
           (unbox* (custodian-shut-down?-box c))
           #t)))

;; With the custodian lock held
(define (refresh-view! c v)
  (when (limit-view-sema v)
    (define ready? (view-ready? c v))
    (cond
      [(and ready? (not (limit-view-posted? v)))
       (semaphore-post-all (limit-view-sema v))
       (set-limit-view-posted?! v #t)]
      [(and (not ready?) (limit-view-posted? v))
       (set-limit-view-sema! v (make-semaphore))
       (set-limit-view-posted?! v #f)])))

(define (refresh-limit-semas! c)
  (define ls (custodian-limit-state c))
  (when ls
    (refresh-view! c (limit-state-own ls))
    (refresh-view! c (limit-state-all ls))))

;; With the custodian lock held: adds `delta` to the count of triggered,
;; not re-armed limits for `c` and its superiors, and records `rec` as
;; the most recent trigger, if it's not #f; stops at a shut-down superior.
;; When `own?`, the limits are `c`'s own.
(define (adjust-limit-triggers! c delta rec [own? #t])
  (let loop ([a c])
    (when (and a
               (or (eq? a c)
                   (not (unbox* (custodian-shut-down?-box a)))))
      (define ls (get-limit-state a))
      (define (adjust! v)
        (when rec (set-limit-view-last! v rec))
        (set-limit-view-fired! v (+ (limit-view-fired v) delta)))
      (when (and own? (eq? a c))
        (adjust! (limit-state-own ls)))
      (adjust! (limit-state-all ls))
      (refresh-limit-semas! a)
      (loop (custodian-parent a)))))

;; With the custodian lock held, as `c` is shut down or merged into its
;; parent: its triggered limits (or, with `own-only?`, just its own) no
;; longer count for its superiors
(define (release-limit-triggers! c [own-only? #f])
  (define ls (custodian-limit-state c))
  (when ls
    (define n (limit-view-fired (if own-only? (limit-state-own ls) (limit-state-all ls))))
    (unless (zero? n)
      (define p (custodian-parent c))
      (when p
        (adjust-limit-triggers! p (- n) #f #f)))
    (refresh-limit-semas! c)))

;; In atomic mode, after the trigger's action
(define (record-limit-trigger! tr)
  (define c (limit-trigger-limit-cust tr))
  (define limit (limit-trigger-limit tr))
  (define rec (vector 'memory
                      (limit-trigger-used tr)
                      (memory-limit-amount limit)
                      (limit-trigger-stop tr)))
  (lock-custodians)
  (host:disable-interrupts)
  ;; A limit that was replaced in the meantime doesn't count as pending
  (define count? (and (not (memory-limit-fired? limit))
                      (memq limit (custodian-limits c))
                      #t))
  (when count?
    (set-memory-limit-fired?! limit #t))
  (host:enable-interrupts)
  (adjust-limit-triggers! c (if count? 1 0) rec)
  (update-immediate-limit! c)
  (unlock-custodians))

(struct custodian-limit-event (c own?)
  #:authentic
  #:property prop:evt (lambda (e)
                        (define c (custodian-limit-event-c e))
                        (define (get-view)
                          (define ls (get-limit-state c))
                          (if (custodian-limit-event-own? e) (limit-state-own ls) (limit-state-all ls)))
                        (lock-custodians)
                        (define v (get-view))
                        (unless (limit-view-sema v)
                          (set-limit-view-sema! v (make-semaphore))
                          (set-limit-view-posted?! v #f)
                          (refresh-view! c v))
                        (define sema (limit-view-sema v))
                        (unlock-custodians)
                        (wrap-evt (semaphore-peek-evt sema)
                                  (lambda (_)
                                    (lock-custodians)
                                    (define last (limit-view-last (get-view)))
                                    (unlock-custodians)
                                    last))))

(define/who (custodian-limit-evt c [subordinates? #f])
  (check who custodian? c)
  (custodian-limit-event c (not subordinates?)))

;; ----------------------------------------
;; Bounding how far use can exceed a limit before it is checked

;; Memory use may grow by `(limit-check-budget amount use)` bytes before
;; a limit of `amount` bytes for a custodian that used `use` bytes at
;; the last accounting collection must be checked again; the host counts
;; growth from that collection, too (see `accounting-trigger` in
;; "rumble/memory.ss"). Growth is seen at the end of the collection
;; after it happens, so within one collection trip (8 MB), and a check
;; follows right away; checking at that growth keeps use at a check
;; below `amount + max(16 MB, amount / 10)`. With less room left than
;; that step, the step bounds how often checks happen. A custodian that
;; was created since the last accounting collection used 0 bytes then,
;; and its growth since then is counted. Only 'suspend limits schedule
;; checks this way: each check is a major collection of the whole heap,
;; and a 'shutdown limit keeps the older behavior of being checked only
;; at collections scheduled by the heap's size
(define MB (* 1024 1024))
(define (limit-check-budget amount use)
  (max (- (max (* 16 MB) (quotient amount 10)) (* 8 MB))
       (- amount use)))

;; With the memory-limit lock held and interrupts disabled, for a
;; custodian that is accounted for
(define (lower-accounting-trigger! c)
  (for ([limit (in-list (custodian-limits c))]
        #:when (and (memory-limit-armed? limit)
                    (eq? 'suspend (memory-limit-action limit))))
    (set-accounting-trigger! (limit-check-budget (memory-limit-amount limit)
                                                 (custodian-memory-use c))
                             'lower)))

;; ----------------------------------------

;; With the custodian lock held
(define (add-account-root! c v)
  (host:disable-interrupts)
  (unless (custodian-gc-roots c)
    (set-custodian-gc-roots! c (host:unsafe-make-weak-hasheq)))
  (unless (hash-ref (custodian-gc-roots c) v #f)
    (hash-set! (custodian-gc-roots c) v 'account))
  (check-limit-custodian c)
  (host:enable-interrupts))

;; Ensures that custodians with memory limits and children are not
;; treated as inaccessible and merged; use only while holding the
;; memory-limit lock and with interrupts disabled (or be in a GC)
(define custodians-with-limits (host:unsafe-make-hasheq))

;; In uninterruptible mode, possibly with GC interrupts already disabled.
;; A custodian with armed limits and something to account for is kept
;; in `custodians-with-limits`, which makes major collections account
;; for memory use, and its armed 'suspend limits lower the accounting
;; trigger. Use `limits-changed? #t` when the custodian's limits may
;; have become empty, so that it is removed
(define (check-limit-custodian limit-cust [limits-changed? #f])
  (host:disable-interrupts)
  (when (or limits-changed?
            (pair? (custodian-limits limit-cust)))
    (host:mutex-acquire memory-limit-lock)
    (cond
      [(custodian-own-memory-region? limit-cust)
       ;; Checked against the region instead of through accounting
       (hash-remove! custodians-with-limits limit-cust)
       (update-region-limit! limit-cust)]
      [(and (custodian-gc-roots limit-cust)
            (positive? (hash-count (custodian-gc-roots limit-cust)))
            (any-armed-limit? limit-cust))
       (hash-set! custodians-with-limits limit-cust #t)
       (set! compute-memory-sizes (max compute-memory-sizes 1))
       (lower-accounting-trigger! limit-cust)]
      [else
       (hash-remove! custodians-with-limits limit-cust)])
    (host:mutex-release memory-limit-lock))
  (host:enable-interrupts))

;; Region limits (see "memory-region.rkt"). With interrupts disabled,
;; and the memory-limit lock held or in a GC callback: gives the region
;; the smallest armed limit, if any
(define (update-region-limit! c)
  (set-region-limit! c (and (not (unbox* (custodian-shut-down?-box c)))
                            (smallest-armed-amount (custodian-limits c)
                                                   memory-limit-armed?
                                                   memory-limit-amount))))

;; In a GC callback, after a major collection that follows a region
;; going over its limit
(define (check-region-limits!)
  (for ([c (in-list (region-limit-custodian-list))])
    (define use (region-memory-use c))
    (for ([limit (in-list (reached-limits (custodian-limits c)
                                          memory-limit-armed?
                                          memory-limit-amount
                                          use))])
      (set-memory-limit-armed?! limit #f)
      (queue-limit-trigger! c limit use))
    (update-region-limit! c)))

(void (set-region-limit-callback! check-region-limits!))

;; With custodian lock held and GC interrupts disabled
(define (remove-limit-custodian! c)
  (when (and (custodian-gc-roots c)
             (positive? (hash-count (custodian-gc-roots c))))
    (internal-error "remove-limit-custodian!: roots table is not empty"))
  (check-limit-custodian c))

;; ----------------------------------------

(define/who (make-custodian-box c v)
  (check who custodian? c)
  (define b (custodian-box v (custodian-get-shutdown-sema c)))
  (unless (do-custodian-register c b (lambda (b) (set-custodian-box-v! b #f)) #:weak? #t #:gc-root? #t)
    (raise-custodian-is-shut-down who c))
  b)
  
(define/who (custodian-box-value cb)
  (check who custodian-box? cb)
  (custodian-box-v cb))

;; ----------------------------------------

(define (raise-custodian-is-shut-down who c)
  (raise-arguments-error who "the custodian has been shut down"
                         "custodian" c))

;; ----------------------------------------

(define thread-engine-for-roots (lambda (t) #f))

(define (set-thread-engine-for-roots! thread-engine)
  (set! thread-engine-for-roots thread-engine))

;; ----------------------------------------

(define futures-sync-for-custodian-shutdown (lambda (process-exit?) (void)))
(define future-scheduler-add-thread-custodian-mapping! (lambda (s ht) (void)))

(define (set-custodian-future-callbacks! sync-shutdown add-custodian-mapping)
  (set! futures-sync-for-custodian-shutdown sync-shutdown)
  (set! future-scheduler-add-thread-custodian-mapping! add-custodian-mapping))

;; In a GC callback: maps custodians to the pthreads running their
;; futures in place `pl`, both in the place's future scheduler and in
;; the schedulers of parallel-thread pools (including a thread's own)
(define (add-place-future-thread-custodians! pl ht)
  (future-scheduler-add-thread-custodian-mapping! (place-future-scheduler pl) ht)
  (for ([s (in-list (hash-keys (place-schedulers pl)))])
    (future-scheduler-add-thread-custodian-mapping! s ht)))

;; ----------------------------------------

;; Disable interrupts before taking this lock, since it
;; guards values that are manipulated by a GC callback
(define memory-limit-lock (host:make-mutex))

;; If non-zero, the custodian memory sizes are gathered after a GC.
;; The value decays 
(define compute-memory-sizes 0)
(define computed-memory-sizes? #f)

(void (set-reachable-size-increments-callback!
       ;; Called in an arbitrary host thread, with interrupts off and all other threads suspended:
       (lambda (call-with-size-increments)
         (if (zero? compute-memory-sizes)
             (begin
               ;; No custodian is accounted for, so no limit needs a check
               (set-accounting-trigger! #f 'replace)
               (call-with-size-increments null null (lambda (sizes custs) (void))))
             (host:call-with-current-continuation-roots
              (lambda (k-roots)
                ;; A place may have future pthreads, and each pthread may
                ;; be running a future that becomes to a particular custodian;
                ;; build up a custodian-to-pthread mapping in this table:
                (define custodian-future-threads (host:unsafe-make-hasheq))
                (add-place-future-thread-custodians! initial-place custodian-future-threads)
                ;; Get roots, which are threads and custodians, for all distinct accounting domains
                (define-values (roots custs) ; parallel lists: root and custodian to charge for the root
                  (let c-loop ([c initial-place-root-custodian] [pl initial-place] [accum-roots null] [accum-custs null])
                    (set-custodian-memory-use! c 0)
                    (define gc-roots (custodian-gc-roots c))
                    (define roots (append
                                   ;; a pthread running a future (such as a
                                   ;; parallel thread) of this custodian: its
                                   ;; stack is the future's continuation, which
                                   ;; is otherwise reached through the scheduler
                                   ;; and charged to the place's root custodian
                                   (hash-ref custodian-future-threads c null)
                                   (if gc-roots
                                       (hash-keys gc-roots)
                                       null)))
                    (define host-regs (let ([pl (custodian-place c)])
                                        (if (eq? (place-custodian pl) c)
                                            ;; Charge anything directly reachable from place registers
                                            ;; to the root custodian; that will include scheduled threads,
                                            ;; so they will be known reachable for accounting
                                            (list pl)
                                            ;; Not the root
                                            null)))
                    (let loop ([roots roots]
                               [local-accum-roots (cons c host-regs)]
                               [accum-roots accum-roots]
                               [accum-custs accum-custs])
                      (cond
                        [(null? roots)
                         (define local-custs (for/list ([root (in-list local-accum-roots)]) c))
                         ;; values owned directly by this custodian need to go earlier in the list,
                         ;; since we're traversing from parent custodian to children; and we
                         ;; want the local accumulations reversed, so that the host roots
                         ;; are first
                         (values (append (reverse local-accum-roots) accum-roots)
                                 (append local-custs accum-custs))]
                        [(custodian? (car roots))
                         (define-values (new-roots new-custs) (c-loop (car roots) pl accum-roots accum-custs))
                         (loop (cdr roots) local-accum-roots new-roots new-custs)]
                        [(place? (car roots))
                         (define pl (car roots))
                         (define c (place-custodian pl))
                         (add-place-future-thread-custodians! pl custodian-future-threads)
                         (define-values (new-roots new-custs) (c-loop c pl accum-roots accum-custs))
                         (loop (cdr roots) local-accum-roots new-roots new-custs)]
                        [else
                         (define root (car roots))
                         (define new-local-roots (cons root local-accum-roots))
                         (define more-local-roots
                           (cond
                             [(eq? root (place-current-thread pl))
                              (define more-local-roots (cons (place-host-thread pl)
                                                             new-local-roots))
                              (if (eq? pl current-place) ; assuming host thread is place main thread
                                  (append k-roots more-local-roots)
                                  more-local-roots)]
                             [else new-local-roots]))
                         (define even-more-local-roots
                           (cond
                             [(thread-engine-for-roots root)
                              ;; scheduler runs in some thread's continuation, so
                              ;; gather a thread's continuation, just in case it's this one
                              => (lambda (e) (append (engine-roots e) more-local-roots))]
                             [else more-local-roots]))
                         (loop (cdr roots) even-more-local-roots accum-roots accum-custs)]))))
                (call-with-size-increments
                 roots custs
                 (lambda (sizes custs) ; received `custs` may be shorter than provided `custs`
                   (for ([size (in-list sizes)]
                         [c (in-list custs)])
                     (set-custodian-memory-use! c (+ size (custodian-memory-use c))))
                   (define next-trigger #f)
                   ;; Merge child counts to parents:
                   (define any-limits?
                     (let c-loop ([c initial-place-root-custodian])
                       (define gc-roots (custodian-gc-roots c))
                       (define roots (append
                                      (hash-ref custodian-future-threads c null)
                                      (if gc-roots
                                          (hash-keys gc-roots)
                                          null)))
                       (define any-limits?
                         (for/fold ([any-limits? #f]) ([root (in-list roots)]
                                                       #:when (or (custodian? root)
                                                                  (place? root)))
                           (define next-c (if (custodian? root)
                                              root
                                              (place-custodian root)))
                           (define root-any-limits? (c-loop next-c))
                           (set-custodian-memory-use! c (+ (custodian-memory-use next-c)
                                                           (custodian-memory-use c)))
                           (or root-any-limits? any-limits?)))
                       (define use (custodian-memory-use c))
                       ;; a custodian with its own region has its limits
                       ;; checked against the region (see `check-region-limits!`)
                       (define limits (if (custodian-own-memory-region? c)
                                          null
                                          (custodian-limits c)))
                       (define any-armed?
                         (for/fold ([any-armed? #f]) ([limit (in-list limits)]
                                                      #:when (memory-limit-armed? limit))
                           (cond
                             [((memory-limit-amount limit) . <= . use)
                              (set-memory-limit-armed?! limit #f)
                              (queue-limit-trigger! c limit use)
                              any-armed?]
                             [else
                              (when (eq? 'suspend (memory-limit-action limit))
                                (define budget (limit-check-budget (memory-limit-amount limit) use))
                                (when (or (not next-trigger) (budget . < . next-trigger))
                                  (set! next-trigger budget)))
                              #t])))
                       (when (or (not any-armed?)
                                 (not (custodian-gc-roots c))
                                 (zero? (hash-count (custodian-gc-roots c))))
                         (hash-remove! custodians-with-limits c))
                       (or any-limits? any-armed?)))
                   (set-accounting-trigger! next-trigger 'replace)
                   ;; If no limits are installed, decay demand for memory counts:
                   (unless any-limits?
                     (set! compute-memory-sizes (sub1 compute-memory-sizes)))
                   (set! computed-memory-sizes? #t)))))))))

(void (set-custodian-memory-use-proc!
       ;; Get memory use for a custodian; the second argument is
       ;; total memory use, which is a suitable result for the
       ;; root custodian in the original place.
       (lambda (c all)
         (unless (custodian? c)
           (raise-argument-error 'current-memory-use "(or/c #f 'cumulative 'peak custodian?)" c))
         (cond
           [(eq? c initial-place-root-custodian) all]
           [(custodian-own-memory-region? c) (region-memory-use c)]
           [else
            (when (atomically/no-gc-interrupts
                   (host:mutex-acquire memory-limit-lock)
                   (cond
                     [(zero? compute-memory-sizes)
                      ;; Based on the idea that memory accounting
                      ;; should be about 1/2 the cost of a full GC, so a
                      ;; value of 2 hedges future demands versus
                      ;; no future demands:
                      (set! computed-memory-sizes? #f)
                      (set! compute-memory-sizes 2)
                      (host:mutex-release memory-limit-lock)
                      #t]
                     [else
                      (define done? computed-memory-sizes?)
                      (host:mutex-release memory-limit-lock)
                      (not done?)]))
              (collect-garbage))
            (custodian-memory-use c)]))))


(define (custodian-check-immediate-limit mref n)
  (unless (in-atomic-mode?)
    (let retry ()
      ;; Find a custodian whose 'shutdown limit rejects the allocation,
      ;; or else one whose 'suspend limit suspends it. This reads the
      ;; limits without the custodian lock, because the allocating
      ;; thread may be a parallel thread that another thread holding
      ;; the lock is waiting for to stop (to suspend it or shut it
      ;; down); a limit that changes concurrently with the allocation
      ;; may or may not apply to it
      (define suspend-c
        (let loop ([mref mref])
          (define c (and mref (custodian-reference->custodian mref)))
          (cond
            [(not c) #f]
            [else
             (define limit (custodian-immediate-limit c))
             (when (and limit (n . >= . limit))
               (raise (exn:fail:out-of-memory
                       (error-message->string #f "out of memory")
                       (current-continuation-marks))))
             (define suspend-limit (custodian-immediate-suspend-limit c))
             (if (and suspend-limit (n . >= . suspend-limit))
                 c
                 (loop (custodian-parent-reference c)))])))
      (when suspend-c
        (atomically/no-barrier-exit
         (trigger-immediate-suspend! suspend-c n))
        ;; Swap out the current thread, which is normally suspended now;
        ;; when it is resumed, check again against the current limits
        (post-shutdown-action)
        (retry)))))

;; In atomic mode
(define (trigger-immediate-suspend! c n)
  (lock-custodians)
  (host:disable-interrupts)
  (define limit
    (for/fold ([limit #f]) ([l (in-list (custodian-limits c))]
                            #:when (and (memory-limit-armed? l)
                                        (not (memory-limit-stop l))
                                        (eq? 'suspend (memory-limit-action l))
                                        (n . >= . (memory-limit-amount l))))
      (if (or (not limit) ((memory-limit-amount l) . < . (memory-limit-amount limit)))
          l
          limit)))
  (when limit
    (set-memory-limit-armed?! limit #f))
  (host:enable-interrupts)
  (update-immediate-limit! c)
  (unlock-custodians)
  (when limit
    (do-custodian-suspend-all c)
    (record-limit-trigger! (limit-trigger c limit c (+ (custodian-memory-use c) n) #f))))
