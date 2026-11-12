#lang racket

;; ============================================================
;; syntax/util/mov-alias.rkt - mov 立即数别名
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
    ;; 目的为 SP/WSP: 只有 ORR (逻辑立即数) 收 SP (MOVZ/MOVN 的 31 号是零寄存器),
    ;; 交给 orr sp, xzr, #imm 查 (评审 1 R5-11: 原先按 movz 查, 报 "不能是 SP")
    [(list (and rd (ast-reg (and kind (or 'x 'w)) 'sp #f #f #f #f _)) (and imm (ast-imm v loc)))
     (define width (if (eq? kind 'w) 32 64))
     (define u (logical-imm-bits v width))
     (if (and u (logical-imm-encodable? u width))
         (list 'ok 'orr (list rd (ast-reg kind 'zr #f #f #f #f loc) imm))
         (list 'error (format "mov ~a, #~a: 目的为 SP 时只能是逻辑立即数 (orr), ~a 不是 ~a 位逻辑立即数"
                              (if (eq? kind 'w) "wsp" "sp") (hex v) (hex v) width)))]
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
  (cond [(not (exact-integer? v)) (format "~a" v)]   ; 浮点 (S 表达式 1e3; 评审 3 V-17)
        [(< v 0) (format "-0x~x" (- v))]
        [else (format "0x~x" v)]))
