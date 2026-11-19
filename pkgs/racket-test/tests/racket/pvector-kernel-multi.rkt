#lang racket/base
;; The core pvector operations that return several values must be known
;; to the compiler as such: called directly from '#%kernel through
;; `call-with-values` or as the first form of `begin0`, they deliver all
;; of their values. The primitives are imported statically, so that
;; the optimizer and the JIT see them.

(require (only-in '#%kernel
                  core-pvector? core-list->pvector core-pvector->list
                  core-pvector-pop-left core-pvector-pop-right
                  core-pvector-split-at core-pvector-split-at-right
                  core-pvector-split core-pvector-delete)
         rackunit)

(define p (core-list->pvector '(1 2 3 4)))

(define (as-lists vs)
  (map (lambda (v) (if (core-pvector? v) (core-pvector->list v) v)) vs))

(define (cwv-pop-left) (call-with-values (lambda () (core-pvector-pop-left p)) list))
(define (cwv-pop-right) (call-with-values (lambda () (core-pvector-pop-right p)) list))
(define (cwv-split-at) (call-with-values (lambda () (core-pvector-split-at p 1)) list))
(define (cwv-split-at-right) (call-with-values (lambda () (core-pvector-split-at-right p 1)) list))
(define (cwv-split) (call-with-values (lambda () (core-pvector-split p 1)) list))
(define (cwv-delete) (call-with-values (lambda () (core-pvector-delete p 1)) list))

(define (b0-pop-left) (call-with-values (lambda () (begin0 (core-pvector-pop-left p) (void))) list))
(define (b0-split) (call-with-values (lambda () (begin0 (core-pvector-split p 1) (void))) list))
(define (b0-delete) (call-with-values (lambda () (begin0 (core-pvector-delete p 1) (void))) list))

(module+ test
  (check-equal? (as-lists (cwv-pop-left)) '(1 (2 3 4)))
  (check-equal? (as-lists (cwv-pop-right)) '(4 (1 2 3)))
  (check-equal? (as-lists (cwv-split-at)) '((1) (2 3 4)))
  (check-equal? (as-lists (cwv-split-at-right)) '((4) (1 2 3)))
  (check-equal? (as-lists (cwv-split)) '((1) 2 (3 4)))
  (check-equal? (as-lists (cwv-delete)) '((1 3 4) 2))
  (check-equal? (as-lists (b0-pop-left)) '(1 (2 3 4)))
  (check-equal? (as-lists (b0-split)) '((1) 2 (3 4)))
  (check-equal? (as-lists (b0-delete)) '((1 3 4) 2)))
