#lang info

;; In-tree copy of the `planet-lib` package, taken from an installed
;; copy of the package (compiled files left out). The installed copy's
;; `package-original-source` field, which this file no longer defines,
;; was
;;   git://github.com/racket/planet/?path=planet-lib#350f5da48d98303fe6ee510892c958ed46766154
;; (path planet-lib, commit 350f5da48d98303fe6ee510892c958ed46766154).
;;
;; Local changes relative to that source: none found. Checked on
;; 2026-11-30 by comparing every file other than this one (`diff -r`,
;; compiled files left out) with a copy of the package that `raco pkg
;; install` had taken from the package catalog at the same commit, in
;; an installation outside this tree; no file differs. The comparison
;; was not made against a fresh checkout of the repository.

(define collection 'multi)

(define deps '("srfi-lite-lib" ("base" #:version "6.2.900.6")))

(define pkg-desc "implementation (no documentation) part of \"planet\"")

(define pkg-authors '(mflatt robby))

(define license '(Apache-2.0 OR MIT))
