#lang racket/base

;; grammar/component/store.rkt 的接口 (docs/design-structure.md §5); 实现在组件里

;; ------------------------------------------------------------
;; 接口 (docs/design-structure.md §5): grammar/component/store.rkt 的实现由 driver/wiring.rkt 装上
;; ------------------------------------------------------------
(provide (struct-out grammar-store-impl)
         current-grammar-store-impl
         current-grammar)
(struct grammar-store-impl (current-grammar))
(define current-grammar-store-impl (make-parameter #f))
(define (grammar-store-impl-of who)
  (or (current-grammar-store-impl)
      (error who "no implementation installed for ~a (require driver/wiring.rkt)"
             "grammar/component/store.rkt")))
(define (current-grammar)
  ((grammar-store-impl-current-grammar (grammar-store-impl-of 'current-grammar))))
