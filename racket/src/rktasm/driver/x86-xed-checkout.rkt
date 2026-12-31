#lang racket/base
;; Identity of an Intel XED checkout: the file reads behind the attribution header that the two
;; generators (driver/x86-xed-convert.rkt, driver/x86-xed-decode-gen.rkt) write at the top of
;; every generated .rktd. Not an entry point of its own.
;;
;; This module is only the reading and the diagnosis; the parsing and the formatting are in
;; x86/util/xed-attribution.rkt, which is pure and has its own unit test. The header comment
;; there says why the header exists (Apache-2.0 section 4(c) on the committed tables) and what
;; each format looks like.
;;
;; Where the identity in the header comes from (this decides whether two checkouts of the same
;; data produce the same bytes):
;;   - by default from the checkout itself (VERSION, .git/HEAD), which is what a person running
;;     a generator by hand wants: a table generated from some other checkout says so instead of
;;     claiming the pinned release;
;;   - from the `--version`/`--commit` flags when the caller gives them. x86/data/prepare-xed.sh
;;     passes the pin's tag and commit once the sha256 of the datafiles matched the pin: the
;;     datafiles are then exactly the pinned release, whatever that particular checkout says
;;     about itself. VERSION is not covered by the digest and .git/HEAD does not exist in a
;;     release tarball or in a git worktree, so without the flags two verified checkouts of the
;;     same data would write tables that differ byte for byte and `prepare-xed.sh check` would
;;     report DIFFERS for a table whose body is identical.
;; The years are read from the datafiles either way: they are not covered by the flags, and a
;; release carries several of them.
(require racket/string racket/file
         "../x86/util/xed-attribution.rkt")
(provide xed-checkout-version xed-checkout-commit xed-copyright-years
         xed-attribution-lines write-xed-attribution
         xed-gen-command-line)

;; The release name of the checkout (its VERSION file, e.g. "v2026.08.23"); "unknown" without one.
(define (xed-checkout-version xed)
  (define p (build-path xed "VERSION"))
  (xed-version-from-text (and (file-exists? p) (file->string p))))

;; The commit of the checkout, resolved through .git/HEAD; "unknown" when the checkout is not a
;; git working tree (a release tarball, for instance) or the ref it names is packed away.
;; Which file each step reads stays here: the ref it resolves to is only known once HEAD is read,
;; and whether to fall back to packed-refs is a question about the filesystem, not about text.
(define (xed-checkout-commit xed)
  (define git (build-path xed ".git"))
  (define head-p (build-path git "HEAD"))
  (define target (xed-head-target (and (file-exists? head-p) (file->string head-p))))
  (cond
    [(not target) "unknown"]
    [(eq? (car target) 'commit) (cdr target)]
    [else
     (define ref (build-path git (cdr target)))
     (cond
       [(file-exists? ref) (string-trim (file->string ref))]
       [else
        (define packed (build-path git "packed-refs"))
        (or (and (file-exists? packed)
                 (xed-packed-ref (file->lines packed) (cdr target)))
            "unknown")])]))

;; The copyright years of the datafiles, as one string ("2016, 2019-2026"), or #f when no
;; copyright line was found. Every file of datafiles/ is read, subdirectories included.
(define (xed-copyright-years xed)
  (define dir (build-path xed "datafiles"))
  (xed-copyright-years-from-texts
   (if (directory-exists? dir)
       (for/list ([p (in-directory dir)] #:when (file-exists? p)) (file->string p))
       '())))

;; The comment block at the top of a generated table. `generator` is the path of the generator
;; as it is written in the tree. #:version and #:commit override the checkout's own identity
;; (see the note at the top of this file); the years always come from the datafiles.
(define (xed-attribution-lines xed generator #:version [version* #f] #:commit [commit* #f])
  (xed-attribution-block generator
                         (or version* (xed-checkout-version xed))
                         (or commit* (xed-checkout-commit xed))
                         (xed-copyright-years xed)))

(define (write-xed-attribution xed generator [out (current-output-port)]
                               #:version [version #f] #:commit [commit #f])
  (for ([l (xed-attribution-lines xed generator #:version version #:commit commit)])
    (displayln l out)))

;; The command line both generators take; prints `usage` and exits 2 on anything the parser in
;; x86/util/xed-attribution.rkt refuses.
(define (xed-gen-command-line argv usage min-pos max-pos)
  (define-values (ps version commit) (parse-xed-gen-args argv min-pos max-pos))
  (unless ps
    (eprintf "usage: ~a\n" usage)
    (exit 2))
  (values ps version commit))
