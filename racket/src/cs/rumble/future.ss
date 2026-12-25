;; We need a little support for futures, because they interact with
;; continuation operations that may need to block the future.

;; This is a lower-level `current-future` than the one exposed via
;; `racket/future`. It doesn't reflect the current future when
;; it's being `touch`ed by a Racket thread, and it can be a future
;; that represents a `thread/parallel` computation.
(define-syntax (current-future stx)
  (syntax-case stx ()
    [(_) (with-syntax ([pos current-future-virtual-register])
           #'(virtual-register pos))]))

(define block-future (lambda () (void)))
(define unblock-future (lambda () (void)))
(define current-future-prompt (lambda () (void)))
(define start-foreign-in-future (lambda () #f))
(define end-foreign-in-future (lambda (mark) (void)))
(define end-foreign-in-future-after-reset (lambda () (void)))

(define (set-future-callbacks! block unblock current-prompt start-foreign end-foreign end-foreign-after-reset)
  (set! block-future block)
  (set! unblock-future unblock)
  (set! current-future-prompt current-prompt)
  (set! start-foreign-in-future start-foreign)
  (set! end-foreign-in-future end-foreign)
  (set! end-foreign-in-future-after-reset end-foreign-after-reset))

;; Use around a foreign call or a similar wait, so that a shutdown of a
;; future's custodian or place does not have to wait for the call;
;; nothing in between can suspend the future or raise an exception in
;; the current pthread, except for a failure that resets the stack; see
;; `end-foreign-after-reset`
(define-syntax-rule (start-foreign)
  (and (current-future)
       (#%$app/no-inline start-foreign/future)))
(define-syntax-rule (end-foreign mark)
  (when mark
    (#%$app/no-inline end-foreign/future mark)))
;; The macros can be used in code that is generated outside of this
;; library, which cannot refer to an assigned variable
(define (start-foreign/future)
  (start-foreign-in-future))
(define (end-foreign/future mark)
  (end-foreign-in-future mark))
(define-syntax-rule (with-foreign-mark e)
  (let* ([mark (start-foreign)]
         [r e])
    (end-foreign mark)
    r))

;; If a foreign call fails so that Chez Scheme resets the stack, then
;; the frame that would have used `end-foreign` is lost, but the
;; future pthread is still marked as being in a foreign call
(define (end-foreign-after-reset)
  (when (current-future)
    (end-foreign-in-future-after-reset)))
