#lang racket/base
;; Racket CS converts local `set!`s to rebinding only when
;; PLT_LINKLET_LOCAL_SET is set, so the core tests that cover the
;; conversion run here again, each in a process with it set.

(require racket/port
         compiler/find-exe)

(define (run-core-test file)
  (define path (collection-file-path file "tests" "racket"))
  (define env (environment-variables-copy (current-environment-variables)))
  (environment-variables-set! env #"PLT_LINKLET_LOCAL_SET" #"1")
  (define-values (p out in err)
    (parameterize ([current-environment-variables env])
      (subprocess #f #f #f (find-exe)
                  "-l" "racket/base" "-l" "racket/load"
                  "-e" (format "(load ~s)" (path->string path)))))
  (close-output-port in)
  (define out-box (box ""))
  (define err-box (box ""))
  (define readers (list (thread (lambda () (set-box! out-box (port->string out))))
                        (thread (lambda () (set-box! err-box (port->string err))))))
  (unless (sync/timeout 600 p) (subprocess-kill p #t))
  (sync p)
  (for-each thread-wait readers)
  (close-input-port out)
  (close-input-port err)
  (define o (unbox out-box))
  (unless (and (eqv? (subprocess-status p) 0)
               (regexp-match? #rx"Passed all tests[.]" o)
               (not (regexp-match? #rx"BUT EXPECTED" o)))
    (error 'local-set-enabled "~a with PLT_LINKLET_LOCAL_SET=1: status ~a\n~a~a"
           file (subprocess-status p)
           (let ([n (string-length o)]) (substring o (max 0 (- n 3000))))
           (unbox err-box)))
  (printf "~a with PLT_LINKLET_LOCAL_SET=1: ok\n" file))

(module+ test
  (cond
    [(eq? (system-type 'vm) 'chez-scheme)
     (run-core-test "local-set.rktl")
     (run-core-test "optimize.rktl")]
    [else (printf "local-set-enabled: skipped on ~a\n" (system-type 'vm))]))
