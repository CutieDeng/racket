#lang racket/base
;; The exception the util layer raises for a peer's malformed or over-limit message. status is the
;; response a server sends before closing the connection; kind names the cause for statistics and
;; logs. After this exception the connection's framing is lost and it must close.

(provide (struct-out exn:fail:http)
         raise-http-error)

;; status: 400, 413, 414, 431, 501 or 505; kind: symbol
(struct exn:fail:http exn:fail (status kind))

(define (raise-http-error status kind fmt . args)
  (raise (exn:fail:http (format "HTTP ~a ~a: ~a" status kind (apply format fmt args))
                        (current-continuation-marks) status kind)))
