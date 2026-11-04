#lang racket/base

;; ============================================================
;; grammar/component/store.rkt - 汇编语法数据的装载 (组件)
;; ============================================================
;;
;; 读 syntax/data/generated/assembly-grammar.rktd (driver/gen-assembly-grammar.rkt
;; 生成), 首次使用时装载并建索引 (grammar/util/grammar.rkt), 之后复用。

(require racket/runtime-path
         "../util/grammar.rkt")

(provide current-grammar)

(define-runtime-path grammar-path "../../syntax/data/generated/assembly-grammar.rktd")

(define loaded #f)

(define (current-grammar)
  (unless loaded (set! loaded (build-grammar (call-with-input-file grammar-path read))))
  loaded)

;; 接口的实现 (docs/design-structure.md §5; driver/wiring.rkt 装上)
(require (only-in "../util/store.rkt" grammar-store-impl))
(provide grammar-store-implementation)
(define grammar-store-implementation
  (grammar-store-impl current-grammar))
