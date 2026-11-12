#lang racket

;; ============================================================
;; semantic/component/save-verify.rkt - save!/load! 控制流验证
;; ============================================================
;;
;; 采用边界配对语义:
;; 1. 仅检查函数内首个 save!/load! 指令是否为 save!
;; 2. 仅检查函数内末个 save!/load! 指令是否为 load!
;; 3. 中间出现的 save!/load! 不要求逐点配对
;;
;; 说明:
;; - 这是面向 DSL 的宽松验证策略，不做严格的控制流深度分析
;; - 详细的栈正确性由后续代码生成与运行时行为共同保障

(require "../util/save-verify.rkt")   ; 纯定义 (P2b)
(require "../util/control-flow.rkt"
         "../../parser/util/ast.rkt"
         racket/pvector
)

(provide make-semantic-save-verify-implementation)

;; 接口的实现 (docs/system-design.md §2.2; driver/wiring.rkt 组装): save!/load! 点的编号
;; 计数器每个实例一份
(define (make-semantic-save-verify-implementation)
  (define save-counter 0)
  (define load-counter 0)
  (define (next-save-id!)
    (set! save-counter (add1 save-counter))
    (string->symbol (format "save~a" save-counter)))
  (define (next-load-id!)
    (set! load-counter (add1 load-counter))
    (string->symbol (format "load~a" load-counter)))
  (semantic-save-verify-impl
   (lambda (fn) (verify-save-load* fn next-save-id! next-load-id!))))
