#lang racket/base
;; The BC compiled-code encoding of a pvector literal (CPT_PVECTOR in
;; "schcpt.h", scheme_pvector_to_compact_items in "pvector.c"): a flat
;; sequence of items whose grammar is positional, so that the reader
;; knows whether an item is a structure code (a fixnum) or an element.
;; The shape of the finger tree is kept:
;;
;;   pvector := 0                              empty
;;            | 1 elem                         single
;;            | 2 plen slen elem*plen middle elem*slen
;;   middle  := 0                              none
;;            | 1 node                         single node
;;            | 2 plen slen node*plen middle node*slen
;;   node    := arity child*arity              arity is 2 or 3
;;
;; A node's children are elements under a top-level Deep's middle and
;; nodes one level down under a deeper middle, so levels follow from
;; position. The shape is taken apart and rebuilt through the
;; `#%pvector-structure` primitive table, the one `racket/fasl` uses.
(require (only-in '#%linklet primitive-table)
         (only-in '#%kernel
                  core-pvector? core-pvector-empty core-make-single-pvector
                  core-pvector-length core-pvector-ref core-list->pvector))

(provide pvector-compact-items
         compact-items->pvector)

(define pvector-structure (primitive-table '#%pvector-structure))
(define (structure-ref key)
  (or (and pvector-structure (hash-ref pvector-structure key #f))
      (error 'zo "pvector structure primitive ~a is not available" key)))
(define (pvector-deep-middle v) ((structure-ref 'pvector-deep-middle) v))
(define (pvector-deep-edge-length v prefix?) ((structure-ref 'pvector-deep-edge-length) v prefix?))
(define (pvector-deep-edge-ref v prefix? i) ((structure-ref 'pvector-deep-edge-ref) v prefix? i))
(define (pvector-node? v) (and pvector-structure ((structure-ref 'pvector-node?) v)))
(define (pvector-node-kind v) ((structure-ref 'pvector-node-kind) v))
(define (pvector-node-children v) (call-with-values (lambda () ((structure-ref 'pvector-node-children) v)) list))
(define (make-pvector-deep prefix middle suffix) ((structure-ref 'make-pvector-deep) prefix middle suffix))
(define (make-pvector-leaf-node . elems) (apply (structure-ref 'make-pvector-leaf-node) elems))
(define (make-pvector-link-node . nodes) (apply (structure-ref 'make-pvector-link-node) nodes))

;; pvector -> list of items
(define (pvector-compact-items pv)
  (define out '())
  (define (push! v) (set! out (cons v out)))
  (define (node! n)
    (define children (pvector-node-children n))
    (push! (length children))
    (if (>= (pvector-node-kind n) 4)
        (for-each push! children)
        (for-each node! children)))
  (define (digit! ft prefix?)
    (for ([i (in-range (pvector-deep-edge-length ft prefix?))])
      (define item (pvector-deep-edge-ref ft prefix? i))
      (if (pvector-node? item) (node! item) (push! item))))
  (define (tree! ft)
    (cond
      [(not ft) (push! 0)]
      [(pvector-node? ft) (push! 1) (node! ft)]
      [else
       (push! 2)
       (push! (pvector-deep-edge-length ft #t))
       (push! (pvector-deep-edge-length ft #f))
       (digit! ft #t)
       (tree! (pvector-deep-middle ft))
       (digit! ft #f)]))
  (define len (core-pvector-length pv))
  (cond
    [(= len 0) (push! 0)]
    [(= len 1) (push! 1) (push! (core-pvector-ref pv 0))]
    [else (tree! pv)])
  (reverse out))

;; vector of items -> pvector; a malformed sequence is an error
(define (compact-items->pvector items)
  (define pos 0)
  (define (fail) (error 'zo-parse "ill-formed pvector in compiled code"))
  (define (next!)
    (unless (< pos (vector-length items)) (fail))
    (begin0 (vector-ref items pos) (set! pos (add1 pos))))
  (define (next-code! lo hi)
    (define v (next!))
    (unless (and (exact-integer? v) (<= lo v hi)) (fail))
    v)
  ;; an item at `level`: an element at 0, otherwise a node whose
  ;; children are items at level - 1
  (define (read-item level)
    (cond
      [(zero? level) (next!)]
      [else
       (define arity (next-code! 2 3))
       (define children (for/list ([i (in-range arity)]) (read-item (sub1 level))))
       (if (= level 1)
           (apply make-pvector-leaf-node children)
           (apply make-pvector-link-node children))]))
  (define (read-tree level top?)
    (case (next-code! 0 2)
      [(0) (if top? (core-pvector-empty) #f)]
      [(1) (let ([item (read-item level)])
             (if top? (core-make-single-pvector item) item))]
      [else
       (define plen (next-code! 1 4))
       (define slen (next-code! 1 4))
       (define prefix (for/vector #:length plen ([i (in-range plen)]) (read-item level)))
       (define middle (read-tree (add1 level) #f))
       (define suffix (for/vector #:length slen ([i (in-range slen)]) (read-item level)))
       (make-pvector-deep prefix middle suffix)]))
  (define pv (read-tree 0 #t))
  (unless (= pos (vector-length items)) (fail))
  pv)
