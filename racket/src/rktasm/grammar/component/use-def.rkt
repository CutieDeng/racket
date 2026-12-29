#lang racket/base

;; ============================================================
;; grammar/component/use-def.rkt - 按编码的读写角色与副作用, 带缓存 (组件)
;; ============================================================
;;
;; instruction-roles/cached: ast-ins -> 各操作数的角色列表 | #f, 即
;; grammar/util/use-def.rkt 的 instruction-roles 对 current-grammar 的结果。
;; instruction-effects/cached: ast-ins -> effects (grammar/util/effects.rkt) | #f
;; (没有编码匹配)。
;; instruction-encoding/cached: ast-ins -> 匹配到的编码 | #f。
;; register-constraints/cached: ast-ins -> 虚拟寄存器的编号与互异约束 (reg-constraints.rkt)。
;; 流水线各趟对同一条指令反复取 use-def, 而不同的指令文本很少 (bn_fips32.asm:
;; 15613 条指令, 印出的文本 273 种), 两级缓存:
;;   1. 指令对象 (eq?, 弱表): 同一个 ast-ins 只印一次
;;   2. 文本与各操作数的区间 (equal?): 匹配只取决于印出的文本与操作数的切分
;;      (print.rkt; "lsl #3" 可以是一个操作数, 也可以是移位与立即数两个)
;; 缓存的值: (cons 编码|#f 角色列表|#f); 缓存表每个实例一份。

(require "../util/print.rkt"
         "../util/use-def.rkt"
         "../util/effects.rkt"
         "../util/reg-constraints.rkt"
         "../util/store.rkt")

(provide make-grammar-use-def-implementation)

;; 接口的实现 (docs/system-design.md §2.2; driver/wiring.rkt 组装)
(define (make-grammar-use-def-implementation)
  (define by-instruction (make-weak-hasheq))
  (define by-text (make-hash))
  ;; 约束里是 AST 的 ast-reg, 按指令对象缓存
  (define constraints-by-instruction (make-weak-hasheq))

  (define (match/cached ins)
    (hash-ref! by-instruction ins
               (lambda ()
                 (define-values (text spans) (instruction->text ins))
                 (hash-ref! by-text (cons text spans)
                            (lambda ()
                              (define-values (e roles) (instruction-roles/encoding (current-grammar) ins))
                              (cons e roles))))))

  (define (instruction-roles/cached ins)
    (cdr (match/cached ins)))

  (define (instruction-effects/cached ins)
    (define e (car (match/cached ins)))
    (and e (encoding-effects e)))

  (define (instruction-encoding/cached ins)
    (car (match/cached ins)))

  ;; 编码没有编号/互异约束的直接为空表
  (define (register-constraints/cached ins)
    (define e (instruction-encoding/cached ins))
    (if (and e (register-constrained? e))
        (hash-ref! constraints-by-instruction ins
                   (lambda () (register-constraints (current-grammar) ins)))
        '()))

  (grammar-use-def-impl instruction-effects/cached instruction-roles/cached
                        instruction-encoding/cached register-constraints/cached))
