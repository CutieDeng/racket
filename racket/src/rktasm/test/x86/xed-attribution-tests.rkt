#lang racket/base
;; The parsing and formatting behind the attribution header of a generated table
;; (x86/util/xed-attribution.rkt):
;;   racket test/x86/xed-attribution-tests.rkt
;; Needs no XED checkout: every input here is text handed to the functions directly. The file
;; reads that produce that text live in driver/x86-xed-checkout.rkt; the last block below runs
;; a generator as a subprocess, which is how the usage/exit path is reached.
(require rackunit racket/list racket/file racket/string racket/system racket/port racket/runtime-path
         "../../x86/util/xed-attribution.rkt")

(define failures 0)
(current-check-handler (let ([h (current-check-handler)]) (lambda (e) (set! failures (add1 failures)) (h e))))

;; ---- the copyright years come out of the datafiles (Apache-2.0 section 4(c): every notice of
;; the source has to travel with the converted form, and one release carries several years)
;; consecutive years as a range, a lone year on its own
(check-equal? (xed-copyright-years-from-texts
               '("#Copyright (c) 2016 Intel Corporation\nAAA\n"
                 "#Copyright (c) 2019 Intel Corporation\n"
                 "#Copyright (c) 2020 Intel Corporation\n"
                 "#Copyright (c) 2021 Intel Corporation\n"))
              "2016, 2019-2021")
;; a span written as one line
(check-equal? (xed-copyright-years-from-texts '("Copyright (c) 2016-2018, 2020 Intel Corporation\n"))
              "2016-2018, 2020")
;; several notices in one file, and the union over files, come to the same thing
(check-equal? (xed-copyright-years-from-texts '("Copyright (c) 2016 Intel Corporation\nCopyright (c) 2017 Intel Corporation\n"))
              (xed-copyright-years-from-texts '("Copyright (c) 2016 Intel Corporation\n"
                                                "Copyright (c) 2017 Intel Corporation\n")))
(check-false (xed-copyright-years-from-texts '("nothing here\n")))
(check-false (xed-copyright-years-from-texts '()))

;; ---- the release name; a checkout without a VERSION file hands over #f
(check-equal? (xed-version-from-text "v2026.08.23\n") "v2026.08.23")
(check-equal? (xed-version-from-text "  v2026.08.23  ") "v2026.08.23")
(check-equal? (xed-version-from-text #f) "unknown")

;; ---- what .git/HEAD points at. None of this was reachable before: the checkouts the old test
;; fabricated had no .git directory, so only the "no HEAD at all" path was ever taken.
(check-false (xed-head-target #f))                                   ; no HEAD file: "unknown"
(check-equal? (xed-head-target "ref: refs/heads/main\n") '(ref . "refs/heads/main"))
(check-equal? (xed-head-target "ref:   refs/heads/main\n") '(ref . "refs/heads/main"))
(check-equal? (xed-head-target "0bcb6237345c5066726dcc08b3d87928df3b5b26\n")
              '(commit . "0bcb6237345c5066726dcc08b3d87928df3b5b26"))
(check-equal? (xed-head-target "") '(commit . ""))                   ; empty HEAD is not a ref

;; ---- the packed-refs scan: the ref has to match to the end of the line, so a longer ref whose
;; name starts the same does not answer for it, and a ref name is a literal, not a pattern
(define PACKED '("# pack-refs with: peeled fully-peeled sorted "
                 "1122334455667788990011223344556677889900 refs/heads/mainline"
                 "0bcb6237345c5066726dcc08b3d87928df3b5b26 refs/heads/main"
                 "aabbccddeeff00112233445566778899aabbccdd refs/tags/v1"))
(check-equal? (xed-packed-ref PACKED "refs/heads/main") "0bcb6237345c5066726dcc08b3d87928df3b5b26")
(check-equal? (xed-packed-ref PACKED "refs/heads/mainline") "1122334455667788990011223344556677889900")
(check-false (xed-packed-ref PACKED "refs/heads/other"))
(check-false (xed-packed-ref '() "refs/heads/main"))
(check-equal? (xed-packed-ref '("0bcb6237345c5066726dcc08b3d87928df3b5b26 refs/heads/a.b+c") "refs/heads/a.b+c")
              "0bcb6237345c5066726dcc08b3d87928df3b5b26")
(check-false (xed-packed-ref '("0bcb6237345c5066726dcc08b3d87928df3b5b26 refs/heads/axbyc") "refs/heads/a.b+c"))

;; ---- the identity in the header: the checkout's own when it has one, the caller's when given.
;; A checkout without VERSION and without .git (a release tarball, a git worktree, any export
;; that dropped .git) can say nothing about itself; the generators must still be able to write
;; the release the data belongs to, or two verified checkouts of the same data would produce
;; tables that differ byte for byte (x86/data/prepare-xed.sh passes it after the sha256 check).
(let ([own (xed-attribution-block "driver/g.rkt" "unknown" "unknown" "2026")]
      [given (xed-attribution-block "driver/g.rkt" "v2026.08.23" "0bcb6237" "2026")])
  (check-regexp-match #rx"Intel XED unknown$" (car own))
  (check-regexp-match #rx"^;; [(]commit unknown[)]" (cadr own))
  (check-regexp-match #rx"Intel XED v2026[.]08[.]23$" (car given))
  (check-regexp-match #rx"^;; [(]commit 0bcb6237[)]" (cadr given))
  ;; the rest of the header does not depend on the identity
  (check-equal? (cddr own) (cddr given))
  (check-regexp-match #rx"Copyright [(]c[)] 2026 Intel Corporation" (list-ref given 5)))
;; with no notice in the data the line still names Intel, with no years before it
(check-regexp-match #rx"^;;   Copyright [(]c[)] Intel Corporation$"
                    (list-ref (xed-attribution-block "driver/g.rkt" "v1" "c1" #f) 5))
(check-equal? (length (xed-attribution-block "driver/g.rkt" "v1" "c1" "2026")) 10)
;; every line is a comment, so the header cannot change how the table reads
(for ([l (xed-attribution-block "driver/g.rkt" "v1" "c1" "2026")])
  (check-regexp-match #rx"^;;" l))

;; ---- the committed tables carry exactly what this formatter writes. The tables are generated
;; on a machine with an XED checkout and committed (x86/data/README.md); nothing else in the
;; tree checks offline that the header they carry is still the one the code produces, so a
;; change to the format here would otherwise only show up as a DIFFERS from
;; `prepare-xed.sh check`, which needs network, git and a clone.
(define-runtime-path rktasm-root "../..")
(for ([t '("xed-x86.rktd" "xed-decode.rktd")])
  (define p (build-path rktasm-root "x86" "data" t))
  (when (file-exists? p)
    (define head (take (file->lines p) 10))
    (define m0 (regexp-match #px"^;; Generated by rktasm (\\S+) from the datafiles of Intel XED (.*)$" (car head)))
    (define m1 (regexp-match #px"^;; \\(commit (\\S+)\\)" (cadr head)))
    (define m5 (regexp-match #px"^;;   Copyright \\(c\\) (.*)Intel Corporation$" (list-ref head 5)))
    (check-true (and m0 m1 m5 #t) (format "~a: header does not have the shape this formatter writes" t))
    (when (and m0 m1 m5)
      (define years (let ([s (cadr m5)]) (and (positive? (string-length s)) (string-trim s))))
      (check-equal? (xed-attribution-block (cadr m0) (caddr m0) (cadr m1) years) head
                    (format "~a: committed header differs from what the formatter writes" t)))))

;; ---- the command line both generators take
(let-values ([(pos version commit) (parse-xed-gen-args (vector "xed" "out.rktd") 1 2)])
  (check-equal? pos '("xed" "out.rktd"))
  (check-false version)
  (check-false commit))
(let-values ([(pos version commit) (parse-xed-gen-args (vector "--version" "vX" "--commit" "cY" "xed") 1 2)])
  (check-equal? pos '("xed"))
  (check-equal? version "vX")
  (check-equal? commit "cY"))
(let-values ([(pos version commit) (parse-xed-gen-args (vector "xed" "o" "--commit" "cY") 1 2)])  ; flags may follow
  (check-equal? pos '("xed" "o"))
  (check-equal? commit "cY"))
;; refused: a flag without its value, an unknown flag, too few and too many positionals. The
;; caller turns #f into the usage line and exit 2; in process we can see which inputs it refuses.
(for ([argv (list (vector "--version")
                  (vector "xed" "--commit")
                  (vector "--nonsense" "x" "y")
                  (vector)
                  (vector "a" "b" "c"))])
  (let-values ([(pos version commit) (parse-xed-gen-args argv 1 2)])
    (check-false pos (format "~s should be refused" argv))
    (check-false version)
    (check-false commit)))

;; ---- and the caller does print the usage line and exit non-zero (run for real: it exits)
(define (run-convert . args)
  (define err (open-output-string))
  (define ok (parameterize ([current-error-port err] [current-output-port (open-output-nowhere)])
               (apply system* (let ([p (find-system-path 'exec-file)]) (if (absolute-path? p) p (find-executable-path p)))
                      (path->string (build-path rktasm-root "driver" "x86-xed-convert.rkt")) args)))
  (cons ok (get-output-string err)))
(for ([args '(("--version") ("--nonsense" "x" "y") ("only-one"))])
  (define r (apply run-convert args))
  (check-false (car r) (format "~a" args))
  (check-regexp-match #rx"^usage: racket driver/x86-xed-convert[.]rkt" (cdr r)))

(printf "xed-attribution-tests: ~a\n" (if (zero? failures) "passed" (format "~a failed" failures)))
(when (> failures 0) (exit 1))
