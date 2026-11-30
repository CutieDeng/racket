#lang info

;; In-tree copy of the `readline-lib` package, taken from an installed
;; copy of the package (compiled files left out). The installed copy's
;; `package-original-source` field, which this file no longer defines,
;; was
;;   git://github.com/racket/readline/?path=readline-lib#df55a811d57d6677959fde479106bc43b99d6bdd
;; (path readline-lib, commit
;; df55a811d57d6677959fde479106bc43b99d6bdd).
;;
;; Local changes relative to that source, found on 2026-11-30 by
;; comparing every file other than this one (`diff -r`, compiled files
;; left out) with a copy of the package that `raco pkg install` had
;; taken from the package catalog at the same commit, in an
;; installation outside this tree. One file differs; the change was
;; already in the copy that was imported:
;;  * readline/pread.rkt: `save-history` no longer raises. It runs
;;    from the exit handler and from the end-of-file and close paths
;;    of the input port, where an exception aborts the exit. When
;;    the preferences lock file is busy, it retries with a growing
;;    delay (about 0.3 s in total) and then gives up with one
;;    warning on the error port and on the `readline` logger; any
;;    other failure of the write is reported the same way. Upstream
;;    calls `put-preferences` once and lets its errors propagate.
;;    A resynchronization with upstream has to carry this change.

(define collection 'multi)

(define deps '(("base" #:version "8.0.0.4")))

(define pkg-desc "implementation (no documentation) part of \"readline\"")

(define pkg-authors '(mflatt))

(define version "1.1")

(define license '(Apache-2.0 OR MIT))
