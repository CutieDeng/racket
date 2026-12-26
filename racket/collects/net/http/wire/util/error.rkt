#lang racket/base
;; The exception the util layer raises for a peer's malformed or over-limit message. status is the
;; response a server sends before closing the connection; kind names the cause for statistics and
;; logs. After this exception the connection's framing is lost and it must close.
;;
;; attempt is how the server calls the application's procedures: a handler, content, a clock, a log.

(provide (struct-out exn:fail:http)
         raise-http-error
         catch
         attempt
         attempt/current
         shown
         raised-text)

;; status: 400, 413, 414, 431, 501 or 505; kind: symbol
(struct exn:fail:http exn:fail (status kind))

;; (catch pred handler body ...): (with-handlers ([pred handler]) body ...) for a body of one value,
;; at about half the cost on the path where nothing is raised (a with-handlers costs some 1,100
;; instructions; README, "H10"). As with with-handlers, handler runs after the escape.
(define-syntax-rule (catch pred handler body ...)
  (let ([r (let/ec k
             (call-with-exception-handler
              (lambda (x) (if (pred x) (k (caught x)) x))
              (lambda () body ...)))])
    (if (caught? r) (handler (caught-exn r)) r)))

;; (attempt handler body ...): the value of body ..., or (handler x) when the application's code in it does
;; not return one value. x is what it raised, or an exn:fail when it escaped to the default continuation
;; prompt, which would otherwise end the connection's thread or an event loop. As with catch, handler runs
;; after the escape. A break is not for the handler: it goes on as without attempt.
(define-syntax-rule (attempt handler body ...) (attempt/current #t handler body ...))

;; attempt for a body that does one thing after another, each of them in a default continuation prompt of its
;; own that aborts again to the next one. current: an expression whose value (by eq?) tells what it is doing.
;; A break that something took in the end counts only while current has the value that it had then: an escape
;; at another value is not the break's.
(define-syntax-rule (attempt/current current handler body ...)
  (let ([r (call-application (lambda () (let ([v (let () body ...)]) v)) (lambda () current))])
    (if (caught? r) (handler (caught-exn r)) r)))

(define no-break (string->uninterned-symbol "no-break"))

(define (call-application thunk current)
  ;; the value of current when a break got here that nothing in thunk took: then the default error escape
  ;; follows, and is the break's
  (define broken no-break)
  (let/ec k
    (call-with-continuation-prompt
     (lambda ()
       (call-with-exception-handler
        (lambda (x)
          (cond
            [(exn:break? x) (set! broken (current)) x]
            [else (k (caught x))]))
        thunk))
     (default-continuation-prompt-tag)
     (lambda args
       (if (eq? broken (current))
           (apply abort-current-continuation (default-continuation-prompt-tag) args)
           (caught (exn:fail "escaped to the default continuation prompt" (current-continuation-marks))))))))

(struct caught (exn)
  #:authentic #:sealed)

;; v as text for the log; an application's printing procedure may fail
(define (shown v)
  (attempt (lambda (x) "a value that cannot be printed") (format "~e" v)))

;; what the application's code raised, an exception or any other value, as the end of a log message
(define (raised-text x)
  (if (exn? x) (format "failed: ~a" (exn-message x)) (format "raised ~a" (shown x))))

(define (raise-http-error status kind fmt . args)
  (raise (exn:fail:http (format "HTTP ~a ~a: ~a" status kind (apply format fmt args))
                        (current-continuation-marks) status kind)))
