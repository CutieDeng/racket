#lang racket/base
;; Racket CS converts local `set!`s to rebinding only when
;; PLT_LINKLET_LOCAL_SET is set, so the core tests that cover the
;; conversion run here again, each in a process with it set.

(require racket/port
         racket/file
         racket/list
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

;; The compiled form of a module must not depend on object addresses:
;; with more candidates than the conversion takes, which ones it takes
;; must be the same in every process. Each run has an environment of a
;; different size, which moves allocations.
(define (check-deterministic)
  (define dir (make-temporary-directory "local-set-det-~a"))
  (define m (build-path dir "many.rkt"))
  (call-with-output-file m
    (lambda (o)
      (write `(module many '#%kernel
                (#%provide f)
                (define-values (f)
                  (lambda (a)
                    (let-values ,(for/list ([i 40]) `[(,(string->symbol (format "v~a" i))) a])
                      ,@(for/list ([i 40])
                          (define v (string->symbol (format "v~a" i)))
                          `(set! ,v (+ ,v ,i)))
                      (list ,@(for/list ([i 40]) (string->symbol (format "v~a" i))))))))
             o)))
  (define (digest pad #:enabled? [enabled? #t])
    (define env (environment-variables-copy (current-environment-variables)))
    (environment-variables-set! env #"PLT_LINKLET_LOCAL_SET" (and enabled? #"1"))
    (environment-variables-set! env #"LOCAL_SET_DET_PAD" (make-bytes (* pad 997) 120))
    (define-values (p out in err)
      (parameterize ([current-environment-variables env])
        (subprocess #f #f #f (find-exe)
                    "-l" "racket/base" "-l" "file/sha1"
                    "-e" (format "~s"
                                 `(let ([code (parameterize ([read-accept-compiled #t]
                                                             [current-namespace (make-base-namespace)])
                                                (compile (call-with-input-file ,(path->string m) read)))])
                                    (let ([o (open-output-bytes)])
                                      (write code o)
                                      (display (sha1 (open-input-bytes (get-output-bytes o))))))))))
    (close-output-port in)
    (define out-box (box ""))
    (define err-box (box ""))
    (define readers (list (thread (lambda () (set-box! out-box (port->string out))))
                          (thread (lambda () (set-box! err-box (port->string err))))))
    (unless (sync/timeout 300 p) (subprocess-kill p #t))
    (sync p)
    (for-each thread-wait readers)
    (close-input-port out)
    (close-input-port err)
    (unless (eqv? 0 (subprocess-status p))
      (error 'local-set-enabled "compile failed: ~a" (unbox err-box)))
    (unbox out-box))
  (define digests (for/list ([pad '(1 7 31 97)]) (digest pad)))
  ;; the conversion changes the compiled form, so the check is not
  ;; passing because the conversion did not run
  (define off-digest (digest 1 #:enabled? #f))
  (delete-directory/files dir)
  (unless (= 1 (length (remove-duplicates digests)))
    (error 'local-set-enabled "compiled forms differ between processes: ~s" digests))
  (when (equal? (car digests) off-digest)
    (error 'local-set-enabled "the conversion did not change the compiled form"))
  (printf "deterministic compiled form with more than 16 candidates: ok\n"))

(module+ test
  (cond
    [(eq? (system-type 'vm) 'chez-scheme)
     (run-core-test "local-set.rktl")
     (run-core-test "optimize.rktl")
     (check-deterministic)]
    [else (printf "local-set-enabled: skipped on ~a\n" (system-type 'vm))]))
