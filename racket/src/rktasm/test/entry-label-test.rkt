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
;; 带签名的函数的入口标号 (semantic/util/entry-labels.rkt、inline.rkt insert-after-entry-prefix):
;;   跳回入口标号的循环, 形参的搬移只在进入函数时执行一次; 分不出循环与重新调用的报错
;; 没有指令的标号函数 (文件末尾的 .globl f_end; f_end:; pipeline/util/regalloc/loop-analysis.rkt)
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
;; 运行 exe, 最多 20 秒 (搬移放错位置时循环不停): 到时结束它, 算失败
(define (exits-0? exe)
  (define-values (p out in err) (subprocess (current-output-port) #f (current-error-port) exe))
  (close-output-port in)
  (unless (sync/timeout 20 p) (subprocess-kill p #t) (subprocess-wait p))
  (eqv? 0 (subprocess-status p)))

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
        (check-true (exits-0? exe) name)))]))
(define h-flag "-O1")

(define reenter #rx"分不出是循环 .* 还是重新调用本函数")

(define entry-label-tests
  (test-suite "带签名的函数的入口标号"

   (test-case "跳回 entry 的循环: 搬移在标号之前, 只执行一次"
     (define src (lines (fn "g" "export (inout: x.a, in: x.n)" "  add x.a, x.a, #1" "  sub x.n, x.n, #1" "  cbnz x.n, entry" "  ret")))
     (check-ok src)
     (check-runs "inout 累加" src
                 "extern long g(long, long);\nint main(void) { return g(100, 7) == 107 ? 0 : 1; }\n"))

   (test-case "任何名字、任何跳转写法, 相邻的标号"
     (for ([jump (in-list '("  cbnz x.n, top" "  subs xzr, x.n, #0\n  b.ne top" "  tbz x.n, #63, top" "  cbz x.n, 1f\n  b top\n1:"))])
       (define src (lines ".function g export (inout: x.a, in: x.n)" "entry:" "top:" "  add x.a, x.a, #2" "  sub x.n, x.n, #1"
                          (if (regexp-match? #rx"tbz" jump) "  sub x.m, x.n, #1\n  tbz x.m, #63, top" jump) "  ret" ".end"))
       (check-ok src)
       (check-runs jump src "extern long g(long, long);\nint main(void) { return g(1, 5) == 11 ? 0 : 1; }\n")))

   (test-case ".save 之后的循环标号, 循环里有 .call"
     (define src
       (lines (fn "k" "(in: x.v, out: x.o)" "  add x.o, x.v, #1" "  ret")
              (fn "g" "export (in: x.a, x.n, out: x.r)" "  .save all" "loop:" "  .call k (x.v=x.a, x.o=x.a)" "  sub x.n, x.n, #1"
                  "  cbnz x.n, loop" "  mov x.r, x.a" "  .restore all" "  ret")))
     (check-ok src)
     (check-runs ".save + .call" src "extern long g(long, long);\nint main(void) { return g(10, 6) == 16 ? 0 : 1; }\n"))

   (test-case "寄存器压力大、有溢出的循环"
     (define ns (range 26))
     (define src
       (lines ".function g export (in: x.p, x.n, out: x.r)" "entry:" "  .save all" "loop:"
              (for/list ([i ns]) (format "  ldr x.v~a, [x.p, #~a]" i (* 8 i)))
              (for/list ([i ns]) (format "  add x.v~a, x.v~a, x.v~a" i i (modulo (+ i 1) 26)))
              (for/list ([i ns]) (format "  str x.v~a, [x.p, #~a]" i (* 8 i)))
              "  sub x.n, x.n, #1" "  cbnz x.n, loop" "  ldr x.r, [x.p]" "  .restore all" "  ret" ".end"))
     (check-ok src)
     (check-runs "26 个活跃值" src
                 (string-append "extern long g(long *, long);\nint main(void) { long a[26], b[26]; for (int i = 0; i < 26; i++) a[i] = b[i] = i * i + 1;\n"
                                "for (int k = 0; k < 3; k++) for (int i = 0; i < 26; i++) b[i] += b[(i + 1) % 26];\n"
                                "if (g(a, 3) != b[0]) return 1; for (int i = 0; i < 26; i++) if (a[i] != b[i]) return 2; return 0; }\n")))

   (test-case "浮点形参"
     (define src (lines (fn "g" "export (inout: d.a, in: d.b, x.n)" "  fadd d.a, d.a, d.b" "  sub x.n, x.n, #1" "  cbnz x.n, entry" "  ret")))
     (check-ok src)
     (check-runs "浮点" src "extern double g(double, double, long);\nint main(void) { return g(1.0, 0.5, 4) == 3.0 ? 0 : 1; }\n"))

   (test-case "函数开头的 .inline 里跳回模板的入口"
     (define src
       (lines ".inline-function m (inout: x.a, in: x.n)" "entry:" "  add x.a, x.a, #3" "  sub x.n, x.n, #1" "  cbnz x.n, entry" "  ret" ".end"
              (fn "g" "export (inout: x.a, in: x.n)" "  .inline m (x.a=x.a, x.n=x.n)" "  ret")
              ".inline-function w ()" "entry:" "  ldaxr w9, [x10]" "  stlxr w11, w9, [x10]" "  cbnz w11, entry" "  ret" ".end"
              (fn "h" "export (in: x.p, x.v)" "  .inline w ()" "  str x.v, [x.p]" "  ret")))
     (define out (check-ok src))
     (check-runs ".inline" src "extern long g(long, long);\nint main(void) { return g(1, 4) == 13 ? 0 : 1; }\n"))

   (test-case "取了地址的入口标号又被跳转 (含 br): 报错"
     (define both #rx"既被跳转进入又可能被调用进入.*取本函数的地址用函数名 g; 循环另用一个标号")
     ;; 数据里的跳转表; 提示的改法: 表指到 nop 之后的标号
     (define (table label)
       (lines (fn "g" "export (inout: x.a, in: x.n)" "  nop" "loop:" "  add x.a, x.a, #1" "  sub x.n, x.n, #1" "  cmp x.n, #0" "  cset x.i, eq"
                  "  adrp x.t, tab" "  add x.t, x.t, :lo12:tab" "  ldr x.t, [x.t, x.i, lsl #3]" "  br x.t" "done:" "  ret")
              ".data" ".p2align 3" "tab:" (format "  .quad ~a, done" label)))
     (check-rejected (table "entry") both)
     (check-ok (table "loop"))
     (check-runs "br" (table "loop") "extern long g(long, long);\nint main(void) { return g(1, 4) == 5 ? 0 : 1; }\n")
     ;; 数据引用、没有 br, 直接跳转
     (check-rejected (lines (fn "g" "export (in: x.p)" "  ldar x.t, [x.p]" "  cbz x.t, entry" "  ret") ".data" ".p2align 3" "tab:" "  .quad entry") both)
     ;; 传给别的函数作回调, br 是无关的尾调用
     (check-rejected (lines (fn "g" "export (in: x.a, x.p, x.f)" "  cbz x.a, 1f" "  sub x.a, x.a, #1" "  str x.a, [x.p]" "  adr x3, entry"
                                "  br x.f" "1:" "  ret"))
                     both)
     ;; 提示的改法: 用函数名
     (define callback
       (lines (fn "g" "export (in: x.a, x.p, x.f)" "  cbz x.a, 1f" "  sub x.a, x.a, #1" "  ldr x.c, [x.p]" "  add x.c, x.c, #1" "  str x.c, [x.p]"
                  "  mov x0, x.a" "  mov x1, x.p" "  adr x3, g" "  br x.f" "1:" "  ret")))
     (check-ok callback)
     (check-runs "回调" callback
                 (string-append "typedef void (*cb)(long, long *, void *);\nextern void g(long, long *, void *);\nstatic int depth;\n"
                                "static void f(long a, long *p, void *x2, cb self) { if (++depth < 9) self(a, p, (void *)f); }\n"
                                "int main(void) { long n = 0; g(3, &n, (void *)f); return n == 3 ? 0 : 1; }\n"))
     (check-rejected (lines (fn "g" "export (in: x.n, x.p)" "  adr x.t, entry" "  str x.t, [x.p]" "  sub x.n, x.n, #1" "  cbnz x.n, entry" "  ret")) both)
     ;; 只取地址: 搬移仍在标号之后
     (define out (check-ok (lines (fn "g" "export (in: x.n, x.p)" "  adr x.t, entry" "  stp x.t, x.n, [x.p]" "  ret"))))
     (check-true (regexp-match? #rx"_g:\n+Lg\\$entry:" out) out))

   (test-case "调用约定副本: 函数名自己的标号仍是重新调用"
     (define (src abi)
       (lines ".function k (in: x.p, x.n, out: x.r)" "k:" "  ldr x.s, [x.p]" "  cbz x.s, 3f" "  mov x.r, #0" "1:" "  ldr x.t, [x.p], #8"
              "  add x.r, x.r, x.t" "  subs x.n, x.n, #1" "  b.ne 1b" "  cmp x.r, #13" "  b.hs 2f" "  b k" "2:" "  ret" "3:" "  mov x.r, #1" "  ret" ".end"
              (fn "g" "export (in: x.p, x.n, out: x.r)" "  .save all" (format "  .call k ~a (x.p=x.p, x.n=x.n, x.r=x.r)" abi) "  .restore all" "  ret")))
     (for ([abi (in-list '("" "abi=wideargs"))])
       (check-ok (src abi))
       (check-runs (string-append "重新调用 " abi) (src abi)
                   "extern long g(long *, long);\nint main(void) { long a[3] = {6, 4, 3}; return g(a, 3) == 13 ? 0 : 1; }\n"))
     ;; 按提示写的 b 函数名 在副本里照样接受; 报错写源码里的名字
     (define (again . body)
       (lines ".function k (in: x.a, x.n, out: x.r)" "k:" body "  mov x.r, x.a" "  ret" ".end"
              (fn "g" "export (in: x.a, x.n, out: x.r)" "  .save all" "  .call k abi=wideargs (x.a=x.a, x.n=x.n, x.r=x.r)" "  .restore all" "  ret")))
     (check-ok (again "  cbz x.n, 1f" "  sub x1, x.n, #1" "  add x0, x.a, #1" "  b k" "1:"))
     (check-rejected (again "top:" "  sub x1, x.n, #1" "  cbnz x.n, top") #rx"函数 k 跳回入口标号.*改用 b k; 循环")
     ;; x4 只在 omul 副本里是入参槽: 注明是副本
     (define (scratch abi)
       (lines (fn "k" "(in: x.p, x.n, out: x.r)" "  add x4, x.n, #0" "  ldr x.t, [x.p], #8" "  tbz x.t, #0, entry" "  add x.r, x.t, x4" "  ret")
              (fn "g" "export (in: x.p, x.n, out: x.r)" "  .save all" (format "  .call k ~a (x.p=x.p, x.n=x.n, x.r=x.r)" abi) "  .restore all" "  ret")))
     (check-ok (scratch ""))
     (check-rejected (scratch "abi=omul") #rx"函数 k \\(调用约定副本 k.*\\) 跳回入口标号.*改用 b k; 循环"))

   (test-case "bl 到入口标号仍是重新调用: 搬移在标号之后"
     (define src
       (lines ".function g export (in: x.n, x.p)" "entry:" "  stp x29, x30, [sp, #-16]!" "  str x.n, [x.p]" "  cbz x.n, 1f"
                        "  sub x0, x.n, #1" "  add x1, x.p, #8" "  bl entry" "1:" "  ldp x29, x30, [sp], #16" "  ret" ".end"))
     (define out (check-ok src #:warning #rx"直接写入 sp"))
     (check-runs "bl entry" src "long a[5]; extern void g(long, long *);\nint main(void) { g(3, a); return a[0] == 3 && a[1] == 2 && a[2] == 1 && a[3] == 0 ? 0 : 1; }\n")
     (check-true (regexp-match? #rx"_g:\nLg\\$entry:" (regexp-replace* #rx"\n+" out "\n")) out)
     ;; 同一个标号又被跳转
     (check-rejected (lines ".function g export (in: x.n)" "entry:" "  nop" "  bl entry" "  cbnz x.n, entry" "  ret" ".end")
                     #rx"既被跳转进入又可能被调用进入"))

   (test-case "跳回之前手写过入参槽: 报错"
     (define (g* sig . body) (lines (fn "g" (string-append "export " sig) body)))
     (check-rejected (g* "(in: x.n)" "  sub x0, x.n, #1" "  cbnz x0, entry" "  ret") reenter)
     (check-rejected (g* "(in: x.a, x.n)" "  mov w1, #1" "  cbz x.n, 1f" "  b entry" "1:" "  ret") reenter)
     (check-rejected (g* "(in: d.a, x.n)" "  fmov s0, #1.0" "  cbnz x.n, entry" "  ret") reenter)
     (check-rejected (g* "(in: x.p, x.n)" "  ldp x1, x9, [x.p]" "  cbnz x.n, entry" "  ret") reenter)
     (check-rejected (lines ".extern e" (g* "(in: x.a, x.n)" "  .save all" "loop:" "  bl e" "  cbnz x.n, loop" "  .restore all" "  ret")) reenter)
     (check-rejected (lines (fn "k" "(in: x.v, out: x.o)" "  add x.o, x.v, #1" "  ret")
                            (g* "(in: x.a, x.n)" "  .save all" "loop:" "  .call k (x.v=x.n, x.o=x0)" "  cbnz x.n, loop" "  .restore all" "  ret"))
                     reenter)
     (check-rejected (lines ".inline-function m (in: x.v)" "entry:" "  mov x0, x.v" "  ret" ".end"
                            (g* "(in: x.a, x.n)" "  nop" "  .inline m (x.v=x.n)" "  cbnz x.n, entry" "  ret"))
                     reenter)
     (check-rejected (g* "(in: x.a, x.n)" "  svc #0x80" "  cbnz x.n, entry" "  ret") reenter)
     ;; .call 的 in: 实参只读它
     (check-ok (lines (fn "k" "(in: x.v, out: x.o)" "  add x.o, x.v, #1" "  ret")
                      (g* "(in: x.a, x.n, x.c)" "  .save all" "loop:" "  .call k (x.v=x2, x.o=x.t)" "  sub x.n, x.n, #1" "  cbnz x.n, loop" "  .restore all" "  ret")))
     ;; 写在跳回之后、到不了跳回处, 或写的不是入参槽: 接受
     (check-ok (g* "(in: x.a, x.n)" "  add x.a, x.a, #1" "  sub x.n, x.n, #1" "  cbnz x.n, entry" "  mov x0, x.a" "  ret"))
     (check-ok (g* "(in: x.a, x.n)" "  mov x9, #1" "  sub x.n, x.n, x9" "  cbnz x.n, entry" "  ret"))
     ;; 跳到函数名的标号是重新调用, 之前写的入参槽已用掉
     (define mixed
       (lines ".function g export (in: x.a, x.n, x.m, out: x.r)" "g:" "entry:" "  add x.a, x.a, #1" "  sub x.n, x.n, #1" "  cbnz x.n, entry"
              "  cbz x.m, 1f" "  mov x0, x.a" "  mov x1, #3" "  sub x2, x.m, #1" "  b g" "1:" "  mov x.r, x.a" "  ret" ".end"))
     (check-ok mixed)
     (check-runs "循环与重新调用" mixed "extern long g(long, long, long);\nint main(void) { return g(10, 2, 2) == 18 ? 0 : 1; }\n")
     ;; 提示的两种改法
     (check-ok (g* "(in: x.n)" "  cbz x.n, 1f" "  sub x0, x.n, #1" "  b g" "1:" "  ret"))
     (check-ok (g* "(in: x.a, x.n)" "  nop" "loop:" "  mov x1, #1" "  sub x.n, x.n, x1" "  cbnz x.n, loop" "  ret")))

   (test-case "入口标号在 .save 之前: 报错"
     (check-rejected (lines (fn "g" "export (in: x.n)" "  .save all" "  sub x.n, x.n, #1" "  .restore all" "  cbnz x.n, entry" "  ret"))
                     #rx"它在 \\.save 或建帧之前"))

   (test-case "没有签名、没有跳回的函数不变"
     (define out (check-ok (lines ".asmp.function g export" "g:" "entry:" "  sub x0, x0, #1" "  cbnz x0, entry" "  ret" ".asmp.end_function")))
     (check-true (regexp-match? #rx"cbnz x0, Lg\\$entry" out) out))))

(define empty-label-tests
  (test-suite "没有指令的标号函数"
   (test-case "文件末尾的 .globl 标号, 有没有引用都接受"
     (define f '(".globl f" "f:" "  mov x0, #1" "  ret" ".globl f_end" "f_end:"))
     (define data '(".data" ".globl sz" "sz:" "  .quad f, f_end"))
     (for* ([elf? (in-list '(#f #t))] [src (in-list (list (lines f) (lines f data)))])
       (define out (check-ok src #:elf? elf?))
       (check-true (regexp-match? (if elf? #rx"\nf_end:" #rx"\n_f_end:") out) out))
     (check-runs "代码长度" (lines f ".data" ".globl f_range" ".p2align 3" "f_range:" "  .quad f, f_end")
                 "extern char *f_range[2];\nint main(void) { return f_range[1] - f_range[0] == 8 ? 0 : 1; }\n"))
   (test-case "声明的函数没有指令仍是错误"
     (check-rejected (lines ".asmp.function f export" "f:" ".asmp.end_function") #rx"函数体没有指令"))))

(module+ test
  (check-equal? (+ (run-tests entry-label-tests) (run-tests empty-label-tests)) 0 "entry-label-tests failures"))

(module+ main
  (void (run-tests entry-label-tests))
  (void (run-tests empty-label-tests)))
