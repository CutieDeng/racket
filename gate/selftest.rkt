#lang racket/base
;; selftest.rkt: checks of the gate itself. gate.rkt runs as a program, so
;; the checks run a copy of it in a small stand-in tree (its own git
;; repository, a shell script for racket/bin/racket, a Makefile with a
;; `derived` target) and look at exit codes, output and result rows.
;;
;;   racket/bin/racket gate/selftest.rkt
;;
;; Needs git, make and sh. Exits 0 when every check holds.
;;
;; Every subprocess runs without the GIT_* variables of this process and
;; without the user's and the system's git configuration, and every git
;; command is preceded by a check that git resolves to the stand-in tree:
;; with GIT_DIR inherited (inside a git hook, say), `git init`, `add -A` and
;; `commit` would act on that repository.
;;
;; The memcap.rkt check samples two processes from several threads and checks
;; the values. It does not detect a buffer shared between the threads: with
;; one, hundreds of millions of samples gave no wrong value.
(require racket/file racket/list racket/string racket/port racket/path
         compiler/find-exe "memcap.rkt")

(define gate-dir (path-only (path->complete-path (find-system-path 'run-file))))
(define racket (find-exe))
(define failures 0)
(define (check what ok? [detail ""])
  (printf "~a ~a\n" (if ok? "ok  " "FAIL") what)
  (unless ok?
    (set! failures (add1 failures))
    (unless (equal? detail "") (printf "     ~a\n" (regexp-replace* #rx"\n" (string-trim detail) "\n     "))))
  (flush-output))

;; links resolved, as git reports paths
(define tmp (normalize-path (make-temporary-file "gate-selftest-~a" 'directory)))

;; The environment of every subprocess: no GIT_* variable of this process, no
;; configuration of the user or the system, messages not translated.
(define (clean-environment)
  (define e (environment-variables-copy (current-environment-variables)))
  (for ([name (in-list (environment-variables-names e))]
        #:when (regexp-match? #rx#"^(?i:GIT_)" name))
    (environment-variables-set! e name #f))
  (for ([kv (in-list `(("GIT_CONFIG_GLOBAL" . "/dev/null")
                       ("GIT_CONFIG_SYSTEM" . "/dev/null")
                       ("GIT_CONFIG_NOSYSTEM" . "1")
                       ;; the stand-in tree is the whole repository, whatever
                       ;; encloses the temporary directory
                       ("GIT_CEILING_DIRECTORIES" . ,(path->string tmp))
                       ("LC_ALL" . "C")))])
    (environment-variables-set! e (string->bytes/utf-8 (car kv)) (string->bytes/utf-8 (cdr kv))))
  e)

;; Runs exe with args in dir, at most `limit` seconds; -> (values exit-code stdout stderr),
;; exit-code #f when the limit was reached. env: list of (name . value-or-#f), on top
;; of the clean environment.
(define run-count 0)
(define (run dir env limit exe . args)
  (set! run-count (add1 run-count))
  (define out-file (build-path tmp (format "run-~a.out" run-count)))
  (define err-file (build-path tmp (format "run-~a.err" run-count)))
  (define e (clean-environment))
  (for ([kv (in-list env)])
    (environment-variables-set! e (string->bytes/utf-8 (car kv))
                                (and (cdr kv) (string->bytes/utf-8 (cdr kv)))))
  (define rc
    (call-with-output-file out-file #:exists 'truncate
      (lambda (o)
        (call-with-output-file err-file #:exists 'truncate
          (lambda (eo)
            (define-values (p p-out p-in p-err)
              (parameterize ([current-directory dir] [current-environment-variables e]
                             [subprocess-group-enabled #t])
                (apply subprocess o #f eo exe args)))
            (close-output-port p-in)
            (cond [(sync/timeout limit p) (subprocess-status p)]
                  [else (subprocess-kill p #t) (sync p) #f]))))))
  (values rc (file->string out-file) (file->string err-file)))

;; ----------------------------------------
;; memcap.rkt: samples taken by several threads at once belong to the sampled process

(define (check-concurrent-footprint)
  (define script (build-path tmp "hold.rkt"))
  ;; holds the given number of MiB until its input ends, so it cannot outlive this process
  (call-with-output-file script #:exists 'truncate
    (lambda (o)
      (write '(module hold '#%kernel
                (define-values (b) (make-bytes (* 1024 1024 (string->number (vector-ref (current-command-line-arguments) 0))) 1))
                (display "ready\n")
                (flush-output)
                (read-byte (current-input-port))
                (bytes-ref b 0))
             o)))
  (define (start mib)
    (define-values (p out in err) (subprocess #f #f (current-error-port) racket script (number->string mib)))
    (unless (equal? (sync/timeout 60 (read-line-evt out)) "ready") (error 'selftest "hold.rkt did not start"))
    (list p out in))
  (define big (start 300))
  (define small (start 1))
  (define threshold-kb (* 150 1024))
  (define samples-per-thread 250000)
  (define wrong
    (dynamic-wind
     void
     (lambda ()
       (define counts
         (for/list ([i (in-range 8)])
           (define big? (even? i))
           (define pid (subprocess-pid (car (if big? big small))))
           (define b (box 0))
           (cons b (thread (lambda ()
                             (for ([n (in-range samples-per-thread)])
                               (unless (eq? big? (> (footprint-kb pid) threshold-kb))
                                 (set-box! b (add1 (unbox b)))))))))) 
       (for/sum ([c (in-list counts)]) (thread-wait (cdr c)) (unbox (car c))))
     (lambda ()
       (for ([c (in-list (list big small))])
         (close-output-port (caddr c))
         (unless (sync/timeout 10 (car c)) (subprocess-kill (car c) #t))
         (close-input-port (cadr c))))))
  (check (format "memcap: ~a concurrent samples of a 300 MiB and a 1 MiB process, each on its own side of 150 MiB"
                 (* 8 samples-per-thread))
         (zero? wrong)
         (format "~a samples on the wrong side" wrong)))

;; ----------------------------------------
;; The stand-in tree

(define tree (build-path tmp "tree"))
(define (tree-file . elems) (apply build-path tree elems))
(define (put! content . elems)
  (define f (apply tree-file elems))
  (make-directory* (path-only f))
  (call-with-output-file f #:exists 'truncate (lambda (o) (write-string content o))))

(define git-exe (find-executable-path "git"))
(define (git/raw . args)
  (define-values (rc out err)
    (apply run tree '() 60 git-exe "-c" "user.name=gate selftest" "-c" "user.email=selftest@localhost"
           "-c" "commit.gpgsign=false" "-c" "core.hooksPath=/dev/null" args))
  (unless (eqv? rc 0) (error 'selftest "git ~a: ~a ~a" args rc err))
  out)

;; Stops the selftest unless git, run in the stand-in tree, uses the
;; repository of the stand-in tree.
(define (assert-own-repository!)
  (define top (string-trim (git/raw "rev-parse" "--show-toplevel")))
  (define git-dir (string-trim (git/raw "rev-parse" "--absolute-git-dir")))
  (unless (and (equal? top (path->string tree))
               (equal? git-dir (path->string (tree-file ".git"))))
    (error 'selftest "git does not resolve to the stand-in tree ~a: work tree ~a, git directory ~a; stopped"
           tree top git-dir)))

(define (git! . args)
  (assert-own-repository!)
  (apply git/raw args))

(define (make-tree!)
  (for ([f (in-list '("gate.rkt" "memcap.rkt" "procs.rkt" "known-unstable.rktd"))])
    (make-directory* (tree-file "gate"))
    (copy-file (build-path gate-dir f) (tree-file "gate" f)))
  ;; racket/bin/racket: reports a core file as passed, exits with STUB_RC
  (put! (string-append "#!/bin/sh\n"
                       "echo 'Performed 3 expression tests (2 value expressions, 1 exn expressions)'\n"
                       "echo 'Passed all tests.'\n"
                       "exit ${STUB_RC:-0}\n")
        "racket" "bin" "racket")
  (file-or-directory-permissions (tree-file "racket" "bin" "racket") #o755)
  (put! "(load-relative \"a.rktl\")\n" "pkgs" "racket-test-core" "tests" "racket" "all.rktl")
  (put! "" "pkgs" "racket-test-core" "tests" "racket" "core-tests.rktl")
  (put! "" "pkgs" "racket-test-core" "tests" "racket" "a.rktl")
  ;; `make derived`: with STUB_DERIVED=change, changes a generated source
  (put! "derived:\n\t@if [ \"$$STUB_DERIVED\" = change ]; then echo changed >> racket/src/cs/schemified/gen.scm; fi\n"
        "Makefile")
  (put! "generated\n" "racket" "src" "cs" "schemified" "gen.scm")
  (put! "#lang racket/base\n" "racket" "src" "crypto" "tests" "t.rkt")
  (put! "generated\n" "racket" "src" "rktio" "gen.c")
  (put! "note\n" "notes" "n.txt")
  (when (or (file-exists? (tree-file ".git")) (directory-exists? (tree-file ".git")))
    (error 'selftest "~a exists before git init; stopped" (tree-file ".git")))
  ;; no template: no hook, nothing from the installation
  (git/raw "init" "-q" "--template=")
  (git! "add" "-A")
  (git! "commit" "-q" "-m" "root"))

(define out-count 0)
;; -> (values exit-code stdout stderr rows)
(define (gate env . args)
  (set! out-count (add1 out-count))
  (define out-dir (build-path tmp (format "out-~a" out-count)))
  (assert-own-repository!)
  (define-values (rc out err)
    (apply run tree env 600 racket (tree-file "gate" "gate.rkt")
           (append args (list "--out" (path->string out-dir)))))
  (define results (build-path out-dir "results.rktd"))
  (values rc out err (if (file-exists? results) (file->list results) '())))

(define (status-of rows suite name)
  (define r (for/first ([r (in-list rows)] #:when (and (equal? (car r) suite) (equal? (cadr r) name))) r))
  (and r (caddr r)))

(define (check-quick)
  (define no-base '(("GATE_BASE" . #f)))
  ;; HEAD is the root commit: there is no HEAD~1, every path of HEAD is a changed path
  (let-values ([(rc out err rows) (gate no-base "quick" "--dry-run")])
    (check "quick at a root commit selects from every path of HEAD"
           (and (eqv? rc 0) (regexp-match? #rx"crypto: selected" out) (regexp-match? #rx"core-cs: all" out))
           (format "exit ~a\n~a~a" rc out err)))
  (let-values ([(rc out err rows) (gate no-base "quick" "--dry-run" "--since" "no-such-rev")])
    (check "quick --since <unknown rev> fails with git's message"
           (and (eqv? rc 2) (regexp-match? #rx"no-such-rev" err))
           (format "exit ~a\n~a~a" rc out err)))
  (let-values ([(rc out err rows) (gate '(("GATE_BASE" . "no-such-branch")) "quick" "--dry-run")])
    (check "quick with GATE_BASE naming no branch fails with git's message"
           (and (eqv? rc 2) (regexp-match? #rx"no-such-branch" err))
           (format "exit ~a\n~a~a" rc out err)))
  (let-values ([(rc out err rows) (gate '(("GIT_DIR" . "/no/such/git-dir")) "quick" "--dry-run" "--since" "HEAD")])
    (check "quick fails when git fails"
           (and (eqv? rc 2) (regexp-match? #rx"not a git repository" err))
           (format "exit ~a\n~a~a" rc out err)))
  ;; values that `git diff` would take as options
  (for ([v (in-list '("--" "-R" "--cached"))])
    (let-values ([(rc out err rows) (gate no-base "quick" "--dry-run" "--since" v)])
      (check (format "quick --since ~a fails: not a commit" v)
             (eqv? rc 2)
             (format "exit ~a\n~a~a" rc out err))))
  (let-values ([(rc out err rows) (gate '(("GATE_BASE" . "--all")) "quick" "--dry-run")])
    (check "quick with GATE_BASE=--all fails: not a commit"
           (eqv? rc 2)
           (format "exit ~a\n~a~a" rc out err)))
  ;; a second commit: the default is HEAD~1
  (put! "x\n" "racket" "src" "rktasm" "x.rkt")
  (git! "add" "-A")
  (git! "commit" "-q" "-m" "second")
  (let-values ([(rc out err rows) (gate no-base "quick" "--dry-run")])
    (check "quick defaults to the paths changed since HEAD~1"
           (and (eqv? rc 0) (regexp-match? #rx"rktasm: selected" out) (regexp-match? #rx"crypto: none" out))
           (format "exit ~a\n~a~a" rc out err)))
  ;; a staged rename, to a name that git quotes without -z
  (git! "mv" "notes/n.txt" "racket/src/rktasm/n moved.txt")
  (let-values ([(rc out err rows) (gate no-base "quick" "--dry-run" "--since" "HEAD")])
    (check "quick selects for the new path of a staged rename"
           (and (eqv? rc 0) (regexp-match? #rx"rktasm: selected" out)
                (regexp-match? #rx"quick: 2 changed paths" out))
           (format "exit ~a\n~a~a" rc out err)))
  (git! "mv" "racket/src/rktasm/n moved.txt" "notes/n.txt"))

(define (check-derived)
  (define (derived-status what expected . env)
    (define-values (rc out err rows) (gate env "run" "derived" "--no-compare"))
    (check (format "derived: ~a -> ~a" what expected)
           (eq? (status-of rows "derived" "make derived") expected)
           (format "exit ~a\n~a~a" rc out err)))
  (derived-status "clean tree, make derived changes nothing" 'pass)
  (derived-status "clean tree, make derived changes a generated source" 'fail '("STUB_DERIVED" . "change"))
  ;; the run above left gen.scm modified, as work in progress does
  (derived-status "generated source already modified, make derived changes nothing" 'pass)
  (derived-status "generated source already modified, make derived changes it again" 'fail '("STUB_DERIVED" . "change"))
  (derived-status "git fails" 'abort '("GIT_DIR" . "/no/such/git-dir"))
  ;; a listed file that cannot be read: a row, not an error that ends the gate
  (let ([f (tree-file "racket" "src" "rktio" "gen.c")])
    (dynamic-wind
     (lambda () (file-or-directory-permissions f 0))
     (lambda () (derived-status "a generated source cannot be read" 'abort))
     (lambda () (file-or-directory-permissions f #o644)))))

(define (check-core)
  (define (core-status what expected . env)
    (define-values (rc out err rows) (gate env "run" "core-cs" "--no-compare"))
    (check (format "core: ~a -> ~a" what expected)
           (eq? (status-of rows "core-cs" "a.rktl") expected)
           (format "exit ~a\n~a~a" rc out err)))
  (core-status "Passed all tests, exit code 0" 'pass)
  (core-status "Passed all tests, exit code 3" 'abort '("STUB_RC" . "3")))

;; Removes what the selftest made under tmp: the regular files one by one,
;; then the directories from the bottom up. Anything else under tmp (a
;; symbolic link, a path that is not inside tmp) is reported, and then
;; nothing is removed.
(define (remove-temporary-directory!)
  (define root (string-append (path->string tmp) "/"))
  (define (inside? p) (string-prefix? (path->string (simplify-path p #f)) root))
  (define files '())
  (define dirs '()) ; children before parents
  (define unexpected '())
  (let walk ([d tmp])
    (for ([p (in-list (directory-list d #:build? #t))])
      (cond
        [(or (link-exists? p) (not (inside? p))) (set! unexpected (cons p unexpected))]
        [(directory-exists? p) (walk p) (set! dirs (cons p dirs))]
        [(file-exists? p) (set! files (cons p files))]
        [else (set! unexpected (cons p unexpected))])))
  (cond
    [(pair? unexpected)
     (set! failures (add1 failures))
     (printf "FAIL ~a not removed; neither a regular file nor a directory inside it:\n" tmp)
     (for ([p (in-list (reverse unexpected))]) (printf "     ~a\n" p))]
    [else
     (for ([f (in-list files)])
       (unless (and (inside? f) (not (link-exists? f)) (file-exists? f))
         (error 'selftest "not removed, changed since it was listed: ~a" f))
       (delete-file f))
     (for ([d (in-list (reverse dirs))])
       (unless (and (inside? d) (not (link-exists? d)))
         (error 'selftest "not removed, changed since it was listed: ~a" d))
       (delete-directory d))
     (delete-directory tmp)]))

(dynamic-wind
 void
 (lambda ()
   (check-concurrent-footprint)
   (make-tree!)
   (check-quick)
   (check-derived)
   (check-core))
 (lambda () (remove-temporary-directory!)))

(printf "~a\n" (if (zero? failures) "all checks hold" (format "~a checks failed" failures)))
(exit (if (zero? failures) 0 1))
