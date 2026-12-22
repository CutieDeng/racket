#lang racket/base
;; The exception the util layer raises for a peer's malformed or over-limit message. status is the
;; response a server sends before closing the connection; kind names the cause for statistics and
;; logs. After this exception the connection's framing is lost and it must close.

(provide (struct-out exn:fail:http)
         raise-http-error
         catch)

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

(struct caught (exn)
  #:authentic #:sealed)

(define (raise-http-error status kind fmt . args)
  (raise (exn:fail:http (format "HTTP ~a ~a: ~a" status kind (apply format fmt args))
                        (current-continuation-marks) status kind)))
