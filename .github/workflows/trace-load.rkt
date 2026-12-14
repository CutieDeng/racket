#lang racket/base
;; Temporary (see ci_win.yml). Loads a test file of tests/racket and prints the source line
;; of each of its top-level forms to stderr before evaluating it, so that the last line
;; printed names a form that does not return.
;;   racket trace-load.rkt FILE [DIR]     DIR defaults to the tests/racket collection
(define args (current-command-line-arguments))
(define file (vector-ref args 0))
(define dir (if (> (vector-length args) 1)
                (path->complete-path (vector-ref args 1))
                (let-values ([(base name dir?) (split-path (collection-file-path file "tests/racket"))])
                  base)))
(define ns (make-base-namespace))
(parameterize ([current-namespace ns]
               [current-directory dir]
               [current-eval (let ([old (current-eval)])
                               (lambda (e)
                                 (when (and (syntax? e) (syntax-line e)
                                            (regexp-match? (regexp-quote file) (format "~a" (syntax-source e))))
                                   (eprintf "L~a\n" (syntax-line e))
                                   (flush-output (current-error-port)))
                                 (old e)))])
  (namespace-require (quote racket))
  (load (build-path dir file)))
