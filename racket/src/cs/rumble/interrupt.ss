;; An invalid memory reference (or other failure where Chez Scheme
;; resets the stack) raises an exception, but it loses the frames that
;; would have enabled interrupts again. For interrupts that are disabled
;; around a foreign call or memory access, use
;; `disable-interrupts/reset` and `enable-interrupts/reset`, so that
;; `enable-interrupts-after-reset` can compensate. Interrupts that are
;; disabled in any other way stay disabled; in particular, a program can
;; use `disable-interrupts` directly to disallow a garbage collection.
;;
;; Each use of `disable-interrupts/reset` adds `reset-unit` to Chez
;; Scheme's disable count in addition to the 1 for
;; `disable-interrupts`, so the count's high part is the number of times
;; that interrupts must be enabled after a reset. A callback from a
;; foreign call must remove those uses while Racket code runs, because
;; a reset there does not affect the foreign call.

(define-syntax-rule (reset-unit) (fxsll 1 20))

(define-syntax interrupt-disable-count
  (syntax-rules ()
    [(_) (#%$tc-field 'disable-count (#%$tc))]
    [(_ n) (#%$tc-field 'disable-count (#%$tc) n)]))

(define-syntax-rule (disable-interrupts/reset)
  (begin
    (disable-interrupts)
    (interrupt-disable-count (fx+ (interrupt-disable-count) (reset-unit)))))

(define-syntax-rule (enable-interrupts/reset)
  (begin
    (interrupt-disable-count (fx- (interrupt-disable-count) (reset-unit)))
    (enable-interrupts)))

;; Undoes each `disable-interrupts/reset` completely, including its
;; `disable-interrupts` part, so that a callback runs or a thread waits
;; as if the foreign call had not disabled interrupts. Returns a value
;; for `resume-interrupt-resets!`. Call both only with interrupts
;; otherwise disabled.
(define (suspend-interrupt-resets!)
  (let* ([n (interrupt-disable-count)]
         [resets (fxquotient n (reset-unit))])
    (interrupt-disable-count (fx- n (fx* resets (fx+ (reset-unit) 1))))
    resets))

(define (resume-interrupt-resets! resets)
  (interrupt-disable-count (fx+ (interrupt-disable-count)
                                (fx* resets (fx+ (reset-unit) 1)))))

(define (restore-interrupt-disable-count! n)
  (unless (fx= n (interrupt-disable-count))
    (disable-interrupts)
    (interrupt-disable-count (fx+ n 1))
    (enable-interrupts)))

(define (enable-interrupts-after-reset)
  (let* ([n (interrupt-disable-count)]
         [resets (fxquotient n (reset-unit))])
    (restore-interrupt-disable-count! (fx- n (fx* resets (fx+ (reset-unit) 1))))))

;; Like `with-interrupts-disabled`, but with no winders
;; and always returning a single value. Avoiding winders
;; is important in "foreign.ss" so that callbacks do
;; not return to a world with Scheme-level winders, which
;; will not interact correctly with engines.
(define-syntax-rule (with-interrupts-disabled* e0 e ...)
  (begin
    (disable-interrupts/reset)
    (let ([v (begin e0 e ...)])
      (enable-interrupts/reset)
      v)))

;; Enabling uninterrupted mode defers a timer callback
;; until leaving uninterrupted mode. This is the same
;; as disabling and enabling interrupts at the Chez
;; level, but cheaper and more limited. Uninterrupted
;; mode should be used only by the implementation of
;; engines and control in "engine.ss" and "control.ss".

(define-virtual-register current-in-engine-uninterrupted #f)
(define-virtual-register pending-interrupt-callback #f)

(meta-cond
 [(= (optimize-level) 3)
  (define-syntax CHECK-engine-uninterrupted
    (syntax-rules ()
      [(_ e ...) (void)]))]
 [else
  (define-syntax CHECK-engine-uninterrupted
    (syntax-rules ()
      [(_ e ...) (begin e ...)]))])

(define (start-engine-uninterrupted who)
  (CHECK-engine-uninterrupted
   (when (current-in-engine-uninterrupted)
     (internal-error 'start-engine-uninterrupted (format "~a: already started" who))))
  (current-in-engine-uninterrupted #t))

(define (end-engine-uninterrupted who)
  (CHECK-engine-uninterrupted
   (unless (current-in-engine-uninterrupted)
     (internal-error 'end-engine-uninterrupted (format "~a: not started" who))))
  (current-in-engine-uninterrupted #f)
  (when (pending-interrupt-callback)
    (pariah
     (let ([callback (pending-interrupt-callback)])
       (pending-interrupt-callback #f)
       (callback)))))

(define (assert-in-engine-uninterrupted who)
  (CHECK-engine-uninterrupted
   (unless (current-in-engine-uninterrupted)
     (internal-error 'assert-in-engine-uninterrupted (format "~a: assertion failed" who)))))

(define (assert-not-in-engine-uninterrupted who)
  (CHECK-engine-uninterrupted
   (when (current-in-engine-uninterrupted)
     (internal-error 'assert-not-in-engine-uninterrupted (format "~a: assertion failed" who)))))

;; An implicit context is when a relevant interrupt can't happen, but
;; `assert-in-engine-uninterrupted` might be called.

(define (start-implicit-engine-uninterrupted who)
  (CHECK-engine-uninterrupted
   (when (current-in-engine-uninterrupted)
     (internal-error 'start-implicit-engine-uninterrupted (format "~a: already started" who)))
   (unless (fx= 0 (set-timer 0))
     (internal-error 'start-implicit-engine-uninterrupted (format "~a: timer is running" who)))
   (current-in-engine-uninterrupted #t)))

(define (end-implicit-engine-uninterrupted who)
  (CHECK-engine-uninterrupted
   (unless (current-in-engine-uninterrupted)
     (internal-error 'end-implicit-engine-uninterrupted (format "~a: not started" who)))
   (current-in-engine-uninterrupted #f)))

(define (internal-error who s)
  (CHECK-engine-uninterrupted
   (chez:fprintf (current-error-port) "~a: ~a\n" who s)
   (#%exit 1)))
