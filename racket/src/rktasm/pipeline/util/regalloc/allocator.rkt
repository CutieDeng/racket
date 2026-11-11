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
         find-consecutive-colors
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
   abi)  ;; 新增：ABI 配置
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
;; interference.rkt compute-clobber-union-map 与 call-clobbers.rkt)。故跨调用值绝不会落在被 clobber 的 caller-saved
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

(define (find-consecutive-colors k n alignment used-colors)
  (for/first ([start (in-range 0 (- k (sub1 n)))]
              #:when (and (= 0 (remainder start alignment))
                         (consecutive-colors-available? start n used-colors)))
    start))

(define (consecutive-colors-available? start n used-colors)
  (for/and ([c (in-range start (+ start n))])
    (not (intbits-ref used-colors c))))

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
;; 接口 (docs/design-structure.md §5): pipeline/component/regalloc/allocator.rkt 的实现由 driver/wiring.rkt 装上
;; ------------------------------------------------------------
(provide (struct-out pipeline-allocator-impl)
         current-pipeline-allocator-impl
         allocate-all-registers
         allocate-registers
         format-alloc-result
         format-multi-alloc-result
         merge-alloc-results)
(struct pipeline-allocator-impl (allocate-all-registers
                                 allocate-registers
                                 format-alloc-result
                                 format-multi-alloc-result
                                 merge-alloc-results))
(define current-pipeline-allocator-impl (make-parameter #f))
(define (pipeline-allocator-impl-of who)
  (or (current-pipeline-allocator-impl)
      (error who "no implementation installed for ~a (require driver/wiring.rkt)"
             "pipeline/component/regalloc/allocator.rkt")))
;; 带关键字的转发: 签名与实现相同 (没给的关键字不传, 缺省值只在实现里); 原先
;; make-keyword-procedure + keyword-apply 收任意参数, 每次调用多一层 (评审 1 R4-6)
(define absent (string->uninterned-symbol "absent"))
(define (allocate-all-registers mig #:abi [abi absent])
  (define f (pipeline-allocator-impl-allocate-all-registers
                   (pipeline-allocator-impl-of 'allocate-all-registers)))
  (if (eq? abi absent) (f mig) (f mig #:abi abi)))
(define (allocate-registers ig #:abi [abi absent])
  (define f (pipeline-allocator-impl-allocate-registers
                   (pipeline-allocator-impl-of 'allocate-registers)))
  (if (eq? abi absent) (f ig) (f ig #:abi abi)))
(define (format-alloc-result a0)
  ((pipeline-allocator-impl-format-alloc-result
    (pipeline-allocator-impl-of 'format-alloc-result))
   a0))
(define (format-multi-alloc-result a0)
  ((pipeline-allocator-impl-format-multi-alloc-result
    (pipeline-allocator-impl-of 'format-multi-alloc-result))
   a0))
(define (merge-alloc-results a0)
  ((pipeline-allocator-impl-merge-alloc-results
    (pipeline-allocator-impl-of 'merge-alloc-results))
   a0))
