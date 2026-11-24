#lang racket/base
;; The startup GC window (CS: while the built-in init library loads,
;; only generation 0 is collected and memory limits are not checked,
;; and the REPL promotes the startup state to the static generation
;; when the window closes) must not cover user code. Each way of
;; getting user code to run before the REPL prompt gets the normal
;; collection policy: a memory limit applies to it, and data that it
;; drops later is collected.

(require racket/port
         racket/file
         compiler/find-exe)

;; Runs `racket` with the arguments that `make-args` returns for a
;; fresh directory, after creating `files` (relative path . content)
;; there. The child gets its own home and addon directories under that
;; directory, so the tester's init file and interactive file stay out
;; of it. Returns the exit status, stdout, and stderr; a child that
;; does not finish in time is killed, which shows as a status other
;; than 0.
(define (run-racket files make-args repl-input)
  (define dir (make-temporary-directory "startup-gc-window-~a"))
  (dynamic-wind
   void
   (lambda ()
     (for ([f (in-list (append (list (cons "home/.keep" "") (cons "addon/.keep" ""))
                               files))])
       (define p (build-path dir (car f)))
       (make-parent-directory* p)
       (call-with-output-file p #:exists 'truncate
         (lambda (o) (write-string (cdr f) o))))
     (define env (environment-variables-copy (current-environment-variables)))
     (for ([v (in-list '(#"PLT_STARTUP_GC_MODE" #"PLT_STARTUP_GC_FINISH"))])
       (environment-variables-set! env v #f))
     (environment-variables-set! env #"HOME" (path->bytes (build-path dir "home")))
     ;; on Unix, PLTUSERHOME takes the place of HOME when it is set, and
     ;; `raco test --drdr` sets it
     (environment-variables-set! env #"PLTUSERHOME" (path->bytes (build-path dir "home")))
     (environment-variables-set! env #"PLTADDONDIR" (path->bytes (build-path dir "addon")))
     (define-values (p out in err)
       (parameterize ([current-environment-variables env])
         (apply subprocess #f #f #f (find-exe) (make-args dir))))
     (write-string repl-input in)
     (close-output-port in)
     (define out-box (box ""))
     (define err-box (box ""))
     (define readers (list (thread (lambda () (set-box! out-box (port->string out))))
                           (thread (lambda () (set-box! err-box (port->string err))))))
     (unless (sync/timeout 300 p) (subprocess-kill p #t))
     (sync p)
     (for-each sync readers)
     (close-input-port out)
     (close-input-port err)
     (values (subprocess-status p) (unbox out-box) (unbox err-box)))
   (lambda ()
     (delete-directory/files dir #:must-exist? #f))))

(define (path-arg dir . elems)
  (path->string (apply build-path dir elems)))

;; the value printed after "RESULT: ", or #f
(define (result-of out)
  (define m (regexp-match #rx"RESULT: ([^\n]*)" out))
  (and m (read (open-input-string (cadr m)))))

;; Forms that allocate 150 MB under a custodian with a 20 MB limit and
;; print whether the limit shut the custodian down; they work at the
;; top level and in a module body
(define limit-forms
  (string-append
   "(define startup-gc-window-c (make-custodian))\n"
   "(custodian-limit-memory startup-gc-window-c (* 20 1024 1024) startup-gc-window-c)\n"
   "(define startup-gc-window-t\n"
   "  (parameterize ([current-custodian startup-gc-window-c])\n"
   "    (thread (lambda ()\n"
   "      (let loop ([l '()] [i 0])\n"
   "        (if (< i 150)\n"
   "            (loop (cons (make-bytes (* 1024 1024)) l) (add1 i))\n"
   "            (sync never-evt)))))))\n"
   "(sync/timeout 60 startup-gc-window-t)\n"
   "(printf \"RESULT: ~s\\n\" (custodian-shut-down? startup-gc-window-c))\n"))

(define limit-module (string-append "#lang racket/base\n" limit-forms))

(module+ test
  (require rackunit)

  (define (check-limit-applies what files make-args)
    (define-values (status out err) (run-racket files make-args "(exit)\n"))
    (check-equal? status 0 (format "~a: ~a" what err))
    (check-equal? (result-of out) #t (format "~a: ~a" what out)))

  (when (eq? 'chez-scheme (system-type 'vm))
    ;; a module loaded with -t
    (check-limit-applies "-i -t"
                         (list (cons "user.rkt" limit-module))
                         (lambda (dir) (list "-i" "-t" (path-arg dir "user.rkt"))))

    ;; the user's init file, which the library's interactive module loads
    (unless (eq? 'windows (system-type))
      (check-limit-applies "init file"
                           (list (cons "home/.racketrc" limit-forms))
                           (lambda (dir) (list "-i"))))

    ;; an init library given with -I
    (check-limit-applies "-I"
                         (list (cons "coll/startup-gc-window-init/main.rkt"
                                     (string-append
                                      "#lang racket/base\n"
                                      "(provide (all-from-out racket/base))\n"
                                      limit-forms)))
                         (lambda (dir) (list "-S" (path-arg dir "coll")
                                             "-I" "startup-gc-window-init"
                                             "-i")))

    ;; the user's interactive file in the addon directory
    (check-limit-applies "addon interactive file"
                         (list (cons "addon/interactive.rkt" limit-module))
                         (lambda (dir) (list "-i")))

    ;; an interactive module named by the installation's configuration
    (check-limit-applies "configured interactive module"
                         (list (cons "etc/config.rktd"
                                     "#hash((interactive-file . startup-gc-window-interactive))\n")
                               (cons "coll/startup-gc-window-interactive/main.rkt" limit-module))
                         (lambda (dir) (list "-G" (path-arg dir "etc")
                                             "-S" (path-arg dir "coll")
                                             "-i")))

    ;; data loaded with -t and dropped from the REPL is collected:
    ;; not promoted to the static generation with the startup state
    (let-values ([(status out err)
                  (run-racket
                   (list (cons "user.rkt"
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
                                "  (printf \"RESULT: ~s\\n\" (list (and (weak-box-value wb) #t) executed?)))\n")))
                   (lambda (dir) (list "-i" "-t" (path-arg dir "user.rkt")))
                   "(drop!)\n(report)\n(exit)\n")])
      (check-equal? status 0 err)
      (check-equal? (result-of out) '(#f #t) out))

    ;; the REPL still starts and exits with the window in place; this
    ;; passes without the window, too
    (let-values ([(status out err)
                  (run-racket '()
                              (lambda (dir) (list "-i"))
                              "(printf \"RESULT: ~s\\n\" 'ok)\n(exit)\n")])
      (check-equal? status 0 err)
      (check-equal? (result-of out) 'ok out))))
