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
         "../semantic/util/use-def.rkt"
         racket/pvector
         (only-in "../pipeline/util/regalloc/rewriter.rkt" compute-spill-slots)
         (only-in "../pipeline/util/regalloc/allocator.rkt" spill-slot-size)
         (only-in "../pipeline/util/regalloc/save-load.rkt" resolve-to-reg-keys)
         (only-in "../pipeline/util/pipeline.rkt" debug-ref-byte-size))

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
     (check-true (reg-id-virtual? (ast-reg->reg-id (reg 'x 'tmp)))))

   ;; 评审 3 S-12: e86beeec47、51326d54de 标为 REFACTOR, 改了这几处行为而没有测试
   (test-case "谓词的 reg-id 名字是 p (原先转储写 ?)"
     (check-equal? (format-reg-id (reg-id 'predicate 16 3 #f)) "p3")
     (check-equal? (format-reg-id (reg-id 'predicate 16 'k #t)) "p.k"))
   (test-case "定长溢出槽按规范宽度, 其他宽度报错 (原先 else 8)"
     (define slots (compute-spill-slots (pvector (make-virtual-gpr 'a) (make-virtual-fpr 'b))))
     (check-equal? (for/list ([s (in-pvector slots)]) (spill-slot-size s)) '(8 16))
     (check-exn #rx"不能放进定长溢出槽" (lambda () (compute-spill-slots (pvector (reg-id 'gpr 7 'c #t))))))
   (test-case "调试信息的字节数: z、p 视图记 8 (原先 z 记 16)"
     (check-equal? (debug-ref-byte-size (reg-ref 'z 5 'direct)) 8)
     (check-equal? (debug-ref-byte-size (reg-ref 'q 5 'direct)) 16)
     (check-equal? (debug-ref-byte-size (reg-ref 'w 5 'direct)) 4))
   (test-case "save-load 的寄存器列表里有虚拟寄存器是内部错误 (应已由 virtual-saves 降成复制)"
     (check-exn #rx"应已降成复制" (lambda () (resolve-to-reg-keys (list (reg 'x 'tmp)) #f #f))))
   ;; 评审 3 S-7(b)
   (test-case "gpr-kind? 由 register-kind-file 推出"
     (for ([k '(x w)]) (check-true (gpr-kind? k) (~a k)))
     (for ([k '(v q d s h b z p pn za xmm)]) (check-false (gpr-kind? k) (~a k))))))

(module+ test
  (void (run-tests register-kind-tests)))
