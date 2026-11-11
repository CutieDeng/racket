#lang racket

(require "../../util/regalloc/allocator.rkt")   ; 纯定义 (P2b)

;; ============================================================
;; pipeline/component/regalloc/allocator.rkt - 图着色寄存器分配
;; ============================================================
;;
;; Chaitin-Briggs 算法（适配 class-ig 单类干涉图）

(require "../../../semantic/util/control-flow.rkt"
         "../../../parser/util/ast.rkt"
         "../../util/regalloc/liveness.rkt"
         "../../util/regalloc/interference.rkt"
         "../../util/regalloc/types.rkt"
         "../../util/regalloc/abi.rkt"
         racket/pvector
         racket/intbits)

(provide
  (struct-out alloc-result)
  (struct-out spill-slot)
  (struct-out multi-alloc-result)
  allocate-registers         ; 单类分配
  allocate-all-registers     ; 多类分配
  merge-alloc-results
  format-alloc-result
  format-multi-alloc-result
  *trace-allocator*          ; 性能追踪开关
  *spill-cost-map*           ; 溢出代价映射参数
  *clobber-union-map*        ; 跨调用 clobber 并集 (clobber-aware 分配)
  *criticality-map*)

;; 分配单类干涉图
(define (allocate-registers ig #:abi [abi arm64-abi])
  (define trace? (*trace-allocator*))
  (define t0 (if trace? (current-inexact-milliseconds) 0))

  (define state (initialize-allocator ig abi))

  (define t1 (if trace? (current-inexact-milliseconds) 0))

  (define simplify-count 0)
  (define coalesce-count 0)
  (define freeze-count 0)
  (define spill-count 0)

  (define final-state
    (let loop ([state state])
      (cond
        [(not (intbits-empty? (allocator-state-simplify-worklist state)))
         (set! simplify-count (add1 simplify-count))
         (loop (simplify state))]
        [(not (null? (allocator-state-worklist-moves state)))
         (set! coalesce-count (add1 coalesce-count))
         (loop (coalesce state))]
        [(not (intbits-empty? (allocator-state-freeze-worklist state)))
         (set! freeze-count (add1 freeze-count))
         (loop (freeze state))]
        [(not (intbits-empty? (allocator-state-spill-worklist state)))
         (set! spill-count (add1 spill-count))
         (loop (select-spill state))]
        [else state])))

  (define t2 (if trace? (current-inexact-milliseconds) 0))

  (define colored-state (assign-colors final-state abi))

  (define t3 (if trace? (current-inexact-milliseconds) 0))

  (when trace?
    (printf "    [allocator] 初始化: ~a ms\n" (- t1 t0))
    (printf "    [allocator] 主循环: ~a ms (simplify=~a, coalesce=~a, freeze=~a, spill=~a)\n"
            (- t2 t1) simplify-count coalesce-count freeze-count spill-count)
    (printf "    [allocator] 着色:   ~a ms\n" (- t3 t2)))

  (build-alloc-result colored-state))

;; 分配多类干涉图（并行友好）
(define (allocate-all-registers mig #:abi [abi arm64-abi])
  (define gpr-result
    (and (mig-gpr mig)
         (allocate-registers (mig-gpr mig) #:abi abi)))
  (define fpr-result
    (and (mig-fpr mig)
         (allocate-registers (mig-fpr mig) #:abi abi)))
  (define pred-result
    (and (mig-pred mig)
         (allocate-registers (mig-pred mig) #:abi abi)))
  (multi-alloc-result gpr-result fpr-result pred-result))

;; ============================================================
;; 初始化
;; ============================================================

;; ============================================================
;; Simplify
;; ============================================================

;; ============================================================
;; Coalesce
;; ============================================================

;; ============================================================
;; Freeze
;; ============================================================

;; ============================================================
;; Select Spill
;; ============================================================

;; ============================================================
;; Assign Colors
;; ============================================================

;; ============================================================
;; 构建结果
;; ============================================================

;; ============================================================
;; 格式化
;; ============================================================

;; 接口的实现 (docs/design-structure.md §5; driver/wiring.rkt 装上)
(provide pipeline-allocator-implementation)
(define pipeline-allocator-implementation
  (pipeline-allocator-impl allocate-all-registers
                           allocate-registers))
