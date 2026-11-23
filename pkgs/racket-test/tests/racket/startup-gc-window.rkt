#lang racket/base
;; The startup GC window (CS: boot to the REPL prompt collects only
;; generation 0 and promotes the startup state to the static
;; generation when it closes) must not cover user code: a module
;; given with `-i -t` gets the normal collection policy, so memory
;; limits apply to it and data it drops later is collected.

(require racket/port
         racket/file
         compiler/find-exe)

(define (run-repl file-content repl-input)
  (define dir (make-temporary-directory "startup-gc-window-~a"))
  (define file (build-path dir "user.rkt"))
  (call-with-output-file file #:exists 'truncate
    (lambda (o) (write-string file-content o)))
  (define env (environment-variables-copy (current-environment-variables)))
  (for ([v (in-list '(#"PLT_STARTUP_GC_MODE" #"PLT_STARTUP_GC_FINISH"))])
    (environment-variables-set! env v #f))
  (define-values (p out in err)
    (parameterize ([current-environment-variables env])
      (subprocess #f #f #f (find-exe) "-i" "-t" (path->string file))))
  (write-string repl-input in)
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
  (delete-directory/files dir)
  (values (subprocess-status p) (unbox out-box) (unbox err-box)))

;; the value printed after "RESULT:" on standard output
(define (result-of out)
  (define m (regexp-match #rx"RESULT: ([^\n]*)" out))
  (and m (read (open-input-string (cadr m)))))

(module+ test
  (require rackunit)
  (when (eq? 'chez-scheme (system-type 'vm))
    ;; a memory limit applies to code loaded with -t
    (let-values ([(status out err)
                  (run-repl
                   (string-append
                    "#lang racket/base\n"
                    "(define c (make-custodian))\n"
                    "(custodian-limit-memory c (* 20 1024 1024) c)\n"
                    "(define t (parameterize ([current-custodian c])\n"
                    "  (thread (lambda ()\n"
                    "    (let loop ([l '()] [i 0])\n"
                    "      (if (< i 150)\n"
                    "          (loop (cons (make-bytes (* 1024 1024)) l) (add1 i))\n"
                    "          (sync never-evt)))))))\n"
                    "(sync/timeout 60 t)\n"
                    "(printf \"RESULT: ~s\\n\" (custodian-shut-down? c))\n")
                   "(exit)\n")])
      (check-equal? status 0 err)
      (check-equal? (result-of out) #t out))
    ;; data loaded with -t and dropped from the REPL is collected:
    ;; not promoted to the static generation with the startup state
    (let-values ([(status out err)
                  (run-repl
                   (string-append
                    "#lang racket/base\n"
                    "(provide drop! report)\n"
                    "(define big (make-vector (* 20 1024 1024) 0))\n"
                    "(define wb (make-weak-box big))\n"
                    "(define ex (make-will-executor))\n"
                    "(define executed? #f)\n"
                    "(will-register ex big (lambda (v) (set! executed? #t)))\n"
                    "(define (drop!) (set! big #f))\n"
                    "(define (report)\n"
                    "  (collect-garbage 'major)\n"
                    "  (will-try-execute ex)\n"
                    "  (collect-garbage 'major)\n"
                    "  (printf \"RESULT: ~s\\n\" (list (and (weak-box-value wb) #t) executed?)))\n")
                   "(drop!)\n(report)\n(exit)\n")])
      (check-equal? status 0 err)
      (check-equal? (result-of out) '(#f #t) out))
    ;; the REPL still starts and exits with the window in place
    (let-values ([(p out in err)
                  (subprocess #f #f #f (find-exe) "-i")])
      (write-string "(printf \"RESULT: ~s\\n\" 'ok)\n(exit)\n" in)
      (close-output-port in)
      (define s (port->string out))
      (define e (port->string err))
      (sync p)
      (close-input-port out)
      (close-input-port err)
      (check-equal? (subprocess-status p) 0 e)
      (check-equal? (result-of s) 'ok s))))
