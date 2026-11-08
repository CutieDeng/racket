#lang racket

;; 由 pipeline/component/regalloc/allocator.rkt 拆出的纯定义 (docs/design-structure.md P2b);
;; 组件 require 本文件并再导出

(require "../../../semantic/util/control-flow.rkt"
         "../../../parser/util/ast.rkt"
         "liveness.rkt"
         "interference.rkt"
         "types.rkt"
         "abi.rkt"
         racket/pvector
         racket/intbits)

(provide (struct-out alloc-result)
         (struct-out spill-slot)
         (struct-out multi-alloc-result)
         (struct-out allocator-state)
         *trace-allocator*
         *spill-cost-map*
         *clobber-union-map*
         *criticality-map*
         compute-colors-excluding-phys
         is-callee-saved-physical?
         compute-callee-saved-colors
         format-reg-id
         format-phys-reg)
         ; 关键路径临界度 (critical-path-aware 溢出)

;; ============================================================
;; 数据结构
;; ============================================================

(struct alloc-result (assignment spilled coalesced) #:transparent)
(struct spill-slot (offset size reg) #:transparent)

;; 多类分配结果
(struct multi-alloc-result
  (gpr             ; alloc-result | #f
   fpr             ; alloc-result | #f
   pred)           ; alloc-result | #f
  #:transparent)

(struct allocator-state
  (ig precolored simplify-worklist freeze-worklist spill-worklist
   spilled-nodes coalesced-nodes colored-nodes select-stack
   select-stack-set  ;; 新增：intbits 快速查找栈中元素
   coalesce-map color-map degree move-list worklist-moves
   active-moves coalesced-moves frozen-moves constrained-moves
   index-reg reg-index k
   abi   ;; 新增：ABI 配置
   config)  ;; 分配器组件的节配置 (pipeline-allocator-config, system/util/config.rkt)
  #:transparent)

;; ============================================================
;; 主函数
;; ============================================================

;; 性能追踪参数
(define *trace-allocator* (make-parameter #f))

;; 溢出代价映射：reg-om[reg-id -> number]
;; 值越大表示溢出代价越高（应优先保留在寄存器中）
;; 如果为 #f，使用纯度数策略（原始行为）
(define *spill-cost-map* (make-parameter #f))

;; 跨调用 clobber 并集：reg-om[reg-id -> phys-gpr-intbits]
;; 对跨调用存活的虚拟寄存器，只排除被实际 clobber 的物理寄存器 (而非全部
;; caller-saved)。#f 时退回保守行为 (跨调用值只用 callee-saved)。
(define *clobber-union-map* (make-parameter #f))

;; 关键路径临界度：hash[reg-id -> number]。select-spill 用它优先溢出低临界度
;; (远离关键路径) 的值 —— 溢出关键路径值会给关键路径加 reload 延迟。#f 时忽略。
(define *criticality-map* (make-parameter #f))

;; 跨调用值的合法颜色 = allocatable − clobber-phys (clobber 已含 lr，见
;; call-target-clobber-gpr)。故跨调用值绝不会落在被 clobber 的 caller-saved
;; 或 lr 上；fp 未被 clobber 但作为帧基址全程存活，由干涉图排除。
(define (compute-colors-excluding-phys abi class clobber-phys)
  (define cfg (abi-get-class-config abi class))
  (if cfg
      (for/intbits ([color (in-naturals)]
                   [phys (in-intbits (reg-allocatable cfg))]
                   #:unless (intbits-ref clobber-phys phys))
        color)
      #f))

;; 检查物理寄存器是否是 callee-saved (根据 ABI 配置)
(define (is-callee-saved-physical? reg abi)
  (and (reg-id-physical? reg)
       (let* ([class (reg-id-class reg)]
              [cfg (abi-get-class-config abi class)]
              [callee-saved (and cfg (reg-callee-saved cfg))])
         (and callee-saved
              (intbits-ref callee-saved (reg-id-id reg))))))

(define (compute-callee-saved-colors abi class)
  (define cfg (abi-get-class-config abi class))
  (if cfg
      (let* ([callee-saved-regs (reg-callee-saved cfg)]
             [allocatable-regs (reg-allocatable cfg)])
        (for/intbits ([color (in-naturals)]
                     [phys-reg (in-intbits allocatable-regs)]
                     #:when (intbits-ref callee-saved-regs phys-reg))
          color))
      intbits-empty))

;; 计算 caller-saved 颜色 (优先分配这些)
(define (compute-caller-saved-colors abi class)
  (define cfg (abi-get-class-config abi class))
  (if cfg
      (let* ([caller-saved-regs (reg-caller-saved cfg)]
             [allocatable-regs (reg-allocatable cfg)])
        (for/intbits ([color (in-naturals)]
                     [phys-reg (in-intbits allocatable-regs)]
                     #:when (intbits-ref caller-saved-regs phys-reg))
          color))
      intbits-empty))

(define (format-reg-id r)
  (define prefix (case (reg-id-class r) [(gpr) "x"] [(fpr) "v"] [(predicate) "p"] [else "?"]))
  (if (reg-id-virtual? r)
      (format "~a.~a" prefix (reg-id-id r))
      (format "~a~a" prefix (reg-id-id r))))

(define (format-phys-reg class id)
  (case class
    [(gpr) (format "x~a" id)]
    [(fpr) (format "v~a" id)]
    [(predicate) (format "p~a" id)]
    [else (format "?~a" id)]))

;; ------------------------------------------------------------
;; 接口 (docs/system-design.md §2): pipeline/component/regalloc/allocator.rkt 实现, driver/wiring.rkt 装进系统
;; ------------------------------------------------------------
(require "../../../system/util/interface.rkt")
(provide (struct-out pipeline-allocator-impl)
         allocate-all-registers
         allocate-registers
         format-alloc-result
         format-multi-alloc-result
         merge-alloc-results)
(define-interface pipeline-allocator
  (allocate-all-registers #:kw)
  (allocate-registers #:kw)
  (format-alloc-result result)
  (format-multi-alloc-result mar)
  (merge-alloc-results mar))
