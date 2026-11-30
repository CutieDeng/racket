#lang racket/base

(require
 rackunit
 "../private/source-transform.rkt"
 "../private/source-location.rkt"
) ; end require

(check-equal? (transform-template-prefixes "f\"x\"") "(#%tstring-fpl \"x\")")
(check-equal? (transform-template-prefixes "t\"x\"") "(#%tstring-tpl \"x\")")
(check-equal? (transform-template-prefixes "ft\"x\"") "ft\"x\"")
(check-equal? (transform-template-prefixes "tf\"x\"") "tf\"x\"")
(check-equal? (transform-template-prefixes "#; f\"x\" \"y\"")
              "#; (#%tstring-fpl \"x\") \"y\""
) ; end check-equal?
(check-equal? (transform-template-prefixes "#; 1 f\"x\"")
              "#; 1 (#%tstring-fpl \"x\")"
) ; end check-equal?
(check-equal? (transform-template-prefixes "#; 'f\"x\" \"y\"")
              "#; '(#%tstring-fpl \"x\") \"y\""
) ; end check-equal?

(check-exn exn:fail? (lambda () (transform-template-prefixes "F\"x\"")))
(check-exn exn:fail? (lambda () (transform-template-prefixes "T\"x\"")))
(check-exn exn:fail? (lambda () (transform-template-prefixes "f'x'")))
(check-exn exn:fail? (lambda () (transform-template-prefixes "f\"\"\"x\"\"\"")))
(check-exn exn:fail? (lambda () (transform-template-prefixes "fr\"x\\ny\"")))
(check-exn exn:fail? (lambda () (transform-template-prefixes "rf\"x\\ny\"")))

(define-values (content end-index)
  (find-template-literal-content "f\"hello {name}\" rest" 0)
) ; end define-values

(check-equal? content "hello {name}")
(check-equal? end-index 15)

;; ---- scan cost ----

(define (finishes-within? seconds thunk)
  (define worker (thread thunk))
  (define done? (and (sync/timeout seconds worker) #t))
  (unless done?
    (kill-thread worker)
  ) ; end unless done
  done?
) ; end define finishes-within?

;; `#;` is copied as two characters.  Finding its end by rewriting the
;; rest of the source took time 2^n for n datum comments (n = 22 took
;; 14 s); 2000 of them must be immediate.
(let ((source (apply string-append
                     (for/list ((i (in-range 2000)))
                       (format "#;(skip ~a) (keep ~a)\n" i i)
                     ) ; end for/list
              ) ; end apply
      ))
  (define result #f)
  (check-true (finishes-within? 20
                                (lambda ()
                                  (set! result (transform-template-prefixes source))
                                ) ; end lambda
              ) ; end finishes-within?
  ) ; end check-true
  (check-equal? result source)
) ; end let many datum comments

;; A nested template is scanned once per enclosing scan, also through
;; the `template-prefix-at?` + `find-template-literal-end` pair (which
;; took time 2^depth: depth 20 took 88 ms).
(let ((source (let loop ((depth 200))
                (if (zero? depth)
                    "1"
                    (string-append "f\"{" (loop (sub1 depth)) "}\"")
                ) ; end if
              ) ; end let loop
      ))
  (check-true (finishes-within? 20
                                (lambda ()
                                  (transform-template-prefixes source)
                                ) ; end lambda
              ) ; end finishes-within?
  ) ; end check-true
  (check-true (finishes-within? 20
                                (lambda ()
                                  (let loop ((index 0))
                                    (when (and (< index (string-length source))
                                               (template-prefix-at? source index)
                                          ) ; end and
                                      (find-template-literal-end source index)
                                      (loop (+ index 3))
                                    ) ; end when
                                  ) ; end let loop
                                ) ; end lambda
              ) ; end finishes-within?
  ) ; end check-true
) ; end let nested templates

;; ---- tokens that are copied unchanged ----

(for ((source (in-list (list "(write #\\\")"
                             "(list #\\; 1) ; c"
                             "(list #\\f\"x\")"
                             "'|a\"b|"
                             "'|a;b| 1"
                             "'|\\| \"s\""
                             "a\\\"b"
                             "a#|b|#c \"s\""
                             "#<<EOF\nsay f\"{1}\" and t\"x{\nEOF\n"
                             "#!/bin/sh \"\n#| f\"{ |#"
                             "#| f\"{ |# 1"
                       ) ; end list
              ) ; end in-list
     ))
  (check-equal? (transform-template-prefixes source) source)
) ; end for unchanged tokens

(check-equal? (transform-template-prefixes "(list #\\; f\"x\")")
              "(list #\\; (#%tstring-fpl \"x\"))"
) ; end check-equal?
(check-equal? (transform-template-prefixes "(list #\\\" f\"x\")")
              "(list #\\\" (#%tstring-fpl \"x\"))"
) ; end check-equal?
(check-equal? (transform-template-prefixes "(list '|a;b| f\"x\")")
              "(list '|a;b| (#%tstring-fpl \"x\"))"
) ; end check-equal?
(check-equal? (transform-template-prefixes "(list '|a\"b| f\"x\")")
              "(list '|a\"b| (#%tstring-fpl \"x\"))"
) ; end check-equal?
(check-equal? (transform-template-prefixes "#;f\"x\" 1")
              "#;(#%tstring-fpl \"x\") 1"
) ; end check-equal?
(check-equal? (transform-template-prefixes "f\"{1 #;(2)}\"")
              "(#%tstring-fpl \"{1 #;(2)}\")"
) ; end check-equal?

;; ---- one level of string escaping ----

;; The string the macro receives for `f"<content>"`.
(define (macro-string content)
  (cadr (read (open-input-string
               (transform-template-prefixes (string-append "f\"" content "\""))
              ) ; end open-input-string
        ) ; end read
  ) ; end cadr
) ; end define macro-string

;; an interpolation expression reaches the macro character for character
(for ((content (in-list (list "{(string-length \"\\\\n\")}"
                              "{(string-append \"say \\\"hi\\\"\" \"!\")}"
                              "{(list #\\a #\\x #\\} #\\\" #\\n #\\\\)}"
                              "{(regexp-match? #rx\"a\\\\.b\" \"a.b\")}"
                              "{f\"{(string-length \"\\\\n\")}\"}"
                              "{'|a\\b|}"
                        ) ; end list
               ) ; end in-list
     ))
  (check-equal? (macro-string content) content)
) ; end for verbatim interpolations

;; static text and format specs are string-literal text: escapes apply
(check-equal? (macro-string "a\\n{x}\\t") "a\n{x}\t")
(check-equal? (macro-string "{x:\\t>5}") "{x:\t>5}")
(check-equal? (macro-string "{x!r:\\u00b7^9}") "{x!r:\u00b7^9}")
;; a field nested in a format spec is an expression again
(check-equal? (macro-string "{x:>{(string-length \"\\\\n\")}}")
              "{x:>{(string-length \"\\\\n\")}}"
) ; end check-equal?

;; ---- error classification ----

(define (scan-error-of source)
  (with-handlers ((exn:fail:tstring-scan? values))
    (transform-template-prefixes source)
    #f
  ) ; end with-handlers
) ; end define scan-error-of

;; the input ended inside a literal: more input could complete it
(for ((case (in-list '(("f\"abc" 0)
                       ("(list \"abc" 6)
                       ("f\"a{b" 4)
                       ("#<<EOF\nabc" 0)
                      ) ; end quote
            ) ; end in-list
     ))
  (define exn (scan-error-of (car case)))
  (check-true (exn:fail:tstring-scan? exn))
  (check-true (exn:fail:tstring-scan-eof? exn))
  (check-equal? (exn:fail:tstring-scan-index exn) (cadr case))
) ; end for incomplete input

;; no later input makes these valid
(for ((case (in-list '(("(list F\"x\")" 6)
                       ("(map f'(1 2))" 5)
                       ("rf\"x\"" 0)
                       ("f\"\"\"x\"\"\"" 0)
                      ) ; end quote
            ) ; end in-list
     ))
  (define exn (scan-error-of (car case)))
  (check-true (exn:fail:tstring-scan? exn))
  (check-false (exn:fail:tstring-scan-eof? exn))
  (check-equal? (exn:fail:tstring-scan-index exn) (cadr case))
) ; end for definite errors

;; ---- locations ----

;; `make-source-locator` counts like a line-counting port
(let* ((source "a\tb\r\nc\rd\n\u03BBe\n\n x")
       (locate (make-source-locator source 3 5 17))
       (in (open-input-string source))
      ) ; end let* bindings
  (port-count-lines! in)
  (set-port-next-location! in 3 5 17)
  (for ((index (in-range (add1 (string-length source)))))
    (define-values (line column position) (port-next-location in))
    (define-values (located-line located-column located-position) (locate index))
    (check-equal? (list located-line located-column located-position)
                  (list line column position)
    ) ; end check-equal?
    (read-char in)
  ) ; end for
) ; end let locator

;; syntax read from the rewritten text is located in the source text
(let* ((source "(a f\"\u03BB{x}\" bc)\n(d f\"q\")")
       (locate (make-source-locator source 1 0 1))
      ) ; end let* bindings
  (define-values (transformed consumed ends)
    (transform-template-prefixes/locations source)
  ) ; end define-values
  (define-values (in consumed-bytes)
    (open-transformed-input-port 'test transformed ends locate)
  ) ; end define-values
  (define (location stx)
    (list (syntax-line stx) (syntax-column stx) (syntax-position stx) (syntax-span stx))
  ) ; end define location
  (define first-form (syntax->list (read-syntax 'test in)))
  ;; all of the first form has been read: its 14 characters are consumed
  (check-equal? (vector-ref consumed (consumed-bytes)) 14)
  (define second-form (syntax->list (read-syntax 'test in)))
  (check-equal? (location (cadr first-form)) (list 1 3 4 7))
  (check-equal? (location (car (syntax->list (cadr first-form)))) (list 1 3 4 1))
  (check-equal? (location (cadr (syntax->list (cadr first-form)))) (list 1 4 5 6))
  (check-equal? (location (caddr first-form)) (list 1 11 12 2))
  (check-equal? (location (car second-form)) (list 2 1 17 1))
  (check-equal? (location (cadr second-form)) (list 2 3 19 4))
) ; end let located port

;; ---- cost of nesting and of suffix candidates ----

(define (repeat-string text count)
  (apply string-append (for/list ((_i (in-range count))) text))
) ; end define repeat-string

;; fields nested in format specs: each level used to copy the rest of
;; the text (16000 levels: 6.3 s and 2.3 GB)
(let ((source (string-append "f\"{x"
                             (repeat-string ":{x" 40000)
                             (repeat-string "}" 40000)
                             "}\""
              ) ; end string-append
      ))
  (define result #f)
  (check-true (finishes-within? 20
                                (lambda ()
                                  (set! result (transform-template-prefixes source))
                                ) ; end lambda
              ) ; end finishes-within?
  ) ; end check-true
  (check-equal? (and result (string-length result))
                (+ (string-length source) 15)
  ) ; end check-equal?
) ; end let nested format fields

;; nested templates with a format spec at every level
(let ((source (string-append (repeat-string "f\"{" 20000)
                             "1"
                             (repeat-string ":>5}\"" 20000)
              ) ; end string-append
      ))
  (check-true (finishes-within? 20
                                (lambda ()
                                  (transform-template-prefixes source)
                                ) ; end lambda
              ) ; end finishes-within?
  ) ; end check-true
) ; end let nested templates with specs

;; n places where a suffix could start but does not: each is decided
;; in constant time (16000 of them used to take more than 15 s)
(for ((candidate (in-list '(":d" "!s"))))
  (define source
    (string-append "f\"{a b" (repeat-string candidate 60000) "}\"")
  ) ; end define source
  (check-true (finishes-within? 20
                                (lambda ()
                                  (transform-template-prefixes source)
                                ) ; end lambda
              ) ; end finishes-within?
  ) ; end check-true
) ; end for suffix candidates

;; ---- where the suffix starts ----

(check-equal? (find-explicit-suffix-index "value:>5") 5)
(check-equal? (find-explicit-suffix-index "(f x) :>5") 6)
(check-equal? (find-explicit-suffix-index "\"hi\"!r") 4)
(check-equal? (find-explicit-suffix-index "#rx\"a\":>5") 6)
(check-equal? (find-explicit-suffix-index "#(1 2):>5") 6)
(check-equal? (find-explicit-suffix-index "#'x:>5") 3)
(check-equal? (find-explicit-suffix-index "'a:>5") 2)
(check-equal? (find-explicit-suffix-index "#;a:d 7:03d") 7)
(check-equal? (find-explicit-suffix-index "7 #;a:d :03d") 8)
(check-equal? (find-explicit-suffix-index "a b:d") #f)
(check-equal? (find-explicit-suffix-index "(f a:d)") #f)
(check-equal? (find-explicit-suffix-index "' :d") #f)
(check-equal? (find-explicit-suffix-index "bang!") #f)
(check-equal? (find-explicit-suffix-index "|a:d|:>5") 5)

;; the suffix is text: these characters do not start Racket lexemes there
(for ((content (in-list (list "{x:|>5}" "{x:;>5}" "{x:#>5}" "{x:'>5}"))))
  (check-equal? (macro-string content) content)
) ; end for fill characters
(check-equal? (macro-string "{x:\\\">5}") "{x:\">5}")

;; a suffix whose first character is written as an escape
(check-equal? (macro-string "{x:\\x64}") "{x:d}")
(check-equal? (macro-string "{x:\\u003e5}") "{x:>5}")
(check-equal? (macro-string "{x:\\60\\65d}") "{x:05d}")
(check-equal? (macro-string "{x!\\x72}") "{x!r}")
;; not a suffix: the text stays an expression, character for character
(check-equal? (macro-string "{x:\\x71}") "{x:\\x71}")

;; ---- at-exp dialect ----

(define (at-exp-transform source)
  (transform-template-prefixes source #:dialect 'at-exp)
) ; end define at-exp-transform

;; text bodies are text: `|`, `;`, `"` in them start nothing, and a
;; template after the body is still rewritten
(check-equal? (at-exp-transform "(list @list{a | b} f\"{x}\")")
              "(list @list{a | b} (#%tstring-fpl \"{x}\"))"
) ; end check-equal?
(check-equal? (at-exp-transform "@list{it's; \"quoted} f\"{x}\"")
              "@list{it's; \"quoted} (#%tstring-fpl \"{x}\")"
) ; end check-equal?
(check-equal? (at-exp-transform "@list{a {nested | } b} f\"x\"")
              "@list{a {nested | } b} (#%tstring-fpl \"x\")"
) ; end check-equal?
;; a template written in a text body is text
(check-equal? (at-exp-transform "@list{a f\"{x}\" b}")
              "@list{a f\"{x}\" b}"
) ; end check-equal?
(check-equal? (at-exp-transform "@list|{a } f\"{x}\" b}| f\"y\"")
              "@list|{a } f\"{x}\" b}| (#%tstring-fpl \"y\")"
) ; end check-equal?
(check-equal? (at-exp-transform "@list|<<{a }| b}>>| f\"y\"")
              "@list|<<{a }| b}>>| (#%tstring-fpl \"y\")"
) ; end check-equal?
;; an @-escape in a text body is code again
(check-equal? (at-exp-transform "@list{n: @f\"{x}\" | @(add1 f\"{y}\") | @g[f\"z\"]{t f\"w\"}} f\"v\"")
              (string-append "@list{n: @(#%tstring-fpl \"{x}\") | @(add1 (#%tstring-fpl \"{y}\")) | "
                             "@g[(#%tstring-fpl \"z\")]{t f\"w\"}} (#%tstring-fpl \"v\")"
              ) ; end string-append
) ; end check-equal?
(check-equal? (at-exp-transform "@list|{a |@f\"x\" @f\"y\"}| f\"z\"")
              "@list|{a |@(#%tstring-fpl \"x\") @f\"y\"}| (#%tstring-fpl \"z\")"
) ; end check-equal?
;; the datum part and `@|...|` are code; `@;` comments are not
(check-equal? (at-exp-transform "@foo[f\"a\" #:k f\"b\"]{x | y} @|f\"c\"| f\"d\"")
              (string-append "@foo[(#%tstring-fpl \"a\") #:k (#%tstring-fpl \"b\")]{x | y} "
                             "@|(#%tstring-fpl \"c\")| (#%tstring-fpl \"d\")"
              ) ; end string-append
) ; end check-equal?
(check-equal? (at-exp-transform "@;{a | \" f\"x\"} f\"y\"\n@; | f\"x\"\nf\"z\"")
              "@;{a | \" f\"x\"} (#%tstring-fpl \"y\")\n@; | f\"x\"\n(#%tstring-fpl \"z\")"
) ; end check-equal?
;; a brace that does not directly follow an @-form head is a Racket brace
(check-equal? (at-exp-transform "@foo {f\"x\"}")
              "@foo {(#%tstring-fpl \"x\")}"
) ; end check-equal?
;; plain Racket text is the same in both dialects
(for ((source (in-list (list "(list '|a b| f\"x\" #\\@ \"@{\" a@b{c})"
                             "#| @{ |# f\"x\" ; @{\nf\"y\""
                       ) ; end list
              ) ; end in-list
     ))
  (check-equal? (at-exp-transform (car (list source)))
                (transform-template-prefixes source)
  ) ; end check-equal?
) ; end for plain text

;; ---- first datum of a growing text ----

(define (first-datum source)
  (define-values (status value) (scan-first-datum source initial-datum-scan-state))
  (list status (and (exact-integer? value) value))
) ; end define first-datum

(check-equal? (first-datum "(a b) (c") '(complete 5))
(check-equal? (first-datum "  \"s\"x") '(complete 5))
(check-equal? (first-datum "abc def") '(complete 3))
(check-equal? (first-datum "abc") '(incomplete #f))
(check-equal? (first-datum "f\"a{1}\" f\"{x") '(complete 7))
(check-equal? (first-datum "(display 1)\n(display f\"{x\n") '(complete 11))
(check-equal? (first-datum "'(a) b") '(complete 4))
(check-equal? (first-datum "#;(a) b c") '(complete 7))
(check-equal? (first-datum "#rx\"a\" b") '(complete 6))
(check-equal? (first-datum "#(1 2) b") '(complete 6))
(check-equal? (first-datum "#'(a) b") '(complete 5))
(check-equal? (first-datum ") x") '(complete 1))
(check-equal? (first-datum "; c\n  ") '(none #f))
(check-equal? (first-datum "(a\n \"b") '(incomplete #f))
(check-equal? (first-datum "f\"{x") '(incomplete #f))
(check-equal? (first-datum "#lang x") '(reader-directive 5))
(check-exn exn:fail:tstring-scan?
           (lambda ()
             (first-datum "(list F\"x\")")
           ) ; end lambda
) ; end check-exn
;; a scan resumed from a returned state gives the same answer
(let* ((whole "(list \"a b\"\n  f\"{(car x)}\" #| c |# 'd)\nrest")
       (expected (first-datum whole))
      ) ; end let* bindings
  (for ((cut (in-range (string-length whole))))
    (define-values (status state)
      (scan-first-datum (substring whole 0 cut) initial-datum-scan-state)
    ) ; end define-values
    (unless (eq? status 'complete)
      (define-values (resumed-status resumed-value) (scan-first-datum whole state))
      (check-equal? (list resumed-status resumed-value) expected)
    ) ; end unless complete
  ) ; end for
) ; end let resumed scan

;; ---- `#` tokens and the suffix ----

;; the character after a token's `#` is part of the token: a keyword
;; is not `#` plus a format spec
(for ((prefix (in-list (list "" "'" "`" "," ",@" "#'"))))
  (check-equal? (find-explicit-suffix-index (string-append prefix "#:size")) #f)
  (check-equal? (find-explicit-suffix-index (string-append prefix "#:data")) #f)
  (check-equal? (find-explicit-suffix-index (string-append prefix "#%app")) #f)
  ;; a later `:` in the same token still starts a suffix
  (check-equal? (find-explicit-suffix-index (string-append prefix "#:x:>6"))
                (+ (string-length prefix) 3)
  ) ; end check-equal?
  (for ((case (in-list '(("#t:>5" 2) ("#f!r" 2) ("#true:>5" 5) ("#e1.5:.2f" 5) ("#x1F:d" 4)
                         ("#\\::>3" 3) ("#rx\":\":>9" 6) ("#px\"a:b\"!r" 8) ("#\"a:b\":>9" 6)
                         ("#&x:>5" 3) ("#s(p 1:d):>9" 9) ("#hash((a . 1)):>20" 14)
                         ("#(1 :d):>9" 7) ("x:>5" 1)
                        ) ; end quote
              ) ; end in-list
       ))
    (check-equal? (find-explicit-suffix-index (string-append prefix (car case)))
                  (+ (string-length prefix) (cadr case))
    ) ; end check-equal?
  ) ; end for cases
) ; end for prefixes
(check-equal? (find-explicit-suffix-index "#'x:>5") 3)
(check-equal? (find-explicit-suffix-index "#,x:>5") 3)
(check-equal? (find-explicit-suffix-index "#!r") #f)

;; ---- positions on a port that does not count lines ----

;; such a port counts positions in bytes, and so does the locator
(let* ((source "λé x\n中 y")
       (locate (make-source-locator source #f #f 11))
       (in (open-input-string source))
      ) ; end let* bindings
  (for ((_skip (in-range 10)))
    (void)
  ) ; end for
  (define positions
    (for/list ((index (in-range (add1 (string-length source)))))
      (define-values (line column position) (locate index))
      (list line column position)
    ) ; end for/list
  ) ; end define positions
  ;; λ is 2 bytes, é 2, 中 3
  (check-equal? positions
                '((#f #f 11) (#f #f 13) (#f #f 15) (#f #f 16) (#f #f 17) (#f #f 18)
                  (#f #f 21) (#f #f 22) (#f #f 23))
  ) ; end check-equal?
  ;; the same offsets as the port itself reports
  (for ((index (in-range (add1 (string-length source)))))
    (define-values (line column position) (port-next-location in))
    (define-values (_line _column located) (locate index))
    (check-equal? (+ located -10) position)
    (read-char in)
  ) ; end for
) ; end let byte positions
