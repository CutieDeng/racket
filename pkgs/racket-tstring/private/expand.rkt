#lang racket/base

(require
 racket/format
 "template.rkt"
 "render.rkt"
 (for-syntax
  racket/base
  racket/port
  racket/string
  syntax/strip-context
  "parse.rkt"
  "source-transform.rkt"
  "source-location.rkt"
 ) ; end for-syntax
) ; end require

(provide
 tpl
 fpl
 typed-tpl
 typed-fpl
 (rename-out (tpl #%tstring-tpl)
             (fpl #%tstring-fpl)
 ) ; end rename-out
) ; end provide

(define-syntax (tpl stx)
  (syntax-case stx ()
    ((_ input)
     (string? (syntax-e #'input))
     (expand-template 'tpl stx #'input)
    ) ; end literal string case
    (_
     (raise-syntax-error 'tpl "expected a string literal" stx)
    ) ; end invalid syntax
  ) ; end syntax-case
) ; end define-syntax tpl

(define-syntax (fpl stx)
  (syntax-case stx ()
    ((_ input)
     (string? (syntax-e #'input))
     (expand-fstring 'fpl stx #'input)
    ) ; end literal string case
    (_
     (raise-syntax-error 'fpl "expected a string literal" stx)
    ) ; end invalid syntax
  ) ; end syntax-case
) ; end define-syntax fpl

(define-syntax (typed-tpl stx)
  (syntax-case stx ()
    ((_ input)
     (string? (syntax-e #'input))
     (expand-template 'tpl
                      stx
                      #'input
                      #:template-id (use-site-id stx '#%tstring-template)
                      #:interpolation-id (use-site-id stx '#%tstring-interpolation)
                      #:format-id (use-site-id stx '#%tstring-format-fstring-value)
     ) ; end expand-template
    ) ; end literal string case
    (_
     (raise-syntax-error 'tpl "expected a string literal" stx)
    ) ; end invalid syntax
  ) ; end syntax-case
) ; end define-syntax typed-tpl

(define-syntax (typed-fpl stx)
  (syntax-case stx ()
    ((_ input)
     (string? (syntax-e #'input))
     (expand-fstring 'fpl
                     stx
                     #'input
                     #:format-id (use-site-id stx '#%tstring-format-fstring-value)
     ) ; end expand-fstring
    ) ; end literal string case
    (_
     (raise-syntax-error 'fpl "expected a string literal" stx)
    ) ; end invalid syntax
  ) ; end syntax-case
) ; end define-syntax typed-fpl

(define-for-syntax (use-site-id context-stx symbol)
  (datum->syntax context-stx symbol context-stx context-stx)
) ; end define-for-syntax use-site-id

(define-for-syntax (expand-template who context-stx input-stx
                                    #:template-id (template-id #'unchecked-template)
                                    #:interpolation-id (interpolation-id #'unchecked-interpolation)
                                    #:format-id (format-id #'format-fstring-value))
  (define-values (strings expression-infos)
    (parse-template-parts who
                          context-stx
                          input-stx
                          #:format-id format-id
    ) ; end parse-template-parts
  ) ; end define-values
  #`(#,template-id
     (list #,@(map datum->syntax-literal strings))
     (list #,@(map (lambda (expression-info)
                     (interpolation-syntax expression-info interpolation-id)
                   ) ; end lambda
                   expression-infos
             ) ; end map
     ) ; end list
    ) ; end template
) ; end define-for-syntax expand-template

(define-for-syntax (expand-fstring who context-stx input-stx
                                   #:format-id (format-id #'format-fstring-value))
  (define-values (strings expression-infos)
    (parse-template-parts who
                          context-stx
                          input-stx
                          #:format-id format-id
    ) ; end parse-template-parts
  ) ; end define-values
  (cond
    ((null? expression-infos)
     (datum->syntax-literal (car strings))
    ) ; end static f-string
    (else
     #`(string-append #,@(fstring-append-parts strings expression-infos format-id))
    ) ; end dynamic f-string
  ) ; end cond
) ; end define-for-syntax expand-fstring

(define-for-syntax (parse-template-parts who context-stx input-stx
                                         #:format-id (format-id #'format-fstring-value))
  (with-handlers ((exn:fail:syntax?
                   (lambda (exn)
                     (raise exn)
                   ) ; end lambda
                  ) ; end exn:fail:syntax?
                  (exn:fail?
                   (lambda (exn)
                     (raise-syntax-error who
                                         (exn-message exn)
                                         context-stx
                     ) ; end raise-syntax-error
                   ) ; end lambda
                  ) ; end exn:fail?
                 ) ; end handlers
    (define-values (strings expression-sources offsets)
      (parse-template-string/offsets (syntax-e input-stx))
    ) ; end define-values
    (define locate (template-content-locator input-stx))
    (values strings
            (map (lambda (source offset)
                   (source-string->expression-info who
                                                   context-stx
                                                   source
                                                   #:format-id format-id
                                                   #:location
                                                   (and locate
                                                        (call-with-values
                                                         (lambda ()
                                                           (locate offset)
                                                         ) ; end lambda
                                                         (lambda (line column position)
                                                           (vector (syntax-source input-stx)
                                                                   line
                                                                   column
                                                                   position
                                                           ) ; end vector
                                                         ) ; end lambda
                                                        ) ; end call-with-values
                                                   ) ; end and
                   ) ; end source-string->expression-info
                 ) ; end lambda
                 expression-sources
                 offsets
            ) ; end map
    ) ; end values
  ) ; end with-handlers
) ; end define-for-syntax parse-template-parts

;; Maps an index in the template string to the source location of
;; that character, or #f when the mapping is not known to be exact.
;;
;; It is exact when the string literal's span equals the length of its
;; value plus the two quotes: every string escape is shorter in the
;; value than in the source, so equal lengths mean the literal has no
;; escapes and its value is its source text, character for character.
;; (A carriage return is excluded because "\r\n" counts as one
;; position.)  With escapes in the literal the interpolations keep the
;; location of the whole template form, as before.
(define-for-syntax (template-content-locator input-stx)
  (define value (syntax-e input-stx))
  (define position (syntax-position input-stx))
  (define span (syntax-span input-stx))
  (and position
       span
       (= span (+ 2 (string-length value)))
       (not (for/or ((ch (in-string value)))
              (char=? ch #\return)
            ) ; end for/or
       ) ; end not
       (make-source-locator value
                            (syntax-line input-stx)
                            (and (syntax-column input-stx)
                                 (add1 (syntax-column input-stx))
                            ) ; end and
                            (add1 position)
       ) ; end make-source-locator
  ) ; end and
) ; end define-for-syntax template-content-locator

;; `location` is #f or (vector source-name line column position) for
;; the first character of `source`.
(define-for-syntax (source-string->expression-info who context-stx source
                                                   #:format-depth (format-depth 0)
                                                   #:format-id (format-id #'format-fstring-value)
                                                   #:location (location #f))
  (define-values (expression-source suffix-source)
    (split-interpolation-source source)
  ) ; end define-values
  (define source-name
    (if location
        (vector-ref location 0)
        'template-interpolation
    ) ; end if
  ) ; end define source-name
  (define port
    (cond
      (location
       ;; read through a port that reports locations in the module's
       ;; source, also after a nested template
       (define-values (transformed _consumed ends)
         (transform-template-prefixes/locations expression-source)
       ) ; end define-values
       (define-values (located-port _consumed-bytes)
         (open-transformed-input-port source-name
                                      transformed
                                      ends
                                      (make-source-locator expression-source
                                                           (vector-ref location 1)
                                                           (vector-ref location 2)
                                                           (vector-ref location 3)
                                      ) ; end make-source-locator
         ) ; end open-transformed-input-port
       ) ; end define-values
       located-port
      ) ; end located
      (else
       (open-input-string (transform-template-prefixes expression-source))
      ) ; end unlocated
    ) ; end cond
  ) ; end define port
  (define expression-stx (read-syntax source-name port))
  (when (eof-object? expression-stx)
    (raise-syntax-error who "empty interpolation is not allowed" context-stx)
  ) ; end when eof
  (define extra-stx (read-syntax source-name port))
  (unless (eof-object? extra-stx)
    (raise-syntax-error
     who
     "interpolation must contain exactly one expression; use ! for conversions or : for format specs"
     context-stx
    ) ; end raise-syntax-error
  ) ; end unless eof
  (define-values (conversion format-spec)
    (parse-interpolation-suffix suffix-source)
  ) ; end define-values
  (define format-spec-stx
    (format-spec-string->syntax who
                                context-stx
                                format-spec
                                format-depth
                                format-id
    ) ; end format-spec-string->syntax
  ) ; end define format-spec-stx
  (list (if location
            ;; the template's lexical context, the expression's own
            ;; source locations
            (replace-context context-stx expression-stx)
            (datum->syntax context-stx
                           (syntax->datum expression-stx)
                           context-stx
                           context-stx
            ) ; end datum->syntax
        ) ; end if
        format-spec-stx
        conversion
        expression-source
  ) ; end list
) ; end define-for-syntax source-string->expression-info

(define-for-syntax (format-spec-string->syntax who context-stx format-spec format-depth format-id)
  (cond
    ((not format-spec)
     #'#f
    ) ; end no format spec
    (else
     ;; The expressions of fields nested in a format spec are read
     ;; without a location of their own: the spec has been through the
     ;; string reader, so offsets in it are not offsets in the source.
     (define-values (strings expression-sources)
       (parse-format-spec-string format-spec)
     ) ; end define-values
     (when (and (positive? format-depth)
                (not (null? expression-sources))
           ) ; end and
       (raise-syntax-error
        who
        "nested replacement fields in format specs may not contain more deeply nested fields"
        context-stx
       ) ; end raise-syntax-error
     ) ; end when too deep
     (define expression-infos
       (map (lambda (source)
             (source-string->expression-info who
                                              context-stx
                                              source
                                              #:format-depth (add1 format-depth)
                                              #:format-id format-id
              ) ; end source-string->expression-info
            ) ; end lambda
            expression-sources
       ) ; end map
     ) ; end define expression-infos
     (cond
       ((null? expression-infos)
        (datum->syntax-literal (car strings))
       ) ; end static format spec
       (else
        #`(string-append #,@(fstring-append-parts strings expression-infos format-id))
       ) ; end dynamic format spec
     ) ; end cond
    ) ; end format spec
  ) ; end cond
) ; end define-for-syntax format-spec-string->syntax

(define-for-syntax (split-interpolation-source source)
  (define suffix-index (find-explicit-suffix-index source))
  (cond
    (suffix-index
     (values (substring source 0 suffix-index)
             (substring source suffix-index)
     ) ; end values
    ) ; end suffix found
    (else
     (values source "")
    ) ; end no suffix
  ) ; end cond
) ; end define-for-syntax split-interpolation-source

(define-for-syntax (parse-interpolation-suffix suffix)
  (define format-colon-index (string-index suffix #\:))
  (when (and format-colon-index
             (format-spec-contains-newline?
              (substring suffix (add1 format-colon-index))
             ) ; end format-spec-contains-newline?
        ) ; end and
    (raise-arguments-error 'parse-interpolation-suffix
                           "newlines are not allowed in format specs"
                           "suffix"
                           suffix
    ) ; end raise-arguments-error
  ) ; end when newline
  (define text (string-trim suffix))
  (cond
    ((equal? text "")
     (values "" #f)
    ) ; end empty suffix
    (else
     (define conversion "")
     (define rest text)
     (when (char=? (string-ref rest 0) #\!)
       (when (= (string-length rest) 1)
         (raise-arguments-error 'parse-interpolation-suffix
                                "missing conversion after !"
                                "suffix"
                                suffix
         ) ; end raise-arguments-error
       ) ; end when missing conversion
       (define conversion-char (string-ref rest 1))
       (unless (memv conversion-char '(#\s #\r #\a))
         (raise-arguments-error 'parse-interpolation-suffix
                                "unsupported conversion; expected !s, !r, or !a"
                                "suffix"
                                suffix
         ) ; end raise-arguments-error
       ) ; end unless supported conversion
       (set! conversion (string conversion-char))
       (set! rest (string-trim (substring rest 2)))
     ) ; end when conversion
     (define format-spec #f)
     (cond
       ((equal? rest "")
        (void)
       ) ; end no format spec
       ((char=? (string-ref rest 0) #\:)
        (define parsed-format-spec (substring rest 1))
        (when (format-spec-contains-newline? parsed-format-spec)
          (raise-arguments-error 'parse-interpolation-suffix
                                 "newlines are not allowed in format specs"
                                 "suffix"
                                 suffix
          ) ; end raise-arguments-error
        ) ; end when newline
        (set! format-spec parsed-format-spec)
        (set! rest "")
       ) ; end format spec
       (else
        (raise-arguments-error 'parse-interpolation-suffix
                               "extra text after interpolation expression; use ! for conversions or : for format specs"
                               "suffix"
                               suffix
        ) ; end raise-arguments-error
       ) ; end invalid suffix
     ) ; end cond
     (values conversion format-spec)
    ) ; end non-empty suffix
  ) ; end cond
) ; end define-for-syntax parse-interpolation-suffix

(define-for-syntax (string-index text target)
  (let loop ((index 0))
    (cond
      ((= index (string-length text))
       #f
      ) ; end not found
      ((char=? (string-ref text index) target)
       index
      ) ; end found
      (else
       (loop (add1 index))
      ) ; end continue
    ) ; end cond
  ) ; end let loop
) ; end define-for-syntax string-index

(define-for-syntax (format-spec-contains-newline? text)
  (let loop ((index 0))
    (cond
      ((= index (string-length text))
       #f
      ) ; end end
      ((memv (string-ref text index) '(#\newline #\return))
       #t
      ) ; end newline
      (else
       (loop (add1 index))
      ) ; end continue
    ) ; end cond
  ) ; end let loop
) ; end define-for-syntax format-spec-contains-newline?

(define-for-syntax (datum->syntax-literal value)
  #`'#,value
) ; end define-for-syntax datum->syntax-literal

(define-for-syntax (source-string->syntax who context-stx source)
  (define-values (expression-source _suffix-source)
    (split-interpolation-source source)
  ) ; end define-values
  (define port (open-input-string (transform-template-prefixes expression-source)))
  (define read-stx (read-syntax 'template-interpolation port))
  (when (eof-object? read-stx)
    (raise-syntax-error who "empty interpolation is not allowed" context-stx)
  ) ; end when eof
  (define extra-stx (read-syntax 'template-interpolation port))
  (unless (eof-object? extra-stx)
    (raise-syntax-error who "interpolation must contain exactly one expression" context-stx)
  ) ; end unless eof
  (datum->syntax context-stx
                 (syntax->datum read-stx)
                 context-stx
                 context-stx
  ) ; end datum->syntax
) ; end define-for-syntax source-string->syntax

(define-for-syntax (fstring-append-parts strings expression-infos format-id)
  (let loop ((strings strings)
             (expression-infos expression-infos)
        ) ; end loop bindings
    (cond
      ((null? expression-infos)
       (list (datum->syntax-literal (car strings)))
      ) ; end last static string
      (else
       (cons (datum->syntax-literal (car strings))
             (cons (fstring-interpolation-syntax (car expression-infos) format-id)
                   (loop (cdr strings)
                         (cdr expression-infos)
                   ) ; end loop
             ) ; end cons expression
       ) ; end cons string
      ) ; end more expressions
    ) ; end cond
  ) ; end let loop
) ; end define-for-syntax fstring-append-parts

(define-for-syntax (fstring-interpolation-syntax expression-info format-id)
  (define expression-stx (list-ref expression-info 0))
  (define format-spec-stx (list-ref expression-info 1))
  (define conversion (list-ref expression-info 2))
  #`(#,format-id #,expression-stx
                 #,format-spec-stx
                 '#,conversion
    ) ; end format-fstring-value
) ; end define-for-syntax fstring-interpolation-syntax

(define-for-syntax (interpolation-syntax expression-info interpolation-id)
  (define expression-stx (list-ref expression-info 0))
  (define format-spec-stx (list-ref expression-info 1))
  (define conversion (list-ref expression-info 2))
  (define expression-source (list-ref expression-info 3))
  #`(#,interpolation-id #,expression-stx
                        (quote-syntax #,expression-stx)
                        #,format-spec-stx
                        '#,conversion
                        '#,expression-source
    ) ; end interpolation
) ; end define-for-syntax interpolation-syntax

(define-for-syntax (nested-template-var-usages source)
  (define length (string-length source))
  (let loop ((index 0)
             (vars '())
        ) ; end loop bindings
    (cond
      ((= index length)
       vars
      ) ; end end of source
      ((char=? (string-ref source index) #\")
       (loop (find-racket-string-end source index)
             vars
       ) ; end loop
      ) ; end ordinary string
      ((template-prefix-at? source index)
       (define-values (content end-index)
         (find-template-literal-content source index)
       ) ; end define-values
       (define-values (_strings expression-sources)
         (parse-template-string content)
       ) ; end define-values
       (define nested-vars
         (foldl (lambda (expression-source acc)
                  (append-unique acc (source-string-var-usages expression-source))
                ) ; end lambda
                '()
                expression-sources
         ) ; end foldl
       ) ; end define nested-vars
       (loop end-index
             (append-unique vars nested-vars)
       ) ; end loop
      ) ; end nested template
      (else
       (loop (add1 index)
             vars
       ) ; end loop
      ) ; end source character
    ) ; end cond
  ) ; end let loop
) ; end define-for-syntax nested-template-var-usages

(define-for-syntax (source-string-var-usages source)
  (define expression-stx (source-string->syntax 'tpl #'here source))
  (append-unique (syntax-var-usages expression-stx)
                 (nested-template-var-usages source)
  ) ; end append-unique
) ; end define-for-syntax source-string-var-usages

(define-for-syntax (append-unique left right)
  (let loop ((items right)
             (result left)
        ) ; end loop bindings
    (cond
      ((null? items)
       result
      ) ; end no more items
      ((memq (car items) result)
       (loop (cdr items)
             result
       ) ; end loop
      ) ; end already present
      (else
       (loop (cdr items)
             (append result (list (car items)))
       ) ; end loop
      ) ; end new item
    ) ; end cond
  ) ; end let loop
) ; end define-for-syntax append-unique

(define-for-syntax (syntax-var-usages stx)
  (define seen '())
  (define ordered '())
  (define (add! sym)
    (unless (memq sym seen)
      (set! seen (cons sym seen))
      (set! ordered (cons sym ordered))
    ) ; end unless seen
  ) ; end define add!
  (define (walk datum quoted?)
    (cond
      ((symbol? datum)
       (unless quoted?
         (unless (memq datum '(tpl fpl #%tstring-tpl #%tstring-fpl))
           (add! datum)
         ) ; end unless tstring macro
       ) ; end unless quoted
      ) ; end symbol
      ((pair? datum)
       (define head (car datum))
       (define next-quoted?
         (or quoted?
             (and (symbol? head)
                  (memq head '(quote quote-syntax))
             ) ; end and
         ) ; end or
       ) ; end define next-quoted?
       (for ((item (in-list datum)))
         (walk item next-quoted?)
       ) ; end for
      ) ; end pair
      ((vector? datum)
       (for ((item (in-vector datum)))
         (walk item quoted?)
       ) ; end for
      ) ; end vector
      (else
       (void)
      ) ; end other datum
    ) ; end cond
  ) ; end define walk
  (walk (syntax->datum stx) #f)
  (reverse ordered)
) ; end define-for-syntax syntax-var-usages
