#lang tstring at-exp racket

(require rackunit)

(define name "Alice")

(check-equal? f"hello {name}" "hello Alice")
(check-equal? @string-append{hi} "hi")

;; A text body is text: `|`, `;` and `"` in it start nothing, and a
;; template after it is still rewritten.
(define x 3)
(check-equal? (list @list{a | b} f"{x}") (list (list "a | b") "3"))
(check-equal? (list @list{it's; "quoted} f"{x}") (list (list "it's; \"quoted") "3"))
(check-equal? (list @list|{a } b}| f"{x}") (list (list "a } b") "3"))
;; a template written in a text body is text; an @-escape is code
(check-equal? @list{a f"{x}" b} (list "a f\"{x}\" b"))
(check-equal? @list{x = @f"{x:>3}" | @(string-append f"{x}" "!")}
              (list "x = " "  3" " | " "3!")
) ; end check-equal?
(check-equal? @string-append[f"{x}" "-"]{t | u} "3-t | u")
