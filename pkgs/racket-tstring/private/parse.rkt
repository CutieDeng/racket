#lang racket/base

(require
 "source-transform.rkt"
) ; end require

(provide
 parse-template-string
 parse-template-string/offsets
 parse-format-spec-string
) ; end provide

(define (parse-template-string input)
  (define-values (strings expressions _offsets)
    (parse-template-string/offsets input)
  ) ; end define-values
  (values strings expressions)
) ; end define parse-template-string

;; As `parse-template-string`, with a third value: for each
;; interpolation, the index in `input` of the first character after
;; its `{`.
(define (parse-template-string/offsets input)
  (unless (string? input)
    (raise-argument-error 'parse-template-string "string?" input)
  ) ; end unless string?
  (define length (string-length input))
  (let loop ((index 0)
             (strings '())
             (expressions '())
             (offsets '())
             (static-out (open-output-string))
        ) ; end loop bindings
    (cond
      ((= index length)
       (values (reverse (cons (get-output-string static-out) strings))
               (reverse expressions)
               (reverse offsets)
       ) ; end values
      ) ; end end of input
      (else
       (define ch (string-ref input index))
       (cond
         ((char=? ch #\{)
          (cond
            ((and (< (add1 index) length)
                  (char=? (string-ref input (add1 index)) #\{)
             ) ; end and
             (write-char #\{ static-out)
             (loop (+ index 2)
                   strings
                   expressions
                   offsets
                   static-out
             ) ; end loop
            ) ; end escaped left brace
            (else
             (define-values (expression next-index)
               (read-interpolation input (add1 index))
             ) ; end define-values
             (define static-part (get-output-string static-out))
             (loop next-index
                   (cons static-part strings)
                   (cons expression expressions)
                   (cons (add1 index) offsets)
                   (open-output-string)
             ) ; end loop
            ) ; end interpolation
          ) ; end cond left brace
         ) ; end left brace case
         ((char=? ch #\})
          (cond
            ((and (< (add1 index) length)
                  (char=? (string-ref input (add1 index)) #\})
             ) ; end and
             (write-char #\} static-out)
             (loop (+ index 2)
                   strings
                   expressions
                   offsets
                   static-out
             ) ; end loop
            ) ; end escaped right brace
            (else
             (raise-arguments-error 'parse-template-string
                                    "unmatched } in template string; use }} for a literal }"
                                    "input"
                                    input
                                    "index"
                                    index
             ) ; end raise-arguments-error
            ) ; end unmatched right brace
          ) ; end cond right brace
         ) ; end right brace case
         (else
          (write-char ch static-out)
          (loop (add1 index)
                strings
                expressions
                offsets
                static-out
          ) ; end loop
         ) ; end ordinary character
       ) ; end cond char dispatch
      ) ; end more input
    ) ; end cond
  ) ; end let loop
) ; end define parse-template-string/offsets

;; A format spec: plain text with `{...}` replacement fields.  Unlike
;; a template body it has no `{{` / `}}`: the interpolation that
;; contains the spec ends at its first unpaired `}`, so a spec can
;; never hold a literal brace.  Returns (values strings expressions).
(define (parse-format-spec-string input)
  (define length (string-length input))
  (let loop ((index 0)
             (strings '())
             (expressions '())
             (static-out (open-output-string))
        ) ; end loop bindings
    (cond
      ((= index length)
       (values (reverse (cons (get-output-string static-out) strings))
               (reverse expressions)
       ) ; end values
      ) ; end end of input
      ((char=? (string-ref input index) #\{)
       (define-values (expression next-index)
         (read-interpolation input (add1 index))
       ) ; end define-values
       (loop next-index
             (cons (get-output-string static-out) strings)
             (cons expression expressions)
             (open-output-string)
       ) ; end loop
      ) ; end replacement field
      ((char=? (string-ref input index) #\})
       (raise-arguments-error 'parse-template-string
                              "unmatched } in format spec"
                              "input"
                              input
                              "index"
                              index
       ) ; end raise-arguments-error
      ) ; end unmatched right brace
      (else
       (write-char (string-ref input index) static-out)
       (loop (add1 index) strings expressions static-out)
      ) ; end ordinary character
    ) ; end cond
  ) ; end let loop
) ; end define parse-format-spec-string

(define (read-interpolation input start-index)
  (define next-index
    (with-handlers ((exn:fail?
                     (lambda (exn)
                       (raise-arguments-error 'parse-template-string
                                              (exn-message exn)
                                              "input"
                                              input
                                              "index"
                                              start-index
                       ) ; end raise-arguments-error
                     ) ; end lambda
                    ) ; end exn:fail?
                   ) ; end handlers
      (find-interpolation-source-end input start-index)
    ) ; end with-handlers
  ) ; end define next-index
  (define expression (substring input start-index (sub1 next-index)))
  (when (string-blank? expression)
    (raise-arguments-error 'parse-template-string
                           "empty interpolation is not allowed"
                           "input"
                           input
                           "index"
                           start-index
    ) ; end raise-arguments-error
  ) ; end when empty expression
  (values expression next-index)
) ; end define read-interpolation

(define (string-blank? text)
  (let loop ((index 0))
    (cond
      ((= index (string-length text)) #t)
      ((char-whitespace? (string-ref text index))
       (loop (add1 index))
      ) ; end whitespace character
      (else #f)
    ) ; end cond
  ) ; end let loop
) ; end define string-blank?
