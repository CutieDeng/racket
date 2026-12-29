#lang info

;; In-tree copy of the `errortrace-lib` package: directory errortrace-lib of
;; https://github.com/racket/errortrace, tag v9.4,
;; commit 7664bf26e690cbc167ee85e97556a3347c1b62b8.
;;
;; Local changes relative to that source: this comment only.

(define collection 'multi)
(define deps '(["base" #:version "6.6.0.3"] "source-syntax"))

(define pkg-desc "implementation (no documentation) part of \"errortrace\"")

(define pkg-authors '(mflatt robby florence))

(define version "1.6")

(define license
  '(Apache-2.0 OR MIT))
