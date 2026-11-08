#lang racket/base

;; ============================================================
;; pipeline/util/regalloc/call-clobbers.rkt - 调用会改写的寄存器 (纯)
;; ============================================================
;;
;; 一条调用指令 (BL、BLR、BLRAA ...) 返回后, 类 class ('gpr | 'fpr | 'predicate) 里
;; 哪些寄存器可能已被改写。跨调用活着的值不能放在这些寄存器里 (分配的干涉、NEON 溢出
;; 落脚), 本函数要保存的寄存器里落在这些寄存器上的要由 .save all 保存。三处原先各算
;; 一份且口径不同 (评审 1 D 组):
;;   - 干涉: 被调方声明 ABI 的 allocatable − preserved, 漏了被调方 ABI 禁止分配、却
;;     照样会写的寄存器 (aapcs64 禁 x16/x17, 但它们是溢出临时寄存器, 链接器的中转代码
;;     也写) —— omul 一类可分配 x16/x17 的调用方会把跨调用的值放进去;
;;   - NEON 溢出: 被调方 "推断" 的 FPR 写集, 推断在被调方分配之前、只看物理寄存器,
;;     被调方的虚拟寄存器分到的 v16-v31 不在其中 —— 调用方溢出在 d16 的值被改写
;;     (本机实测 100/100 错);
;;   - .save all: 被调方声明 ABI 的 num-regs − preserved。
;; 统一为: 目标是标号且有声明的 ABI 时, 按该 ABI 的约定 —— 它在 class 上不保存的全部
;; (num-regs 之内去掉 preserved); 否则 (外部函数、BLR 等间接调用、没有声明 ABI 的)
;; 按调用方自己的约定。x30 由调用指令本身写, 不在这里 (见 interference.rkt lr-clobber)。

(require racket/intbits
         "../../../parser/util/ast.rkt"
         (only-in "../../../semantic/util/branch-info.rkt" call-instruction?)
         "abi.rkt"
         "abi-infer.rkt")

(provide abi-unpreserved
         call-clobbers)

;; ABI 在 class 上不保存的寄存器: num-regs 之内去掉 preserved
(define (abi-unpreserved abi class)
  (define cfg (abi-get-class-config abi class))
  (if cfg
      (intbits-subtract (for/fold ([bs intbits-empty]) ([i (in-range (reg-class-config-num-regs cfg))])
                          (intbits-set bs i))
                        (reg-class-config-preserved cfg))
      intbits-empty))

;; ins: 调用指令; caller-abi: 调用方的 ABI (目标没有声明的 ABI 时用)
(define (call-clobbers ins abi-info-map class caller-abi)
  (unless (and (ast-ins? ins) (call-instruction? ins))
    (raise-argument-error 'call-clobbers "调用指令" ins))
  (define ops (ast-ins-operands ins))
  (define target (and (pair? ops) (ast-label? (car ops)) (ast-label-name (car ops))))
  (define info (and target abi-info-map (get-function-abi-info abi-info-map target)))
  (define declared (and info (function-abi-info-declared-abi info)))
  (abi-unpreserved (or declared caller-abi) class))
