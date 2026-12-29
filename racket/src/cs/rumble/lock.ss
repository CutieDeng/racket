;; locking code for hash.ss

(define make-scheduler-lock (lambda () #f))
;; Returns #t when acquired, #f when interrupted (see `with-hash-lock`)
(define scheduler-lock-acquire (lambda (l) #t))
(define scheduler-lock-release (lambda (l) (#%void)))
;; The continuation attachment for a lock region: a mark frame that
;; maps `break-enabled-key` to a thread cell that the scheduler treats
;; as "breaks disabled", and that maps the scheduler's own region key
;; to #t; a mark frame is never mutated, so one is shared
(define scheduler-lock-break-mark #f)

(define (set-scheduler-lock-callbacks! make acquire release break-cell region-key)
  (set! make-scheduler-lock make)
  (set! scheduler-lock-acquire acquire)
  (set! scheduler-lock-release release)
  (set! scheduler-lock-break-mark (mark-frame-update (cons break-enabled-key break-cell)
                                                     region-key
                                                     #t)))

;; Use `with-global-lock` to guard against both engine-based
;; concurrency and Scheme thread concurrency.

;; Use `with-global-lock*` when no guard against engine-based
;; concurrency is needed (because some operation is already atomic at
;; that level).

;; Taking the global lock disables GC, as does even waiting on the
;; lock. So, of course, make sure all globally-locked actions are
;; short.

(meta-cond
 [(not (threaded?))
  ;; Using a Chez Scheme build without thread support,
  ;; but we need to cooperate with engine-based threads.
  (define-syntax-rule (with-global-lock* e ...)
    (begin e ...))
  (define-syntax-rule (with-global-lock e ...)
    (with-interrupts-disabled
     e ...))]
 [else
  ;; Using a Chez Scheme build with thread support, so a stronger
  ;; global lock is needed.

  (define global-lock (make-mutex))
  (define-syntax-rule (with-global-lock* e ...)
    (with-global-lock e ...))
  (define-syntax-rule (with-global-lock e ...)
    ;; Disable interrupts before taking the lock, because some threads
    ;; may have interrupts disabled when they take the lock (which
    ;; blocks GCs), so always disabling interrupts imposes an order.
    (begin
      (disable-interrupts)
      (mutex-acquire global-lock)
      (begin0
       (begin e ...)
       (mutex-release global-lock)
       (enable-interrupts))))])

;; ------------------------------------------------------------
;; Locks used for hash tables

(meta-cond
 [(not (threaded?))
  (define (make-nonscheduler-lock) #f)
  (define (lock-acquire lock)
    (cond
      [(not lock) (disable-interrupts)]
      [else
       (scheduler-lock-acquire lock)]))
  (define (lock-release lock)
    (cond
      [(not lock) (enable-interrupts) (#%void)]
      [else
       (scheduler-lock-release lock)]))
  (define (lock-acquire/a lock) (void))
  (define (lock-release/a lock) (void))
  (define-syntax-rule (scheduler-lock? lock) lock)]
 [else
  (define transition-lock (make-mutex))
  (define transition-cond (make-condition))

  ;; A nonscheduler lock is for `eq?`- and `eqv?`-based hash tables,
  ;; there the operation is atomic from the Racket perspective, and
  ;; it's worth using a CAS to make the uncontended case fast.

  ;; box of
  ;;  #f - unlocked, uncontended
  ;;  #t - locked, uncontended
  ;;  <mutex> - contended and managed by mutex
  ;;  <void> - locked, contended, switches to <mutex> on release

  (define (make-nonscheduler-lock)
    (box #f))

  (define (lock-acquire lock)
    (cond
      [(not lock) (disable-interrupts)]
      [(box? lock)
       ;; need to block engine swaps to provide atomic behavior,
       ;; and the engine-specific opeartion is cheaper than disabling all interrupts
       (start-engine-uninterrupted 'lock-acquire)
       (cond
         [(box-cas! lock #f #t) (memory-order-acquire)]
         [else (#%$app/no-inline lock-acquire/slow lock)])]
      [else
       (scheduler-lock-acquire lock)]))

  (define (lock-acquire/slow lock)
    (let loop ()
      (cond
        [(box-cas! lock #f #t)
         ;; uncontended lock
         (memory-order-acquire)]
        [else
         (let ([v (unbox lock)])
           (cond
             [(mutex? v)
              ;; contended lock that has switched to using a mutex
              (mutex-acquire v)]
             [(or (eq? v #t)
                  (void? v))
              ;; contended lock that needs to switch to a mutex, maybe in process already
              (mutex-acquire transition-lock)
              (cond
                [(box-cas! lock v (void))
                 (condition-wait transition-cond transition-lock)
                 (mutex-release transition-lock)]
                [else
                 (mutex-release transition-lock)])
              (loop)]
             [else
              (loop)]))])))

  (define (lock-release lock)
    (cond
      [(not lock) (enable-interrupts) (#%void)]
      [(box? lock)
       (memory-order-release)
       (cond
         [(box-cas! lock #t #f) (void)]
         [else
          (#%$app/no-inline lock-release-slow lock)])
       (end-engine-uninterrupted 'lock-release)
       (void)]
      [else
       (scheduler-lock-release lock)]))

  (define (lock-release-slow lock)
    (let loop ()
      (cond
        [(box-cas! lock #t #f)
         ;; release uncontended lock
         (void)]
        [else
         (let ([v (unbox lock)])
           (cond
             [(mutex? v)
              ;; contended lock that has switched to using a mutex
              (mutex-release v)]
             [(void? v)
              ;; contended lock that needs to switch to a mutex
              (let ([m (make-mutex)])
                (cond
                  [(box-cas! lock (void) m)
                   (mutex-acquire transition-lock)
                   (condition-broadcast transition-cond)
                   (mutex-release transition-lock)]
                  [else
                   (loop)]))]
             [else
              (loop)]))])))

  (define (lock-acquire/a lock) (lock-acquire lock))
  (define (lock-release/a lock) (lock-release lock))
  (define-syntax-rule (scheduler-lock? lock)
    (let ([l lock]) (and l (not (box? l)))))])

;; `with-hash-lock` evaluates `e`, which must produce a single value,
;; while holding the hash-table lock `lock`.
;;
;; A scheduler lock (for `equal?`-based tables) is a Racket semaphore,
;; and the holder can be swapped out, since computing a hash code or
;; comparing keys can run arbitrary Racket code. A break that is
;; raised while the lock is held would escape without releasing it,
;; and every later operation on the table would block. So breaks are
;; disabled, through the `break-enabled-key` mark, from before the
;; wait until after the release; a break that arrives meanwhile is
;; delivered by the transition hook after the region. Code in a key
;; procedure can install a `break-enabled-key` mark of its own that
;; enables breaks, so the region's frame also has a mark for a key
;; that only the scheduler knows, and the scheduler does not deliver a
;; break anywhere inside a frame with that mark. Disabling
;; before the wait closes the gap between taking the lock and
;; entering the region, including a lock handed over to a blocked
;; waiter. A blocked wait stays breakable: when a break interrupts
;; it, `scheduler-lock-acquire` returns #f, and the break is checked
;; outside the region before trying again. An exception raised by a
;; key's `equal?` or hash procedure still leaves the lock held, as
;; before, but the mark goes away with the escape.
(define scheduler-lock-interrupted (string->uninterned-symbol "interrupted"))
(define-syntax-rule (with-hash-lock lock-expr e)
  (let ([lock lock-expr])
    (cond
      [(scheduler-lock? lock)
       (let retry ()
         ;; Same as `(with-continuation-mark* push-authentic ...)`,
         ;; which is defined later in "control.ss":
         (let ([v (#%$call-setting-continuation-attachment
                   scheduler-lock-break-mark
                   (lambda ()
                     (if (scheduler-lock-acquire lock)
                         (let ([v e])
                           (scheduler-lock-release lock)
                           v)
                         scheduler-lock-interrupted)))])
           ;; Not while Chez interrupts are disabled (e.g., the
           ;; `with-interrupts-disabled*` uses in "foreign.ss"), where
           ;; an escape would skip re-enabling them; a pending break
           ;; is then delivered at the next check
           (when (fx= 0 (#%$tc-field 'disable-count (#%$tc)))
             (break-enabled-transition-hook))
           (if (eq? v scheduler-lock-interrupted)
               (retry)
               v)))]
      [else
       (lock-acquire lock)
       (let ([v e])
         (lock-release lock)
         v)])))
