#lang racket/base
;; Reads the default actions for the allocator's suspicious categories from their data file
;; (config/x86-diagnostics.rktd); x86/util/diag-policy.rkt has the check and the policy.
(require "../util/diag-policy.rkt")
(provide load-diagnostic-table)

;; path: the data file -> checked table ((category action description) ...)
(define (load-diagnostic-table path)
  (datum->diagnostic-table (call-with-input-file path (lambda (p) (let loop () (let ([d (read p)]) (if (eof-object? d) '() (cons d (loop)))))))))
