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
;; 函数的末尾与尾调用
;;   尾调用与出参: 出参不经 ret 不返回 (semantic/util/tail-call-outs.rkt)
;;   .asmp.extern 的属性: noreturn; 不认识的报错 (parser/util/gnu-parser.rkt)
;;   末尾没有指令跟着的标号, 含 .inline 在函数末尾 (semantic/util/control-flow.rkt)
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

;; elf?: 按 ELF 输出 (Mach-O 的条件分支不能到本函数之外)
(define (check-ok source #:warning [rx #f] #:elf? [elf? #f])
  (define-values (code msgs out) (assemble source (if elf? 'gnu 'apple)))
  (check-equal? code 0 (string-append source msgs))
  (if rx
      (check-true (regexp-match? rx msgs) (string-append source msgs))
      (check-false (regexp-match? #rx"警告" msgs) (string-append source msgs)))
  (when out (check-true (clang-accepts? out #:apple? (not elf?)) out))
  out)
(define (check-rejected source rx)
  (define-values (code msgs out) (assemble source))
  (check-not-equal? code 0 source)
  (check-true (regexp-match? rx msgs) (string-append source msgs)))

(define (fn name sig . body) (list (format ".function ~a ~a" name sig) "entry:" body ".end"))
(define g '(".function g (in: x.v, out: x.o)" "entry:" "  add x.o, x.v, #1" "  ret" ".end"))
(define h (fn "h" "(in: x.a, out: x.b)" "  add x.b, x.a, #100" "  ret"))
(define h-void (fn "h" "(in: x.a)" "  mov x9, x.a" "  ret"))
(define h-die (fn "h" "noreturn (in: x.a)" "  brk #1"))
(define call-g (fn "c" "export (in: x.a, out: x.r)" "  .save all" "  .call g (x.v=x.a, x.o=x.r)" "  .restore all" "  ret"))
(define discarded #rx"警告: .*函数 'g' 从这里尾调用, .*处写的出参 x\\.[ou] 没有用")
(define missing-out #rx"函数 'g' 尾调用 'h', 它的调用方从 x[01] 读出参, 而 'h' 不在那里返回值")
(define falls-out #rx"的末尾会落到函数之外: 有分支到末尾的标号")

;; 本机运行: 汇编 source, 与 C 主程序链接, 主程序返回 0 为通过
(define (check-runs name source main)
  (cond
    [(not (and (native-aarch64?) (find-executable-path "clang"))) (skip-native name)]
    [else
     (define-values (code msgs out) (assemble source native-asm-syntax))
     (check-equal? code 0 msgs)
     (call-with-temp-dir
      (lambda (dir)
        (define s (build-path dir "o.s"))
        (define c (build-path dir "h.c"))
        (define exe (build-path dir "t"))
        (write-text s out)
        (write-text c main)
        (check-true (system* (find-executable-path "clang") h-flag s c "-o" exe) "link")
        (check-true (system* exe) name)))]))
(define h-flag "-O1")

(define call-edges-tests
  (test-suite
   "函数的末尾与尾调用"

   ;; ---- 尾调用与出参 ----
   (test-case "写了出参再尾调用: 警告"
     (check-ok (lines h (fn "g" "(in: x.v, out: x.o)" "  add x.o, x.v, #1" "  mov x0, #5" "  b h") call-g)
               #:warning discarded)
     ;; 外部目标、经寄存器的尾调用
     (check-ok (lines ".extern e" (fn "g" "(in: x.v, out: x.o)" "  add x.o, x.v, #1" "  b e") call-g) #:warning discarded)
     (check-ok (lines (fn "g" "(in: x.v, out: x.o)" "  add x.o, x.v, #1" "  br x9") call-g) #:warning discarded)
     ;; inout 的更新; 视图不同的写
     (check-ok (lines ".extern e" (fn "g" "export (inout: x.u)" "  add x.u, x.u, #1" "  b e")) #:warning discarded)
     (check-ok (lines ".extern e" (fn "g" "export (in: x.v, out: x.o)" "  mov w.o, #1" "  b e")) #:warning discarded)
     ;; .call 的出参写进自己的出参
     (check-ok (lines ".extern e" h (fn "g" "export (in: x.v, out: x.o)" "  .save all" "  .call h (x.a=x.v, x.b=x.o)"
                                       "  .restore all" "  b e"))
               #:warning discarded)
     ;; 两条路径都到尾调用
     (check-ok (lines ".extern e" ".extern e2" (fn "g" "export (in: x.v, out: x.o)" "  add x.o, x.v, #1" "  cmp x.v, #0" "  b.eq e" "  b e2"))
               #:elf? #t #:warning discarded))

   (test-case "尾调用转交返回值: 不报"
     (check-ok (lines h (fn "g" "(in: x.v, out: x.o)" "  mov x0, x.v" "  b h") call-g))
     (check-ok (lines ".extern e" (fn "g" "export (inout: x.u)" "  b e")))
     ;; 先算好出参, 不合条件时转交: 值到得了 ret
     (check-ok (lines h (fn "g" "(in: x.v, out: x.o)" "  add x.o, x.v, #1" "  cmp x.v, #0" "  b.mi h" "  ret") call-g) #:elf? #t)
     ;; 出参的值作参数传给目标
     (check-ok (lines h (fn "g" "(in: x.v, out: x.o)" "  add x.o, x.v, #1" "  mov x0, x.o" "  b h") call-g))
     ;; 尾调用之前的写被后面的写盖掉而不到尾调用
     (check-ok (lines h (fn "g" "(in: x.v, out: x.o)" "  cmp x.v, #0" "  b.eq h" "  add x.o, x.v, #1" "  ret") call-g) #:elf? #t)
     ;; 没有出参; 目标不返回
     (check-ok (lines h-void (fn "g" "export (in: x.v)" "  mov x0, x.v" "  b h")))
     (check-ok (lines h-die (fn "g" "export (in: x.v, out: x.o)" "  add x.o, x.v, #1" "  cmp x.v, #0" "  b.eq h" "  ret")) #:elf? #t)
     (check-ok (lines ".asmp.extern e noreturn" (fn "g" "export (in: x.v, out: x.o)" "  add x.o, x.v, #1" "  b e"))))

   (test-case "尾调用的目标不在出参的返回槽返回值: 错误"
     (check-rejected (lines h-void (fn "g" "(in: x.v, out: x.o)" "  mov x0, x.v" "  b h") call-g) missing-out)
     (check-rejected (lines h-void (fn "g" "(in: x.v, out: x.o)" "  add x.o, x.v, #1" "  cmp x.v, #0" "  b.eq h" "  ret") call-g) missing-out)
     ;; 返回槽的类不同
     (check-rejected (lines (fn "h" "(in: x.a, out: d.b)" "  fmov d.b, x.a" "  ret")
                            (fn "g" "export (out: x.o)" "  b h"))
                     missing-out)
     ;; 视图不同而寄存器相同: 接受
     (check-ok (lines (fn "h" "(out: w.b)" "  mov w.b, #1" "  ret") (fn "g" "export (out: x.o)" "  b h"))))

   (test-case "目标经它 import 的上下文字段返回值: 接受; 别的寄存器不算"
     (define src
       (lines ".context st rp=x0 aa=x1 bb=x2"
              ".function mul (context st)" "entry:" "  mul x.rp, x.aa, x.bb" "  ret" ".end"
              ".function top export (context st, in: x.p, x.q, out: x.r)" "entry:" "  mov x.bb, x.q" "  mov x.aa, x.p" "  b mul" ".end"))
     (check-ok src)
     (check-runs "经上下文字段返回 (本机)" src
                 "extern long top(long, long);\nint main(void) { return top(6, 7) == 42 ? 0 : 1; }\n")
     ;; 目标写的字段不是返回槽: 照旧是错误
     (check-rejected (lines ".context st rp=x5 aa=x1" ".function h (context st)" "entry:" "  mov x.rp, x.aa" "  ret" ".end"
                            ".function g export (context st, in: x.p, out: x.r)" "entry:" "  mov x.aa, x.p" "  b h" ".end")
                     missing-out)
     ;; 没有 import 上下文的目标把字段的寄存器当临时寄存器写
     (check-rejected (lines ".context st rp=x0 aa=x1" ".function u (context st)" "entry:" "  mov x.rp, x.aa" "  ret" ".end"
                            ".function h (in: x.v, x.a)" "entry:" "  mov x0, x.a" "  ret" ".end"
                            ".function g export (in: x.p, x.q, out: x.r)" "entry:" "  mov x0, x.p" "  mov x1, x.q" "  b h" ".end")
                     missing-out)
     ;; 目标的契约保住返回槽: 尾调用不读它, 不算
     (check-rejected (lines ".function h abi=tinyclob (inout: x.a, x.b, x.c, x.d)" "entry:" "  add x.a, x.a, #7" "  ret" ".end"
                      ".function g abi=wideargs (inout: x.a, x.b, x.c, x.d, x.e)" "entry:" "  b h" ".end"
                      ".function c export (in: x.p, out: x.r)" "entry:" "  .save all" "  mov x.k1, #1" "  mov x.k2, #2" "  mov x.k3, #3"
                      "  mov x.k5, #50" "  mov x.pp, x.p" "  .call g (x.a=x.pp, x.b=x.k1, x.c=x.k2, x.d=x.k3, x.e=x.k5)"
                      "  add x.r, x.pp, x.k5" "  .restore all" "  ret" ".end")
                     #rx"函数 'g' 尾调用 'h', 它的调用方从 x4 读出参"))

   (test-case "brk、udf 与不返回的调用之后的代码不算"
     (define decl '(".extern e" ".asmp.extern die noreturn"))
     (for ([stop (in-list '("  brk #1" "  udf #0" "  bl die"))])
       (check-ok (lines decl (fn "g" "export (in: x.a, out: x.o)" "  cbz x.a, 1f" "  mov x.o, #1" stop "1:" "  b e")))
       (check-ok (lines decl h-void (fn "g" "export (in: x.a, out: x.o)" "  mov x.o, #1" "  cbz x.a, 1f" "  ret" "1:" stop "  b h"))))
     ;; 值只到尾调用; 经 brk 之后到 ret 的路径不存在
     (for ([stop (in-list '("  brk #1" "  udf #0"))])
       (check-ok (lines decl (fn "g" "export (in: x.a, out: x.o)" "  mov x.o, #1" "  cbnz x.a, 2f" stop
                                 "1:" "  mov x9, #0" "  ret" "2:" "  b e"))
                 #:warning discarded)))

   (test-case "本函数的标号与声明了 noreturn 的外部符号同名: 按本函数的标号"
     (check-rejected (lines ".asmp.extern die noreturn" ".asmp.function f export" "f:" "  cbz x0, 1f" "  ret"
                            "die:" "  add x0, x0, #1" "  ret" "1:" "  bl die" ".asmp.end_function")
                     #rx"末尾会落到函数之外"))

   (test-case "br x30: 提示改用 ret"
     (check-ok (lines (fn "g" "export (in: x.v, out: x.o)" "  add x.o, x.v, #1" "  br x30"))
               #:warning #rx"函数 'g' 从这里返回, .*改用 ret")
     (check-ok (lines (fn "g" "export (in: x.v, out: x.o)" "  add x.o, x.v, #1" "  br x9")) #:warning discarded))

   ;; ---- .asmp.extern ----
   (test-case ".asmp.extern noreturn: 调用之后的代码不算, 函数可以以它结尾, 尾调用不报"
     (check-ok (lines g ".asmp.extern die abi=aapcs64 noreturn"
                      (fn "c" "export (in: x.a, out: x.r)" "  cbz x.a, 1f" "  .call g (x.v=x.a, x.o=x.r)" "  bl die" "1:"
                          "  mov x.r, #0" "  ret")))
     (check-ok (lines g ".asmp.extern die noreturn"
                      (fn "c" "export (in: x.a, out: x.r)" "  .call g (x.v=x.a, x.o=x.r)" "  b die")))
     (check-ok (lines ".asmp.extern die noreturn" (fn "f" "export ()" "  bl die")))
     (check-ok (lines (fn "die" "noreturn ()" "  brk #1") (fn "f" "export ()" "  bl die"))))

   (test-case "没有声明 noreturn 的照旧"
     (for ([decl (in-list '(".asmp.extern e" ".asmp.extern e noreturn=false"))])
       (check-rejected (lines decl (fn "f" "export ()" "  bl e")) #rx"末尾会落到函数之外")
       (check-ok (lines g decl (fn "c" "export (in: x.a, out: x.r)" "  .call g (x.v=x.a, x.o=x.r)" "  b e"))
                 #:warning #rx"目标不返回时写 \\.asmp\\.extern e noreturn")))

   (test-case "定义在本次构建里的函数看定义, 矛盾时警告"
     (define rx #rx"警告: \\.asmp\\.extern h noreturn 没有作用")
     (define h1 (fn "h" "()" "  nop" "  ret"))
     (check-rejected (lines ".asmp.extern h noreturn" h1 (fn "f" "export ()" "  bl h"))
                     #rx"末尾会落到函数之外.*\\.asmp\\.extern h noreturn 没有作用")
     (check-rejected (lines ".asmp.extern h noreturn" h (fn "f" "export (in: x.a, out: x.r)" "  .call h (x.a=x.a, x.b=x.r)" "  ret"))
                     #rx"从这里返回不到调用方")
     (check-ok (lines ".asmp.extern h noreturn" h1) #:warning rx)
     (check-ok (lines ".asmp.extern h noreturn" (fn "h" "noreturn ()" "  brk #1"))))

   (test-case ".asmp.extern 的属性: 不认识的报错"
     (define f (fn "f" "export ()" "  ret"))
     (for ([attr (in-list '("noretrun" "noreturn=maybe" "abi" "weak" "kind=data" "var=1" "size=8"))])
       (check-rejected (lines (format ".asmp.extern e ~a" attr) f) #rx"\\.asmp\\.extern 的属性不认识"))
     (check-rejected (lines ".asmp.extern e var noreturn" f) #rx"noreturn 只用于函数")
     (for ([attr (in-list '("" "func" "var" "kind=var" "kind=func" "abi=aapcs64" "noreturn, abi=aapcs64"))])
       (check-ok (lines (format ".asmp.extern e ~a" attr) f))))

   ;; ---- 末尾的标号 ----
   (test-case "标号起头的函数以 .inline 或标号结尾, 其后是全局标号: 落入下一个函数"
     (define m (fn "m" "(in: x.v)" "  cbz x.v, 1f" "  mov x9, #1" "  ret" "1:" "  mov x9, #2" "  ret"))
     (define two '(".globl foo" ".globl bar" "foo:"))
     (check-ok (lines m two "  .inline m (x.v=x0)" "bar:" "  add x0, x0, x9" "  ret"))
     (check-ok (lines two "  cbz x0, 1f" "  mov x0, #5" "1:" "bar:" "  add x0, x0, #1" "  ret"))
     (check-ok (lines two "  cbz x0, 1f" "  mov x0, #5" "1:" "  .align 4" "bar:" "  add x0, x0, #1" "  ret"))
     (check-runs "foo 落入 bar (本机)"
                 (lines m two "  .inline m (x.v=x0)" "bar:" "  add x0, x0, x9" "  ret")
                 "extern long foo(long);\nint main(void) { return foo(0) == 2 && foo(7) == 8 ? 0 : 1; }\n"))

   (test-case "模板的末尾是标号"
     (define t (fn "t" "(inout: x.v)" "  cbz x.v, 1f" "  add x.v, x.v, #1" "1:"))
     (define src (lines t (fn "f" "export (in: x.a, out: x.r)" "  mov x.r, x.a" "  .inline t (x.v=x.r)" "  ret")))
     (check-ok src)
     (check-runs "模板末尾的标号 (本机)" src
                 "extern long f(long);\nint main(void) { return f(0) == 0 && f(7) == 8 ? 0 : 1; }\n"))

   (test-case "声明的函数经末尾的标号落出去: 错误"
     (check-rejected (lines (fn "m" "()" "  nop" "  ret") (fn "f" "export ()" "  .inline m ()")) falls-out)
     (check-rejected (lines (fn "f" "export (in: x.a)" "  cbz x.a, 1f" "  ret" "1:")) falls-out)
     (check-rejected (lines (fn "f" "export (in: x.a)" "  cbz x.a, 1f" "  ret" "1:" "  .align 2")) falls-out)
     ;; 最后一条是不返回的调用, 而中途有分支到末尾的标号
     (check-rejected (lines ".asmp.extern die noreturn" (fn "f" "export (in: x.a)" "  cbz x.a, 2f" "  bl die" "2:")) falls-out)
     (check-rejected (lines (fn "die" "noreturn ()" "  brk #1")
                            (fn "f" "export (in: x.a)" "  cbz x.a, 2f" "  bl die" "2:" "  .align 2"))
                     falls-out)
     (check-rejected (lines ".asmp.extern die noreturn" (fn "m" "(in: x.v)" "  cbnz x.v, 1f" "  ret" "1:" "  bl die")
                            (fn "f" "export (in: x.a)" "  .inline m (x.v=x.a)"))
                     falls-out)
     ;; 没有分支以它为目标的标号不算 (取地址算长度)
     (check-ok (lines (fn "f" "export (out: x.r)" "  adr x.r, Lend" "  ret" "Lend:")))
     (check-ok (lines (fn "f" "export ()" "  ret" "Lend:"))))

   (test-case "经末尾的标号落入下一个函数时 x30 已改写: 警告"
     (define rx #rx"警告: .*函数 'foo' 从这里落入下一个函数时没有带着返回地址")
     (define m (fn "m" "()" "  .call g (x.v=x0, x.o=x0)" "  ret"))
     (check-ok (lines g m ".globl foo" ".globl bar" "foo:" "  .inline m ()" "bar:" "  ret") #:warning rx)
     (check-ok (lines g ".globl foo" ".globl bar" "foo:" "  .call g (x.v=x0, x.o=x0)" "  cbz x0, 1f" "  ret x9"
                      "1:" "  .align 2" "bar:" "  ret")
               #:warning rx))))

(module+ test
  (check-equal? (run-tests call-edges-tests) 0 "call-edges-tests failures"))

(module+ main
  (void (run-tests call-edges-tests)))
