#lang racket/base

;; ============================================================
;; pipeline/util/regalloc/value-width.rkt - FPR 虚拟寄存器的值宽度 (纯)
;; ============================================================
;;
;; 跨调用的值能否放在被调方的 preserved 寄存器里, 要看值的宽度是否在被调方契约的
;; saved-width 之内 (AAPCS64 的 v8-v15 只保 d8-d15; 评审 2 R-3: 跨调用的 q/z 值放
;; v8-v15, C 被调方改写高 64 位)。reg-id 的宽度按类规范化 (fpr 一律 128), 这里按函数里
;; 出现过的视图求: 只出现 b/h/s/d 的 64, 出现 v/q 的 128, 出现 z 的 'vl。

(require racket/list
         racket/pvector
         "../../../parser/util/ast.rkt"
         "../../../semantic/util/control-flow.rkt")

(provide fpr-value-widths
         fn-fpr-value-widths
         wider-width)

(define (regs-of op)
  (cond
    [(ast-reg? op) (list op)]
    [(ast-reglist? op) (ast-reglist-regs op)]
    [(ast-mem? op) (filter ast-reg? (list (ast-mem-base op) (ast-mem-offset op)))]
    [(ast-form? op) (filter ast-reg? (ast-form-pieces op))]
    [else '()]))

(define (kind-width kind)
  (case kind
    [(b h s d) 64]
    [(v q) 128]
    [(z) 'vl]
    [(x w p pn) #f]
    [else (raise-argument-error 'kind-width "(or/c 'x 'w 'v 'q 'd 's 'h 'b 'z 'p 'pn)" kind)]))

;; 两个宽度取宽的 (#f 为未知, 'vl 最宽)
(define (wider-width a b)
  (cond
    [(not a) b]
    [(not b) a]
    [(or (eq? a 'vl) (eq? b 'vl)) 'vl]
    [else (max a b)]))

;; 指令表 -> hasheq 虚拟寄存器名 -> 64 | 128 | 'vl
(define (fpr-value-widths instructions)
  (for*/fold ([h (hasheq)])
             ([ins (in-list instructions)]
              #:when (ast-ins? ins)
              [op (in-list (ast-ins-operands ins))]
              [r (in-list (regs-of op))]
              #:when (symbol? (ast-reg-id r))
              [w (in-value (kind-width (ast-reg-kind r)))]
              #:when w)
    (hash-update h (ast-reg-id r) (lambda (old) (wider-width old w)) #f)))

;; 函数的全部基本块
(define (fn-fpr-value-widths fn)
  (define instrs '())
  (fn-for-each-block fn
    (lambda (b) (set! instrs (append (pvector->list (basic-block-instructions b)) instrs))))
  (fpr-value-widths instrs))
