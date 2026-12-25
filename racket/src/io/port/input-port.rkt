#lang racket/base
(require "../common/check.rkt"
         "../common/class.rkt"
         "../host/thread.rkt"
         "../host/pthread.rkt"
         "port.rkt"
         "lock.rkt"
         "evt.rkt")

(provide prop:input-port
         input-port?
         ->core-input-port
         (struct-out core-input-port))

(define-values (prop:input-port input-port-via-property? input-port-ref)
  (make-struct-type-property 'input-port
                             (lambda (v sti)
                               (check 'prop:input-port (lambda (v) (or (exact-nonnegative-integer? v)
                                                                       (input-port? v)))
                                      #:contract "(or/c input-port? exact-nonnegative-integer?)"
                                      v)
                               (check-immutable-field 'prop:input-port v sti)
                               (if (exact-nonnegative-integer? v)
                                   (make-struct-field-accessor (list-ref sti 3) v)
                                   v))
                             (list (cons prop:secondary-evt
                                         (lambda (v) port->evt))
                                   (cons prop:input-port-evt
                                         (lambda (i)
                                           (input-port-evt-ref (->core-input-port i)))))))

(define (input-port? p)
  (or (core-input-port? p)
      (input-port-via-property? p)))

;; This function should not be called in atomic mode,
;; since it can invoke an artitrary function
(define (->core-input-port v [who #f]
                           #:default [default empty-input-port])
  (cond
    [(core-input-port? v) v]
    [(input-port-ref v #f)
     => (lambda (p)
          (cond
            [(struct-accessor-procedure? p)
             (->core-input-port (p v))]
            [else
             (->core-input-port p)]))]
    [who (raise-argument-error who "input-port?" v)]
    [else default]))

(class core-input-port #:extends core-port
  #:field
  [pending-eof? #f]
  [read-handler #f]

  #:public
  
  ;; #f or (-*> boolean?)
  ;; Called with lock held.
  ;; May leave locked mode temporarily, but the intent for that
  ;; to happen only when the port's lock is set that it it must
  ;; be required in atomic mode. The main use
  ;; of `prepare-change` is to pause and `port-commit-peeked`
  ;; attempts to not succeed while a potential change is in progress,
  ;; where the commit attempts can resume after atomic mode is left.
  ;; The `close` operation is *not* guarded by a call to
  ;; `prepare-change`.
  [prepare-change #f]

  ;; port or (bytes start-k end-k copy? will-wait? -*> (or/c integer? ...))
  ;; Called with lock held.
  ;; A port value redirects to the port. Otherwise, the function
  ;; never blocks, and can assume `(- end-k start-k)` is non-zero.
  ;; The `copy?` flag indicates that the given byte string should not
  ;; be exposed to untrusted code, and instead of should be copied if
  ;; necessary. A true `will-wait?` means that the caller waits and
  ;; tries again when the result is an event, so the result can be an
  ;; event even if input is already there, as long as that input makes
  ;; the event ready; when `will-wait?` is #f, the caller reports to its
  ;; own caller that nothing is available, so the port must look for
  ;; input. The return values are the same as documented for
  ;; `make-input-port`, except that a pipe result is not allowed (or,
  ;; more precisely, it's treated as an event), and a semaphore is
  ;; treated like an event that produces 0. An event can also produce
  ;; 'retry, which means that the port now has a result to give when the
  ;; method is called again.
  [read-in (lambda (bstr start end copy? will-wait?) eof)]

  ;; port or (bytes start-k end-k skip-k progress-evt copy? will-wait? -*> (or/c integer? ...))
  ;; Called with lock held.
  ;; A port value redirects to the port. Otherwise, the function
  ;; never blocks, and it can assume that `(- end-k start-k)` is
  ;; non-zero. The `copy?` and `will-wait?` flags are the same as for
  ;; `read-in`. The return values are the same as documented for `make-input-port`.
  ;; A progress evt that is not a result of the port's own `get-progress-evt`
  ;; can call arbitrary functions, so it must be passed only to a port that
  ;; hands it on to a user's procedure without the lock held.
  [peek-in (lambda (bstr start end skip progress-evt copy? will-wait?) eof)]

  ;; port or ((->) -*> (or/c boolean? evt))
  ;; Called with lock held.
  ;; A port value makes sense when `peek-in` has a port value.
  ;; Otherwise, check whether a peek on one byte would succeed
  ;; without blocking and return a boolean, or return an event that
  ;; effectively does the same. The event's value doesn't matter,
  ;; because it will be wrapped to return some original port. When
  ;; `byte-ready` is a function, it should call the given function
  ;; (for its side effect) when work has been done that might unblock
  ;; this port or some other port.
  [byte-ready (lambda (work-done!) #t)]

  ;; boolean, not a method
  ;; Whether `byte-ready` as a function can call a procedure that was
  ;; supplied by a user of the io layer. Such a procedure can raise an
  ;; exception, escape, or block, so a `sync` on the port must call
  ;; `byte-ready` outside of the atomic mode that it uses for polling.
  [byte-ready-calls-user? #f]

  ;; #f or (-*> evt?)
  ;; *Not* called with lock held
  ;; Optional support for progress events, and may be called on a
  ;; closed port.
  [get-progress-evt #f]

  ;; (amt-k progress-evt? evt? ((or/c bytes? exact-nonnegative-integer?) -> any) -*> boolean)
  ;; Called with lock held.
  ;; Goes with `get-progress-evt`. The final `evt?` argument is
  ;; constrained to a few kinds of events; see docs for
  ;; `port-commit-peeked` for more information. On success, a
  ;; completion function is called in atomic mode, but possibly in a
  ;; different thread, with the committed bytes or with a number of
  ;; bytes that count as non-newline characters. The intent is that
  ;; commit would only be called with a valid progress evt when the
  ;; port's lock mode is set to require atomic mode.
  [commit (lambda (amt progress-evt ext-evt finish) #f)]

  #:property
  [prop:input-port-evt (lambda (i)
                         ;; not atomic mode
                         (let ([i (->core-input-port i)])
                           (cond
                             [(core-port-closed? i)
                              always-evt]
                             [else
                              (define byte-ready (method core-input-port i byte-ready))
                              (cond
                                [(input-port? byte-ready)
                                 byte-ready]
                                [(method core-input-port i byte-ready-calls-user?)
                                 (user-byte-ready-evt i byte-ready)]
                                [else
                                 (poller-evt
                                  (poller
                                   (lambda (self poll-ctx)
                                     ;; atomic mode
                                     (define v (with-lock i
                                                 ;; a parallel thread may have closed the port
                                                 ;; since the check above
                                                 (or (core-port-closed? i)
                                                     (byte-ready i
                                                                 (lambda ()
                                                                   (schedule-info-did-work! (poll-ctx-sched-info poll-ctx)))))))
                                     (cond
                                       [(evt? v)
                                        (if (poll-ctx-poll? poll-ctx)
                                            ;; no wait, and `byte-ready` has just reported
                                            ;; that the port is not ready
                                            (values #f self)
                                            ;; the event can end a wait early, such as when
                                            ;; another port for the same fd is closed, so
                                            ;; check again
                                            (values #f (replace-evt v (lambda args self))))]
                                       [(eq? v #t)
                                        (values (list #t) #f)]
                                       [else
                                        (values #f self)]))))])])))])

;; Like the poller for `prop:input-port-evt`, but leaves atomic mode to
;; call `byte-ready`. The result is for a single `sync`, since it keeps
;; the state of that synchronization's polling.
(define (user-byte-ready-evt i byte-ready)
  ;; set when `byte-ready` has just reported that the port is not ready,
  ;; so the next poll completes this round without calling it again
  (define not-ready? #f)
  (poller-evt
   (poller
    (lambda (self poll-ctx)
      ;; atomic mode
      (cond
        [not-ready?
         (set! not-ready? #f)
         (values #f self)]
        [else
         (values #f
                 (delayed-poll
                  (lambda ()
                    ;; not atomic mode
                    (define v (with-lock i
                                ;; the port may have been closed since the check
                                ;; in `prop:input-port-evt`, and then its
                                ;; procedures must not be called
                                (or (core-port-closed? i)
                                    (byte-ready i
                                                (lambda ()
                                                  (schedule-info-did-work! (poll-ctx-sched-info poll-ctx)))))))
                    (cond
                      [(evt? v) v]
                      [(eq? v #t) always-evt]
                      [else
                       (set! not-ready? #t)
                       self]))))])))))

;; ----------------------------------------

(define empty-input-port
  (new core-input-port
       #:field
       [name 'empty]))
