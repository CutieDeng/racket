#lang info

;; In-tree copy of the `errortrace-lib` package, taken from an
;; installed copy of the package (compiled files left out). The
;; installed copy's `package-original-source` field, which this file
;; no longer defines, was
;;   git://github.com/racket/errortrace/?path=errortrace-lib#39f554b457c806ed5d5e8c17c032f92a9f081ee4
;; (path errortrace-lib, commit
;; 39f554b457c806ed5d5e8c17c032f92a9f081ee4).
;;
;; Local changes relative to that source: not checked. No copy of that
;; commit was at hand to compare with.

(define collection 'multi)

(define deps '(("base" #:version "6.6.0.3") "source-syntax"))

(define pkg-desc "implementation (no documentation) part of \"errortrace\"")

(define pkg-authors '(mflatt robby florence))

(define version "1.6")

(define license '(Apache-2.0 OR MIT))
