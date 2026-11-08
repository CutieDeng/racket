#lang racket/base

;; ============================================================
;; grammar/component/use-def.rkt - 按编码的读写角色与副作用, 带缓存 (组件)
;; ============================================================
;;
;; instruction-roles/cached: ast-ins -> 各操作数的角色列表 | #f, 即
;; grammar/util/use-def.rkt 的 instruction-roles 对 current-grammar 的结果。
;; instruction-effects/cached: ast-ins -> effects (grammar/util/effects.rkt) | #f
;; (没有编码匹配)。
;; instruction-sequences/cached: ast-ins -> 连号的通用寄存器操作数
;; (grammar/util/use-def.rkt register-sequences)。
;; 流水线各趟对同一条指令反复取 use-def, 而不同的指令文本很少 (bn_fips32.asm:
;; 15613 条指令, 印出的文本 273 种), 两级缓存:
;;   1. 指令对象 (eq?, 弱表): 同一个 ast-ins 只印一次
;;   2. 文本与各操作数的区间 (equal?): 匹配只取决于印出的文本与操作数的切分
;;      (print.rkt; "lsl #3" 可以是一个操作数, 也可以是移位与立即数两个)
;; 缓存的值: (vector 编码|#f 角色列表|#f 连号寄存器)

(require "../util/print.rkt"
         "../util/use-def.rkt"
         "../util/effects.rkt"
         "../util/store.rkt")

(provide instruction-roles/cached
         instruction-effects/cached
         instruction-sequences/cached)

(define by-instruction (make-weak-hasheq))
(define by-text (make-hash))

(define (match/cached ins)
  (hash-ref! by-instruction ins
             (lambda ()
               (define-values (text spans) (instruction->text ins))
               (hash-ref! by-text (cons text spans)
                          (lambda ()
                            (define-values (e roles seqs) (instruction-match-info (current-grammar) ins))
                            (vector e roles seqs))))))

(define (instruction-roles/cached ins)
  (vector-ref (match/cached ins) 1))

(define (instruction-effects/cached ins)
  (define e (vector-ref (match/cached ins) 0))
  (and e (encoding-effects e)))

(define (instruction-sequences/cached ins)
  (vector-ref (match/cached ins) 2))

;; 接口的实现 (docs/design-structure.md §5; driver/wiring.rkt 装上)
(provide grammar-use-def-implementation)
(define grammar-use-def-implementation
  (grammar-use-def-impl instruction-effects/cached instruction-roles/cached instruction-sequences/cached))
