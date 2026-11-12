#lang racket

;; ============================================================
;; syntax/util/bitfield-alias.rkt - UBFM/SBFM/BFM 位域别名
;; ============================================================
;;
;; lsl/lsr/asr #sh、ubfx/sbfx/bfxil、ubfiz/sbfiz/bfi、bfc 都是 UBFM/SBFM/BFM
;; 的别名, immr/imms 由别名操作数算出 (ARM ARM 各别名的等价形式):
;;
;;   lsl   Rd, Rn, #sh          → ubfm Rd, Rn, #(-sh mod W), #(W-1-sh)
;;   lsr   Rd, Rn, #sh          → ubfm Rd, Rn, #sh, #(W-1)        (asr → sbfm)
;;   ubfx  Rd, Rn, #lsb, #width → ubfm Rd, Rn, #lsb, #(lsb+width-1)
;;                                 (sbfx → sbfm, bfxil → bfm)
;;   ubfiz Rd, Rn, #lsb, #width → ubfm Rd, Rn, #(-lsb mod W), #(width-1)
;;                                 (sbfiz → sbfm, bfi → bfm)
;;   bfc   Rd, #lsb, #width     → bfm Rd, ZR, #(-lsb mod W), #(width-1)
;;
;; 范围同 clang/GNU as: 移位量 [0, W-1]; lsb [0, W-1], width [1, W-lsb]。
;; 这些约束跨操作数, 目标编码的 immr/imms 字段范围表达不了, 故在此检查。

(require "../../parser/util/ast.rkt")

(provide bitfield-alias-rewrite)

;; 别名 -> (目标助记符 形式)
(define aliases
  (hash 'lsl   '(ubfm shift-left)
        'lsr   '(ubfm shift-right)
        'asr   '(sbfm shift-right)
        'ubfx  '(ubfm extract)
        'sbfx  '(sbfm extract)
        'bfxil '(bfm extract)
        'ubfiz '(ubfm insert)
        'sbfiz '(sbfm insert)
        'bfi   '(bfm insert)
        'bfc   '(bfm clear)))

;; 改写位域别名
;; 返回: (list 'ok target-mnem operands) | (list 'error message)
;;       | #f (不是位域别名, 或操作数不是 GPR 位域形状)
(define (bitfield-alias-rewrite mnem operands)
  (match* ((hash-ref aliases mnem #f) operands)
    [((list target (and form (or 'shift-left 'shift-right)))
      (list (? gpr? rd) (? gpr? rn) (ast-imm (? exact-integer? sh) loc)))
     (define w (gpr-width rd))
     (if (<= 0 sh (sub1 w))
         (if (eq? form 'shift-left)
             (rewritten target rd rn (modulo (- sh) w) (- w 1 sh) loc)
             (rewritten target rd rn sh (sub1 w) loc))
         (list 'error (format "~a 移位量 ~a 超出范围 [0, ~a]" mnem sh (sub1 w))))]
    [((list target (and form (or 'extract 'insert)))
      (list (? gpr? rd) (? gpr? rn)
            (ast-imm (? exact-integer? lsb) loc) (ast-imm (? exact-integer? width) _)))
     (field-rewrite mnem target form rd rn lsb width loc)]
    [((list target 'clear)
      (list (? gpr? rd) (ast-imm (? exact-integer? lsb) loc) (ast-imm (? exact-integer? width) _)))
     (define zr (ast-reg (ast-reg-kind rd) 'zr #f #f #f #f loc))
     (field-rewrite mnem target 'insert rd zr lsb width loc)]
    [(_ _) #f]))

(define (field-rewrite mnem target form rd rn lsb width loc)
  (define w (gpr-width rd))
  (cond
    [(not (<= 0 lsb (sub1 w)))
     (list 'error (format "~a 的 lsb ~a 超出范围 [0, ~a]" mnem lsb (sub1 w)))]
    [(not (<= 1 width (- w lsb)))
     (list 'error (format "~a 的 width ~a 超出范围 [1, ~a] (lsb = ~a, ~a 位寄存器)"
                          mnem width (- w lsb) lsb w))]
    [(eq? form 'extract)
     (rewritten target rd rn lsb (+ lsb width -1) loc)]
    [else
     (rewritten target rd rn (modulo (- lsb) w) (sub1 width) loc)]))

(define (rewritten target rd rn immr imms loc)
  (list 'ok target (list rd rn (ast-imm immr loc) (ast-imm imms loc))))

;; 不带元素/索引/分组的 x/w 寄存器
(define (gpr? op)
  (match op
    [(ast-reg (or 'x 'w) _ #f #f #f #f _) #t]
    [_ #f]))

(define (gpr-width reg)
  (if (eq? (ast-reg-kind reg) 'w) 32 64))
