#lang racket/base

;; ============================================================
;; pipeline/util/regalloc/virtual-saves.rkt - .save/.restore 里的虚拟寄存器 (预分配, 纯)
;; ============================================================
;;
;; .save x.t ... .restore x.t: 恢复之后 x.t 是保存时的值。物理寄存器由 save-load 存进保存
;; 区的槽; 虚拟寄存器在分配之前降成复制, 溢出交给分配器:
;;   .save x.t     ->  mov x.t$sv, x.t
;;   .restore x.t  ->  mov x.t, x.t$sv
;; 每个虚拟寄存器一个副本, 与物理寄存器 "一个寄存器一个槽" 相同 (同一寄存器嵌套保存时内层
;; 覆盖外层)。列表里的物理寄存器留在指示里; 只剩虚拟寄存器的指示去掉。
;; 评审 2 R-19: 原先虚拟寄存器留在指示里, 溢出轮不替换指示, 溢出的 x.t 每轮仍在, 迭代到
;; 上限报 "溢出迭代次数超过限制"; save-load 解析它的颜色时用的是 arm64-abi, 分配用的是
;; 有效 ABI。

(require racket/list
         racket/pvector
         racket/intmap
         "../../../parser/util/ast.rkt"
         "../../../semantic/util/control-flow.rkt"
         "types.rkt"
         "value-width.rkt"
         (only-in "frame-split.rkt" copy-ins))

(provide lower-virtual-saves)

(define (virtual-reg? r) (and (ast-reg? r) (symbol? (ast-reg-id r))))

(define (save-name id) (string->symbol (format "~a$sv" id)))

(define (lower-virtual-saves fn)
  (define widths (fn-fpr-value-widths fn))
  (define (lower st)
    (cond
      [(and (ast-directive? st)
            (memq (ast-directive-kind st) '(save! load!))
            (pair? (ast-directive-args st))
            (list? (car (ast-directive-args st)))
            (ormap virtual-reg? (car (ast-directive-args st))))
       (define args (ast-directive-args st))
       (define regs (car args))
       (define phys (filter (lambda (r) (not (virtual-reg? r))) regs))
       (define copies
         (for/list ([r (in-list (remove-duplicates (filter virtual-reg? regs)
                                                   (lambda (a b) (equal? (ast-reg->reg-id a) (ast-reg->reg-id b)))))])
           (define rid (ast-reg->reg-id r))
           (define class (reg-id-class rid))
           (define width (hash-ref widths (ast-reg-id r) #f))
           (if (eq? (ast-directive-kind st) 'save!)
               (copy-ins class width (save-name (ast-reg-id r)) (ast-reg-id r) (ast-directive-loc st))
               (copy-ins class width (ast-reg-id r) (save-name (ast-reg-id r)) (ast-directive-loc st)))))
       (append (if (null? phys) '() (list (struct-copy ast-directive st [args (cons phys (cdr args))])))
               copies)]
      [else (list st)]))
  (define new-blocks
    (for/fold ([blocks (asm-function-blocks fn)])
              ([kv (in-intmap-pairs (asm-function-blocks fn))])
      (define block (cdr kv))
      (define instrs (pvector->list (basic-block-instructions block)))
      (if (for/or ([st (in-list instrs)])
            (and (ast-directive? st) (memq (ast-directive-kind st) '(save! load!))
                 (pair? (ast-directive-args st)) (list? (car (ast-directive-args st)))
                 (ormap virtual-reg? (car (ast-directive-args st)))))
          (intmap-set blocks (car kv)
                      (struct-copy basic-block block
                                   [instructions (list->pvector (append-map lower instrs))]))
          blocks)))
  (struct-copy asm-function fn [blocks new-blocks]))
