#lang info

;; In-tree copy of the `option-contract-lib` package, taken from an
;; installed copy of the package (compiled files left out). The
;; installed copy's `package-original-source` field, which this file
;; no longer defines, was
;;   git://github.com/racket/option-contract?path=option-contract-lib#50d72f706ef944689e21b65a6c94b3c819989c59
;; (path option-contract-lib, commit
;; 50d72f706ef944689e21b65a6c94b3c819989c59).
;;
;; Local changes relative to that source: none found. Checked on
;; 2026-11-30 by comparing every file other than this one (`diff -r`,
;; compiled files left out) with a copy of the package that `raco pkg
;; install` had taken from the package catalog at the same commit, in
;; an installation outside this tree; no file differs. The comparison
;; was not made against a fresh checkout of the repository.

(define collection 'multi)

(define version "1.0")

(define deps '(("base" #:version "6.2.900.17")))

(define pkg-authors '(chrdimo robby))

(define pkg-desc "Experimental libraries for option contracts")

(define license '(Apache-2.0 OR MIT))
