#lang racket/base

(require
 racket/port
 "source-transform.rkt"
 "source-location.rkt"
 "rewriting-port.rkt"
) ; end require

(provide
 read/tstring
 read-syntax/tstring
 read-interaction/tstring
 interaction-ready?/tstring
) ; end provide

(define (read/tstring in)
  (define v (read-syntax/tstring #f in))
  (if (syntax? v)
      (syntax->datum v)
      v
  ) ; end if
) ; end define read/tstring

(define (read-interaction/tstring source-name in)
  (flush-output)
  (parameterize ((read-accept-reader #t)
                 (read-accept-lang #f)
                ) ; end parameterize bindings
    (read-syntax/tstring source-name in)
  ) ; end parameterize
) ; end define read-interaction/tstring

;; Submit predicate for interactive editors (expeditor via
;; `drracket:submit-predicate`): #t when the buffered entry should be
;; handed to the reader, #f when more input is needed.
;;
;; Only two things mean "more input is needed": the template rewrite
;; stopped at the end of the entry inside a literal (`exn:fail:tstring-scan`
;; with `eof?`), or plain reading of the rewritten entry stops at eof.
;; Any other rewrite error (`F"x"`, `f'x'`) cannot be repaired by more
;; input, so the entry is submitted and the reader reports the error.
(define (interaction-ready?/tstring in [whitespace-after? #t])
  (define source (port->string in))
  (define transformed
    (with-handlers ((exn:fail:tstring-scan?
                     (lambda (exn)
                       (if (exn:fail:tstring-scan-eof? exn)
                           'need-more
                           'error
                       ) ; end if
                     ) ; end lambda
                    )
                   ) ; end handlers
      (transform-template-prefixes source)
    ) ; end with-handlers
  ) ; end define transformed
  (cond
    ((eq? transformed 'need-more)
     #f
    ) ; end incomplete literal
    ((eq? transformed 'error)
     #t
    ) ; end error to report
    (else
     (define transformed-in (open-input-string transformed))
     (parameterize ((read-accept-reader #t)
                    (read-accept-lang #f)
                   ) ; end parameterize bindings
       (let loop ((first? #t))
         (define status
           (with-handlers ((exn:fail:read:eof?
                            (lambda (exn) 'need-more)
                           )
                           (exn:fail:read?
                            (lambda (exn) 'ready)
                           )
                          ) ; end handlers
             (if (eof-object? (read transformed-in))
                 'eof
                 'ready
             ) ; end if
           ) ; end with-handlers
         ) ; end define status
         (case status
           ((eof) (not first?))
           ((need-more) #f)
           (else (loop #f))
         ) ; end case
       ) ; end let loop
     ) ; end parameterize
    ) ; end transformed source
  ) ; end cond
) ; end define interaction-ready?/tstring


;; ----------------------------------------------------------------
;; Reading one interaction

;; Reads one datum and consumes exactly the characters it took.
;;
;; The reader reads a port that hands out the rewritten text of `in`
;; as it arrives (see "rewriting-port.rkt").  Outside template
;; literals that text is `in`'s own text, so where the datum ends,
;; when the read waits for more input and which read error comes
;; first are decided by the reader itself, as on `in`.  Afterwards
;; `in` is advanced past the characters behind the bytes the reader
;; took.
;;
;; On a read error the characters the reader took are dropped (at
;; least one).  On a rewrite error (`F"x"`), which the reader meets
;; when it reaches the lexeme that has it, the rest of that line is
;; dropped too, as much of it as has arrived.
(define (read-syntax/tstring source-name in)
  (unless (input-port? in)
    (raise-argument-error 'read-syntax/tstring "input-port?" in)
  ) ; end unless input port
  (define-values (start-line start-column start-position)
    (port-source-start in)
  ) ; end define-values
  (define-values (port rewriter)
    (open-rewriting-input-port source-name in start-line start-column start-position)
  ) ; end define-values
  (define value
    (dynamic-wind
     void
     (lambda ()
       (with-handlers ((exn:fail?
                        (lambda (exn)
                          (consume-chars in
                                         (if (rewriting-port-error? rewriter exn)
                                             (rewriting-port-error-end rewriter)
                                             (max 1 (rewriting-port-consumed rewriter))
                                         ) ; end if
                          ) ; end consume-chars
                          (raise exn)
                        ) ; end lambda
                       )
                      ) ; end handlers
         (read-syntax source-name port)
       ) ; end with-handlers
     ) ; end lambda
     (lambda ()
       ;; a read that ends early (a break) may leave a thread waiting
       ;; for input
       (rewriting-port-close! rewriter)
     ) ; end lambda
    ) ; end dynamic-wind
  ) ; end define value
  (consume-chars in (rewriting-port-consumed rewriter))
  value
) ; end define read-syntax/tstring

(define (consume-chars in count)
  (when (positive? count)
    (read-string count in)
  ) ; end when
) ; end define consume-chars
