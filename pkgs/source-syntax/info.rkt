#lang info

;; In-tree copy of the `source-syntax` package: directory source-syntax of
;; https://github.com/racket/typed-racket, tag v9.4,
;; commit 4399ad44c0e07b543edfca4dce15a94178e8ff66.
;;
;; Local changes relative to that source: this comment only.

(define collection "syntax")

(define deps '("base"))

(define pkg-desc "find mappings from expanded to source syntax")

(define pkg-authors '(samth stamourv eli))

(define version "1.1")

(define license
  '(Apache-2.0 OR MIT))
