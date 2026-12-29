#lang info

;; In-tree copy of the `scheme-lib` package, taken from an installed
;; copy of the package (compiled files left out). The installed copy's
;; `package-original-source` field, which this file no longer defines,
;; was
;;   git://github.com/racket/scheme-lib#408f9398ec237b791ca103bb9e1400df1cef18f5
;; (commit 408f9398ec237b791ca103bb9e1400df1cef18f5).
;;
;; Local changes relative to that source: none found. Checked on
;; 2026-11-30 by comparing every file other than this one (`diff -r`,
;; compiled files left out) with a copy of the package that `raco pkg
;; install` had taken from the package catalog at the same commit, in
;; an installation outside this tree; no file differs. The comparison
;; was not made against a fresh checkout of the repository.

(define collection 'multi)

(define deps '("base"))

(define pkg-desc "Legacy (Scheme) libraries")

(define pkg-authors '(mflatt))

(define license '(Apache-2.0 OR MIT))
