#lang racket

;; 由 encode/component/loader.rkt 拆出的纯定义 (docs/design-structure.md P2b);
;; 组件 require 本文件并再导出

(require "encode.rkt"
         (only-in racket/pvector pvector-empty pvector-cons-right)
         racket/match)

(provide raise-or-error
         unwrap-quote
         syntax->encode-field
         enforce-32b?
         enforce-unique-encode-name?)


(define (raise-or-error who msg v stx enc-stx)
  (define msg*
    (if stx
        (format "~a; sub: ~s" msg (syntax->datum stx))
        msg))
  (if enc-stx
      (raise-syntax-error who msg* enc-stx)
      (if stx
          (raise-syntax-error who msg* stx)
          (error who msg* v))))

(define (assert-field-name! v [stx #f] [enc-stx #f])
  (cond
    [(string? v) v]
    [(eq? v #f) #f]
    [(symbol? v)
     (if (eq? v '_) #f (symbol->string v))]
    [else (raise-or-error 'syntax->encode-field "invalid field name" v stx enc-stx)]))

(define (unwrap-quote v)
  (if (and (pair? v) (eq? (car v) 'quote)
           (pair? (cdr v)) (null? (cddr v)))
      (cadr v)
      v))

(define (syntax->encode-field stx [hi #f] [enc-stx #f])
  (define v (syntax->datum stx))
  (match v
    [(list name len lo hi*)
      (unless (= len (- hi* lo))
        (raise-or-error 'syntax->encode-field "len must equal hi - lo" v stx enc-stx))
      (encode-field (assert-field-name! name stx enc-stx) len lo hi*)]
    [(list name len)
      (unless hi
        (raise-or-error 'syntax->encode-field "missing hi for field" v stx enc-stx))
      (define lo (- hi len))
      (encode-field (assert-field-name! name stx enc-stx) len lo hi)]
    [(cons name len)
      (unless hi
        (raise-or-error 'syntax->encode-field "missing hi for field" v stx enc-stx))
      (define lo (- hi len))
      (encode-field (assert-field-name! name stx enc-stx) len lo hi)]
    [_ (raise-or-error 'syntax->encode-field "invalid field" v stx enc-stx)]))

(define enforce-32b? (make-parameter #t))
(define enforce-unique-encode-name? (make-parameter #t))
