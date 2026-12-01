#lang info

;; In-tree copy of the `syntax-color-lib` package, taken from an
;; installed copy of the package (compiled files left out). The
;; installed copy's `package-original-source` field, which this file
;; no longer defines, was
;;   git://github.com/racket/syntax-color/?path=syntax-color-lib#e1c5ac5115ed3e6c52430390e6bf9b39c8c7e3df
;; (path syntax-color-lib, commit
;; e1c5ac5115ed3e6c52430390e6bf9b39c8c7e3df).
;;
;; Local changes relative to that source: none found. Checked on
;; 2026-11-30 by comparing every file other than this one (`diff -r`,
;; compiled files left out) with a copy of the package that `raco pkg
;; install` had taken from the package catalog at the same commit, in
;; an installation outside this tree; no file differs. The comparison
;; was not made against a fresh checkout of the repository.

(define collection 'multi)

(define deps '("base" "parser-tools-lib" "option-contract-lib"))

(define build-deps '("rackunit-lib"))

(define pkg-desc "implementation (no documentation) part of \"syntax-color\"")

(define pkg-authors '(mflatt))

(define version "1.7")

(define license '(Apache-2.0 OR MIT))
