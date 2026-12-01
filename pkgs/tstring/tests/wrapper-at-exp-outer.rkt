#lang at-exp tstring racket/base

;; at-exp outside tstring: the at-exp readtable is already installed
;; when the rewrite runs, and the rewrite follows its lexical rules.

(require rackunit)

(define x 3)

(check-equal? (list @list{a | b; "q} f"{x}") (list (list "a | b; \"q") "3"))
(check-equal? @list{n=@f"{x:>3}" f"{x}"} (list "n=" "  3" " f\"{x}\""))
