;; Use `define-thread-local` for an immutable variable containing a
;; mutable value where the value can be created lazily and isn't #f.
;; Unlike place-local values, thread-local values are meant to work
;; form arbitrary Scheme threads (i.e., not just those created to
;; exist within some place).

(define-virtual-register thread-local-table #f)

(define NUM-THREAD-LOCALS 64)
(meta define thread-local-counter 64)

;; See `thread-slot-ref` below
(meta define num-thread-slots 3)

(define-syntax (define-thread-local stx)
  (syntax-case stx ()
    [(_ id rhs)
     (let ([pos (sub1 thread-local-counter)])
       (set! thread-local-counter pos)
       (when (< pos num-thread-slots)
         (error 'define-thread-local "out of thread-local slots"))
       (with-syntax ([pos (#%datum->syntax #'here pos)])
         #'(begin
             (define (init) rhs)
             (define-syntax (id stx)
               (...
                (syntax-case stx ()
                  [(id arg ...) #'((thread-local-ref pos init) arg ...)]
                  [_ #'(thread-local-ref pos init)]))))))]))

(define (thread-local-ref i init)
  (let ([vec (thread-local-table)])
    (cond
     [(#%vector? vec)
      (let ([v (#%vector-ref vec i)])
        (or v
            (with-interrupts-disabled
             (let ([v (#%vector-ref vec i)])
               (or v
                   (let ([v (init)])
                     (#%vector-set! vec i v)
                     v))))))]
     [else
      (ensure-thread-local-table!)
      (thread-local-ref i init)])))

(define (ensure-thread-local-table!)
  (with-interrupts-disabled
   (unless (#%vector? (thread-local-table))
     (thread-local-table (#%make-vector NUM-THREAD-LOCALS #f)))))

;; The lowest `num-thread-slots` positions of the table are not used
;; by `define-thread-local`. They hold pthread-specific values that
;; change on every thread swap, in place of Chez Scheme thread
;; parameters, whose setter takes the thread-context mutex. Slots 0
;; and 1 belong to the thread layer (see "thread.sls"), and slot 2 is
;; `engine-timer-slot` (see "engine.ss"). A slot is #f until it is
;; set, and a new pthread starts with #f instead of inheriting its
;; creator's value.
(define-syntax engine-timer-slot (identifier-syntax 2))

(define-syntax-rule (thread-slot-ref i)
  (let ([vec (thread-local-table)])
    (if (#%vector? vec)
        (#%vector-ref vec i)
        #f)))

(define-syntax-rule (thread-slot-set! i v)
  (let ([vec (thread-local-table)])
    (if (#%vector? vec)
        (#%vector-set! vec i v)
        (thread-slot-set!/new-table i v))))

(define (thread-slot-set!/new-table i v)
  (ensure-thread-local-table!)
  (#%vector-set! (thread-local-table) i v))
