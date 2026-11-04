#lang racket

;; ============================================================
;; syntax/mov-alias.rkt - mov 立即数别名
;; ============================================================
;;
;; mov Xd/Wd, #imm 由汇编器在 MOVZ/MOVN/ORR 间选编码, mov Zd.T, #imm 在 DUP/
;; DUPM 间选。可编码性按 constraint.rkt 的 gpr-mov-imm? / sve-mov-imm? 判定;
;; 通过后以目标指令 (movz/dup) 的 #0 形式交给编码查找, 只用于寄存器检查。

(require "../../parser/util/ast.rkt"
         "constraint.rkt")

(provide mov-imm-rewrite)

;; 返回: (list 'ok target operands) | (list 'error message) | #f (不是 mov 立即数形状)
(define (mov-imm-rewrite target operands)
  (match operands
    [(list (and rd (ast-reg (and kind (or 'x 'w)) _ #f #f #f #f _)) (ast-imm v loc))
     (define width (if (eq? kind 'w) 32 64))
     (if (gpr-mov-imm? v width)
         (list 'ok target (list rd (ast-imm 0 loc)))
         (list 'error (format "mov 立即数 ~a 无法编码为 ~a 位: 既不是单个 16 位段 (movz/movn), 也不是逻辑立即数 (orr)"
                              (hex v) width)))]
    [(list (and zd (ast-reg 'z _ _ _ element _ _)) (ast-imm v loc))
     (define esize (case element [(b) 8] [(h) 16] [(s) 32] [(d) 64] [else #f]))
     (cond
       [(not esize) #f]
       [(sve-mov-imm? v esize)
        (list 'ok target (list zd (ast-imm 0 loc)))]
       [else
        (list 'error (format "mov z.~a 立即数 ~a 无法编码: 既不是 dup 的 8 位有符号数 (可左移 8), 也不是 dupm 位掩码 (或应写成更小元素的 dup)"
                             element (hex v)))])]
    [_ #f]))

(define (hex v)
  (if (and (exact-integer? v) (< v 0)) (format "-0x~x" (- v)) (format "0x~x" v)))
