#lang racket/base
;; Reads the object-file formats of the x86-64 back end from their data file
;; (config/x86-object-formats.rktd); x86/util/object-format.rkt has the structure and the check.
(require racket/list "../util/object-format.rkt")
(provide load-x86-object-format (struct-out object-format))

;; path: the data file; name: the format asked for -> object-format
;; Every format of the file is checked, so a broken entry is reported whichever is asked for.
(define (load-x86-object-format path name)
  (define formats (map datum->object-format (call-with-input-file path (lambda (p) (let loop () (let ([d (read p)]) (if (eof-object? d) '() (cons d (loop)))))))))
  (let ([dup (check-duplicates (map object-format-name formats))]) (when dup (error 'x86-object-format "~a: ~a is defined twice" path dup)))
  (or (for/first ([f formats] #:when (eq? (object-format-name f) name)) f)
      (error 'x86-object-format "unknown object format ~a (known: ~a)" name (map object-format-name formats))))
