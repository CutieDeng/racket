#lang racket
(require "../driver/wiring.rkt")   ; 装配组件的接口 (docs/design-structure.md §5)

;; 校验路径 (syntax/component/validator.rkt validate-instruction/text): GNU 输入按源行写法
;; (grammar/util/normalize.rkt 改写) 按 MRS 语法校验, 组写法 zN*k.T 源行改写不翻, 再按 AST
;; 印出的文本 (grammar/util/print.rkt) 匹配一次; S 表达式输入按印出的文本。验收口径:
;; clang 21 与 GNU as 2.42 都收才收 (docs/mrs-grammar-validator.md)。

(require rackunit
         "../parser/component/frontend.rkt"
         "../parser/component/gnu-parser.rkt"
         "../parser/util/ast.rkt"
         "../grammar/util/use-def.rkt"
         "../grammar/util/store.rkt"
         "../codegen/component/emit.rkt")

;; 一条指令放进函数里经 frontend 解析与校验: 通过为 #f, 否则为第一条错误消息
(define (error-of syntax line)
  (define src
    (if (eq? syntax 'sexp)
        (format "(: function f)\n(: label entry)\n  ~a\n  (ret)\n(: end-function)\n" line)
        (format ".asmp.function f abi=naked export\nf:\n  ~a\n  ret\n.asmp.end_function\n" line)))
  (define r (parse-string src #:source 'mrs-validation-test #:syntax syntax #:validate? #t))
  (for/first ([x (in-list (parse-results-items r))] #:when (parse-result-parse-error x))
    (parse-error-message (parse-result-parse-error x))))

(define (check-accepted syntax lines)
  (for ([l (in-list lines)]) (check-false (error-of syntax l) l)))
(define (check-rejected syntax lines)
  (for ([l (in-list lines)]) (check-true (string? (error-of syntax l)) l)))

(test-case "rktasm group syntax zN*k.T is checked by the MRS grammar"
  (check-accepted 'gnu '("add z0*2.h, z0*2.h, z4.h" "add z.a*2.h, z.a*2.h, z4.h"))
  ;; {z1.h-z2.h}: 多向量的首寄存器须为 2 的倍数 (clang 拒)
  (check-rejected 'gnu '("add z1*2.h, z1*2.h, z4.h")))

;; 虚拟寄存器名只取字母、数字与 _ (parser/util/parser.rkt), 含 $ - 的报错
(test-case "virtual register names take letters, digits and _"
  (check-accepted 'gnu '("ldr x.a_b, [x.c_d], #8" "ldr x.A1, [x.c], #8"))
  (check-rejected 'gnu '("ldr x.a$b, [x.c$d], #8" "ldr x.a-b, [x.c], #8" "mov x.a$b, x1"))
  ;; 回写的基址与数据是同一个寄存器 (ARM ARM 不可预测)
  (check-rejected 'gnu '("ldr x.a_b, [x.a_b], #8")))

(test-case "S-expression input is checked by the MRS grammar"
  (check-accepted 'sexp '("(add x0 x1 x2)" "(stxr w2 x1 (x0))" "(dup z0.D x1)" "(ldr x0 (x1 8))"))
  (check-rejected 'sexp '("(stxr w1 x1 (x0))" "(ldp x1 x1 (x0))" "(dup z0.D w1)"
                          "(lastb w0 p2 z0.D)" "(ldr x0 (x0 8 !))")))

;; 虚拟寄存器的代号 (grammar/util/print.rkt virtual-numbering): 列表成员连号、组按大小
;; 对齐。原先依次取空号, v2 被占时 {v.a.16b, v.b.16b} 印成 {v0.16b, v2.16b}, z0 被占时
;; z.a*2 印成 {z1.h-z2.h}, 校验拒收、use-def 退回旧实现
(test-case "stand-in numbers keep register lists consecutive and groups aligned"
  (check-accepted 'gnu '("tbl v.d.16b, {v.a.16b, v.b.16b}, v2.16b"
                         "tbl v1.16b, {v.a.16b, v.b.16b, v.c.16b}, v.d.16b"
                         "ld1 {v.a.4s, v.b.4s}, [x1]" "tbl v0.16b, {v1.16b, v.b.16b}, v.c.16b"
                         "add z.a*2.h, z.a*2.h, z0.h"))
  (define-values (nodes _s)
    (parse-gnu-line/state "tbl v.d.16b, {v.a.16b, v.b.16b}, v2.16b" "t" 1 (make-gnu-state)))
  (check-equal? (instruction-roles (current-grammar) (findf ast-ins? nodes)) '(def use use)))

;; 浮点立即数的十六进制写法: clang 21 当 8 位原始编码收 (fmov s0, #0x70 即 #1.0), GNU as 2.42
;; 拒 (invalid floating-point constant), 解析器报错。十进制整数与实数照值输出; 其余位置的
;; 十六进制仍是整数
(define (instruction-of line)
  (define r (parse-string (format ".asmp.function f abi=naked export\nf:\n  ~a\n  ret\n.asmp.end_function\n" line)
                          #:source 'mrs-validation-test #:syntax 'gnu #:validate? #t))
  (check-equal? (parse-results-error-count r) 0 line)
  (for/first ([x (in-list (parse-results-items r))] #:when (ast-ins? (parse-result-instruction x)))
    (parse-result-instruction x)))

(test-case "hexadecimal floating-point immediates are rejected"
  (parameterize ([current-emit-config apple-emit-config])
    (for ([c (list '("fmov d9, #3" "fmov d9, #3") '("fmov s1, #-1.9375" "fmov s1, #-1.9375")
                   '("mov w12, #0xff" "mov w12, #255"))])
      (check-equal? (string-trim (emit-instruction (instruction-of (car c)))) (cadr c) (car c))))
  (for ([l (list "fmov s0, #0x70" "fmov s1, #0xff" "fmov d2, #0x10" "fmov v4.4s, #0x70"
                 "fdup z7.d, #0xff" "fcpy z0.s, p0/m, #0x10")])
    (check-true (regexp-match? #rx"^浮点立即数写十进制整数或小数" (or (error-of 'gnu l) "")) l))
  (check-rejected 'gnu '("fmov s0, #0x100" "fmov d0, #32" "fmov z0.s, #0.1")))

;; 没有 MRS 编码在语法上匹配的指令报错, 不回退旧实现; 两个汇编器都收的扩展写法 (bic 立即数、
;; uxtb/uxtw Xd, Wn、[Xn, Xm, LSL #0]) 由 normalize.rkt 改写成 MRS 的写法再匹配。原先一律取
;; 旧实现, fcmp s0, #1.0、fcmeq v0.4s, v1.4s, #1 收下并输出 (clang 拒)
(test-case "assembler extensions are rewritten; nothing falls back to the legacy validator"
  (check-accepted 'gnu '("bic x0, x1, #0xff" "uxtb x0, w1" "uxtw x0, w1"
                         "ld1b {z0.b}, p0/z, [x0, x1, lsl #0]"))
  (check-rejected 'gnu '("bic w0, w1, #0xffffffff"))
  (for ([l (list "fcmp s0, #1.0" "fcmeq v0.4s, v1.4s, #1" "fadd z0.s, p0/m, z0.s, #2.0"
                 "isb ish" "cset x0, al" "add x0, x1, sp" "ld1d {z0.d}, p0/z, [x0, x1]")])
    (check-true (regexp-match? #rx"^没有 MRS 编码在语法上匹配这一行" (or (error-of 'gnu l) "")) l)))
