#lang racket/base
;; The BC compiled-code encoding of an intmap literal (CPT_OTHER_INTMAP in
;; "schcpt.h", the intmap case of `print` in "print.c" and of `read_compact`
;; in "read.c"):
;;
;;   CPT_OTHER_FORM, CPT_OTHER_INTMAP, count, key, value, key, value, ...
;;
;; with `count` entries and the keys exact integers in strictly increasing
;; order. An empty intmap is a count of 0 and nothing after it.

(require (only-in '#%kernel
                  core-intmap? core-intmap-empty
                  core-intmap-range->list core-sorted-vector->intmap))

(provide CPT_OTHER_INTMAP
         core-intmap?
         intmap-compact-entries
         compact-entries->intmap)

(define CPT_OTHER_INTMAP 1000)

;; intmap -> list of (key . value), keys increasing
(define (intmap-compact-entries im)
  (core-intmap-range->list im #f #f #t #t))

;; vector of (key . value) -> intmap; keys that are not exact integers in
;; strictly increasing order are an error, as in the BC reader
(define (compact-entries->intmap entries)
  (define (fail) (error 'zo-parse "ill-formed intmap in compiled code"))
  (for/fold ([prev #f]) ([e (in-vector entries)])
    (define k (car e))
    (unless (and (exact-integer? k) (or (not prev) (< prev k)))
      (fail))
    k)
  (if (zero? (vector-length entries))
      (core-intmap-empty)
      (core-sorted-vector->intmap entries)))
