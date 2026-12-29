#lang racket/base
;; Configuration structs from one table: each field with its default value and its check. The table
;; is the only place where the fields are listed, so a field cannot be left out of the constructor or
;; be checked under another field's name.
;;
;;   (define-config name make-name default-name
;;     [field default check] ...)
;;
;; defines the transparent struct `name`, (make-name #:field v ...), which raises when a value does
;; not pass its check, and default-name, made with the defaults. A check is a (cons predicate text);
;; the text describes the values that pass.

(require (for-syntax racket/base))

(provide define-config
         positive-integer
         positive-real
         positive-real/false
         positive-integer/false)

(define-syntax (define-config stx)
  (syntax-case stx ()
    [(_ name make-name default-name [field default check] ...)
     (with-syntax ([(arg ...)
                    (apply append
                           (for/list ([f (syntax->list #'(field ...))] [d (syntax->list #'(default ...))])
                             (list (datum->syntax f (string->keyword (symbol->string (syntax-e f))) f)
                                   #`[#,f #,d])))])
       #'(begin
           (struct name (field ...) #:transparent
             #:sealed)
           (define (make-name arg ...)
             (check-field 'make-name 'field field check) ...
             (name field ...))
           (define default-name (make-name))))]))

(define (check-field who field v check)
  (unless ((car check) v) (raise-argument-error who (format "~a: ~a" field (cdr check)) v)))

(define (positive-real? v) (and (real? v) (positive? v)))

(define positive-integer (cons exact-positive-integer? "exact-positive-integer?"))
(define positive-real (cons positive-real? "positive real"))
(define positive-real/false (cons (lambda (v) (or (not v) (positive-real? v))) "(or/c #f positive real)"))
(define positive-integer/false
  (cons (lambda (v) (or (not v) (exact-positive-integer? v))) "(or/c #f exact-positive-integer?)"))
