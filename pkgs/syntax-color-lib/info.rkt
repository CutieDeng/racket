#lang info

;; In-tree copy of the `syntax-color-lib` package: directory syntax-color-lib of
;; https://github.com/racket/syntax-color, tag v9.4,
;; commit 1172893ab42440cad4c52865ddf4ff9898a1b146.
;;
;; Local changes relative to that source: this comment only.

(define collection 'multi)

(define deps '("base"
               "parser-tools-lib"
               "option-contract-lib"))

(define build-deps '("rackunit-lib"))

(define pkg-desc "implementation (no documentation) part of \"syntax-color\"")

(define pkg-authors '(mflatt))

(define version "1.7")

(define license
  '(Apache-2.0 OR MIT))
