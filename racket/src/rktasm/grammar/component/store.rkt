#lang racket/base

;; ============================================================
;; grammar/component/store.rkt - 汇编语法数据的装载 (组件)
;; ============================================================
;;
;; 读节配置给出的 assembly-grammar.rktd (driver/gen-assembly-grammar.rkt 生成),
;; 首次使用时装载并建索引 (grammar/util/grammar.rkt), 之后复用 (每个实例一份)。

(require "../util/grammar.rkt"
         "../util/store.rkt"
         "../../system/util/config.rkt")

(provide make-grammar-store-implementation)

;; 接口的实现 (docs/system-design.md §2.2; driver/wiring.rkt 组装)
(define (make-grammar-store-implementation cfg)
  (define grammar-path (grammar-store-config-grammar-file cfg))
  (define loaded #f)
  (define (current-grammar)
    (unless loaded (set! loaded (build-grammar (call-with-input-file grammar-path read))))
    loaded)
  (grammar-store-impl current-grammar))
