#lang info

;; In-tree copy of the `scribble-text-lib` package: directory scribble-text-lib of
;; https://github.com/racket/scribble, tag v9.4,
;; commit bc507badae69310d5a7ee8dea9ae3600c4bb19aa.
;;
;; Local changes relative to that source: this comment only.

(define collection 'multi)

(define deps '(["base" #:version "8.2.0.7"]
               "at-exp-lib"))

(define pkg-desc "Language for text with embedded Racket code")

(define pkg-authors '(mflatt eli))

(define version "1.1")

(define license
  '(Apache-2.0 OR MIT))
