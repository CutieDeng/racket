#lang racket/base
;; When the compilation manager recompiles a machine-independent ".zo"
;; in place, a concurrent process must be able to use the module
;; throughout: dependents recorded the SHA-1 of the machine-independent
;; form, and they get that SHA-1 from the ".dep" (the "assume" field),
;; because the ".zo" no longer has it once it is replaced. So the
;; ".dep" that carries the assumed SHA-1 has to be on disk before the
;; new ".zo" is put in place.
;;
;; The test recompiles "a.rkt" in place and records the ".dep" that is
;; on disk when the manager is about to install the new ".zo" (it
;; stays there until the final ".dep" is written). It then recreates
;; the state in between --- new ".zo", that ".dep" --- and checks that
;; a dependent module can still be recompiled without access to source
;; compilation, the way `raco setup --recompile-only` works.

(require racket/file
         racket/port
         compiler/find-exe)

(define racket (find-exe))

;; -> (values status stdout stderr)
(define (run dir . args)
  (define-values (p out in err)
    (parameterize ([current-directory dir])
      (apply subprocess #f #f #f racket args)))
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
  (values (subprocess-status p) (unbox out-box) (unbox err-box)))

(define (write-file! p s)
  (call-with-output-file p #:exists 'truncate (lambda (o) (write-string s o))))

(define failures 0)
(define (check name ok? fmt . args)
  (cond
    [ok? (printf "~a: ok\n" name)]
    [else
     (set! failures (add1 failures))
     (printf "~a: FAILED, ~a\n" name (apply format fmt args))]))

;; Runs `expr` with the compilation manager in a new process. The
;; manager must not compile anything outside `dir`: with a
;; machine-independent target, it would otherwise rewrite compiled
;; files of the installation (ones that are needed at compile time,
;; such as the reader's) in machine-independent form. The test modules
;; have no such dependency; skipping every other file makes sure of it.
(define (cm-eval dir expr)
  (define prefix (path->bytes (path->directory-path (simplify-path (path->complete-path dir)))))
  (run dir "-l" "racket/base" "-l" "compiler/cm" "-l" "racket/file"
       "-e"
       (format "~s"
               `(parameterize ([manager-skip-file-handler
                                (lambda (p)
                                  (define b (path->bytes (simplify-path (path->complete-path p))))
                                  (define len (bytes-length ,prefix))
                                  (and (not (and ((bytes-length b) . > . len)
                                                 (bytes=? (subbytes b 0 len) ,prefix)))
                                       (let-values ([(base name dir?) (split-path p)])
                                         (or (and (path? base)
                                                  (file-stamp-in-paths p (list base)))
                                             (cons -inf.0 "")))))])
                  ,expr))))

(define (test-all)
  (define dir (make-temporary-directory "cm-dep-order-~a"))
  (define a (build-path dir "a.rkt"))
  (define b (build-path dir "b.rkt"))
  (define a.zo (build-path dir "compiled" "a_rkt.zo"))
  (define a.dep (build-path dir "compiled" "a_rkt.dep"))
  (define saved.dep (build-path dir "a_rkt.dep.at-install"))
  ;; The modules are written in `#%kernel` so that they depend on no
  ;; compiled file of the installation: the dependency records of the
  ;; two compilations below then agree, which is what makes the second
  ;; one a recompilation of the machine-independent form
  (write-file! a "(module a '#%kernel\n  (#%provide v)\n  (define-values (v) 10))\n")
  (write-file! b "(module b '#%kernel\n  (#%require \"a.rkt\")\n  (#%provide w)\n  (define-values (w) (add1 v)))\n")

  ;; 1. both modules in machine-independent form
  (let-values ([(status out err)
                (cm-eval dir `(parameterize ([current-compile-target-machine #f])
                                (managed-compile-zo ,(path->string b))))])
    (check "machine-independent compile" (eqv? status 0) "status ~a: ~a" status err))
  (define mi-dep (and (file-exists? a.dep) (call-with-input-file a.dep read)))
  (check "machine-independent .dep" (and (pair? mi-dep) (pair? (cdr mi-dep)) (not (cadr mi-dep)))
         "unexpected .dep: ~s" mi-dep)

  ;; 2. recompile "a.rkt" in place; keep the ".dep" that is on disk
  ;;    when the new ".zo" is about to be installed
  (let-values ([(status out err)
                (cm-eval dir `(parameterize ([manager-trace-handler
                                              (lambda (s)
                                                (when (regexp-match? #rx"recompiling in-place" s)
                                                  (copy-file ,(path->string a.dep)
                                                             ,(path->string saved.dep)
                                                             #t)
                                                  (display "IN-PLACE\n")))])
                                (managed-compile-zo ,(path->string a))))])
    (check "in-place recompile" (and (eqv? status 0) (regexp-match? #rx"IN-PLACE" out))
           "status ~a, out ~s: ~a" status out err))
  (define final-dep (and (file-exists? a.dep) (call-with-input-file a.dep read)))
  (check "recompiled .dep names a machine" (and (pair? final-dep) (pair? (cdr final-dep)) (cadr final-dep) #t)
         "unexpected .dep: ~s" final-dep)

  (when (file-exists? saved.dep)
    (define at-install (call-with-input-file saved.dep read))
    ;; (list* version machine (cons src-sha1 (cons imports-sha1 assume-compiled-sha1)) imports)
    (define assume (and (list? at-install)
                        (>= (length at-install) 3)
                        (pair? (caddr at-install))
                        (pair? (cdr (caddr at-install)))
                        (cddr (caddr at-install))))
    (check ".dep at install time carries the assumed SHA-1"
           (string? assume)
           "the .dep on disk when the new .zo is installed is ~s" at-install)

    ;; 3. the state between the two writes: new ".zo", that ".dep";
    ;;    a dependent must still be recompilable from its
    ;;    machine-independent form
    (copy-file saved.dep a.dep #t)
    (let-values ([(status out err)
                  (cm-eval dir `(parameterize ([managed-recompile-only #t])
                                  (managed-compile-zo ,(path->string b))))])
      (check "dependent recompiles in the intermediate state"
             (eqv? status 0)
             "status ~a: ~a" status err))
    (let-values ([(status out err)
                  (run dir "-l" "racket/base" "-e"
                       (format "~s" `(display (dynamic-require (string->path ,(path->string b)) 'w))))])
      (check "dependent runs" (and (eqv? status 0) (equal? out "11")) "status ~a, out ~s: ~a" status out err)))

  (delete-directory/files dir)
  (unless (zero? failures)
    (error 'cm-recompile-dep-order "~a failure(s)" failures)))

(module+ main (test-all))
(module+ test (test-all))
