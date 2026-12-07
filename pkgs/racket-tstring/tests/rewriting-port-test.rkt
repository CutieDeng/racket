#lang racket/base

;; The rewriting port hands out the same text as the whole-text
;; rewrite, however the input is split into pieces, and hands out at
;; each point only text that no later input can change.

(require
 rackunit
 racket/port
 "../private/source-transform.rkt"
 "../private/rewriting-port.rkt"
) ; end require

;; Feeds `source` to a rewriting port in two pieces, split at `cut`.
;; Returns (values before after): the bytes the port hands out without
;; waiting after the first piece, and the rest after the second piece
;; and the end of the input.  Returns #f for `before` when the port
;; raised a rewrite error.
(define (rewrite-in-pieces source cut)
  (define-values (in out) (make-pipe))
  (define-values (port _rewriter)
    (open-rewriting-input-port 'test in 1 0 1)
  ) ; end define-values
  (write-string source out 0 cut)
  (define before
    (with-handlers ((exn:fail:read? (lambda (_exn) #f)))
      (port->bytes-available port)
    ) ; end with-handlers
  ) ; end define before
  (write-string source out cut)
  (close-output-port out)
  (define after
    (with-handlers ((exn:fail:read? (lambda (_exn) #f)))
      (port->bytes port)
    ) ; end with-handlers
  ) ; end define after
  (values before after)
) ; end define rewrite-in-pieces

(define (port->bytes-available port)
  (define out (open-output-bytes))
  (define buffer (make-bytes 64))
  (let loop ()
    (define count (read-bytes-avail!* buffer port))
    (when (and (exact-integer? count)
               (positive? count)
          ) ; end and
      (write-bytes buffer out 0 count)
      (loop)
    ) ; end when
  ) ; end let loop
  (get-output-bytes out)
) ; end define port->bytes-available

(define (whole-rewrite source)
  (with-handlers ((exn:fail:tstring-scan? (lambda (_exn) #f)))
    (string->bytes/utf-8 (transform-template-prefixes source))
  ) ; end with-handlers
) ; end define whole-rewrite

;; The text handed out, or 'error.  Text that the whole-text rewrite
;; rejects only because it ends inside a string or here string is
;; handed out unchanged (the reader reports it), so `expected` is
;; checked only when the whole-text rewrite accepts the text; for
;; every text the result must not depend on the split.
(define (check-pieces source)
  (define expected (whole-rewrite source))
  (define (result cut)
    (define-values (before after) (rewrite-in-pieces source cut))
    (if (and before after)
        (bytes-append before after)
        'error
    ) ; end if
  ) ; end define result
  (define whole (result (string-length source)))
  (with-check-info (('source source))
    (when expected
      (check-equal? whole expected)
    ) ; end when
    (for ((cut (in-range (string-length source))))
      (with-check-info (('cut cut))
        (check-equal? (result cut) whole)
      ) ; end with-check-info
    ) ; end for
  ) ; end with-check-info
) ; end define check-pieces

(define samples
  (list "f\"x\""
        "(list f\"a{x}b\" t\"{y!r:>5}\" 'z)"
        "\"a\"f\"b\""
        "abc f\"x\" def"
        "#|f\"x\"|# f\"y\""
        "; f\"x\"\nf\"y\""
        "#;f\"x\" f\"y\""
        "#\\f \"x\" #\\a f\"z\""
        "|f\"x\"| f\"y\""
        "a\\ f\"x\""
        "`(,@f\"x\" ,f\"y\")"
        "#<<END\nf\"x\"\nEND\nf\"y\""
        "#!/bin/sh f\"x\"\nf\"y\""
        "#! f\"x\"\\\nmore f\"z\"\nf\"y\""
        "f\"{f\"{x}\"}\" f\"\""
        "f\"a\nb\" t\"\\\"{x}\\\"\""
        "(define (g x) f\"{x:>{w}}\")"
        "λ f\"é{x}ü\" \"ß\""
        "F\"x\""
        "rf\"x\""
        "f'x'"
        "f\"\"\"x\"\"\""
        "f\"{x\""
        "\"abc"
        "#<<END\nabc"
        "(a (1 . ) b f\"x\""
  ) ; end list
) ; end define samples

(for ((source (in-list samples)))
  (check-pieces source)
) ; end for samples

;; random texts from fragments that interact at lexeme boundaries
(define fragments
  (vector "f" "t" "r" "F" "\"" "x" " " "\n" "{" "}" "(" ")" "#" "|" ";"
          "\\" "<<" "!" "," "@" "'" "a" "1" ":" "é" "#;" "#\\" "#|" "|#")
) ; end define fragments

(define (random-text random-gen length)
  (apply string-append
         (for/list ((_index (in-range length)))
           (vector-ref fragments (random (vector-length fragments) random-gen))
         ) ; end for/list
  ) ; end apply
) ; end define random-text

(let ((random-gen (make-pseudo-random-generator)))
  (parameterize ((current-pseudo-random-generator random-gen))
    (random-seed 20261207)
  ) ; end parameterize
  (for ((_trial (in-range 400)))
    (check-pieces (random-text random-gen (add1 (random 12 random-gen))))
  ) ; end for
) ; end let random texts
