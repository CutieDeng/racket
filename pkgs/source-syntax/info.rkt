#lang info

;; In-tree copy of the `source-syntax` package, taken from an
;; installed copy of the package (compiled files left out). The
;; installed copy's `package-original-source` field, which this file
;; no longer defines, was
;;   git://github.com/racket/typed-racket/?path=source-syntax#d0d205925aade143bedeedd4aa77b1b98502963f
;; (path source-syntax, commit
;; d0d205925aade143bedeedd4aa77b1b98502963f).
;;
;; Local changes relative to that source: not checked. No copy of that
;; commit was at hand to compare with.

(define collection "syntax")

(define deps '("base"))

(define pkg-desc "find mappings from expanded to source syntax")

(define pkg-authors '(samth stamourv eli))

(define version "1.1")

(define license '(Apache-2.0 OR MIT))
