#lang racket/base

;; ============================================================
;; pipeline/util/regalloc/abi-reads.rkt - ABI 规定的隐式读写 (纯)
;; ============================================================
;;
;; 编码之外按调用约定读写的寄存器 (评审 2 U-2/U-5: 原先 ret 不读返回寄存器、bl/blr 不读
;; 参数寄存器、svc 不读系统调用寄存器、尾调用 b 不读 x30 —— mov x0, ... 之后定义的虚拟
;; 寄存器被分到 x0, 返回值、参数被覆盖):
;;   ret*          读本函数的返回寄存器: 有签名 (out:) 的取 out 槽, 没有的取 ABI 的 return,
;;                 另加 x1、v1-v3 中函数体写过的与是 ABI 参数寄存器的 (stages.rkt return-reads)
;;   bl/blr*       读被调方的参数寄存器: 有签名 (in:) 的取 in 槽, 没有的取被调方契约 ABI
;;                 的 args; 间接调用取平台 args 与 x8 (间接返回值地址)
;;   b 到函数名    尾调用: 被调方的参数寄存器, 加 x30 (返回地址传给被调方)
;;   br/braa*      间接尾调用 (或跳转表): 平台 args、x8、x30
;;   svc           读 x0-x8 (Linux 号在 x8)、x16 (Darwin 号在 x16); 写 x0、x1 (Darwin 返回 x0/x1)
;;   smc/hvc       SMCCC (SMC64/HVC64): 读、写 x0-x17 (v1.0 参数 x0-x7、返回后 x4-x17 不确定;
;;                 v1.2 参数与结果到 x17)。评审 3 U-3: 原先只有 svc (评审 2 U-2), 设好的 x0/x1 被
;;                 虚拟寄存器覆盖
;; 上下文字段 (.context) 另加: ret 读本函数写过的字段; bl 读被调方读过的字段; 尾调用读被调方
;; 读过的与本函数写过的 (本函数从尾调用离开, 它写好的字段同样是给族内调用方的)。
;; 间接调用 / 间接跳转不知道被调方, 不加。
;; 表在驱动里按全部函数建好 (call-contracts 的 arg-reads/ret-reads/context-*), 这里只查。

(require racket/list
         "../../../parser/util/ast.rkt"
         "../../../semantic/util/use-def.rkt"
         (only-in "../../../semantic/util/branch-info.rkt" return-instruction? call-instruction? indirect-jump?
                  tail-call-target)
         "call-clobbers.rkt")

(provide abi-implicit-refs)

(define svc-reads '((x . 0) (x . 1) (x . 2) (x . 3) (x . 4) (x . 5) (x . 6) (x . 7) (x . 8) (x . 16)))
(define svc-writes '((x . 0) (x . 1)))
(define smccc-regs (for/list ([i (in-range 18)]) (cons 'x i)))

(define (refs pairs role)
  (if (null? pairs)
      '()
      (list (operand-ref 'implicit role
                         (for/list ([p (in-list pairs)]) (reg-ref (car p) (cdr p) 'direct))
                         #f))))

(define label-target direct-call-target)

;; ins 的 ABI 隐式读写: (listof operand-ref); contracts 为 #f 时空。local-label?: 名字是本函数
;; 的标号 (b 到它是函数内跳转, 不是尾调用)
(define (abi-implicit-refs contracts fn-name local-label? ins)
  (cond
    [(not (and contracts (ast-ins? ins))) '()]
    [else
     (define m (ast-ins-mnemonic ins))
     (define suffix (ast-ins-suffix ins))
     (cond
       ;; 返回、调用、间接跳转按分支表判 (branch-info.rkt; 原先各列一份助记符, 评审 2 S-7)
       [(return-instruction? ins)
        (refs (append (call-contracts-return-reads contracts fn-name)
                      (call-contracts-context-writes contracts fn-name))
              'use)]
       [(eq? m 'bl)
        (define t (label-target ins))
        (refs (append (call-contracts-arg-reads contracts t)
                      (call-contracts-context-reads contracts t))
              'use)]
       [(call-instruction? ins)
        (refs (call-contracts-arg-reads contracts #f) 'use)]
       ;; 尾调用 (含条件尾调用; branch-info.rkt tail-call-target)
       [(tail-call-target ins local-label?)
        => (lambda (t)
             (refs (cons '(x . 30)
                         (append (call-contracts-arg-reads contracts t)
                                 (call-contracts-context-reads contracts t)
                                 (call-contracts-context-writes contracts fn-name)))
                   'use))]
       [(indirect-jump? ins)
        (refs (cons '(x . 30) (call-contracts-arg-reads contracts #f)) 'use)]
       [(eq? m 'svc)
        (append (refs svc-reads 'use) (refs svc-writes 'def))]
       [(memq m '(smc hvc))
        (append (refs smccc-regs 'use) (refs smccc-regs 'def))]
       [else '()])]))
