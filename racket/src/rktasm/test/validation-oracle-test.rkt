#lang racket
(require "../driver/wiring.rkt")   ; 装配组件的接口 (docs/design-structure.md §5)

;; ============================================================
;; 校验与汇编器的实测判定一致: 通用寄存器 31 号与 C 组 no-syntax 改拒后的回归
;; ============================================================
;; 数据 test/fixtures/validation-oracle.tsv, 每行一条输入与 clang 21 (llvm-mc -filetype=obj)、
;; GNU as 2.42 的判定; rktasm 收 <=> clang 收且 GNU as 收 (GNU as 缺特性的按收)。
;;   zr   LLVM MC 测试里两个汇编器都收的行, 逐个通用寄存器操作数换成 xzr/wzr (按匹配到的
;;        编码与操作数位置去重): MRS 只在部分编码列 XZR 候选 (grammar/util/compile.rkt 第 5
;;        条); 31 号另有含义的由指令 condition 的 "Rm != '11111'" 排除 (check.rkt 第 11 条)
;;   v10  评审 2 V-10: C 组把没有 MRS 写法的行改拒后, 原先能汇编的 183 行被拒 (bic/uxtw
;;        别名、#0x0、#0.500000、decp z0.d, p0、dup z0.d, sp、[x0, xzr] ...)
;;   v7   评审 2 V-7/V-9: SVE DUP/CPY/MOV 立即数 (三处各算) 与 ADD/SUB/SUBR/SQADD/UQADD/SQSUB/UQSUB
;;        的立即数 (移位无规则), 按助记符 × 元素 × 值 × 移位枚举
;;   v16  评审 2 V-16: ADD/SUB/CMP/CMN 扩展寄存器形式 lsl 不写量
;;   v24  评审 2 V-24: 名字大小写混写 (GNU as 只收全小写或全大写的几类; grammar/util/name-case.rkt)
;;   v19  评审 2 V-19: CMPBR 立即数 (CBGE/CBHS/CBLE/CBLS 别名的值与字段差 1)
;;   v21  评审 2 V-21: ADDPT/SUBPT 的 lsl 量 0-7 (原先按扩展寄存器的 0-4)
;;   v20  评审 2 V-20: 两个汇编器都收的另一种写法 (SVE 条件别名、beq、SVE 单寄存器不写花括号、
;;        fmov z0.s, #0; parser/util/ast.rkt)
;;   v23  评审 2 V-23: 常量表达式 (#~2、#(31-2); parser/util/const-expr.rkt)、lsl# 12、[x1, #8] !、
;;        v0.s [1]、trcextinselr
;;   pool 评审 2 V-20: LDR 的字面量池 ldr x0, =<值> (grammar/util/literal-pool.rkt)
;;   n2   整数字面量: 0 开头八进制 (#010 即 8, #08 两者都拒)、0b 二进制 (V-23 时发现;
;;        parser/util/integer-literal.rkt)
;;   n1   标号取条件、移位、扩展名 (V-24 时发现): clang 在 cbz/tbz/ldr 字面量/CMPBR 的标号位置把
;;        移位、扩展名读成移位/扩展 (grammar/util/names.rkt keyword-names-at-labels)
;;   sh3  评审 3 V-7: clang 拒、GNU as 收的立即数写法 (#1, lsl #(12)、-2, lsl #12、dsb #(0x10)、
;;        cntb x0, all, mul 4) 与两者都收的 (bic w0, w1, 2、ldrb w0, [x1, x2, lsl 0]、
;;        adds w0, w2, 0-2, lsl 12; grammar/util/normalize.rkt clang-rejected-immediate-spelling)
;;   i64  评审 3 V-8/V-9: 有符号位置按 64 位补码读 (dup z0.b, #0xffffffffffffffff、ldur x0, [x1,
;;        #0xfffffffffffffff8]), SVE 加减立即数写 lsl #0 时 256 的倍数
;;   fp2  评审 3 V-14: 浮点立即数 #1e1、#1.、#.5e1、无 # 与尾随 0; #00.5、#0e0 clang 拒; 舍入
;;        (clang 向零, GNU as 就近) 与负零 (parser/util/real-literal.rkt)
;;   ex3  评审 3 V-16: 无 # 的常量表达式 ([x1, 2*4]、add x0, x1, (8))、下标 (v0.s[1+1])、#[1+2]、
;;        字符转义 #'\n'; 屏障与预取的第一个操作数不写 # 时 clang 只收整数开头的 (dsb (3) 拒)
;;   tb3  评审 3 V-10: tbl z0.b, z1.b, z2.b (单表不写花括号)、ldr/str pn8、mov pn8.b, pn9.b、pfalse pn15.b
;;        两个汇编器都收 (只混用一个 pn 的 GNU as 拒)
;;   rs3  评审 3 V-12: LLVM 标为退役的 19 个系统寄存器名 (mpamvidcr_el2、tpmin0_el0 ...), clang 与 GNU as
;;        都拒 (syntax/util/sysreg.rkt retired-sysreg-name?)
;; 父提交上 zr 不一致 167 行 (误拒 149: 两个汇编器都收、rktasm 拒; 误收 18: casp … [xzr]、ld64b xzr、
;; stxr wzr, wzr 一类; 评审 3 V-18 在父提交 067bd79adf 上复跑)、v10 191 行。

(require rackunit
         rackunit/text-ui
         racket/runtime-path
         "../parser/component/frontend.rkt")

(define-runtime-path oracle "fixtures/validation-oracle.tsv")

;; 有意与参考工具不同的 (docs/mrs-grammar-validator.md §12、§17):
;;   S0_/S1_ 通用系统寄存器名: op0 = 0、1 不在 MRS/MSR 的编码里 (o0 只给 2、3), 两个汇编器
;;   按 SYS/SYSL 一类编码收
;; 另外 ARM ARM 定为不可预测的寄存器重合 (ldxp x1, x1, [x0] 一类) 两个汇编器都收、rktasm 拒
;; (grammar/util/reg-relations.rkt); 数据里没有这类行, 不列入例外
(define (exception? line)
  (regexp-match? #px"(?i:^(mrs|msr)\\s.*\\bs[01]_)" line))

(define (validates? line)
  (define p (parse-string (string-append ".asmp.function f export\n  " line "\n  ret\n.asmp.end_function\n")
                          #:syntax 'gnu #:validate? #t))
  (zero? (parse-results-error-count p)))

;; 整数 PC 偏移改写成标号 (评审 2 V-1), 目标须是同一函数里的指令: 单行测试函数里 adr xzr, 100
;; 一类落在函数之外, 按设计报错, 不是校验的误拒
(define (layout-rejection? line)
  (define p (parse-string (string-append ".asmp.function f export\n  " line "\n  ret\n.asmp.end_function\n")
                          #:syntax 'gnu #:validate? #t))
  (for/or ([r (in-list (parse-results-items p))])
    (define e (parse-result-parse-error r))
    (and e (regexp-match? #rx"目标在函数之外" (parse-error-message e)))))

(define rows
  (for/list ([l (in-list (file->lines oracle))]
             #:unless (or (string=? l "") (string-prefix? l "#")))
    (string-split l "\t")))

(define (mismatches source)
  (for/list ([r (in-list rows)]
             #:when (equal? (list-ref r 3) source)
             #:unless (exception? (car r))
             #:unless (layout-rejection? (car r))
             #:unless (eq? (and (equal? (cadr r) "ok") (member (caddr r) '("ok" "nofeat")) #t)
                           (and (validates? (car r)) #t)))
    (car r)))

(define validation-oracle-tests
  (test-suite
   "校验与汇编器的实测判定一致"

   (test-case "通用寄存器写成 xzr/wzr"
     (check-true (> (length rows) 3500))
     (check-equal? (mismatches "zr") '()))

   (test-case "C 组 no-syntax 改拒后的回归 (评审 2 V-10)"
     (check-equal? (mismatches "v10") '()))

   (test-case "SVE DUP/CPY/MOV 与加减立即数 (评审 2 V-7/V-9)"
     (check-equal? (mismatches "v7") '()))

   (test-case "扩展寄存器形式 lsl 不写量 (评审 2 V-16)"
     (check-equal? (mismatches "v16") '()))

   (test-case "名字大小写混写 (评审 2 V-24)"
     (check-equal? (mismatches "v24") '())
     ;; 符号的大小写有意义, 不查: 标号、重定位的符号、虚拟寄存器的名字
     (for ([line (in-list '("adr x0, Ish" "add x0, x0, :lo12:Lsl" "adrp x0, Lsl@PAGE"
                            "add x0, x0, Lsl@PAGEOFF" "b Lsl+4" "prfm pldl1keep, Pldl1keep"
                            "mov x.Lsl, x1" "add x.Sp, x.Eq, #1"))])
       (check-true (validates? line) line))
     (check-false (validates? "prfm Pldl1keep, Pldl1keep")))

   (test-case "CMPBR 立即数 (评审 2 V-19)"
     (check-equal? (mismatches "v19") '()))

   (test-case "ADDPT/SUBPT 的 lsl 量 (评审 2 V-21)"
     (check-equal? (mismatches "v21") '()))

   (test-case "两个汇编器都收的另一种写法 (评审 2 V-20)"
     (check-equal? (mismatches "v20") '()))

   (test-case "LDR 的字面量池 (评审 2 V-20)"
     (check-equal? (mismatches "pool") '()))

   (test-case "浮点常数位置的写法 (评审 3 V-1、V-4)"
     (check-equal? (mismatches "fp") '()))

   (test-case "符号加常量表达式 (评审 3 F-1)"
     (check-equal? (mismatches "f1") '()))

   (test-case "SYSP 的 <Cm> 按 GNU as 2.42 (评审 2 V-18)"
     (check-equal? (mismatches "v18") '()))

   ;; 评审 3 V-13: <Cm> 原先按字符串比, c07、c007 (两者都收, 都是 7) 被拒
   (test-case "SYSP 的 <Cn>、<Cm> 写前导零与大写 (评审 3 V-13)"
     (check-equal? (mismatches "cm0") '()))

   ;; 评审 3 V-11: 整数换写把 [Xn, #0x0] 一类写成 [Xn, #0], 匹配上 LDXR 一类 [<Xn|SP>{,#0}] 的字面量
   ;; (GNU as 只收 #0 与 0)
   (test-case "内存操作数里 0 的各种写法 (评审 3 V-11)"
     (check-equal? (mismatches "mz0") '()))

   ;; 评审 3 V-15: Xt 的下限原先取 -2^63 (clang 收到 -(2^64-1), 按 64 位回绕), 带引号的符号拒
   (test-case "字面量池的范围边界与带引号的符号 (评审 3 V-15)"
     (check-equal? (mismatches "pl3") '()))

   (test-case "常量表达式与写法细节 (评审 2 V-23)"
     (check-equal? (mismatches "v23") '()))

   (test-case "整数字面量的八进制与二进制 (评审 2 V-23 时发现)"
     (check-equal? (mismatches "n2") '()))

   (test-case "标号取条件、移位、扩展名 (评审 2 V-24 时发现)"
     (check-equal? (mismatches "n1") '()))

   (test-case "立即数后的移位量与 clang 拒的写法 (评审 3 V-7)"
     (check-equal? (mismatches "sh3") '()))

   (test-case "64 位补码写的负数与 lsl #0 (评审 3 V-8/V-9)"
     (check-equal? (mismatches "i64") '()))

   (test-case "浮点立即数的写法、舍入与负零 (评审 3 V-14)"
     (check-equal? (mismatches "fp2") '()))

   (test-case "无 # 与下标里的常量表达式 (评审 3 V-16)"
     (check-equal? (mismatches "ex3") '()))

   (test-case "SVE TBL 单表与 PN 写作 P 的位置 (评审 3 V-10)"
     (check-equal? (mismatches "tb3") '()))

   (test-case "退役的系统寄存器名 (评审 3 V-12)"
     (check-equal? (mismatches "rs3") '()))

   ;; 评审 2 V-4 (用户定 A): S 表达式输入写成 GNU 文本再按 MRS 校验; 原先走旧校验器, 下面
   ;; 前四条全收 (两个汇编器都拒)
   (test-case "S 表达式输入按 MRS 校验"
     (define (sexp-validates? form)
       (zero? (parse-results-error-count
               (parse-string (format "(: function f)\n~a\n(ret)\n(: end-function)\n" form)
                             #:syntax 'sexp #:validate? #t))))
     (for ([form (in-list '("(fmov d0 0.1)" "(ldp x0 x0 (x1))" "(stxr w0 x0 (x1))" "(ptrue p0.s 32)"))])
       (check-false (sexp-validates? form) form))
     (for ([form (in-list '("(add x0 x1 x2)" "(fmov d0 0.5)" "(ldp x0 x1 (x2))" "(ptrue p0.s)"
                            "(ld1d (z0*2.d) pn8/z (x0))" "(mov z0*4@2.d z1.d)"))])
       (check-true (sexp-validates? form) form)))))

(module+ test
  (run-tests validation-oracle-tests))
