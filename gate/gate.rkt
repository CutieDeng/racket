#lang racket/base
;; gate.rkt: the test gate of this tree. Runs the suites below on the tree as it is
;; built, writes one result row for each test file, and compares the rows with the
;; baseline for this platform. It exits 0 when nothing got worse.
;;
;;   racket/bin/racket -y gate/gate.rkt quick [--since <rev>]   suites for the changed paths
;;   racket/bin/racket -y gate/gate.rkt full                    every suite
;;   racket/bin/racket -y gate/gate.rkt run <suite> ...          the named suites
;;   racket/bin/racket -y gate/gate.rkt compare <results.rktd>   compare a results file again
;;
;; Options (after the command):
;;   --since <rev>        quick: paths changed since <rev> (default: the merge base with
;;                        the branch named by GATE_BASE, or HEAD~1; every path of HEAD when
;;                        HEAD has no parent), plus the work tree. <rev> and GATE_BASE
;;                        must name a commit. When git fails (an unknown <rev>, no merge
;;                        base), its message is printed and the gate exits 2 without
;;                        running a suite
;;   --out <dir>          logs and results (default: .gate-out in the tree)
;;   --baseline <file>    default: gate/baseline/<os>-<arch>.rktd
;;   --update-baseline    full: write the results as the new baseline
;;   --jobs <n>           parallel `raco test` processes (default: half the processors, at most 8)
;;   --no-compare         run only
;;   --dry-run            quick: print selected suites and test files without running
;;
;; Suites:
;;   core-cs   pkgs/racket-test-core/tests/racket, each file of all.rktl and core-tests.rktl
;;             in its own Racket CS process (through quiet.rktl)
;;   core-bc   the same with racketbc; skipped when the tree has no racketbc
;;   rt        `raco test --drdr` for each file under pkgs/racket-test/tests, pkgs/net-test,
;;             pkgs/compiler-test, pkgs/racket-test-extra, pkgs/racket-tstring/tests and
;;             pkgs/tstring/tests (info.rkt omit paths honored)
;;   crypto    `raco test` for each file under racket/src/crypto/tests
;;   rktasm    `raco test` for each file under racket/src/rktasm/test (compiled first)
;;   clib      racket/src/crypto/asm/tests/run-suite.sh lib (C tests on the built archive)
;;   derived   `make derived` leaves the content of the generated sources as it was before
;;             the run, committed or not; abort when git fails or a file cannot be read
;;                                                                             (full only)
;;   kernels   racket/src/crypto/asm/regen.sh check and gate                  (full only,
;;             macOS on aarch64: the assembly kernels are regenerated and compared there)
;;   kernels-x86  racket/src/crypto/asm/x86/regen-x86.sh                       (full only)
;;             check: every committed x86 .S equals what rktasm produces from its .asm; any
;;             host, needs the generated table racket/src/rktasm/x86/data/xed-x86.rktd
;;             (racket/src/rktasm/x86/README.md says how to make it; skipped without it)
;;             gate: the C harness of every x86 kernel against the committed .S; x86-64 Linux;
;;             one row per kernel, skip where the CPU lacks the kernel's ISA (SHA-NI, VAES,
;;             AVX-512 ...: the harness says "no <ISA>" and exits 2)
;;
;; Every test process runs in its own process group under a memory limit (MEM_LIMIT_GB,
;; default 8) and a time limit, see memcap.rkt; processes that it leaves running are
;; described and stopped, see procs.rkt. A result row is
;;   (suite name status tests errors seconds)
;; with status pass, fail, abort, noreport, timeout, memlimit, leaked or skip (the
;; rktasm, clib, derived and kernels suites report a leaked run as fail, noreport,
;; abort or leaked). A core file that reports no errors and exits with a nonzero code
;; is abort; the exit code is at the end of its log. A baseline row
;; is the same without the seconds.
;;
;; Comparison with the baseline, by (suite name):
;;   regression       pass in the baseline, not pass now                      -> exit 1
;;   new failure      not in the baseline, not pass now                       -> exit 1
;;                    (with no baseline file for the platform, every row that does not pass)
;;   failure changed  not pass in both, with another status or error count    -> exit 1
;;   missing          in the baseline, no row now, in a suite that this run covers -> exit 1
;;                    (full: every suite; run: the named suites; quick: the suites and
;;                    files that it selected; compare: the suites that have a row)
;;   unstable         one of the above for a name in gate/known-unstable.rktd -> reported only
;;   fixed, new, count changed, same failure, same                            -> reported only

(require racket/list racket/string racket/port racket/file racket/system racket/path
         racket/future setup/getinfo "memcap.rkt" "procs.rkt")

;; ----------------------------------------
;; Arguments

(define argv (vector->list (current-command-line-arguments)))
(define (usage)
  (eprintf "usage: gate.rkt quick|full|run <suite>...|compare <results.rktd> [options]; see the head of gate.rkt\n")
  (exit 2))
(when (null? argv) (usage))
(define command (car argv))
(define-values (positional options)
  (let loop ([a (cdr argv)] [pos '()] [opts (hash)])
    (cond
      [(null? a) (values (reverse pos) opts)]
      [(member (car a) '("--update-baseline" "--no-compare" "--dry-run"))
       (loop (cdr a) pos (hash-set opts (car a) #t))]
      [(member (car a) '("--since" "--out" "--baseline" "--jobs"))
       (when (null? (cdr a)) (usage))
       (loop (cddr a) pos (hash-set opts (car a) (cadr a)))]
      [(regexp-match? #rx"^--" (car a)) (usage)]
      [else (loop (cdr a) (cons (car a) pos) opts)])))

(define tree
  (simplify-path (build-path (path-only (path->complete-path (find-system-path 'run-file))) 'up)))
(define (in-tree . elems) (apply build-path tree elems))
(define out-dir (path->complete-path (hash-ref options "--out" (lambda () (in-tree ".gate-out")))))
(define platform (format "~a-~a" (system-type 'os) (system-type 'arch)))
(define baseline-file
  (path->complete-path (hash-ref options "--baseline"
                                 (lambda () (in-tree "gate" "baseline" (string-append platform ".rktd"))))))
(define jobs
  (let ([j (hash-ref options "--jobs" #f)])
    (if j (string->number j) (max 1 (min 8 (quotient (processor-count) 2))))))

(define racket-exe (in-tree "racket" "bin" "racket"))
(define racketbc-exe (in-tree "racket" "bin" "racketbc"))
(define raco-exe (in-tree "racket" "bin" "raco"))

;; the tree's own addon directory when it has one: test runs must not see the user's
(unless (getenv "PLTADDONDIR")
  (when (directory-exists? (in-tree ".addon"))
    (void (putenv "PLTADDONDIR" (path->string (in-tree ".addon"))))))
(make-directory* out-dir)
(let ([tmp (build-path out-dir "tmp")])
  (make-directory* tmp)
  (void (putenv "TMPDIR" (path->string tmp))))

(define (seconds-since start) (inexact->exact (round (/ (- (current-inexact-milliseconds) start) 1000.0))))
(define (log-path suite name)
  (define d (build-path out-dir "logs" suite))
  (make-directory* d)
  (build-path d (string-append (regexp-replace* #rx"/" name "__") ".log")))

;; Processes that a run leaves behind (see "procs.rkt"): each run follows the
;; descendants of its subprocess and lists them in a registry file named
;; after this gate's pid; leftovers of a gate that was killed are stopped
;; when the next gate starts.
(define registry-dir (build-path out-dir "procs"))
(make-directory* registry-dir)
(define registry-file* (registry-file registry-dir "gate-"))
(let ([stale (stale-registry-leftovers registry-dir "gate-")])
  (unless (null? stale)
    (define log (build-path out-dir "stale-processes.log"))
    (call-with-output-file log #:exists 'append
      (lambda (o)
        (describe-processes stale o #:why "left running by an earlier gate")
        (fprintf o "still running after SIGKILL: ~a\n" (stop-processes! stale))))
    (printf "stopped ~a process~a left running by an earlier gate; see ~a\n"
            (length stale) (if (= 1 (length stale)) "" "es") log)))

;; Runs exe with args in dir under the limits; -> (values outcome exit-code output).
;; outcome is 'done, 'timeout, 'memlimit, 'leaked when the run was done but
;; left processes running, or 'abort when following the processes failed (they
;; are then killed, and the error is at the end of the output). Processes still
;; running after the run (and, on a timeout or memory limit, before the kill)
;; are described at the end of the output; leftovers are stopped.
(define (run/capped exe args dir timeout-secs [limit-kb mem-limit-kb])
  (define-values (p out in err) (values #f #f #f #f))
  (define (start-failed e)
    ;; the subprocess may have started before the error; it is still the
    ;; leader of its group, so `subprocess-kill` reaches the group
    (when p
      (subprocess-kill p #t)
      (sync/timeout 5 p)
      (close-input-port out)
      (close-output-port in))
    (values 'abort (and p (subprocess-status p))
            (format "\n==== gate: following the processes failed: ~a ====\n" (exn-message e))))
  (define tracker
    (with-handlers ([exn:fail? values])
      (make-tracker
       (lambda (tag)
         (define env (environment-variables-copy (current-environment-variables)))
         (environment-variables-set! env (string->bytes/utf-8 tag-variable) (string->bytes/utf-8 tag))
         (set!-values (p out in err)
                      (parameterize ([current-directory dir] [subprocess-group-enabled #t]
                                     [current-environment-variables env])
                        (apply subprocess #f #f 'stdout exe args)))
         (subprocess-pid p))
       #:registry registry-file*)))
  (if (exn? tracker)
      (start-failed tracker)
      (run/capped* p out in tracker timeout-secs limit-kb)))

(define (run/capped* p out in tracker timeout-secs limit-kb)
  (close-output-port in)
  ;; kept as it comes, so that what was read is there if reading is cut off
  (define text (open-output-string))
  (define reader (thread (lambda () (copy-port out text))))
  (define diag (open-output-string))
  (define (follow-failed e)
    (fprintf diag "\n==== gate: following the processes failed: ~a ====\n" (exn-message e))
    (fprintf diag "killed; still running: ~a\n" (tracker-kill! tracker)))
  (define-values (outcome peak-kb)
   (with-handlers ([exn:fail? (lambda (e) (follow-failed e) (values 'abort #f))])
    (wait/cap p timeout-secs limit-kb
              #:tick (lambda (snap) (tracker-tick! tracker snap))
              #:before-kill (lambda (why)
                              ;; paused, so that they do not go on (allocating,
                              ;; say) while they are described
                              (define running (tracker-running tracker))
                              (pause-processes! running)
                              (describe-processes running diag
                                                  #:why (format "~a, before the kill" why))))))
  ;; stop leftovers before waiting for the output: a leftover can hold the pipe;
  ;; left is #f when following the processes failed
  (define left
    (with-handlers ([exn:fail? (lambda (e) (follow-failed e) #f)])
      (define left (if (eq? outcome 'abort) #f (tracker-leftovers tracker)))
      (when (pair? left)
        (describe-processes left diag #:why "left running after the run")
        (fprintf diag "still running after SIGKILL: ~a\n" (stop-processes! left)))
      left))
  (unless (sync/timeout 30 reader)
    (fprintf diag "\n==== output still open 30 s after the run; not read further ====\n")
    (kill-thread reader))
  (close-input-port out)
  (values (cond [(not left) 'abort]
                [(and (eq? outcome 'done) (pair? left)) 'leaked]
                [else outcome])
          (subprocess-status p)
          (string-append (get-output-string text) (get-output-string diag))))

;; ----------------------------------------
;; Suites; each returns a list of rows

(define core-dir (in-tree "pkgs" "racket-test-core" "tests" "racket"))
(define (core-files)
  (define (listed name)
    (define s (file->string (build-path core-dir name)))
    (for/list ([m (regexp-match* #rx"[(]load-(?:relative|in-sandbox) \"([^\"]+)\"[)]" s #:match-select cadr)]
               #:unless (member m '("loadtest.rktl" "core-tests.rktl")))
      m))
  (remove-duplicates (append (listed "core-tests.rktl") (listed "all.rktl"))))

(define (run-core suite exe only)
  (cond
    [(not (file-exists? exe))
     (printf "~a: ~a is not built; suite skipped\n" suite exe)
     '()]
    [else
     (define timeout-secs (string->number (or (getenv "CORE_TIMEOUT") "1500")))
     (for/list ([f (in-list (core-files))]
                #:when (or (not only) (member f only)))
       (define start (current-inexact-milliseconds))
       (define-values (outcome rc text) (run/capped exe (list "-f" "quiet.rktl" "--" f) core-dir timeout-secs))
       (call-with-output-file (log-path suite f) #:exists 'truncate
         (lambda (o) (write-string text o) (fprintf o "\n==== gate: exit code ~a ====\n" rc)))
       (define tests (let ([m (regexp-match #rx"Performed ([0-9]+) expression tests" text)])
                       (and m (string->number (cadr m)))))
       (define errs (let ([m (regexp-match #rx"Errors were \\[([0-9]+)\\]" text)])
                      (cond [m (string->number (cadr m))]
                            [(regexp-match? #rx"Passed all tests" text) 0]
                            [else #f])))
       (define status (cond [(memq outcome '(memlimit timeout leaked abort)) outcome]
                            [(regexp-match? #rx"ERROR: " text) 'abort]
                            [(not tests) 'noreport]
                            [(not (eqv? errs 0)) 'fail]
                            ;; quiet.rktl exits with 0 after "Passed all tests"; another
                            ;; exit code is a failure after the report (at exit, say)
                            [(eqv? rc 0) 'pass]
                            [else 'abort]))
       (define row (list suite f status tests errs (seconds-since start)))
       (printf "~s\n" row) (flush-output)
       row)]))

;; test files under dir, without what info.rkt files omit
(define (collect-test-files dir)
  (define (omits dir)
    (define info (with-handlers ([void (lambda (e) #f)]) (get-info/full dir)))
    (define (get k) (if info (info k (lambda () '())) '()))
    (define (norm l)
      (cond [(eq? l 'all) 'all]
            [(list? l) (for/list ([p (in-list l)] #:when (or (string? p) (path? p)))
                         (simplify-path (build-path dir p)))]
            [else '()]))
    (let ([a (norm (get 'test-omit-paths))] [b (norm (get 'compile-omit-paths))])
      (if (or (eq? a 'all) (eq? b 'all)) 'all (append a b))))
  (let collect ([dir dir] [inherited '()])
    (define om (omits dir))
    (cond
      [(eq? om 'all) '()]
      [else
       (define skip (append inherited om))
       (define (skipped? p)
         (define ps (path->string (simplify-path p)))
         (for/or ([s (in-list skip)])
           (define ss (path->string s))
           (or (equal? ps ss) (string-prefix? ps (string-append ss "/")))))
       (sort
        (for*/list ([e (in-list (directory-list dir #:build? #t))]
                    #:unless (skipped? e)
                    #:unless (member (path->string (file-name-from-path e)) '("compiled" "info.rkt"))
                    [f (in-list (cond [(directory-exists? e) (collect e skip)]
                                      [(regexp-match? #rx"[.](rkt|scrbl)$" (path->string e)) (list e)]
                                      [else '()]))])
          f)
        string<? #:key path->string)])))

(define (relative f) (path->string (find-relative-path tree (simplify-path f))))

;; tests that need more than MEM_LIMIT_GB by design
(define limit-overrides-gb '(("pkgs/racket-test/tests/racket/stress/fact.rkt" . 16)))

;; `raco test --drdr` for each of files (complete paths), `jobs` at a time
(define (run-raco-test suite files)
  (define timeout-secs (string->number (or (getenv "RT_TIMEOUT") "900")))
  (define (run-one f)
    (define name (relative f))
    (define start (current-inexact-milliseconds))
    (define-values (outcome rc text)
      (run/capped raco-exe (list "test" "--drdr" "--timeout" (number->string timeout-secs) name)
                  tree (+ 120 timeout-secs)
                  (let ([o (assoc name limit-overrides-gb)])
                    (if o (* (cdr o) 1024 1024) mem-limit-kb))))
    (call-with-output-file (log-path suite name) #:exists 'truncate (lambda (o) (write-string text o)))
    (define m-fail (regexp-match #rx"([0-9]+)/([0-9]+) test failures" text))
    (define m-pass (regexp-match #rx"([0-9]+) tests? passed" text))
    (define status (cond [(memq outcome '(memlimit timeout leaked abort)) outcome]
                         [(eqv? rc 0) 'pass]
                         [else 'fail]))
    (list suite name status
          (and m-pass (string->number (cadr m-pass)))
          (and m-fail (string->number (cadr m-fail)))
          (seconds-since start)))
  ;; an error in the gate itself gives an abort row; a worker that died would
  ;; leave the loop below waiting for a row forever
  (define (run-one/abort f)
    (with-handlers ([exn:fail?
                     (lambda (e)
                       (define name (with-handlers ([(lambda (x) #t) (lambda (x) (format "~a" f))])
                                      (relative f)))
                       ;; the log may be what failed (disk full, say); the row comes first
                       (with-handlers ([(lambda (x) #t) void])
                         (call-with-output-file (log-path suite name) #:exists 'truncate
                           (lambda (o) (fprintf o "gate error while running the test:\n~a\n" (exn-message e)))))
                       (list suite name 'abort #f #f 0))])
      (run-one f)))
  (define work (make-channel))
  (define done (make-channel))
  (for ([i (in-range jobs)])
    (thread (lambda () (let loop () (define f (channel-get work)) (when f (channel-put done (run-one/abort f)) (loop))))))
  (thread (lambda () (for ([f (in-list files)]) (channel-put work f)) (for ([i (in-range jobs)]) (channel-put work #f))))
  (printf "~a: ~a files, ~a at a time\n" suite (length files) jobs) (flush-output)
  (for/list ([i (in-range (length files))])
    (define row (channel-get done))
    (printf "~s\n" row) (flush-output)
    row))

(define rt-dirs
  '(("pkgs" "racket-test" "tests")
    ("pkgs" "net-test")
    ("pkgs" "compiler-test")
    ("pkgs" "racket-test-extra")
    ("pkgs" "racket-tstring" "tests")
    ("pkgs" "tstring" "tests")))
(define (rt-files) (append* (for/list ([d (in-list rt-dirs)]) (collect-test-files (apply in-tree d)))))
(define (under? f . elems) (string-prefix? (relative f) (string-append (string-join elems "/") "/")))

(define (run-rt only) ; only: #f or a predicate on relative names
  (run-raco-test "rt" (for/list ([f (in-list (rt-files))] #:when (or (not only) (only (relative f)))) f)))

(define (run-crypto)
  (run-raco-test "crypto" (collect-test-files (in-tree "racket" "src" "crypto" "tests"))))

(define (run-rktasm)
  (define dir (in-tree "racket" "src" "rktasm" "test"))
  (define files (collect-test-files dir))
  ;; rktasm is not a collection, so `raco setup` does not compile it; uncompiled, the
  ;; tests that run the assembler in subprocesses take minutes each
  (define tests (for/list ([f (in-list files)]
                           #:when (regexp-match? #rx"(-test|/test-[^/]*|alloc-tests)[.]rkt$" (path->string f)))
                  f))
  (printf "rktasm: compiling ~a test files\n" (length tests)) (flush-output)
  (define-values (outcome rc text)
    (run/capped raco-exe (list* "make" "-j" (number->string jobs) (map path->string tests)) tree 3600))
  (call-with-output-file (log-path "rktasm" "raco-make") #:exists 'truncate (lambda (o) (write-string text o)))
  (cons (list "rktasm" "(raco make)" (if (and (eq? outcome 'done) (eqv? rc 0)) 'pass 'fail) #f #f 0)
        (run-raco-test "rktasm" files)))

(define (run-clib)
  (define start (current-inexact-milliseconds))
  (define-values (outcome rc text)
    (run/capped (find-executable-path "bash") (list "asm/tests/run-suite.sh" "lib")
                (in-tree "racket" "src" "crypto") 1800))
  (call-with-output-file (log-path "clib" "run-suite") #:exists 'truncate (lambda (o) (write-string text o)))
  (define rows
    (for/list ([m (in-list (regexp-match* #px"(?m:^  (\\S+)\\s+(PASS|FAIL|BUILD-FAIL|SKIP)\\b)" text #:match-select cdr))])
      (list "clib" (car m)
            (case (cadr m) [("PASS") 'pass] [("SKIP") 'skip] [else 'fail])
            #f #f 0)))
  (define (whole status) (list "clib" "(run-suite.sh lib)" status #f #f (seconds-since start)))
  (define all
    (cond
      ;; the archive is missing or the script did not get to the tests
      [(null? rows) (list (whole (if (eq? outcome 'done) 'noreport outcome)))]
      ;; the script was stopped (timeout, memory limit, a process left running): the rows
      ;; are those of the tests before that
      [(not (eq? outcome 'done)) (append rows (list (whole outcome)))]
      ;; a nonzero exit with no failing row: the rows do not say what failed
      [(and (not (eqv? rc 0)) (not (assq 'fail (map cddr rows)))) (append rows (list (whole 'fail)))]
      [else rows]))
  (for ([r (in-list all)]) (printf "~s\n" r))
  all)

;; git in the tree; -> (values exit-code stdout stderr)
(define (git* . args)
  (define exe (find-executable-path "git"))
  (unless exe (raise (exn:fail:git "git: not found on PATH" (current-continuation-marks))))
  (define out (open-output-string))
  (define err (open-output-string))
  (define rc
    (parameterize ([current-directory tree] [current-output-port out] [current-error-port err]
                   [current-input-port (open-input-string "")])
      (apply system*/exit-code exe args)))
  (values rc (get-output-string out) (get-output-string err)))

;; -> stdout. A git command that fails raises exn:fail:git with git's own
;; message: empty output from a failed command must not read as "no changed
;; paths" or "no difference".
(struct exn:fail:git exn:fail ())
(define (git . args)
  (define-values (rc out err) (apply git* args))
  (unless (eqv? rc 0)
    (raise (exn:fail:git (format "git ~a: exit code ~a\n~a" (string-join args " ") rc err)
                         (current-continuation-marks))))
  out)

;; path -> SHA-1 of its content, for every file under dirs that git lists:
;; tracked, or untracked and not ignored
(define (content-snapshot dirs)
  (define listing (apply git "ls-files" "-z" "--cached" "--others" "--exclude-standard" "--" dirs))
  (for/hash ([f (in-list (string-split listing "\0"))])
    (define p (in-tree f))
    (values f (cond [(file-exists? p) (call-with-input-file p sha1-bytes)]
                    [(directory-exists? p) 'directory]
                    [else 'absent]))))

;; The generated sources may differ from HEAD before the run (work in
;; progress); what counts is whether `make derived` changes their content.
(define (run-derived)
  (define start (current-inexact-milliseconds))
  (define dirs '("racket/src/cs/schemified" "racket/src/bc" "racket/src/rktio"))
  (define (row status)
    (define r (list "derived" "make derived" status #f #f (seconds-since start)))
    (printf "~s\n" r)
    (list r))
  (define (write-log . strs)
    (call-with-output-file (log-path "derived" "make-derived") #:exists 'truncate
      (lambda (o) (for ([s (in-list strs)]) (write-string s o)))))
  (define make-output "")
  (with-handlers ([exn:fail?
                   ;; git failed, or a listed file went away or could not be read while
                   ;; it was hashed: without the two snapshots there is nothing to compare
                   (lambda (e)
                     (write-log make-output (format "\ngate: ~a\n" (exn-message e)))
                     (row 'abort))])
    (define before (content-snapshot dirs))
    (define-values (outcome rc text) (run/capped (find-executable-path "make") '("derived") tree 3600))
    (set! make-output text)
    (define after (content-snapshot dirs))
    (define changed
      (sort (for/list ([f (in-list (remove-duplicates (append (hash-keys before) (hash-keys after))))]
                       #:unless (equal? (hash-ref before f 'absent) (hash-ref after f 'absent)))
              f)
            string<?))
    (write-log text
               (format "\n--- generated sources changed by make derived: ~a\n" (length changed))
               (apply string-append (for/list ([f (in-list changed)]) (format "~a\n" f)))
               (format "--- git status after:\n~a" (apply git "status" "--short" "--" dirs)))
    (row (cond [(not (and (eq? outcome 'done) (eqv? rc 0))) 'abort]
               [(null? changed) 'pass]
               [else 'fail]))))

(define (run-kernels)
  (cond
    [(not (and (eq? (system-type 'os) 'macosx) (eq? (system-type 'arch) 'aarch64)))
     (printf "kernels: needs macOS on aarch64; suite skipped\n")
     '()]
    [else
     (putenv "RACKET" (path->string racket-exe))
     (for/list ([mode (in-list '("check" "gate"))])
       (define start (current-inexact-milliseconds))
       (define-values (outcome rc text)
         (run/capped (find-executable-path "bash") (list "asm/regen.sh" mode)
                     (in-tree "racket" "src" "crypto") 7200))
       (call-with-output-file (log-path "kernels" mode) #:exists 'truncate (lambda (o) (write-string text o)))
       (define row (list "kernels" (string-append "regen.sh " mode)
                         (cond [(not (eq? outcome 'done)) outcome] [(eqv? rc 0) 'pass] [else 'fail])
                         #f #f (seconds-since start)))
       (printf "~s\n" row) (flush-output)
       row)]))

;; The x86 kernels: before this suite nothing compared a committed x86 .S with its .asm, and
;; test_p256_x86.c (which found the P-256 squaring carry, 96ccc182c9 / 75c3cede14) ran nowhere.
(define (run-kernels-x86)
  (define table (in-tree "racket" "src" "rktasm" "x86" "data" "xed-x86.rktd"))
  (define x86-linux? (and (eq? (system-type 'os) 'unix) (eq? (system-type 'arch) 'x86_64)))
  (putenv "RACKET" (path->string racket-exe))
  (append*
   (for/list ([mode (in-list '("check" "gate"))])
     (cond
       [(and (equal? mode "check") (not (file-exists? table)))
        (printf "kernels-x86 check: ~a is missing (generated, not in the repository; see racket/src/rktasm/x86/README.md); skipped\n" table)
        '()]
       [(and (equal? mode "gate") (not x86-linux?))
        (printf "kernels-x86 gate: needs x86-64 Linux; skipped\n")
        '()]
       [else
        (define start (current-inexact-milliseconds))
        (define-values (outcome rc text)
          (run/capped (find-executable-path "sh") (list "asm/x86/regen-x86.sh" mode)
                      (in-tree "racket" "src" "crypto") 7200))
        (call-with-output-file (log-path "kernels-x86" mode) #:exists 'truncate (lambda (o) (write-string text o)))
        (define whole (list "kernels-x86" (string-append "regen-x86.sh " mode)
                            (cond [(not (eq? outcome 'done)) outcome] [(eqv? rc 0) 'pass] [else 'fail])
                            #f #f (seconds-since start)))
        ;; gate: a row for each kernel (regen-x86.sh prints "gate(<kernel>): PASS|FAIL|SKIP ..."),
        ;; so a kernel skipped on this CPU is a skip row and not a failed suite
        (define per-kernel
          (if (equal? mode "gate")
              (for/list ([m (in-list (regexp-match* #px"(?m:^gate\\((\\S+)\\): (PASS|FAIL|SKIP)\\b)" text
                                                    #:match-select cdr))])
                (list "kernels-x86" (string-append "gate " (car m))
                      (case (cadr m) [("PASS") 'pass] [("SKIP") 'skip] [else 'fail])
                      #f #f 0))
              '()))
        (define rows
          (cond
            [(null? per-kernel) (list whole)]
            ;; the script stopped early (timeout, memory limit) or failed with no failing kernel
            ;; row: keep the whole-run row too
            [(or (not (eq? outcome 'done))
                 (and (not (eqv? rc 0)) (not (assq 'fail (map cddr per-kernel)))))
             (append per-kernel (list whole))]
            [else per-kernel]))
        (for ([r (in-list rows)]) (printf "~s\n" r))
        (flush-output)
        rows]))))

;; ----------------------------------------
;; quick: suites from changed paths

;; -> list of selections: 'core-cs 'core-bc 'crypto 'rktasm 'clib, or (cons 'rt predicate),
;; or (cons 'core (list file ...))
;; rev -> the hash of the commit that it names. What the user gives (--since,
;; GATE_BASE) goes to git only here, after --end-of-options: put into `git
;; diff` as it is, a value such as "--" or "-R" is an option that changes what
;; the diff means, and git still exits with 0.
(define (resolve-commit rev)
  (define hash
    (string-trim (git "rev-parse" "--verify" "--end-of-options" (string-append rev "^{commit}"))))
  (unless (regexp-match? #px"^[0-9a-f]{40,64}$" hash)
    (raise (exn:fail:git (format "git rev-parse: ~s is not the hash of a commit, for ~s" hash rev)
                         (current-continuation-marks))))
  hash)

;; Paths in the NUL-separated output of `git status --porcelain=v1 -z`: a
;; record is "XY path"; for a rename or copy (R or C in X or Y) the path is
;; the new one and the next field is the old one, and both count as changed.
(define (status-paths text)
  (let loop ([fields (string-split text "\0" #:trim? #f)])
    (cond
      [(null? fields) '()]
      [(< (string-length (car fields)) 4) (loop (cdr fields))]
      [else
       (define f (car fields))
       (define path (substring f 3))
       (if (and (regexp-match? #rx"[RC]" (substring f 0 2)) (pair? (cdr fields)))
           (list* path (cadr fields) (loop (cddr fields)))
           (cons path (loop (cdr fields))))])))

(define (changed-paths)
  (define base (or (getenv "GATE_BASE") ""))
  (define since
    (cond
      [(hash-ref options "--since" #f) => resolve-commit]
      [(not (equal? base "")) (resolve-commit (string-trim (git "merge-base" "HEAD" (resolve-commit base))))]
      [else
       (git "rev-parse" "--verify" "HEAD^{commit}")
       (define-values (rc out err) (git* "rev-parse" "--verify" "--quiet" "HEAD~1^{commit}"))
       (cond
         [(eqv? rc 0) (resolve-commit "HEAD~1")]
         [else
          ;; HEAD is a root commit: compared with the empty tree, every path of HEAD
          ;; is a changed path
          (printf "quick: HEAD has no parent; every path of HEAD counts as changed\n")
          (string-trim (git "hash-object" "-t" "tree" "/dev/null"))])]))
  (printf "quick: paths changed since ~a, and in the work tree\n" since)
  ;; -z: paths as they are, not quoted; --no-renames: a renamed file is its old
  ;; path removed and its new path added, so both are listed
  (remove-duplicates
   (append (string-split (git "diff" "--name-only" "-z" "--no-renames" since "HEAD" "--") "\0")
           (status-paths (git "status" "--porcelain=v1" "-z")))))

(define (prefix-pred . prefixes)
  (lambda (name) (for/or ([p (in-list prefixes)]) (string-prefix? name p))))
(define (exact-pred . names)
  (lambda (name) (and (member name names) #t)))

(define standalone-rt-tests
  '(;; r11 data structures & rktrandom regression suites
    "pkgs/racket-test/tests/racket/intset-ipmap-regression.rkt"
    "pkgs/racket-test/tests/racket/datastruct-r11-regression.rkt"
    "pkgs/racket-test/tests/racket/rktrandom-r11-regression.rkt"
    "pkgs/racket-test/tests/racket/rgen.rkt"
    "pkgs/racket-test/tests/racket/intmap-runtime-adapter.rkt"
    "pkgs/racket-test/tests/racket/pvector.rkt"
    "pkgs/racket-test/tests/racket/pvector-builtin-print.rkt"
    "pkgs/racket-test/tests/racket/pvector-kernel-multi.rkt"
    "pkgs/racket-test/tests/racket/pvector-literal-depth.rkt"
    "pkgs/racket-test/tests/racket/pvector-print-base.rkt"
    "pkgs/racket-test/tests/racket/pvector-runtime-adapter.rkt"
    "pkgs/racket-test/tests/racket/pvector-unsafe-protect.rkt"
    "pkgs/racket-test/tests/racket/swisstable-reentry.rkt"
    ;; places, threads, GC, compiler, pkg/setup/cm, and REPL standalone regressions
    "pkgs/racket-test/tests/racket/place-message-sharing.rkt"
    "pkgs/racket-test/tests/racket/place-pvector.rkt"
    "pkgs/racket-test/tests/racket/place-channel-ffi.rkt"
    "pkgs/racket-test/tests/racket/place-channel-chaperone.rkt"
    "pkgs/racket-test/tests/racket/locale-first-use-places.rkt"
    "pkgs/racket-test/tests/racket/replace-evt-retry.rkt"
    "pkgs/racket-test/tests/racket/local-set-enabled.rkt"
    "pkgs/racket-test/tests/racket/primitive-no-prompt-audit.rkt"
    "pkgs/racket-test/tests/racket/fasl-gen-error.rkt"
    "pkgs/racket-test/tests/racket/mem-pause.rkt"
    "pkgs/racket-test/tests/racket/memory-region.rkt"
    "pkgs/racket-test/tests/racket/memory-region-heap.rkt"
    "pkgs/racket-test/tests/racket/memory-region-remset.rkt"
    "pkgs/racket-test/tests/racket/memory-region-stress.rkt"
    "pkgs/racket-test/tests/racket/startup-gc-window.rkt"
    "pkgs/racket-test/tests/racket/startup-pack.rkt"
    "pkgs/racket-test/tests/racket/cm-load-retry.rkt"
    "pkgs/racket-test/tests/racket/cm-recompile-dep-order.rkt"
    "pkgs/racket-test/tests/racket/readline-save-history.rkt"
    "pkgs/racket-test/tests/pkg/tests-update-content.rkt"
    "pkgs/racket-test/tests/setup/user-scope-files.rkt"
    "pkgs/racket-test/tests/openssl/test-driver-concurrency.rkt"
    "pkgs/racket-test/tests/openssl/test-write-break.rkt"
    "pkgs/racket-test/tests/openssl/test-write-break-kind.rkt"))

(define (select-for-path p)
  (define (at? . prefixes) (for/or ([x (in-list prefixes)]) (string-prefix? p x)))
  (cond
    ;; the gate itself, documentation, notes
    [(at? "gate/" "reviews/" "experiments/") '()]
    [(regexp-match? #rx"[.](md|scrbl)$" p) '()]
    ;; a changed test file runs itself
    [(at? "pkgs/racket-test-core/tests/racket/")
     (list (cons 'core (list (path->string (file-name-from-path p)))))]
    [(and (at? "pkgs/racket-test/tests/" "pkgs/net-test/" "pkgs/compiler-test/"
               "pkgs/racket-test-extra/" "pkgs/racket-tstring/tests/" "pkgs/tstring/tests/")
          (regexp-match? #rx"[.]rkt$" p))
     ;; standalone regression files run directly; otherwise run the enclosing
     ;; directory in case the file is a helper that sibling tests require
     (if (member p standalone-rt-tests)
         (list (cons 'rt (exact-pred p)))
         (list (cons 'rt (prefix-pred (path->string (path-only p))))))]
    [(at? "pkgs/racket-tstring/" "pkgs/tstring/"
          "racket/collects/racket/interactive/tstring.rkt"
          "racket/collects/racket/interactive/tstring-reader.rkt")
     (list (cons 'rt (prefix-pred "pkgs/racket-tstring/tests/" "pkgs/tstring/tests/")))]
    [(at? "racket/src/crypto/tests/") '(crypto)]
    [(at? "racket/src/rktasm/") '(rktasm)]
    ;; the crypto library: its C tests, the primitives, and everything that does TLS
    [(at? "racket/src/crypto/")
     (list 'clib 'crypto
           (cons 'core '("crypto.rktl" "crypto-aead.rktl" "crypto-digest.rktl" "crypto-kdf.rktl" "crypto-kem.rktl"
                         "crypto-kex.rktl" "crypto-mac.rktl" "crypto-sign.rktl"))
           (cons 'rt (prefix-pred "pkgs/racket-test/tests/openssl/" "pkgs/net-test/tests/net/quic/")))]
    [(at? "racket/src/rkttls/" "racket/collects/openssl/")
     (list 'crypto (cons 'rt (prefix-pred "pkgs/racket-test/tests/openssl/" "pkgs/net-test/tests/net/")))]
    [(at? "racket/collects/net/quic/") (list (cons 'rt (prefix-pred "pkgs/net-test/tests/net/quic/")))]
    [(at? "racket/collects/net/") (list (cons 'rt (prefix-pred "pkgs/net-test/")))]
    [(at? "racket/src/" "racket/collects/")
     ;; targeted suites run in addition to the whole core suite of the
     ;; VM that the path belongs to, not instead of it
     (append (targeted-for-path at?)
             (if (at? "racket/src/bc/") '(core-bc) '(core-cs)))]
    [else '()]))

;; extra suites for a path under "racket/src/" or "racket/collects/"; the
;; caller adds core-bc or core-cs
(define (targeted-for-path at?)
  (cond
    ;; rktrandom: C library (linked into both VMs), BC primitive table, and
    ;; Racket generator layer
    [(at? "racket/src/random/")
     (list 'core-bc
           (cons 'rt (exact-pred "pkgs/racket-test/tests/racket/rgen.rkt"
                                 "pkgs/racket-test/tests/racket/rktrandom-r11-regression.rkt")))]
    [(at? "racket/src/bc/src/rktrandom_prims.c"
          "racket/collects/racket/random/" "racket/collects/racket/random.rkt")
     (list (cons 'rt (exact-pred "pkgs/racket-test/tests/racket/rgen.rkt"
                                 "pkgs/racket-test/tests/racket/rktrandom-r11-regression.rkt")))]
    ;; persistent data structures and their r11 regression suites
    [(at? "racket/collects/racket/intset.rkt" "racket/collects/racket/ipmap.rkt")
     (list (cons 'rt (exact-pred "pkgs/racket-test/tests/racket/intset-ipmap-regression.rkt"
                                 "pkgs/racket-test/tests/racket/datastruct-r11-regression.rkt")))]
    [(at? "racket/collects/racket/graph.rkt" "racket/collects/racket/omap.rkt"
          "racket/collects/racket/intbits.rkt" "racket/collects/racket/intmap.rkt"
          "racket/collects/racket/private/intmap-runtime-adapter.rkt"
          "racket/src/expander/read/intmap-literal.rkt"
          "racket/src/cs/rumble/intmap.ss" "racket/src/cs/rumble/intmap-ordered.ss"
          "racket/src/bc/src/intmap.c")
     ;; the core files also run on the other VM
     (list (cons 'core '("intbits.rktl" "intmap.rktl" "omap.rktl"))
           (cons 'rt (exact-pred "pkgs/racket-test/tests/racket/datastruct-r11-regression.rkt"
                                 "pkgs/racket-test/tests/racket/intmap-runtime-adapter.rkt"
                                 "pkgs/racket-test/tests/racket/intset-ipmap-regression.rkt")))]
    ;; place message sharing and pvector place transport
    [(at? "racket/src/bc/src/place.c"
          "racket/src/cs/rumble/place.ss" "racket/collects/racket/place.rkt"
          "racket/collects/racket/private/place")
     (list (cons 'rt (exact-pred "pkgs/racket-test/tests/racket/place-message-sharing.rkt"
                                 "pkgs/racket-test/tests/racket/place-pvector.rkt"
                                 "pkgs/racket-test/tests/racket/place-channel-ffi.rkt")))]
    ;; local-set! compiler pass (enabled via PLT_LINKLET_LOCAL_SET in local-set-enabled.rkt)
    [(at? "racket/src/schemify/local-set.rkt" "racket/src/schemify/capture-free.rkt")
     (list (cons 'rt (exact-pred "pkgs/racket-test/tests/racket/local-set-enabled.rkt")))]
    ;; compiler manager, startup pack, and package installer targeted regressions
    [(at? "racket/collects/compiler/private/cm-minimal.rkt")
     (list (cons 'rt (exact-pred "pkgs/racket-test/tests/racket/cm-load-retry.rkt"
                                 "pkgs/racket-test/tests/racket/cm-recompile-dep-order.rkt")))]
    [(at? "racket/collects/setup/private/startup-pack.rkt")
     (list (cons 'rt (exact-pred "pkgs/racket-test/tests/racket/startup-pack.rkt"
                                 "pkgs/racket-test/tests/setup/user-scope-files.rkt")))]
    [(at? "racket/collects/pkg/private/install.rkt")
     (list (cons 'rt (exact-pred "pkgs/racket-test/tests/pkg/tests-update-content.rkt")))]
    [else '()]))

;; ----------------------------------------
;; Run

(define (write-results rows file)
  (call-with-output-file file #:exists 'truncate
    (lambda (o)
      (for ([r (in-list (sort rows string<? #:key (lambda (r) (string-append (car r) " " (cadr r)))))])
        (write r o) (newline o)))))

(define (run-suite name)
  (case name
    [("core-cs") (run-core "core-cs" racket-exe #f)]
    [("core-bc") (run-core "core-bc" racketbc-exe #f)]
    [("rt") (run-rt #f)]
    [("crypto") (run-crypto)]
    [("rktasm") (run-rktasm)]
    [("clib") (run-clib)]
    [("derived") (run-derived)]
    [("kernels") (run-kernels)]
    [("kernels-x86") (run-kernels-x86)]
    [else (eprintf "unknown suite: ~a\n" name) (exit 2)]))

(define (run-quick)
  (define paths
    ;; no selection without the changed paths: not "run nothing", not "run everything"
    (with-handlers ([exn:fail:git? (lambda (e) (eprintf "gate: quick: ~a\n" (exn-message e)) (exit 2))])
      (changed-paths)))
  (define selections (remove-duplicates (append* (map select-for-path paths))))
  (define (whole? s) (memq s selections))
  (define core-only (remove-duplicates (append* (for/list ([s (in-list selections)] #:when (and (pair? s) (eq? (car s) 'core))) (cdr s)))))
  (define rt-preds (for/list ([s (in-list selections)] #:when (and (pair? s) (eq? (car s) 'rt))) (cdr s)))
  (define (rt-selected? name) (for/or ([p (in-list rt-preds)]) (p name)))
  (printf "quick: ~a changed paths\n" (length paths))
  (cond
    [(hash-ref options "--dry-run" #f)
     (printf "core-cs: ~a\n" (cond [(whole? 'core-cs) 'all] [(pair? core-only) core-only] [else 'none]))
     (printf "core-bc: ~a\n" (cond [(whole? 'core-bc) 'all] [(pair? core-only) core-only] [else 'none]))
     (define selected-rt (if (pair? rt-preds) (for/list ([f (in-list (rt-files))] #:when (rt-selected? (relative f))) (relative f)) '()))
     (printf "rt (~a files):\n" (length selected-rt))
     (for ([f (in-list selected-rt)]) (printf "  ~a\n" f))
     (for ([s (in-list '(crypto rktasm clib))])
       (printf "~a: ~a\n" s (if (whole? s) 'selected 'none)))
     (exit 0)]
    [else
     (set! covered?
           (lambda (suite name)
             (cond
               [(member suite '("core-cs" "core-bc"))
                (or (and (whole? (string->symbol suite)) #t) (and (member name core-only) #t))]
               [(equal? suite "rt") (and (rt-selected? name) #t)]
               [(member suite '("crypto" "rktasm" "clib")) (and (whole? (string->symbol suite)) #t)]
               [else #f])))
     (append
      (cond [(whole? 'core-cs) (run-core "core-cs" racket-exe #f)]
            [(pair? core-only) (run-core "core-cs" racket-exe core-only)]
            [else '()])
      (cond [(whole? 'core-bc) (run-core "core-bc" racketbc-exe #f)]
            [(pair? core-only) (run-core "core-bc" racketbc-exe core-only)]
            [else '()])
      (if (pair? rt-preds) (run-rt rt-selected?) '())
      (if (whole? 'crypto) (run-crypto) '())
      (if (whole? 'rktasm) (run-rktasm) '())
      (if (whole? 'clib) (run-clib) '()))]))

;; ----------------------------------------
;; Compare

(define (load-rows file)
  (for/hash ([r (in-list (file->list file))]) (values (cons (car r) (cadr r)) r)))
(define (row-status r) (list-ref r 2))
(define (row-tests r) (list-ref r 3))
(define (row-errors r) (list-ref r 4))

;; (suite name) -> boolean: whether this run was to produce a row for a baseline row of
;; that suite and name. A suite that is skipped or stops before its first row leaves no
;; rows, so the rows themselves do not say what was covered.
(define covered? (lambda (suite name) #t))

(define (compare rows)
  (define known-unstable
    (let ([f (in-tree "gate" "known-unstable.rktd")])
      (if (file-exists? f) (for/hash ([e (in-list (file->list f))]) (values (cons (car e) (cadr e)) (caddr e))) (hash))))
  (let ()
     ;; without a baseline every row is new: a row that does not pass is a new failure
     (unless (file-exists? baseline-file)
       (printf "no baseline for this platform (~a): every failure counts as new\n" baseline-file))
     (define base (if (file-exists? baseline-file) (load-rows baseline-file) (hash)))
     (define classes (make-hash))
     (define (note! class r b)
       (hash-update! classes class (lambda (l) (cons (list r b) l)) '()))
     (for ([r (in-list rows)])
       (define key (cons (car r) (cadr r)))
       (define b (hash-ref base key #f))
       (define pass? (memq (row-status r) '(pass skip)))
       (define bad
         (cond
           [(and (not b) (not pass?)) 'new-failure]
           [(not b) 'new]
           [(and (memq (row-status b) '(pass skip)) (not pass?)) 'regression]
           [(and (not (memq (row-status b) '(pass skip))) pass?) 'fixed]
           [(and (not pass?) (not (and (eq? (row-status b) (row-status r)) (equal? (row-errors b) (row-errors r)))))
            'failure-changed]
           [(not pass?) 'same-failure]
           [(not (equal? (row-tests b) (row-tests r))) 'count-changed]
           [else 'same]))
       (note! (if (and (memq bad '(new-failure regression failure-changed)) (hash-ref known-unstable key #f))
                  'unstable
                  bad)
              r b))
     ;; baseline rows that this run covers and has no row for: a test file that was
     ;; removed or renamed, a suite that was skipped or that ended before its rows
     (define seen (for/hash ([r (in-list rows)]) (values (cons (car r) (cadr r)) #t)))
     (for ([(key b) (in-hash base)]
           #:unless (hash-ref seen key #f)
           #:when (covered? (car key) (cdr key)))
       (note! (if (hash-ref known-unstable key #f) 'unstable 'missing) #f b))
     (define order '(regression new-failure failure-changed missing unstable fixed new count-changed same-failure same))
     (define (n class) (length (hash-ref classes class '())))
     (define report (build-path out-dir "report.md"))
     (define (show o)
       (fprintf o "# gate on ~a, baseline ~a\n\n" platform (relative baseline-file))
       (for ([c (in-list order)]) (fprintf o "- ~a: ~a\n" c (n c)))
       (for ([c (in-list '(regression new-failure failure-changed missing unstable fixed new count-changed))]
             #:when (positive? (n c)))
         (fprintf o "\n## ~a\n\n" c)
         (for ([e (in-list (sort (hash-ref classes c) string<?
                                 #:key (lambda (e) (let ([r (or (car e) (cadr e))]) (format "~a ~a" (car r) (cadr r))))))])
           (define r (car e)) (define b (cadr e))
           (define id (or r b))
           (fprintf o "- ~a ~a: ~a~a~a\n" (car id) (cadr id)
                    (if b (format "~a/~a/err ~a -> " (row-status b) (row-tests b) (row-errors b)) "")
                    (if r (format "~a/~a/err ~a" (row-status r) (row-tests r) (row-errors r)) "no row")
                    (let ([why (hash-ref known-unstable (cons (car id) (cadr id)) #f)])
                      (if (and why (eq? c 'unstable)) (format "  (~a)" why) "")))))
       (newline o))
     (call-with-output-file report #:exists 'truncate show)
     (show (current-output-port))
     (printf "report: ~a\nlogs: ~a\n" report (build-path out-dir "logs"))
     (if (zero? (+ (n 'regression) (n 'new-failure) (n 'failure-changed) (n 'missing))) 0 1)))

(define results-file (build-path out-dir "results.rktd"))

(define (finish rows)
  ;; every followed process has ended or been stopped
  (when (file-exists? registry-file*) (delete-file registry-file*))
  (write-results rows results-file)
  (printf "results: ~a (~a rows)\n" results-file (length rows))
  (cond
    [(hash-ref options "--update-baseline" #f)
     (unless (equal? command "full")
       (eprintf "--update-baseline goes with `full`\n") (exit 2))
     (make-directory* (path-only baseline-file))
     ;; without the running times: they change with every run, and the diff of a
     ;; baseline update should show the rows whose result changed
     (write-results (for/list ([r (in-list rows)]) (list (car r) (cadr r) (caddr r) (cadddr r) (list-ref r 4)))
                    baseline-file)
     (printf "baseline written: ~a\n" baseline-file)
     (exit 0)]
    [(hash-ref options "--no-compare" #f) (exit 0)]
    [else (exit (compare rows))]))

(case command
  [("full")
   (finish (append* (map run-suite '("derived" "core-cs" "core-bc" "rt" "crypto" "rktasm" "clib" "kernels" "kernels-x86"))))]
  [("quick") (finish (run-quick))]
  [("run")
   (when (null? positional) (usage))
   (set! covered? (lambda (suite name) (and (member suite positional) #t)))
   (finish (append* (map run-suite positional)))]
  [("compare")
   (unless (= 1 (length positional)) (usage))
   (let ([rows (file->list (car positional))])
     ;; a results file does not say which suites were run: take those that have a row
     (set! covered? (lambda (suite name) (and (assoc suite rows) #t)))
     (exit (compare rows)))]
  [else (usage)])
