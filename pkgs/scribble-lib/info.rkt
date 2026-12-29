#lang info

;; In-tree copy of the `scribble-lib` package: directory scribble-lib of
;; https://github.com/racket/scribble, tag v9.4,
;; commit bc507badae69310d5a7ee8dea9ae3600c4bb19aa.
;;
;; Local changes relative to that source: this comment only.

(define collection 'multi)

(define deps '("scheme-lib"
               "base"
               "compatibility-lib"
               "scribble-text-lib"
               "scribble-html-lib"
               "planet-lib" ; used dynamically
               "net-lib"
               "at-exp-lib"
               "draw-lib"
               "syntax-color-lib"
               "sandbox-lib"))
(define build-deps '("rackunit-lib")) ; for embedded module+ test

(define implies '("scribble-html-lib"))

(define pkg-desc "implementation (no documentation) part of \"scribble\"")

(define pkg-authors '(mflatt eli))

(define version "1.69")

(define license
  '((Apache-2.0 OR MIT)
    AND
    (CC-BY-3.0 ;; sigplanconf.cls
     AND
     (LPPL-1.3c+ ;; acmart.cls
      AND
      LPPL-1.0+)))) ;; pltstabular
