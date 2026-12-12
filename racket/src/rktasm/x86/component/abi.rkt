#lang racket/base
;; Reads the calling conventions of the x86-64 back end from their data file
;; (config/x86-abi.rktd); x86/util/abi.rkt has the structure and the check.
(require racket/list "../util/abi.rkt")
(provide load-x86-abi (struct-out abi))

;; path: the data file; name: the convention asked for -> abi
;; Every convention of the file is checked, so a broken entry is reported whichever is asked for.
(define (load-x86-abi path name)
  (define abis (map datum->abi (call-with-input-file path (lambda (p) (let loop () (let ([d (read p)]) (if (eof-object? d) '() (cons d (loop)))))))))
  (let ([dup (check-duplicates (map abi-name abis))]) (when dup (error 'x86-abi "~a: ~a is defined twice" path dup)))
  (or (for/first ([a abis] #:when (eq? (abi-name a) name)) a)
      (error 'x86-abi "unknown calling convention ~a (known: ~a)" name (map abi-name abis))))
