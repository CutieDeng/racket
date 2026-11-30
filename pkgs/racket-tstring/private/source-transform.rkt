#lang racket/base

;; Source-level rewriting of `f"..."` / `t"..."` into
;; `(#%tstring-fpl "...")` / `(#%tstring-tpl "...")`.
;;
;; Racket code is walked with one lexeme scanner, `scan-step`, so the
;; top-level rewrite, the scan of an interpolation expression and the
;; first-datum scan of the REPL reader agree on what is a string, a
;; character literal, a `|...|` symbol, a here string or a comment.
;; Every walk is a single left-to-right pass.

(provide
 transform-template-prefixes
 transform-template-prefixes/positions
 transform-template-prefixes/locations
 find-racket-string-end
 find-template-source-end
 find-template-literal-end
 find-template-literal-content
 find-interpolation-source-end
 find-explicit-suffix-index
 scan-first-datum
 initial-datum-scan-state
 clean-prefix-end
 template-prefix-at?
 (struct-out exn:fail:tstring-scan)
) ; end provide

;; Raised for every error found while scanning.  `eof?` is #t when the
;; error is "the input ended inside something" (more input could
;; complete it) and #f when no further input can make the text valid.
;; `index` is a character index into the scanned string.
(struct exn:fail:tstring-scan exn:fail (reason index eof?))

(define (scan-error reason index eof?)
  (raise (exn:fail:tstring-scan
          (format "racket-tstring-reader: ~a\n  index: ~a" reason index)
          (current-continuation-marks)
          reason
          index
          eof?
         ) ; end exn:fail:tstring-scan
  ) ; end raise
) ; end define scan-error

(struct template-literal
  (kind prefix-start quote-start content-start content-end end)
  #:transparent)

;; ----------------------------------------------------------------
;; Lexeme scanner

;; Returns (values kind end) for the lexeme that starts at `index`.
;; `kind` is a `template-literal` or one of
;;   'string 'line-comment 'block-comment 'datum-comment 'char
;;   'here-string 'open 'close 'delim 'atom 'bar 'escape
;; `in-token?` says whether `index` continues a symbol/number token;
;; `#`-dispatch and template prefixes are only recognized at the start
;; of a token, as in the Racket reader (`a#|b|#c` is one symbol).
;; After a lexeme, the next one continues a token exactly when
;; `(token-kind? kind)`.
(define (scan-step source index in-token?)
  (define length (string-length source))
  (define ch (string-ref source index))
  (define (next-char=? expected)
    (and (< (add1 index) length)
         (char=? (string-ref source (add1 index)) expected)
    ) ; end and
  ) ; end define next-char=?
  (cond
    ((char=? ch #\")
     (values 'string (find-racket-string-end source index))
    ) ; end string
    ((char=? ch #\;)
     (values 'line-comment (find-line-comment-end source index))
    ) ; end line comment
    ((char=? ch #\|)
     (values 'bar (find-bar-symbol-end source index))
    ) ; end verbatim part of a symbol
    ((char=? ch #\\)
     (values 'escape (min length (+ index 2)))
    ) ; end quoted character of a symbol
    ((memv ch '(#\( #\[ #\{))
     (values 'open (add1 index))
    ) ; end open
    ((memv ch '(#\) #\] #\}))
     (values 'close (add1 index))
    ) ; end close
    ((and (char=? ch #\,)
          (next-char=? #\@)
     ) ; end and
     ;; unquote-splicing: the `@` does not start a symbol
     (values 'delim (+ index 2))
    ) ; end ,@
    ((or (char-whitespace? ch)
         (memv ch '(#\' #\` #\,))
     ) ; end or
     (values 'delim (add1 index))
    ) ; end delimiter
    (in-token?
     (values 'atom (add1 index))
    ) ; end token continuation
    ((char=? ch #\#)
     (cond
       ((next-char=? #\|)
        (values 'block-comment (find-block-comment-end source index))
       ) ; end block comment
       ((next-char=? #\;)
        (values 'datum-comment (+ index 2))
       ) ; end datum comment marker
       ((next-char=? #\\)
        (values 'char (find-char-literal-end source index))
       ) ; end character literal
       ((here-string-at? source index)
        (values 'here-string (find-here-string-end source index))
       ) ; end here string
       ((shebang-comment-at? source index)
        (values 'line-comment (find-shebang-comment-end source index))
       ) ; end #! comment
       (else
        (values 'atom (add1 index))
       ) ; end other # token
     ) ; end cond hash dispatch
    ) ; end hash
    (else
     (define literal (read-template-literal source index))
     (if literal
         (values literal (template-literal-end literal))
         (values 'atom (add1 index))
     ) ; end if
    ) ; end token start
  ) ; end cond
) ; end define scan-step

(define (token-kind? kind)
  (and (memq kind '(atom bar escape)) #t)
) ; end define token-kind?

(define (find-racket-string-end source start-index)
  (define length (string-length source))
  (let loop ((index (add1 start-index)))
    (cond
      ((>= index length)
       (scan-error "unclosed string literal"
                   (prefixed-string-start source start-index)
                   #t
       ) ; end scan-error
      ) ; end end of source
      (else
       (define ch (string-ref source index))
       (cond
         ((char=? ch #\\)
          (loop (+ index 2))
         ) ; end escape
         ((char=? ch #\")
          (add1 index)
         ) ; end close quote
         (else
          (loop (add1 index))
         ) ; end ordinary string character
       ) ; end cond char dispatch
      ) ; end more source
    ) ; end cond
  ) ; end let loop
) ; end define find-racket-string-end

;; Where the reader reports an unclosed string that starts with the
;; quote at `quote-index`: at the `#` of `#"`, `#rx"`, `#px"`, `#rx#"`
;; or `#px#"` when one of those tokens ends at the quote, else at the
;; quote.
(define (prefixed-string-start source quote-index)
  (or (for/or ((prefix (in-list '("#rx#" "#px#" "#rx" "#px" "#"))))
        (define start (- quote-index (string-length prefix)))
        (and (>= start 0)
             (string=? (substring source start quote-index) prefix)
             (or (= start 0)
                 (let ((before (string-ref source (sub1 start))))
                   (or (char-whitespace? before)
                       (memv before '(#\( #\) #\[ #\] #\{ #\} #\' #\` #\, #\"))
                   ) ; end or
                 ) ; end let
             ) ; end or
             start
        ) ; end and
      ) ; end for/or
      quote-index
  ) ; end or
) ; end define prefixed-string-start

;; For the string that starts with the quote at `quote-index` and has
;; no closing quote in `source`: the index just after its first
;; escape that the reader rejects, or #f.  The reader reports such an
;; escape when it reaches it, without waiting for the closing quote.
(define (string-illegal-escape-end source quote-index)
  (define length (string-length source))
  (define (hex? ch)
    (or (char-numeric? ch)
        (memv (char-downcase ch) '(#\a #\b #\c #\d #\e #\f))
    ) ; end or
  ) ; end define hex?
  (let loop ((index (add1 quote-index)))
    (cond
      ((>= (add1 index) length)
       #f
      ) ; end no further escape whose next character has arrived
      ((not (char=? (string-ref source index) #\\))
       (loop (add1 index))
      ) ; end ordinary character
      (else
       (define ch (string-ref source (add1 index)))
       (cond
         ((memv ch '(#\a #\b #\t #\n #\v #\f #\r #\e #\" #\' #\\ #\newline
                     #\0 #\1 #\2 #\3 #\4 #\5 #\6 #\7))
          (loop (+ index 2))
         ) ; end valid escape
         ((memv ch '(#\x #\u #\U))
          (cond
            ((>= (+ index 2) length)
             #f
            ) ; end digits have not arrived
            ((hex? (string-ref source (+ index 2)))
             (loop (+ index 3))
            ) ; end valid escape
            (else
             (+ index 2)
            ) ; end no digits
          ) ; end cond
         ) ; end numeric escape
         (else
          (+ index 2)
         ) ; end unknown escape
       ) ; end cond
      ) ; end escape
    ) ; end cond
  ) ; end let loop
) ; end define string-illegal-escape-end

;; `#\` followed by one character; a letter or digit also takes the
;; letters and digits after it (`#\newline`, `#\x41`, `#\u03bb`,
;; `#\101`).  `#\"`, `#\;`, `#\|`, `#\}` are each one character.
(define (find-char-literal-end source index)
  (define length (string-length source))
  (define char-start (+ index 2))
  (define (name-char? ch)
    (or (char-alphabetic? ch)
        (char-numeric? ch)
    ) ; end or
  ) ; end define name-char?
  (cond
    ((>= char-start length)
     length
    ) ; end incomplete character literal
    ((name-char? (string-ref source char-start))
     (let loop ((index (add1 char-start)))
       (if (and (< index length)
                (name-char? (string-ref source index))
           ) ; end and
           (loop (add1 index))
           index
       ) ; end if
     ) ; end let loop
    ) ; end named or numeric character
    (else
     (add1 char-start)
    ) ; end single character
  ) ; end cond
) ; end define find-char-literal-end

;; Between `|`s every character is literal, including backslash.
(define (find-bar-symbol-end source index)
  (define length (string-length source))
  (let loop ((index (add1 index)))
    (cond
      ((>= index length)
       length
      ) ; end end of source
      ((char=? (string-ref source index) #\|)
       (add1 index)
      ) ; end symbol close
      (else
       (loop (add1 index))
      ) ; end symbol character
    ) ; end cond
  ) ; end let loop
) ; end define find-bar-symbol-end

(define (find-line-comment-end source index)
  (define length (string-length source))
  (let loop ((index index))
    (cond
      ((>= index length)
       length
      ) ; end end of source
      ((char=? (string-ref source index) #\newline)
       (add1 index)
      ) ; end newline
      (else
       (loop (add1 index))
      ) ; end more comment
    ) ; end cond
  ) ; end let loop
) ; end define find-line-comment-end

(define (shebang-comment-at? source index)
  (define length (string-length source))
  (and (< (+ index 2) length)
       (char=? (string-ref source (add1 index)) #\!)
       (memv (string-ref source (+ index 2)) '(#\space #\/))
       #t
  ) ; end and
) ; end define shebang-comment-at?

;; A `#!` comment runs to the end of the line; a backslash continues
;; it onto the next line.
(define (find-shebang-comment-end source index)
  (define length (string-length source))
  (let loop ((index index))
    (cond
      ((>= index length)
       length
      ) ; end end of source
      ((char=? (string-ref source index) #\\)
       (loop (+ index 2))
      ) ; end continuation
      ((char=? (string-ref source index) #\newline)
       (add1 index)
      ) ; end newline
      (else
       (loop (add1 index))
      ) ; end more comment
    ) ; end cond
  ) ; end let loop
) ; end define find-shebang-comment-end

(define (find-block-comment-end source index)
  (define length (string-length source))
  (let loop ((index (+ index 2))
             (depth 1)
        ) ; end loop bindings
    (cond
      ((>= index length)
       length
      ) ; end end of source
      ((and (< (add1 index) length)
            (char=? (string-ref source index) #\#)
            (char=? (string-ref source (add1 index)) #\|)
       ) ; end and
       (loop (+ index 2)
             (add1 depth)
       ) ; end loop
      ) ; end nested open comment
      ((and (< (add1 index) length)
            (char=? (string-ref source index) #\|)
            (char=? (string-ref source (add1 index)) #\#)
       ) ; end and
       (if (= depth 1)
           (+ index 2)
           (loop (+ index 2)
                 (sub1 depth)
           ) ; end loop
       ) ; end if
      ) ; end close comment
      (else
       (loop (add1 index)
             depth
       ) ; end loop
      ) ; end ordinary comment character
    ) ; end cond
  ) ; end let loop
) ; end define find-block-comment-end

(define (here-string-at? source index)
  (define length (string-length source))
  (and (< (+ index 2) length)
       (char=? (string-ref source (add1 index)) #\<)
       (char=? (string-ref source (+ index 2)) #\<)
  ) ; end and
) ; end define here-string-at?

;; `#<<TERM` up to a line that is exactly TERM.  The result is the
;; index just after that terminator line's text.
(define (find-here-string-end source index)
  (define length (string-length source))
  (define (line-end-from start)
    (let loop ((index start))
      (cond
        ((>= index length) length)
        ((char=? (string-ref source index) #\newline) index)
        (else (loop (add1 index)))
      ) ; end cond
    ) ; end let loop
  ) ; end define line-end-from
  (define terminator-start (+ index 3))
  (define terminator-end (line-end-from terminator-start))
  (define terminator-length (- terminator-end terminator-start))
  (define (terminator-line? line-start line-end)
    (and (= (- line-end line-start) terminator-length)
         (let loop ((offset 0))
           (cond
             ((= offset terminator-length) #t)
             ((char=? (string-ref source (+ line-start offset))
                      (string-ref source (+ terminator-start offset))
              ) ; end char=?
              (loop (add1 offset))
             ) ; end same character
             (else #f)
           ) ; end cond
         ) ; end let loop
    ) ; end and
  ) ; end define terminator-line?
  (when (= terminator-end length)
    (scan-error "unterminated here string" index #t)
  ) ; end when no body
  (let loop ((line-start (add1 terminator-end)))
    (define line-end (line-end-from line-start))
    (cond
      ((terminator-line? line-start line-end)
       line-end
      ) ; end terminator
      ((= line-end length)
       (scan-error "unterminated here string" index #t)
      ) ; end end of source
      (else
       (loop (add1 line-end))
      ) ; end body line
    ) ; end cond
  ) ; end let loop
) ; end define find-here-string-end

;; ----------------------------------------------------------------
;; Template literals

;; One-entry cache: `template-prefix-at?` followed by
;; `find-template-literal-end` / `find-template-literal-content` on the
;; same position scans the literal once, not once per call.  Without
;; it, callers that pair those two functions take time 2^depth on
;; nested templates.
(define last-template-literal #f)

;; `any-start?` skips the check that a delimiter precedes the prefix
;; (for callers that know a token starts here, such as the cmd of an
;; @-form).
(define (read-template-literal source index (any-start? #f))
  (define cached last-template-literal)
  (cond
    ((and cached
          (eq? (vector-ref cached 0) source)
          (= (vector-ref cached 1) index)
     ) ; end and
     (vector-ref cached 2)
    ) ; end cached
    (else
     (define literal (read-template-literal/uncached source index any-start?))
     (when literal
       (set! last-template-literal (vector-immutable source index literal))
     ) ; end when literal
     literal
    ) ; end not cached
  ) ; end cond
) ; end define read-template-literal

(define (read-template-literal/uncached source index any-start?)
  (and (or any-start?
           (template-prefix-start? source index)
       ) ; end or
       (let ((prefix (read-template-prefix source index)))
         (and prefix
              (let* ((kind (car prefix))
                     (quote-start (cadr prefix))
                     (end (find-template-source-end source quote-start index))
                    ) ; end let* bindings
                (template-literal kind
                                  index
                                  quote-start
                                  (add1 quote-start)
                                  (sub1 end)
                                  end
                ) ; end template-literal
              ) ; end let*
         ) ; end and prefix
       ) ; end let
  ) ; end and
) ; end define read-template-literal/uncached

(define (template-prefix-at? source index)
  (and (read-template-literal source index) #t)
) ; end define template-prefix-at?

(define (find-template-literal-end source index)
  (define literal (read-template-literal source index))
  (unless literal
    (scan-error "expected template string literal" index #f)
  ) ; end unless literal
  (template-literal-end literal)
) ; end define find-template-literal-end

(define (find-template-literal-content source index)
  (define literal (read-template-literal source index))
  (unless literal
    (scan-error "expected template string literal" index #f)
  ) ; end unless literal
  (values (substring source
                     (template-literal-content-start literal)
                     (template-literal-content-end literal)
          ) ; end substring
          (template-literal-end literal)
  ) ; end values
) ; end define find-template-literal-content

(define (read-template-prefix source index)
  (define length (string-length source))
  (define (char-at offset)
    (and (< (+ index offset) length)
         (string-ref source (+ index offset))
    ) ; end and
  ) ; end define char-at
  (define first (char-at 0))
  (define second (char-at 1))
  (cond
    ((not first) #f)
    ((lower-template-kind-char? first)
     (cond
       ((and second (char=? second #\"))
        (when (triple-quote-at? source (add1 index))
          (unsupported-template-prefix-error
           "triple-quoted template strings are not supported; use Racket double-quoted string syntax"
           index
          ) ; end unsupported-template-prefix-error
        ) ; end when triple quote
        (list first (add1 index))
       ) ; end f"..."
       ((and second (char=? second #\'))
        (unsupported-template-prefix-error
         "single-quoted template strings are not supported; use Racket double-quoted string syntax"
         index
        ) ; end and
       ) ; end f'...'
       ((and (raw-prefix-char? second)
             (quote-char? (char-at 2))
        ) ; end and
        (unsupported-template-prefix-error
         "raw template prefixes are not supported; use Racket string escaping"
         index
        ) ; end unsupported-template-prefix-error
       ) ; end fr"..."
       (else #f)
     ) ; end cond kind first
    ) ; end kind first
    ((and (upper-template-kind-char? first)
          (quote-char? second)
     ) ; end and
     (unsupported-template-prefix-error
      "uppercase template prefixes are not supported; use f or t"
      index
     ) ; end unsupported-template-prefix-error
    ) ; end F"..."
    ((and (raw-prefix-char? first)
          (or (lower-template-kind-char? second)
              (upper-template-kind-char? second)
          ) ; end or
          (quote-char? (char-at 2))
     ) ; end and
     (unsupported-template-prefix-error
      "raw template prefixes are not supported; use Racket string escaping"
      index
     ) ; end unsupported-template-prefix-error
    ) ; end rf"..."
    (else #f)
  ) ; end cond
) ; end define read-template-prefix

(define (lower-template-kind-char? ch)
  (and ch (memv ch '(#\f #\t)))
) ; end define lower-template-kind-char?

(define (upper-template-kind-char? ch)
  (and ch (memv ch '(#\F #\T)))
) ; end define upper-template-kind-char?

(define (raw-prefix-char? ch)
  (and ch (char=? (char-downcase ch) #\r))
) ; end define raw-prefix-char?

(define (quote-char? ch)
  (and ch (memv ch '(#\" #\')))
) ; end define quote-char?

(define (triple-quote-at? source quote-index)
  (and (< (+ quote-index 2) (string-length source))
       (char=? (string-ref source quote-index) #\")
       (char=? (string-ref source (add1 quote-index)) #\")
       (char=? (string-ref source (+ quote-index 2)) #\")
  ) ; end and
) ; end define triple-quote-at?

;; A prefix error is not an end-of-input error: no later input turns
;; `F"x"` into something this reader accepts.
(define (unsupported-template-prefix-error message index)
  (scan-error message index #f)
) ; end define unsupported-template-prefix-error

;; A prefix starts a token: at the start of the source, after a
;; delimiter, or directly after a `#;` marker.
(define (template-prefix-start? source index)
  (or (= index 0)
      (delimiter? (string-ref source (sub1 index)))
      (and (>= index 2)
           (char=? (string-ref source (sub1 index)) #\;)
           (char=? (string-ref source (- index 2)) #\#)
      ) ; end and
  ) ; end or
) ; end define template-prefix-start?

(define (delimiter? ch)
  (or (char-whitespace? ch)
      (memv ch '(#\( #\) #\[ #\] #\{ #\} #\' #\` #\,))
  ) ; end or
) ; end define delimiter?

;; ----------------------------------------------------------------
;; Template bodies and interpolations
;;
;; A template body is static text with `{...}` interpolations.  An
;; interpolation is
;;
;;     expression [ "!" conversion ] [ ":" format-spec ]
;;
;; The expression is Racket code and is scanned with `scan-step`.  The
;; suffix (from the `!` or `:` on) is plain text again: its characters
;; are not Racket lexemes, so `|`, `;` and an escaped quote can be fill
;; characters.  A `{` in a format spec starts a nested replacement
;; field, which is an interpolation again.  The interpolation ends at
;; the first `}` that is outside every Racket lexeme and every nested
;; `{...}`.
;;
;; One recursive-descent scanner does all of this, in two modes:
;;   escaped? = #t  the text is source code inside a string literal
;;                  (used by the rewrite): a backslash starts a string
;;                  escape, and the scanner can write the string
;;                  literal the macro will receive;
;;   escaped? = #f  the text is the value of that string literal (used
;;                  by the macros).
;; Each character is visited once per pass; no pass copies or rescans
;; the rest of the text per nesting level or per suffix candidate.

;; `quote-index` is the index of the opening `"`; the result is the
;; index just after the closing `"`.  `error-index` is where an
;; unclosed literal is reported: the prefix character when the caller
;; knows it, so that the text before that index never ends in a
;; dangling `f` or `t`.
(define (find-template-source-end source quote-index (error-index quote-index))
  (scan-template-body source quote-index error-index #f)
) ; end define find-template-source-end

;; With an output port, also writes the body of the string literal
;; that the macro receives (see "String literal source" below).
(define (scan-template-body source quote-index error-index out)
  (define length (string-length source))
  (unless (and (< quote-index length)
               (char=? (string-ref source quote-index) #\")
          ) ; end and
    (scan-error "expected template string quote" quote-index #f)
  ) ; end unless quote
  (let loop ((index (add1 quote-index)))
    (cond
      ((>= index length)
       (scan-error "unclosed template string literal" error-index #t)
      ) ; end end of source
      (else
       (define ch (string-ref source index))
       (define next
         (and (< (add1 index) length)
              (string-ref source (add1 index))
         ) ; end and
       ) ; end define next
       (cond
         ((char=? ch #\\)
          (when (and out next)
            (write-char ch out)
            (write-char next out)
          ) ; end when out
          (loop (+ index 2))
         ) ; end escape
         ((char=? ch #\")
          (add1 index)
         ) ; end close template quote
         ((and next
               (or (and (char=? ch #\{) (char=? next #\{))
                   (and (char=? ch #\}) (char=? next #\}))
               ) ; end or
          ) ; end and
          (when out
            (write-char ch out)
            (write-char next out)
          ) ; end when out
          (loop (+ index 2))
         ) ; end literal brace
         ((char=? ch #\{)
          (when out
            (write-char ch out)
          ) ; end when out
          (loop (scan-interpolation source (add1 index) #t out))
         ) ; end interpolation
         (else
          (when out
            (write-char ch out)
          ) ; end when out
          (loop (add1 index))
         ) ; end text character
       ) ; end cond char dispatch
      ) ; end more source
    ) ; end cond
  ) ; end let loop
) ; end define scan-template-body

;; `start-index` is the index just after the opening `{`; the result
;; is the index just after the matching `}`.
(define (find-interpolation-source-end source start-index #:escaped? (escaped? #f))
  (scan-interpolation source start-index escaped? #f)
) ; end define find-interpolation-source-end

;; Index in `source` (the text between `{` and `}`) where the suffix
;; starts, or #f.
(define (find-explicit-suffix-index source #:escaped? (escaped? #f))
  (define-values (kind index) (scan-expression source 0 escaped? #f))
  (and (eq? kind 'suffix)
       index
  ) ; end and
) ; end define find-explicit-suffix-index

;; Scans one interpolation from just after its `{` to just after its
;; `}`.  With an output port, writes everything after the `{`,
;; including the closing brace.
(define (scan-interpolation source start escaped? out)
  (define-values (kind index) (scan-expression source start escaped? out))
  (case kind
    ((close)
     (when out
       (write-char #\} out)
     ) ; end when out
     (add1 index)
    ) ; end no suffix
    ((suffix)
     (define-values (close-start close-end)
       (scan-suffix source index start escaped? out)
     ) ; end define-values
     (when out
       (write-string source out close-start close-end)
     ) ; end when out
     close-end
    ) ; end suffix
    (else
     (scan-error "unclosed interpolation in template string" start #t)
    ) ; end end of source
  ) ; end case
) ; end define scan-interpolation

;; Scans the expression part of an interpolation.  Returns
;;   (values 'close index)   `index` is at the closing `}`;
;;   (values 'suffix index)  `index` is at the `!` or `:` that starts
;;                           the suffix;
;;   (values 'end length)    the source ended first.
;; With an output port, writes the expression text with one extra
;; level of string escaping.
;;
;; The suffix starts at the first `!` / `:` candidate (see
;; `explicit-suffix-at?`) outside all brackets such that the text
;; before it is exactly one datum.  "Exactly one datum" is decided
;; from what this loop has already seen, in constant time per
;; candidate:
;;   count      top-level datums started so far, not counting those
;;              commented out with `#;`;
;;   pending?   a quote-like prefix is waiting for its datum;
;;   commented  `#;` markers still waiting for their datum.
;; A candidate inside a token qualifies when that token is the one
;; counted datum; a candidate that starts a token qualifies when one
;; datum is complete and nothing is pending.
(define (scan-expression source start escaped? out)
  (define length (string-length source))
  (let loop ((index start)
             (brace-depth 0)
             (depth 0)
             (in-token? #f)
             (count 0)
             (pending? #f)
             (commented 0)
             (token-start #f)
             (token-counted? #f)
        ) ; end loop bindings
    (cond
      ((>= index length)
       (values 'end length)
      ) ; end end of source
      (else
       (define ch (string-ref source index))
       (define top? (zero? depth))
       (define-values (kind end) (scan-step source index in-token?))
       ;; text after the `#` of a top-level `#` token that ends here
       (define hash-token
         (and top?
              in-token?
              token-start
              (not (token-kind? kind))
              (char=? (string-ref source token-start) #\#)
              (substring source (add1 token-start) index)
         ) ; end and
       ) ; end define hash-token
       (define (copy!)
         (when out
           (write-escaped source index end out)
         ) ; end when out
       ) ; end define copy!
       ;; a datum starts at depth 0; returns (values count commented counted?)
       (define (begin-datum continues-hash-token?)
         (cond
           (continues-hash-token?
            (values count commented #f)
           ) ; end same datum as the `#` token
           ((positive? commented)
            (values count (sub1 commented) #f)
           ) ; end commented out
           (else
            (values (add1 count) commented #t)
           ) ; end counted
         ) ; end cond
       ) ; end define begin-datum
       (cond
         ((or (template-literal? kind)
              (memq kind '(string char here-string))
          ) ; end or
          (define-values (next-count next-commented _counted?)
            (if top?
                (begin-datum (and (eq? kind 'string)
                                  hash-token
                                  (member hash-token string-prefix-tokens)
                                  #t
                             ) ; end and
                ) ; end begin-datum
                (values count commented #f)
            ) ; end if
          ) ; end define-values
          (copy!)
          (loop end brace-depth depth #f
                next-count (and pending? (not top?)) next-commented #f #f
          ) ; end loop
         ) ; end self-delimiting datum
         ((eq? kind 'open)
          (define-values (next-count next-commented _counted?)
            (if top?
                (begin-datum (and hash-token
                                  (compound-prefix? hash-token)
                                  #t
                             ) ; end and
                ) ; end begin-datum
                (values count commented #f)
            ) ; end if
          ) ; end define-values
          (copy!)
          (loop end
                (if (char=? ch #\{) (add1 brace-depth) brace-depth)
                (add1 depth)
                #f
                next-count (and pending? (not top?)) next-commented #f #f
          ) ; end loop
         ) ; end open
         ((eq? kind 'close)
          (cond
            ((and (char=? ch #\})
                  (zero? brace-depth)
             ) ; end and
             (values 'close index)
            ) ; end end of interpolation
            (else
             (copy!)
             (loop end
                   (if (char=? ch #\}) (sub1 brace-depth) brace-depth)
                   (max 0 (sub1 depth))
                   #f
                   count pending? commented #f #f
             ) ; end loop
            ) ; end other close
          ) ; end cond
         ) ; end close
         ((eq? kind 'delim)
          (copy!)
          (cond
            ((and top?
                  (memv ch '(#\' #\` #\,))
             ) ; end and
             ;; a prefix of the next datum.  In `#'x`, `#,x`, `#`x` the
             ;; `#` was accounted as a datum of its own: undo that.
             (define undo? (and hash-token (equal? hash-token "")))
             (loop end brace-depth depth #f
                   (if (and undo? token-counted?) (sub1 count) count)
                   #t
                   (if (and undo? (not token-counted?)) (add1 commented) commented)
                   #f #f
             ) ; end loop
            ) ; end quote-like prefix
            (else
             (loop end brace-depth depth #f count pending? commented #f #f)
            ) ; end whitespace or nested prefix
          ) ; end cond
         ) ; end delimiter
         ((eq? kind 'datum-comment)
          (copy!)
          (loop end brace-depth depth #f
                count pending? (if top? (add1 commented) commented) #f #f
          ) ; end loop
         ) ; end datum comment marker
         ((memq kind '(line-comment block-comment))
          (copy!)
          (loop end brace-depth depth #f count pending? commented #f #f)
         ) ; end comment
         ((not top?)
          (copy!)
          (loop end brace-depth depth #t count pending? commented #f #f)
         ) ; end nested token character
         (in-token?
          (cond
            ((and (eq? kind 'atom)
                  token-counted?
                  (= count 1)
                  ;; the character right after a token's `#` belongs to
                  ;; the token: `#:size` is a keyword, not `#` with a
                  ;; format spec
                  (not (and (= index (add1 token-start))
                            (char=? (string-ref source token-start) #\#)
                       ) ; end and
                  ) ; end not
                  (explicit-suffix-at? source index escaped?)
             ) ; end and
             (values 'suffix index)
            ) ; end suffix inside the first datum's token
            (else
             (copy!)
             (loop end brace-depth depth #t
                   count pending? commented token-start token-counted?
             ) ; end loop
            ) ; end token character
          ) ; end cond
         ) ; end top-level token continues
         ((and (eq? kind 'atom)
               (= count 1)
               (not pending?)
               (zero? commented)
               (explicit-suffix-at? source index escaped?)
          ) ; end and
          (values 'suffix index)
         ) ; end suffix after a complete datum
         (else
          (define-values (next-count next-commented counted?)
            (begin-datum #f)
          ) ; end define-values
          (copy!)
          (loop end brace-depth depth #t
                next-count #f next-commented index counted?
          ) ; end loop
         ) ; end top-level token starts
       ) ; end cond
      ) ; end more source
    ) ; end cond
  ) ; end let loop
) ; end define scan-expression

;; `#` tokens that form one datum with what follows them directly.
(define string-prefix-tokens '("" "rx" "px" "rx#" "px#"))

(define (compound-prefix? token)
  (or (member token '("" "s" "&" "fl" "fx"))
      (regexp-match? #rx"^(hash|[0-9]+$|fl[0-9]+$|fx[0-9]+$)" token)
  ) ; end or
) ; end define compound-prefix?

;; Scans the suffix of an interpolation, from its `!` or `:` to the
;; closing `}`.  Returns (values close-start close-end): the extent of
;; the closing brace, which is one character unless it was written as
;; a string escape.  With an output port, writes the suffix text
;; before the closing brace.
(define (scan-suffix source start interpolation-start escaped? out)
  (define length (string-length source))
  (let loop ((index start))
    (cond
      ((>= index length)
       (scan-error "unclosed interpolation in template string" interpolation-start #t)
      ) ; end end of source
      (else
       (define ch (string-ref source index))
       (cond
         ((and escaped?
               (char=? ch #\\)
          ) ; end and
          ;; the macro sees the character the escape stands for, so a
          ;; brace written as an escape is a brace here too
          (define-values (decoded next) (decode-string-escape source index))
          (cond
            ((eqv? decoded #\})
             (values index next)
            ) ; end closing brace
            ((eqv? decoded #\{)
             (when out
               (write-string source out index next)
             ) ; end when out
             (loop (scan-interpolation source next escaped? out))
            ) ; end nested field
            (else
             (when out
               (write-string source out index next)
             ) ; end when out
             (loop next)
            ) ; end other escape
          ) ; end cond
         ) ; end string escape
         ((and escaped?
               (char=? ch #\")
          ) ; end and
          ;; an unescaped quote: taken as a Racket string, as before
          ;; the suffix had rules of its own (a quote used as a fill
          ;; character is written `\"`)
          (define end (find-racket-string-end source index))
          (when out
            (write-quoted-string source index end out)
          ) ; end when out
          (loop end)
         ) ; end raw quote
         ((char=? ch #\{)
          (when out
            (write-char ch out)
          ) ; end when out
          (loop (scan-interpolation source (add1 index) escaped? out))
         ) ; end nested field
         ((char=? ch #\})
          (values index (add1 index))
         ) ; end closing brace
         (else
          (when out
            (write-char ch out)
          ) ; end when out
          (loop (add1 index))
         ) ; end suffix character
       ) ; end cond
      ) ; end more source
    ) ; end cond
  ) ; end let loop
) ; end define scan-suffix

;; ----------------------------------------------------------------
;; Suffix candidates

;; #t when the `!` or `:` at `index` can start a suffix:
;;   `!` followed by s, r or a;
;;   `:` followed by the end of the interpolation, by a character that
;;       can start a format spec, or by any character and then an
;;       alignment character (fill + align).
;; The rewrite (escaped? = #t) must agree with the macro, which sees
;; the same text after the string reader has processed the suffix.  So
;; the rewrite accepts a candidate when the rule holds for the
;; characters as written or for the characters the escapes stand for
;; (`{x:\x64}` is `{x:d}`).
(define (explicit-suffix-at? source index escaped?)
  (define length (string-length source))
  (define ch (string-ref source index))
  (cond
    ((char=? ch #\!)
     (define-values (conversion _next) (spec-char source (add1 index) escaped?))
     (and conversion
          (memv conversion '(#\s #\r #\a))
          #t
     ) ; end and
    ) ; end conversion
    ((char=? ch #\:)
     (define raw-first
       (and (< (add1 index) length)
            (string-ref source (add1 index))
       ) ; end and
     ) ; end define raw-first
     (define raw-second
       (and (< (+ index 2) length)
            (string-ref source (+ index 2))
       ) ; end and
     ) ; end define raw-second
     (cond
       ((not raw-first)
        #t
       ) ; end empty format spec, rejected by the macro
       ((and escaped?
             (char=? raw-first #\})
        ) ; end and
        #t
       ) ; end empty format spec, rejected by the macro
       ((or (format-start-char? raw-first)
            (and raw-second
                 (alignment-char? raw-second)
            ) ; end and
        ) ; end or
        #t
       ) ; end as written
       (escaped?
        (define-values (first after-first) (spec-char source (add1 index) #t))
        (define-values (second _after-second) (spec-char source after-first #t))
        (and (or (and first (format-start-char? first))
                 (and first second (alignment-char? second))
             ) ; end or
             #t
        ) ; end and
       ) ; end as decoded
       (else
        #f
       ) ; end not a format spec
     ) ; end cond
    ) ; end format spec
    (else
     #f
    ) ; end other character
  ) ; end cond
) ; end define explicit-suffix-at?

;; The character at `index` of suffix text and the index after it.  In
;; escaped text a backslash sequence is one character.
(define (spec-char source index escaped?)
  (cond
    ((>= index (string-length source))
     (values #f index)
    ) ; end end of source
    ((and escaped?
          (char=? (string-ref source index) #\\)
     ) ; end and
     (decode-string-escape source index)
    ) ; end escape
    (else
     (values (string-ref source index) (add1 index))
    ) ; end plain character
  ) ; end cond
) ; end define spec-char

;; `index` is at a backslash inside string-literal source.  Returns
;; (values char next): the character the escape stands for (#f when it
;; is not a valid escape or stands for no character) and the index
;; just after the escape.
(define (decode-string-escape source index)
  (define length (string-length source))
  (define (digit-value ch radix)
    (define code (char->integer (char-downcase ch)))
    (define value
      (cond
        ((<= 48 code 57) (- code 48))
        ((<= 97 code 122) (+ 10 (- code 97)))
        (else radix)
      ) ; end cond
    ) ; end define value
    (and (< value radix)
         value
    ) ; end and
  ) ; end define digit-value
  ;; up to `limit` digits from `start`, keeping the value at most `maximum`
  (define (number-escape start limit radix maximum)
    (let loop ((position start)
               (value 0)
          ) ; end loop bindings
      (define digit
        (and (< position length)
             (< position (+ start limit))
             (digit-value (string-ref source position) radix)
        ) ; end and
      ) ; end define digit
      (cond
        ((and digit
              (<= (+ (* value radix) digit) maximum)
         ) ; end and
         (loop (add1 position) (+ (* value radix) digit))
        ) ; end digit
        ((= position start)
         (values #f position)
        ) ; end no digits
        ((or (<= #xD800 value #xDFFF)
             (> value #x10FFFF)
         ) ; end or
         (values #f position)
        ) ; end not a character
        (else
         (values (integer->char value) position)
        ) ; end character
      ) ; end cond
    ) ; end let loop
  ) ; end define number-escape
  (cond
    ((>= (add1 index) length)
     (values #f length)
    ) ; end trailing backslash
    (else
     (define ch (string-ref source (add1 index)))
     (define after (+ index 2))
     (case ch
       ((#\a) (values (integer->char 7) after))
       ((#\b) (values (integer->char 8) after))
       ((#\t) (values #\tab after))
       ((#\n) (values #\newline after))
       ((#\v) (values (integer->char 11) after))
       ((#\f) (values (integer->char 12) after))
       ((#\r) (values #\return after))
       ((#\e) (values (integer->char 27) after))
       ((#\" #\' #\\) (values ch after))
       ((#\x) (number-escape after 2 16 #xFF))
       ((#\u) (number-escape after 4 16 #xFFFF))
       ((#\U) (number-escape after 8 16 #x10FFFF))
       ((#\newline) (values #f after))
       (else
        (if (digit-value ch 8)
            (number-escape (add1 index) 3 8 #xFF)
            (values #f after)
        ) ; end if
       ) ; end octal or unknown
     ) ; end case
    ) ; end escape
  ) ; end cond
) ; end define decode-string-escape

(define (format-start-char? ch)
  (or (char-numeric? ch)
      (memv ch '(#\. #\< #\> #\^ #\= #\+ #\- #\space
                 #\# #\{ #\s #\d #\b #\o #\x #\X
                 #\f #\F #\e #\E #\g #\G #\%))
  ) ; end or
) ; end define format-start-char?

(define (alignment-char? ch)
  (memv ch '(#\< #\> #\^ #\=))
) ; end define alignment-char?

;; ----------------------------------------------------------------
;; String literal source
;;
;; The macros `#%tstring-fpl` / `#%tstring-tpl` receive the template
;; as one string and read each interpolation expression out of it
;; with `read-syntax`.  The string literal written by the rewrite goes
;; through the string reader once before the macro sees it.  So:
;;   - static text keeps its escapes (the string reader interprets
;;     them, as for any string literal);
;;   - an interpolation expression gets one extra level of escaping,
;;     so that the macro reads exactly the characters written in the
;;     source.  Without it `"\\n"` inside `{...}` was unescaped twice;
;;   - an interpolation suffix (`!r`, `:spec`) is static text again,
;;     and a replacement field nested in a format spec is an
;;     expression again.

;; Expression text: backslash and quote get a backslash.
(define (write-escaped source start end out)
  (let loop ((index start))
    (when (< index end)
      (define ch (string-ref source index))
      (when (or (char=? ch #\\)
                (char=? ch #\")
            ) ; end or
        (write-char #\\ out)
      ) ; end when needs escape
      (write-char ch out)
      (loop (add1 index))
    ) ; end when more
  ) ; end let loop
) ; end define write-escaped

;; A Racket string inside suffix text: its escapes are kept, its
;; delimiting quotes get a backslash.
(define (write-quoted-string source start end out)
  (let loop ((index start))
    (when (< index end)
      (define ch (string-ref source index))
      (cond
        ((and (char=? ch #\\)
              (< (add1 index) end)
         ) ; end and
         (write-char ch out)
         (write-char (string-ref source (add1 index)) out)
         (loop (+ index 2))
        ) ; end escape
        ((char=? ch #\")
         (write-string "\\\"" out)
         (loop (add1 index))
        ) ; end quote
        (else
         (write-char ch out)
         (loop (add1 index))
        ) ; end other character
      ) ; end cond
    ) ; end when more
  ) ; end let loop
) ; end define write-quoted-string

(define (template-literal-string-source source literal)
  (define out (open-output-string))
  (write-char #\" out)
  (scan-template-body source
                      (template-literal-quote-start literal)
                      (template-literal-prefix-start literal)
                      out
  ) ; end scan-template-body
  (write-char #\" out)
  (get-output-string out)
) ; end define template-literal-string-source

(define (template-form-head literal)
  (if (char=? (template-literal-kind literal) #\f)
      "(#%tstring-fpl"
      "(#%tstring-tpl"
  ) ; end if
) ; end define template-form-head

;; ----------------------------------------------------------------
;; First datum of a growing input (for the REPL reader)

;; Where a scan stopped, so that it can go on when more input has been
;; appended to the same text.
(struct datum-scan-state (index depth in-token? commented token-start started?))

(define initial-datum-scan-state (datum-scan-state 0 0 #f 0 #f #f))

;; Looks for the end of the first datum in `source`, starting from
;; `state`.  Returns
;;   (values 'complete end)     the first datum ends at `end`; nothing
;;                              at or after `end` was needed to decide
;;                              that, except the one delimiter that
;;                              ends a symbol or number;
;;   (values 'reader-directive index)
;;                              `#lang` or `#reader` ends at `index`;
;;                              what follows is the reader's to
;;                              delimit, not a matter of brackets;
;;   (values 'none state)       only whitespace and comments so far;
;;   (values 'incomplete state) a datum has started and the text ends
;;                              inside it.
;; A returned state is at the start of the lexeme that the end of the
;; text cut short; scanning resumes there, so text before it is not
;; scanned again.  Scan errors that more input cannot repair are
;; raised.
;;
;; This is a bracket-and-lexeme count, not the Racket reader.  Where
;; the two disagree (`#reader`, `#lang`) the caller sees the reader
;; ask for more input and falls back to feeding it whole lines.
(define (scan-first-datum source state)
  (define length (string-length source))
  (let loop ((index (datum-scan-state-index state))
             (depth (datum-scan-state-depth state))
             (in-token? (datum-scan-state-in-token? state))
             (commented (datum-scan-state-commented state))
             (token-start (datum-scan-state-token-start state))
             (started? (datum-scan-state-started? state))
        ) ; end loop bindings
    (define (stop)
      (values (if started? 'incomplete 'none)
              (datum-scan-state index depth in-token? commented token-start started?)
      ) ; end values
    ) ; end define stop
    (cond
      ((>= index length)
       (stop)
      ) ; end end of text
      (else
       (define ch (string-ref source index))
       (define-values (kind end) (scan-step/cut source index in-token?))
       ;; a top-level token ends before this lexeme (a cut lexeme is a
       ;; string here: nothing else that can be cut follows a token
       ;; without a delimiter in between)
       (define token-ended?
         (and in-token?
              (zero? depth)
              (not (token-kind? kind))
         ) ; end and
       ) ; end define token-ended?
       (define hash-token
         (and token-ended?
              token-start
              (char=? (string-ref source token-start) #\#)
              (substring source (add1 token-start) index)
         ) ; end and
       ) ; end define hash-token
       (define continues-hash-token?
         (and hash-token
              (or (and (memq kind '(string cut))
                       (member hash-token string-prefix-tokens)
                  ) ; end and
                  (and (eq? kind 'open)
                       (compound-prefix? hash-token)
                  ) ; end and
                  (and (eq? kind 'delim)
                       (memv ch '(#\' #\` #\,))
                       (equal? hash-token "")
                  ) ; end and
              ) ; end or
         ) ; end and
       ) ; end define continues-hash-token?
       (cond
         ((and (not (and token-ended? (not continues-hash-token?)))
               (or (eq? kind 'cut)
                   (and (= end length)
                        (not (template-literal? kind))
                        (not (memq kind '(string open close delim datum-comment)))
                   ) ; end and
               ) ; end or
          ) ; end and
          ;; the lexeme may go on in text that has not arrived yet
          (cond
            ((eq? kind 'line-comment)
             (stop)
            ) ; end comment
            ((and (eq? kind 'cut)
                  (char=? ch #\")
                  (string-illegal-escape-end source index)
             ) ; end and
             ;; a string with an escape the reader rejects: the reader
             ;; reports it at that point, closing quote or not
             => (lambda (end)
                  (values 'complete end)
                ) ; end lambda
            ) ; end rejected escape
            (else
             (values 'incomplete
                     (datum-scan-state index depth in-token? commented token-start #t)
             ) ; end values
            ) ; end incomplete
          ) ; end cond
         ) ; end cut lexeme
         (else
          (cond
            ((and token-ended?
                  (not continues-hash-token?)
             ) ; end and
             ;; the token is a whole top-level datum that ends at `index`
             (cond
               ((and hash-token
                     (member hash-token '("lang" "reader"))
                ) ; end and
                (values 'reader-directive index)
               ) ; end #lang or #reader
               ((positive? commented)
                (loop index depth #f (sub1 commented) #f started?)
               ) ; end commented out
               (else
                (values 'complete index)
               ) ; end first datum
             ) ; end cond
            ) ; end token datum
            ((or (template-literal? kind)
                 (memq kind '(string char here-string))
             ) ; end or
             (cond
               ((positive? depth)
                (loop end depth #f commented #f #t)
               ) ; end nested
               ((positive? commented)
                (loop end depth #f (sub1 commented) #f #t)
               ) ; end commented out
               (else
                (values 'complete end)
               ) ; end first datum
             ) ; end cond
            ) ; end self-delimiting datum
            ((eq? kind 'open)
             (loop end (add1 depth) #f commented #f #t)
            ) ; end open
            ((eq? kind 'close)
             (cond
               ((> depth 1)
                (loop end (sub1 depth) #f commented #f #t)
               ) ; end nested close
               ((and (= depth 1)
                     (positive? commented)
                ) ; end and
                (loop end 0 #f (sub1 commented) #f #t)
               ) ; end commented out
               (else
                ;; closes the first datum, or is a stray closer that
                ;; the reader reports
                (values 'complete end)
               ) ; end first datum
             ) ; end cond
            ) ; end close
            ((eq? kind 'datum-comment)
             (loop end depth #f
                   (if (zero? depth) (add1 commented) commented)
                   #f #t
             ) ; end loop
            ) ; end datum comment marker
            ((eq? kind 'delim)
             (loop end depth #f commented #f
                   (or started? (not (char-whitespace? ch)))
             ) ; end loop
            ) ; end delimiter
            ((memq kind '(line-comment block-comment))
             (loop end depth #f commented #f started?)
            ) ; end comment
            (else
             (loop end depth #t commented
                   (if in-token? token-start index)
                   #t
             ) ; end loop
            ) ; end token character
          ) ; end cond
         ) ; end whole lexeme
       ) ; end cond
      ) ; end more text
    ) ; end cond
  ) ; end let loop
) ; end define scan-first-datum

;; `scan-step`, with "the text ended inside this lexeme" reported as
;; kind 'cut instead of raised.
(define (scan-step/cut source index in-token?)
  (with-handlers ((exn:fail:tstring-scan?
                   (lambda (exn)
                     (if (exn:fail:tstring-scan-eof? exn)
                         (values 'cut index)
                         (raise exn)
                     ) ; end if
                   ) ; end lambda
                  ) ; end exn:fail:tstring-scan?
                 ) ; end handlers
    (scan-step source index in-token?)
  ) ; end with-handlers
) ; end define scan-step/cut

;; ----------------------------------------------------------------
;; Rewrite

;; When scanning `source` raises a scan error: the index where the
;; top-level lexeme that raised it starts (for nested templates, the
;; start of the outermost one).  The text before that index scans
;; without error.  #f when the whole of `source` scans.  One pass.
(define (clean-prefix-end source (dialect 'racket))
  (define good 0)
  (with-handlers ((exn:fail:tstring-scan?
                   (lambda (_exn)
                     good
                   ) ; end lambda
                  ) ; end exn:fail:tstring-scan?
                 ) ; end handlers
    (transform-core source
                    dialect
                    (lambda (_start end)
                      (set! good end)
                    ) ; end lambda
                    (lambda (literal)
                      (set! good (template-literal-end literal))
                    ) ; end lambda
    ) ; end transform-core
    #f
  ) ; end with-handlers
) ; end define clean-prefix-end

;; Walks `source` once.  `emit-source!` gets each [start, end) range
;; that is copied unchanged; `emit-template!` gets each template
;; literal.  `dialect` is 'racket or 'at-exp.
(define (transform-core source dialect emit-source! emit-template!)
  (case dialect
    ((racket)
     (transform-core/racket source emit-source! emit-template!)
    ) ; end racket
    ((at-exp)
     (transform-core/at-exp source emit-source! emit-template!)
    ) ; end at-exp
    (else
     (raise-argument-error 'transform-template-prefixes "(or/c 'racket 'at-exp)" dialect)
    ) ; end unknown
  ) ; end case
) ; end define transform-core

(define (transform-core/racket source emit-source! emit-template!)
  (define length (string-length source))
  (let loop ((index 0)
             (in-token? #f)
        ) ; end loop bindings
    (when (< index length)
      (define-values (kind end) (scan-step source index in-token?))
      (cond
        ((template-literal? kind)
         (emit-template! kind)
         (loop end #f)
        ) ; end template literal
        (else
         (emit-source! index end)
         (loop end (token-kind? kind))
        ) ; end unchanged lexeme
      ) ; end cond
    ) ; end when more source
  ) ; end let loop
) ; end define transform-core/racket

;; The at-exp dialect: Racket code in which `@` at the start of a
;; token begins an @-form
;;
;;     @ cmd [ datum ... ] { text body }
;;
;; with each of the three parts optional and nothing between them.
;;
;; Handled:
;;   - a text body `{...}` (balanced braces) is text: no character in
;;     it starts a string, comment, `|...|` symbol or template, and a
;;     template written in it is left alone;
;;   - the alternative delimiters `|{...}|`, `|<<{...}>>|` and so on,
;;     with their `|@` / `|<<@` escapes;
;;   - an `@` in a text body escapes to an @-form; its cmd and datum
;;     parts are Racket code again and templates there are rewritten
;;     (`@list{total: @f"{x:>5}"}`);
;;   - `@;` line comments and `@;{...}` comments;
;;   - `@|...|` (Racket code up to the closing bar), `@"..."`, and the
;;     quote-like prefixes before a cmd.
;; Not handled:
;;   - @-forms inside an interpolation or anywhere else inside a
;;     template (the macro reads interpolations with the plain reader);
;;   - an `@` inside `@|...|`;
;;   - a `{` that follows the cmd or datum part only after whitespace
;;     is, as in the at-exp reader, not a text body: it is an ordinary
;;     Racket brace.
(define (transform-core/at-exp source emit-source! emit-template!)
  (define length (string-length source))
  (define (char-at index)
    (and (< index length)
         (string-ref source index)
    ) ; end and
  ) ; end define char-at
  (define (matches-at? text index)
    (define text-length (string-length text))
    (and (<= (+ index text-length) length)
         (let loop ((offset 0))
           (cond
             ((= offset text-length) #t)
             ((char=? (string-ref text offset) (string-ref source (+ index offset)))
              (loop (add1 offset))
             ) ; end same character
             (else #f)
           ) ; end cond
         ) ; end let loop
    ) ; end and
  ) ; end define matches-at?
  (define (opener-punctuation? ch)
    (not (or (char-alphabetic? ch)
             (char-numeric? ch)
             (char-whitespace? ch)
             (memv ch '(#\{ #\} #\@ #\|))
         ) ; end or
    ) ; end not
  ) ; end define opener-punctuation?
  (define (mirror ch)
    (case ch
      ((#\() #\))
      ((#\)) #\()
      ((#\[) #\])
      ((#\]) #\[)
      ((#\<) #\>)
      ((#\>) #\<)
      (else ch)
    ) ; end case
  ) ; end define mirror
  ;; #f, or (vector opener closer escape) for the text body that
  ;; starts at `index`; for a plain `{` the escape is "@"
  (define (text-opener-at index)
    (define ch (char-at index))
    (cond
      ((eqv? ch #\{)
       (vector "{" "}" "@")
      ) ; end plain body
      ((eqv? ch #\|)
       (let loop ((position (add1 index)))
         (define next (char-at position))
         (cond
           ((eqv? next #\{)
            (define punctuation (substring source (add1 index) position))
            (vector (string-append "|" punctuation "{")
                    (string-append "}"
                                   (list->string
                                    (reverse (map mirror (string->list punctuation)))
                                   ) ; end list->string
                                   "|"
                    ) ; end string-append
                    (string-append "|" punctuation "@")
            ) ; end vector
           ) ; end alternative body
           ((and next
                 (opener-punctuation? next)
            ) ; end and
            (loop (add1 position))
           ) ; end punctuation
           (else #f)
         ) ; end cond
       ) ; end let loop
      ) ; end bar
      (else #f)
    ) ; end cond
  ) ; end define text-opener-at
  (define (token-delimiter? ch)
    (or (char-whitespace? ch)
        (memv ch '(#\( #\) #\[ #\] #\{ #\} #\" #\, #\' #\` #\;))
    ) ; end or
  ) ; end define token-delimiter?
  (define (emit-lexeme! index in-token?)
    (define-values (kind end) (scan-step source index in-token?))
    (if (template-literal? kind)
        (emit-template! kind)
        (emit-source! index end)
    ) ; end if
    (values kind end)
  ) ; end define emit-lexeme!

  ;; A text body from its opener; returns the index after its closer.
  ;; With `escapes?` #f (an `@;{...}` comment) nothing in it is code.
  (define (text-mode start opener-info escapes?)
    (define opener (vector-ref opener-info 0))
    (define closer (vector-ref opener-info 1))
    (define escape (vector-ref opener-info 2))
    (emit-source! start (+ start (string-length opener)))
    (let loop ((index (+ start (string-length opener)))
               (depth 1)
          ) ; end loop bindings
      (cond
        ((>= index length)
         length
        ) ; end end of source
        ((matches-at? closer index)
         (define end (+ index (string-length closer)))
         (emit-source! index end)
         (if (= depth 1)
             end
             (loop end (sub1 depth))
         ) ; end if
        ) ; end closer
        ((matches-at? opener index)
         (define end (+ index (string-length opener)))
         (emit-source! index end)
         (loop end (add1 depth))
        ) ; end nested opener
        ((and escapes?
              (matches-at? escape index)
         ) ; end and
         (define at-index (+ index (sub1 (string-length escape))))
         (emit-source! index at-index)
         (loop (racket-mode at-index #t) depth)
        ) ; end escape to an @-form
        (else
         (emit-source! index (add1 index))
         (loop (add1 index) depth)
        ) ; end text character
      ) ; end cond
    ) ; end let loop
  ) ; end define text-mode

  ;; Racket code inside `@|...|`, from just after the opening bar;
  ;; returns the index after the closing bar.
  (define (bars-mode start)
    (let loop ((index start)
               (in-token? #f)
          ) ; end loop bindings
      (cond
        ((>= index length)
         length
        ) ; end end of source
        ((char=? (string-ref source index) #\|)
         (emit-source! index (add1 index))
         (add1 index)
        ) ; end closing bar
        ((and (not in-token?)
              (read-template-literal source index #t)
         ) ; end and
         => (lambda (literal)
              (emit-template! literal)
              (loop (template-literal-end literal) #f)
            ) ; end lambda
        ) ; end template right after the bar
        (else
         (define-values (kind end) (emit-lexeme! index in-token?))
         (loop end (token-kind? kind))
        ) ; end lexeme
      ) ; end cond
    ) ; end let loop
  ) ; end define bars-mode

  ;; Racket code from `start`.  With `single-form?`, `start` is at an
  ;; `@` inside a text body and the result is the index after that one
  ;; @-form; otherwise the code runs to the end of the source.
  ;;   stack     one flag per open bracket: #t when the bracket is the
  ;;             cmd or datum part of an @-form;
  ;;   head      #f, 'cmd (just after `@` and its prefixes) or 'after
  ;;             (a part of an @-form's head ended exactly here);
  ;;   at-token? the current token is the cmd of an @-form.
  (define (racket-mode start single-form?)
    (let loop ((index start)
               (in-token? #f)
               (stack '())
               (head #f)
               (at-token? #f)
          ) ; end loop bindings
      ;; an @-form ended at `position`
      (define (form-done position)
        (if (and single-form?
                 (null? stack)
            ) ; end and
            position
            (loop position #f stack #f #f)
        ) ; end if
      ) ; end define form-done
      (cond
        ((eq? head 'after)
         (define opener-info (text-opener-at index))
         (cond
           (opener-info
            (form-done (text-mode index opener-info #t))
           ) ; end text body
           ((eqv? (char-at index) #\[)
            (emit-source! index (add1 index))
            (loop (add1 index) #f (cons #t stack) #f #f)
           ) ; end datum part
           (else
            (form-done index)
           ) ; end no more parts
         ) ; end cond
        ) ; end after a head part
        ((>= index length)
         length
        ) ; end end of source
        ((eq? head 'cmd)
         (define ch (string-ref source index))
         (define next (char-at (add1 index)))
         (cond
           ((memv ch '(#\' #\`))
            (emit-source! index (add1 index))
            (loop (add1 index) #f stack 'cmd #f)
           ) ; end quote prefix
           ((char=? ch #\,)
            (define end (if (eqv? next #\@) (+ index 2) (add1 index)))
            (emit-source! index end)
            (loop end #f stack 'cmd #f)
           ) ; end unquote prefix
           ((and (char=? ch #\#)
                 next
                 (memv next '(#\' #\` #\,))
            ) ; end and
            (define end
              (if (and (char=? next #\,)
                       (eqv? (char-at (+ index 2)) #\@)
                  ) ; end and
                  (+ index 3)
                  (+ index 2)
              ) ; end if
            ) ; end define end
            (emit-source! index end)
            (loop end #f stack 'cmd #f)
           ) ; end syntax quote prefix
           ((or (text-opener-at index)
                (char=? ch #\[)
            ) ; end or
            (loop index #f stack 'after #f)
           ) ; end no cmd
           ((char=? ch #\|)
            (emit-source! index (add1 index))
            (loop (bars-mode (add1 index)) #f stack 'after #f)
           ) ; end @|...|
           ((char=? ch #\()
            (emit-source! index (add1 index))
            (loop (add1 index) #f (cons #t stack) #f #f)
           ) ; end parenthesized cmd
           ((or (char-whitespace? ch)
                (memv ch '(#\) #\] #\}))
            ) ; end or
            (form-done index)
           ) ; end `@` without a form
           ((read-template-literal source index #t)
            => (lambda (literal)
                 (emit-template! literal)
                 (loop (template-literal-end literal) #f stack 'after #f)
               ) ; end lambda
           ) ; end template as cmd
           (else
            (define-values (kind end) (emit-lexeme! index #f))
            (if (token-kind? kind)
                (loop end #t stack #f #t)
                (loop end #f stack 'after #f)
            ) ; end if
           ) ; end cmd datum
         ) ; end cond
        ) ; end cmd
        (else
         (define ch (string-ref source index))
         (cond
           ((and at-token?
                 (or (char=? ch #\|)
                     (token-delimiter? ch)
                 ) ; end or
            ) ; end and
            (loop index #f stack 'after #f)
           ) ; end cmd token ended
           ((and (char=? ch #\@)
                 (not in-token?)
            ) ; end and
            (emit-source! index (add1 index))
            (cond
              ((eqv? (char-at (add1 index)) #\;)
               (define opener-info (text-opener-at (+ index 2)))
               (cond
                 (opener-info
                  (emit-source! (add1 index) (+ index 2))
                  (form-done (text-mode (+ index 2) opener-info #f))
                 ) ; end @;{...}
                 (else
                  (define end (find-line-comment-end source (add1 index)))
                  (emit-source! (add1 index) end)
                  (form-done end)
                 ) ; end @; line comment
               ) ; end cond
              ) ; end comment
              (else
               (loop (add1 index) #f stack 'cmd #f)
              ) ; end @-form
            ) ; end cond
           ) ; end @
           (else
            (define-values (kind end) (emit-lexeme! index in-token?))
            (cond
              ((eq? kind 'open)
               (loop end #f (cons #f stack) #f #f)
              ) ; end open
              ((eq? kind 'close)
               (cond
                 ((null? stack)
                  (loop end #f stack #f #f)
                 ) ; end stray closer
                 ((car stack)
                  (loop end #f (cdr stack) 'after #f)
                 ) ; end closes a head part
                 (else
                  (loop end #f (cdr stack) #f #f)
                 ) ; end ordinary closer
               ) ; end cond
              ) ; end close
              (else
               (define token? (token-kind? kind))
               (loop end token? stack #f (and at-token? token?))
              ) ; end other lexeme
            ) ; end cond
           ) ; end lexeme
         ) ; end cond
        ) ; end Racket code
      ) ; end cond
    ) ; end let loop
  ) ; end define racket-mode

  (racket-mode 0 #f)
  (void)
) ; end define transform-core/at-exp

(define (transform-template-prefixes source #:dialect (dialect 'racket))
  (define out (open-output-string))
  (transform-core
   source
   dialect
   (lambda (start end)
     (write-string source out start end)
   ) ; end lambda
   (lambda (literal)
     (write-string (template-form-head literal) out)
     (write-char #\space out)
     (write-char #\" out)
     (scan-template-body source
                         (template-literal-quote-start literal)
                         (template-literal-prefix-start literal)
                         out
     ) ; end scan-template-body
     (write-string "\")" out)
   ) ; end lambda
  ) ; end transform-core
  (get-output-string out)
) ; end define transform-template-prefixes

;; Returns (values transformed consumed ends).  Both vectors are
;; indexed by a byte count into the UTF-8 encoding of `transformed`
;; and have one more element than that encoding has bytes.
;;   consumed[p]: how many characters of `source` have been consumed
;;                once the first p bytes have been read (a rewritten
;;                template counts as consumed in full from its first
;;                byte on);
;;   ends[p]:     the index in `source` that corresponds to "just
;;                after byte p - 1".  For copied text this equals
;;                consumed[p].  In a rewritten template the form head
;;                ends at the opening quote, the string starts at the
;;                opening quote and ends at the end of the literal,
;;                and so does the closing parenthesis; a reader that
;;                asks for a location at each datum boundary therefore
;;                gets the extent of the prefix character for the
;;                macro name and the extent of the quoted text for the
;;                string.
(define (transform-template-prefixes/locations source #:dialect (dialect 'racket))
  (define out (open-output-string))
  (define consumed-rev '(0))
  (define ends-rev '(0))
  (define (record! byte-count consumed end)
    (for ((_index (in-range byte-count)))
      (set! consumed-rev (cons consumed consumed-rev))
      (set! ends-rev (cons end ends-rev))
    ) ; end for
  ) ; end define record!
  (define (emit-generated! text consumed end)
    (write-string text out)
    (record! (string-utf-8-length text) consumed end)
  ) ; end define emit-generated!
  (transform-core
   source
   dialect
   (lambda (start end)
     (write-string source out start end)
     (for ((index (in-range start end)))
       (record! (char-utf-8-length (string-ref source index))
                (add1 index)
                (add1 index)
       ) ; end record!
     ) ; end for
   ) ; end lambda
   (lambda (literal)
     (define literal-end (template-literal-end literal))
     (define quote-start (template-literal-quote-start literal))
     (define string-source (template-literal-string-source source literal))
     (define string-length-1 (sub1 (string-length string-source)))
     (emit-generated! (template-form-head literal) literal-end quote-start)
     (emit-generated! " " literal-end quote-start)
     (emit-generated! (substring string-source 0 string-length-1)
                      literal-end
                      (add1 quote-start)
     ) ; end emit-generated!
     (emit-generated! "\"" literal-end literal-end)
     (emit-generated! ")" literal-end literal-end)
   ) ; end lambda
  ) ; end transform-core
  (values (get-output-string out)
          (list->vector (reverse consumed-rev))
          (list->vector (reverse ends-rev))
  ) ; end values
) ; end define transform-template-prefixes/locations

(define (transform-template-prefixes/positions source)
  (define-values (transformed consumed _ends)
    (transform-template-prefixes/locations source)
  ) ; end define-values
  (values transformed consumed)
) ; end define transform-template-prefixes/positions
