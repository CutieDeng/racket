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
 port->encode
 file->encode
 file->encodes)

(define (file->encode path)
  (call-with-input-file path
    (lambda (in) (port->encode in path))))

(define (file->encodes path [seen #f])
  (call-with-input-file path
    (lambda (in)
      ;; 编码名必须唯一 (seen: 跨文件共用的已见表)
      (define seen* (or seen (make-hash)))
      (let loop ([acc (pvector-empty)])
        (define stx (read-syntax path in))
        (if (eof-object? stx)
            acc
            (let ([enc (syntax->encode stx)])
              (define name (encode-name enc))
              (when (hash-ref seen* name #f)
                (raise-syntax-error
                 'file->encodes
                 (format "duplicate encode name: ~a" name)
                 stx))
              (hash-set! seen* name #t)
              (loop (pvector-cons-right acc enc))))))))
