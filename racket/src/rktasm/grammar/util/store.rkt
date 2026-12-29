#lang racket/base

;; ------------------------------------------------------------
;; 接口 (docs/system-design.md §2): grammar/component/store.rkt 实现, driver/wiring.rkt 装进系统
;; ------------------------------------------------------------
(require "../../system/util/interface.rkt")
(provide (struct-out grammar-store-impl)
         current-grammar)
(define-interface grammar-store
  (current-grammar))
