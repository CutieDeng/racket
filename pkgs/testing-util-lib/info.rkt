#lang info

;; In-tree copy of the `testing-util-lib` package, taken from an
;; installed copy of the package (compiled files left out). The
;; installed copy's `package-original-source` field, which this file
;; no longer defines, was
;;   git://github.com/racket/rackunit/?path=testing-util-lib#71937593a0eacd9e6b20dbecaceb91fb13ebac42
;; (path testing-util-lib, commit
;; 71937593a0eacd9e6b20dbecaceb91fb13ebac42).
;;
;; Local changes relative to that source: none found. Checked on
;; 2026-11-30 by comparing every file other than this one (`diff -r`,
;; compiled files left out) with a copy of the package that `raco pkg
;; install` had taken from the package catalog at the same commit, in
;; an installation outside this tree; no file differs. The comparison
;; was not made against a fresh checkout of the repository.

(define collection 'multi)

(define deps '("base" ("compiler-lib" #:version "1.14")))

(define pkg-desc "Utilities for interoperating between testing frameworks")

(define version "1.2")

(define pkg-authors '(florence))

(define license '(Apache-2.0 OR MIT))
