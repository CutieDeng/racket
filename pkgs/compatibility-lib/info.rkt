#lang info

;; In-tree copy of the `compatibility-lib` package, taken from an
;; installed copy of the package (compiled files left out). The
;; installed copy's `package-original-source` field, which this file
;; no longer defines, was
;;   git://github.com/racket/compatibility/?path=compatibility-lib#f8f24aa6eb3b8a29b4ac26efe5b88a2396931403
;; (path compatibility-lib, commit
;; f8f24aa6eb3b8a29b4ac26efe5b88a2396931403).
;;
;; Local changes relative to that source: none found. Checked on
;; 2026-11-30 by comparing every file other than this one (`diff -r`,
;; compiled files left out) with a copy of the package that `raco pkg
;; install` had taken from the package catalog at the same commit, in
;; an installation outside this tree; no file differs. The comparison
;; was not made against a fresh checkout of the repository.

(define collection 'multi)

(define deps
  '("scheme-lib"
    ("base" #:version "9.1.0.7")
    "net-lib"
    "sandbox-lib"))

(define pkg-desc "implementation (no documentation) part of \"compatibility\"")

(define pkg-authors '(eli mflatt robby samth))

(define version "1.1")

(define license '(Apache-2.0 OR MIT))
