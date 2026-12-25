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
;;   上下文字段的绑定: 只能是通用寄存器、一个函数里不重叠 (semantic/util/apply-contexts.rkt)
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
;; 上下文字段的绑定
;; ------------------------------------------------------------

;; 跨函数的字段流动分析已整件去掉 (docs/abi-contract.md 第 6、9 节), 它那一组用例随之删掉。
;; 这两条不靠流动分析, 在这棵树上仍然成立, 所以留下:
;;   第一条是反向保护 (手写保存恢复、import 上下文的被调方不得被误拒);
;;   第二条是字段绑定本身的检查 (通用寄存器、一个函数里不重叠), 这棵树修好的那一项。
(define ctx ".context c (scope library) a=x0 r=x9 k=x19")
;; import 上下文的导出函数: 保存 k, 参数与返回值就是字段 a
(define (family-top . body)
  (fn "f" "export (context c)" "  .save x.k, fp, lr" body "  .restore x.k, fp, lr" "  ret"))

(define context-field-tests
  (test-suite
   "上下文字段的绑定"

   (test-case "被调方保存并恢复字段的寄存器, 或 import 上下文: 接受"
     (check-runs (main-x19 83) ctx (raw "h" "" "  .save x9" "  mov x9, #5" "  add x0, x0, x9" "  .restore x9" "  ret")
                 (family-top "  mov x.r, #77" "  bl h" "  add x.a, x.a, x.r"))
     (check-runs (main-x19 81) ctx (fn "h" "(context c)" "  add x.v, x.a, #1" "  mul x.a, x.v, x.v" "  ret")
                 (family-top "  mov x.r, #77" "  bl h" "  add x.a, x.a, x.r"))
     (check-runs (main-x19 10) ctx (fn "h" "(context c)" "  add x.r, x.r, x.a" "  ret")
                 (family-top "  mov x.k, #10" "  mov x.r, #0" "1:" "  bl h" "  subs x.k, x.k, #1" "  b.ne 1b" "  mov x.a, x.r")))

   (test-case "字段只能是通用寄存器, 一个函数里不能重叠"
     (for ([r (in-list '("d5" "v8" "z5" "p1"))])
       (check-rejected #rx"上下文字段只支持通用寄存器" (format ".context b f=~a" r)
                       (fn "f" "export (context b)" "  mov x0, #1" "  ret")))
     (check-rejected #rx"字段 '[ab]' 与 '[ab]' 是同一个物理寄存器 x9" ".context c1 a=x9" ".context c2 b=x9"
                     (fn "f" "export (context c1 c2)" "  mov x.a, #1" "  mov x.b, #2" "  add x0, x.a, x.b" "  ret"))
     (check-runs (main-1 6) ".context c1 a=x9" ".context c2 a=x9 b=x10"
                 (fn "f" "export (context c1 c2, in: x.p, out: x.q)" "  mov x.a, #5" "  add x.q, x.a, x.p" "  ret")))))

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
  (test-suite "默认拒绝" contract-tests symbol-tests binding-tests context-field-tests emit-tests))

(module+ test
  (check-equal? (run-tests default-deny-tests) 0 "default-deny-tests failures"))

(module+ main
  (void (run-tests default-deny-tests)))
