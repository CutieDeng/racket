#lang racket/base

(require
 rackunit
 "../main.rkt"
 (prefix-in base: "wrapper-racket-base.rkt")
 (prefix-in full: "wrapper-racket.rkt")
) ; end require

(check-equal? base:rendered "hello Alice")
(check-true (template? base:template-value))
(check-equal? (interpolation-value (car (template-interpolations base:template-value))) "Alice")
(check-equal? (interpolation-format-spec (car (template-interpolations base:template-value))) #f)
(check-equal? (interpolation-conversion (car (template-interpolations base:template-value))) "")
(check-equal? base:nested-rendered "outer inner Alice")

(check-equal? full:rendered "hello Alice")
(check-true (template? full:template-value))
(check-equal? (interpolation-value (car (template-interpolations full:template-value))) "Alice")

;; ---- source locations through the wrapper ----

(define (read-wrapper-module source)
  (define in (open-input-string source))
  (port-count-lines! in)
  (parameterize ((read-accept-reader #t)
                 (read-accept-lang #t)
                ) ; end parameterize bindings
    (read-syntax 'wrapper-test in)
  ) ; end parameterize
) ; end define read-wrapper-module

(define (find-identifier stx name)
  (let loop ((stx stx))
    (cond
      ((and (identifier? stx)
            (eq? (syntax-e stx) name)
       ) ; end and
       stx
      ) ; end found
      ((syntax->list stx)
       => (lambda (parts)
            (ormap loop parts)
          ) ; end lambda
      ) ; end list
      (else #f)
    ) ; end cond
  ) ; end let loop
) ; end define find-identifier

;; a form after a template keeps its own column and position
(let* ((line "(define after f\"aaaa{v}\") (define here2 2)")
       (column (caar (regexp-match-positions #rx"here2" line)))
       (module-stx (read-wrapper-module (string-append "#lang tstring racket/base\n" line "\n")))
       (here2 (find-identifier module-stx 'here2))
      ) ; end let* bindings
  (check-equal? (syntax-line here2) 2)
  (check-equal? (syntax-column here2) column)
  (check-equal? (syntax-position here2) (+ 26 column 1))
  (check-equal? (syntax-span here2) 5)
) ; end let location after a template

;; a rewrite error is a read error located at the offending literal
(let ((exn (with-handlers ((exn:fail:read? values))
             (read-wrapper-module "#lang tstring racket/base\n(list F\"x\")\n")
             #f
           ) ; end with-handlers
      ))
  (check-true (exn:fail:read? exn))
  (define loc (car (exn:fail:read-srclocs exn)))
  (check-equal? (list (srcloc-line loc) (srcloc-column loc)) (list 2 6))
) ; end let rewrite error location
