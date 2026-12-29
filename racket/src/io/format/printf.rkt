#lang racket/base
(require "../print/main.rkt"
         (submod "../print/main.rkt" internal)
         "../print/mode.rkt"
         "../port/string-output.rkt"
         "../port/output-port.rkt"
         "../error/value-string.rkt")

(provide do-printf)

;; Since this module implements formatting, it can't use the usual
;; error functions or other formatting functions.

;; The format string is walked twice: the first pass counts the directives,
;; to check that the arguments are exactly used up, and the second writes.
;; The second pass writes to the port before it reads the next directive, so
;; a custom port's `write-out` can change the format string between the two
;; --- no concurrency needed, one callback into user code is enough. A second
;; pass that then saw one more directive than the first counted reached for
;; an argument that is not there, and this layer compiles `car` unchecked, so
;; that was a read outside the object.
;;
;; Two things stop it. The format string is snapshotted, so both passes read
;; the same characters whatever the port does in between; a literal format
;; string is already immutable, which is the common case, so this usually
;; copies nothing. The snapshot is also what keeps the second pass's own
;; unchecked `(string-ref fmt i)` reads in range: they are bounded only
;; because the first pass walked and validated these same characters.
;;
;; The second pass reaches arguments only through `arg` below, which answers
;; for a list that has run out instead of reading past it. That covers the
;; argument list and nothing else --- it is a backstop should the two passes
;; ever disagree over how many arguments a directive takes, NOT a second,
;; independent guarantee, and no substitute for the snapshot: a format string
;; mutated to end in `~` overruns a `string-ref`, which `arg` cannot see.

(define (do-printf who o fmt0 all-args)
  (define fmt (if (immutable? fmt0)
                  fmt0
                  (string->immutable-string fmt0)))
  (define len (string-length fmt))

  ;; The second pass's only way to an argument
  (define (arg args)
    (cond
      [(pair? args) (car args)]
      [else (too-few-arguments-error who fmt all-args)]))
  
  ;; First pass: check format and argument consistency
  (define (next args) (and (pair? args) (cdr args)))
  (let loop ([i 0] [expected-count 0] [args all-args] [error-thunk #f])
    (cond
     [(= i len)
      (check-conclusions who expected-count args error-thunk fmt all-args)]
     [else
      (case (string-ref fmt i)
        [(#\~)
         (let ([i (add1 i)])
           (when (= i len)
             (ill-formed-error who "cannot end in `~`" fmt all-args))
           (case (string-ref fmt i)
             [(#\~ #\% #\n #\N)
              (loop (add1 i) expected-count args error-thunk)]
             [(#\a #\A #\s #\S #\v #\V #\e #\E)
              (loop (add1 i) (add1 expected-count) (next args) error-thunk)]
             [(#\.)
              (let ([i (add1 i)])
                (define (bad-dot)
                  (ill-formed-error who "tag `~.` not followed by `a`, `s`, or `v`" fmt all-args))
                (when (= i len)
                  (bad-dot))
                (case (string-ref fmt i)
                  [(#\a #\A #\s #\S #\v #\V)
                   (loop (add1 i) (add1 expected-count) (next args) error-thunk)]
                  [else (bad-dot)]))]
             [(#\x #\X #\o #\O #\b #\B)
              (define new-error-thunk (and (not error-thunk)
                                           (pair? args)
                                           (let ([a (car args)])
                                             (or (not (number? a))
                                                 (not (exact? a))))
                                           (lambda ()
                                             (arg-type-error who "exact integer" (car args) fmt args))))
              (loop (add1 i) (add1 expected-count) (next args) new-error-thunk)]
             [(#\c #\C)
              (define new-error-thunk (and (not error-thunk)
                                           (pair? args)
                                           (not (char? (car args)))
                                           (lambda ()
                                             (arg-type-error who "character" (car args) fmt args))))
              (loop (add1 i) (add1 expected-count) (next args) new-error-thunk)]
             [else
              (cond
               [(char-whitespace? (string-ref fmt i))
                (loop (add1 i) expected-count args error-thunk)]
               [else
                (ill-formed-error who
                                  (string-append "tag `~" (substring fmt i (add1 i)) "` not allowed")
                                  fmt
                                  all-args)])]))]
        [else (loop (add1 i) expected-count args error-thunk)])]))
  
  ;; Second pass: output
  (let loop ([start-i 0] [i 0] [args all-args])
    (cond
     [(= i len)
      (write-string fmt o start-i i)]
     [else
      (case (string-ref fmt i)
        [(#\~)
         (define (next i args) (let ([i (add1 i)])
                                 (loop i i args)))
         (write-string fmt o start-i i)
         (let ([i (add1 i)])
           (define c (string-ref fmt i))
           (case c
             [(#\~)
              (write-string "~" o)
              (next i args)]
             [(#\% #\n #\N)
              (write-string "\n" o)
              (next i args)]
             [(#\a #\A)
              (display-via-handler who (arg args) o)
              (next i (cdr args))]
             [(#\s #\S)
              (write-via-handler who (arg args) o)
              (next i (cdr args))]
             [(#\v #\V)
              (print-via-handler who (arg args) o PRINT-MODE/UNQUOTED)
              (next i (cdr args))]
             [(#\e #\E)
              (parameterize ([print-unreadable #t])
                (write-string (error-value->string (arg args))
                              o))
              (next i (cdr args))]
             [(#\.)
              (let ([i (add1 i)])
                (case (string-ref fmt i)
                  [(#\a #\A)
                   (do-display who (arg args) (->core-output-port o) (error-print-width))
                   (next i (cdr args))]
                  [(#\s #\S)
                   (do-write who (arg args) (->core-output-port o) (error-print-width))
                   (next i (cdr args))]
                  [(#\v #\V)
                   ;; Intentionally using `do-print` instead of
                   ;; `do-global-print`:
                   (do-print who (arg args) (->core-output-port o) 0 (error-print-width))
                   (next i (cdr args))]))]
             [(#\x #\X)
              (write-string (number->string (arg args) 16) o)
              (next i (cdr args))]
             [(#\o #\O)
              (write-string (number->string (arg args) 8) o)
              (next i (cdr args))]
             [(#\b #\B)
              (write-string (number->string (arg args) 2) o)
              (next i (cdr args))]
             [(#\c #\C)
              (write-string (string (arg args)) o)
              (next i (cdr args))]
             [else
              (cond
               [(char-whitespace? c)
                ;; Skip whitespace, but no more than one newline/return:
                (let ws-loop ([i i] [saw-newline? #f])
                  (cond
                   [(= i len) (loop i i args)]
                   [else
                    (define c (string-ref fmt i))
                    (case c
                      [(#\newline)
                       (if saw-newline?
                           (loop i i args)
                           (ws-loop (add1 i) #t))]
                      [(#\return)
                       (if saw-newline?
                           (loop i i args)
                           (ws-loop (if (and ((add1 i) . < . len)
                                             (char=? #\newline (string-ref fmt (add1 i))))
                                        (+ i 2)
                                        (add1 i))
                                    #t))]
                      [else (if (char-whitespace? c)
                                (ws-loop (add1 i) saw-newline?)
                                (loop i i args))])]))])]))]
        [else
         (loop start-i (add1 i) args)])]))
  
  (void))

;; ----------------------------------------

(define (raise-error str)
  (raise (exn:fail:contract str (current-continuation-marks))))

(define (too-few-arguments-error who fmt all-args)
  (raise-error (string-append
                (symbol->string who)
                ": "
                "format string requires more arguments than were given"
                (arguments->string (cons fmt all-args)))))

(define (check-conclusions who expected-count args error-thunk fmt all-args)
  (unless (null? args)
    (raise-error (string-append
                  (symbol->string who)
                  ": "
                  "format string requires "
                  (number->string expected-count)
                  " arguments, given "
                  (number->string (length all-args))
                  (arguments->string (cons fmt all-args)))))
  (when error-thunk (error-thunk)))

(define (ill-formed-error who explanation fmt args)
  (raise-error (string-append
                (symbol->string who)
                ": "
                "ill-formed pattern string\n"
                "  explanation: " explanation
                (arguments->string (cons fmt args)))))

(define (arg-type-error who what val fmt args)
  (raise-error (string-append
                (symbol->string who)
                ": "
                "format string requires a " what ", given something else\n"
                "  bad argument: " (error-value->string val)
                (arguments->string (cons fmt args)))))

(define (arguments->string fmt+args)
  (define args (cdr fmt+args))
  (if (<= 1 (length args) 50)
      (parameterize ([error-print-width
                      (max 2 (round (/ (error-print-width) (length args))))])
        (apply string-append
               "; "
               "arguments were: "
               (let loop ([ss (map error-value->string args)])
                 (if (or (null? ss) (null? (cdr ss)))
                     ss
                     (cons (car ss) (cons " " (loop (cdr ss))))))))
      ""))
