#lang racket
(require "../driver/wiring.rkt")   ; 装配组件的接口 (docs/design-structure.md §5)

;; ============================================================
;; 符号表达式: sym±N、"带引号的名字"、ELF 重定位修饰、.±N、数字局部标号
;; ============================================================
;; 依赖链接器的 (外部/数据符号的加数、重定位修饰) 原样输出; 依赖本函数布局的 (.±N、本函数
;; 标号±N、1f/1b) 在前端改写成标号 (parser/util/local-refs.rkt), 之后的分配、调度、块重排
;; 按标号处理。判据: clang (ELF 与 Mach-O) 收下输出; 本机运行 .+8 两端之间插了溢出代码的程序。

(require "support/clang.rkt")   ; clang-accepts? (评审 2 S-6/S-14)
;; 本机运行的用例: macOS/aarch64 或 Linux/aarch64, 输出语法跟主机走
(require (only-in "support/native.rkt" native-aarch64? native-asm-syntax skip-native))
(define native-apple? (eq? native-asm-syntax 'apple))
(require rackunit
         rackunit/text-ui
         racket/runtime-path
         racket/file
         "../parser/util/ast.rkt"
         "../parser/component/frontend.rkt"
         "../grammar/util/normalize.rkt"
         "../grammar/util/validate.rkt"
         "../grammar/util/store.rkt")

(require (only-in "../assembler/component/assemble.rkt" assemble))   ; in-process 汇编
(define-runtime-path rktasm-root "..")

;; 汇编; 成功返回输出文本, 失败返回 (list 'error 报错文本)
(define (assemble-text src #:apple? [apple? #f])
  (define dir (make-temporary-file "asmp-symexpr-~a" 'directory))
  (dynamic-wind
    void
    (lambda ()
      (define in (build-path dir "in.asm"))
      (define out (build-path dir "out.s"))
      (call-with-output-file in (lambda (o) (display src o)))
      (define err (open-output-string))
      (define code
        (parameterize ([current-directory rktasm-root] [current-error-port err] [current-output-port err])
          (with-handlers ([exn:fail? (lambda (e) (display (exn-message e) err) 1)])
            (assemble (path->string in) #:input-syntax 'gnu #:asm-syntax (if apple? 'apple 'gnu)
                      #:output (path->string out)))))
      (if (zero? code) (file->string out) (list 'error (get-output-string err))))
    (lambda () (delete-directory/files dir))))

(define (lines asm)
  (for/list ([l (in-list (string-split asm "\n"))]
             #:when (regexp-match? #px"^\\s+[a-z]" l))
    (string-trim l)))

(define clang (find-executable-path "clang"))

(define (function . body)
  (string-append ".extern ext\n.asmp.function f export\n" (string-join body "\n") "\n  ret\n.asmp.end_function\n"))

(define (error-text src)
  (define r (parse-string src #:syntax 'gnu #:validate? #t))
  (string-join (for/list ([x (in-list (parse-results-items r))] #:when (parse-result-parse-error x))
                 (parse-error-message (parse-result-parse-error x)))
               "\n"))

(define (validates? line)
  (eq? (car (validate-text (current-grammar) (instruction-text line))) 'ok))

(define symbol-expression-tests
  (test-suite
   "符号表达式"

   (test-case "外部与数据符号的加数原样输出 (GNU 与 Apple)"
     (define src (string-append ".extern ext\n.section .rodata\ntbl:\n  .byte 1, 2, 3, 4\n  .quad tbl+2\n.text\n"
                                ".asmp.function f export\n  adrp x3, tbl+4\n  add x3, x3, #:lo12:tbl+4\n"
                                "  ldr x4, [x3, #:lo12:tbl-8]\n  bl ext+8\n  ret\n.asmp.end_function\n"))
     (define gnu (assemble-text src))
     (check-not-false (member "adrp x3, tbl+4" (lines gnu)))
     (check-not-false (member "add x3, x3, :lo12:tbl+4" (lines gnu)))
     (check-not-false (member "ldr x4, [x3, :lo12:tbl-8]" (lines gnu)))
     (check-not-false (member "bl ext+8" (lines gnu)))
     (check-true (clang-accepts? gnu))
     ;; Apple: 负加数 clang 汇编得过而 ld 拒 (评审 2 F-4), 报错; 其余照样
     (check-match (assemble-text src #:apple? #t) (list 'error (regexp #rx"加数须在 1 到 8388607 之间")))
     (define apple (assemble-text (string-replace src "tbl-8" "tbl+8") #:apple? #t))
     (check-not-false (member "adrp x3, _tbl@PAGE+4" (lines apple)))
     (check-not-false (member "add x3, x3, _tbl@PAGEOFF+4" (lines apple)))
     (check-not-false (member "ldr x4, [x3, _tbl@PAGEOFF+8]" (lines apple)))
     (check-not-false (member "bl _ext+8" (lines apple)))
     (check-true (clang-accepts? apple #:apple? #t)))

   (test-case "GNU 输入的 adrp x0, sym 是页重定位: Apple 输出写 @PAGE (原先没有, clang 拒)"
     (define apple (assemble-text (function "  adrp x0, ext" "  add x0, x0, #:lo12:ext") #:apple? #t))
     (check-not-false (member "adrp x0, _ext@PAGE" (lines apple)))
     (check-true (clang-accepts? apple #:apple? #t)))

   (test-case "Apple 写法的重定位输入 (C 组之后被校验拒)"
     (define gnu (assemble-text (function "  adrp x0, ext@PAGE" "  add x0, x0, ext@PAGEOFF+8"
                                          "  adrp x1, ext@GOTPAGE" "  ldr x1, [x1, ext@GOTPAGEOFF]")))
     (check-equal? (filter (lambda (l) (regexp-match? #rx"ext" l)) (lines gnu))
                   '("adrp x0, ext" "add x0, x0, :lo12:ext+8" "adrp x1, :got:ext" "ldr x1, [x1, :got_lo12:ext]")))

   (test-case "带引号的名字"
     (define src ".extern \"foo bar\"\n.asmp.function f export\n  bl \"foo bar\"\n  adrp x0, \"foo bar\"+8\n  ret\n.asmp.end_function\n")
     (check-not-false (member "bl \"foo bar\"" (lines (assemble-text src))))
     (define apple (assemble-text src #:apple? #t))
     (check-not-false (member "adrp x0, \"_foo bar\"@PAGE+8" (lines apple)))
     (check-true (clang-accepts? apple #:apple? #t)))

   (test-case "只有 ELF 有的重定位修饰: GNU 输出, Apple 报错"
     (define src (string-append ".extern sym, tv\n.asmp.function f export\n"
                                "  movz x0, #:abs_g1:sym+16\n  movk x0, #:abs_g0_nc:sym+16\n"
                                "  add x1, x1, #:tprel_hi12:tv, lsl #12\n  add x1, x1, #:tprel_lo12_nc:tv\n"
                                "  ldr x2, [x1, #:tprel_lo12:tv]\n  ret\n.asmp.end_function\n"))
     (define gnu (assemble-text src))
     (check-not-false (member "movz x0, :abs_g1:sym+16" (lines gnu)))
     ;; 后面跟移位时写 # (不写 clang 拒)
     (check-not-false (member "add x1, x1, #:tprel_hi12:tv, LSL #12" (lines gnu)))
     (check-true (clang-accepts? gnu))
     (check-match (assemble-text src #:apple? #t) (list 'error (regexp #rx"Mach-O 没有 :abs_g1:"))))

   (test-case "重定位修饰的位置 (clang 与 GNU as 对拍定的表)"
     (for ([l (list "adrp x0, :got:sym" "ldr x0, :got:sym" "ldr x0, [x0, #:got_lo12:sym]"
                    "movz x0, #:abs_g0_s:sym" "movk w0, #:abs_g1_nc:sym" "movz x0, #:abs_g3:sym"
                    "add x0, x0, #:tprel_hi12:sym, lsl #12" "ldr x0, [x0, #:tprel_lo12:sym]"
                    "adrp x0, :tlsdesc:sym" "add x0, x0, #:tlsdesc_lo12:sym" "add x0, x0, #:lo12:sym + 8")])
       (check-true (validates? l) l))
     (for ([l (list "b :got:sym" "movk x0, #:abs_g0_s:sym" "movz w0, #:abs_g3:sym" "add x0, x0, #:got_lo12:sym"
                    "ldr q0, [x0, #:tprel_lo12:sym]" "adr x0, :got:sym" "movz x0, #:abs_g1:sym, lsl #16")])
       (check-false (validates? l) l)))

   (test-case ".±N、b .、本函数标号±N、数字局部标号改写成标号"
     (define asm (assemble-text (function "  cbz x0, .+8" "  add x1, x1, #1" "  adr x2, ."
                                          "  b loop+4" "loop:" "  add x4, x4, #1" "  sub x5, x5, #1"
                                          "  cbnz x4, loop" "  cbz x6, 1f" "  add x7, x7, #1" "1:" "  b 2f" "2:")))
     (define ls (lines asm))
     ;; .+8 与 . 落在 adr 上 (同一个合成标号)
     (check-equal? (cadr (regexp-match #px"cbz x0, (\\S+)" asm)) (cadr (regexp-match #px"adr x2, (\\S+)" asm)))
     (check-true (regexp-match? #px"(?m:^(\\S+__asmp_at1):\\s*\n\\s+adr x2,)" asm) asm)
     ;; loop+4 落在 sub 上
     (check-true (regexp-match? #px"(?m:__asmp_at2:\\s*\n\\s+sub x5, x5, #1)" asm) asm)
     (check-true (regexp-match? #px"(?m:__asmp_n1_0:\\s*\n)" asm) asm)
     (check-true (clang-accepts? asm)))

   (test-case ".±N 与标号±N 的报错"
     (define (err . body) (error-text (apply function body)))
     (check-regexp-match #rx"不是 4 的倍数" (err "  b .+6"))
     (check-regexp-match #rx"区间里有 .save" (err "  cbz x0, .+12" "  .save x19" "  add x1, x1, #1" "  .restore x19"))
     ;; 评审 3 V-17(b): 区间里是报错的行 (函数代码里的 .inst) 时原先写 "区间里有 ?"
     (check-regexp-match #rx"区间里有 一行报错的内容" (err "  b .+8" "  .inst 0xd503201f" "  nop"))
     (check-false (regexp-match? #rx"区间里有 \\?" (err "  b .+8" "  .inst 0xd503201f" "  nop")))
     (check-regexp-match #rx"目标在函数之外" (err "  b .+400"))
     (check-regexp-match #rx"往后没有 3:" (err "  b 3f"))
     (check-regexp-match #rx"往前没有 4:" (err "  b 4b"))
     (check-regexp-match #rx"加数不是 4 的倍数" (err "  b loop+2" "loop:" "  nop"))
     (check-regexp-match #rx"另一个函数里的位置"
                         (error-text (string-append ".asmp.function g export\ng:\n  ret\n.asmp.end_function\n"
                                                    (function "  bl g+4"))))
     (check-regexp-match #rx"只能用在函数里" (error-text ".data\nv:\n  .quad .\n")))

   ;; 评审 2 V-1: 整数 PC 偏移改写成标号 (同 .+N); ADRP 的整数两个汇编器含义不同, 报错
   (test-case "整数 PC 偏移"
     (define asm (assemble-text (function "  cbz x0, #8" "  add x1, x1, #1" "  adr x2, #0" "  tbz x3, #1, #8"
                                          "  ldr x4, #-16" "  b.ne #-8")))
     (check-pred string? asm)
     (for ([pat (list #px"cbz x0, (\\S+__asmp_at\\d+)" #px"b\\.ne (\\S+__asmp_at\\d+)" #px"adr x2, (\\S+__asmp_at\\d+)"
                      #px"tbz x3, #1, (\\S+__asmp_at\\d+)" #px"ldr x4, (\\S+__asmp_at\\d+)")])
       (check-true (regexp-match? pat asm) (format "~a\n~a" pat asm)))
     (check-true (clang-accepts? asm))
     (check-regexp-match #rx"adrp 的整数偏移" (error-text (function "  adrp x0, #4096")))
     (check-regexp-match #rx"目标在函数之外" (error-text (function "  b #4000"))))

   ;; 评审 2 F-5/F-6/F-9/F-10/F-13/F-15: 前端的写法与报错
   (test-case "前端写法: @PAGE 的位置、数字标号、保留名、引号名"
     (define (err . body) (error-text (apply function body)))
     ;; F-5: @PAGE 只用于 adrp (原先 ldr x0, sym@PAGE 校验过, ELF 输出丢了重定位); 小写后缀收
     (check-regexp-match #rx"不能写重定位 :pg_hi21:" (err "  ldr x0, ext@PAGE"))
     (check-not-false (member "add x0, x0, :lo12:ext" (lines (assemble-text (function "  add x0, x0, ext@pageoff")))))
     (check-regexp-match #rx"relocation modifiers are not allowed in data" (error-text ".data\nt:\n  .quad :lo12:ext\n"))
     ;; F-6: adrp 的 . 与数字标号是页重定位 (Apple 原先缺 @PAGE, clang 拒); :lo12:1f、1f + 4 收; 1F 拒
     (define apple (assemble-text (function "  adrp x0, 1f" "  add x0, x0, :lo12:1f" "  adrp x1, ." "  b 1f + 4" "1:" "  nop" "  nop")
                                  #:apple? #t))
     (check-pred string? apple)
     (check-true (regexp-match? #px"adrp x0, \\S+__asmp_n1_0@PAGE" apple) apple)
     (check-true (regexp-match? #px"adrp x1, \\S+__asmp_at\\d+@PAGE" apple) apple)
     (check-true (clang-accepts? apple #:apple? #t))
     (check-regexp-match #rx"方向写小写" (err "  b 1F" "1:" "  nop"))
     ;; F-9: __asmp_ 前缀留给合成标号 (原先同名时分支目标静默改变)
     (check-regexp-match #rx"留给 rktasm 的合成标号" (err "__asmp_at1:" "  nop"))
     (check-regexp-match #rx"留给 rktasm 的合成标号" (err "  b __asmp_at1"))
     ;; F-10: 与寄存器同名的符号加引号 (原先输出 bl x0, llvm-mc 拒)
     (define gnu (assemble-text (string-append ".extern \"x0\"\n" (function "  bl \"x0\""))))
     (check-not-false (member "bl \"x0\"" (lines gnu)) gnu)
     (check-true (clang-accepts? gnu))
     ;; F-13: 报错不再借内部写法、不泄漏合成名
     (check-regexp-match #rx"符号加数须为整数: \\+bad" (err "  adrp x0, ext@PAGE+bad"))
     (check-regexp-match #rx"目标在另一个函数里"
                         (error-text (string-append ".asmp.function g export\ng:\n1:\n  ret\n.asmp.end_function\n"
                                                    (function "  b 1b"))))
     (check-equal? (error-text ".text\n1:\n  nop\n") "")
     ;; 评审 3 F-13: 目标在模块级数据段 (不在任何函数里) 照常引用 (原先也报 "在另一个函数里")
     (define data-ref (assemble-text (string-append ".section .rodata\n.p2align 3\n1:\n  .quad 42\n.text\n"
                                                    (function "  adrp x0, 1b" "  ldr x0, [x0, :lo12:1b]"))))
     (check-pred string? data-ref)
     (check-true (regexp-match? #px"adrp x0, (__asmp_n1_0)\n\\s*ldr x0, \\[x0, :lo12:__asmp_n1_0\\]" data-ref) data-ref)
     (check-true (clang-accepts? data-ref))
     ;; 评审 3 F-10: 模块级数据 .quad L1, L2 / .quad 1b, 2b 引用函数里的标号 (br 跳转表); 原先这些块
     ;; 被删, 数据原样写 L1 (函数里输出 Lf$L1), 链接报 undefined reference
     (for ([labels (in-list '(("L1" "L2") ("1" "2")))])
       (define-values (d1 d2) (apply values labels))
       (define ref (lambda (d) (if (equal? d "1") "1b" (if (equal? d "2") "2b" d))))
       (define table (assemble-text (string-append ".text\n.globl f\nf:\n  adrp x1, jt\n  add x1, x1, :lo12:jt\n"
                                                   "  ldr x1, [x1, x0, lsl #3]\n  br x1\n"
                                                   d1 ":\n  mov x0, #11\n  ret\n" d2 ":\n  mov x0, #22\n  ret\n"
                                                   ".section .rodata\n.p2align 3\njt:\n  .quad " (ref d1) ", " (ref d2) "\n")))
       (check-pred string? table)
       (define m (regexp-match #px"\\.8byte (\\S+), (\\S+)" table))
       (check-not-false m table)
       (when m
         (for ([n (in-list (cdr m))])
           (check-true (regexp-match? (pregexp (string-append "(?m:^" (regexp-quote n) ":)")) table) n)))
       (check-true (clang-accepts? table)))
     ;; F-15: 寄存器列表的元素后缀大小写须一致 (clang 拒 "mismatched register size suffix")
     (check-regexp-match #rx"大小写不一致" (err "  ld2 {v0.S, V1.s}[1], [x0]")))

   ;; 评审 2 V-12: #+ 只对整数 (原先套到浮点, fmov d0, #+1.0 clang 拒)
   (test-case "#+ 写法只用于整数"
     (check-true (validates? "add x0, x1, #+4"))
     (check-false (validates? "fmov d0, #+1.0")))

   ;; 评审 2 F-3: 原先跳过标号与首条指令之间的 .p2align/.save/.quad (.-N 方向报错, 两向不一致)
   (test-case "标号±N: 标号到首条指令之间只许标号"
     (define (err . body) (error-text (apply function body)))
     (check-regexp-match #rx"loop 与它之后的第一条指令之间有 .align"
                         (err "  b loop+4" "loop:" "  .p2align 4" "  nop" "  nop"))
     (check-regexp-match #rx"loop 与它之后的第一条指令之间有 .save"
                         (err "  b loop+4" "loop:" "  .save x19" "  nop" "  .restore x19"))
     (check-equal? (err "  b loop+4" "loop:" "inner:" "  nop" "  nop") ""))

;; 评审 3 F-12: Mach-O 的条件分支、cbz/tbz、adr、字面量 ldr 没有指向别的符号的重定位, 只能指向
   ;; 本函数 (同一个 atom); 原先照写, clang 拒。ELF 段名原样写出, clang 拒
   (test-case "Apple: 条件分支、cbz、adr、字面量 ldr 只能指向本函数; ELF 段名"
     (for ([body (list "  b.eq ext" "  cbz x0, ext" "  tbz x0, #1, ext" "  adr x0, ext" "  ldr x0, ext" "  b.ne g")])
       (define r (assemble-text (string-append ".asmp.function g export\ng:\n  ret\n.asmp.end_function\n" (function body))
                                #:apple? #t))
       (check-true (and (pair? r) (regexp-match? #rx"只能指向本函数里的位置" (cadr r))) body))
     ;; 本函数的标号与函数名本身收
     (define ok (assemble-text (function "loop:" "  subs x0, x0, #1" "  b.ne loop" "  cbnz x0, f" "  adr x1, loop")
                               #:apple? #t))
     (check-pred string? ok)
     (check-true (clang-accepts? ok #:apple? #t))
     ;; ELF 段名按族换成 Mach-O 的段, 不认识的报错
     (define sec (assemble-text (string-append ".section .rodata.cst16,\"aM\",@progbits,16\n.p2align 4\nc16:\n  .quad 1, 2\n.text\n"
                                               (function "  adrp x0, c16" "  ldr q0, [x0, :lo12:c16]"))
                                #:apple? #t))
     (check-pred string? sec)
     (check-true (regexp-match? #rx"[.]section __TEXT,__const" sec) sec)
     (check-true (clang-accepts? sec #:apple? #t))
     (define bad (assemble-text (string-append ".section .init_array,\"aw\"\n  .quad 0\n.text\n" (function "  nop")) #:apple? #t))
     (check-true (and (pair? bad) (regexp-match? #rx"不认 ELF 段名" (cadr bad))) (format "~s" bad)))

   ;; 评审 3 F-14、F-15、F-17、F-21 与数据段里指令的报错
   (test-case "代码段名、函数外的函数指示、带引号的名字、修饰里的空白"
     (define (err-of src) (let ([r (assemble-text src)]) (if (pair? r) (cadr r) "")))
     ;; F-14: __TEXT,__text 与 .text.hot 是代码段 (原先当数据段, 函数报 "指令在函数定义外"); 按段输出见
     ;; text-section-test.rkt
     (define gnu-fn ".globl f\n.type f, %function\nf:\n  mov x0, #42\n  ret\n.size f, .-f\n")
     (check-pred string? (assemble-text (string-append ".section __TEXT,__text\n" gnu-fn)))
     (check-pred string? (assemble-text (string-append ".section .text.hot,\"ax\",%progbits\n" gnu-fn)))
     ;; F-15: 函数外的 .save、.frame 一类原先静默丢掉
     (for ([d (list ".save all" ".restore all" ".frame 16")])
       (check-regexp-match #rx"只能写在函数里" (err-of (string-append d "\n" (function "  nop"))) d))
     ;; F-17: 带引号的 "." 与 "1f" 是普通符号名 (两个汇编器都这样读), 原先 bl "." 静默调本条指令
     (check-regexp-match #rx"普通符号" (error-text (function "  bl \".\"")))
     (check-regexp-match #rx"普通符号" (error-text (function "  bl \"1f\"")))
     (define q (assemble-text (string-append ".extern \"foo bar\"\n.section .rodata\np:\n  .quad \"foo bar\"+8\n  .word \"foo bar\"\n.text\n"
                                             (function "  bl \"foo bar\""))))
     (check-pred string? q)
     (check-true (regexp-match? #rx"[.]8byte \"foo bar\"[+]8" q) q)
     (check-true (clang-accepts? q))
     ;; F-21: 修饰里的空白 (两个汇编器都收), 原先 :lo12: ext 校验拒、: lo12:ext 解析拒
     (for ([l (list "  add x0, x0, :lo12: ext" "  add x0, x0, : lo12:ext" "  ldr x0, [x0, :lo12 :ext]" "  movz x0, #:abs_g1: ext")])
       (define asm (assemble-text (function l)))
       (check-pred string? asm l)
       (when (string? asm)
         (check-true (regexp-match? #rx":(lo12|abs_g1):ext" asm) asm)
         (check-true (clang-accepts? asm) l)))
     ;; 函数里切到数据段后的指令: 输入写错, 报错不附 "按 MRS 汇编语法合法" (原先附上)
     (define e (error-text (string-append ".globl f\n.type f, %function\nf:\n  nop\n.section .rodata\n  add x0, x0, #1\n")))
     (check-regexp-match #rx"instruction in a data section" e)
     (check-false (regexp-match? #rx"按 MRS" e) e))

   ;; 评审 2 F-2/F-16: GNU 风格函数 (没有 .size 收尾) 中途切到 .rodata 定义表, 原先 tbl 被当成
   ;; 函数内标号 (tbl+8 改写到代码上), 表连同段切换被 CFG 丢掉, tbl 并到后面代码块的标号
   (test-case "函数中途的数据段: 表提到函数外, tbl+N 留给链接器"
     (define gnu (assemble-text data-midway-source))
     (check-not-false (member "adrp x0, tbl+8" (lines gnu)) gnu)
     (check-true (regexp-match? #px"(?m:^\\.section \\.rodata\n.*tbl:\n\\.8byte 11, 22\n\\.section \\.text$)" gnu) gnu)
     (check-false (regexp-match? #rx"__asmp_at" gnu) gnu)
     (check-true (clang-accepts? gnu))
     (define apple (assemble-text data-midway-source #:apple? #t))
     (check-not-false (member "adrp x0, _tbl@PAGE+8" (lines apple)) apple)
     (check-true (clang-accepts? apple #:apple? #t)))

   ;; 评审 2 F-16/F-17: 函数里代码段的数据与不认识的指示原先静默丢掉
   (test-case "函数里代码段的数据、不认识的指示: 报错; 只有数的填充指示在函数外原样输出"
     (define (err . body) (error-text (apply function body)))
     (check-regexp-match #rx"inside a function's code" (err "  .inst 0xd503201f"))
     (check-regexp-match #rx"inside a function's code" (err "  .quad 1"))
     (check-regexp-match #rx"inside a function's code" (err "  .zero 8"))
     (check-regexp-match #rx"unsupported directive: .cfi_startproc" (err "  .cfi_startproc"))
     (check-regexp-match #rx"unsupported directive: .weak" (error-text ".weak f\n"))
     (define gnu (assemble-text (string-append ".data\nbuf:\n  .zero 16\n  .balign 8\n  .fill 2, 4, 7\n.text\n  .inst 0xd503201f\n"
                                              (function "  adrp x0, buf"))))
     (check-pred string? gnu)
     (for ([l (list ".zero 16" ".p2align 3" ".fill 2, 4, 7" ".inst 0xd503201f")])
       (check-true (regexp-match? (regexp (regexp-quote l)) gnu) l))
     (check-true (clang-accepts? gnu)))))

(define data-midway-source
  (string-append ".text\n.globl f\nf:\n  adrp x0, tbl+8\n  add x0, x0, :lo12:tbl+8\n  ldr x0, [x0]\n"
                 "  cbz x0, 1f\n.section .rodata\ntbl:\n  .quad 11, 22\n.text\n1:\n"
                 "  add x0, x0, #1\n  add x0, x0, #2\n  add x0, x0, #3\n  ret\n"))

;; ------------------------------------------------------------
;; 本机运行: cbz x0, .+8 两端之间有溢出的重新装载
;; ------------------------------------------------------------
;; 40 个值同时存活逼出溢出; cbz 跳过 "加 v0" (v0 溢出, 它前面插了重新装载)。输出里 cbz
;; 的目标若按字节 (.+8) 写, 落在 "加 v0" 本身 (装载之后); 改写成标号后落在 "加 1"

(define skip-source
  (string-append
   ".asmp.function sk abi=aapcs64 export\nsk:\n  .save all\n  mov fp, sp\n  mov x.p, x1\n"
   (string-append* (for/list ([i 40]) (format "  ldr x.v~a, [x.p, #~a]\n" i (* 8 i))))
   "  mov x.s, #0\n  cbz x0, .+8\n  add x.s, x.s, x.v0\n  add x.s, x.s, #1\n"
   (string-append* (for/list ([i (in-range 1 40)]) (format "  add x.s, x.s, x.v~a\n" i)))
   "  str x.s, [x.p]\n  .restore all\n  ret\n.asmp.end_function\n"))

(define skip-harness #<<C
#include <stdint.h>
#include <stdio.h>
void sk(uint64_t flag, uint64_t *v);
int main(void){
  uint64_t v[40]; long bad=0;
  for(int t=0;t<200;t++){
    uint64_t want=1;
    for(int i=0;i<40;i++){ v[i]=0x1000u*(i+1)+t; if(i) want+=v[i]; }
    uint64_t flag=t&1; if(flag) want+=v[0];
    sk(flag,v);
    if(v[0]!=want) bad++;
  }
  printf("bad=%ld\n",bad); return bad!=0;
}

C
  )

(define native-tests
  (test-suite
   "本机运行"
   (test-case "cbz x0, #8 (整数 PC 偏移) 两端之间插了溢出代码"
     ;; 评审 2 V-1: 整数偏移原先校验过就原样输出, 本机实测 100/200 错
     (cond
       [(not (and (native-aarch64?) clang))
        (skip-native "cbz x0, #8 的本机运行 (需 macOS 或 Linux 的 aarch64 与 clang)")]
       [else
        (define asm (assemble-text (string-replace skip-source "cbz x0, .+8" "cbz x0, #8") #:apple? native-apple?))
        (check-pred string? asm)
        (define dir (make-temporary-file "asmp-symexpr-native-~a" 'directory))
        (dynamic-wind
          void
          (lambda ()
            (define s (build-path dir "sk.s"))
            (define c (build-path dir "h.c"))
            (define exe (build-path dir "h"))
            (call-with-output-file s (lambda (o) (display asm o)))
            (call-with-output-file c (lambda (o) (display skip-harness o)))
            (check-true (system* clang "-O1" (path->string c) (path->string s) "-o" (path->string exe)))
            (check-true (parameterize ([current-output-port (open-output-nowhere)]) (system* exe))))
          (lambda () (delete-directory/files dir)))]))
   (test-case ".+8 两端之间插了溢出代码"
     (cond
       [(not (and (native-aarch64?) clang))
        (skip-native ".+8 的本机运行 (需 macOS 或 Linux 的 aarch64 与 clang)")]
       [else
        (define asm (assemble-text skip-source #:apple? native-apple?))
        (check-pred string? asm)
        (define dir (make-temporary-file "asmp-symexpr-native-~a" 'directory))
        (dynamic-wind
          void
          (lambda ()
            (define s (build-path dir "sk.s"))
            (define c (build-path dir "h.c"))
            (define exe (build-path dir "h"))
            (call-with-output-file s (lambda (o) (display asm o)))
            (call-with-output-file c (lambda (o) (display skip-harness o)))
            (check-true (system* clang "-O1" (path->string c) (path->string s) "-o" (path->string exe)))
            (check-true (parameterize ([current-output-port (open-output-nowhere)]) (system* exe))))
          (lambda () (delete-directory/files dir)))]))
   ;; 评审时 rktasm 输出返回 tbl 位置上的指令编码 0xd65f03c091000c06; clang 直接汇编同源返回 28
   (test-case "函数中途的数据段: 本机运行"
     (cond
       [(not (and (native-aarch64?) clang))
        (skip-native "函数中途数据段的本机运行 (需 macOS 或 Linux 的 aarch64 与 clang)")]
       [else
        (define asm (assemble-text data-midway-source #:apple? native-apple?))
        (check-pred string? asm)
        (define dir (make-temporary-file "asmp-symexpr-native-~a" 'directory))
        (dynamic-wind
          void
          (lambda ()
            (define s (build-path dir "f.s"))
            (define c (build-path dir "h.c"))
            (define exe (build-path dir "h"))
            (call-with-output-file s (lambda (o) (display asm o)))
            (call-with-output-file c
              (lambda (o) (display "#include <stdint.h>\nuint64_t f(void);\nint main(void){ return f() == 28 ? 0 : 1; }\n" o)))
            (check-true (system* clang "-O1" (path->string c) (path->string s) "-o" (path->string exe)))
            (check-true (system* exe)))
          (lambda () (delete-directory/files dir)))]))))

;; 评审 3 V-14/V-16: 新收的写法按 clang 与 GNU as 的值输出 (2026-11-12 逐行比过 llvm-mc 21 的编码,
;; 1100 余行 0 处不同)
(define (rendered-instruction line)
  (define text (assemble-text (string-append ".asmp.function f export\nf:\n  " line "\n  ret\n.asmp.end_function\n")))
  (and (string? text)
       (for/first ([l (in-list (string-split text "\n"))]
                   #:when (regexp-match? #px"^\\s+[a-z]" l)
                   #:unless (regexp-match? #px"^\\s+(ret|\\.)" l))
         (string-trim l))))

(define value-tests
  (test-suite
   "新收写法的取值 (评审 3 V-14/V-16)"
   (test-case "下标、#[ ]、字符转义、无 # 的表达式、浮点指数"
     (for ([c (in-list '(("mov v0.s[1+1], w0" #rx"v0\\.s\\[2\\]")
                         ("ld1 {v0.s}[1+1], [x0]" #rx"\\[2\\]")
                         ("mov x0, #[1+2]" #rx"#3$")
                         ("mov x0, #[2]*3" #rx"#6$")
                         ("mov x0, #'\\n'" #rx"#10$")
                         ("mov x0, #'\\0'" #rx"#48$")
                         ("ldr x0, [x1, 2*4]" #rx"\\[x1, #8\\]")
                         ("add x0, x1, (8)" #rx"#8$")
                         ("adds w0, w2, 0-2, lsl 12" #px"(?i:#-2, lsl #12)$")
                         ("fmov d0, #1e1" #rx"#10\\.0$")
                         ("fmov d0, #.5e1" #rx"#5\\.0$")
                         ("fmov d0, #0.5000000000000000000000001" #rx"#0\\.5$")
                         ("dup z0.b, #0xffffffffffffffff" #rx"#-1$|#0xffffffffffffffff$|#18446744073709551615$")))])
       (define out (rendered-instruction (car c)))
       (check-not-false out (car c))
       (when out (check-regexp-match (cadr c) out (car c)))))))

(module+ test
  (run-tests value-tests)
  (void (run-tests symbol-expression-tests))
  (void (run-tests native-tests)))
