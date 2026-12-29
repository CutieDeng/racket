#lang racket/base

;; The error type of the TLS connection layer, and the conversion of raw
;; transport failures into it.

(provide (struct-out exn:tls)
         tls-error
         tls-alert
         with-transport-errors)

;; a subtype of `exn:fail:network` so that network-level retry logic
;; (e.g., `raco pkg`'s `call-with-network-retries`) treats TLS
;; failures as retryable, matching the OpenSSL-based `mzssl`; `alert` is
;; the TLS alert description for a failure that was an alert, else #f
(struct exn:tls exn:fail:network (alert) #:transparent)
(define (tls-error msg) (exn:tls msg (current-continuation-marks) #f))
(define (tls-alert code msg) (exn:tls (format "TLS alert: ~a (~a)" msg code) (current-continuation-marks) code))

;; report raw transport I/O errors as TLS (network) errors, so that
;; callers' network-retry logic applies to them as it did with the
;; OpenSSL-based `mzssl`
(define-syntax-rule (with-transport-errors body ...)
  (with-handlers ([(lambda (e) (and (exn:fail? e) (not (exn:fail:network? e))))
                   (lambda (e) (raise (tls-error (exn-message e))))])
    body ...))
