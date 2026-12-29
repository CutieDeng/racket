#lang racket
(require "../driver/wiring.rkt")   ; 装配组件的接口 (docs/design-structure.md §5)

(require rackunit
         rackunit/text-ui
         "../grammar/util/grammar.rkt"
         "../grammar/util/match.rkt"
         "../grammar/util/normalize.rkt"
         "../grammar/util/validate.rkt"
         "../grammar/util/use-def.rkt"
         "../grammar/util/names.rkt"
         "../grammar/util/store.rkt"
         "../parser/util/ast.rkt"
         "../parser/component/gnu-parser.rkt")

;; ============================================================
;; MRS 语法校验 (docs/mrs-grammar-validator.md)
;; ============================================================

(define g (current-grammar))

;; 按编码的符号合成一条文本: 选项取第一个候选, 数取 1
(define (synthesize syms)
  (define rules (grammar-rules g))
  (define tokens (grammar-tokens g))
  (let loop ([syms syms])
    (apply string-append
           (for/list ([s (in-list syms)])
             (cond
               [(string? s) s]
               [(hash-ref tokens s #f)
                (case s
                  [(UInteger SInteger) "1"] [(Real) "1.0"] [(SPACE) " "] [(COMMA) ", "]
                  [(DOT) "."] [(BANG) "!"] [else ""])]
               [else
                (match (hash-ref rules s)
                  [(list 'rule _ body) (loop body)]
                  [(list 'choice _ (cons first _)) (loop first)]
                  [(list 'choice _ '()) ""])])))))

(define gnu-state
  (let-values ([(n s) (parse-gnu-line/state ".asmp.function f export" "t" 1 (make-gnu-state))]) s))

;; 一行 -> 按编码的各操作数角色 (内存操作数为其基址寄存器的 use; 写回由
;; semantic/use-def.rkt 按寻址模式定)
(define (roles line)
  (define-values (nodes _s) (parse-gnu-line/state line "t" 2 gnu-state))
  (instruction-roles g (findf ast-ins? nodes)))

(define (validates? line)
  (define t (instruction-text line))
  (and t (eq? (car (validate-text g t)) 'ok)))

(define mrs-tests
  (test-suite
   "MRS 语法校验"

   (test-case "每个编码 (含别名) 的合成写法匹配到它自己"
     (define misses
       (for*/list ([e (in-list (grammar-encodings g))]
                   [text (in-value (string-downcase (synthesize (encoding-symbols e))))]
                   #:unless (pair? (match-text (grammar-rules g) (grammar-tokens g)
                                               (encoding-symbols e) text)))
         (list (encoding-id e) text)))
     (check-equal? (length (grammar-encodings g)) 4642)
     (check-equal? misses '()))

   ;; 源行 -> 校验用文本 (normalize.rkt): 去标号与注释、整行小写、虚拟寄存器换成编号, 保留
   ;; 源行的写法 (校验按源行写法, 两个汇编器都收才收; docs/mrs-grammar-validator.md)
   (test-case "源行改写"
     (check-equal? (instruction-text "  b.eq len_extra") "b.eq len_extra")
     (check-equal? (instruction-text "loop: csel x0,x1,x2,lo ; c") "csel x0,x1,x2,cc")
     (check-equal? (instruction-text "mov fp, sp") "mov x29, sp")
     (check-equal? (instruction-text "add x.acc, x.acc, w.n, uxtw") "add x0, x0, w1, uxtw")
     (check-equal? (instruction-text "add x.t, x0, x.u") "add x1, x0, x2")
     ;; 虚拟寄存器名区分大小写 (换成编号之前); 寄存器种类字母、语法不分大小写
     (check-equal? (instruction-text "ldr w.km, [x.Km], #4") "ldr w0, [x1], #4")
     (check-equal? (instruction-text "add x.a, x.A, X0") "add x1, x2, x0")
     (check-equal? (instruction-text "add x.kM, x.k, x.kM") "add x0, x1, x0")
     (check-equal? (instruction-text "Loop: ADD X0, X1, X2") "add x0, x1, x2")
     (check-equal? (instruction-text "MOV X.a, SP") "mov x0, sp")
     ;; 标号与符号名也转小写: 文本只用于匹配 (<label> 收任意名字), 不用于输出
     (check-equal? (instruction-text "b.HS Done") "b.cs done")
     (check-equal? (instruction-text "adrp x0, MySym") "adrp x0, mysym")
     (check-equal? (instruction-text "ld1b {Z0.B-Z1.B}, pn8/z, [x0]") "ld1b {z0.b-z1.b}, pn8/z, [x0]")
     (check-equal? (instruction-text "ins v.a.s@1, w2") "ins v0.s[1], w2")
     ;; 虚拟寄存器名区分大小写 (crypto/asm/cast5.asm: 写回检查曾把两个当成一个)
     (check-equal? (instruction-text "ldr w.km, [x.Km], #4") "ldr w0, [x1], #4")
     (check-equal? (instruction-text "Loop: ADD x.t, X0, x.T") "add x1, x0, x2")
     (check-equal? (instruction-text "ror w0, w1, #3 // r") "ror w0, w1, #3")
     ;; 组写法 zN*k.T 不翻 (校验对它另按 AST 印出的文本匹配, test/mrs-validation-test.rkt)
     (check-equal? (instruction-text "add z.a*2.h, z.a*2.h, z4.h") "add z0*2.h, z0*2.h, z4.h")
     (check-equal? (instruction-text "tbz w1, #31, 1f") "tbz w1, #31, 1f")
     (check-false (instruction-text "1:"))
     (check-false (instruction-text "  .align 4")))

   (test-case "收"
     (for ([l (list "add x0, x1, #4095, lsl #12" "add x0, x1, #-1" "cmp x1, w2, uxtw #2"
                    "and x0, x1, #0xff" "xtn2 v0.16b, v1.8h" "shll v0.4s, v1.4h, #16"
                    "ldr x0, [x1, #32760]" "ldr x0, [x1, #3]" "ldp x0, x1, [x2, #-16]!"
                    "ld1d {z0.d}, p0/z, [x0, #1, mul vl]" "ld1 {v0.4s, v1.4s}, [x0], #32"
                    "ld1 {v0.s}[1], [x0], #4" "dsb ish" "isb" "bti c" "tbz w1, #31, 1f"
                    "mov x29, sp" "mov w0, #0xffff0000" "sdiv z0.s, p0/m, z0.s, z1.s"
                    "add z0.d, z0.d, z1.d" "sys #0, c7, c5, #0, x1"
                    ;; 大写的助记符、寄存器、关键字、十六进制; 大小写混写的标号与符号
                    "ADD X0, X1, #4095, LSL #12" "AND X0, X1, #0XFF" "LD1D {Z0.D}, P0/Z, [X0, #1, MUL VL]"
                    "Loop: CSEL X0, X1, X2, LO" "b.NE Loop" "adrp x0, MySym" "add x0, x0, :lo12:MySym")])
       (check-true (validates? l) l)))

   ;; 寄存器号与字段值不等、寄存器序列、按元素下标 (clang 与 GNU as 的判定)
   (test-case "寄存器序列与编号"
     (for ([l (list "ld1b {z0.b-z1.b}, pn8/z, [x0]" "ld1b {z0.b, z1.b}, pn8/z, [x0]"
                    "ld1b {z16.b, z24.b}, pn15/z, [x0]" "ld1b {z17.b, z21.b, z25.b, z29.b}, pn8/z, [x0]"
                    "ld1 {v31.4s, v0.4s}, [x0]" "ld4 {v0.4s-v3.4s}, [x0]" "ld2d {z31.d, z0.d}, p0/z, [x0]"
                    "add {z0.h, z1.h}, {z0.h, z1.h}, z4.h" "ptrue pn8.b" "pext p0.b, pn8[0]"
                    "fmla za.s[w8, 0, vgx2], {z1.s-z2.s}, z2.s" "mova za0h.b[w12, 0:1], {z0.b-z1.b}"
                    "casp x0, x1, x2, x3, [x4]" "tbl v0.16b, {v31.16b, v0.16b, v1.16b}, v3.16b"
                    "mul v0.8h, v1.8h, v15.h[7]" "mul v0.4s, v1.4s, v31.s[3]" "fmlalb v1.8h, v1.16b, v7.b[15]"
                    "ldr za[w12, 1], [sp, #1, mul vl]" "mrs x0, nzcv" "msr tpidr_el0, x1")])
       (check-true (validates? l) l))
     (for ([l (list "ld1b {z1.b-z2.b}, pn8/z, [x0]" "ld1b {z0.b-z2.b}, pn8/z, [x0]"
                    "ld1b {z8.b, z16.b}, pn8/z, [x0]" "ld1b {z4.b, z8.b, z12.b, z16.b}, pn8/z, [x0]"
                    "ld1b {z0.b-z1.b}, pn7/z, [x0]" "ld2d {z0.d, z2.d}, p0/z, [x0]"
                    "ld1 {v0.4s, v1.4s, v3.4s}, [x0]" "ptrue pn7.b"
                    "fmla za.s[w12, 0, vgx2], {z0.s-z1.s}, z2.s" "mova za0h.b[w8, 0:1], {z0.b-z1.b}"
                    "mova za0h.b[w12, 1:2], {z0.b-z1.b}" "casp x1, x2, x2, x3, [x4]"
                    "casp x0, x2, x2, x3, [x4]" "tbl v0.16b, {v1.16b, v3.16b}, v3.16b"
                    "mul v0.8h, v1.8h, v16.h[0]" "mul v0.4s, v1.4s, v1.s[4]" "fmlalb v1.8h, v1.16b, v8.b[0]"
                    "fmlalb v1.8h, v1.16b, v7.b[16]" "ldr za[w12, 1], [sp]")])
       (check-false (validates? l) l)))

   ;; 字段与选项共用的数 (元素下标、MSR 立即数): 原先不查范围 (clang 21 -march=armv9.4-a 与
   ;; GNU as 2.42 都收才收; msr spsel/pan, #2-#15 clang 收, GNU as 拒)
   (test-case "选项共用字段的数"
     (for ([l (list "ins v0.d[1], x1" "mov v0.b[15], w1" "umov w0, v1.s[3]" "mov w0, v1.s[3]"
                    "smov x0, v1.h[7]" "ins v0.s[1], v1.s[3]" "dup v0.8h, v1.h[7]" "dup b0, v1.b[15]"
                    "mov s0, v1.s[3]" "dup z0.b, z1.b[63]" "dup z0.s, z1.s[15]" "dup z0.q, z1.q[3]"
                    "mov z0.d, z1.d[7]" "msr daifset, #15" "msr daifclr, #15" "msr spsel, #1"
                    "msr pan, #1" "msr allint, #1" "msr svcrsm, #1")])
       (check-true (validates? l) l))
     (for ([l (list "ins v0.d[2], x1" "mov v0.b[16], w1" "umov w0, v1.s[4]" "mov w0, v1.s[4]"
                    "umov x0, v1.d[2]" "smov x0, v1.h[8]" "ins v0.s[1], v1.s[4]" "ins v0.d[1], v1.d[2]"
                    "dup v0.8h, v1.h[8]" "dup b0, v1.b[16]" "mov s0, v1.s[4]" "dup z0.b, z1.b[64]"
                    "dup z0.s, z1.s[16]" "dup z0.d, z1.d[8]" "dup z0.q, z1.q[4]" "mov z0.s, z1.s[16]"
                    "msr daifset, #16" "msr spsel, #2" "msr spsel, #15" "msr pan, #15" "msr spsel, #16"
                    "msr pan, #16" "msr allint, #2" "msr pm, #2"
                    "msr svcrsm, #2" "msr svcrsmza, #2")])
       (check-false (validates? l) l)))

   ;; 8 位浮点立即数 (FMOV 标量/向量、SVE FDUP/FCPY/FMOV): 实数与十进制整数是数值。十六进制
   ;; clang 21 当 8 位原始编码收, GNU as 2.42 拒 (invalid floating-point constant), 不收
   (test-case "浮点立即数"
     (for ([l (list "fmov d0, #1" "fmov d0, #-31" "fmov d0, #1.0" "fmov D0, #1.0E0" "fmov d0, #0.125"
                    "fmov d0, #1.9375" "fmov v0.2d, #-1.5" "fmov v0.8h, #0.25" "fmov z0.s, #1.5"
                    "fmov z0.s, p0/m, #2")])
       (check-true (validates? l) l))
     (for ([l (list "fmov s0, #0x70" "fmov s0, #0xff" "fmov s0, #0x0" "fmov v0.4s, #0x70" "fmov h0, #0x70"
                    "fmov z0.s, #0x70" "fdup z0.d, #0xff" "fcpy z0.s, p0/m, #0x10"
                    "fmov d0, #32" "fmov d0, #64" "fmov d0, #-100" "fmov d0, #0.0625" "fmov d0, #0.1"
                    "fmov d0, #1.96875" "fmov s0, #0x100" "fmov v0.4s, #64" "fmov v0.2d, #-64" "fmov h0, #64"
                    "fmov z0.s, #0.1" "fmov z0.s, #100.0" "fdup z0.d, #64" "fcpy z0.s, p0/m, #64"
                    "add x0, x1, #1.5" "ldr x0, [x1, #8.0]")])
       (check-false (validates? l) l)))

   ;; SVE 宽立即数 (imm8 + sh): 8 位数或其 256 倍, DUP/CPY 有符号且按元素位宽回绕, 8 位
   ;; 元素不能移位 (clang -march=armv9.2-a+sve2 判定)
   (test-case "SVE 宽立即数"
     (for ([l (list "add z0.s, z0.s, #256" "add z0.s, z0.s, #0xff00" "add z0.d, z0.d, #65280"
                    "sub z0.s, z0.s, #512" "uqsub z0.h, z0.h, #0x100" "add z0.s, z0.s, #255, lsl #8"
                    "add z0.b, z0.b, #255" "dup z0.s, #-32768" "dup z0.s, #32512" "dup z0.h, #0xff00"
                    "dup z0.b, #255" "dup z0.d, #-256" "dup z0.h, #255, lsl #8" "cpy z0.s, p0/m, #256"
                    "cpy z0.s, p0/z, #-32768" "mov z0.s, p0/m, #256" "mov z0.h, #1, lsl #8")])
       (check-true (validates? l) l))
     (for ([l (list "add z0.s, z0.s, #257" "add z0.s, z0.s, #0x10000" "add z0.s, z0.s, #256, lsl #8"
                    "add z0.s, z0.s, #-1" "add z0.b, z0.b, #256" "add z0.b, z0.b, #1, lsl #8"
                    "sqadd z0.b, z0.b, #1, lsl #8" "dup z0.s, #128" "dup z0.s, #32768"
                    "dup z0.s, #128, lsl #8" "dup z0.b, #256" "dup z0.b, #1, lsl #8"
                    "cpy z0.b, p0/m, #1, lsl #8" "mov z0.b, #1, lsl #8" "mov z0.b, p0/m, #1, lsl #8"
                    "mov z0.s, #255, lsl #8")])
       (check-false (validates? l) l)))

   (test-case "按编码的读写角色 (roles.rkt)"
     (for ([c (list
               ;; 字段名
               '("add x0, x1, x2" (def use use))
               '("ldr x0, [x1, #8]" (def use))
               '("str x0, [x1, #8]" (use use))
               '("ldp x0, x1, [x2]" (def def use))
               '("cbz x0, l" (use #f))
               ;; 破坏性操作: 第一次读写, 重复的只读
               '("add z0.d, p0/m, z0.d, z1.d" (def+use use use use))
               '("sqdecd x1, w1" (def+use use))
               ;; 累加 (字段名为 Rd, 实际读写)
               '("fmla v0.4s, v1.4s, v2.4s" (def+use use use))
               '("sdot v0.4s, v1.16b, v2.16b" (def+use use use))
               '("bsl v0.16b, v1.16b, v2.16b" (def+use use use))
               '("sha256h q0, q1, v2.4s" (def+use use use))
               '("xtn2 v0.16b, v1.8h" (def+use use))
               '("ins v0.s@1, w1" (def+use use))
               '("movk x0, #1, lsl #16" (def+use #f #f #f))
               ;; 不读目的 (AdvSIMD; SVE 同名形式是破坏性的)
               '("bcax v0.16b, v1.16b, v2.16b, v3.16b" (def use use use))
               '("aesmc v0.16b, v1.16b" (def use))
               ;; SVE 合并谓词 /M; MOVPRFX、BRKA、BRKB 的 /M 在 <ZM> 里 (评审 2 U-1), /Z 只写
               '("neg z0.d, p0/m, z1.d" (def+use use use))
               '("movprfx z0.s, p0/m, z1.s" (def+use use use))
               '("movprfx z0.s, p0/z, z1.s" (def use use))
               '("brka p0.b, p1/m, p2.b" (def+use use use))
               '("brkb p0.b, p1/m, p2.b" (def+use use use))
               '("brkb p0.b, p1/z, p2.b" (def use use))
               ;; 原子与独占
               '("swp x0, x1, [x2]" (use def use))
               '("ldadd x0, x1, [x2]" (use def use))
               '("cas x0, x1, [x2]" (def+use use use))
               '("stxr w0, x1, [x2]" (def use use))
               ;; 系统
               '("mrs x0, nzcv" (def #f))
               '("msr nzcv, x0" (#f use))
               ;; 谓词计数器 (pn8 即 p8)
               '("ptrue pn8.b" (def))
               '("ld1b {z0.b-z1.b}, pn8/z, [x0]" (def use use))
               ;; 没有专门结构的操作数 (ast-form): MOPS 的写回、PSEL、ZA 切片的 Wv
               '("cpyfp [x0]!, [x1]!, x2!" (def+use def+use def+use))
               '("psel p1, p2, p3.d[w12, 1]" (def use use))
               '("mova za0h.b[w12, 1], p1/m, z1.b" (use use use)))])
       (check-equal? (roles (car c)) (cadr c) (car c))))

   (test-case "架构名: 寄存器 display 上的标号不改名, 另行报出 (names.rkt)"
     (define (lbl s) (ast-label s #f 0 no-srcloc))
     (define (reg k i) (ast-reg k i #f #f #f #f no-srcloc))
     ;; 解析器绕过: 寄存器位置上的 ast-label
     (define-values (ins bad)
       (architectural-names/labels g (ast-ins 'add #f (list (lbl 'x0) (reg 'x 1) (reg 'x 2)) no-srcloc)))
     (check-equal? bad '(x0))
     (check-true (ast-label? (car (ast-ins-operands ins))))
     ;; 架构名照改, 分支目标照旧
     (define-values (ins2 bad2)
       (architectural-names/labels g (ast-ins 'dmb #f (list (lbl 'ish)) no-srcloc)))
     (check-equal? bad2 '())
     (check-true (ast-name? (car (ast-ins-operands ins2))))
     (define-values (ins3 bad3)
       (architectural-names/labels g (ast-ins 'b #f (list (lbl 'done)) no-srcloc)))
     (check-equal? bad3 '())
     (check-true (ast-label? (car (ast-ins-operands ins3))))
     ;; 反过来: <label> 位置上的寄存器 (cbz x0, b1; 评审 2 V-5), 正常的不报
     (check-equal? (register-names-at-labels g (ast-ins 'cbz #f (list (reg 'x 0) (reg 'b 1)) no-srcloc)) '("b1"))
     (check-equal? (register-names-at-labels g (ast-ins 'adr #f (list (reg 'x 1) (reg 'd 2)) no-srcloc)) '("d2"))
     (check-equal? (register-names-at-labels g (ast-ins 'cbz #f (list (reg 'x 0) (lbl 'done)) no-srcloc)) '())
     (check-equal? (register-names-at-labels g (ast-ins 'add #f (list (reg 'x 0) (reg 'x 1) (reg 'x 2)) no-srcloc)) '()))

   (test-case "拒"
     (for ([l (list "add x0, x1, #4096, lsl #12" "and x0, x1, #0" "xtn2 v0.8b, v1.8h"
                    "shll v0.4s, v1.4h, #8" "ldr x0, [x1, #4095]" "ldp x0, x1, [x2, #4]"
                    "ld1d {z0.d}, p0/z, [x0, #8, mul vl]" "ld1 {v0.4s, v1.4s}, [x0], #16"
                    "ld1 {v0.s}[4], [x0], #4" "isb ish" "tbz w1, #32, 1f" "mov sp, xzr"
                    "mov w0, #0x12345678" "sdiv z0.s, p0/m, z0.s, z1.d" "add x0, x1, w2"
                    "sshr d0, d1, #0" "ldr x0, [x1, w2, lsl #3]" "and z0.d, z1.d, #0xff"
                    "movi v0.8b, #1, lsl #0")])
       (check-false (validates? l) l)))))

;; 评审 1 C 组: 每行按 clang 21 (llvm-mc) 与 GNU as 2.42 逐行汇编的判定 (两个都收才收)
(define review-c-tests
  (test-suite
   "评审 1 C 组 (clang 与 GNU as 的判定)"

   (test-case "收"
     (for ([l (list "fcmlt v0.2d, v1.2d, #0" "fcmeq d0, d1, #0" "cntd x0, all, mul #4"
                    "inch z0.h, all, mul #3" "ldr x0, [x1, x2, lsl #0]" "add x0, x1, #+0x10"
                    "ldr x0, [ x1, #8 ]" "tlbip vae1, x0, x1" "tlbip vae1, xzr, xzr"
                    "dup z0.b, #1, lsl #0" "sqrshr z0.b, {z0.s-z3.s}, #32"
                    "sqrshrn z0.h, {z0.d-z3.d}, #64" "psel p0, p1, p2.b[w12, 15]"
                    "psel pn8, pn9, p2.b[w12, 0]" "setp [x0]!, x1!, xzr" "swpp x0, x1, [x2]"
                    "b 8" "adrp x0, 4096" "adr x0, 3" "cntb x0, #31" "ptrue p0.s, #13"
                    "prfw #15, p0, [x0]" "add x0, x1, #- 4" "add x0, x1, # -4" "add w0, w1, #1, lsl#12"
                    "add x0, x1, w2, uxtw#2" "uxtb x0, w1" "ldr x0, [x1, x2, lsl#3]"
                    "zero {za0.h, za1.h}" "mrrs x30, xzr, ttbr0_el1" "sysp #0, c8, c0, #0, xzr, xzr"
                    "dsb #16" "msr daifset, #15" "dup z0.b, z1.b[63]" "dup z0.b, #255"
                    "ld2d {z0.d, z1.d}, p0/z, [x0, #14, mul vl]" "mrs x0, pmevcntr0_el0"
                    "fmov d0, #0.5" "and x0, x1, #0xff"
                    ;; Apple 写法的重定位输入 (C 组之后一度被拒)
                    "adrp x0, sym@PAGE" "add x0, x0, sym@PAGEOFF" "adrp x1, sym@GOTPAGE"
                    "ldr x1, [x1, sym@GOTPAGEOFF]")])
       (check-true (validates? l) l)))

   (test-case "拒"
     (for ([l (list "fcmeq p0.s, p0/z, z0.s, #0" "fcmpe s0, #0" "tlbip vae1"
                    "dup z0.b, #1, lsl #8" "sqrshr z0.b, {z0.s-z3.s}, #33"
                    "psel p0, p1, p2.h[w12, 8]" "psel pn8, p9, p2.b[w12, 0]"
                    "cpyfp [x0]!, [x1]!, xzr!" "setp [x0]!, xzr!, x2" "ldsetp xzr, x1, [x2]"
                    "rcwsetp x0, xzr, [x2]" "b 6" "cbz x0, 6" "adrp x0, 100" "cntb x0, #32"
                    "prfw #16, p0, [x0]" "uxtb x0, x1" "ld2d {z0.d, z1.d}, p0/z, [x0, #1, mul vl]"
                    "dup v0.4s, v1.s[4]" "ins v0.s[4], w0" "msr daifset, #16" "fmov d0, #0.1"
                    "fmov z0.s, #0.1" "ptrue p0.s, #32" "chkfeat x0"
                    ;; 两个汇编器都不认识的修饰 (评审 2 V-14, ceb10f42ba 当 :lo12: 的别名收)
                    "add x0, x0, #:lo12_nc:sym" "ldr x0, [x0, #:got_lo12_nc:sym]"
                    "ld1 {v0.4s-v1.2d}, [x0]" "and x0, x1, #:lo12:s" "ldr x31, [x0]"
                    "mrrs xzr, x5, ttbr0_el1" "zero {za5.s}" "ldr x0, [x0, #8]!" "ldp x0, x0, [x1]"
                    "stxr w0, x0, [x1]" "cpyp [x0]!, [x0]!, x2!" "mrrs x0, x1, midr_el1"
                    "msr midr_el1, x0" "mrs x0, s3_0_c15_c15_07")])
       (check-false (validates? l) l)))))

(module+ test
  (run-tests mrs-tests)
  (run-tests review-c-tests))
