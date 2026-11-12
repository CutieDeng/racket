#lang racket
(require "../driver/wiring.rkt")   ; 装配组件的接口 (docs/design-structure.md §5)

(require rackunit
         rackunit/text-ui
         "../codegen/component/emit.rkt"
         "../semantic/util/control-flow.rkt"
         "../parser/util/ast.rkt"
         "../parser/util/parser.rkt"
         "../parser/component/gnu-parser.rkt"
         (only-in "../semantic/util/validate.rkt" validate-function)
         racket/pvector)

;; ============================================================
;; 辅助函数
;; ============================================================

(define (parse-items items)
  (for/list ([item (in-list items)])
    (match item
      [(list ': 'function name)
       (ast-directive 'function name '() no-srcloc)]
      [(list ': 'end-function)
       (ast-directive 'end-function #f '() no-srcloc)]
      [(list ': 'label name)
       (ast-directive 'label name '() no-srcloc)]
      [_ (parse-instruction item)])))

(define (compile-to-asm items #:merge-labels? [merge? #f])
  (define cfg (build-cfg (parse-items items) 'test))
  (define fn (cfg-get-function cfg 0))
  (define config
    (struct-copy emit-config apple-emit-config
                 [merge-colocated-labels? merge?]))
  (parameterize ([current-emit-config config])
    (emit-function fn)))

;; ============================================================
;; 测试套件
;; ============================================================

(define gnu-state
  (let-values ([(n s) (parse-gnu-line/state ".asmp.function f export" "t" 1 (make-gnu-state))]) s))

(define (emit-line line)
  (define-values (nodes _s) (parse-gnu-line/state line "t" 2 gnu-state))
  (string-trim (emit-instruction (findf ast-ins? nodes))))

(define emit-tests
  (test-suite
   "Emit 测试"

   (test-suite
    "系统寄存器名翻成结构式"
    ;; 下游汇编器不必认识新名字 (GNU as 2.42 不认 spmevcntr0_el0); 名字不分大小写
    ;; (原先小写名查不到); MSR 立即数形式的 PSTATE 字段不翻 (msr pan, #1 原先若写大写
    ;; 会输出 msr S3_0_C4_C2_3, #1, clang 拒)
    (test-case "mrs/msr 寄存器形式"
      (for ([c (list '("mrs x0, cntvctss_el0" "mrs x0, S3_3_C14_C0_6")
                     '("MRS x2, CNTVCTSS_EL0" "mrs x2, S3_3_C14_C0_6")
                     '("msr tpidr_el0, x1" "msr S3_3_C13_C0_2, x1")
                     '("mrs x3, nzcv" "mrs x3, S3_3_C4_C2_0")
                     '("mrs x6, spmevcntr0_el0" "mrs x6, S2_3_C14_C0_0")
                     '("mrs x7, pmevcntr3_el0" "mrs x7, S3_3_C14_C8_3")
                     '("mrs x4, s3_0_c15_c15_0" "mrs x4, s3_0_c15_c15_0"))])
        (check-equal? (emit-line (car c)) (cadr c) (car c))))
    (test-case "msr 立即数形式 (PSTATE 字段) 不翻"
      (for ([l (list "msr pan, #1" "msr PAN, #0" "msr daifset, #2" "msr spsel, #1")])
        (check-equal? (emit-line l) l l))))

   (test-suite
    "寄存器组"
    ;; 评审 1 R3-9: 列表里的寄存器组原先丢了组宽 ({z0*2.d} 输出 { z0.d })
    (test-case "单独的组与列表里的组都写成区间"
      (check-equal? (emit-instruction (parse-instruction '(ld4 z0*4.B p0 (x0))))
                    "    ld4 { z0.B - z3.B }, p0, [x0]")
      (define in-list
        (ast-ins 'ld1d #f
                 (list (ast-reglist (list (ast-reg 'z 0 2 #f 'd #f no-srcloc)) no-srcloc)
                       (ast-reg 'pn 8 #f #f #f 'z no-srcloc)
                       (ast-mem (ast-reg 'x 0 #f #f #f #f no-srcloc) #f 'offset #f #f no-srcloc))
                 no-srcloc))
      (check-equal? (emit-instruction in-list) "    ld1d { z0.d - z1.d }, pn8/z, [x0]"))
    ;; 评审 2 F-21: z0*4@2 是组 z0-z3 的第 2 个; 原先输出忽略下标写成 z0, 校验按 z2 查
    (test-case "组里选一个写成那一个寄存器"
      (check-equal? (emit-instruction (parse-instruction '(mov z0*4@2.D z1.D))) "    mov z2.D, z1.D"))
    (test-case "虚拟寄存器组在分配前被拒 (分配只给首个寄存器定号)"
      (define cfg (build-cfg (parse-items '((: function g) (: label entry) (ld4 z.vec*4.B p0 (x0)) (ret)))
                             'test))
      (check-exn #rx"虚拟寄存器组 z.vec[*]4"
                 ;; 组检查不受检查项开关控制 (validate.rkt check-virtual-groups), 检查项给空表
                 (lambda () (validate-function (cfg-get-function cfg 0) '())))))

   ;; ----------------------------------------------------------
   ;; 局部标签转换测试
   ;; ----------------------------------------------------------
   (test-suite
    "局部标签转换"

    (test-case "连字符转下划线"
      (define asm (compile-to-asm
                   '((: function test)
                     (: label my-loop)
                     (mov x0 1)
                     (b.ne my-loop)
                     (ret)
                     (: end-function))))
      (check-true (regexp-match? #rx"Ltest\\$my_loop:" asm))
      (check-true (regexp-match? #rx"b\\.ne Ltest\\$my_loop" asm)))

    (test-case "重名冲突加后缀"
      (define asm (compile-to-asm
                   '((: function test)
                     (: label my-loop)
                     (mov x0 1)
                     (b.ne my-loop)
                     (: label my_loop)
                     (mov x0 2)
                     (b.ne my_loop)
                     (ret)
                     (: end-function))))
      (check-true (regexp-match? #rx"Ltest\\$my_loop:" asm))
      (check-true (regexp-match? #rx"Ltest\\$my_loop_1:" asm)))

    (test-case "合法标签名不变"
      (define asm (compile-to-asm
                   '((: function test)
                     (: label valid_name)
                     (mov x0 1)
                     (b.ne valid_name)
                     (ret)
                     (: end-function))))
      (check-true (regexp-match? #rx"Ltest\\$valid_name:" asm))))

   ;; ----------------------------------------------------------
   ;; 标签合并测试
   ;; ----------------------------------------------------------
   (test-suite
    "标签合并"

    (test-case "默认不合并"
      (define asm (compile-to-asm
                   '((: function test)
                     (: label loop)
                     (mov x0 1)
                     (b.ne loop)
                     (ret)
                     (: end-function))
                   #:merge-labels? #f))
      (check-true (regexp-match? #rx"Ltest\\$loop:" asm))
      (check-true (regexp-match? #rx"b\\.ne Ltest\\$loop" asm)))

    (test-case "启用合并"
      (define asm (compile-to-asm
                   '((: function test)
                     (: label loop)
                     (mov x0 1)
                     (b.ne loop)
                     (ret)
                     (: end-function))
                   #:merge-labels? #t))
      (check-false (regexp-match? #rx"Ltest\\$loop:" asm))
      (check-true (regexp-match? #rx"b\\.ne _test" asm)))

    (test-case "非入口块标签不受影响"
      (define asm (compile-to-asm
                   '((: function test)
                     (mov x0 1)
                     (: label middle)
                     (add x0 x0 1)
                     (b.ne middle)
                     (ret)
                     (: end-function))
                   #:merge-labels? #t))
      (check-true (regexp-match? #rx"Ltest\\$middle:" asm))))))

;; ============================================================
;; 执行
;; ============================================================

(module+ main
  (void (run-tests emit-tests)))

(module+ test
  (void (run-tests emit-tests)))
