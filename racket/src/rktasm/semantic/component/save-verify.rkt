#lang racket

(require "../util/save-verify.rkt")   ; 纯定义 (P2b)

;; ============================================================
;; semantic/save-verify.rkt - save!/load! 控制流验证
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

(require "../util/control-flow.rkt"
         "../../parser/util/ast.rkt"
         racket/pvector
)

(provide make-semantic-save-verify-implementation)

;; ============================================================
;; 主验证函数
;; ============================================================

;; next-save-id! / next-load-id!: () -> 符号 save<n> / load<n>, 编号在实例里累加
(define (verify-save-load fn next-save-id! next-load-id!)
  ;; 空函数 (无入口块) 直接返回空结果
  (define entry (asm-function-entry fn))
  (if (not entry)
      (save-load-info '() '()
                      (hasheq)
                      (hasheq)
                      '())
      (verify-save-load-impl fn next-save-id! next-load-id!)))

(define (verify-save-load-impl fn next-save-id! next-load-id!)
  ;; 1. 收集所有 save!/load! 点
  (define-values (saves loads) (collect-save-load-points fn next-save-id! next-load-id!))

  ;; 2. 边界配对检查（首个是 save!，末个是 load!）
  (define boundary-errors (verify-boundary-pairing saves loads))
  ;; 3. 全局寄存器集合合法性（非逐点配对）
  (define regset-errors (verify-load-regs-covered-by-saves saves loads))
  (define errors (append boundary-errors regset-errors))

  ;; pairings/depth-at-exit 在边界模式下不使用，保留空结构以维持 API 兼容
  (save-load-info saves loads (hasheq)
                  (hasheq)
                  errors))

;; ============================================================
;; 收集 save!/load! 点
;; ============================================================

(define (collect-save-load-points fn next-save-id! next-load-id!)
  (define saves '())
  (define loads '())

  (fn-for-each-block fn
    (lambda (block)
      (define bb-id (basic-block-id block))
      (for ([ins (in-pvector (basic-block-instructions block))]
            [i (in-naturals)])
        (when (ast-directive? ins)
          (case (ast-directive-kind ins)
            [(save!)
             (define args (ast-directive-args ins))
             (define sp (save-point
                         (next-save-id!)
                         (first args)   ; registers
                         (second args)  ; size-spec
                         bb-id
                         i
                         (ast-directive-loc ins)))
             (set! saves (cons sp saves))]
            [(load!)
             (define args (ast-directive-args ins))
             (define lp (load-point
                         (next-load-id!)
                         (first args)
                         (second args)
                         bb-id
                         i
                         (ast-directive-loc ins)))
             (set! loads (cons lp loads))])))))

  (values (reverse saves) (reverse loads)))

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
   (lambda (fn) (verify-save-load fn next-save-id! next-load-id!))))
