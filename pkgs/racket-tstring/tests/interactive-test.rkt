#lang racket/base

(require
 rackunit
 (only-in racket/port input-port-append)
 racket/interaction-info
 (only-in racket-tstring/private/read-syntax
          read/tstring
          read-syntax/tstring
          read-interaction/tstring
 ) ; end only-in
) ; end require

(dynamic-require 'racket/interactive/tstring #f)

;; `racket/interactive/tstring-reader` installs a shim that loads
;; `read-interaction/tstring` on the first interaction.
(check-eq? (object-name (current-read-interaction)) 'lazy-read-interaction)

;; The reader install must also advertise interaction info; otherwise
;; xrepl refuses to open expeditor (the read interaction is no longer
;; the boot default) and the REPL degrades to readline/plain mode.
(check-equal? (current-interaction-info)
              '#(racket-tstring/private/interaction-info
                 get-info
                 #f
               ) ; end info vector
) ; end check-equal? interaction info

(let ((info ((dynamic-require 'racket-tstring/private/interaction-info
                              'get-info
             ) ; end dynamic-require
             #f
            ) ; end get-info application
     )) ; end let bindings
  (define submit? (info 'drracket:submit-predicate #f))
  (check-true (procedure? submit?))
  (check-true (submit? (open-input-string "f\"done\"") #t))
  (check-false (submit? (open-input-string "f\"a") #t))
  (check-false (submit? (open-input-string "f\"a{(+ 1") #t))
  (check-true (submit? (open-input-string "f\"a\nb\"") #t))
  (check-false (submit? (open-input-string "") #t))
  (check-eq? (info 'color-lexer 'default) 'default)
) ; end let interaction info contents

(define read-interaction (current-read-interaction))

(define (read-datum in)
  (define v (read-interaction 'test in))
  (if (syntax? v)
      (syntax->datum v)
      v
  ) ; end if
) ; end define read-datum

(check-equal? (read/tstring (open-input-string "f\"hi\""))
              '(#%tstring-fpl "hi")
) ; end direct read/tstring

(let ((in (open-input-string "f\"hi\" 2\n")))
  (check-equal? (syntax->datum (read-syntax/tstring 'test in))
                '(#%tstring-fpl "hi")
  ) ; end check-equal?
  (check-equal? (syntax->datum (read-syntax/tstring 'test in)) 2)
) ; end let direct read-syntax/tstring

(let ((in (open-input-string "1 2\n")))
  (check-equal? (read-datum in) 1)
  (check-equal? (read-datum in) 2)
  (check-equal? (read-datum in) eof)
) ; end let same line

(let ((in (open-input-string "\n1\n")))
  (check-equal? (read-datum in) 1)
  (check-equal? (read-datum in) eof)
) ; end let leading blank line

(let ((in (open-input-string "; just a comment\n")))
  (check-equal? (read-datum in) eof)
) ; end let comment-only interaction

(let ((in (open-input-string "; just a comment\n1\n")))
  (check-equal? (read-datum in) 1)
  (check-equal? (read-datum in) eof)
) ; end let comment then interaction

(let ((in (open-input-string "1 (2)\n")))
  (check-equal? (read-datum in) 1)
  (check-equal? (read-datum in) '(2))
  (check-equal? (read-datum in) eof)
) ; end let continued interaction

(let ((in (open-input-string "1 (\n")))
  (check-equal? (read-datum in) 1)
  (check-exn exn:fail:read:eof?
             (lambda ()
               (read-datum in)
             ) ; end lambda
  ) ; end check-exn
  (check-equal? (read-datum in) eof)
) ; end let eof after incomplete interaction

(let ((in (open-input-string "(+ 1\n 2) 3\n")))
  (check-equal? (read-datum in) '(+ 1 2))
  (check-equal? (read-datum in) 3)
) ; end let multiline interaction

(let ((in (open-input-string "#\\a2\n")))
  (check-equal? (read-datum in) #\a)
  (check-equal? (read-datum in) 2)
) ; end let reader token boundary

(let ((in (open-input-string "#t2\n")))
  (check-exn exn:fail:read?
             (lambda ()
               (read-datum in)
             ) ; end lambda
  ) ; end check-exn
) ; end let reader token extension

(let ((in (open-input-string "#t2\n3\n")))
  (check-exn exn:fail:read?
             (lambda ()
               (read-datum in)
             ) ; end lambda
  ) ; end check-exn
  (check-equal? (read-datum in) 3)
) ; end let reader error consumes bad interaction

(let ((in (open-input-string "#reader racket/base 1\n")))
  (parameterize ((read-accept-reader #f)
                 (read-accept-lang #t)
                ) ; end parameterize bindings
    (check-equal? (read-datum in) 1)
    (check-equal? (read-datum in) eof)
  ) ; end parameterize
) ; end let read-accept-reader follows standard interaction

(let ((in (open-input-string "#lang racket/base\n")))
  (parameterize ((read-accept-lang #t))
    (check-exn (lambda (exn)
                 (and (exn:fail:read? exn)
                      (regexp-match? #rx"`#lang` not enabled"
                                     (exn-message exn)
                      ) ; end regexp-match?
                 ) ; end and
               ) ; end lambda
               (lambda ()
                 (read-datum in)
               ) ; end lambda
    ) ; end check-exn
    (check-equal? (read-datum in) 'racket/base)
  ) ; end parameterize
) ; end let read-accept-lang disabled for interaction

(let ((in (open-input-string "f\"hi\" 2\n")))
  (check-equal? (read-datum in) '(#%tstring-fpl "hi"))
  (check-equal? (read-datum in) 2)
) ; end let template string

(let ((in (open-input-string "#; f\"hi\" \"ok\"\n")))
  (check-equal? (read-datum in) "ok")
  (check-equal? (read-datum in) eof)
) ; end let datum-commented template string

(let ((in (open-input-string "#; 1 f\"hi\"\n")))
  (check-equal? (read-datum in) '(#%tstring-fpl "hi"))
  (check-equal? (read-datum in) eof)
) ; end let template string after datum comment

(let ((in (open-input-string (string-append "\u03BB f\"\u00E9\" 2\n"))))
  (check-equal? (read-datum in) (string->symbol "\u03BB"))
  (check-equal? (read-datum in) '(#%tstring-fpl "\u00E9"))
  (check-equal? (read-datum in) 2)
) ; end let unicode source position mapping

(let ((first-in (open-input-string "1 2\n"))
      (second-in (open-input-string "3\n"))
     ) ; end bindings
  (check-equal? (read-datum first-in) 1)
  (check-equal? (read-datum second-in) 3)
  (check-equal? (read-datum first-in) 2)
) ; end let per port

;; ---- input that the rewrite must not wait on ----

(let ((in (open-input-string "(display #\\\")\n(display 42)\n")))
  (check-equal? (read-datum in) '(display #\"))
  (check-equal? (read-datum in) '(display 42))
  (check-equal? (read-datum in) eof)
) ; end let character literal with a quote

(let ((in (open-input-string "(list '|a\"b| f\"x\")\n2\n")))
  (check-equal? (read-datum in) (list 'list ''|a"b| '(#%tstring-fpl "x")))
  (check-equal? (read-datum in) 2)
) ; end let symbol with a quote

;; An unsupported prefix is a read error for its line; the lines after
;; it are still read.
(let ((in (open-input-string "(map f'(1 2))\n(display 42)\n")))
  (check-exn (lambda (exn)
               (and (exn:fail:read? exn)
                    (not (exn:fail:read:eof? exn))
               ) ; end and
             ) ; end lambda
             (lambda ()
               (read-datum in)
             ) ; end lambda
  ) ; end check-exn
  (check-equal? (read-datum in) '(display 42))
  (check-equal? (read-datum in) eof)
) ; end let unsupported prefix

;; A complete datum before the error is returned first.
(let ((in (open-input-string "(display 1) F\"x\" (display 2)\n(display 3)\n")))
  (check-equal? (read-datum in) '(display 1))
  (check-exn exn:fail:read?
             (lambda ()
               (read-datum in)
             ) ; end lambda
  ) ; end check-exn
  (check-equal? (read-datum in) '(display 3))
) ; end let datum before unsupported prefix

;; Reads from a pipe whose writing end stays open, as a terminal
;; would: a reader that wants more input blocks instead of seeing eof.
;; Returns the datum, the exception, or 'blocked.
(define (read-from-open-pipe text (seconds 20))
  (define-values (in out) (make-pipe))
  (write-string text out)
  (flush-output out)
  (define result 'blocked)
  (define worker
    (thread (lambda ()
              (set! result
                    (with-handlers ((exn:fail? values))
                      (read-datum in)
                    ) ; end with-handlers
              ) ; end set!
            ) ; end lambda
    ) ; end thread
  ) ; end define worker
  (unless (sync/timeout seconds worker)
    (kill-thread worker)
  ) ; end unless finished
  result
) ; end define read-from-open-pipe

(check-true (exn:fail:read? (read-from-open-pipe "(display F\"x\")\n")))
(check-true (exn:fail:read? (read-from-open-pipe "(map f'(1 2))\n")))
(check-true (exn:fail:read? (read-from-open-pipe "(list rf\"x\")\n")))
(check-equal? (read-from-open-pipe "(display #\\\")\n") '(display #\"))
(check-equal? (read-from-open-pipe "(display '|a\"b|)\n") (list 'display ''|a"b|))
(check-equal? (read-from-open-pipe "f\"{1 #;(2)}\"\n") '(#%tstring-fpl "{1 #;(2)}"))
;; input that really is incomplete still waits
(check-eq? (read-from-open-pipe "f\"a{(+ 1\n" 1) 'blocked)
(check-eq? (read-from-open-pipe "(list \"abc\n" 1) 'blocked)
(check-eq? (read-from-open-pipe "#<<EOF\nabc\n" 1) 'blocked)

(let ((info ((dynamic-require 'racket-tstring/private/interaction-info
                              'get-info
             ) ; end dynamic-require
             #f
            ) ; end get-info application
     )) ; end let bindings
  (define submit? (info 'drracket:submit-predicate #f))
  (check-true (submit? (open-input-string "(display #\\\")") #t))
  (check-true (submit? (open-input-string "(display '|a\"b|)") #t))
  ;; errors that more input cannot repair are submitted and reported
  (check-true (submit? (open-input-string "(map f'(1 2))") #t))
  (check-true (submit? (open-input-string "(list F\"x\")") #t))
  (check-false (submit? (open-input-string "(list \"abc") #t))
  (check-false (submit? (open-input-string "#<<EOF\nabc") #t))
) ; end let submit predicate

;; ---- errors are read errors with source locations ----

(let ((in (open-input-string "1\n(a\n #<bad>)\n")))
  (port-count-lines! in)
  (check-equal? (read-datum in) 1)
  (define exn
    (with-handlers ((exn:fail:read? values))
      (read-datum in)
    ) ; end with-handlers
  ) ; end define exn
  (check-true (exn:fail:read? exn))
  ;; line 3 of the port, not line 2 of this interaction
  (check-equal? (srcloc-line (car (exn:fail:read-srclocs exn))) 3)
  (check-equal? (srcloc-column (car (exn:fail:read-srclocs exn))) 1)
) ; end let port line numbers

(let ((in (open-input-string "(list f\"aaaa{1}\" #<bad>)\n")))
  (port-count-lines! in)
  (define exn
    (with-handlers ((exn:fail:read? values))
      (read-datum in)
    ) ; end with-handlers
  ) ; end define exn
  (check-true (exn:fail:read? exn))
  (check-equal? (srcloc-column (car (exn:fail:read-srclocs exn))) 17)
) ; end let column after a template

(let ((in (open-input-string "(a f\"x{1}\" bc)\n")))
  (port-count-lines! in)
  (define parts (syntax->list (read-syntax/tstring 'test in)))
  (check-equal? (syntax-column (cadr parts)) 3)
  (check-equal? (syntax-span (cadr parts)) 7)
  (check-equal? (syntax-column (caddr parts)) 11)
  (check-equal? (syntax-position (caddr parts)) 12)
) ; end let syntax locations

;; ---- one form over many lines ----

;; Each new line used to rewrite and re-read everything buffered so
;; far (2000 lines took 3.5 s, growing with the square of the count).
(let* ((line-count 20000)
       (source (string-append
                "(list\n"
                (apply string-append
                       (for/list ((i (in-range line-count)))
                         (format " (vector ~a \"s\")\n" i)
                       ) ; end for/list
                ) ; end apply
                ")\n(next)\n"
               ) ; end string-append
       ) ; end source
       (in (open-input-string source))
       (result #f)
       (worker (thread (lambda ()
                         (set! result (read-datum in))
                       ) ; end lambda
               ) ; end thread
       ) ; end worker
      ) ; end let* bindings
  (check-true (and (sync/timeout 60 worker) #t))
  (kill-thread worker)
  (check-equal? (and result (length result)) (add1 line-count))
  (check-equal? (read-datum in) '(next))
) ; end let long form

;; ---- a complete datum does not depend on what follows it ----

;; text after the datum is not looked at: an unfinished template on a
;; later line neither drops nor delays it
(let ((in (open-input-string "\n(display 111)\n(display f\"{x\n")))
  (check-equal? (read-datum in) '(display 111))
  (check-exn exn:fail:read:eof?
             (lambda ()
               (read-datum in)
             ) ; end lambda
  ) ; end check-exn
  (check-equal? (read-datum in) eof)
) ; end let unfinished interpolation later

(let ((in (open-input-string "(define q\n 1)\n(display 111)\n(display 222)\n(display f\"{x\n")))
  (check-equal? (read-datum in) '(define q 1))
  (check-equal? (read-datum in) '(display 111))
  (check-equal? (read-datum in) '(display 222))
) ; end let forms before an unfinished interpolation

(check-equal? (read-from-open-pipe "\n(display 111)\n(display f\"{(car\n") '(display 111))
(check-equal? (read-from-open-pipe "; c\n(define q\n 1)\n(display f\"{(car\n") '(define q 1))
;; no newline is needed after a datum that delimits itself
(check-equal? (read-from-open-pipe "(display 1)") '(display 1))
(check-equal? (read-from-open-pipe "f\"a{1}\"") '(#%tstring-fpl "a{1}"))
(check-equal? (read-from-open-pipe "(display 1) (display f\"{x") '(display 1))
;; a symbol needs its delimiter
(check-eq? (read-from-open-pipe "abc" 1) 'blocked)
(check-equal? (read-from-open-pipe "abc ") 'abc)

;; lines that the program reads itself are left in the port untouched
(let ((in (open-input-string "; c\n(define a (read-line))\nprice {5 f\"{x\n(display a)\n")))
  (check-equal? (read-datum in) '(define a (read-line)))
  (check-equal? (read-line in) "")
  (check-equal? (read-line in) "price {5 f\"{x")
  (check-equal? (read-datum in) '(display a))
) ; end let program input

;; the datum is consumed exactly: the rest of its line stays
(let ((in (open-input-string "(a) rest of line\n")))
  (check-equal? (read-datum in) '(a))
  (check-equal? (read-line in) " rest of line")
) ; end let exact consumption

;; ---- many forms on one line ----

;; each read used to peek and rewrite the whole line again (4000
;; forms took more than 15 s)
(let* ((count 20000)
       (source (string-append
                (apply string-append
                       (for/list ((i (in-range count)))
                         "(list f\"{1}\") "
                       ) ; end for/list
                ) ; end apply
                "\n"
               ) ; end string-append
       ) ; end source
       (in (open-input-string source))
       (result #f)
       (worker (thread (lambda ()
                         (set! result
                               (let loop ((n 0))
                                 (if (eof-object? (read-datum in))
                                     n
                                     (loop (add1 n))
                                 ) ; end if
                               ) ; end let loop
                         ) ; end set!
                       ) ; end lambda
               ) ; end thread
       ) ; end worker
      ) ; end let* bindings
  (check-true (and (sync/timeout 60 worker) #t))
  (kill-thread worker)
  (check-equal? result count)
) ; end let forms on one line

;; ---- strings the reader rejects ----

;; An escape the reader rejects is reported where it is, and reading
;; goes on from there; the string's closing quote is not waited for.
(let ((in (open-input-string "\"a\\qb\" 5\n(x)\n")))
  (check-exn (lambda (exn)
               (and (exn:fail:read? exn)
                    (not (exn:fail:read:eof? exn))
               ) ; end and
             ) ; end lambda
             (lambda ()
               (read-datum in)
             ) ; end lambda
  ) ; end check-exn
  (check-equal? (read-datum in) 'b)
) ; end let rejected escape

(let ((in (open-input-string "\"unclosed\n#\\( rest f\n")))
  ;; `\(` inside the unclosed string is where the reader stops
  (check-exn (lambda (exn)
               (and (exn:fail:read? exn)
                    (not (exn:fail:read:eof? exn))
               ) ; end and
             ) ; end lambda
             (lambda ()
               (read-datum in)
             ) ; end lambda
  ) ; end check-exn
  (check-equal? (read-datum in) 'rest)
  (check-equal? (read-datum in) 'f)
) ; end let unclosed string with a rejected escape

(check-true (let ((result (read-from-open-pipe "(list \"a\\qb\n")))
              (and (exn:fail:read? result)
                   (not (exn:fail:read:eof? result))
              ) ; end and
            ) ; end let
) ; end check-true
;; an unclosed string without such an escape still waits, and is an
;; eof error at the end of the input
(check-eq? (read-from-open-pipe "\"abc\\n def\n" 1) 'blocked)
(let ((in (open-input-string "\"abc\n(x)\n")))
  (check-exn exn:fail:read:eof?
             (lambda ()
               (read-datum in)
             ) ; end lambda
  ) ; end check-exn
  (check-equal? (read-datum in) eof)
) ; end let unclosed string at eof

;; ---- agreement with the plain reader ----

;; One read on an open pipe: the datum (or error, or 'blocked) and the
;; bytes left in the pipe.  Outside template literals the tstring
;; reader must leave exactly what the plain reader leaves.
(define (read-and-rest reader text)
  (define-values (in out) (make-pipe))
  (port-count-lines! in)
  (write-string text out)
  (define result 'blocked)
  (define worker
    (thread (lambda ()
              (set! result
                    (with-handlers ((exn:fail:read? (lambda (_exn) 'read-error)))
                      (let ((v (reader in)))
                        (if (syntax? v)
                            (syntax->datum v)
                            v
                        ) ; end if
                      ) ; end let
                    ) ; end with-handlers
              ) ; end set!
            ) ; end lambda
    ) ; end thread
  ) ; end define worker
  (unless (sync/timeout 2 worker)
    (kill-thread worker)
  ) ; end unless finished
  (define rest (make-bytes 200))
  (define count (peek-bytes-avail!* rest 0 #f in))
  (list result
        (if (exact-integer? count)
            (subbytes rest 0 count)
            count
        ) ; end if
  ) ; end list
) ; end define read-and-rest

;; here strings: the newline after the terminator line is consumed
(for ((text (in-list (list "#<<E\nabc\nE\n"
                           "#<<E\nabc\nE\n7\n"
                           "#<<E\nabc\nE\n\n"
                           "#<<E\n\nE\n 1\n"
                           "#<<E\nabc\nEx\nE\n"
                           "#<<EOF\na\nb\nEOF\n(+ 1 2)\n"
                           "(list #<<E\nx\nE\n)\n"
                           "#;#<<E\nx\nE\n 5\n"
                           "#<<E\nabc\nE\r\nE\n"
                           "'#<<E\nabc\nE\n z\n"
                           "#\\a1"
                           "\"a\\qb\" 5\n"
                     ) ; end list
                ) ; end in-list
      )) ; end for clauses
  (check-equal? (read-and-rest read-datum text)
                (read-and-rest (lambda (in) (read-syntax 'test in)) text)
                text
  ) ; end check-equal?
) ; end for here strings

;; `#lang` hands the rest of the input to the language's reader
(let ((source (apply string-append
                     "#lang racket/base\n"
                     (for/list ((i (in-range 200)))
                       (format "(define x~a ~a)\n" i i)
                     ) ; end for/list
              ) ; end apply
      )) ; end let bindings
  (define (body read-one)
    (parameterize ((read-accept-reader #t)
                   (read-accept-lang #t)
                  ) ; end parameterize bindings
      (cadddr (syntax->datum (read-one (open-input-string source))))
    ) ; end parameterize
  ) ; end define body
  (check-equal? (body (lambda (in) (read-syntax/tstring 'test in)))
                (body (lambda (in) (read-syntax 'test in)))
  ) ; end check-equal?
) ; end let #lang

;; an encoded U+FFFD is three bytes also where the reader's peeked
;; chunks of input end inside it
(for* ((chunk (in-list '(4096 8192)))
       (offset (in-range -6 4))
      ) ; end for* clauses
  (define text (string-append "\""
                              (make-string (+ chunk offset) #\a)
                              (string (integer->char #xFFFD))
                              "\" next"
               ) ; end string-append
  ) ; end define text
  (define (read-two reader)
    (define in (open-input-string text))
    (list (reader in) (reader in))
  ) ; end define read-two
  (check-equal? (read-two read-datum)
                (read-two (lambda (in) (syntax->datum (read-syntax 'test in))))
                (format "chunk ~a offset ~a" chunk offset)
  ) ; end check-equal?
) ; end for* replacement character

;; a template that the input ends inside drops the rest of the input,
;; as an unclosed string does: the lines in it are not read as code
(for ((text (in-list (list "(displayln f\"total: {x\n(displayln (quote executed))\n"
                           "f\"abc\n(car 1)\n"
                     ) ; end list
                ) ; end in-list
      )) ; end for clauses
  (define in (open-input-string text))
  (check-exn exn:fail:read:eof?
             (lambda ()
               (read-datum in)
             ) ; end lambda
  ) ; end check-exn
  (check-equal? (read-datum in) eof text)
) ; end for unclosed template at eof

;; an incomplete UTF-8 prefix decodes to one U+FFFD per byte, also
;; where the peeked chunks of input end inside it
(for* ((chunk (in-list '(4096 8192)))
       (offset (in-range -4 2))
       (tail (in-list (list #"\357\277x" #"\360\237x" #"\377")))
      ) ; end for* clauses
  (define text (bytes-append #"\""
                             (make-bytes (+ chunk offset) (char->integer #\a))
                             tail
                             #"\" next"
               ) ; end bytes-append
  ) ; end define text
  (define (read-two reader)
    (define in (open-input-bytes text))
    (list (reader in) (reader in))
  ) ; end define read-two
  (check-equal? (read-two read-datum)
                (read-two (lambda (in) (syntax->datum (read-syntax 'test in))))
                (format "chunk ~a offset ~a tail ~s" chunk offset tail)
  ) ; end check-equal?
) ; end for* incomplete prefix

;; a source port without progress events, where the read has to wait
(let-values (((pipe-in pipe-out) (make-pipe)))
  (define in (input-port-append #f pipe-in))
  (define results '())
  (define worker
    (thread (lambda ()
              (let loop ()
                (define v (read-datum in))
                (set! results (cons v results))
                (unless (eof-object? v)
                  (loop)
                ) ; end unless
              ) ; end let loop
            ) ; end lambda
    ) ; end thread
  ) ; end define worker
  (sleep 0.1)
  (write-string "(x y) z " pipe-out)
  (close-output-port pipe-out)
  (check-true (and (sync/timeout 10 worker) #t))
  (check-equal? (reverse results) (list '(x y) 'z eof))
) ; end let input-port-append

;; a port that fails inside a character cut by the end of what has
;; been peeked: the error is reported, the read does not wait forever
(let ()
  (define data #"x \357\277")
  (define (fail-past! position)
    (when (>= position (bytes-length data))
      (error 'failing "boom")
    ) ; end when
  ) ; end define fail-past!
  (define read-position 0)
  (define in
    (make-input-port 'failing
                     (lambda (bytes)
                       (fail-past! read-position)
                       (bytes-set! bytes 0 (bytes-ref data read-position))
                       (set! read-position (add1 read-position))
                       1
                     ) ; end lambda
                     (lambda (bytes skip _progress-evt)
                       (fail-past! (+ read-position skip))
                       (bytes-set! bytes 0 (bytes-ref data (+ read-position skip)))
                       1
                     ) ; end lambda
                     void
    ) ; end make-input-port
  ) ; end define in
  (define results '())
  (define worker
    (thread (lambda ()
              (for ((_index (in-range 2)))
                (set! results
                      (cons (with-handlers ((exn:fail? exn-message))
                              (read-datum in)
                            ) ; end with-handlers
                            results
                      ) ; end cons
                ) ; end set!
              ) ; end for
            ) ; end lambda
    ) ; end thread
  ) ; end define worker
  (check-true (and (sync/timeout 10 worker) #t))
  (kill-thread worker)
  (check-equal? (reverse results) '(x "failing: boom"))
) ; end let failing port
