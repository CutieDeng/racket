#lang racket/base

;; ============================================================
;; pipeline/util/regalloc/physical-regs.rkt - 指令里出现的物理寄存器 (纯)
;; ============================================================
;;
;; 单一来源 (评审 2 R-20): 溢出重写选 NEON 落脚与 FPR 临时寄存器、.save all 收集要保存的
;; callee-saved 原先各写一份, 只看顶层 ast-reg、种类写死 v q d s h b —— ld1 {v16.4s, v17.4s}
;; 里的 v16、ldr z8 里的 v8 都没算进去 (U-8/R-1: 物理 v16 被选作溢出临时; R-7: .save all
;; 漏存 v8-v15)。这里进寄存器列表、内存操作数、ast-form, 认 z 与谓词。

(require racket/match
         "../../../parser/util/ast.rkt")

(provide instruction-physical-regs
         physical-reg-numbers
         physical-pred-numbers)

;; ins -> (listof (cons kind 编号)): 物理寄存器 (编号为非负整数的), kind 为 ast-reg 的种类
(define (instruction-physical-regs ins)
  (define acc '())
  (define (visit op)
    (match op
      [(ast-reg kind (? exact-nonnegative-integer? n) _ _ _ _ _)
       (set! acc (cons (cons kind n) acc))]
      [(? ast-mem?)
       (visit (ast-mem-base op))
       (visit (ast-mem-offset op))]
      [(ast-reglist regs _) (for-each visit regs)]
      [(ast-form pieces _) (for-each visit (filter ast-reg? pieces))]
      [_ (void)]))
  (when (ast-ins? ins)
    (for-each visit (ast-ins-operands ins)))
  (reverse acc))

;; 指令中出现的物理寄存器编号: (values GPR 编号列表 FPR 编号列表); FPR 含 v q d s h b z
(define (physical-reg-numbers ins)
  (for/fold ([gpr '()] [fpr '()])
            ([kn (in-list (instruction-physical-regs ins))])
    (case (register-kind-file (car kn))
      [(gpr) (values (cons (cdr kn) gpr) fpr)]
      [(fpr) (values gpr (cons (cdr kn) fpr))]
      [else (values gpr fpr)])))

;; 指令中出现的谓词寄存器编号 (pn8 即 p8)
(define (physical-pred-numbers ins)
  (for/list ([kn (in-list (instruction-physical-regs ins))]
             #:when (eq? (register-kind-file (car kn)) 'predicate))
    (cdr kn)))
