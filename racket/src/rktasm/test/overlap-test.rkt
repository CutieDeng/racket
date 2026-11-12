#lang racket
(require "../driver/wiring.rkt")   ; 装配组件的接口 (docs/design-structure.md §5)

;; 寄存器重叠 (grammar/util/reg-relations.rkt, 校验与分配器共用): GNU 前端 + 校验对每条写法的收/拒。
;; 拒 = ARM ARM 的 CONSTRAINED UNPREDICTABLE; 注 clang 的为 clang 21 (-mcpu=apple-m4)
;; 也拒, 注 ARM 的为 clang 收而 ARM ARM 同样不可预测 (LDIAPP/STILP 为 clang
;; -march=armv9.2-a+rcpc3)。

(require rackunit
         "../parser/component/frontend.rkt")

(define (rejected? text)
  (define r (parse-string (string-append ".asmp.function f abi=naked export\nf:\n  " text
                                         "\n  ret\n.asmp.end_function\n")
                          #:source 'overlap-test #:syntax 'gnu #:validate? #t))
  (> (parse-results-error-count r) 0))

(for ([c (list
          ;; 独占存储: 状态寄存器与数据、基址相同 (clang)
          '("stxr w1, x1, [x0]" #t) '("stxr w0, x1, [x0]" #t) '("stlxrb w1, w1, [x0]" #t)
          '("stxp w1, x1, x2, [x0]" #t) '("stxp w2, x1, x2, [x0]" #t) '("stlxp w0, x1, x2, [x0]" #t)
          '("stlxr w2, x1, [x0]" #f) '("stlxp w3, x1, x2, [x0]" #f) '("stxr w1, x1, [sp]" #t)
          ;; 成对加载 Rt == Rt2
          '("ldp x1, x1, [x0]" #t) '("ldpsw x1, x1, [x0]" #t) '("ldp q1, q1, [x0]" #t)     ; clang
          '("ldxp x1, x1, [x0]" #t) '("ldaxp x3, x3, [x0]" #t) '("ldnp x1, x1, [x0]" #t)   ; ARM
          '("ldp x1, x1, [x0, #16]!" #t) '("ldpsw x1, x1, [x0, #16]!" #t)                  ; ARM
          '("ldp x1, x2, [x0]" #f) '("stp x1, x1, [x0]" #f) '("stnp x1, x1, [x0]" #f)
          ;; 回写的基址与数据相同 (clang); SP 基址、SIMD 数据、无回写不算
          '("ldr x0, [x0], #8" #t) '("ldr x0, [x0, #8]!" #t) '("ldrb w0, [x0], #1" #t)
          '("str x0, [x0], #8" #t) '("ldp x0, x1, [x0], #16" #t) '("stp x0, x1, [x0, #16]!" #t)
          '("ldraa x0, [x0, #8]!" #t) '("ldpsw x0, x1, [x0], #8" #t) '("ldpsw x1, x0, [x0], #8" #t)  ; ARM
          ;; LDAPR 后变址、STLR 前变址 (FEAT_LRCPC3; ARM)
          '("ldapr x0, [x0], #8" #t) '("stlr w0, [x0, #-4]!" #t) '("ldapr x0, [x1], #8" #f) '("stlr w1, [x0, #-4]!" #f)
          '("ldapr x0, [sp], #8" #f)
          '("ldr x1, [x0, #8]" #f) '("ldr x0, [x0, #8]" #f) '("ldraa x0, [x0, #8]" #f)
          '("ldr x0, [sp], #8" #f) '("ldr q0, [x0], #16" #f) '("ldp x1, x2, [x0], #16" #f)
          ;; STGP 的解码没有回写重叠的条款 (clang 也收); 按指令组选编码前被拒
          '("stgp x0, x1, [x0, #16]!" #f) '("stgp x0, x1, [x1], #16" #f) '("stg x0, [x0, #16]!" #f)
          ;; LDIAPP/STILP 的解码同 LDP/STP (ARM)
          '("ldiapp x0, x0, [x1]" #t) '("ldiapp w0, w0, [x1]" #t) '("ldiapp x0, x1, [x0], #16" #t)
          '("ldiapp w0, w1, [x1], #8" #t) '("stilp x0, x1, [x0, #-16]!" #t) '("stilp x0, x1, [x1, #-16]!" #t)
          '("ldiapp x0, x1, [x0]" #f) '("stilp x0, x1, [x0]" #f) '("ldiapp x0, x1, [x2], #16" #f)
          '("stilp x0, x0, [x1]" #f))])
  (check-equal? (rejected? (car c)) (cadr c) (car c)))
