#lang racket/base

(require
 rackunit
 racket/runtime-path
 racket/sandbox
 "../lang/reader.rkt"
) ; end require

(define-runtime-path reader-rkt "../lang/reader.rkt")

(define (read-tstring-source source)
  (read-syntax 'reader-error-test (open-input-string source))
) ; end define read-tstring-source

(define (evaluate-tstring-module-source source)
  (parameterize ((sandbox-output 'string)
                 (sandbox-error-output 'string)
            ) ; end parameterize bindings
    (define in
      (open-input-string
       (format "#lang reader (file ~s)\n~a"
               (path->string reader-rkt)
               source
       ) ; end format
      ) ; end open-input-string
    ) ; end define in
    (port-count-lines! in)
    (make-module-evaluator in)
  ) ; end parameterize
) ; end define evaluate-tstring-module-source

(define (syntax-error-from thunk)
  (with-handlers ((exn:fail:syntax?
                   (lambda (exn) exn)
                  ) ; end exn:fail:syntax?
                 ) ; end handlers
    (thunk)
    #f
  ) ; end with-handlers
) ; end define syntax-error-from

(check-exn
 exn:fail:read?
 (lambda ()
   (read-tstring-source "f\"hello")
 ) ; end lambda
) ; end check-exn unclosed template string

(check-exn
 exn:fail:read?
 (lambda ()
   (read-tstring-source "f\"hello {name")
 ) ; end lambda
) ; end check-exn unclosed reader interpolation

(define bad-interpolation-exn
  (syntax-error-from
   (lambda ()
     (evaluate-tstring-module-source "f\"{+ 1}\"\n")
   ) ; end lambda
  ) ; end syntax-error-from
) ; end define bad-interpolation-exn

(check-true (exn:fail:syntax? bad-interpolation-exn))
(check-true
 (regexp-match? #rx"fpl: interpolation must contain exactly one expression"
                (exn-message bad-interpolation-exn)
 ) ; end regexp-match?
) ; end check-true
(check-false (regexp-match? #rx"fpl: fpl:" (exn-message bad-interpolation-exn)))
(check-equal? (syntax-line (car (exn:fail:syntax-exprs bad-interpolation-exn))) 2)
(check-equal? (syntax-column (car (exn:fail:syntax-exprs bad-interpolation-exn))) 0)

;; ---- source locations ----

(define (read-error-from source)
  (with-handlers ((exn:fail:read? values))
    (read-tstring-source source)
    #f
  ) ; end with-handlers
) ; end define read-error-from

(define (first-srcloc exn)
  (define loc (car (exn:fail:read-srclocs exn)))
  (list (srcloc-line loc) (srcloc-column loc) (srcloc-position loc))
) ; end define first-srcloc

;; an error found by the rewrite is located at the offending literal
(check-equal? (first-srcloc (read-error-from "(a)\n  (write f\"abc")) (list 2 9 14))
(check-equal? (first-srcloc (read-error-from "(a)\n  (write \"abc")) (list 2 9 14))
(check-equal? (first-srcloc (read-error-from "(list F\"x\")")) (list 1 6 7))
(check-true (exn:fail:read:eof? (read-error-from "(write f\"abc")))
(check-false (exn:fail:read:eof? (read-error-from "(list F\"x\")")))
(check-false (regexp-match? #rx"index:" (exn-message (read-error-from "(list F\"x\")"))))

;; an error found by the reader after a template is located in the
;; source text, not in the rewritten text (which is 15 characters
;; longer per template)
(check-equal? (first-srcloc
               (read-error-from "(define x f\"aaaaaaaaaaaaaaa{1}\") (write #<bad>)")
              ) ; end first-srcloc
              (list 1 40 41)
) ; end check-equal?
(check-equal? (first-srcloc (read-error-from "(write f\"\\q\")")) (list 1 8 9))

;; forms after a template keep their own column, position and span
(let* ((module-stx (read-tstring-source "(define x f\"aaaa{1}\") (define y 2)\n(z)"))
       (body (list-tail (syntax->list module-stx) 5))
       (location (lambda (stx)
                   (list (syntax-line stx)
                         (syntax-column stx)
                         (syntax-position stx)
                         (syntax-span stx)
                   ) ; end list
                 ) ; end lambda
       ) ; end location
      ) ; end let* bindings
  (check-equal? (location (car body)) (list 1 0 1 21))
  (check-equal? (location (caddr (syntax->list (car body)))) (list 1 10 11 10))
  (check-equal? (location (cadr body)) (list 1 22 23 12))
  (check-equal? (location (caddr body)) (list 2 0 36 3))
  ;; the module requires the collection, not a file path that would be
  ;; compiled into client .zo files as an absolute path
  (check-equal? (map syntax->datum (list-tail (syntax->list module-stx) 3))
                '((require racket-tstring)
                  (require (only-in racket-tstring/private/expand
                                    #%tstring-tpl
                                    #%tstring-fpl))
                  (define x (#%tstring-fpl "aaaa{1}"))
                  (define y 2)
                  (z))
  ) ; end check-equal?
) ; end let locations after a template

;; ---- language info ----

;; reader-module protocol: (get-info in module-path line column position)
(check-equal? ((get-info (open-input-string "") #f #f #f #f) 'color-lexer 'default)
              'default
) ; end check-equal?
(let ((info (read-language (open-input-string "#lang racket-tstring\n1")
                           (lambda () #f)
            ) ; end read-language
      ))
  (check-true (procedure? info))
  (check-equal? (info 'color-lexer 'default) 'default)
) ; end let read-language

;; ---- order of errors ----

;; the first error in the text is the one reported, also when a later
;; one is found by the rewrite and an earlier one by the reader
(let ((exn (read-error-from "(a #<bad>)\n(b \"unclosed")))
  (check-true (regexp-match? #rx"bad syntax" (exn-message exn)))
  (check-equal? (first-srcloc exn) (list 1 3 4))
) ; end let reader error first
(let ((exn (read-error-from "(a \"x\\q\")\n(b f\"{y")))
  (check-true (regexp-match? #rx"unknown escape" (exn-message exn)))
) ; end let escape error first
;; an unclosed ordinary string is reported by the reader itself
(let ((exn (read-error-from "(a b)\n(c \"unclosed")))
  (check-true (exn:fail:read:eof? exn))
  (check-true (regexp-match? #rx"expected a closing" (exn-message exn)))
  (check-equal? (first-srcloc exn) (list 2 3 10))
) ; end let unclosed string
;; an escape the reader rejects inside an unclosed string is the error
(let ((exn (read-error-from "(a b)\n(c \"un\\qclosed")))
  (check-false (exn:fail:read:eof? exn))
  (check-true (regexp-match? #rx"unknown escape" (exn-message exn)))
) ; end let rejected escape in an unclosed string
;; an unclosed template is reported by the rewrite
(let ((exn (read-error-from "(a b)\n(c f\"unclosed")))
  (check-true (regexp-match? #rx"unclosed template string literal" (exn-message exn)))
  (check-equal? (first-srcloc exn) (list 2 3 10))
) ; end let rewrite error when nothing precedes it

;; an unclosed `#rx"` or `#"` is reported at its `#`, as the reader does
(check-equal? (first-srcloc (read-error-from "(a)\n (b #rx\"abc")) (list 2 4 9))
(check-equal? (first-srcloc (read-error-from "(a)\n (b #\"abc")) (list 2 4 9))
(check-equal? (first-srcloc (read-error-from "(a)\n (b x#\"abc")) (list 2 6 11))

;; the error path does one scan, however deep the unclosed templates
;; nest (4000 levels used to take 2.4 s, 16000 more than 20 s)
(let* ((source (apply string-append (for/list ((_i (in-range 40000))) "f\"{ ")))
       (result #f)
       (worker (thread (lambda ()
                         (set! result (read-error-from source))
                       ) ; end lambda
               ) ; end thread
       ) ; end worker
      ) ; end let* bindings
  (check-true (and (sync/timeout 20 worker) #t))
  (kill-thread worker)
  (check-true (exn:fail:read:eof? result))
) ; end let nested unclosed templates
