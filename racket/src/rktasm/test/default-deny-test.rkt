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
;; 原先静默汇编成错误代码的写法: 现在是错误 (能确定错的) 或警告 (可疑而可以是对的), 或已改正
;;   契约: 尾调用、比平台多承诺的寄存器 (pipeline/util/regalloc/contract-check.rkt)
;;   符号: .call 的目标与 .inline 展开体里的符号遇到同名标号 (semantic/util/inline.rkt)
;;   绑定: 同名不同宽的形参、绑到同一个寄存器的出参 (call-bindings.rkt, schedule.rkt, inline.rkt)
;;   上下文字段在函数之间的流动 (pipeline/util/regalloc/context-flow.rkt)
;;   以调用结束的块 (codegen/util/emit.rkt)
;; ============================================================

(define-runtime-path abi-config-source "../config/abi.rktd")

(define (lines . xs) (string-append (string-join (flatten xs) "\n") "\n"))
(define (fn name sig . body) (list (format ".function ~a ~a" name sig) "entry:" body ".end"))
(define (raw name attrs . body) (list (format ".asmp.function ~a ~a" name attrs) (format "~a:" name) body ".asmp.end_function"))
(define (template name sig . body) (list (format ".inline-function ~a ~a" name sig) body ".end"))

;; -> (values 退出码 消息 输出文本或 #f)
(define (assemble source #:syntax [syntax 'apple] #:sched? [sched? #f] #:candidates [candidates '()])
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
                                       [default-abi 'aapcs64]
                                       [scheduler-all? sched?]
                                       [ipa-callconv-candidate-abis candidates])))))
     (values code (get-output-string msgs) (and (file-exists? out) (file->string out))))))

(define (check-rejected rx #:syntax [syntax 'apple] . source)
  (define text (lines source))
  (define-values (code msgs _out) (assemble text #:syntax syntax))
  (check-not-equal? code 0 text)
  (check-true (regexp-match? rx msgs) (string-append text msgs)))

;; warning: 正则 | #f (不许有警告)
(define (check-messages text msgs warning)
  (if warning
      (check-true (regexp-match? warning msgs) (string-append text msgs))
      (check-false (regexp-match? #rx"警告" msgs) (string-append text msgs))))

(define (check-ok #:warning [warning #f] #:syntax [syntax 'apple] . source)
  (define text (lines source))
  (define-values (code msgs out) (assemble text #:syntax syntax))
  (check-equal? code 0 (string-append text msgs))
  (check-messages text msgs warning)
  (when out (check-true (clang-accepts? out #:apple? (eq? syntax 'apple)) out)))

;; 本机运行: C 主程序返回 0 为通过
(define (check-runs main #:warning [warning #f] #:sched? [sched? #f] #:candidates [candidates '()] . source)
  (define text (lines source))
  (cond
    [(not (and (native-aarch64?) (find-executable-path "clang"))) (skip-native "default-deny")]
    [else
     (define-values (code msgs out) (assemble text #:syntax native-asm-syntax #:sched? sched? #:candidates candidates))
     (check-equal? code 0 (string-append text msgs))
     (check-messages text msgs warning)
     (when (eqv? code 0)
       (call-with-temp-dir
        (lambda (dir)
          (define s (build-path dir "o.s"))
          (define c (build-path dir "h.c"))
          (define exe (build-path dir "t"))
          (write-text s out)
          (write-text c main)
          (check-true (system* (find-executable-path "clang") "-O1" s c "-o" exe) "link")
          (check-true (system* exe) (string-append text out)))))]))

(define (main-1 want [arg 1]) (format "long f(long);\nint main(){return f(~a)!=~aL;}\n" arg want))
(define (main-2 want) (format "long f(long,long);\nint main(){return f(3,67)!=~aL;}\n" want))
;; 结果, 与 C 调用者放在 x19 的值
(define (main-x19 want)
  (format "long f(long);\nint main(){register long s asm(\"x19\")=11; asm volatile(\"\":\"+r\"(s)); long r=f(1); asm volatile(\"\":\"+r\"(s)); return !(r==~aL && s==11);}\n"
          want))

(define g+100 (fn "g" "(in: x.v, out: x.o)" "  add x.o, x.v, #100" "  ret"))

;; ------------------------------------------------------------
;; 契约
;; ------------------------------------------------------------

(define naked (raw "h" "abi=naked" "  mov x19, #5" "  mov x20, #6" "  add x0, x0, #1" "  ret"))
(define not-kept #rx"尾调用 h: 被调方的契约不保住 x19-x29, v8-v15")
;; g 写 x4: 平台契约允许, tinyclob 要保住
(define g-x4 (fn "g" "(in: x.v, out: x.o)" "  mov x4, #77" "  add x.o, x.v, #100" "  ret"))
(define t-tail (fn "t" "(in: x.v, out: x.o)" "  add x0, x.v, #1" "  b g"))
(define (call-with-abi callee hint)
  (fn "f" "export (in: x.a, x.b, out: x.r)" "  .save all" "  mul x.k, x.a, x.b"
      (format "  .call ~a ~a (x.v=x.a, x.o=x.o)" callee hint)
      "  add x.r, x.k, x.o" "  .restore all" "  ret"))
;; 实参已在 fieldadd 的槽里: --ipa-callconv-candidates 会选它
(define (planned-caller . before-call)
  (fn "f" "export (in: x.a, x.b, out: x.r)" "  .save all" "  mul x.k, x.a, x.b" before-call
      "  mov x0, x.a" "  mov x1, #1" "  mov x2, #1" "  mov x3, #1" "  mov x8, #5"
      "  .call g (x.a=x0, x.b=x1, x.c=x2, x.d=x3, x.e=x8, x.o=x12)"
      "  add x.r, x.k, x12" "  .restore all" "  ret"))
(define sum5 "(in: x.a, x.b, x.c, x.d, x.e, out: x.o)")

(define contract-tests
  (test-suite
   "契约"

   (test-case "尾调用到保住得更少的函数: 错误, 与 .save 无关"
     (check-rejected not-kept naked (fn "f" "export (in: x.a, out: x.r)" "  b h"))
     (check-rejected not-kept naked (fn "f" "export (in: x.a, out: x.r)" "  .save fp, lr" "  .restore fp, lr" "  b h"))
     (check-rejected not-kept naked (fn "f" "export (in: x.a, out: x.r)" "  .save all" "  .restore all" "  b h"))
     (check-rejected not-kept #:syntax 'gnu naked (raw "f" "export" "  cbnz x0, h" "  ret"))
     (check-rejected not-kept ".asmp.extern h abi=naked" (raw "f" "export" "  b h")))

   (test-case "尾调用: 契约相同、目标不返回、自己不承诺的不报"
     (check-ok naked (raw "f" "export abi=naked" "  b h"))
     (check-ok (raw "h" "" "  ret") (raw "f" "export" "  b h"))
     (check-ok (raw "h" "abi=naked noreturn" "  mov x19, #5" "  brk #1") (raw "f" "export" "  b h"))
     (check-ok ".asmp.extern h abi=naked noreturn" (raw "f" "export" "  b h"))
     (check-runs (main-x19 2) naked (raw "f" "export" "  .save all" "  bl h" "  .restore all" "  ret")))

   (test-case "间接尾调用按平台契约"
     (check-rejected #rx"间接尾调用.*不保住 x4-x15" (fn "t" "export abi=tinyclob (in: x.v, out: x.o)" "  mov x0, x.v" "  br x3"))
     (check-ok (fn "t" "export (in: x.v)" "  mov x0, x.v" "  br x3")))

   (test-case "函数里有取地址的标号: br 仍按尾调用查"
     (define take-h '("  adrp x16, h" "  add x16, x16, :lo12:h"))
     ;; 一个跳转表不让别的 br 免查
     (check-rejected #rx"间接尾调用 \\(br; 函数里有取地址的标号, 跳转表与尾调用分不出; 可以到取了地址的 h\\): 被调方的契约不保住 x19-x29"
                     naked (raw "f" "export" "  adr x9, Lt" "  br x9" "Lt:" take-h "  br x16"))
     (check-rejected #rx"跳转表与尾调用分不出.*不保住 x4-x15"
                     (raw "t" "export abi=tinyclob" "  adr x9, Lt" "  br x9" "Lt:" "  ret"))
     ;; 平台契约的函数里的跳转表
     (check-runs (main-1 8 1)
                 (raw "f" "export" "  adr x9, L1" "  cbz x0, 1f" "  adr x9, L2" "1:" "  br x9"
                      "L1:" "  mov x0, #7" "  ret" "L2:" "  mov x0, #8" "  ret")))

   (test-case "间接转移可以到取了地址的保住得更少的函数: 错误"
     (define take-h '("  adrp x16, h" "  add x16, x16, :lo12:h"))
     (check-rejected #rx"间接尾调用 \\(br; 可以到取了地址的 h\\): 被调方的契约不保住 x19-x29"
                     naked (raw "f" "export" take-h "  br x16"))
     (check-rejected #rx"函数 f 的间接调用按平台契约汇编, 而构建里取了地址的 h 不保住 x19-x29"
                     naked (fn "f" "export (in: x.a, out: x.r)" "  .save all" take-h "  blr x16" "  mov x.r, x0" "  .restore all" "  ret"))
     ;; 地址只在数据里
     (check-rejected #rx"取了地址的 h 不保住"
                     naked (fn "f" "export (in: x.a, out: x.r)" "  .save all" "  adrp x16, tab" "  ldr x16, [x16, :lo12:tab]"
                               "  blr x16" "  mov x.r, x0" "  .restore all" "  ret")
                     ".data" ".p2align 3" "tab: .quad h")
     ;; 直接调用不算取地址; 取了地址的函数按平台契约
     (check-runs (main-x19 2) naked (raw "f" "export" "  .save all" "  bl h" "  .restore all" "  ret"))
     (check-runs (main-x19 2) (raw "h" "" "  add x0, x0, #1" "  ret")
                 (raw "f" "export" "  .save all" take-h "  blr x16" "  .restore all" "  ret"))
     ;; 取了地址的函数不返回: 回不到 blr 之后
     (check-ok (raw "panic" "abi=naked noreturn" "  mov x19, #1" "  brk #0")
               (raw "getpanic" "export" "  adrp x0, panic" "  add x0, x0, :lo12:panic" "  ret")
               (raw "callcb" "export" "  .save all" "  blr x0" "  .restore all" "  ret")))

   (test-case ".call abi= 的副本兑现不了承诺: 错误, 说出源码里的函数名"
     (check-rejected #rx"函数 t \\(按 abi=tinyclob 做的调用约定副本\\) 尾调用 g: 被调方的契约不保住 x4-x15"
                     g-x4 t-tail (call-with-abi "t" "abi=tinyclob"))
     (check-rejected #rx"函数 g \\(按 abi=tinyclob 做的调用约定副本\\) 的契约 \\(abi=tinyclob\\) 要保住 x4, "
                     g-x4 (call-with-abi "g" "abi=tinyclob"))
     (check-runs (main-2 305) g-x4 t-tail (call-with-abi "t" ""))
     (check-runs (main-2 304) g-x4 (call-with-abi "g" ""))
     ;; 副本的函数体按原函数的契约写: 从帧里装载 x4 不是恢复
     (define g-load-x4
       (fn "g" "(in: x.v, out: x.o)" "  str x.v, [sp, #-16]!" "  ldr x4, [sp]" "  add x.o, x4, #100" "  add sp, sp, #16" "  ret"))
     (check-rejected #rx"函数 g \\(按 abi=tinyclob 做的调用约定副本\\) 的契约 \\(abi=tinyclob\\) 要保住 x4, "
                     g-load-x4 (call-with-abi "g" "abi=tinyclob"))
     (check-runs (main-2 304) #:warning #rx"直接写入 sp" g-load-x4 (call-with-abi "g" "")))

   (test-case "函数自己声明的契约: 手写的指令与调用"
     (check-rejected #rx"函数 g 的契约 \\(abi=tinyclob\\) 要保住 x4," (raw "g" "abi=tinyclob export" "  mov x4, #1" "  ret"))
     (check-runs (main-2 304)
                 (fn "g" "abi=tinyclob (in: x.v, out: x.o)" "  .save all" "  mov x4, #77" "  add x.o, x.v, #100" "  .restore all" "  ret")
                 (call-with-abi "g" ""))
     ;; 手工存取: 认不出装载的是不是入口的值, 警告
     (check-runs (main-2 304) #:warning #rx"函数 'g' 的契约 \\(abi=tinyclob\\) 要保住 x4, 函数体改写了它们, 之后从自己的帧里装载回来"
                 (fn "g" "abi=tinyclob (in: x.v, out: x.o)" "  str x4, [sp, #-16]!" "  mov x4, #77" "  add x.o, x.v, #100" "  ldr x4, [sp], #16" "  ret")
                 (call-with-abi "g" "")))

   (test-case "规划器不选被调函数兑现不了的契约"
     (check-runs (main-2 209) #:candidates '(fieldadd)
                 (fn "g" sum5 "  mov x4, #77" "  add x.o, x.a, x.e" "  ret") (planned-caller))
     (check-runs (main-2 209) #:candidates '(fieldadd)
                 (fn "g" sum5 "  add x.o, x.a, x.e" "  ret") (planned-caller)))

   (test-case "规划器只改 .call: 手写的 bl 仍到原来的函数"
     (check-runs (main-1 1108 3) #:candidates '(fieldadd)
                 (fn "g" sum5 "  add x.o, x.a, x.e" "  ret")
                 (raw "f" "export" "  .save all" "  mov x1, #1" "  mov x2, #1" "  mov x3, #1" "  mov x8, #5"
                      "  .call g (x.a=x0, x.b=x1, x.c=x2, x.d=x3, x.e=x8, x.o=x12)" "  mov x20, x12"
                      "  mov x0, #100" "  mov x4, #1000" "  mov x8, #9" "  bl g" "  add x0, x5, x20" "  .restore all" "  ret")))

   (test-case "没有 .save 而改写 callee-saved: 没有读过原值的警告"
     (check-ok #:warning #rx"函数 'f' 改写了 callee-saved 寄存器 x19 " (raw "f" "export" "  mov x19, #1" "  ret"))
     (check-ok #:warning #rx"函数 'f' 改写了 callee-saved 寄存器 v8 " (raw "f" "export" "  movi v8.16b, #1" "  ret"))
     (check-ok (raw "f" "export" "  mov x9, x19" "  mov x19, #1" "  mov x19, x9" "  ret"))
     (check-ok (raw "f" "export" "  .save all" "  mov x19, #1" "  .restore all" "  ret"))
     (check-ok (raw "f" "export abi=naked" "  mov x19, #1" "  ret")))))

;; ------------------------------------------------------------
;; 符号与标号
;; ------------------------------------------------------------

(define helper (raw "helper" "export" "  add x0, x0, #100" "  ret"))
(define t-bl (template "t" "(in: x.v, out: x.o)" "  mov x0, x.v" "  bl helper" "  mov x.o, x0" "  .return"))
(define t-data (template "t" "(in: x.v, out: x.o)" "  adrp x.p, tab" "  add x.p, x.p, :lo12:tab" "  ldr x.o, [x.p]" "  .return"))
(define tab-data '(".data" ".p2align 3" "tab: .quad 9"))
(define t-data-elf (template "t" "(in: x.v, out: x.o)" "  ldr x.p, =tab" "  ldr x.o, [x.p]" "  .return"))
(define (use-template name label)
  (raw "f" "export" "  .save all" "  mov x.a, x0" (format "  .inline ~a (x.v=x.a, x.o=x.r)" name) "  mov x0, x.r"
       "  .restore all" (format "  cbz x0, ~a" label) "  ret" (format "~a:" label) "  mov x0, #7" "  ret"))
(define (captured what name in) (pregexp (format "~a '~a' 指函数之外的定义, 而函数 ~a 里有同名的标号" what name in)))

(define symbol-tests
  (test-suite
   "符号与同名的标号"

   (test-case ".call 的目标"
     (define (caller label)
       (raw "f" "export" "  .save all" "  mov x.a, x0" "  .call g (x.v=x.a, x.o=x.r)" "  mov x0, x.r" "  .restore all"
            (format "  cbz x0, ~a" label) "  ret" (format "~a:" label) "  mov x0, #7" "  ret"))
     (check-rejected (captured "调用的目标" "g" "f") g+100 (caller "g"))
     (check-runs (main-1 101) g+100 (caller "g2")))

   (test-case ".inline 展开体里的符号: 调用、取地址、字面量"
     (check-rejected (captured "展开体里的符号" "helper" "f") helper t-bl (use-template "t" "helper"))
     (check-rejected (captured "展开体里的符号" "tab" "f") t-data (use-template "t" "tab") tab-data)
     (check-rejected (captured "展开体里的符号" "tab" "f") #:syntax 'gnu t-data-elf (use-template "t" "tab") tab-data)
     (check-runs (main-1 101) helper t-bl (use-template "t" "other"))
     (check-runs (main-1 9) t-data (use-template "t" "other") tab-data))

   (test-case "嵌套: 中间模板的标号, 最外层函数的标号"
     (define (middle label)
       (template "m" "(in: x.v, out: x.o)" (format "  cbz x.v, ~a" label) "  .inline t (x.v=x.v, x.o=x.o)" "  .return"
                 (format "~a:" label) "  mov x.o, #7" "  .return"))
     (check-rejected (captured "展开体里的符号" "tab" "m") t-data (middle "tab") (use-template "m" "other") tab-data)
     (check-rejected (captured "展开体里的符号" "tab" "f") t-data (middle "other") (use-template "m" "tab") tab-data)
     (check-runs (main-1 9) t-data (middle "other") (use-template "m" "other") tab-data))

   (test-case "模板自己定义的标号、函数自己的名字: 不冲突"
     (check-runs (main-1 101)
                 (template "t" "(in: x.v, out: x.o)" "  cbz x.v, other" "  add x.o, x.v, #100" "  .return" "other:" "  mov x.o, #0" "  .return")
                 (use-template "t" "other"))
     (check-runs "void f(long*,long);\nint main(){long a=0;f(&a,5);return a!=5;}\n"
                 ".function f export (in: x.p, x.n)" "f:" "  .save all" "  cbz x.n, 1f" "  sub x.b, x.n, #1"
                 "  .call f (x.p=x.p, x.n=x.b)" "  ldr x.t, [x.p]" "  add x.t, x.t, #1" "  str x.t, [x.p]"
                 "1:" "  .restore all" "  ret" ".end"))

   (test-case "函数名的标号写在指令之后: 错误"
     (check-rejected #rx"标号 'g' 与函数同名, 只能写在函数开头"
                     ".function g export (in: x.p, x.n)" "entry:" "  .save all" "  cbz x.n, g" "  sub x.m, x.n, #1"
                     "  .call g (x.p=x.p, x.n=x.m)" "  ldr x.t, [x.p]" "  add x.t, x.t, #1" "  str x.t, [x.p]"
                     "  .restore all" "  ret" "g:" "  mov x.t, #100" "  str x.t, [x.p]" "  .restore all" "  ret" ".end")
     (check-rejected #rx"标号 'g' 与函数同名, 只能写在函数开头"
                     ".asmp.function g export" "start:" "  cbz x0, g" "  ret" "g:" "  mov x0, #7" "  ret" ".asmp.end_function")
     (check-ok (raw "g" "export" "  add x0, x0, #1" "  ret")))

   (test-case "一个函数里同名的标号定义两次: 错误"
     (check-rejected #rx"标号 'a' 在同一个函数里定义了两次"
                     (raw "f" "export" "  cbz x0, a" "a:" "  mov x0, #7" "  ret" "a:" "  mov x0, #8" "  ret")))))

;; ------------------------------------------------------------
;; 绑定
;; ------------------------------------------------------------

(define binding-tests
  (test-suite
   ".call / .inline 的绑定"

   (test-case "同名不同宽的形参, out: 在前: 调度不越过 .call"
     (define src
       (list (fn "g" "(out: x.v, in: w.v)" "  add x.v, x.v, #100" "  ret")
             (fn "f" "export (in: x.a, x.b, out: x.r)" "  .save all" "  mov x.q, #0" "  mul x.k, x.a, x.b" "  .call g (w.v=x.k, x.v=x.q)"
                 "  mul x.r, x.q, x.b" "  mul x.r, x.r, x.b" "  mul x.r, x.r, x.b" "  mul x.r, x.r, x.b" "  .restore all" "  ret")))
     (define main "long f(long,long);\nint main(){return f(3,2)!=1696;}\n")
     (check-runs main src)
     (check-runs main #:sched? #t src))

   (test-case "选了 variant 的 .call: 调度按展开出的函数的签名"
     ;; variant 的方式与原函数相反; 原先调度按原函数的签名, 出参的使用排到 .call 之前
     (define src
       (list (fn "h" "(in: x.a, out: x.o)" "  add x.o, x.a, #1" "  ret")
             (list ".function h.v variant-of=h version=v (out: x.a, in: x.o)" "entry:" "  add x.a, x.o, #100" "  ret" ".end")
             (fn "f" "export (in: x.a, x.b, out: x.r)" "  .save all" "  mov x.q, #5" "  mov x.p, #0" "  mul x.k, x.a, x.b"
                 "  .call h variant=v (x.a=x.p, x.o=x.q)" "  mul x.r, x.p, x.b" "  mul x.r, x.r, x.b" "  mul x.r, x.r, x.b"
                 "  mul x.r, x.r, x.b" "  add x.r, x.r, x.k" "  .restore all" "  ret")))
     (define main "long f(long,long);\nint main(){return f(3,2)!=1686;}\n")
     (check-runs main src)
     (check-runs main #:sched? #t src))

   (test-case "出参绑到同一个寄存器: 后写的留下"
     (define two (fn "g" "(out: x.p, out: x.q)" "  mov x.p, #1" "  mov x.q, #2" "  ret"))
     (for* ([form (in-list '(".call" ".inline"))] [r (in-list '("x0" "x1" "x9" "x.z"))])
       (check-runs "long f(void);\nint main(){return f()!=2;}\n" two
                   (fn "f" "export (out: x.r)" "  .save all" (format "  ~a g (x.p=~a, x.q=~a)" form r r)
                       (format "  mov x.r, ~a" r) "  .restore all" "  ret"))))))

;; ------------------------------------------------------------
;; 上下文字段
;; ------------------------------------------------------------

(define ctx ".context c (scope library) a=x0 r=x9 k=x19")
;; import 上下文的导出函数: 保存 k, 参数与返回值就是字段 a
(define (family-top . body)
  (fn "f" "export (context c)" "  .save x.k, fp, lr" body "  .restore x.k, fp, lr" "  ret"))
;; 没有 import 上下文, 同时活跃的虚拟寄存器多到占用 x9
(define wide
  (fn "w" "(inout: x.v)" (for/list ([i 14]) (format "  add x.t~a, x.v, #~a" i i)) "  mov x.v, #0"
      (for/list ([i 14]) (format "  add x.v, x.v, x.t~a" i)) "  ret"))

(define context-tests
  (test-suite
   "上下文字段在函数之间的流动"

   (test-case "写 callee-saved 字段的函数用 .save all: 值被恢复掉"
     (define (writer save)
       (fn "w" "(context c)" (format "  .save ~a" save) "  add x.k, x.a, #1000" (format "  .restore ~a" save) "  ret"))
     (check-rejected #rx"函数 f 读上下文字段 'k' \\(x19\\), 而函数 w 写了这个字段, 又由 .restore all 恢复成入口的值"
                     ctx (writer "all") (family-top "  bl w" "  mov x.a, x.k"))
     (check-runs (main-x19 1001) ctx (writer "fp, lr") (family-top "  bl w" "  mov x.a, x.k"))
     ;; 调用者自己也写过: 可以是要自己的值
     (check-runs (main-x19 7) #:warning #rx"这里读到的是调用 w 之前的值"
                 ctx (writer "all") (family-top "  mov x.k, #7" "  bl w" "  mov x.a, x.k"))
     ;; 族内的中间函数只读这个字段, .save all 也存它, 写的是它调用的函数
     (check-ok #:warning #rx"函数 m 调用的函数写了这个字段, 又由 m 的 .restore all 恢复成入口的值"
               ctx (writer "fp, lr") (fn "m" "(context c)" "  .save all" "  bl w" "  add x.a, x.a, x.k" "  .restore all" "  ret")
               (family-top "  mov x.k, #7" "  bl m" "  mov x.a, x.k"))
     ;; 中间隔着没有 import 上下文的函数, 它自己也用 x19
     (check-ok #:warning #rx"函数 m 调用的函数写了这个字段, 又由 m 的 .restore all 恢复成入口的值"
               ctx (writer "fp, lr") (raw "m" "" "  .save all" "  mov x19, #3" "  bl w" "  add x0, x0, x19" "  .restore all" "  ret")
               (family-top "  mov x.k, #7" "  bl m" "  mov x.a, x.k")))

   (test-case "没有 import 上下文的函数里分配器占用字段的寄存器: 错误"
     (define rx #rx"函数 f 读上下文字段 'r' \\(x9\\), 而函数 w 没有 import 含这个字段的上下文, 分配器把它的虚拟寄存器分到了 x9")
     (define use '("  add x.a, x.a, x.r"))
     (check-rejected rx ctx wide (family-top "  mov x.r, #77" "  bl w" use))
     ;; 隔一层族内函数; 隔一层尾调用
     (check-rejected rx ctx wide (fn "m" "(context c)" "  .save fp, lr" "  bl w" "  .restore fp, lr" "  ret")
                     (family-top "  mov x.r, #77" "  bl m" use))
     (check-rejected rx ctx wide (raw "m" "" "  b w") (family-top "  mov x.r, #77" "  bl m" use))
     ;; 读者是之后调用的族内函数
     (check-rejected #rx"函数 f 调用的 u 读上下文字段 'r'" ctx wide (fn "u" "(context c)" "  add x.a, x.a, x.r" "  ret")
                     (family-top "  mov x.r, #77" "  bl w" "  bl u"))
     ;; 字段在调用之后不读; 调用之后重新写
     (check-runs (main-x19 105) ctx wide (family-top "  mov x.r, #77" "  bl w"))
     (check-runs (main-x19 110) ctx wide (family-top "  mov x.r, #77" "  bl w" "  mov x.r, #5" use)))

   (test-case "被调方保存并恢复字段的寄存器, 或 import 上下文: 接受"
     (check-runs (main-x19 83) ctx (raw "h" "" "  .save x9" "  mov x9, #5" "  add x0, x0, x9" "  .restore x9" "  ret")
                 (family-top "  mov x.r, #77" "  bl h" "  add x.a, x.a, x.r"))
     (check-runs (main-x19 81) ctx (fn "h" "(context c)" "  add x.v, x.a, #1" "  mul x.a, x.v, x.v" "  ret")
                 (family-top "  mov x.r, #77" "  bl h" "  add x.a, x.a, x.r"))
     (check-runs (main-x19 10) ctx (fn "h" "(context c)" "  add x.r, x.r, x.a" "  ret")
                 (family-top "  mov x.k, #10" "  mov x.r, #0" "1:" "  bl h" "  subs x.k, x.k, #1" "  b.ne 1b" "  mov x.a, x.r")))

   (test-case "分不出是不是有意的: 警告"
     (define hand9 #rx"函数 h 没有 import 含这个字段的上下文, 手写的指令写了 x9")
     (check-ok #:warning hand9
               ctx (raw "h" "" "  mov x9, #5" "  ret") (family-top "  mov x.r, #77" "  bl h" "  add x.a, x.a, x.r"))
     ;; 从帧里装载进字段的寄存器而这条路径上没有存过它: 装载的不是入口的值, 与别的写同样警告
     (check-ok #:warning hand9
               ctx (raw "h" "" "  ldr x9, [sp]" "  ret") (family-top "  mov x.r, #77" "  bl h" "  add x.a, x.a, x.r"))
     (check-ok #:warning hand9
               ctx (raw "h" "" "  .save all" "  str x10, [sp, #8]" "  ldr x9, [sp, #8]" "  .restore all" "  ret")
               (family-top "  mov x.r, #77" "  bl h" "  add x.a, x.a, x.r"))
     ;; 存过再装载回来: 算恢复, 不报
     (check-runs (main-x19 83) ctx
                 (fn "h" "(inout: x.v)" "  .save all" "  .frame 0" "  .local s, 8" "  str x9, [local.s]" "  mov x9, #5"
                     "  add x.v, x.v, x9" "  ldr x9, [local.s]" "  .restore all" "  ret")
                 (family-top "  mov x.r, #77" "  bl h" "  add x.a, x.a, x.r"))
     (check-ok #:warning #rx"ext 按它的调用约定可以改写 x9"
               ".asmp.extern ext" ctx (family-top "  mov x.r, #77" "  bl ext" "  add x.a, x.a, x.r"))
     ;; 外部函数的返回值落在字段上: 就是要读它
     (check-ok ".asmp.extern ext" ctx (family-top "  bl ext" "  add x.a, x.a, #1"))
     (check-ok #:warning #rx"函数 'f' 用了 d.r, 而 'r' 是它 import 的上下文的字段"
               ctx (fn "f" "export (context c)" "  fmov d.r, #2.0" "  fmov x.a, d.r" "  ret")))

   (test-case ".call 的参数槽是字段的寄存器: 之后读字段是错误"
     (check-rejected #rx"处的 .call 把参数或返回值放在 x0"
                     ctx g+100 (family-top "  mov x.p, x.a" "  mov x.a, #77" "  .call g (x.v=x.p, x.o=x.r)" "  add x.a, x.a, x.r"))
     (check-runs (main-x19 178) ctx g+100
                 (family-top "  mov x.p, x.a" "  mov x.k, #77" "  .call g (x.v=x.p, x.o=x.r)" "  add x.a, x.k, x.r"))
     (check-runs (main-x19 101) ctx (fn "g" "(out: x.o)" "  mov x.o, #100" "  ret")
                 (family-top "  .call g (x.o=x.a)" "  add x.a, x.a, #1"))
     ;; 读者把字段直接当 .call 的实参 (同一个寄存器, 没有搬移)
     (define u (fn "u" "(context c)" "  .save fp, lr" "  .call g (x.v=x.a, x.o=x.a)" "  .restore fp, lr" "  ret"))
     (check-rejected #rx"函数 f 调用的 u 读上下文字段 'a' \\(x0\\), 而 .*处的 .call 把参数或返回值放在 x0"
                     ctx g+100 u (family-top "  add x.r, x.a, #5" "  .call g (x.v=x.r, x.o=x.k)" "  bl u" "  add x.a, x.a, x.k"))
     (check-runs (main-x19 207) ctx g+100 u
                 (family-top "  add x.r, x.a, #5" "  .call g (x.v=x.r, x.o=x.k)" "  sub x.a, x.r, #5" "  bl u" "  add x.a, x.a, x.k")))

   (test-case "每一次 .call 展开各算一个调用点: .for 的每一遍, 每次内联"
     (define slot #rx"处的 .call 把参数或返回值放在 x0")
     (define (family-top . body)
       (fn "f" "export (context c)" "  .save x.k, x20, x21, x22, fp, lr" body "  .restore x.k, x20, x21, x22, fp, lr" "  ret"))
     ;; 返回槽是 x0: 第一遍的返回值盖掉字段 a, 第二遍把它当实参
     (define g-ov (fn "g" "(out: x.o, in: x.v)" "  add x.o, x.v, #100" "  ret"))
     (check-rejected slot ctx g-ov
                     (family-top "  mov x.s, #0" ".for i, 0, 2" "  .call g (x.v=x.a, x.o=x.t)" "  add x.s, x.s, x.t" ".endfor"
                                 "  mov x.a, x.s"))
     (check-runs (main-x19 202) ctx g-ov
                 (family-top "  mov x.s, #0" "  mov x.k, x.a" ".for i, 0, 2" "  .call g (x.v=x.k, x.o=x.t)" "  add x.s, x.s, x.t" ".endfor"
                             "  mov x.a, x.s"))
     ;; 参数槽是 x0: 第一遍的参数搬移盖掉字段 a
     (define g2 (fn "g" "(in: x.m, x.n, out: x.o)" "  add x.o, x.m, x.n" "  ret"))
     (check-rejected slot ctx g2
                     (family-top "  add x.k, x.a, #10" ".for i, 0, 2" "  .call g (x.m=x.k, x.n=x.a, x.o=x.p${i})" ".endfor"
                                 "  add x.a, x.p0, x.p1"))
     ;; 内联体里的 .call: 是第一条语句, 同一个函数内联两次
     (define t-first (fn "t" "(in: x.z, out: x.y)" "  .call g (x.v=x.z, x.o=x.y)" "  ret"))
     (check-rejected slot ctx g+100 t-first (family-top "  add x.k, x.a, #10" "  .inline t (x.z=x.k, x.y=x.p)" "  add x.a, x.a, x.p"))
     (check-runs (main-x19 112) ctx g+100 t-first
                 (family-top "  add x.k, x.a, #10" "  mov x.r, x.a" "  .inline t (x.z=x.k, x.y=x.p)" "  add x.a, x.r, x.p"))
     (define t-second (fn "t" "(context c, in: x.z, out: x.y)" "  add x.w, x.z, #0" "  .call g (x.m=x.w, x.n=x.a, x.o=x.y)" "  ret"))
     (check-rejected slot ctx g2 t-second
                     (family-top "  add x.k, x.a, #10" "  .inline t (x.z=x.k, x.y=x.p)" "  .inline t (x.z=x.k, x.y=x.q)" "  add x.a, x.p, x.q")))

   (test-case "内联进来的、没有 import 上下文的函数手写字段的寄存器: 与 .call 同样警告"
     (define t (fn "t" "(in: x.z, out: x.y)" "  add x.y, x.z, #1" "  mov x9, #5" "  add x.y, x.y, x9" "  ret"))
     (define (top form) (family-top "  mov x.r, #100" (format "  ~a t (x.z=x.a, x.y=x.p)" form) "  add x.a, x.r, x.p"))
     (define hand #rx"函数 f 读上下文字段 'r' \\(x9\\), 而函数 t 没有 import 含这个字段的上下文, 手写的指令写了 x9")
     (check-ok #:warning hand ctx t (top ".inline"))
     (check-ok #:warning hand ctx t (top ".call"))
     ;; 它从帧里装载进这个寄存器: 同样
     (define t-load (fn "t" "(in: x.z, out: x.y)" "  add x.y, x.z, #1" "  ldr x9, [sp, #8]" "  add x.y, x.y, x9" "  ret"))
     (check-ok #:warning hand ctx t-load (top ".inline"))
     (check-ok #:warning hand ctx t-load (top ".call"))
     ;; 内联进来的函数 import 的是另一个上下文里同一个寄存器上的字段: 与 .call 同一条警告
     (define t2 (fn "t" "(context c2, in: x.z, out: x.y)" "  add x.y, x.z, #1" "  mov x.q, #5" "  add x.y, x.y, x.q" "  ret"))
     (define other #rx"函数 t 按另一个上下文 c2 的字段写了 x9")
     (check-ok #:warning other ctx ".context c2 (scope library) q=x9" t2 (top ".inline"))
     (check-ok #:warning other ctx ".context c2 (scope library) q=x9" t2 (top ".call"))
     ;; import 了上下文的函数写字段
     (check-runs (main-x19 12) ctx (fn "t" "(context c, in: x.z, out: x.y)" "  add x.y, x.z, #1" "  mov x.r, #5" "  add x.y, x.y, x.r" "  ret")
                 (top ".inline")))

   (test-case ".call 的返回值搬到出参不是读字段; 32 位的槽也是槽"
     (define g-out (fn "g" "(out: x.n1)" "  mov x.n1, #100" "  ret"))
     (check-runs (main-x19 105) ctx g-out (family-top "  mov x.k, #5" "  .call g (x.n1=x.z)" "  add x.a, x.z, x.k"))
     (check-rejected #rx"处的 .call 把参数或返回值放在 x0" ctx g-out
                     (family-top "  mov x.k, #5" "  .call g (x.n1=x.z)" "  add x.a, x.a, x.z"))
     ;; 返回值在 w0: 与 x0 一样按返回值算, 不是没有 import 上下文的函数手写的
     (check-runs (main-x19 101) ctx (fn "g" "(out: w.o)" "  mov w.o, #100" "  ret") (family-top "  bl g" "  add x.a, x.a, #1"))
     ;; 32 位的参数槽就是字段的寄存器, 实参就是字段: 被调方读的是字段
     (define g-w (fn "g" "(in: w.v, out: w.o)" "  add w.o, w.v, #100" "  ret"))
     (define u (fn "u" "(context c)" "  .save fp, lr" "  .call g (w.v=w.a, w.o=w.a)" "  .restore fp, lr" "  ret"))
     (check-rejected #rx"函数 f 调用的 u 读上下文字段 'a' \\(x0\\), 而 .*处的 .call 把参数或返回值放在 x0"
                     ctx g-w u (family-top "  add x.r, x.a, #5" "  .call g (w.v=w.r, w.o=w.k)" "  bl u" "  add x.a, x.a, x.k"))
     (check-runs (main-x19 207) ctx g-w u
                 (family-top "  add x.r, x.a, #5" "  .call g (w.v=w.r, w.o=w.k)" "  sub x.a, x.r, #5" "  bl u" "  add x.a, x.a, x.k")))

   (test-case "x30 上的字段: 调用改写它, 返回按它跳转"
     (define ctx30 ".context t f=x30")
     (define rd (fn "rd" "(context t, out: x.o)" "  add x.o, x.f, #0" "  ret"))
     (check-rejected #rx"函数 f 调用的 rd 读上下文字段 'f' \\(x30\\), 而 .*处的调用把返回地址写进 x30"
                     ctx30 rd (fn "f" "export (context t, in: x.a, out: x.r)" "  .save fp, lr" "  mov x.f, #5" "  .call rd (x.o=x.r)"
                                  "  .restore fp, lr" "  ret"))
     (check-rejected #rx"函数 w 在这里返回 \\(或尾调用\\), 按 x30 跳转, 而 x30 \\(上下文字段 'f'\\) 不是入口的返回地址"
                     ctx30 (fn "w" "(context t)" "  mov x.f, #5" "  ret")
                     (raw "f" "export" "  .save all" "  bl w" "  .restore all" "  ret"))
     ;; 调用之后经字段间接调用: 字段里已是返回地址
     (define k1 (raw "k" "" "  add x0, x0, #1" "  ret"))
     (define (via-field . between)
       (fn "f" "export (context t, in: x.p, out: x.q)" "  .save all" "  adrp x.f, k" "  add x.f, x.f, :lo12:k"
           between "  blr x.f" "  mov x.q, x0" "  .restore all" "  ret"))
     (check-rejected #rx"函数 f 读上下文字段 'f' \\(x30\\), 而 .*处的调用把返回地址写进 x30"
                     ctx30 g+100 k1 (via-field "  .call g (x.v=x.p, x.o=x.s)" "  mov x0, x.s"))
     (check-runs (main-1 2) ctx30 k1 (via-field "  mov x0, x.p"))
     ;; 一个函数里用, .restore 装载回返回地址 (crypto/asm/bn_sqr.asm 的写法)
     (check-runs (main-1 8) ctx30 (fn "f" "export (context t, in: x.p, out: x.q)" "  .save all" "  add x.f, x.p, #3"
                                      "  add x.q, x.f, x.f" "  .restore all" "  ret"))
     ;; x29: 可疑, 警告
     (check-runs (main-x19 5) #:warning #rx"上下文字段 'f' 绑在 x29"
                 ".context p f=x29" (fn "w" "(context p)" "  mov x.f, #5" "  ret") (fn "rd" "(context p, out: x.o)" "  add x.o, x.f, #0" "  ret")
                 (fn "f" "export (in: x.a, out: x.r)" "  .save all" "  bl w" "  .call rd (x.o=x.r)" "  .restore all" "  ret")))

   (test-case "字段只能是通用寄存器, 一个函数里不能重叠"
     (for ([r (in-list '("d5" "v8" "z5" "p1"))])
       (check-rejected #rx"上下文字段只支持通用寄存器" (format ".context b f=~a" r)
                       (fn "f" "export (context b)" "  mov x0, #1" "  ret")))
     (check-rejected #rx"字段 '[ab]' 与 '[ab]' 是同一个物理寄存器 x9" ".context c1 a=x9" ".context c2 b=x9"
                     (fn "f" "export (context c1 c2)" "  mov x.a, #1" "  mov x.b, #2" "  add x0, x.a, x.b" "  ret"))
     (check-runs (main-1 6) ".context c1 a=x9" ".context c2 a=x9 b=x10"
                 (fn "f" "export (context c1 c2, in: x.p, out: x.q)" "  mov x.a, #5" "  add x.q, x.a, x.p" "  ret")))

   (test-case "导出的函数返回时调用链写的 callee-saved 字段没有恢复: 错误"
     (define rx #rx"导出函数 f 返回时 callee-saved 寄存器 x19 \\(上下文字段 'k'\\) 不是入口的值: 已被 w 写成上下文字段 'k' 的值, f 没有恢复它")
     (define w (fn "w" "(context c)" "  add x.k, x.a, #1000" "  mov x.a, x.k" "  ret"))
     (define (top save) (raw "f" "export" (format "  .save ~a" save) "  bl w" (format "  .restore ~a" save) "  ret"))
     (check-rejected rx ctx w (top "fp, lr"))
     (check-rejected rx ctx w (top "all"))
     (check-rejected rx ctx w (raw "f" "export" "  b w"))
     (check-rejected rx ctx w (fn "m" "(context c)" "  .save fp, lr" "  bl w" "  .restore fp, lr" "  ret")
                     (raw "f" "export" "  .save fp, lr" "  bl m" "  .restore fp, lr" "  ret"))
     (check-runs (main-x19 1001) ctx w (top "x19, fp, lr"))
     ;; 手工保存: 存到栈里, 存到另一个寄存器里
     (check-runs (main-x19 1001) #:warning #rx"直接写入 sp" ctx w
                 (raw "f" "export" "  stp x29, x30, [sp, #-32]!" "  str x19, [sp, #16]" "  bl w" "  ldr x19, [sp, #16]" "  ldp x29, x30, [sp], #32" "  ret"))
     (check-runs (main-x19 1001) #:warning #rx"直接写入 sp" ctx w
                 (raw "f" "export" "  stp x29, x30, [sp, #-32]!" "  str x20, [sp, #16]" "  mov x20, x19" "  bl w" "  mov x19, x20"
                      "  ldr x20, [sp, #16]" "  ldp x29, x30, [sp], #32" "  ret"))
     ;; 进程保留的寄存器有意不恢复
     (check-ok ".context c (scope process) a=x0 k=x19" w (top "fp, lr"))
     ;; 写它的函数 import 的是别的上下文 (手写, 或按 process 上下文的字段写): 查的是文件里的 library 字段
     (define (other-writer ctx2 . body) (list ctx2 (fn "g" "(context c2)" body "  ret")))
     (define g-top (fn "f" "export (context c)" "  .save fp, lr" "  bl g" "  .restore fp, lr" "  ret"))
     (check-rejected #rx"导出函数 f 返回时 callee-saved 寄存器 x19 \\(上下文字段 'k'\\) 不是入口的值: 已被 g 写成"
                     ctx (other-writer ".context c2 (scope library) q=x10" "  add x19, x19, #1" "  add x.q, x.q, #1") g-top)
     (check-rejected #rx"导出函数 f 返回时 callee-saved 寄存器 x19 \\(上下文字段 '[km]'\\) 不是入口的值: 已被 g 写成"
                     ctx (other-writer ".context c2 (scope process) m=x19" "  mov x.m, #5") g-top)
     ;; 改写它的不是族内函数: 没有 import 上下文的函数分配到它, 外部函数的契约不保住它, 经地址调用的族内函数
     (define omul2
       (raw "h" "abi=omul2" (for/list ([i 20]) (format "  add x.t~a, x4, #~a" i i)) "  mov x.s, #0"
            (for/list ([i 20]) (format "  add x.s, x.s, x.t~a" i)) "  mov x14, x.s" "  ret"))
     (define (pass-to how) (fn "f" "export (context c)" "  mov x4, x.a" how))
     (define not-entry #rx"导出函数 f 返回时 callee-saved 寄存器 x19 \\(上下文字段 'k'\\) 不是入口的值")
     (define ctx-m ".context c (scope library) a=x0 r=x9 k=x19 m=x20")
     (check-rejected not-entry ctx-m omul2 (pass-to "  b h"))
     (check-rejected #rx"h 里分配器分到这个寄存器的值改写" ctx-m omul2
                     (pass-to '("  .save fp, lr" "  bl h" "  .restore fp, lr" "  ret")))
     (check-rejected #rx"处调用的 h 改写 \\(它的契约不保住 x19\\)" ".asmp.extern h abi=omul2" ctx-m (pass-to "  b h"))
     (check-rejected not-entry ctx w
                     (raw "f" "export" "  .save fp, lr" "  adrp x16, w" "  add x16, x16, :lo12:w" "  blr x16"
                          "  .restore fp, lr" "  ret"))
     ;; 导出函数自己手写字段的寄存器 (它没有 import 上下文): 与 lost-callee-saved 同一级的警告。
     ;; 没有 .context 声明时由 lost-callee-saved 报, 有声明时这个寄存器在 lost-callee-saved 的排除表里
     (define hand-x19 #rx"导出函数 f 返回时 callee-saved 寄存器 x19 不是入口的值: 它自己的手写指令改写了 x19")
     (check-ok #:warning hand-x19 ctx w (raw "f" "export" "  mov x19, #5" "  ret"))
     (check-ok #:warning #rx"函数 'f' 改写了 callee-saved 寄存器 x19 " (raw "f" "export" "  mov x19, #5" "  ret"))
     ;; 从别的槽装载进 x19 不算恢复 (上面的"手工保存"用例是存过再装载回来的对照)
     (check-ok #:warning hand-x19 ctx w
               (raw "f" "export" "  stp x29, x30, [sp, #-32]!" "  mov x9, #7" "  str x9, [sp, #16]" "  ldr x19, [sp, #16]"
                    "  ldp x29, x30, [sp], #32" "  ret")))

   (test-case "x16/x17 上的字段经过到文件之外的调用: 错误"
     (define ctx16 ".context c (scope library) a=x0 r=x16")
     (define reader (fn "u" "(context c)" "  mov x.a, x.r" "  ret"))
     (define (mid callee) (fn "m" "(context c)" "  .save fp, lr" (format "  bl ~a" callee) "  .restore fp, lr" "  ret"))
     (define top (fn "f" "export (context c)" "  .save fp, lr" "  add x.r, x.a, #1000" "  bl m" "  bl u" "  .restore fp, lr" "  ret"))
     (check-rejected #rx"调用的 u 读上下文字段 'r' \\(x16\\), 而 .*处到 ext 的转移离开本文件"
                     ".asmp.extern ext" ctx16 reader (mid "ext") top)
     (check-runs (main-1 1001) (raw "h" "" "  ret") ctx16 reader (mid "h") top)
     ;; ELF: 导出的默认可见性的函数可以被抢占, 经 PLT
     (check-ok #:syntax 'gnu #:warning #rx"PLT 改写 x16、x17" (raw "h" "export" "  ret") ctx16 reader (mid "h") top)
     (check-ok #:syntax 'gnu (raw "h" "export visibility=hidden" "  ret") ctx16 reader (mid "h") top))))

;; ------------------------------------------------------------
;; 输出
;; ------------------------------------------------------------

(define emit-tests
  (test-suite
   "块以调用结束"

   (test-case "调用是块的最后一条, 后继已排在前面: 补跳转"
     (define (src . last)
       (list (raw "k" "" "  add x0, x0, #1" "  ret") (fn "v" "()" "  mov x9, #1" "  ret")
             (raw "f" "export" "  .save all" "  cbz x0, L7" "  cmp x0, #1" "  b.eq L9" "  add x0, x0, #10"
                  "L10:" "  add x0, x0, #100" "  b L8" "L9:" "  add x0, x0, #20" "  b L10"
                  "L7:" last "L8:" "  .restore all" "  ret")))
     (define main "long f(long);\nint main(){return !(f(0)==~a && f(1)==121 && f(2)==112 && f(3)==113);}\n")
     (check-runs (format main 1) (src "  bl k"))
     (check-runs (format main 1) (src "  adrp x3, k" "  add x3, x3, :lo12:k" "  blr x3"))
     (check-runs (format main 0) (src "  .call v ()")))

   (test-case "bl L 紧跟 L: 不是多余的跳转"
     (define-values (code msgs out)
       (assemble (lines (raw "f" "export" "  mov x9, x30" "  bl L" "L:" "  add x0, x0, #1" "  mov x10, x30" "  mov x30, x9" "  ret x10"))))
     (check-equal? code 0 msgs)
     (check-true (regexp-match? #rx"bl Lf[$]L\n" out) out))))

(define default-deny-tests
  (test-suite "默认拒绝" contract-tests symbol-tests binding-tests context-tests emit-tests))

(module+ test
  (check-equal? (run-tests default-deny-tests) 0 "default-deny-tests failures"))

(module+ main
  (void (run-tests default-deny-tests)))
