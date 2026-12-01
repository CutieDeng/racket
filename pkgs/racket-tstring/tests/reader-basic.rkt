#lang reader "../lang/reader.rkt"

(provide
 rendered
 template-value
 formatted-rendered
 converted-rendered
 formatted-template
 ordinary-string
 escaped-string-length
 escaped-quotes
 quote-in-string-list
 character-literals
 regexp-literal
 top-level-tokens
 here-string
 datum-comment-in-interpolation
 escaped-fill
 after-top-level-tokens
 located-template
 escaped-template
 escaped-spec-start
 odd-fill-characters
 quoted-keywords
) ; end provide

(define name "Alice")
(define rendered f"hello {name}")
(define template-value t"hello {name}")
(define formatted-rendered f"{2:03d}")
(define converted-rendered f"{"hi"!r}")
(define formatted-template t"{name!r:>8s}")
(define ordinary-string "f\"not a template\"")

;; Text inside an interpolation is Racket source and goes through the
;; string reader once, like the same expression outside a template.
(define escaped-string-length f"{(string-length "\\n")}")
(define escaped-quotes f"{(string-append "say \"hi\"" "!")}")
(define quote-in-string-list f"{(list "a\"" 'b "c")}")
(define character-literals f"{(list #\a #\x #\} #\" #\n #\\ #\newline)}")
(define regexp-literal f"{(regexp-match? #rx"a\\.b" "a.b")}")

;; Character literals, |...| symbols and here strings outside a
;; template are skipped as whole tokens: the quote, semicolon and
;; template prefix inside them do not start anything.
(define top-level-tokens
  (list #\" #\; '|a;b| '|a"b| '|f"x"| f"x")
) ; end define top-level-tokens
(define here-string #<<EOF
say f"{1}" and t"x{
EOF
) ; end define here-string
(define datum-comment-in-interpolation f"{1 #;(2 "}") #;f"{0}" }")
(define escaped-fill f"{7:\t>3}")
(define after-top-level-tokens f"{(+ 1 2)}")

;; columns matter here: reader-test.rkt checks them
(define located-template t"hello {name} {(string-append name "b")} {f"n{name}"}")
(define escaped-template t"a\n{name}")

;; the first character of a suffix written as a string escape
(define escaped-spec-start
  (list f"{5:\x64}" f"{5:\u003e5}" f"{5:\60\65d}" f"{5!\x72}" f"{5:\x2a>5}")
) ; end define escaped-spec-start
;; a format spec is text, not Racket code
(define odd-fill-characters
  (list f"{5:|>5}" f"{5:;>5}" f"{5:\">5}" f"{5:#>5}")
) ; end define odd-fill-characters

(define quoted-keywords
  (list f"{'#:size}" f"{'#:data}" f"{'#:b}" f"{'#:x:>6}" f"{(list '#:size)}" f"{#t:>4}")
) ; end define quoted-keywords
