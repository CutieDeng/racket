#lang racket
(require "../driver/wiring.rkt")   ; 装配组件的接口 (docs/design-structure.md §5)
(require "support/native.rkt"
         "support/clang.rkt")

(require rackunit
         rackunit/text-ui
         racket/file
         racket/runtime-path)

(require (only-in "../assembler/component/assemble.rkt"
                  run-assembler as-options default-as-options))

;; ============================================================
;; .call 的返回一侧
;;   出参: 每种返回指令 (ret、ret Xn、retaa、retab ...) 之前都搬进返回槽 (semantic/util/inline.rkt)
;;   返回地址: 有 .call 的函数返回时 x30 须是调用方的 (pipeline/util/regalloc/return-address.rkt)
;;   实参的视图: 按形参的 (adapt-bound-reg); 不同类的寄存器不能绑定
;; ============================================================

(define-runtime-path abi-config-source "../config/abi.rktd")

(define (lines . xs) (string-append (string-join (flatten xs) "\n") "\n"))

;; -> (values 退出码 消息 输出文本或 #f)
(define (assemble source [syntax 'apple])
  (call-with-temp-dir
   (lambda (dir)
     (define src (build-path dir "in.asm"))
     (define out (build-path dir "out.s"))
     (write-text src source)
     (define msgs (open-output-string))
     (define code
       (parameterize ([current-output-port msgs] [current-error-port msgs])
         (with-handlers ([exn:fail? (lambda (e) (write-string (exn-message e) msgs) 1)])
           (run-assembler (list src)
                          (struct-copy as-options default-as-options
                                       [input-syntax 'gnu]
                                       [asm-syntax syntax]
                                       [output-file out]
                                       [skip-redundant-mov? #t]
                                       [abi-config abi-config-source]
                                       [default-abi 'aapcs64])))))
     (values code (get-output-string msgs) (and (file-exists? out) (file->string out))))))

;; 函数 name 的指令行
(define (instructions-of text name)
  (define all (string-split text "\n"))
  (define from (member (format "_~a:" name) all))
  (check-not-false from (format "没有 _~a:\n~a" name text))
  (for/list ([l (in-list (cdr (or from '(""))))]
             #:break (regexp-match? #rx"^_[^$]*:$" l)
             #:when (regexp-match? #rx"^ +[a-z]" l))
    (string-trim l)))

(define (check-ok source)
  (define-values (code msgs out) (assemble source))
  (check-equal? code 0 (string-append source msgs))
  (check-false (regexp-match? #rx"x30 已被" msgs) (string-append source msgs))
  out)
(define (check-rejected source rx)
  (define-values (code msgs out) (assemble source))
  (check-not-equal? code 0 source)
  (check-true (regexp-match? rx msgs) (string-append source msgs)))

(define g '(".function g (in: x.v, out: x.o)" "entry:" "  add x.o, x.v, #1" "  ret" ".end"))
(define (caller . body) (list ".function c export (in: x.a, out: x.r)" "entry:" body ".end"))
(define call-g "  .call g (x.v=x.a, x.o=x.r)")
(define saved-caller (caller "  .save all" call-g "  .restore all" "  ret"))
(define lost #rx"从这里返回不到调用方: x30 已被 .*处的调用 .* 改写")
(define lost-tail #rx"从这里尾调用时没有带着返回地址: x30 已被 .* 改写")

(define managed-call-return-tests
  (test-suite
   ".call 的返回一侧"

   ;; ---- 出参 ----
   ;; 原先只有 ret 之前有返回 move: retab 的函数写 x0, 调用方读 x1
   (for ([exit (in-list '("retaa" "retab" "ret x9" "ret x.l"))])
     (test-case (format "~a 之前出参搬进返回槽" exit)
       (define out
         (check-ok (lines ".function g (in: x.v, out: x.o)" "entry:" "  mov x9, x30" "  mov x.l, x30"
                          "  add x.o, x.v, #1" "  mov x10, #100" (string-append "  " exit) ".end"
                          saved-caller)))
       (define after-bl (cadr (member "bl _g" (instructions-of out "c"))))
       (define slot (cadr (or (regexp-match #px"^mov x\\d+, (x\\d+)$" after-bl) (list #f after-bl))))
       (check-not-false (for/or ([l (in-list (instructions-of out "g"))])
                          (regexp-match? (pregexp (format "^(add|mov) ~a, " slot)) l))
                        (format "g 没有写返回槽 ~a:\n~a" slot out))))

   (test-case ".restore 紧接 retaa: 返回 move 在 .restore 之前"
     (define ins
       (instructions-of
        (check-ok (lines ".function g (in: x.v, out: x.o)" "entry:" "  paciasp" "  .save all"
                         "  mov x19, x.v" "  add x.o, x19, #1" "  .restore all" "  retaa" ".end" saved-caller))
        "g"))
     (check-not-false (member "retaa" (or (member "add x1, x19, #1" ins) '())) (format "~s" ins)))

   (test-case "返回地址在出参的返回槽里: 报错"
     (check-rejected (lines ".function g (in: x.v, out: x.o)" "entry:" "  mov x1, x30" "  add x.o, x.v, #1"
                            "  ret x1" ".end" saved-caller)
                     #rx"读 x1, 而它是出参 x.o 的返回槽")
     (check-rejected (lines ".function g (in: x.v, out: x.o)" "entry:" "  add x.o, x.v, #1" "  mov x1, #4"
                            "  retaasppcr x1" ".end" saved-caller)
                     #rx"读 x1, 而它是出参 x.o 的返回槽"))

   ;; ---- 返回地址 ----
   (for ([c (in-list
             (list
              (list "没有保存" call-g "  ret")
              (list "只有一条路径上有调用" "  mov x.r, #0" "  cbz x.a, 1f" call-g "1:" "  ret")
              (list "循环里的调用" "  mov x.r, x.a" "1:" "  cbz x.r, 2f" "  .call g (x.v=x.r, x.o=x.r)" "  b 1b" "2:" "  ret")
              (list "调用之后才 .save" call-g "  .save all" "  .call g (x.v=x.r, x.o=x.r)" "  .restore all" "  ret")
              (list ".restore 之后又调用" "  .save all" call-g "  .restore all" "  .call g (x.v=x.r, x.o=x.r)" "  ret")
              (list "autiasp 不恢复 x30" call-g "  autiasp" "  ret")
              (list "retaa" call-g "  retaa")
              (list "br x30" call-g "  br x30")
              (list "写虚拟寄存器 x.lr 不恢复 x30" call-g "  mov x.lr, #5" "  add x.r, x.r, x.lr" "  ret")))])
     (test-case (format "返回时 x30 已被 .call 改写: ~a" (car c))
       (check-rejected (lines g (apply caller (cdr c))) lost)))

   (test-case "内联进来的 .call 也算"
     (define m '(".function m (in: x.p, out: x.q)" "entry:" "  .call g (x.v=x.p, x.o=x.q)" "  ret" ".end"))
     (check-rejected (lines g m (caller "  .inline m (x.p=x.a, x.q=x.r)" "  ret")) lost)
     ;; m 只被内联, 不输出; c 自己保存了
     (check-ok (lines g m (caller "  .save all" "  .inline m (x.p=x.a, x.q=x.r)" "  .restore all" "  ret"))))

   (for ([c (in-list
             (list
              (list ".save all" "  .save all" call-g "  .restore all" "  ret")
              (list ".save fp, lr" "  .save fp, lr" call-g "  .restore fp, lr" "  ret")
              (list "手写帧记录" "  stp x29, x30, [sp, #-16]!" "  mov x29, sp" call-g "  ldp x29, x30, [sp], #16" "  ret")
              (list "只在有调用的路径上保存" "  cbz x.a, 1f" "  .save all" call-g "  .restore all" "  ret"
                    "1:" "  mov x.r, #0" "  ret")
              (list "不返回" call-g "  brk #1")
              ;; 复审: brk、udf 在函数中间, 其后的块在控制流图上是它的后继
              (list "brk 之后另有返回" "  cbz x.a, 1f" call-g "  brk #1" "1:" "  mov x.r, #7" "  ret")
              (list "udf 之后另有返回" "  cbz x.a, 1f" call-g "  udf #0" "1:" "  mov x.r, #7" "  ret")
              ;; 复审: 名为 lr 的虚拟寄存器不是 x30
              (list "br 到虚拟寄存器 x.lr" "  .save all" "  mov fp, sp" "  adr x.lr, 1f" call-g "  br x.lr"
                    "1:" "  .restore all" "  ret")))])
     (test-case (format "返回地址还在: ~a" (car c))
       (check-ok (lines g (apply caller (cdr c))))))

   (test-case "调用 noreturn 的函数之后的代码不算"
     (define h '(".function h noreturn (in: x.z)" "entry:" "  brk #1" ".end"))
     (check-ok (lines h (caller "  mov x.r, #1" "  cbnz x.a, 1f" "  ret" "1:" "  mov x.r, #2" "  .call h (x.z=x.a)" "  mov x.r, #3" "  ret"))))

   (test-case "尾调用: 目标返回时报错, 不返回时照常, 不知道时警告"
     (define (src h . attrs)
       (lines ".extern ext" g h (caller "  mov x0, x.a" call-g "  b h")))
     (check-rejected (src '(".function h (in: x.z, out: x.y)" "entry:" "  add x.y, x.z, #1" "  ret" ".end")) lost-tail)
     (check-ok (src '(".function h noreturn (in: x.z)" "entry:" "  brk #1" ".end")))
     (define-values (code msgs out) (assemble (lines ".extern ext" g (caller call-g "  b ext"))))
     (check-equal? code 0 msgs)
     (check-true (regexp-match? #rx"警告: .*x30 已被 .* 改写" msgs) msgs))

   (test-case "函数内子程序从它的标号另算"
     (define (src . sub)
       (lines g ".function c export ()" "entry:" "  .save all" "  bl Lsub" "  .restore all" "  ret" "Lsub:" sub ".end"))
     (check-rejected (src "  mov x9, x0" "  .call g (x.v=x9, x.o=x0)" "  ret") lost)
     (check-ok (src "  mov x9, x30" "  .call g (x.v=x0, x.o=x0)" "  mov x30, x9" "  ret")))

   (test-case "标号起头的函数落入下一个函数: 警告"
     (define-values (code msgs out)
       (assemble (lines g ".globl foo" ".globl bar" "foo:" "  .call g (x.v=x0, x.o=x0)"
                        "bar:" "  add x0, x0, #1" "  ret")))
     (check-equal? code 0 msgs)
     (check-true (regexp-match? #rx"警告: .*函数 'foo' 从这里落入下一个函数时没有带着返回地址" msgs) msgs))

   ;; 跳转表的一项里调用之后不保存就返回: 不经 br 的边也查得出, 与函数里有没有 blr 无关
   (for ([callback (in-list '(() ("  blr x1")))])
     (test-case (format "跳转表的一项里的 .call ~a" callback)
       (check-rejected (lines g ".asmp.function c export" "c:" "  .save all" callback "  .restore all"
                              "  and x0, x0, #1" "  adr x10, 1f" "  add x10, x10, x0, lsl #2" "  br x10"
                              "1:" "  b 2f" "  b 3f" "2:" "  mov x0, #1" "  ret"
                              "3:" "  .call g (x.v=x0, x.o=x0)" "  ret" ".asmp.end_function")
                       lost)))

   (test-case "改写了的 x30 只有经 br 才带得到的返回: 警告"
     (define-values (code msgs out)
       (assemble (lines g ".asmp.function c export frame=raw" "c:" "  .save all" "  .call g (x.v=x0, x.o=x0)"
                        "  adr x9, Lsub" "  blr x9" "  adr x10, 1f" "  br x10" "1:" "  .restore all" "  ret"
                        "Lsub:" "  add x0, x0, #1" "  ret" ".asmp.end_function")))
     (check-equal? code 0 msgs)
     (check-true (regexp-match? #rx"警告: .*x30 已被 .* 改写" msgs) msgs))

   (test-case "只有手写 bl 的函数不查"
     (check-ok (lines ".extern ext" (caller "  mov x0, x.a" "  bl ext" "  mov x.r, x0" "  ret"))))

   ;; ---- 实参的视图 ----
   ;; 原先按实参的种类: s.u=d8 写出 fmov d0, s8 / fmov d8, s0, 汇编器不收
   (for* ([op (in-list '(".call" ".inline"))]
          [mode (in-list '("in" "out" "inout"))])
     (test-case (format "~a 的 ~a: 形参与实参的 FPR 视图任意组合" op mode)
       (for* ([f (in-list '(s d q v z))] [a (in-list '(s8 d8 q8 v8 z8))])
         (define src
           (lines (format ".function g (~a: ~a.u)" mode f) "entry:"
                  (if (equal? mode "in") "  nop" (if (eq? f 'z) "  dup z.u.d, #1" "  movi v.u.16b, #1"))
                  "  ret" ".end"
                  (caller "  .save all" "  fmov d8, x.a" (format "  ~a g (~a.u=~a)" op f a)
                          "  fmov x.r, d8" "  .restore all" "  ret")))
         (check-true (clang-accepts? (check-ok src) #:apple? #t) src))))

   (for* ([op (in-list '(".call" ".inline"))]
          [p (in-list '((x d8) (w s.k) (d x9) (q x.a) (p x9) (x p1)))])
     (test-case (format "~a 的形参 ~a.u 与实参 ~a 不同类: 报错" op (car p) (cadr p))
       (check-rejected (lines (format ".function g (in: ~a.u)" (car p)) "entry:" "  nop" "  ret" ".end"
                              (caller "  .save all" "  mov x.r, #0" (format "  ~a g (~a.u=~a)" op (car p) (cadr p))
                                      "  .restore all" "  ret"))
                       #rx"不是同一类寄存器")))

   ;; ---- 本机运行 ----
   (test-case "retab 返回的函数的出参 (本机)"
     (cond
       [(not (and (native-aarch64?) (find-executable-path "clang")))
        (skip-native "native retab test")]
       [else
        (define-values (code msgs out)
          (assemble (lines ".function g (in: x.v, out: x.o)" "entry:" "  pacibsp" "  add x.o, x.v, #1"
                           "  mov x9, #100" "  retab" ".end"
                           (caller "  .save all" "  .call g (x.v=x.a, x.o=x9)" "  add x.r, x9, #1" "  .restore all" "  ret"))
                    native-asm-syntax))
        (check-equal? code 0 msgs)
        (define missing (native-missing-caps out))
        (if (pair? missing)
            (skip-native (format "native retab test: 本机没有 (~a)" (string-join missing ", ")))
            (call-with-temp-dir
             (lambda (dir)
               (define s (build-path dir "o.s"))
               (define h (build-path dir "h.c"))
               (define exe (build-path dir "t"))
               (write-text s out)
               (write-text h "extern unsigned long c(unsigned long);\nint main(void) { return c(40) == 42 ? 0 : 1; }\n")
               (check-true (system* (find-executable-path "clang") "-march=armv8.3-a" h s "-o" exe) "link")
               (check-true (system* exe) "c(40) 应为 42"))))]))))

(module+ test
  (check-equal? (run-tests managed-call-return-tests) 0 "managed-call-return-tests failures"))

(module+ main
  (void (run-tests managed-call-return-tests)))
