#lang info

;; In-tree copy of the `scribble-lib` package, taken from an installed
;; copy of the package (compiled files left out). The installed copy's
;; `package-original-source` field, which this file no longer defines,
;; was
;;   git://github.com/racket/scribble/?path=scribble-lib#7088fe2703323ac2abaf8540807c27a070bf4dec
;; (path scribble-lib, commit
;; 7088fe2703323ac2abaf8540807c27a070bf4dec).
;;
;; Local changes relative to that source: not checked. No copy of that
;; commit was at hand to compare with.

(define collection 'multi)

(define deps
  '("scheme-lib"
    "base"
    "compatibility-lib"
    "scribble-text-lib"
    "scribble-html-lib"
    "planet-lib"
    "net-lib"
    "at-exp-lib"
    "draw-lib"
    "syntax-color-lib"
    "sandbox-lib"))

(define build-deps '("rackunit-lib"))

(define implies '("scribble-html-lib"))

(define pkg-desc "implementation (no documentation) part of \"scribble\"")

(define pkg-authors '(mflatt eli))

(define version "1.65")

(define license
  '((Apache-2.0 OR MIT)
    AND
    (CC-BY-3.0 AND (LPPL-1.3c+ AND LPPL-1.0+))))
