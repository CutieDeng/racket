#lang racket/base

;; ============================================================
;; grammar/component/use-def.rkt - 按编码的读写角色, 带缓存 (组件)
;; ============================================================
;;
;; instruction-roles/cached: ast-ins -> 各操作数的角色列表 | #f, 即
;; grammar/util/use-def.rkt 的 instruction-roles 对 current-grammar 的结果。
;; 流水线各趟对同一条指令反复取 use-def, 而不同的指令文本很少 (bn_fips32.asm:
;; 15613 条指令, 印出的文本 273 种), 两级缓存:
;;   1. 指令对象 (eq?, 弱表): 同一个 ast-ins 只印一次
;;   2. 文本与各操作数的区间 (equal?): 角色只取决于印出的文本与操作数的切分
;;      (print.rkt; "lsl #3" 可以是一个操作数, 也可以是移位与立即数两个)

(require "../util/print.rkt"
         "../util/use-def.rkt"
         "store.rkt")

(provide instruction-roles/cached)

(define by-instruction (make-weak-hasheq))
(define by-text (make-hash))

(define (instruction-roles/cached ins)
  (hash-ref! by-instruction ins
             (lambda ()
               (define-values (text spans) (instruction->text ins))
               (hash-ref! by-text (cons text spans)
                          (lambda () (instruction-roles (current-grammar) ins))))))
