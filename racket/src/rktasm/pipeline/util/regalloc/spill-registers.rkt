#lang racket/base

;; ============================================================
;; pipeline/util/regalloc/spill-registers.rkt - 溢出代码固定用的物理寄存器 (纯)
;; ============================================================
;;
;;   gpr-spill-temps    x16/x17 (AAPCS64 的 IP0/IP1): GPR 溢出的临时寄存器, 也作越界槽与可伸缩
;;                      溢出区的地址寄存器。契约要保住它们时的处理见 callee-saved.rkt
;;   high-fprs          v16-v31: AAPCS64 里不传参、不保存的 FPR; GPR 溢出的 NEON 落脚与 FPR 溢出的
;;                      临时寄存器从这里取 (契约要保住的再去掉, rewriter.rkt)
;;   default-fpr-temps  FPR 溢出临时寄存器池的缺省值: v16-v23
;;
;; 评审 3 S-7(f): 原先 '(16 17) 写在 rewriter.rkt 5 处、callee-saved.rkt 1 处、pipeline.rkt 2 处,
;; v16-v31 两处, 缺省临时池一处

(require racket/list)

(provide gpr-spill-temps
         high-fprs
         default-fpr-temps)

(define gpr-spill-temps '(16 17))
(define high-fprs (range 16 32))
(define default-fpr-temps (take high-fprs 8))
