#lang info

;; In-tree copy of the `scribble-html-lib` package, taken from an
;; installed copy of the package (compiled files left out). The
;; installed copy's `package-original-source` field, which this file
;; no longer defines, was
;;   git://github.com/racket/scribble/?path=scribble-html-lib#7088fe2703323ac2abaf8540807c27a070bf4dec
;; (path scribble-html-lib, commit
;; 7088fe2703323ac2abaf8540807c27a070bf4dec).
;;
;; Local changes relative to that source: not checked. No copy of that
;; commit was at hand to compare with.

(define collection 'multi)

(define deps '("scheme-lib" "base" "at-exp-lib" "scribble-text-lib"))

(define pkg-desc "Language for HTML with embedded Racket code")

(define pkg-authors '(mflatt eli))

(define license '(Apache-2.0 OR MIT))
