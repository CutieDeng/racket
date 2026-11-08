#lang racket
(require "../driver/wiring.rkt")   ; 装配组件的接口 (docs/design-structure.md §5)

;; ============================================================
;; 寄存器种类 -> 寄存器堆 (parser/util/ast.rkt register-kind-file)
;; ============================================================
;; 评审 1 D 组: 原先十几处各写一份并以 else 兜底, pn 落进 GPR (.save pn8 生成 str x8)。
;; 现在各处从 register-kind-file 取, 种类之外报错。

(require rackunit
         rackunit/text-ui
         "../parser/util/ast.rkt"
         "../pipeline/util/regalloc/types.rkt"
         "../semantic/util/use-def.rkt")

(define (reg kind id) (ast-reg kind id #f #f #f #f no-srcloc))

(define register-kind-tests
  (test-suite
   "寄存器种类"

   (test-case "每个种类的寄存器堆"
     (for ([k '(x w)]) (check-eq? (register-kind-file k) 'gpr (~a k)))
     (for ([k '(v q d s h b z)]) (check-eq? (register-kind-file k) 'fpr (~a k)))
     (for ([k '(p pn)]) (check-eq? (register-kind-file k) 'predicate (~a k))))

   (test-case "种类之外报错, 不落进某个寄存器堆"
     (check-exn exn:fail:contract? (lambda () (register-kind-file 'za)))
     (check-exn exn:fail:contract? (lambda () (register-kind-file 'xmm))))

   (test-case "reg-id: 同一寄存器的各个视图归一, pn 与 p 同号同类"
     (check-equal? (ast-reg->reg-id (reg 'pn 8)) (ast-reg->reg-id (reg 'p 8)))
     (check-eq? (reg-id-class (ast-reg->reg-id (reg 'pn 8))) 'predicate)
     (check-equal? (ast-reg->reg-id (reg 'w 3)) (ast-reg->reg-id (reg 'x 3)))
     (check-equal? (ast-reg->reg-id (reg 'z 5)) (ast-reg->reg-id (reg 'd 5)))
     (check-equal? (reg-ref->reg-id (reg-ref 'pn 9 'direct)) (ast-reg->reg-id (reg 'p 9)))
     ;; sp/zr 是物理 31 号
     (check-false (reg-id-virtual? (ast-reg->reg-id (reg 'x 'sp))))
     (check-true (reg-id-virtual? (ast-reg->reg-id (reg 'x 'tmp)))))))

(module+ test
  (void (run-tests register-kind-tests)))
