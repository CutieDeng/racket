#lang info

;; In-tree copy of the `scribble-html-lib` package: directory scribble-html-lib of
;; https://github.com/racket/scribble, tag v9.4,
;; commit bc507badae69310d5a7ee8dea9ae3600c4bb19aa.
;;
;; Local changes relative to that source: this comment only.

(define collection 'multi)

(define deps '("scheme-lib"
               "base" "at-exp-lib"
               "scribble-text-lib"))

(define pkg-desc "Language for HTML with embedded Racket code")

(define pkg-authors '(mflatt eli))

(define license
  '(Apache-2.0 OR MIT))
