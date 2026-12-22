#lang racket
(require "../driver/wiring.rkt")   ; 装配组件的接口 (docs/design-structure.md §5)
(require "support/native.rkt")

(require rackunit
         rackunit/text-ui
         racket/file
         racket/runtime-path)

(require (only-in "../assembler/component/assemble.rkt"
                  run-assembler as-options default-as-options))

(define-runtime-path abi-config-source "../config/abi.rktd")

;; ============================================================
;; .inline 与 .call 同义 (semantic/util/inline.rkt): 形参换成新寄存器, 入口复制进、出口复制回。
;; 每例同一段源码用 .inline 与 .call 各汇编一次, 本机运行, 两者对每个输入的结果相同; 能写出
;; C 公式的另与公式比。用例取自三轮评审查出的错码 (reviews/alpha-m-replan-2026-12-07.md §3)
;; 与值复制 / 32 位自传送的删除 (regalloc/value-copy.rkt、zero-ext.rkt)。
;; ============================================================

(define inputs '("5" "0x100000005" "0xffffffff00000005" "0xffffffffffffffff" "0x80000000"))

;; (名字 源码 C 公式或 #f); 源码里的 OP 换成 .inline / .call, 导出函数 c(a)
(define cases
  (list
   ;; 窄 inout, 有一条路径不写形参: 出口按 w 复制回, 高 32 位清零 (复审 r3 p1)
   (list "narrow-inout-unwritten-path"
         '(".function g (inout: w.u)" "entry:" "  cbz w.u, 1f" "  add w.u, w.u, #1" "1:" "  ret" ".end"
           ".function c export (in: x.a, out: x.r)" "entry:" "  mov x.r, x.a" "  OP g (w.u=w.r)" "  ret" ".end")
         "(uint32_t)a ? (uint64_t)(uint32_t)((uint32_t)a + 1) : 0")
   ;; in: 形参与 out: 形参绑同一实参 (复审 r19 G7)
   (list "in-aliases-out-actual"
         '(".function g (in: x.v, out: x.o)" "entry:" "  mov x.o, #40" "  add x.o, x.o, x.v" "  ret" ".end"
           ".function c export (in: x.a, out: x.r)" "entry:" "  add x.k, x.a, #1"
           "  OP g (x.v=x.k, x.o=x.k)" "  mov x.r, x.k" "  ret" ".end")
         "a + 41")
   ;; 被调方写 in: 形参, 调用方之后还读实参 (独立复审 r11 F9)
   (list "written-in-formal"
         '(".function g (in: x.v, out: x.o)" "entry:" "  add x.v, x.v, #1" "  add x.o, x.v, x.v" "  ret" ".end"
           ".function c export (in: x.a, out: x.r)" "entry:" "  mov x.k, x.a"
           "  OP g (x.v=x.k, x.o=x.t)" "  add x.r, x.t, x.k" "  ret" ".end")
         "2 * (a + 1) + a")
   ;; 形参写成 w, 函数体按 x 读: 入口按形参的视图复制, 高 32 位为零 (复审 r3 视图宽度)
   (list "narrow-formal-wide-read"
         '(".function g (in: w.u, out: x.o)" "entry:" "  add x.o, x.u, #0" "  ret" ".end"
           ".function c export (in: x.a, out: x.r)" "entry:" "  OP g (w.u=w.a, x.o=x.r)" "  ret" ".end")
         "(uint64_t)(uint32_t)a")
   ;; 两个出参绑同一实参: 按形参的声明顺序复制回, 后写的留下
   (list "two-outs-one-actual"
         '(".function g (out: x.p, out: x.q)" "entry:" "  mov x.p, #1" "  mov x.q, #2" "  ret" ".end"
           ".function c export (in: x.a, out: x.r)" "entry:"
           "  OP g (x.p=x.t, x.q=x.t)" "  add x.r, x.t, x.a" "  ret" ".end")
         "a + 2")
   ;; 物理寄存器实参, 被调方写同一个物理寄存器 (评审 2026-12-04 H1/M1a)
   (list "physical-actual-written"
         '(".function g (in: x.v, out: x.o)" "entry:" "  mov x9, #100" "  add x.o, x.v, x9" "  ret" ".end"
           ".function c export (in: x.a, out: x.r)" "entry:" "  mov x9, x.a"
           "  OP g (x.v=x9, x.o=x.r)" "  ret" ".end")
         "a + 100")
   ;; FPR inout
   (list "fpr-inout"
         '(".function g (inout: d.u)" "entry:" "  fadd d.u, d.u, d.u" "  ret" ".end"
           ".function c export (in: x.a, out: x.r)" "entry:" "  and x.m, x.a, #0xfffff"
           "  ucvtf d.f, x.m" "  OP g (d.u=d.f)" "  fcvtzu x.r, d.f" "  ret" ".end")
         "2 * (a & 0xfffff)")
   ;; FPR 实参的视图宽于、窄于形参: 按形参的视图传送, s 的复制清掉高位
   (list "fpr-narrow-formal"
         '(".function g (inout: s.u)" "entry:" "  fadd s.u, s.u, s.u" "  ret" ".end"
           ".function c export (in: x.a, out: x.r)" "entry:" "  fmov d8, x.a"
           "  OP g (s.u=d8)" "  fmov x.r, d8" "  ret" ".end")
         #f)
   (list "fpr-narrow-formal-unwritten"
         '(".function g (inout: s.u, in: x.v)" "entry:" "  cbz x.v, 1f" "  fmov s.u, w.v" "1:" "  ret" ".end"
           ".function c export (in: x.a, out: x.r)" "entry:" "  fmov d.k, x.a" "  mov x.z, #0"
           "  OP g (s.u=d.k, x.v=x.z)" "  fmov x.r, d.k" "  ret" ".end")
         "(uint64_t)(uint32_t)a")
   (list "fpr-wide-formal"
         '(".function g (in: q.v, out: d.o)" "entry:" "  add v.o.2d, v.v.2d, v.v.2d" "  ret" ".end"
           ".function c export (in: x.a, out: x.r)" "entry:" "  fmov d9, x.a"
           "  OP g (q.v=d9, d.o=q10)" "  fmov x.r, d10" "  ret" ".end")
         "2 * a")
   ;; 嵌套内联与循环, w 与 x 混用 (deflate 的 bitbuf/bit_count 的形状)
   (list "nested-bitbuf"
         '(".function flush (inout: x.b, w.n, x.o)" "entry:" "  cmp w.n, #8" "  b.lt 1f"
           "  add x.o, x.o, x.b" "  lsr x.b, x.b, #8" "  sub w.n, w.n, #8" "  b entry" "1:" "  ret" ".end"
           ".function put (in: x.v, w.k, inout: x.b, w.n, x.o)" "entry:"
           "  lsl x.t, x.v, x.n" "  orr x.b, x.b, x.t" "  add w.n, w.n, w.k"
           "  .inline flush (x.b=x.b, w.n=w.n, x.o=x.o)" "  ret" ".end"
           ".function c export (in: x.a, out: x.r)" "entry:"
           "  mov x.b, #0" "  mov w.n, #0" "  mov x.o, #0" "  and x.v, x.a, #0xff" "  mov w.k, #5"
           "  OP put (x.v=x.v, w.k=w.k, x.b=x.b, w.n=w.n, x.o=x.o)"
           "  lsr x.v, x.a, #8" "  and x.v, x.v, #0xfff" "  mov w.k, #12"
           "  OP put (x.v=x.v, w.k=w.k, x.b=x.b, w.n=w.n, x.o=x.o)"
           "  add x.r, x.o, x.b" "  add x.r, x.r, x.n" "  ret" ".end")
         #f)
   ;; 出口复制之前形参按 x 写: 复制回 w 实参时高 32 位清零, 不能当冗余删掉 (zero-ext.rkt)
   (list "zero-ext-after-wide-write"
         '(".function g (inout: w.u)" "entry:" "  orr x.u, x.u, #0xffffffff00000000" "  ret" ".end"
           ".function c export (in: x.a, out: x.r)" "entry:" "  mov x.r, x.a" "  OP g (w.u=w.r)" "  ret" ".end")
         "(uint64_t)(uint32_t)a")
   ;; bl 到本函数的标号: 子程序的入口不在控制流图的边里, 高 32 位不能按图里的前驱断定
   ;; (zero-ext.rkt; 评审 m12 第 1 轮 F1: 原先删掉子程序里的 mov w9, w9, 得 1<<48 | a)
   (list "zero-ext-local-subroutine"
         '(".asmp.function c export" "c:" "  mov x15, x30" "  mov w9, w0" "  tbz x0, #0, L"
           "  movk x9, #1, lsl #48" "  bl L" "  mov x0, x9" "  mov x30, x15" "  ret"
           "L:" "  mov w9, w9" "  ret" ".asmp.end_function")
         "(uint64_t)(uint32_t)a")
   ;; 值复制的条件: 源在之后按 x 读时 mov w 不是值复制, 不合并 (value-copy.rkt)
   (list "narrow-copy-source-read-wide"
         '(".function g (in: x.v, out: x.o)" "entry:" "  mov x.o, x.v" "  ret" ".end"
           ".function c export (in: x.a, out: x.r)" "entry:" "  mov w.t, w.a"
           "  OP g (x.v=x.a, x.o=x.s)" "  add x.r, x.t, x.s" "  ret" ".end")
         "(uint64_t)(uint32_t)a + a")))

;; 导出函数 c 的函数体包在 .save all / .restore all 里: .call 的 bl 改写 x30
(define (case-source lines op)
  (define in-c? #f)
  (string-append
   (string-join
    (append*
     (for/list ([l (in-list lines)])
       (define l* (regexp-replace* #rx"OP" l op))
       (cond
         [(regexp-match? #rx"^[.]function c export" l) (set! in-c? #t) (list l*)]
         [(and in-c? (equal? l "entry:")) (list l* "  .save all")]
         [(and in-c? (equal? l "  ret")) (list "  .restore all" l*)]
         [(and in-c? (equal? l ".end")) (set! in-c? #f) (list l*)]
         [else (list l*)])))
    "\n")
   "\n"))

(define (harness-source formula)
  (string-append
   "#include <stdint.h>\n#include <stdio.h>\n#include <stdlib.h>\n"
   (format "extern uint64_t ~a(uint64_t);\n" "c")
   "int main(int argc, char **argv) {\n"
   "  uint64_t a = strtoull(argv[1], 0, 0);\n"
   "  uint64_t r = c(a);\n"
   "  printf(\"%llx\\n\", (unsigned long long)r);\n"
   (if formula
       (format "  uint64_t e = ~a;\n  if (r != e) { fprintf(stderr, \"expected %llx\\n\", (unsigned long long)e); return 1; }\n" formula)
       "")
   "  return 0;\n}\n"))

(define (assemble-to src out)
  (define msgs (open-output-string))
  (define code
    (parameterize ([current-output-port msgs] [current-error-port msgs])
     (with-handlers ([exn:fail? (lambda (e) (write-string (exn-message e) msgs) 1)])
      (run-assembler (list src)
                     (struct-copy as-options default-as-options
                                  [input-syntax 'gnu]
                                  [asm-syntax native-asm-syntax]
                                  [output-file out]
                                  [skip-redundant-mov? #t]
                                  [abi-config abi-config-source]
                                  [default-abi 'aapcs64])))))
  (values code (get-output-string msgs)))

;; 运行一次, 10 秒为限 (超时杀掉, 算失败)
(define (run-exe exe arg)
  (define-values (p out in err) (subprocess #f #f 'stdout exe arg))
  (close-output-port in)
  (define done (sync/timeout 10 p))
  (unless done (subprocess-kill p #t) (subprocess-wait p))
  (define text (port->string out))
  (close-input-port out)
  (cons (and done (zero? (subprocess-status p))) (if done text (string-append text "timeout"))))

(define (static-check name source rx)
  (test-case name
    (call-with-temp-dir
     (lambda (dir)
       (define src (build-path dir "in.asm"))
       (write-text src source)
       (define-values (code msgs) (assemble-to src (build-path dir "out.s")))
       (check-not-equal? code 0 msgs)
       (check-true (regexp-match? rx msgs) msgs)))))

(define inline-copy-tests
  (test-suite
   ".inline 与 .call 同义"

   (for ([c (in-list cases)])
     (match-define (list name lines formula) c)
     (test-case name
       (cond
         [(not (and (native-aarch64?) (find-executable-path "clang")))
          (skip-native (format "native .inline test ~a" name))]
         [else
          (call-with-temp-dir
           (lambda (dir)
             (define harness (build-path dir "h.c"))
             (write-text harness (harness-source formula))
             (define results
               (for/list ([op (in-list '(".inline" ".call"))])
                 (define tag (substring op 1))
                 (define src (build-path dir (format "~a.asm" tag)))
                 (define asm (build-path dir (format "~a.s" tag)))
                 (define exe (build-path dir tag))
                 (write-text src (case-source lines op))
                 (define-values (code msgs) (assemble-to src asm))
                 (check-equal? code 0 (format "~a ~a: ~a" name op msgs))
                 (check-true (system* (find-executable-path "clang") harness asm "-o" exe)
                             (format "~a ~a: link" name op))
                 (for/list ([a (in-list inputs)])
                   (define r (run-exe exe a))
                   (check-true (car r) (format "~a ~a a=~a: ~a" name op a (cdr r)))
                   (cdr r))))
             (check-equal? (first results) (second results)
                           (format "~a: .inline ~s, .call ~s" name (first results) (second results)))))])))

   ;; 内联体的结构限制 (inline.rkt check-inline-body): 绕过出口的写法拒绝
   (static-check "a branch out of the inlined body is rejected"
                 (string-append
                  ".asmp.extern ext abi=aapcs64\n.function g (inout: x.u)\nentry:\n  cbz x.u, ext\n  add x.u, x.u, #1\n  ret\n.end\n"
                  ".function c export (in: x.a, out: x.r)\nentry:\n  mov x.r, x.a\n  .inline g (x.u=x.r)\n  ret\n.end\n")
                 #rx"到函数之外的跳转")
   (static-check "bl to a label of the inlined function is rejected"
                 (string-append
                  ".function g (inout: x.u)\nentry:\n  .save all\n  bl 1f\n  .restore all\n  ret\n1:\n  add x.u, x.u, #1\n  ret\n.end\n"
                  ".function c export (in: x.a, out: x.r)\nentry:\n  mov x.r, x.a\n  .inline g (x.u=x.r)\n  ret\n.end\n")
                 #rx"内联体没有自己的帧|调用它自己的标号|调用本函数内的标号")
   (static-check "bl to a label of the inlined function is rejected without .save"
                 (string-append
                  ".function g\nentry:\n  bl 1f\n  ret\n1:\n  add x9, x9, #1\n  ret\n.end\n"
                  ".function c export (in: x.a, out: x.r)\nentry:\n  .save all\n  mov x9, x.a\n  .inline g ()\n  mov x.r, x9\n  .restore all\n  ret\n.end\n")
                 #rx"调用它自己的标号")
   ;; M2 (评审 2026-12-04): 字段在 x16 的函数内联进没有 import 上下文的函数, 展开体 bl 到文件
   ;; 之外而之后读字段: 与 .call 一样报
   (static-check "context fields of an inlined function are checked in the caller"
                 (string-append
                  ".asmp.extern ext abi=aapcs64\n"
                  ".context cx (scope library) r=x16\n"
                  ".function h (context cx)\nentry:\n  mov w.r, #7\n  ret\n.end\n"
                  ".function g\nentry:\n  .inline h ()\n  bl ext\n  ret\n.end\n"
                  ".function c export (in: x.a, out: x.q)\nentry:\n  .save all\n  mov x0, x.a\n  .inline g ()\n  mov x.q, x0\n  .restore all\n  ret\n.end\n")
                 #rx"x16")
   ;; 评审 m12 第 2 轮 A: 内联进来的字段不并进调用方自己的 'context-regs, 显式 .save 列表的
   ;; 漏存检查照常要求调用方列出它自己写的 x19 (与 .call 一样报)
   (static-check "inlined fields do not exempt the caller's explicit .save list"
                 (string-append
                  ".context cc (scope library) acc=x19\n"
                  ".function g (inout: x.u, context cc)\nentry:\n  add x.u, x.u, x.acc\n  ret\n.end\n"
                  ".function c export (in: x.a, out: x.r)\nentry:\n  .save x20, x30\n  mov x.r, x.a\n"
                  "  .inline g (x.u=x.r)\n  mov x19, #7\n  add x.r, x.r, x19\n  mov x20, #1\n"
                  "  .restore x20, x30\n  ret\n.end\n")
                 #rx"x19, 显式 .save 列表没有包含")
   ;; 评审 m12 第 3 轮: 内联进来的字段算进调用方读写字段的集合 (stages.rkt), f 的调用方照常
   ;; 查 x16 字段经过弱定义的 bl (与 f 里写 .call h 一样报)
   (static-check "inlined fields enter the caller's context reads"
                 (string-append
                  ".context ca (scope library) fa=x9\n.context cb (scope library) fb=x16\n"
                  ".function h (out: x.r, context cb)\nentry:\n  add x.r, x.fb, #1\n  ret\n.end\n"
                  ".function f export weak (out: x.r, context ca)\nentry:\n  .save all\n"
                  "  .inline h (x.r=x.r)\n  .restore all\n  ret\n.end\n"
                  ".function c export (out: x.r, context cb)\nentry:\n  .save all\n"
                  "  .call f (x.r=x.r)\n  .restore all\n  ret\n.end\n")
                 #rx"'fb' 绑在 x16")))

(module+ test
  (check-equal? (run-tests inline-copy-tests) 0 "inline-copy-tests failures"))

(module+ main
  (void (run-tests inline-copy-tests)))
