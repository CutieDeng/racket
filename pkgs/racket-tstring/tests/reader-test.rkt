#lang racket/base

(require
 rackunit
 "../main.rkt"
 "reader-basic.rkt"
 "reader-nesting.rkt"
) ; end require

(check-equal? rendered "hello Alice")
(check-true (template? template-value))
(check-equal? (interpolation-value (car (template-interpolations template-value))) "Alice")
(check-equal? (interpolation-format-spec (car (template-interpolations template-value))) #f)
(check-equal? (interpolation-conversion (car (template-interpolations template-value))) "")
(check-equal? formatted-rendered "002")
(check-equal? converted-rendered "\"hi\"")
(check-true (template? formatted-template))
(check-equal? (interpolation-value (car (template-interpolations formatted-template))) "Alice")
(check-equal? (interpolation-format-spec (car (template-interpolations formatted-template))) ">8s")
(check-equal? (interpolation-conversion (car (template-interpolations formatted-template))) "r")
(check-equal? ordinary-string "f\"not a template\"")
(check-equal? nested-rendered "outer inner 1")
(check-true (template? nested-template))
(check-true (template? (interpolation-value (car (template-interpolations nested-template)))))
(check-equal? expression-nested-rendered "a1b")
(check-equal? string-brace-rendered "}x")

;; an interpolation is unescaped once, not twice
(check-equal? escaped-string-length "2")
(check-equal? escaped-quotes "say \"hi\"!")
(check-equal? quote-in-string-list "(a\" b c)")
(check-equal? character-literals "(a x } \" n \\ \n)")
(check-equal? regexp-literal "#t")

;; tokens the rewrite must skip
(check-equal? top-level-tokens
              (list #\" #\; '|a;b| (string->symbol "a\"b") (string->symbol "f\"x\"") "x")
) ; end check-equal?
(check-equal? here-string "say f\"{1}\" and t\"x{")
(check-equal? datum-comment-in-interpolation "1")
(check-equal? escaped-fill "\t\t7")
(check-equal? after-top-level-tokens "3")

;; each interpolation expression has its own source location
(let ((locations
       (map (lambda (interpolation)
              (define stx (interpolation-syntax interpolation))
              (list (syntax-column stx) (syntax-span stx))
            ) ; end lambda
            (template-interpolations located-template)
       ) ; end map
      ))
  (check-equal? locations '((34 4) (41 24) (68 10)))
) ; end let interpolation locations

;; with an escape in the literal the offsets are not known exactly:
;; the expression keeps the location of the whole template
(let ((stx (interpolation-syntax (car (template-interpolations escaped-template)))))
  (check-equal? (list (syntax-column stx) (syntax-span stx)) '(25 12))
) ; end let escaped template location

(check-equal? escaped-spec-start (list "5" "    5" "00005" "5" "****5"))
(check-equal? odd-fill-characters (list "||||5" ";;;;5" "\"\"\"\"5" "####5"))

(check-equal? quoted-keywords (list "#:size" "#:data" "#:b" "   #:x" "(#:size)" "  #t"))
