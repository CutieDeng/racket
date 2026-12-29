#lang racket
(require "../driver/wiring.rkt")   ; 装配组件的接口 (docs/design-structure.md §5)

(require rackunit
         rackunit/text-ui
         racket/runtime-path
         "../parser/component/frontend.rkt"
         "../parser/util/ast.rkt"
         "../semantic/util/control-flow.rkt"
         "../semantic/util/inline.rkt"
         "../pipeline/component/pipeline.rkt"
         "../pipeline/component/regalloc/abi-config.rkt"
         "../codegen/component/emit.rkt"
         racket/pvector
         racket/set
         (only-in "../grammar/util/grammar.rkt" build-grammar grammar-rules grammar-index encoding-symbols)
         (prefix-in cli: "../assembler/component/assemble.rkt")
         (only-in "../codegen/util/emit.rkt" debug-reg-id->name debug-register-byte-size)
         (only-in "../pipeline/util/regalloc/types.rkt" make-fpr make-gpr make-virtual-fpr)
         (only-in "support/clang.rkt" clang-accepts?)
         ;; 本机运行的用例: macOS/aarch64 或 Linux/aarch64, 输出语法跟主机走
         (only-in "support/native.rkt" native-aarch64? native-macos-aarch64? native-asm-syntax))

;; ============================================================
;; GNU frontend tests
;; ============================================================

(define-runtime-path gnu-basic-fixture "fixtures/gnu-basic.asm")
(define-runtime-path standalone-hello-source "../example/011-gnu-standalone-hello.asm")
(define-runtime-path macos-hello-source "../example/012-macos-standalone-hello.asm")
(define-runtime-path deflate-asm-source "../example/013-deflate-fixed-fast.asm")
(define-runtime-path deflate-chain-asm-source "../example/019-deflate-fixed-chain.asm")
(define-runtime-path abi-config-source "../config/abi.rktd")
(define-runtime-path assembly-grammar-source "../syntax/data/generated/assembly-grammar.rktd")

(define (parse-gnu source #:validate? [validate? #t])
  (parse-string source
                #:source 'gnu-test
                #:syntax 'gnu
                #:validate? validate?))

(define (ok-items results)
  (for/list ([r (in-list (parse-results-items results))]
             #:when (parse-result-ok? r))
    (parse-result-instruction r)))

(define (instructions results)
  (filter ast-ins? (ok-items results)))

(define (compile-functions items config)
  (default-abi-name 'aapcs64)
  (define cfg (expand-inline-cfg (build-cfg items)))
  (parameterize ([current-emit-config config])
    (string-join
     (for/list ([i (in-range (cfg-function-count cfg))])
       (define fn (cfg-get-function cfg i))
       (emit-function/result (run-pipeline fn default-pipeline-config)))
     "\n\n")))

;; 经 CLI 的解析、CFG、分配三段, 返回输出的函数名
(define (regalloc-stage-function-names src)
  (define path (make-temporary-file "asmp-refs-~a.asm"))
  (call-with-output-file path (lambda (out) (display src out)) #:exists 'truncate)
  (parameterize ([abi-config-path abi-config-source]
                 [default-abi-name 'aapcs64])
    (reload-abi-config abi-config-source #:force? #t)
    (define opts (struct-copy cli:as-options cli:default-as-options [input-syntax 'gnu]))
    (define parse-result (cli:run-parse-stage path opts))
    (define cfg-result
      (cli:run-cfg-stage (cli:parse-stage-result-items parse-result) path opts))
    (define regalloc-result
      (cli:run-regalloc-stage (cli:cfg-stage-result-cfg cfg-result)
                              (cli:cfg-stage-result-functions cfg-result)
                              opts))
    (map asm-function-name (cli:regalloc-stage-result-functions regalloc-result))))

(define gnu-frontend-tests
  (test-suite
   "GNU frontend -> shared AST"

   (test-case "GNU function lowers to function/label/instruction directives"
     (define results
       (parse-gnu #<<ASM
.text
.globl add1
.type add1, %function
add1:
  add x0, x0, #1
  ret
.size add1, .-add1
ASM
                  ))
     (check-equal? (parse-results-error-count results) 0)
     (define items (ok-items results))
     (check-equal? (map ast-ins-mnemonic (instructions results)) '(add ret))
     (define fn
       (for/first ([item (in-list items)]
                   #:when (and (ast-directive? item)
                               (eq? (ast-directive-kind item) 'function)))
         item))
     (check-not-false fn)
     (check-equal? (ast-directive-kind fn) 'function)
     (check-equal? (ast-directive-name fn) 'add1)
     (check-true (hash-ref (ast-directive-args fn) 'export #f))
     (check-equal? (ast-directive-kind (last items)) 'end-function)
     (define cfg (build-cfg items))
     (check-equal? (cfg-get-info cfg 'module-items '()) '()))

   ;; 评审 2 V-5: 寄存器名写在标号位置, 原先输出 cbz x0, b1 而 b1: 改名成 Lf$b1 (未定义符号)。
   ;; 评审 3 V-6 按实测改 (clang 21 与 GNU as 2.42, 25 个名字 × 9 种标号位置): GPR/FPR 名在 ADR/ADRP
   ;; 之外 clang 拒; ADR/ADRP 的标号取任何寄存器名都收, 其余位置 z/p/pn 收 (原先都拒);
   ;; zt0、nzcv、vgx2、vg 在 ADR/ADRP 之外 clang 拒 (原先收)
   (test-case "register names at label positions"
     (define (errors line name)
       (parse-results-error-count (parse-gnu (format "f:\n    ~a\n    ret\n~a:\n    ret\n" line name))))
     (for ([line (in-list '("cbz x0, b1" "b B1" "tbz x0, #3, h4" "ldr x0, s1" "b sp" "b.eq v0.4s"))])
       (check-equal? (errors line (last (string-split line))) 1 line))
     (for ([line (in-list '("b zt0" "cbz x0, NZCV" "tbz x0, #1, vgx2" "prfm pldl1keep, vg" "ldr x0, Zt0"))])
       (check-equal? (errors line (last (string-split line))) 1 line))
     (for ([line (in-list '("adr x1, d2" "adrp x0, sp" "adr x0, v0.4s" "b z1" "cbz x0, p0.d" "b.eq PN8"
                            "tbz x0, #1, z0.B" "adr x0, zt0" "adrp x0, nzcv" "b zt1"))])
       (check-equal? (errors line (last (string-split line))) 0 line))
     (check-equal? (parse-results-error-count (parse-gnu "f:\n    cbz x0, done\ndone:\n    ret\n")) 0)
     ;; 改成标号的输出: 与定义同名 (输出时 . 换成 _), clang 收
     (define dir (make-temporary-file "asmp-reglabel-~a" 'directory))
     (define in (build-path dir "f.asm"))
     (define out (build-path dir "f.s"))
     (call-with-output-file in
       (lambda (o) (display ".globl f\nf:\n    adr x0, x1\n    cbz x0, p0.d\n    b z1\nx1:\n    nop\np0.d:\n    nop\nz1:\n    ret\n" o)))
     (check-equal? (parameterize ([current-error-port (open-output-nowhere)])
                     (cli:assemble (path->string in) #:output (path->string out)))
                   0)
     (define text (file->string out))
     (for ([n (in-list '("x1" "p0_d" "z1"))])
       (check-true (regexp-match? (pregexp (string-append "(?m:^\\s+[a-z.]+\\s.*Lf\\$" (regexp-quote n) "$)")) text) n)
       ;; ELF 输出的本函数标号是 .L<函数>$<标号> (评审 3 F-20)
       (check-true (regexp-match? (pregexp (string-append "(?m:^\\.Lf\\$" (regexp-quote n) ":)")) text) n))
     (check-true (clang-accepts? text) text)
     (delete-directory/files dir))

   ;; 标号取条件、移位、扩展名 (评审 2 V-24 时发现): 解析器读成条件/移位/扩展, 原先输出 b LSL
   ;; (未定义符号), 定义处的块当不可达删掉。clang 在 cbz/tbz/ldr 字面量/CMPBR 的标号位置把移位、
   ;; 扩展名读成移位/扩展: 拒
   (test-case "labels named like conditions, shifts and extends"
     (define dir (make-temporary-file "asmp-kwlabel-~a" 'directory))
     (define in (build-path dir "f.asm"))
     (define out (build-path dir "f.s"))
     (call-with-output-file in
       (lambda (o)
         (display (string-append ".globl f\nf:\n    cbz x0, eq\n    b.ne lsl\n    adr x1, Uxtw\n"
                                 "    tbz x0, #1, NE\n    b.eq LSL\neq:\n    ret\nlsl:\n    ret\n"
                                 "Uxtw:\n    ret\nNE:\n    ret\nLSL:\n    ret\n")
                  o)))
     (check-equal? (parameterize ([current-error-port (open-output-nowhere)])
                     (cli:assemble (path->string in) #:output (path->string out)))
                   0)
     (define s (file->string out))
     ;; 每个标号有定义 (按函数改名) 且有指令引用它
     (for ([n (in-list '("eq" "lsl" "Uxtw" "NE" "LSL"))])
       (define def (regexp-match (pregexp (string-append "(?m:^([^\\s:]*" (regexp-quote n) "):)")) s))
       (check-not-false def n)
       (when def
         (check-regexp-match (pregexp (string-append "(?m:^\\s+[a-z.]+\\s(?:.*[\\s,])?" (regexp-quote (cadr def)) "$)")) s)))
     (delete-directory/files dir)
     (for ([line (in-list '("cbz x0, lsl" "tbz x0, #1, uxtw" "ldr x0, Sxtw" "cbz x0, lsl+4" "cbgt x0, #1, MSL"))])
       (check-equal? (parse-results-error-count (parse-gnu (format "f:\n    ~a\n    ret\nlsl:\n    ret\n" line))) 1 line))
     (for ([line (in-list '("adr x0, lsl" "prfm pldl1keep, lsl" "b lsl" "cbz x0, eq" "b.eq uxtw" "b.eq Ne"))])
       (check-equal? (parse-results-error-count (parse-gnu (format "f:\n    ~a\n    ret\nlsl:\n    ret\n" line))) 0 line)))

   ;; 评审 3 V-3: 词与 ± 加数之间有空白 (b.eq lsl + 4): 解析器读成移位/扩展/MUL 与立即数两个
   ;; 操作数, 原先输出 b.eq LSL #4 (两个汇编器都拒)。现在改回标号加常数; b lsl, 4 (两个源操作数)
   ;; 与 b lsl #4 仍报错
   (test-case "labels named like shifts with a spaced addend"
     (define dir (make-temporary-file "asmp-kwaddend-~a" 'directory))
     (define in (build-path dir "f.asm"))
     (define out (build-path dir "f.s"))
     (call-with-output-file in
       (lambda (o)
         (display (string-append ".globl f\nf:\n    nop\nlsl:\n    nop\n    b.eq lsl + 4\n    adr x0, uxtw - 4\n"
                                 "    cbz x0, mul + 4\n    prfm pldl1keep, sxtx + 4\n    b LSL - 8\n    ret\n"
                                 "mul:\n    nop\nuxtw:\n    nop\nsxtx:\n    nop\nLSL:\n    ret\n")
                  o)))
     (check-equal? (parameterize ([current-error-port (open-output-nowhere)])
                     (cli:assemble (path->string in) #:output (path->string out)))
                   0)
     (define s (file->string out))
     (check-false (regexp-match? #px"(?i:lsl|mul|uxtw|sxtx) #" s) s)
     (check-true (clang-accepts? s) s)
     (delete-directory/files dir)
     (for ([line (in-list '("b lsl, 4" "b lsl #4"))])
       (check-equal? (parse-results-error-count (parse-gnu (format "f:\n    ~a\n    ret\nlsl:\n    ret\n" line))) 1 line)))

   ;; 评审 3 V-5: S 表达式里 Racket 的有理数原先输出 #3/2 (两个汇编器都拒), 校验按整数除法得 1
   ;; 而通过; 偏移 17/2 汇编器得 8。V-17: 浮点数在整数位置 ((mov x0 1e3)) 原先报 format 的内部
   ;; 异常, 现在报没有编码匹配
   (test-case "S-expression numbers"
     (define (report body)
       (define r (parse-string (format "(: function f (export))\n(: label entry)\n  ~a\n  (ret)\n(: end-function)\n" body)
                               #:validate? #t))
       (and (> (parse-results-error-count r) 0) (format-parse-errors-report r)))
     (for ([body (in-list '("(fmov d0 3/2)" "(add x0 x1 1/2)" "(fmov d0 +inf.0)"))])
       (check-regexp-match #rx"不是整数或有限的小数" (or (report body) "") body))
     (for ([body (in-list '("(ldr x0 (x1 17/2))" "(ldr x0 (x1 x2 lsl 3/2))" "(add x0 x1 x2 lsl 3/2)"))])
       (check-regexp-match #rx"不是整数" (or (report body) "") body))
     (check-regexp-match #rx"没有 MRS 编码在语法上匹配" (or (report "(mov x0 1e3)") ""))
     (check-false (regexp-match? #rx"format" (or (report "(mov x0 1e3)") "")))
     (for ([body (in-list '("(fmov d0 1.5)" "(add x0 x1 x2 lsl 3)" "(ldr x0 (x1 8))"))])
       (check-false (report body) body)))

   ;; 评审 3 F-11: S 表达式按 gnu-writer 写出的文本校验 (a09193fb6e 起); 标号名 math.add-one 原先
   ;; 不加引号, GNU 解析器读成 math.add - one, 被拒 (基点收, 输出 bl "math.add-one")
   (test-case "S-expression labels outside GNU symbol characters"
     (define r (parse-string (string-append "(: function math.add-one (abi aapcs64))\n(: label entry)\n  (add x0 x0 1)\n  (ret)\n(: end-function)\n"
                                            "(: function caller (export) (abi aapcs64))\n(: label entry)\n  (: save! all)\n  (mov x29 sp)\n"
                                            "  (bl math.add-one)\n  (: load! all)\n  (ret)\n(: end-function)\n")
                             #:validate? #t))
     (check-equal? (parse-results-error-count r) 0 (format-parse-errors-report r)))

   ;; 评审 3 F-3: 字符串按字节读写。原先按 Racket 的 read/write, "\001" 输出 "\u0001" (llvm-mc 拒,
   ;; GNU as 写出 u0001), "caf\303\251" 输出 7 个字节
   (test-case "string literals are bytes"
     (define (out lit)
       (define dir (make-temporary-file "asmp-str-~a" 'directory))
       (define in (build-path dir "f.asm"))
       (define o (build-path dir "f.s"))
       (call-with-output-file in (lambda (p) (display (string-append ".data\nd:\n  .ascii " lit "\n.text\n.globl f\nf:\n  ret\n") p)))
       (define code (parameterize ([current-error-port (open-output-nowhere)])
                      (cli:assemble (path->string in) #:output (path->string o))))
       (begin0 (and (eqv? code 0) (cadr (regexp-match #px"\\.ascii (\"[^\n]*\")" (file->string o))))
               (delete-directory/files dir)))
     (for ([c (in-list '(("\"\\001\\002\\177\"" "\"\\001\\002\\177\"")
                         ("\"caf\\303\\251\"" "\"caf\\303\\251\"")
                         ("\"café\"" "\"caf\\303\\251\"")
                         ("\"\\0end\"" "\"\\000end\"")
                         ("\"\\1234\"" "\"S4\"")
                         ("\"\\x4142\"" "\"B\"")
                         ("\"\\b\\f\\n\\r\\t\\\"\\\\\"" "\"\\b\\f\\n\\r\\t\\\"\\\\\"")
                         ("\"\\377\\200\"" "\"\\377\\200\"")))])
       (check-equal? (out (car c)) (cadr c) (car c)))
     (for ([lit (in-list '("\"\\08\"" "\"\\q\"" "\"\\e\"" "\"\\v\""))])
       (check-false (out lit) lit)))

   ;; 评审 3 F-2: 函数外 .rodata 之后切回 .text: 原先不产生段项, 之后的 .Lstub: .inst … 落进 .rodata
   ;; (ELF 运行 SIGILL); 其前的 .p2align 4 留给下一个函数, .LK 丢了 16 字节对齐
   (test-case "text after data outside functions"
     (define dir (make-temporary-file "asmp-text-~a" 'directory))
     (define in (build-path dir "f.asm"))
     (define out (build-path dir "f.s"))
     (call-with-output-file in
       (lambda (o)
         (display (string-append ".section .rodata\nmsg: .asciz \"hi\"\n.text\n.p2align 2\n.Lstub:\n  .inst 0xd2800540\n  .inst 0xd65f03c0\n"
                                 ".section .rodata\nm: .byte 1\n.text\n.p2align 4\n.LK:\n  .word 1, 2, 3, 4\n"
                                 ".p2align 3\n.globl f\n.type f, %function\nf:\n  adr x0, .LK\n  bl .Lstub\n  ret\n")
                  o)))
     (check-equal? (parameterize ([current-error-port (open-output-nowhere)])
                     (cli:assemble (path->string in) #:output (path->string out)))
                   0)
     (define s (file->string out))
     (check-regexp-match #px"\\.section \\.text\n\\s*\\.p2align 2\n\\.Lstub:\n\\.inst 0xd2800540" s)
     (check-regexp-match #px"\\.section \\.text\n\\s*\\.p2align 4\n\\.LK:\n" s)
     (check-regexp-match #px"\\.p2align 3\n\\.type f, %function\nf:" s)
     (check-true (clang-accepts? s) s)
     (delete-directory/files dir))

   ;; 评审 3 F-8: .p2align/.balign 的填充值与最大跳过量原先丢掉 (填 00 而不是 ff; .p2align 4,,2 不限
   ;; 跳过量, 段长 0x15 对 0xd)
   (test-case "alignment fill and max skip"
     (define dir (make-temporary-file "asmp-align-~a" 'directory))
     (define in (build-path dir "f.asm"))
     (define out (build-path dir "f.s"))
     (call-with-output-file in
       (lambda (o)
         (display (string-append ".globl f\nf:\n  ret\n.section .rodata\nm:\n  .byte 1\n  .p2align 3, 0xff\n  .byte 2\n"
                                 "  .p2align 4,,2\n  .byte 3\n  .balign 4, 0xab\n  .byte 4\n")
                  o)))
     (check-equal? (parameterize ([current-error-port (open-output-nowhere)])
                     (cli:assemble (path->string in) #:output (path->string out)))
                   0)
     (define s (file->string out))
     (for ([l (in-list '(".p2align 3,255\n" ".p2align 4,,2\n" ".p2align 2,171\n"))])
       (check-true (string-contains? s l) l))
     (check-true (clang-accepts? s) s)
     (delete-directory/files dir))

   ;; 评审 3 F-9: 两个输入文件各有模块级数据段的 1:, 改名原先都是 __asmp_n1_0 (llvm-mc 报 already defined)
   (test-case "numeric labels of two input files"
     (define dir (make-temporary-file "asmp-two-~a" 'directory))
     (define (src name v)
       (define p (build-path dir (format "~a.asm" name)))
       (call-with-output-file p
         (lambda (o)
           (display (format ".text\n.globl ~a\n~a:\n  adrp x0, 1f\n  add x0, x0, :lo12:1f\n  ldr x0, [x0]\n  ret\n.section .rodata\n.p2align 3\n1:\n  .quad ~a\n.text\n" name name v) o)))
       (path->string p))
     (define out (build-path dir "two.s"))
     (define a (src "fa" 11))
     (define b (src "fb" 22))
     (check-equal? (parameterize ([current-error-port (open-output-nowhere)])
                     (cli:run-assembler (list a b)
                                        (struct-copy cli:as-options cli:default-as-options
                                                     [input-syntax 'gnu] [output-file (path->string out)]
                                                     [output-stdout? #f])))
                   0)
     (define s (file->string out))
     (define defs (regexp-match* #px"(?m:^(__asmp_n1_0\\S*):)" s #:match-select cadr))
     (check-equal? (length defs) 2 s)
     (check-equal? (length (remove-duplicates defs)) 2 s)
     (check-true (clang-accepts? s) s)
     (delete-directory/files dir))

   ;; 两个汇编器都收、编码相同的另一种写法 (评审 2 V-20): 读进来换成规范写法, 输出按它; 原先
   ;; 校验拒。标号 first 是 SVE 条件别名, 仍按标号 (名字照原文)
   (test-case "GNU spellings with the same encoding are canonicalized"
     (define dir (make-temporary-file "asmp-spell-~a" 'directory))
     (define in (build-path dir "f.asm"))
     (define out (build-path dir "f.s"))
     (call-with-output-file in
       (lambda (o)
         (display (string-append ".globl f\nf:\n    cmp x0, #1\n    beq first\n    b.none last\n"
                                 "    csel x0, x1, x2, none\n    cset x3, first\n    bhs done\n"
                                 "    ld1b z0.b, p0/z, [x0]\n    fmov z1.s, #0\n    b first\n"
                                 "last:\n    ret\nfirst:\n    add x0, x0, #1\n    b last\ndone:\n    ret\n")
                  o)))
     (check-equal? (parameterize ([current-error-port (open-output-nowhere)])
                     (cli:assemble (path->string in) #:output (path->string out)))
                   0)
     (define s (string-downcase (file->string out)))
     (for ([l (in-list '("b.eq .lf$first" "b.eq .lf$last" "csel x0, x1, x2, eq" "cset x3, mi" "b.hs .lf$done"
                         "ld1b { z0.b }, p0/z, [x0]" "fmov z1.s, #0.0" ".lf$first:"))])
       (check-true (string-contains? s l) l))
     (delete-directory/files dir))

   ;; 整数字面量 (评审 2 V-23 时发现): 0 开头的是八进制、0b 开头二进制 (两个汇编器同); 原先按十进制
   ;; 读, mov x0, #010 输出 #10、.quad 010 输出 .8byte 10 (两个汇编器都是 8)
   (test-case "octal and binary integer literals"
     (define dir (make-temporary-file "asmp-octal-~a" 'directory))
     (define in (build-path dir "f.asm"))
     (define out (build-path dir "f.s"))
     (call-with-output-file in
       (lambda (o)
         (display (string-append ".globl f\nf:\n    mov x0, #010\n    add x0, x1, #0777\n"
                                 "    ldr x0, [x1, #010]\n    and x0, x1, #0377\n    mov v0.b[017], w0\n"
                                 "    mov x3, #0b101\n    ret\n.data\nd:\n    .quad 010\n"
                                 "    .word 0x10, 010, 0b11\n    .byte 07, 010\n")
                  o)))
     (check-equal? (parameterize ([current-error-port (open-output-nowhere)])
                     (cli:assemble (path->string in) #:output (path->string out)))
                   0)
     (define s (file->string out))
     (for ([l (in-list '("mov x0, #8\n" "add x0, x1, #511\n" "ldr x0, [x1, #8]\n" "and x0, x1, #255\n"
                         "mov v0.b[15], w0\n" "mov x3, #5\n" ".8byte 8\n" ".4byte 16, 8, 3\n" ".byte 7, 8\n"))])
       (check-true (string-contains? s l) l))
     (delete-directory/files dir)
     (for ([line (in-list '("mov x0, #08" "add x0, x1, #019" ".quad 09"))])
       (check-equal? (parse-results-error-count (parse-gnu (format "f:\n    ~a\n    ret\n" line))) 1 line)))

   ;; LDR 的字面量池 =<值> (评审 2 V-20): 原样输出 (汇编器放进字面量池), 标号照常改名; Mach-O 的 ld
   ;; 拒代码段里的绝对地址, Apple 输出时 =<符号> 报错
   (test-case "literal pool loads"
     (define dir (make-temporary-file "asmp-pool-~a" 'directory))
     (define in (build-path dir "f.asm"))
     (define (run apple?)
       (define out (build-path dir (if apple? "f-apple.s" "f.s")))
       (define code
         (with-handlers ([exn:fail? (lambda (e) (exn-message e))])   ; emit 阶段的错误抛出
          (parameterize ([current-error-port (open-output-nowhere)])
           (if apple?
               (cli:assemble (path->string in) #:output (path->string out) #:asm-syntax 'apple)
               (cli:assemble (path->string in) #:output (path->string out))))))
       (if (eqv? code 0) (file->string out) code))
     (call-with-output-file in
       (lambda (o)
         (display (string-append ".extern \"a-b\"\n.globl f\nf:\n    ldr x0, =0x1122334455667788\n    ldr w1, =-1\n"
                                 "    ldr x2, =(3*4)\n    ldr x3, =tbl+8\n    ldr x4, =1f\n    adr x5, 1f\n"
                                 "    ldr x6, =\"a-b\" + 4\n    ldr x7, =-0x8000000000000001\n"
                                 "1:\n    ret\n.data\ntbl:\n    .quad 5, 7\n")
                  o)))
     (define s (run #f))
     (check-pred string? s)
     ;; 评审 3 V-15: 带引号的符号与 Xt 的回绕值 (两者都收)
     (for ([l (in-list '("ldr x0, =1234605616436508552\n" "ldr w1, =-1\n" "ldr x2, =12\n" "ldr x3, =tbl+8\n"
                         "ldr x6, =\"a-b\"+4\n" "ldr x7, =-9223372036854775809\n"))])
       (check-true (string-contains? s l) l))
     (define m (regexp-match #px"ldr x4, =(\\S+)\n\\s*adr x5, (\\S+)\n" s))
     (check-not-false m)
     (when m (check-equal? (cadr m) (caddr m)))
     ;; Apple: =tbl 报错
     (check-match (run #t) (regexp #rx"text relocation"))
     (delete-directory/files dir)
     (for ([line (in-list '("ldr w0, =0x100000000" "ldrsw x0, =1" "ldr s0, =1" "ldr x0, =:lo12:sym"))])
       (check-equal? (parse-results-error-count (parse-gnu (format "f:\n    ~a\n    ret\n" line))) 1 line)))

   ;; 评审 3 F-6: Apple 输出带 .subsections_via_symbols, 每个函数是一个 atom; 字面量池原先由
   ;; 汇编器放在段尾, 归最后一个函数 g 的 atom, ld -dead_strip 删掉 g、-order_file 把 g 排到 f
   ;; 之前时 f 装载的是别处的字节。现在 f 之后写 .ltorg
   (test-case "Apple literal pool stays with its function"
     (define dir (make-temporary-file "asmp-ltorg-~a" 'directory))
     (define in (build-path dir "f.asm"))
     (define out (build-path dir "f.s"))
     (call-with-output-file in
       (lambda (o)
         (display (string-append ".globl f\nf:\n    ldr x0, =0x123456789a\n    ret\n"
                                 ".globl g\ng:\n    mov x0, #3\n    ret\n")
                  o)))
     (check-equal? (parameterize ([current-error-port (open-output-nowhere)])
                     (cli:assemble (path->string in) #:output (path->string out) #:asm-syntax 'apple))
                   0)
     (define s (file->string out))
     (check-regexp-match #px"_f:\n\\s*ldr x0, =78187493530\n\\s*ret\n\\s*\\.ltorg\n.*_g:" s)
     (check-false (regexp-match? #px"_g:.*\\.ltorg" s))
     (define clang (find-executable-path "clang"))
     (when (and clang (native-aarch64?))
       (define drv (build-path dir "drv.c"))
       (call-with-output-file drv
         (lambda (o) (display "#include <stdio.h>\nextern long f(void);\nint main(void){ printf(\"%lx\", f()); return 0; }\n" o)))
       (call-with-output-file (build-path dir "order.txt") (lambda (o) (display "_g\n_f\n" o)))
       ;; 链接的是本机语法的输出: macOS 即上面的 Apple 输出; Linux 上另出一份 GNU 输出
       ;; (ELF 输出不写 .ltorg: 字面量池由汇编器放在段尾, 同一段不会被拆开)。
       ;; 链接选项: Mach-O 的 -dead_strip 与 -order_file (按符号切分、重排) 是 Mach-O 链接器
       ;; 专有的, ELF 上用 --gc-sections
       (define native-out
         (cond
           [(native-macos-aarch64?) out]
           [else
            (define elf (build-path dir "f-elf.s"))
            (check-equal? (parameterize ([current-error-port (open-output-nowhere)])
                            (cli:assemble (path->string in) #:output (path->string elf) #:asm-syntax 'gnu))
                          0)
            elf]))
       (for ([flags (in-list (if (native-macos-aarch64?)
                                 (list '() '("-Wl,-dead_strip")
                                       (list (string-append "-Wl,-order_file," (path->string (build-path dir "order.txt")))))
                                 (list '() '("-Wl,--gc-sections"))))])
         (define exe (build-path dir "a.out"))
         (check-true (apply system* clang "-O1" (path->string drv) (path->string native-out) "-o" (path->string exe) flags)
                     (format "link ~a" flags))
         (check-equal? (with-output-to-string (lambda () (system* exe))) "123456789a" (format "run ~a" flags))))
     (delete-directory/files dir))

   ;; 常量表达式 (评审 2 V-23): 按 GNU 的优先级求值 (clang 与 GNU as 同), 输出十进制; 原先拒
   (test-case "constant expressions in immediates"
     (define dir (make-temporary-file "asmp-cexpr-~a" 'directory))
     (define in (build-path dir "f.asm"))
     (define out (build-path dir "f.s"))
     (call-with-output-file in
       (lambda (o)
         (display (string-append ".globl f\nf:\n    mov x0, #~2\n    lsl x1, x1, #(31-2)\n"
                                 "    add x2, x1, x2, lsl #(63 - 5)\n    add x3, x1, x2, lsl# 12\n"
                                 "    ldr x4, [x1, #(2*8)]\n    mov x5, #1+2<<3\n    mov x6, #-+4\n"
                                 "    ldr x7, [x1, #8] !\n    mov v0.s [1], w0\n    ret\n"
                                 ".data\nd:\n    .quad 8|6&3, ~0\n")
                  o)))
     (check-equal? (parameterize ([current-error-port (open-output-nowhere)])
                     (cli:assemble (path->string in) #:output (path->string out)))
                   0)
     (define s (string-downcase (file->string out)))
     (for ([l (in-list '("mov x0, #-3\n" "lsl x1, x1, #29\n" "add x2, x1, x2, lsl #58\n"
                         "add x3, x1, x2, lsl #12\n" "ldr x4, [x1, #16]\n" "mov x5, #17\n" "mov x6, #-4\n"
                         "ldr x7, [x1, #8]!\n" "mov v0.s[1], w0\n" ".8byte 2, -1\n"))])
       (check-true (string-contains? s l) l))
     (delete-directory/files dir)
     ;; 两个汇编器结果不同的 (移位量超出 [0, 63]) 与除数为 0: 报错
     (for ([line (in-list '("mov x0, #(1<<64)" "mov x0, #1/0"))])
       (check-equal? (parse-results-error-count (parse-gnu (format "f:\n    ~a\n    ret\n" line))) 1 line)))

   ;; 评审 3 F-1: 符号之后的加数整段接在 0 后求值 (sym - 8 + 16 是 sym + 8); 原先第一个 - 当
   ;; 符号、其后整段当操作数, 数据里静默得 tbl-24, 指令里被拒
   (test-case "symbol plus constant expression"
     (define dir (make-temporary-file "asmp-symexpr-~a" 'directory))
     (define in (build-path dir "f.asm"))
     (define out (build-path dir "f.s"))
     (call-with-output-file in
       (lambda (o)
         (display (string-append ".extern ext\n.globl f\nf:\n    adrp x0, ext - 8 + 16\n"
                                 "    add x0, x0, :lo12:ext - 8 + 16\n    ldr x1, [x0, :lo12:ext - 4 - 4]\n"
                                 "    ldr x3, =ext - 8 + 16\n    ldr x4, =ext+-4\n    b ext - (1<<20)\n"
                                 ".data\ntbl:\n    .quad tbl - 8 + 16, tbl - 4 - 4, tbl + 32 - 4 - 4\n")
                  o)))
     (check-equal? (parameterize ([current-error-port (open-output-nowhere)])
                     (cli:assemble (path->string in) #:output (path->string out)))
                   0)
     (define s (string-downcase (file->string out)))
     (for ([l (in-list '("adrp x0, ext+8\n" "add x0, x0, :lo12:ext+8\n" "ldr x1, [x0, :lo12:ext-8]\n"
                         "ldr x3, =ext+8\n" "ldr x4, =ext-4\n" "b ext-1048576\n"
                         ".8byte tbl+8, tbl-8, tbl+24\n"))])
       (check-true (string-contains? s l) l))
     (delete-directory/files dir)
     ;; 符号与符号的运算两个汇编器都拒
     (for ([line (in-list '("b ext - other" "b ext*2"))])
       (check-equal? (parse-results-error-count (parse-gnu (format "f:\n    ~a\n    ret\n" line))) 1 line)))

   ;; 评审 3 V-1/V-4: 浮点常数位置按十进制读 (#010 是 10.0), 不收 0x、0b、表达式 (GNU as 拒,
   ;; clang 把 #0x1 当 8 位编码); 原先按整数立即数读成八进制, 输出 fmov d0, #8
   (test-case "FMOV/FDUP/FCPY immediates are decimal"
     (define dir (make-temporary-file "asmp-fpimm-~a" 'directory))
     (define in (build-path dir "f.asm"))
     (define out (build-path dir "f.s"))
     (call-with-output-file in
       (lambda (o)
         (display ".globl f\nf:\n    fmov d0, #010\n    fmov v0.4s, #020\n    fmov v1.2d, #-010\n    fmov z0.s, #0x0\n    ret\n" o)))
     (check-equal? (parameterize ([current-error-port (open-output-nowhere)])
                     (cli:assemble (path->string in) #:output (path->string out)))
                   0)
     (define s (string-downcase (file->string out)))
     (for ([l (in-list '("fmov d0, #10\n" "fmov v0.4s, #20\n" "fmov v1.2d, #-10\n" "fmov z0.s, #0.0\n"))])
       (check-true (string-contains? s l) l))
     (delete-directory/files dir)
     (for ([line (in-list '("fmov d0, #0x1" "fmov d0, #(1)" "fmov d0, #0b1"))])
       (check-equal? (parse-results-error-count (parse-gnu (format "f:\n    ~a\n    ret\n" line))) 1 line)))

   ;; ast.rkt 的 fp-constant-mnemonic? 与 MRS 一致: 操作数含 Real 的助记符
   (test-case "fp-constant-mnemonic? matches the MRS Real operands"
     (define g (build-grammar (call-with-input-file assembly-grammar-source read)))
     (define rules (grammar-rules g))
     (define (reaches-real? name seen)
       (define r (hash-ref rules name #f))
       (and r (not (set-member? seen name))
            (let walk ([x (caddr r)])
              (cond [(eq? x 'Real) #t]
                    [(symbol? x) (and (hash-has-key? rules x) (reaches-real? x (set-add seen name)))]
                    [(pair? x) (or (walk (car x)) (walk (cdr x)))]
                    [else #f]))))
     (define from-mrs
       (for*/set ([(k encs) (in-hash (grammar-index g))]
                  [e (in-list encs)]
                  #:when (for/or ([s (in-list (encoding-symbols e))]) (and (symbol? s) (reaches-real? s (set)))))
         (string->symbol k)))
     (check-equal? from-mrs (for/set ([m (in-set from-mrs)] #:when (fp-constant-mnemonic? m)) m))
     (check-equal? (for/set ([m (in-list '(fmov fdup fcpy))]) m) from-mrs))

   ;; 评审 2 V-4: 输入语法默认按扩展名 (.s/.asm 为 GNU, 其余为 S 表达式); 原先默认 S 表达式,
   ;; .asm 不加 --gnu-input 当 S 表达式读
   (test-case "assemble picks the input syntax by extension"
     (define dir (make-temporary-file "asmp-auto-~a" 'directory))
     (define in (build-path dir "f.asm"))
     (call-with-output-file in (lambda (o) (display ".globl f\nf:\n    add x0, x0, #1\n    ret\n" o)))
     (check-equal? (parameterize ([current-error-port (open-output-nowhere)])
                     (cli:assemble (path->string in) #:output (path->string (build-path dir "f.s"))))
                   0)
     (check-regexp-match #rx"add x0, x0, #1" (file->string (build-path dir "f.s")))
     (delete-directory/files dir))

   (test-case "parse-file accepts GNU source explicitly"
     (define results (parse-file gnu-basic-fixture #:syntax 'gnu #:validate? #t))
     (check-equal? (parse-results-error-count results) 0)
     (check-equal? (map ast-ins-mnemonic (instructions results)) '(add ret)))

   (test-case "standalone GNU hello uses _start, syscall, and local rodata"
     (define results (parse-file standalone-hello-source #:syntax 'gnu #:validate? #t))
     (check-equal? (parse-results-error-count results) 0)
     (check-equal? (map ast-ins-mnemonic (instructions results))
                   '(mov adrp add mov mov svc mov mov svc))
     (define cfg (build-cfg (ok-items results)))
     (check-not-false (cfg-get-function-by-name cfg '_start))
     (check-equal? (map ast-directive-kind (cfg-get-info cfg 'module-items '()))
                   '(section label ascii))
     (define rendered
       (parameterize ([current-emit-config default-emit-config])
         (emit-module cfg)))
     (check-not-false (regexp-match? #rx"\\.globl _start" rendered))
     (check-not-false (regexp-match? #rx"svc #0" rendered))
     (check-not-false (regexp-match? #rx"\\.ascii \"hello world from asmp\\\\n\"" rendered)))

   (test-case "macOS GNU hello preserves LR across puts"
     (define results (parse-file macos-hello-source #:syntax 'gnu #:validate? #t))
     (check-equal? (parse-results-error-count results) 0)
     (define items (ok-items results))
     (check-equal? (for/list ([item (in-list items)]
                              #:when (and (ast-directive? item)
                                          (memq (ast-directive-kind item) '(save! load!))))
                     (ast-directive-kind item))
                   '(save! load!))
     (define rendered (compile-functions items apple-emit-config))
     (check-not-false (regexp-match? #rx"\\.globl _main" rendered))
     (check-not-false (regexp-match? #rx"stp x29, x30, \\[sp, #-[0-9]+\\]!" rendered))
     (check-not-false (regexp-match? #rx"bl _puts" rendered))
     (check-not-false (regexp-match? #rx"ldp x29, x30, \\[sp\\], #[0-9]+" rendered)))

   (test-case "-g emits assembler line debug directives"
     (define results
       (parse-string #<<ASM
.asmp.function debug_lines abi=aapcs64 export
entry:
  eor x.tmp, x0, #1
  add x0, x.tmp, #1
  ret
.asmp.end_function
ASM
                     #:source "debug-input.asm"
                     #:syntax 'gnu
                     #:validate? #t))
     (check-equal? (parse-results-error-count results) 0)
     (define cfg (expand-inline-cfg (build-cfg (ok-items results))))
     (define fn (cfg-get-function-by-name cfg 'debug_lines))
     (define rendered
       (parameterize ([current-emit-config
                       (struct-copy emit-config default-emit-config
                                    [emit-debug-info? #t])])
         (emit-function/result (run-pipeline fn default-pipeline-config))))
     (check-not-false (regexp-match? #rx"\\.file 1 \"debug-input\\.asm\"" rendered))
     (check-not-false (regexp-match? #rx"\\.loc 1 3 0\n    eor" rendered))
     (check-not-false (regexp-match? #rx"\\.loc 1 4 0\n    add" rendered))
     (check-not-false (regexp-match? #rx"\\.loc 1 5 0\n    ret" rendered)))

   (test-case "-g emits a minimal DWARF compile unit for line lookup"
     (define results
       (parse-string #<<ASM
.asmp.function debug_cu abi=aapcs64 export
entry:
  mov x.tmp, x0
  add x0, x.tmp, #1
  mov w.tmp32, #7
  add w0, w.tmp32, #1
  ret
.asmp.end_function
ASM
                     #:source "debug-cu.asm"
                     #:syntax 'gnu
                     #:validate? #t))
     (check-equal? (parse-results-error-count results) 0)
     (define cfg (expand-inline-cfg (build-cfg (ok-items results))))
     (define fn (cfg-get-function-by-name cfg 'debug_cu))
     (define result (run-pipeline fn default-pipeline-config))
     (define rendered
       (cli:emit-stage-result-assembly
        (cli:run-emit-stage (list result) '()
                            (struct-copy cli:as-options cli:default-as-options
                                         [asm-syntax 'gnu]
                                         [emit-debug-lines? #t]
                                         [emit-debug-reg-map? #f]
                                         [emit-cfi? #f]))))
     (check-not-false (regexp-match? #rx"\\.Lasmp_debug_text_begin:" rendered))
     (check-not-false (regexp-match? #rx"\\.section \\.debug_abbrev" rendered))
     (check-not-false (regexp-match? #rx"\\.section \\.debug_info" rendered))
     (check-not-false (regexp-match? #rx"\\.short 29" rendered))
     (check-not-false (regexp-match? #rx"\\.asciz \"debug-cu\\.asm\"" rendered))
     (check-not-false (regexp-match? #rx"\\.asciz \"debug_cu\"" rendered))
     (check-not-false (regexp-match? #rx"\\.asciz \"x\\.tmp\"" rendered))
     (check-not-false (regexp-match? #rx"\\.asciz \"w\\.tmp32\"" rendered))
     (check-false (regexp-match? #rx"\\.asciz \"x\\.tmp32\"" rendered)))

   (test-case "-g maps inline call line to expanded entry"
     (define results
       (parse-string #<<ASM
.function bump2 (inout: x.value)
entry:
  add x.value, x.value, #1
  add x.value, x.value, #2
  .return
.end

.asmp.function inline_break abi=aapcs64 export
entry:
  eor x.value, x0, #1
  .inline bump2 (x.value=x.value)
  eor x0, x.value, #1
  ret
.asmp.end_function
ASM
                     #:source "debug-inline.asm"
                     #:syntax 'gnu
                     #:validate? #t))
     (check-equal? (parse-results-error-count results) 0)
     (define cfg (expand-inline-cfg (build-cfg (ok-items results))))
     (define fn (cfg-get-function-by-name cfg 'inline_break))
     (define rendered
       (parameterize ([current-emit-config
                       (struct-copy emit-config default-emit-config
                                    [emit-debug-info? #t])])
         (emit-function/result (run-pipeline fn default-pipeline-config))))
     (check-not-false (regexp-match? #rx"\\.loc 1 10 0\n    eor" rendered))
     (check-not-false (regexp-match? #rx"\\.loc 1 11 0\n    add" rendered))
     (check-not-false (regexp-match? #rx"\\.loc 1 4 0\n    add" rendered))
     (check-not-false (regexp-match? #rx"\\.loc 1 12 0\n    eor" rendered)))

   (test-case "--cfi tracks managed save/restore frames"
     (define results (parse-file macos-hello-source #:syntax 'gnu #:validate? #t))
     (check-equal? (parse-results-error-count results) 0)
     (define rendered
       (compile-functions
        (ok-items results)
        (struct-copy emit-config default-emit-config
                     [emit-cfi? #t])))
     (check-not-false (regexp-match? #rx"\\.cfi_startproc" rendered))
     (check-not-false (regexp-match? #rx"\\.cfi_def_cfa sp, 0" rendered))
     (check-not-false (regexp-match? #rx"\\.cfi_def_cfa_offset 32" rendered))
     (check-not-false (regexp-match? #rx"\\.cfi_offset w29, -32" rendered))
     (check-not-false (regexp-match? #rx"\\.cfi_offset w30, -24" rendered))
     (check-not-false (regexp-match? #rx"\\.cfi_def_cfa w29, 32" rendered))
     (check-not-false (regexp-match? #rx"\\.cfi_restore w29" rendered))
     (check-not-false (regexp-match? #rx"\\.cfi_restore w30" rendered))
     (check-not-false (regexp-match? #rx"\\.cfi_endproc" rendered)))

   ;; 评审 2 S-7: .frame 展开成 add x29, sp, #0, 原先 CFI 不认, .alloca 之后 CFA 仍按 sp 算;
   ;; 任何 mov xN, sp 都把 CFA 改成 xN, 调用改写 x1 之后回溯读错
   (test-case "--cfi: .frame sets the CFA on x29 and mov x1, sp leaves it"
     (define results
       (parse-gnu (string-append
                   ".asmp.extern g abi=aapcs64\n.asmp.function f abi=aapcs64 export\nf:\n"
                   "  .save all\n  .frame\n  .alloca x0\n  mov x1, sp\n  bl g\n  .restore all\n  ret\n"
                   ".asmp.end_function\n")))
     (check-equal? (parse-results-error-count results) 0)
     (define rendered
       (compile-functions (ok-items results)
                          (struct-copy emit-config default-emit-config [emit-cfi? #t])))
     (check-regexp-match #rx"add x29, sp, #0\n\\.cfi_def_cfa w29, 16\n" rendered)
     (check-false (regexp-match? #rx"\\.cfi_def_cfa w1" rendered))
     (check-regexp-match #rx"ldp x29, x30, \\[sp\\], #16\n\\.cfi_def_cfa sp, 0\n" rendered))

   ;; 评审 3 F-4: CFI 原先按发射顺序线性跟踪, 循环体 (bl g) 排在 ret 之后时 CFA 已是收帧后的 sp;
   ;; C++ 异常穿过 f 时 ELF 挂住、Apple 段错误。出口块前后 remember/restore_state
   (test-case "--cfi: blocks after an epilogue keep the frame's CFA"
     (define src (string-append ".asmp.extern g abi=aapcs64\n.asmp.function f abi=aapcs64 export\nf:\n"
                                "  .save all\n  mov fp, sp\n  mov x19, x0\nloop:\n  subs x19, x19, #1\n  b.ne body\n"
                                "  .restore all\n  ret\nbody:\n  bl g\n  b loop\n.asmp.end_function\n"))
     (define results (parse-gnu src))
     (check-equal? (parse-results-error-count results) 0)
     (define rendered
       (compile-functions (ok-items results)
                          (struct-copy emit-config default-emit-config [emit-cfi? #t])))
     (check-regexp-match #px"\\.cfi_remember_state\n(?:.*\n)*?\\s*ret\n\\.cfi_restore_state\n" rendered)
     (define clang++ (find-executable-path "clang++"))
     (when (and clang++ (native-aarch64?))
       (define dir (make-temporary-file "asmp-cfi-~a" 'directory))
       (define in (build-path dir "f.asm"))
       (define out (build-path dir "f.s"))
       (define drv (build-path dir "drv.cc"))
       (define exe (build-path dir "a.out"))
       (call-with-output-file in (lambda (o) (display src o)))
       (call-with-output-file drv
         (lambda (o) (display "#include <cstdio>\nextern \"C\" long f(long);\nextern \"C\" void g(void) { throw 42; }\nint main() { try { f(3); } catch (int v) { std::printf(\"caught %d\", v); return 0; } return 1; }\n" o)))
       (check-equal? (parameterize ([current-error-port (open-output-nowhere)])
                       (cli:assemble (path->string in) #:output (path->string out) #:asm-syntax native-asm-syntax #:cfi? #t
                                     #:abi-config abi-config-source #:default-abi 'aapcs64))
                     0)
       (check-true (system* clang++ "-O1" (path->string drv) (path->string out) "-o" (path->string exe)))
       (check-equal? (with-output-to-string (lambda () (system* exe))) "caught 42")
       (delete-directory/files dir)))

   ;; 评审 3 F-5/R-11: .save 带 z 时先 addvl sp, sp, #-1, CFA 带一个 VL。原先 addvl 不认, 写
   ;; .cfi_def_cfa w29, 16 (实为 x29 + 16 + VL)。现在用 DWARF 表达式: VL = 8·VG (寄存器 46)。
   ;; 在 SVE 上异常穿过的运行测试在 sve-runtime-test
   (test-case "--cfi: frames grown by addvl describe the CFA with VG"
     (define src (string-append ".asmp.extern g abi=aapcs64\n.asmp.function f abi=aapcs64 export\nf:\n"
                                "  .save fp, lr, z8\n  mov fp, sp\n  bl g\n  .restore fp, lr, z8\n  ret\n"
                                ".asmp.end_function\n"))
     (define results (parse-gnu src))
     (check-equal? (parse-results-error-count results) 0)
     (define rendered
       (compile-functions (ok-items results)
                          (struct-copy emit-config default-emit-config [emit-cfi? #t])))
     (check-false (regexp-match? #rx"\\.cfi_def_cfa w29, 16\n" rendered))
     ;; addvl sp, sp, #-1 之后 CFA = sp + 0 + 8·VG
     (check-regexp-match #rx"addvl sp, sp, #-1\n\\.cfi_escape 0xf, 0x9, 0x8f, 0x0, 0x11, 0x8, 0x92, 0x2e, 0x0, 0x1e, 0x22\n" rendered)
     ;; mov x29, sp 之后 CFA = x29 + 16 + 8·VG
     (check-regexp-match #rx"x29, sp[^\n]*\n\\.cfi_escape 0xf, 0x9, 0x8d, 0x10, 0x11, 0x8, 0x92, 0x2e, 0x0, 0x1e, 0x22\n" rendered)
     ;; x29 存在 CFA - 16 - 8·VG, x30 存在 CFA - 8 - 8·VG
     (check-regexp-match #rx"\\.cfi_escape 0x10, 0x1d, 0xa, 0x11, 0x70, 0x22, 0x11, 0x78, 0x92, 0x2e, 0x0, 0x1e, 0x22\n" rendered)
     (check-regexp-match #rx"\\.cfi_escape 0x10, 0x1e, 0xa, 0x11, 0x78, 0x22, 0x11, 0x78, 0x92, 0x2e, 0x0, 0x1e, 0x22\n" rendered)
     ;; 收帧: addvl sp, sp, #1 之后回到 CFA = sp + 0
     (check-regexp-match #rx"addvl sp, sp, #1\n\\.cfi_def_cfa sp, 0\n" rendered))

   ;; 评审 3 F-16: 原先只给 x/w 的保存出规则, .save 存的 d8-d15 没有; 异常展开后调用方 d8 里
   ;; 是被调方写的值。d/q 槽与 z 槽的低 64 位按 DWARF 64+n 出规则, q 对的第二个槽在 +16
   (test-case "--cfi: saved d8-d15 have rules"
     (define src (string-append ".asmp.extern g abi=aapcs64\n.asmp.function f abi=aapcs64 export\nf:\n"
                                "  .save all\n  mov fp, sp\n  fmov d8, d0\n  fmov d9, d1\n  bl g\n"
                                "  fadd d0, d8, d9\n  .restore all\n  ret\n.asmp.end_function\n"))
     (define results (parse-gnu src))
     (check-equal? (parse-results-error-count results) 0)
     (define rendered
       (compile-functions (ok-items results)
                          (struct-copy emit-config default-emit-config [emit-cfi? #t])))
     (check-regexp-match #rx"stp q8, q9, \\[sp, #16\\]\n\\.cfi_offset 72, -32\n\\.cfi_offset 73, -16\n" rendered)
     (check-regexp-match #rx"ldp q8, q9, \\[sp, #16\\]\n\\.cfi_restore 72\n\\.cfi_restore 73\n" rendered)
     ;; z8 的槽: d8 在 CFA - VL
     (define zsrc (string-append ".asmp.extern g abi=aapcs64\n.asmp.function f abi=aapcs64 export\nf:\n"
                                 "  .save fp, lr, z8\n  mov fp, sp\n  bl g\n  .restore fp, lr, z8\n  ret\n"
                                 ".asmp.end_function\n"))
     (define zrendered
       (compile-functions (ok-items (parse-gnu zsrc))
                          (struct-copy emit-config default-emit-config [emit-cfi? #t])))
     (check-regexp-match #rx"str z8, \\[sp, #0, mul vl\\]\n\\.cfi_escape 0x10, 0x48, 0xa, 0x11, 0x0, 0x22, 0x11, 0x78, 0x92, 0x2e, 0x0, 0x1e, 0x22\n" zrendered)
     (check-regexp-match #rx"ldr z8, \\[sp, #0, mul vl\\]\n\\.cfi_restore 72\n" zrendered)
     ;; 本机: C++ 异常穿过 f, main 的 d8 不变 (d8 用内联汇编写入与读出, 不依赖编译器的分配)
     (define clang++ (find-executable-path "clang++"))
     (when (and clang++ (native-aarch64?))
       (define dir (make-temporary-file "asmp-cfi-~a" 'directory))
       (define in (build-path dir "f.asm"))
       (define out (build-path dir "f.s"))
       (define drv (build-path dir "drv.cc"))
       (define exe (build-path dir "a.out"))
       (call-with-output-file in (lambda (o) (display src o)))
       (call-with-output-file drv
         (lambda (o) (display "#include <cstdio>\nextern \"C\" double f(double, double);\nextern \"C\" void g(void) { throw 42; }\nint main() {\n  asm volatile(\"fmov d8, #1.5\" ::: \"d8\");\n  try { f(2.0, 3.0); } catch (int v) { double d; asm volatile(\"fmov %d0, d8\" : \"=w\"(d)); std::printf(\"caught %d d=%g\", v, d); return d != 1.5; }\n  return 1;\n}\n" o)))
       (check-equal? (parameterize ([current-error-port (open-output-nowhere)])
                       (cli:assemble (path->string in) #:output (path->string out) #:asm-syntax native-asm-syntax #:cfi? #t
                                     #:abi-config abi-config-source #:default-abi 'aapcs64))
                     0)
       (check-true (system* clang++ "-O1" (path->string drv) (path->string out) "-o" (path->string exe)))
       (check-equal? (with-output-to-string (lambda () (system* exe))) "caught 42 d=1.5")
       (delete-directory/files dir)))

   (test-case "GNU deflate example compiles through .function helpers selected by .inline"
     (define results (parse-file deflate-asm-source #:syntax 'gnu #:validate? #t))
     (check-equal? (parse-results-error-count results) 0)
     (define cfg (expand-inline-cfg (build-cfg (ok-items results))))
     (define fn (cfg-get-function-by-name cfg 'deflate_fixed_fast_aarch64_asm))
     (check-not-false fn)
     (define rendered
       (parameterize ([current-emit-config default-emit-config])
         (emit-function/result (run-pipeline fn default-pipeline-config))))
     (check-not-false (regexp-match? #rx"\\.globl deflate_fixed_fast_aarch64_asm" rendered))
     (check-false (regexp-match? #rx"^df_flush8:" rendered))
     (check-not-false (regexp-match? #rx"ubfm w[0-9]+, w[0-9]+, #0, #14" rendered)))

   (test-case "GNU deflate hash-chain example compiles with managed frame directives"
     (parameterize ([abi-config-path abi-config-source])
       (reload-abi-config abi-config-source #:force? #t)
       (define results (parse-file deflate-chain-asm-source #:syntax 'gnu #:validate? #t))
       (check-equal? (parse-results-error-count results) 0)
       (define cfg (expand-inline-cfg (build-cfg (ok-items results))))
       (define fn (cfg-get-function-by-name cfg 'deflate_fixed_chain_aarch64_asm))
       (check-not-false fn)
       (define rendered
         (parameterize ([current-emit-config default-emit-config])
           (emit-function/result (run-pipeline fn default-pipeline-config))))
       (check-not-false (regexp-match? #rx"\\.globl deflate_fixed_chain_aarch64_asm" rendered))
       (check-false (regexp-match? #rx"^df_flush8:" rendered))
       (check-false (regexp-match? #rx"^df_insert_hash_pos:" rendered))
       (check-false (regexp-match? #rx"^df_search_chain:" rendered))
       (check-not-false (regexp-match? #rx"stp x29, x30" rendered))
       (check-not-false (regexp-match? #rx"emit_current_match" rendered))
       (check-not-false (regexp-match? #rx"reinsert_skipped_loop" rendered))
       (check-not-false (regexp-match? #rx"ubfm w[0-9]+, w[0-9]+, #0, #14" rendered))))

   (test-case "deflate public wrapper calls hidden raw kernel through managed .call"
     (define results (parse-file deflate-chain-asm-source #:syntax 'gnu #:validate? #t))
     (check-equal? (parse-results-error-count results) 0)
     (define cfg (expand-inline-cfg (build-cfg (ok-items results))))
     (define wrapper (cfg-get-function-by-name cfg 'asmp_deflate_raw_fixed))
     (check-not-false wrapper)
     (define insns '())
     (fn-for-each-block
      wrapper
      (lambda (block)
        (set! insns
              (append insns
                      (for/list ([ins (in-pvector (basic-block-instructions block))])
                        ins)))))
     (define bl-index
       (for/first ([ins (in-list insns)]
                   [i (in-naturals)]
                   #:when (and (ast-ins? ins)
                               (eq? (ast-ins-mnemonic ins) 'bl)
                               (match (ast-ins-operands ins)
                                 [(list (? ast-label? label))
                                  (eq? (ast-label-name label)
                                       'deflate_fixed_chain_aarch64_asm)]
                                 [_ #f])))
         i))
     (check-not-false bl-index)
     (define writeback (list-ref insns (add1 bl-index)))
     (check-equal? (ast-ins-mnemonic writeback) 'mov)
     (match (ast-ins-operands writeback)
       [(list (? ast-reg? dst) (? ast-reg? src))
        (check-equal? (ast-reg-id dst) 'written)
        (check-equal? (ast-reg-id src) 0)]
       [_ (fail-check "expected .call output writeback move")]))

   (test-case "--debug-reg-map keeps pre-rewrite allocation records"
     (define results (parse-file deflate-asm-source #:syntax 'gnu #:validate? #t))
     (check-equal? (parse-results-error-count results) 0)
     (define cfg (expand-inline-cfg (build-cfg (ok-items results))))
     (define fn (cfg-get-function-by-name cfg 'deflate_fixed_fast_aarch64_asm))
     (define result (run-pipeline fn default-pipeline-config))
     (define rendered
       (cli:emit-stage-result-assembly
        (cli:run-emit-stage (list result) '()
                            (struct-copy cli:as-options cli:default-as-options
                                         [asm-syntax 'gnu]
                                         [emit-debug-reg-map? #t]
                                         [emit-debug-lines? #f]
                                         [emit-cfi? #f]))))
     (check-not-false (regexp-match? #rx"// asmp debug reg map: deflate_fixed_fast_aarch64_asm" rendered))
     (check-not-false (regexp-match? #rx"// iteration 0:" rendered))
     (check-not-false (regexp-match? #rx"x\\.out -> x[0-9]+" rendered))
     (check-not-false (regexp-match? #rx"x\\.dst_base" rendered)))

   (test-case ".function inline calls are named-only"
     (define good
       (parse-gnu #<<ASM
.function copy (in: x.src, out: x.dst)
entry:
  mov x.dst, x.src
  .return
.end

.asmp.function caller abi=aapcs64 export
entry:
  .inline copy (x.src=x0, x.dst=x1)
  ret
.asmp.end_function
ASM
                  ))
     (check-equal? (parse-results-error-count good) 0)
     (check-not-false (expand-inline-cfg (build-cfg (ok-items good))))
     (check-equal? (parse-results-error-count (parse-gnu ".inline copy x.src=x0\n")) 1)
     (check-equal? (parse-results-error-count (parse-gnu ".inline copy (x.src)\n")) 1))

   (test-case ".function inline binding set is checked"
     (define (check-inline-error call rx)
       (define results
         (parse-gnu
          (format #<<ASM
.function copy (in: x.src, out: x.dst)
entry:
  mov x.dst, x.src
  .return
.end

.asmp.function caller abi=aapcs64 export
entry:
  ~a
  ret
.asmp.end_function
ASM
                  call)))
       (check-equal? (parse-results-error-count results) 0)
       (check-exn (lambda (e) (regexp-match? rx (exn-message e)))
                  (lambda () (expand-inline-cfg (build-cfg (ok-items results))))))
     (check-inline-error ".inline copy (x.src=x0)"
                         #rx"缺少参数绑定")
     (check-inline-error ".inline copy (x.src=x0, x.dst=x1, x.tmp=x2)"
                         #rx"未声明参数")
     (check-inline-error ".inline copy (x.src=x0, x.src=x1, x.dst=x2)"
                         #rx"重复绑定参数"))

   (test-case ".function public C entry lowers ABI live-ins directly"
     (define results
       (parse-gnu #<<ASM
.function api.entry export profile=c-aapcs64 (
  in: x.dst,
  in: x.dst_cap,
  in: x.dst_len,
  in: x.src,
  in: x.src_len,
  in: x.scratch,
  in: x.scratch_len,
  out: w.status
)
entry:
  cmp x.dst_cap, x.src_len
  b.lo small
  mov w.status, #0
  ret
small:
  mov w.status, #1
  ret
.end
ASM
                  ))
     (check-equal? (parse-results-error-count results) 0)
     (define cfg (expand-inline-cfg (build-cfg (ok-items results))))
     (define fn (cfg-get-function-by-name cfg 'api.entry))
     (check-not-false fn)
     (define entry-block (fn-entry-block fn))
     (check-not-false entry-block)
     (define entry-insns (basic-block-instructions entry-block))
     (define entry-prefix
       (for/list ([ins (in-pvector entry-insns)]
                  [i (in-range 28)])
         ins))
     (check-equal? (length entry-prefix) 28)
     (define constraints (take entry-prefix 21))
     (define first-moves (drop entry-prefix 21))
     (check-equal? (length constraints) 21)
     (for ([constraint (in-list constraints)])
       (check-true (ast-directive? constraint))
       (check-equal? (ast-directive-kind constraint) 'reg-interfere)
       (match (ast-directive-args constraint)
         [(list (? ast-reg? formal) (? ast-reg? livein))
          (check-true (symbol? (ast-reg-id formal)))
          (check-true (integer? (ast-reg-id livein)))]
         [_ (fail-check "expected reg-interfere formal/livein args")]))
     (check-equal? (map (lambda (constraint)
                          (ast-reg-id (second (ast-directive-args constraint))))
                        (take constraints 6))
                   '(1 2 3 4 5 6))
     (for ([index (in-range 7)])
       (define formal-move (list-ref first-moves index))
       (check-equal? (ast-ins-mnemonic formal-move) 'mov)
       (define formal-dst (first (ast-ins-operands formal-move)))
       (define formal-src (second (ast-ins-operands formal-move)))
       (check-true (symbol? (ast-reg-id formal-dst)))
       (check-equal? (ast-reg-id formal-src) index))
     (for ([block (in-list (fn-exit-blocks fn))])
       (define insns (for/list ([ins (in-pvector (basic-block-instructions block))]) ins))
       (check-true (>= (length insns) 2))
       (define return-move (list-ref insns (- (length insns) 2)))
       (define ret-ins (last insns))
       (check-equal? (ast-ins-mnemonic return-move) 'mov)
       (check-equal? (ast-ins-mnemonic ret-ins) 'ret)
       (define return-dst (first (ast-ins-operands return-move)))
       (check-equal? (ast-reg-kind return-dst) 'w)
       (check-equal? (ast-reg-id return-dst) 0))
     (define pipeline-result (run-pipeline fn default-pipeline-config))
     (define rendered
       (parameterize ([current-emit-config default-emit-config])
         (emit-function/result pipeline-result)))
     (check-false (regexp-match? #px"mov x1, x3(.|\n)*cmp x1," rendered))
     (define dwarf-rendered
       (parameterize ([current-emit-config
                       (struct-copy emit-config default-emit-config
                                    [emit-debug-info? #t])])
         (emit-function/result pipeline-result)))
     (check-false (regexp-match? #rx"__asmp_entry_arg" dwarf-rendered))
     (define reg-map-rendered
       (cli:emit-stage-result-assembly
        (cli:run-emit-stage (list pipeline-result) '()
                            (struct-copy cli:as-options cli:default-as-options
                                         [asm-syntax 'gnu]
                                         [emit-debug-reg-map? #t]
                                         [emit-debug-lines? #f]
                                         [emit-cfi? #f]))))
     (check-false (regexp-match? #rx"__asmp_entry_arg" reg-map-rendered)))

   ;; 评审 3 F-22: --debug-reg-map 原先按寄存器的类与宽度写去向, d.t 与 z.zz 都写成 q0 (文档说保留视图)
   (test-case "--debug-reg-map writes the target in the source view"
     (define dir (make-temporary-file "asmp-regmap-~a" 'directory))
     (define in (build-path dir "f.asm"))
     (define out (build-path dir "f.s"))
     (call-with-output-file in
       (lambda (o) (display ".function f export (in: x.a, out: x.r)\nentry:\n  fmov d.t, x.a\n  fadd d.t, d.t, d.t\n  fmov x.r, d.t\n  mov z.zz.d, #3\n  ptrue p.pp.d\n  ret\n.end\n" o)))
     (check-equal? (parameterize ([current-error-port (open-output-nowhere)])
                     (cli:assemble (path->string in) #:output (path->string out)
                                   #:abi-config abi-config-source #:default-abi 'aapcs64
                                   #:options (struct-copy cli:as-options cli:default-as-options
                                                          [emit-debug-reg-map? #t])))
                   0)
     (define text (file->string out))
     (check-regexp-match #rx"d[.]t -> d[0-9]+\n" text)
     (check-regexp-match #rx"z[.]zz -> z[0-9]+\n" text)
     (check-regexp-match #rx"x[.]a -> x[0-9]+\n" text)
     (check-false (regexp-match? #rx"-> q[0-9]" text) text)
     (delete-directory/files dir))

   ;; 评审 3 S-7(a): 调试名原先按类 × 宽度另写一张表, FPR 写 q (format-reg-id 写 v); 字节数按规范宽度
   (test-case "debug register names and sizes follow format-reg-id and the canonical width"
     (check-equal? (debug-reg-id->name (make-fpr 3)) "v3")
     (check-equal? (debug-reg-id->name (make-gpr 5)) "x5")
     (check-equal? (debug-reg-id->name (make-virtual-fpr 't)) "v.t")
     (check-equal? (debug-register-byte-size (make-fpr 3)) 16)
     (check-equal? (debug-register-byte-size (make-gpr 5)) 8))

   ;; 评审 3 S-7(d): 分配器派生的副本 (x.t$sv 一类) 原先不算内部寄存器, -g 输出同名的 DWARF 变量
   (test-case "-g lists no derived registers"
     (define dir (make-temporary-file "asmp-derived-~a" 'directory))
     (define in (build-path dir "f.asm"))
     (define out (build-path dir "f.s"))
     (call-with-output-file in
       (lambda (o) (display ".asmp.extern g abi=aapcs64\n.asmp.function f abi=aapcs64 export\nf:\n  .save all\n  mov fp, sp\n  mov x.t, x0\n  .save x.t\n  bl g\n  .restore x.t\n  add x0, x.t, x0\n  .restore all\n  ret\n.asmp.end_function\n" o)))
     (check-equal? (parameterize ([current-error-port (open-output-nowhere)])
                     (cli:assemble (path->string in) #:output (path->string out)
                                   #:abi-config abi-config-source #:default-abi 'aapcs64
                                   #:options (struct-copy cli:as-options cli:default-as-options
                                                          [emit-debug-lines? #t] [emit-debug-reg-map? #t])))
                   0)
     (define text (file->string out))
     (check-true (regexp-match? #rx"[.]asciz \"x[.]t\"" text) text)
     (check-false (regexp-match? #rx"[$]sv" text) text)
     (delete-directory/files dir))

   (test-case ".function entry ABI moves are inserted after leading save"
     (define results
       (parse-gnu #<<ASM
.function api.save_entry export profile=c-aapcs64 (
  in: x.dst_len,
  out: w.status
)
entry:
  .save all
  cbz x.dst_len, bad
  str xzr, [x.dst_len]
  mov w.status, #0
  .restore all
  ret
bad:
  mov w.status, #3
  .restore all
  ret
.end
ASM
                  ))
     (check-equal? (parse-results-error-count results) 0)
     (define cfg (expand-inline-cfg (build-cfg (ok-items results))))
     (define fn (cfg-get-function-by-name cfg 'api.save_entry))
     (check-not-false fn)
     (define rendered
       (parameterize ([current-emit-config default-emit-config])
         (emit-function/result (run-pipeline fn default-pipeline-config))))
     ;; 入口复制可能与 x0 合并而删掉 (value-copy.rkt); 留着时在保存之后
     (define save-pos (car (regexp-match-positions #rx"stp x29, x30" rendered)))
     (define entry-move (regexp-match-positions #rx"mov x[0-9]+, x0" rendered))
     (when entry-move
       (check-true (< (car save-pos) (car (car entry-move))))))

   (test-case ".function entry ABI moves are inserted after explicit frame setup"
     (define results
       (parse-gnu #<<ASM
.function api.frame_entry export profile=c-aapcs64 (
  in: x.dst_len,
  out: w.status
)
entry:
  .save all
  mov x29, sp
  cbz x.dst_len, bad
  str xzr, [x.dst_len]
  mov w.status, #0
  .restore all
  ret
bad:
  mov w.status, #3
  .restore all
  ret
.end
ASM
                  ))
     (check-equal? (parse-results-error-count results) 0)
     (define cfg (expand-inline-cfg (build-cfg (ok-items results))))
     (define fn (cfg-get-function-by-name cfg 'api.frame_entry))
     (check-not-false fn)
     (define rendered
       (parameterize ([current-emit-config default-emit-config])
         (emit-function/result (run-pipeline fn default-pipeline-config))))
     (define frame-pos (car (regexp-match-positions #rx"mov x29, sp" rendered)))
     (define entry-move (regexp-match-positions #rx"mov x[0-9]+, x0" rendered))
     (when entry-move
       (check-true (< (car frame-pos) (car (car entry-move))))))

   (test-case ".function return moves are inserted before trailing restore"
     (define results
       (parse-gnu #<<ASM
.function api.status export profile=c-aapcs64 (
  out: w.status
)
entry:
  .save all
  mov w.status, #7
  .restore all
  ret
.end
ASM
                  ))
     (check-equal? (parse-results-error-count results) 0)
     (define cfg (expand-inline-cfg (build-cfg (ok-items results))))
     (define fn (cfg-get-function-by-name cfg 'api.status))
     (check-not-false fn)
     (define entry-block (fn-entry-block fn))
     (check-not-false entry-block)
     (define insns (for/list ([ins (in-pvector (basic-block-instructions entry-block))]) ins))
     (define return-move-index
       (for/first ([ins (in-list insns)]
                   [i (in-naturals)]
                   #:when (and (ast-ins? ins)
                               (eq? (ast-ins-mnemonic ins) 'mov)
                               (ast-reg? (first (ast-ins-operands ins)))
                               (eq? (ast-reg-kind (first (ast-ins-operands ins))) 'w)
                               (equal? (ast-reg-id (first (ast-ins-operands ins))) 0)))
         i))
     (define restore-index
       (for/first ([ins (in-list insns)]
                   [i (in-naturals)]
                   #:when (and (ast-directive? ins)
                               (eq? (ast-directive-kind ins) 'load!)))
         i))
     (check-not-false return-move-index)
     (check-not-false restore-index)
     (check-true (< return-move-index restore-index)))

   (test-case ".function return slot constraints prevent allocated hidden swaps"
     (define results
       (parse-gnu #<<ASM
.function api.pair abi=aapcs64 (
  out: x.left,
  out: x.right
)
entry:
  mov x.left, x1
  mov x.right, x0
  ret
.end
ASM
                  ))
     (check-equal? (parse-results-error-count results) 0)
     (define cfg (expand-inline-cfg (build-cfg (ok-items results))))
     (define fn (cfg-get-function-by-name cfg 'api.pair))
     (check-not-false fn)
     (define insns
       (for/list ([ins (in-pvector (basic-block-instructions (fn-entry-block fn)))])
         ins))
     (define (reg-id? value kind id)
       (and (ast-reg? value)
            (eq? (ast-reg-kind value) kind)
            (equal? (ast-reg-id value) id)))
     (define (has-interference? formal-id slot-id)
       (for/or ([ins (in-list insns)])
         (and (ast-directive? ins)
              (eq? (ast-directive-kind ins) 'reg-interfere)
              (match (ast-directive-args ins)
                [(list left right)
                 (and (reg-id? left 'x formal-id)
                      (reg-id? right 'x slot-id))]
                [_ #f]))))
     (check-true (has-interference? 'left 1))
     (check-true (has-interference? 'right 0))
     (define rendered
       (parameterize ([current-emit-config default-emit-config])
         (emit-function/result (run-pipeline fn default-pipeline-config))))
     (check-false
      (regexp-match? #rx"mov x0, x1\n    mov x1, x0\n    ret"
                     rendered)))

   ;; 评审 2 S-7: 入口前缀原先不认 .frame, 形参的入口 move 插在 .frame 之前 (mov x29, sp 之后)
   (test-case ".function entry moves go after .frame as after mov x29, sp"
     (define (entry-statements setup)
       (define results
         (parse-gnu (format ".function api.one abi=aapcs64 (\n  in: x.a\n)\nentry:\n  .save all\n  ~a\n  add x0, x.a, #1\n  .restore all\n  ret\n.end\n"
                            setup)))
       (check-equal? (parse-results-error-count results) 0)
       (define fn (cfg-get-function-by-name (expand-inline-cfg (build-cfg (ok-items results))) 'api.one))
       (for/list ([ins (in-pvector (basic-block-instructions (fn-entry-block fn)))]
                  #:when (or (ast-ins? ins)
                             (and (ast-directive? ins) (memq (ast-directive-kind ins) '(frame save!)))))
         (if (ast-ins? ins) (ast-ins-mnemonic ins) (ast-directive-kind ins))))
     (check-equal? (entry-statements ".frame") '(save! frame mov add ret))
     (check-equal? (entry-statements "mov x29, sp") '(save! mov mov add ret)))

   (test-case ".inline-function remains a compatibility alias"
     (define results
       (parse-gnu #<<ASM
.inline-function copy (in: x.src, out: x.dst)
entry:
  mov x.dst, x.src
  .return
.end

.function caller export ()
entry:
  .inline copy (x.src=x0, x.dst=x1)
  ret
.end
ASM
                  ))
     (check-equal? (parse-results-error-count results) 0)
     (check-not-false (expand-inline-cfg (build-cfg (ok-items results)))))

   (test-case "CLI omits inline-selected local .function with no branch references"
     (define path (make-temporary-file "asmp-inline-selected-~a.asm"))
     (call-with-output-file path
       (lambda (out)
         (display #<<ASM
.function helper (inout: x.value)
entry:
  add x.value, x.value, #1
  ret
.end

.function app.main export ()
entry:
  mov x10, #41
  .inline helper (x.value=x10)
  mov x0, x10
  ret
.end
ASM
                  out))
       #:exists 'truncate)
     (parameterize ([abi-config-path abi-config-source]
                    [default-abi-name 'aapcs64])
       (reload-abi-config abi-config-source #:force? #t)
       (define opts (struct-copy cli:as-options cli:default-as-options [input-syntax 'gnu]))
       (define parse-result (cli:run-parse-stage path opts))
       (check-equal? (pvector-length (cli:parse-stage-result-errors parse-result)) 0)
       (define cfg-result
         (cli:run-cfg-stage (cli:parse-stage-result-items parse-result) path opts))
       (check-equal? (pvector-length (cli:cfg-stage-result-errors cfg-result)) 0)
       (define regalloc-result
         (cli:run-regalloc-stage (cli:cfg-stage-result-cfg cfg-result)
                                 (cli:cfg-stage-result-functions cfg-result)
                                 opts))
       (check-equal? (pvector-length (cli:regalloc-stage-result-errors regalloc-result)) 0)
       (check-equal? (map asm-function-name
                          (cli:regalloc-stage-result-functions regalloc-result))
                     '(app.main))))

   ;; 评审 2 F-20: 原先只看 bl, 被 adrp/adr/b 引用的被内联函数也省略, 成了未定义符号
   (test-case "CLI keeps an inline-selected .function referenced by adr/adrp/b"
     (check-equal? (regalloc-stage-function-names #<<ASM
.function helper (inout: x.v)
    add x.v, x.v, #1
    .return
.end
.function caller export (in: x.a, out: x.r)
    mov x.r, x.a
    .inline helper (x.v=x.r)
    adrp x1, helper
    add x1, x1, :lo12:helper
    adr x2, helper
    b helper
.end
ASM
                                                  )
                   '(helper caller)))

   ;; .inline-function 没有调用约定与入口, 被按符号引用时报错 (原先省略, 成了未定义符号)
   (test-case ".inline-function referenced by symbol is an error"
     (check-exn #rx"helper 是只用于内联的函数"
                (lambda ()
                  (regalloc-stage-function-names #<<ASM
.inline-function helper (inout: x.v)
    add x.v, x.v, #1
.end
.function caller export (in: x.a, out: x.r)
    mov x.r, x.a
    .inline helper (x.v=x.r)
    adr x2, helper
.end
ASM
                                                 ))))

   (test-case ".function can be selected by .inline or .call at the call site"
     (define results
       (parse-gnu #<<ASM
.function math.add-one (
  inout: x.value
)
entry:
  add x.value, x.value, #1
  ret
.end

.function app.main export ()
entry:
  mov x10, #41
  .inline math.add-one (x.value=x10)
  .call math.add-one (
    x.value=x10
  )
  mov x0, x10
  ret
.end
ASM
                  ))
     (check-equal? (parse-results-error-count results) 0)
     (define cfg (expand-inline-cfg (build-cfg (ok-items results))))
     (define main-fn (cfg-get-function-by-name cfg 'app.main))
     (check-not-false main-fn)
     (define rendered
       (parameterize ([current-emit-config default-emit-config])
         (emit-function/result (run-pipeline main-fn default-pipeline-config))))
     (check-not-false (regexp-match? #rx"add x[0-9]+, x[0-9]+, #1" rendered))
     (check-not-false (regexp-match? #rx"bl \"?math\\.add-one\"?" rendered)))

   (test-case ".function and .call use named managed signatures"
     (define results
       (parse-gnu #<<ASM
.function my-lib.hash-v1 (
  in: x.src, x.pos,
  out: w.hash
)
entry:
  add w.hash, w.src, w.pos
  ret
.end

.function crypto.deflate.main export (
  in: x.buf,
  out: w.result
)
entry:
  mov x.i, #7
  .call my-lib.hash-v1 (
    x.src=x.buf,
    x.pos=x.i,
    w.hash=w.result
  )
  ret
.end
ASM
                  ))
     (check-equal? (parse-results-error-count results) 0)
     (define cfg (expand-inline-cfg (build-cfg (ok-items results))))
     (define helper (cfg-get-function-by-name cfg 'my-lib.hash-v1))
     (define main-fn (cfg-get-function-by-name cfg 'crypto.deflate.main))
     (check-not-false helper)
     (check-not-false main-fn)
     (check-false (fn-get-info helper 'export #f))
     (check-true (fn-get-info main-fn 'export #f))
     (check-true (fn-get-info main-fn 'public-abi-root? #f))
     (check-equal? (fn-get-info main-fn 'public-abi-profile #f) 'c-aapcs64)
     (define rendered
       (parameterize ([current-emit-config default-emit-config])
         (string-join
          (for/list ([fn (in-list (list helper main-fn))])
            (emit-function/result (run-pipeline fn default-pipeline-config)))
          "\n\n")))
     (check-not-false (regexp-match? #rx"\"my-lib\\.hash-v1\":" rendered))
     (check-not-false (regexp-match? #rx"\\.globl crypto\\.deflate\\.main" rendered))
     (check-not-false (regexp-match? #rx"bl \"my-lib\\.hash-v1\"" rendered))
     (check-not-false (regexp-match? #rx"Lmy_lib_hash_v1\\$entry:" rendered))
     (check-not-false (regexp-match? #rx"Lcrypto_deflate_main\\$entry:" rendered))
     (check-false (regexp-match? #rx"(^|\n)entry:" rendered)))

   (test-case ".call can select a handwritten source variant"
     (define results
       (parse-gnu #<<ASM
.function lib.match.scalar (
  inout: x.value
)
entry:
  add x.value, x.value, #1
  ret
.end

.function lib.match.neon variant-of=lib.match.scalar version=neon-extend feature=neon (
  inout: x.value
)
entry:
  add x.value, x.value, #16
  ret
.end

.function app.main export ()
entry:
  mov x10, #0
  .call lib.match.scalar variant=neon-extend (
    x.value=x10
  )
  .call lib.match.scalar feature=neon (
    x.value=x10
  )
  ret
.end
ASM
                  ))
     (check-equal? (parse-results-error-count results) 0)
     (define cfg (expand-inline-cfg (build-cfg (ok-items results))))
     (define main-fn (cfg-get-function-by-name cfg 'app.main))
     (check-not-false main-fn)
     (define rendered
       (parameterize ([current-emit-config default-emit-config])
         (emit-function/result (run-pipeline main-fn default-pipeline-config))))
     (check-equal? (length (regexp-match* #rx"bl \"?lib\\.match\\.neon\"?" rendered)) 2)
     (check-false (regexp-match? #rx"bl \"?lib\\.match\\.scalar\"?" rendered)))

   (test-case ".function export profile records public ABI metadata"
     (define results
       (parse-gnu #<<ASM
.function asmp.deflate.raw-fixed export profile=apple-c-arm64 ()
entry:
  ret
.end
ASM
                  ))
     (check-equal? (parse-results-error-count results) 0)
     (define cfg (build-cfg (ok-items results)))
     (define fn (cfg-get-function-by-name cfg 'asmp.deflate.raw-fixed))
     (check-not-false fn)
     (check-true (fn-get-info fn 'export #f))
     (check-true (fn-get-info fn 'public-abi-root? #f))
     (check-equal? (fn-get-info fn 'public-abi-profile #f) 'apple-c-arm64)
     (check-false (fn-get-info fn 'profile #f)))

   (test-case ".function profile requires export"
     (define results
       (parse-gnu #<<ASM
.function internal.helper profile=c-aapcs64 ()
entry:
  ret
.end
ASM
                  ))
     (check-equal? (parse-results-error-count results) 0)
     (check-exn #rx"profile=.*without export"
                (lambda () (build-cfg (ok-items results)))))

   (test-case ".call supports fixed FPR and NEON vector slots"
     (define results
       (parse-gnu #<<ASM
.function lib.scale (
  in: d.value,
  out: d.result
)
entry:
  fadd d.result, d.value, d.value
  ret
.end

.function lib.vxor (
  in: v.left.16b,
  in: v.right.16b,
  out: v.result.16b
)
entry:
  eor v.result.16b, v.left.16b, v.right.16b
  ret
.end

.function app.main export ()
entry:
  .call lib.scale (
    d.value=d2,
    d.result=d3
  )
  .call lib.vxor (
    v.left=v10,
    v.right=v11,
    v.result=v12
  )
  ret
.end
ASM
                  ))
     (check-equal? (parse-results-error-count results) 0)
     (define cfg (expand-inline-cfg (build-cfg (ok-items results))))
     (define main-fn (cfg-get-function-by-name cfg 'app.main))
     (check-not-false main-fn)
     (define rendered
       (parameterize ([current-emit-config default-emit-config])
         (emit-function/result (run-pipeline main-fn default-pipeline-config))))
     (check-not-false (regexp-match? #rx"fmov d0, d2" rendered))
     (check-not-false (regexp-match? #rx"bl lib\\.scale" rendered))
     (check-not-false (regexp-match? #rx"fmov d3, d[0-9]+" rendered))
     (check-not-false (regexp-match? #rx"mov v0\\.16b, v10\\.16b" rendered))
     (check-not-false (regexp-match? #rx"mov v1\\.16b, v11\\.16b" rendered))
     (check-not-false (regexp-match? #rx"bl lib\\.vxor" rendered))
     (check-not-false (regexp-match? #rx"mov v12\\.16b, v[0-9]+\\.16b" rendered)))

   (test-case ".call counts GPR and FPR slots independently"
     (define results
       (parse-gnu #<<ASM
.function lib.mix (
  in: x.ga,
  in: d.fa,
  in: x.gb,
  in: d.fb,
  out: x.go,
  out: d.fo
)
entry:
  add x.go, x.ga, x.gb
  fadd d.fo, d.fa, d.fb
  ret
.end

.function app.main export ()
entry:
  .call lib.mix (
    x.ga=x10,
    d.fa=d10,
    x.gb=x11,
    d.fb=d11,
    x.go=x12,
    d.fo=d12
  )
  ret
.end
ASM
                  ))
     (check-equal? (parse-results-error-count results) 0)
     (define cfg (expand-inline-cfg (build-cfg (ok-items results))))
     (define main-fn (cfg-get-function-by-name cfg 'app.main))
     (check-not-false main-fn)
     (define rendered
       (parameterize ([current-emit-config default-emit-config])
         (emit-function/result (run-pipeline main-fn default-pipeline-config))))
     (check-not-false (regexp-match? #rx"mov x0, x10" rendered))
     (check-not-false (regexp-match? #rx"fmov d0, d10" rendered))
     (check-not-false (regexp-match? #rx"mov x1, x11" rendered))
     (check-not-false (regexp-match? #rx"fmov d1, d11" rendered))
     (check-not-false (regexp-match? #rx"mov x12, x[0-9]+" rendered))
     (check-not-false (regexp-match? #rx"fmov d12, d[0-9]+" rendered)))

   (test-case ".call supports register-only SVE vector and predicate slots"
     (define results
       (parse-gnu #<<ASM
.function lib.sve (
  in: z.input.B,
  in: p.mask,
  out: z.output.B,
  out: p.out
)
entry:
  orr z.output.d, z.input.d, z.input.d
  mov p.out.b, p.mask.b
  ret
.end

.function app.main export ()
entry:
  .call lib.sve (
    z.input=z10,
    p.mask=p5,
    z.output=z11,
    p.out=p6
  )
  ret
.end
ASM
                  ))
     (check-equal? (parse-results-error-count results) 0)
     (define cfg (expand-inline-cfg (build-cfg (ok-items results))))
     (define callee-fn (cfg-get-function-by-name cfg 'lib.sve))
     (check-not-false callee-fn)
     (define rendered-callee
       (parameterize ([current-emit-config default-emit-config])
         (emit-function/result (run-pipeline callee-fn default-pipeline-config))))
     (check-not-false (regexp-match? #rx"lib\\.sve:\n\\.Llib_sve\\$entry:\n    " rendered-callee))
     (check-false (regexp-match? #rx"lib\\.sve:\n    [^\n]+\n\\.Llib_sve\\$entry:" rendered-callee))
     (define main-fn (cfg-get-function-by-name cfg 'app.main))
     (check-not-false main-fn)
     (define rendered
       (parameterize ([current-emit-config default-emit-config])
         (emit-function/result (run-pipeline main-fn default-pipeline-config))))
     (check-not-false (regexp-match? #rx"orr z0\\.d, z10\\.d, z10\\.d" rendered))
     (check-not-false (regexp-match? #rx"mov p0\\.b, p5\\.b" rendered))
     (check-not-false (regexp-match? #rx"bl lib\\.sve" rendered))
     (check-not-false (regexp-match? #rx"orr z11\\.d, z[0-9]+\\.d, z[0-9]+\\.d" rendered))
     (check-not-false (regexp-match? #rx"mov p6\\.b, p[0-9]+\\.b" rendered)))

   (test-case ".call to public C-like root reads outputs from return slots"
     (define results
       (parse-gnu #<<ASM
.function api.add export profile=c-aapcs64 (
  in: x.left,
  in: x.right,
  out: x.result
)
entry:
  add x.result, x.left, x.right
  ret
.end

.function app.main export ()
entry:
  .call api.add (
    x.left=x10,
    x.right=x11,
    x.result=x12
  )
  ret
.end
ASM
                  ))
     (check-equal? (parse-results-error-count results) 0)
     (define cfg (expand-inline-cfg (build-cfg (ok-items results))))
     (define main-fn (cfg-get-function-by-name cfg 'app.main))
     (check-not-false main-fn)
     (define rendered
       (parameterize ([current-emit-config default-emit-config])
         (emit-function/result (run-pipeline main-fn default-pipeline-config))))
     (check-not-false (regexp-match? #rx"mov x0, x10" rendered))
     (check-not-false (regexp-match? #rx"mov x1, x11" rendered))
     (check-not-false (regexp-match? #rx"bl api\\.add" rendered))
     (check-not-false (regexp-match? #rx"mov x12, x0" rendered))
     (check-false (regexp-match? #rx"mov x12, x2" rendered)))

   (test-case ".call uses one temp for cyclic input slot moves"
     (define results
       (parse-gnu #<<ASM
.function lib.mix (
  in: x.left,
  in: x.right
)
entry:
  ret
.end

.function app.main export ()
entry:
  .call lib.mix (
    x.left=x1,
    x.right=x0
  )
  ret
.end
ASM
                  ))
     (check-equal? (parse-results-error-count results) 0)
     (define cfg (expand-inline-cfg (build-cfg (ok-items results))))
     (define main-fn (cfg-get-function-by-name cfg 'app.main))
     (check-not-false main-fn)
     (define entry-block (fn-entry-block main-fn))
     (define insns
       (for/list ([ins (in-pvector (basic-block-instructions entry-block))]
                  [i (in-range 3)])
         ins))
     (check-equal? (map ast-ins-mnemonic insns) '(mov mov mov))
     (define temp (first (ast-ins-operands (first insns))))
     (check-equal? (ast-reg-id temp) (string->symbol "__asmp_call_in$0"))
     (check-equal? (ast-reg-id (second (ast-ins-operands (first insns)))) 1)
     (check-equal? (ast-reg-id (first (ast-ins-operands (second insns)))) 1)
     (check-equal? (ast-reg-id (second (ast-ins-operands (second insns)))) 0)
     (check-equal? (ast-reg-id (first (ast-ins-operands (third insns)))) 0)
     (check-equal? (ast-reg-id (second (ast-ins-operands (third insns))))
                   (ast-reg-id temp)))

   (test-case ".call uses one temp for cyclic output writeback"
     (define results
       (parse-gnu #<<ASM
.function lib.pair (
  out: x.left,
  out: x.right
)
entry:
  mov x.left, #1
  mov x.right, #2
  ret
.end

.function app.main export ()
entry:
  .call lib.pair (
    x.left=x1,
    x.right=x0
  )
  ret
.end
ASM
                  ))
     (check-equal? (parse-results-error-count results) 0)
     (define cfg (expand-inline-cfg (build-cfg (ok-items results))))
     (define main-fn (cfg-get-function-by-name cfg 'app.main))
     (check-not-false main-fn)
     (define insns '())
     (fn-for-each-block
      main-fn
      (lambda (block)
        (set! insns
              (append insns
                      (for/list ([ins (in-pvector (basic-block-instructions block))])
                        ins)))))
     (define bl-index
       (for/first ([ins (in-list insns)]
                   [i (in-naturals)]
                   #:when (and (ast-ins? ins)
                               (eq? (ast-ins-mnemonic ins) 'bl)))
         i))
     (check-not-false bl-index)
     (define output-moves (take (drop insns (add1 bl-index)) 3))
     (check-equal? (map ast-ins-mnemonic output-moves) '(mov mov mov))
     (define temp (first (ast-ins-operands (first output-moves))))
     (check-equal? (ast-reg-id temp) (string->symbol "__asmp_call_out$0"))
     (check-equal? (ast-reg-id (second (ast-ins-operands (first output-moves)))) 0)
     (check-equal? (ast-reg-id (first (ast-ins-operands (second output-moves)))) 0)
     (check-equal? (ast-reg-id (second (ast-ins-operands (second output-moves)))) 1)
     (check-equal? (ast-reg-id (first (ast-ins-operands (third output-moves)))) 1)
     (check-equal? (ast-reg-id (second (ast-ins-operands (third output-moves))))
                   (ast-reg-id temp)))

   (test-case ".call input slot constraints prevent allocated hidden swaps"
     (define results
       (parse-gnu #<<ASM
.function lib.mix (
  in: x.left,
  in: x.right
)
entry:
  ret
.end

.function app.main export ()
entry:
  mov x.a, x1
  mov x.b, x0
  .call lib.mix (
    x.left=x.a,
    x.right=x.b
  )
  ret
.end
ASM
                  ))
     (check-equal? (parse-results-error-count results) 0)
     (define cfg (expand-inline-cfg (build-cfg (ok-items results))))
     (define main-fn (cfg-get-function-by-name cfg 'app.main))
     (define rendered
       (parameterize ([current-emit-config default-emit-config])
         (emit-function/result (run-pipeline main-fn default-pipeline-config))))
     (check-false
      (regexp-match? #rx"mov x0, x1\n    mov x1, x0\n    bl lib\\.mix"
                     rendered))
     (check-not-false
      (regexp-match? #px"mov x[0-9]+, x1\n    mov x1, x0\n    mov x0, x[0-9]+"
                     rendered)))

   (test-case ".call output slot constraints prevent allocated hidden swaps"
     (define results
       (parse-gnu #<<ASM
.function lib.pair (
  out: x.left,
  out: x.right
)
entry:
  mov x.left, #1
  mov x.right, #2
  ret
.end

.function app.main export ()
entry:
  .call lib.pair (
    x.left=x.a,
    x.right=x.b
  )
  mov x1, x.a
  mov x0, x.b
  ret
.end
ASM
                  ))
     (check-equal? (parse-results-error-count results) 0)
     (define cfg (expand-inline-cfg (build-cfg (ok-items results))))
     (define main-fn (cfg-get-function-by-name cfg 'app.main))
     (define rendered
       (parameterize ([current-emit-config default-emit-config])
         (emit-function/result (run-pipeline main-fn default-pipeline-config))))
     (check-false
      (regexp-match? #rx"bl lib\\.pair\n    mov x1, x0\n    mov x0, x1"
                     rendered))
     (check-not-false
      (regexp-match? #px"mov x[0-9]+, x1\n    mov x1, x0\n    mov x0, x[0-9]+"
                     rendered)))

   (test-case ".call SVE MVP rejects predicate slot overflow with source locations"
     (define results
       (parse-string #<<ASM
.function lib.too-many-preds (
  in: p.a,
  in: p.b,
  in: p.c,
  in: p.d,
  in: p.e
)
entry:
  ret
.end
ASM
                     #:source "pred-overflow.asm"
                     #:syntax 'gnu
                     #:validate? #t))
     (check-equal? (parse-results-error-count results) 0)
     (check-exn
      (lambda (e)
        (and (regexp-match? #rx"pred-overflow\\.asm:1:0" (exn-message e))
             (regexp-match? #rx"no predicate slot"
                            (exn-message e))))
      (lambda ()
        (expand-inline-cfg (build-cfg (ok-items results))))))

   (test-case "multi-input parse lets .call find another module definition"
     (define caller-path (make-temporary-file "asmp-caller-~a.asm"))
     (define callee-path (make-temporary-file "asmp-callee-~a.asm"))
     (call-with-output-file caller-path
       (lambda (out)
         (display #<<ASM
.function app.main export (
  out: x.result
)
entry:
  .call lib.math.inc (x.value=x.result)
  ret
.end
ASM
                  out))
       #:exists 'truncate/replace)
     (call-with-output-file callee-path
       (lambda (out)
         (display #<<ASM
.function lib.math.inc (
  out: x.value
)
entry:
  mov x.value, #1
  ret
.end
ASM
                  out))
       #:exists 'truncate/replace)
     (define parse-result
       (cli:run-parse-stage/files
        (list (path->string caller-path)
              (path->string callee-path))
        (struct-copy cli:as-options cli:default-as-options [input-syntax 'gnu])))
     (check-true (pvector-empty? (cli:parse-stage-result-errors parse-result)))
     (define cfg
       (expand-inline-cfg
        (build-cfg (cli:parse-stage-result-items parse-result) 'multi-test)))
     (define main-fn (cfg-get-function-by-name cfg 'app.main))
     (check-not-false main-fn)
     (define rendered
       (parameterize ([current-emit-config default-emit-config])
         (emit-function/result (run-pipeline main-fn default-pipeline-config))))
     (check-not-false (regexp-match? #rx"bl lib\\.math\\.inc" rendered)))

   (test-case ".asmp.function accepts whitespace-separated ABI attributes"
     (define results
       (parse-gnu #<<ASM
.asmp.function gnu_vreg abi=aapcs64 export
gnu_vreg:
  mov x.tmp, x0
  add x0, x.tmp, #1
  ret
.asmp.end_function
ASM
                  ))
     (check-equal? (parse-results-error-count results) 0)
     (define fn (car (ok-items results)))
     (check-equal? (ast-directive-kind fn) 'function)
     (check-equal? (hash-ref (ast-directive-args fn) 'abi #f) 'aapcs64)
     (check-true (hash-ref (ast-directive-args fn) 'export #f)))

   (test-case ".asmp.extern accepts per-symbol call ABI"
     (define results
       (parse-gnu #<<ASM
.asmp.extern ext_call abi=naked
caller:
  bl ext_call
  ret
.size caller, .-caller
ASM
                  ))
     (check-equal? (parse-results-error-count results) 0)
     (define cfg (build-cfg (ok-items results)))
     (check-equal? (hash-ref (cfg-get-info cfg 'extern-abi-names (hash)) 'ext_call #f)
                   'naked))

   (test-case "GNU shifted register operand uses the existing flat AST shape"
     (define results
       (parse-gnu #<<ASM
shifted:
  add x0, x1, x2, lsl #3
  ret
.size shifted, .-shifted
ASM
                  ))
     (check-equal? (parse-results-error-count results) 0)
     (define add-ins (car (instructions results)))
     (define ops (ast-ins-operands add-ins))
     (check-equal? (length ops) 5)
     (check-true (ast-shift? (list-ref ops 3)))
     (check-equal? (ast-shift-kind (list-ref ops 3)) 'lsl)
     (check-true (ast-imm? (list-ref ops 4)))
     (check-equal? (ast-imm-value (list-ref ops 4)) 3))

   (test-case "GNU extended register memory operand lowers to ast-mem"
     (define results
       (parse-gnu #<<ASM
load_indexed:
  ldr w10, [x3, w9, uxtw #2]
  ret
.size load_indexed, .-load_indexed
ASM
                  ))
     (check-equal? (parse-results-error-count results) 0)
     (define ldr-ins (car (instructions results)))
     (define mem (cadr (ast-ins-operands ldr-ins)))
     (check-true (ast-mem? mem))
     (check-equal? (ast-reg-kind (ast-mem-base mem)) 'x)
     (check-equal? (ast-reg-id (ast-mem-base mem)) 3)
     (check-equal? (ast-reg-kind (ast-mem-offset mem)) 'w)
     (check-equal? (ast-reg-id (ast-mem-offset mem)) 9)
     (check-true (ast-extend? (ast-mem-extend mem)))
     (check-equal? (ast-extend-kind (ast-mem-extend mem)) 'uxtw)
     (check-equal? (ast-extend-amount (ast-mem-extend mem)) 2))

   (test-case "GNU SVE [Xn, #imm, MUL VL] lowers to ast-mem with a mul vl shift"
     (define results
       (parse-gnu #<<ASM
load_vl:
  ld1d {z0.d}, p0/z, [x0, #-3, mul vl]
  ret
.size load_vl, .-load_vl
ASM
                  ))
     (check-equal? (parse-results-error-count results) 0)
     (define mem (caddr (ast-ins-operands (car (instructions results)))))
     (check-true (ast-mem? mem))
     (check-equal? (ast-imm-value (ast-mem-offset mem)) -3)
     (check-equal? (ast-shift-kind (ast-mem-shift mem)) '|mul vl|))

   (test-case "GNU element and list indexes, FP immediates, post-index register"
     (define results
       (parse-gnu #<<ASM
idx:
  mul v0.4s, v1.4s, v2.s[1]
  ld2 {v0.s, v1.s}[3], [x0], x2
  fmov d0, #0.5
  ret
.size idx, .-idx
ASM
                  ))
     (check-equal? (parse-results-error-count results) 0)
     (match-define (list mul ld2 fmov _) (instructions results))
     (check-equal? (ast-reg-index (caddr (ast-ins-operands mul))) 1)
     (define lst (car (ast-ins-operands ld2)))
     (check-equal? (map ast-reg-index (ast-reglist-regs lst)) '(3 3))
     (check-equal? (emit-operand lst) "{ v0.s, v1.s }[3]")
     (define mem (cadr (ast-ins-operands ld2)))
     (check-equal? (ast-mem-index-mode mem) 'post)
     (check-equal? (ast-reg-id (ast-mem-offset mem)) 2)
     (check-equal? (ast-imm-value (cadr (ast-ins-operands fmov))) 0.5))

   (test-case "Architectural names are ast-name; only <label> positions are labels"
     (define results
       (parse-gnu #<<ASM
names:
  dsb ish
  prfm pldl1keep, [x0]
  ptrue p0.s, vl8
  b names
  ret
.size names, .-names
ASM
                  ))
     (check-equal? (parse-results-error-count results) 0)
     (match-define (list dsb prfm ptrue b _) (instructions results))
     (check-true (ast-name? (car (ast-ins-operands dsb))))
     (check-true (ast-name? (car (ast-ins-operands prfm))))
     (check-true (ast-name? (cadr (ast-ins-operands ptrue))))
     (check-true (ast-label? (car (ast-ins-operands b))))
     (parameterize ([current-emit-config apple-emit-config])
       (check-equal? (string-trim (emit-instruction dsb)) "dsb ish")
       (check-equal? (string-trim (emit-instruction prfm)) "prfm pldl1keep, [x0]")))

   (test-case "SME ZA/ZT0, MOPS and PSEL operands become ast-form and print as written"
     (define lines
       '("mova za0h.b[w12, 1], p1/m, z1.b" "fmla za.s[w8, 0, vgx2], { z0.s, z1.s }, z2.s"
         "ld1q { za0h.q[w12, 0] }, p1/z, [x0]" "zero { zt0 }" "cpyfp [x0]!, [x1]!, x2!"
         "psel p1, p2, p3.d[w12, 1]"))
     (define results
       (parse-gnu (string-append "sme:\n" (string-join (map (lambda (l) (string-append "  " l)) lines) "\n")
                                 "\n  ret\n.size sme, .-sme\n")))
     (check-equal? (parse-results-error-count results) 0)
     (define inss (drop-right (instructions results) 1))
     (check-true (ast-form? (car (ast-ins-operands (car inss)))))
     (check-equal? (for/list ([i (in-list inss)]) (string-trim (emit-instruction i))) lines)
     (define bad (parse-gnu "f:\n  mova za0h.b[w.i, 1], p1/m, z1.b\n  ret\n.size f, .-f\n"))
     (check-equal? (parse-results-error-count bad) 1))

   (test-case "list index in rktasm spelling {..}@n; a line no MRS encoding matches is rejected even with a form operand"
     (define ok (parse-gnu "f:\n  ld1 {v0.s}@1, [x0], #4\n  ret\n.size f, .-f\n"))
     (check-equal? (parse-results-error-count ok) 0)
     (check-equal? (map ast-reg-index (ast-reglist-regs (car (ast-ins-operands (car (instructions ok)))))) '(1))
     (for ([l (list "ld1 {v0.s}@1, [x0], #8" "mova za0h.b[w12, 1:2], p1/m, z1.b")])
       (define bad (parse-gnu (format "f:\n  ~a\n  ret\n.size f, .-f\n" l)))
       (check-equal? (parse-results-error-count bad) 1 l)))

   (test-case "GNU relocation expressions lower to existing label reloc AST"
     (define results
       (parse-gnu #<<ASM
.extern extvar
reloc_user:
  adrp x0, :got:extvar
  ldr x0, [x0, :got_lo12:extvar]
  adrp x1, :pg_hi21:local_data
  add x1, x1, #:lo12:local_data
  ret
local_data:
  ret
.size reloc_user, .-reloc_user
ASM
                  ))
     (check-equal? (parse-results-error-count results) 0)
     (define insns (instructions results))
     (define adrp-got (cadr (ast-ins-operands (list-ref insns 0))))
     (define ldr-mem (cadr (ast-ins-operands (list-ref insns 1))))
     (define adrp-page (cadr (ast-ins-operands (list-ref insns 2))))
     (define add-lo12 (list-ref (ast-ins-operands (list-ref insns 3)) 2))
     (check-equal? (ast-label-reloc adrp-got) 'GOTPAGE)
     (check-equal? (ast-label-reloc (ast-mem-offset ldr-mem)) 'GOTPAGEOFF)
     (check-equal? (ast-label-reloc adrp-page) 'PAGE)
     (check-equal? (ast-label-reloc add-lo12) 'PAGEOFF))

   (test-case "GNU data directives are preserved as module items"
     (define results
       (parse-gnu #<<ASM
.section .rodata
.globl data_msg
data_msg:
  .asciz "hello, data"
  .ascii "raw"
  .byte 1, 2, 0xff
  .byte2 0x1234
  .byte4 0x12345678, data_msg
  .byte8 0x1122334455667788, data_msg
  .byte16 1
  .byte32 1
  .word 7
ASM
                  ))
     (check-equal? (parse-results-error-count results) 0)
     (define items (ok-items results))
     (define cfg (build-cfg items))
     (define module-items (cfg-get-info cfg 'module-items '()))
     (check-equal? (map ast-directive-kind module-items)
                   '(section global label asciz ascii byte byte2 byte4 byte8 byte16 byte32 byte4))
     (define rendered
       (parameterize ([current-emit-config default-emit-config])
         (emit-module cfg)))
     (check-not-false (regexp-match? #rx"\\.section \\.rodata" rendered))
     (check-not-false (regexp-match? #rx"data_msg:" rendered))
     (check-not-false (regexp-match? #rx"\\.asciz \"hello, data\"" rendered))
     (check-not-false (regexp-match? #rx"\\.ascii \"raw\"" rendered))
     (check-not-false (regexp-match? #rx"\\.byte 1, 2, 255" rendered))
     (check-not-false (regexp-match? #rx"\\.2byte 4660" rendered))
     (check-not-false (regexp-match? #rx"\\.4byte 305419896, data_msg" rendered))
     (check-not-false (regexp-match? #rx"\\.8byte 1234605616436508552, data_msg" rendered))
     (check-not-false (regexp-match? #rx"\\.octa 1" rendered))
     (check-not-false (regexp-match? #rx"\\.octa 1, 0" rendered))
     (check-not-false (regexp-match? #rx"\\.4byte 7" rendered)))

   (test-case "GNU .data section maps to Apple data section"
     (define results
       (parse-gnu #<<ASM
.data
.align 3
.globl runtime_flag
runtime_flag:
  .byte8 1
ASM
                  ))
     (check-equal? (parse-results-error-count results) 0)
     (define cfg (build-cfg (ok-items results)))
     (define rendered
       (parameterize ([current-emit-config apple-emit-config])
         (emit-module cfg)))
     (check-not-false (regexp-match? #rx"\\.section __DATA,__data" rendered))
     (check-not-false (regexp-match? #rx"\\.p2align 3" rendered))
     (check-not-false (regexp-match? #rx"_runtime_flag:" rendered))
     (check-not-false (regexp-match? #rx"\\.8byte 1" rendered)))

   (test-case "GNU data directives reject ambiguous scalar payloads"
     (check-equal? (parse-results-error-count (parse-gnu ".asciz\n")) 1)
     (check-equal? (parse-results-error-count (parse-gnu ".byte \"x\"\n")) 1)
     ;; 1 字节的符号数据两个汇编器都拒 (评审 3 F-17 时发现); .quad "x" 是带引号的符号, 收
     (check-equal? (parse-results-error-count (parse-gnu ".byte data_msg\n")) 1)
     (check-equal? (parse-results-error-count (parse-gnu ".quad \"x y\"\n")) 0)
     (check-equal? (parse-results-error-count (parse-gnu ".byte 256\n")) 1)
     (check-equal? (parse-results-error-count (parse-gnu ".byte4 0x100000000\n")) 1)
     (check-equal? (parse-results-error-count (parse-gnu ".word 0x100000000\n")) 1)
     (check-equal? (parse-results-error-count (parse-gnu ".byte16 data_msg\n")) 1)
     (check-equal? (parse-results-error-count (parse-gnu ".byte32 data_msg\n")) 1))

   (test-case "relocated labels emit in GNU and Apple spellings from one AST"
     (define add-ins
       (ast-ins 'add #f
                (list (ast-reg 'x 0 #f #f #f #f no-srcloc)
                      (ast-reg 'x 0 #f #f #f #f no-srcloc)
                      (ast-label 'extvar 'PAGEOFF 0 no-srcloc))
                no-srcloc))
     (check-equal? (parameterize ([current-emit-config default-emit-config])
                     (emit-instruction add-ins))
                   "    add x0, x0, :lo12:extvar")
     (check-equal? (parameterize ([current-emit-config apple-emit-config])
                     (emit-instruction add-ins))
                   "    add x0, x0, _extvar@PAGEOFF"))

   (test-case "PAGE relocation emits as bare GNU ADRP operand"
     (define adrp-ins
       (ast-ins 'adrp #f
                (list (ast-reg 'x 0 #f #f #f #f no-srcloc)
                      (ast-label 'extvar 'PAGE 0 no-srcloc))
                no-srcloc))
     (check-equal? (parameterize ([current-emit-config default-emit-config])
                     (emit-instruction adrp-ins))
                   "    adrp x0, extvar")
     (check-equal? (parameterize ([current-emit-config apple-emit-config])
                     (emit-instruction adrp-ins))
                   "    adrp x0, _extvar@PAGE"))

   (test-case "GNU frontend reports shared validation errors"
     (define results
       (parse-gnu #<<ASM
bad_add:
  add x0, x1
  ret
.size bad_add, .-bad_add
ASM
                  ))
     (define errors (parse-results-filter-errors results))
     (check-equal? (length errors) 1)
     (check-equal? (parse-error-kind (parse-result-parse-error (car errors)))
                   'validation))))

;; 评审 1 R3-6、R3-8: pn. 开头的标号与函数名; 写错时的报错说清是哪里错
(define (error-messages source)
  (for/list ([r (in-list (parse-results-filter-errors (parse-gnu source)))])
    (parse-error-message (parse-result-parse-error r))))

(define report-tests
  (test-suite
   "报错与 pn. 名字"

   (test-case "pn. 开头的标号与函数名照常是名字 (原先报 pn 寄存器须为物理)"
     (check-equal? (error-messages ".function pn.helper export ()\nentry:\n  b pn.done\npn.done:\n  ret\n.end\n")
                   '()))

   (test-case "报错说清错在哪里"
     (define (one line)
       (define ms (error-messages (string-append ".asmp.function f export\n  " line "\n  ret\n.asmp.end_function\n")))
       (check-equal? (length ms) 1 line)
       (car ms))
     (check-regexp-match #rx"寄存器区间只能写物理寄存器" (one "ld1 {v.a.4s - v.d.4s}, [x0]"))
     (check-false (regexp-match? #rx"按 MRS 汇编语法合法" (one "ld1 {v.a.4s - v.d.4s}, [x0]")))
     (check-regexp-match #rx"括号不配对 \\(缺 }\\)" (one "ld1 {v0.4s, v1.4s, [x0]"))
     (check-regexp-match #rx"括号不配对 \\(多余的 ]\\)" (one "ld1 {v0.4s, v1.4s}], [x0]"))
     ;; 没有编码匹配: 附最接近的写法 (该写 ld2 时看得出单通道 ld1 只有一个寄存器)
     (check-regexp-match #rx"LD1 [{]<Vt>[.]B[}][[]<index>[]]" (one "ld1 {v0.s, v1.s}[1], [x0]"))
     (check-regexp-match #rx"pn 只能写物理寄存器" (one "ptrue pn.x.b")))))

(module+ main
  (void (run-tests gnu-frontend-tests))
  (void (run-tests report-tests)))

(module+ test
  (void (run-tests gnu-frontend-tests))
  (void (run-tests report-tests)))
