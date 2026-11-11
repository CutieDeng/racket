#lang racket

(require "../util/loader.rkt")   ; 纯定义 (P2b)

(require
 "../util/encode.rkt"
 (only-in racket/pvector
          pvector-empty
          pvector-cons-right)
 racket/match)

(provide
 syntax->encode-field
 enforce-32b?
 enforce-unique-encode-name?
 port->encode
 file->encode
 file->encodes)

(define (file->encode path)
  (call-with-input-file path
    (lambda (in) (port->encode in path))))

(define (file->encodes path [seen #f])
  (call-with-input-file path
    (lambda (in)
      (define enforce-unique-name? (enforce-unique-encode-name?))
      (define seen* (and enforce-unique-name?
                         (or seen (make-hash))))
      (let loop ([acc (pvector-empty)])
        (define stx (read-syntax path in))
        (if (eof-object? stx)
            acc
            (let ([enc (syntax->encode stx)])
              (define name (encode-name enc))
              (when (and enforce-unique-name? (hash-ref seen* name #f))
                (raise-syntax-error
                 'file->encodes
                 (format "duplicate encode name: ~a" name)
                 stx))
              (when enforce-unique-name?
                (hash-set! seen* name #t))
              (loop (pvector-cons-right acc enc))))))))
