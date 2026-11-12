#lang racket/base

;; ============================================================
;; grammar/util/normalize.rkt - 源行 -> 供 MRS 语法匹配的指令文本 (纯)
;; ============================================================
;;
;; instruction-text: 一行 rktasm GNU 输入 (.for 展开后) -> 小写的 GNU 指令文本,
;; 不是指令 (空行、标号行、伪指令) 时 #f。
;;   - 去掉 // 与 ; 注释、行首标号 ("loop:" "1:")
;;   - 同义写法换成 MRS 的写法: fp/lr -> x29/x30, 条件 hs/lo -> cs/cc
;;     (b.hs 与操作数 lo)
;;   - 虚拟寄存器 x.name / w.name / z.name.B / p.mask/m / v.name.4S 换成物理
;;     编号: 同名同号 (x. 与 w. 共用), 不与本行出现的物理寄存器同号, 使绑定
;;     操作数 (同一寄存器) 的相等关系不变。谓词从 0 编起 (Pg 只有 3 位)
;;   - 元素下标 v0.s@1 -> v0.s[1]
;;   以上改写只作用于操作数 (b.eq 的 "b." 不是虚拟寄存器)
;;
;; source-instruction: 源行 -> (cons 助记符 (小写) 操作数 (原样)), 去掉注释与行首标号; 不是指令时 #f
;; last-operand-start: 操作数文本 -> 顶层逗号 (不在 [] {} 内) 分开的最后一个操作数的起点
;;
;; register-list-respellings: 指令文本 -> 寄存器列表换写法的文本 (0-2 个, 不含原文)。
;; clang 与 GNU as 对连号的列表两种写法都收 ({z0.h-z1.h} 与 {z0.h, z1.h};
;; {v0.4s-v3.4s} 与逗号写法), MRS 语法每个编码只列一种。两种: 区间全部展开成
;; 逗号 (Z/V 号按 32 绕回, P/PN 按 16); 再把连号的逗号列表全部写成区间。

(require racket/list
         racket/match
         racket/string
         (only-in "../../parser/util/ast.rkt" register-kind-file condition-aliases gnu-branch-mnemonic
                  sve-single-list-mnemonic?)
         (only-in "../../parser/util/integer-literal.rkt" parse-gnu-integer gnu-integer-literal-rx)
         (only-in "../../parser/util/const-expr.rkt" parse-gnu-constant-expression parse-symbol-addend)
         (only-in "../../parser/util/ast.rkt" sysreg-aliases fp-constant-mnemonic?)
         (only-in "literal-pool.rkt" literal-pool-operands))

(provide instruction-text
         source-instruction
         last-operand-start
         virtual-register-bases
         register-list-respellings
         register-list-case-mismatch)

;; 寄存器列表里元素后缀的大小写不一致 ({v0.S, V1.s}: clang 拒 "mismatched register size
;; suffix", GNU as 收; 评审 2 F-15)。instruction-text 转小写后看不出, 按源行查; 返回列表文本或 #f
(define (register-list-case-mismatch line)
  (for/or ([m (in-list (regexp-match* #px"\\{[^{}]*\\}" (strip-comment line)))])
    (define cases
      (for/list ([s (in-list (regexp-match* #px"\\.[0-9]*([bhsdqBHSDQ])(?![A-Za-z0-9_])" m #:match-select cadr))])
        (char-upper-case? (string-ref s 0))))
    (and (memq #t cases) (memq #f cases) m)))

;; 虚拟寄存器替代编号的起点: 先 0; 不匹配时再试对齐的起点 (CASP 等成对的须偶数起,
;; SME2 多向量列表须 2/4 对齐, 与物理寄存器并用时从 0 数可能错开; 评审 1 R1-11)
(define virtual-register-bases '(0 4 8 16))

(define (source-instruction line)
  (define body (strip-labels (string-trim (strip-comment line))))
  (cond
    [(string=? body "") #f]
    [(regexp-match? #rx"^\\." body) #f]
    [else
     (match-define (list _ mnemonic operands) (regexp-match #px"^([^\\s]*)(.*)$" body))
     (cons (string-downcase mnemonic) operands)]))

;; 顶层逗号分开的操作数的 (起点 . 终点)
(define (operand-spans s)
  (define-values (spans start _)
    (for/fold ([spans '()] [start 0] [depth 0])
              ([ch (in-string s)] [i (in-naturals)])
      (case ch
        [(#\[ #\{) (values spans start (add1 depth))]
        [(#\] #\}) (values spans start (max 0 (sub1 depth)))]
        [(#\,) (if (zero? depth) (values (cons (cons start i) spans) (add1 i) depth) (values spans start depth))]
        [else (values spans start depth)])))
  (reverse (cons (cons start (string-length s)) spans)))

;; 内存操作数 [Xn, #z] 里 z 是 0 的另一种写法 (#0x0、#00、#0b0、#(0)、#+0、#-0、#(1-1)) 的操作数号。
;; MRS 的 [<Xn|SP>{,#0}] (LDXR、LDAR、STLR、LDAPR、LDAXP、STLXRH 一类) 的 #0 是字面量: GNU as 2.42
;; 只收写成 #0 或 0 的, clang 21 另收 #0x0、#00、#0b0, 带符号与表达式两者都拒。整数换写把它们都写成
;; #0 而匹配上 (评审 3 V-11: 15 个助记符 × 11 种写法实测, 误收 56 行)。换写完把这些操作数的 #0 写回
;; #0x0 (restore-memory-zeros): 整数位置 (LDR 的 #<pimm>) 仍按 0 匹配, 字面量 #0 匹配不上
(define (memory-zero-operands operands)
  (for/list ([span (in-list (operand-spans operands))]
             [i (in-naturals)]
             #:when (let ([m (regexp-match #px"^\\s*\\[\\s*[a-z0-9_.]+\\s*,\\s*(#?\\s*([^\\],]*?))\\s*\\]\\s*$"
                                           (substring operands (car span) (cdr span)))])
                      (and m
                           (not (regexp-match? #px"^#?0$" (cadr m)))
                           (eqv? (with-handlers ([exn:fail? (lambda (e) #f)])
                                   (parse-gnu-constant-expression (string-trim (caddr m))))
                                 0))))
    i))

(define (restore-memory-zeros marks s)
  (if (null? marks)
      s
      (let ([spans (operand-spans s)])
        (apply string-append
               (for/list ([span (in-list spans)] [i (in-naturals)])
                 (define piece (substring s (car span) (cdr span)))
                 (string-append
                  (if (zero? i) "" ",")
                  (if (memv i marks) (regexp-replace #px"#?0(\\s*\\]\\s*)$" piece "#0x0\\1") piece)))))))

(define (last-operand-start s)
  (for/fold ([depth 0] [start 0] #:result start)
            ([ch (in-string s)] [i (in-naturals)])
    (case ch
      [(#\[ #\{) (values (add1 depth) start)]
      [(#\] #\}) (values (max 0 (sub1 depth)) start)]
      [(#\,) (values depth (if (zero? depth) (add1 i) start))]
      [else (values depth start)])))

(define (instruction-text line #:base [base 0])
  (match (source-instruction line)
    [#f #f]
    [(cons mnemonic operands0)
     ;; 虚拟寄存器的名字区分大小写 (w.km 与 x.Km 是两个; 解析器同), 先编号再转小写
     (define operands (string-downcase (rename-virtual-registers operands0 base)))
     (define zero-marks (memory-zero-operands operands))
     (define-values (mnemonic* operands*)
       (rewrite-assembler-aliases
        mnemonic
        (restore-memory-zeros
         zero-marks
         (rewrite-spelling (rewrite-relocations (rewrite-lanes (rewrite-synonyms (rewrite-expressions (rewrite-integers (rewrite-fp-immediates mnemonic (rewrite-symbol-addends operands)))))))))))
     (string-append (rewrite-condition-suffix mnemonic*)
                    (rewrite-fcm-zero mnemonic* operands*))]))

;; 重定位写成 GNU 的一种写法 (校验只看这一种): Apple 的 sym@pageoff+8 -> :lo12:sym+8、
;; sym@page -> :pg_hi21:sym (只有 ADRP 收; 评审 2 F-5: 原先改成裸 sym, ldr/adr/b 带 @PAGE
;; 校验通过而 ELF 输出丢了重定位)、sym@gotpage -> :got:sym、sym@gotpageoff -> :got_lo12:sym
;; (原先 Apple 写法不改, 评审 1 C 组之后 MRS 匹配不上被拒)。修饰的别名 :lo12_nc: 一类两个
;; 汇编器都不认识, 不改写 (评审 2 V-14)
(define (rewrite-relocations s)
  (regexp-replace* #px"(\"[^\"]+\"|[a-z_.$][a-z0-9_.$]*)@(gotpageoff|gotpage|pageoff|page)\\b" s
                   (lambda (all sym kind)
                     (case kind
                       [("page") (string-append ":pg_hi21:" sym)]
                       [("pageoff") (string-append ":lo12:" sym)]
                       [("gotpage") (string-append ":got:" sym)]
                       [("gotpageoff") (string-append ":got_lo12:" sym)]))))

;; 符号加常量表达式换成一个十进制加数 (sym - 8 + 16 -> sym+8、=ext+-4 -> =ext-4、
;; :lo12:ext - 8 + 16 -> :lo12:ext+8; 解析器同, parser/util/const-expr.rkt parse-symbol-addend;
;; 评审 3 F-1: 原先只认一个加数)。名字在操作数开头、[ 或 = 之后, 可带重定位修饰
(define (rewrite-symbol-addends s)
  (regexp-replace* #px"((?:^|[,\\[=])\\s*(?:#?:[a-z0-9_]+:)?)([a-z_.$][a-z0-9_.$]*)(\\s*[-+][^,\\]]*)" s
                   (lambda (all pre name rest)
                     (define v (parse-symbol-addend rest))
                     (cond [(not v) all]
                           [(zero? v) (string-append pre name)]
                           [(negative? v) (format "~a~a~a" pre name v)]
                           [else (format "~a~a+~a" pre name v)]))))

;; 浮点常数位置 (FMOV/FDUP/FCPY 的 #<imm>, SVE FADD/FSUB/FSUBR/FMUL/FMAX/FMIN/FMAXNM/FMINNM 的
;; #<const>, FCM<cc>/FCMP/FCMPE 与 0 比较的 #0) 的数按十进制读: 0 开头的整数去掉前导 0 (#010 -> #10); 0x、0b 与常量表达式换成匹配
;; 不上的 #? (两个汇编器都拒, 或只有 clang 收而值不同); 写了 + 的 (clang 拒) 与 -0 (都拒) 同样。
;; 解析器同 (gnu-parser.rkt
;; parse-fp-constant-integer; 评审 3 V-1、V-4: 原先先按整数换写, #010 当 8、#0x1 当 1 收下)
(define sve-fp-constant-mnemonics '("fadd" "fsub" "fsubr" "fmul" "fmax" "fmin" "fmaxnm" "fminnm"))
(define (rewrite-fp-immediates mnemonic s)
  ;; 三类写法收的不同 (2026-11-11 clang 21 与 GNU as 2.42 逐类实测 180 行): 写了 + 的只有 FCM
  ;; 收 (FMOV、SVE <const> clang 拒); 十六进制的 0 FMOV 与 FCM 收, SVE <const> clang 拒
  (define kind
    (cond
      [(fp-constant-mnemonic? (string->symbol mnemonic)) 'fmov]
      ;; 与 0.0 比较的 #0 (fcmeq v0.4s, v1.4s, #0、fcmp d0, #0.0)
      [(regexp-match? #px"^fcm(eq|ge|gt|le|lt|ne|uo)$|^fcmpe?$" mnemonic) 'fcm]
      [(and (member mnemonic sve-fp-constant-mnemonics)
            (regexp-match? #px"(?<![a-z0-9_.])z[0-9]" s))
       'sve]
      [else #f]))
  (if kind
      (regexp-replace* #px"#\\s*([^,\\]}]+)" s
                       (lambda (all e)
                         (define t (string-trim e))
                         (cond
                           [(regexp-match #px"^([+-]?)0*([0-9]+)$" t)
                            => (lambda (m)
                                 (define sign (cadr m))
                                 (define digits (caddr m))
                                 (cond
                                   [(and (equal? sign "+") (not (eq? kind 'fcm))) "#?"]
                                   ;; -0 两个汇编器都拒
                                   [(and (equal? sign "-") (regexp-match? #px"^0+$" digits)) "#?"]
                                   [else (string-append "#" (if (equal? sign "+") "" sign) digits)]))]
                           [(regexp-match? #px"^[+-]?[0-9]*\\.[0-9]+(?:e[+-]?[0-9]+)?$" t) all]
                           [(and (regexp-match? #px"^0x0+$" t) (memq kind '(fmov fcm))) "#0"]
                           [else "#?"])))
      s))

;; 八进制、二进制、十六进制的整数字面量换成十进制 (#010 -> #8、#0b101 -> #5、#0x10 -> #16; 解析器
;; 同, parser/util/integer-literal.rkt)。08 一类留着, 匹配时不算整数
(define (rewrite-integers s)
  (regexp-replace* gnu-integer-literal-rx s
                   (lambda (all lit) (number->string (parse-gnu-integer lit)))))

;; # 后的常量表达式求值成十进制 (#~2 -> #-3、#(31-2) -> #29、#0x10 + 2 -> #18; 解析器同,
;; parser/util/const-expr.rkt; 评审 2 V-23)。到逗号、] 或 } 为止; 求不出的 (符号、浮点、重定位) 不动
(define (rewrite-expressions s)
  (regexp-replace* #px"#([^,\\]}]+)" s
                   (lambda (all e)
                     (define t (string-trim e))
                     (define v (and (regexp-match? #px"[-+~*/%|&^<>()']" t)
                                    (parse-gnu-constant-expression t)))
                     (if v (format "#~a" v) all))))

;; 两个汇编器都收、MRS 写法没有的拼写 (评审 1 手写批次):
;;   # -4、#- 4 -> #-4; #+4 -> #4; lsl#12 -> lsl #12; [ x1 ] -> [x1] ({ v0.16b } 同);
;;   内存操作数的 ", lsl #0]" -> "]"
;; 评审 2 V-10 (C 组 no-syntax 改拒后的回归, 原先回退旧实现收下):
;;   #0x0 -> #0 (MRS 的 #0、#0.0 是字面量, 十六进制写法匹配不上: cmeq d0, d1, #0x0、
;;   lsl #0x0]); 小数去掉尾随的 0 (#0.500000 -> #0.5, #1.000 -> #1.0; SVE FADD 一类的
;;   <const> 是字面量 0.5/1.0), 整数部分省略的补 0 (#.5 -> #0.5)
(define (rewrite-spelling s)
  (let* ([s (regexp-replace* #px"#\\s+" s "#")]
         [s (regexp-replace* #px"#([+-])\\s+" s "#\\1")]
         ;; #+4 -> #4 只对整数 (评审 2 V-12: 原先套到浮点, fmov d0, #+1.0 clang 拒)
         [s (regexp-replace* #px"#\\+(?=(?:0x[0-9a-f]+|[0-9]+)(?![0-9a-z_.]))" s "#")]
         [s (regexp-replace* #px"#0x0+(?![0-9a-z_])" s "#0")]
         ;; 扩展写明 #0 (uxtw #0] 即 uxtw]; SVE ADR/gather 的 MRS 写法省略 0)
         [s (regexp-replace* #px",\\s*([us]xt[wx])\\s+#0\\]" s ", \\1]")]
         [s (regexp-replace* #px"#(-?)([0-9]*)\\.([0-9]+)(?![0-9a-z_])" s
                             (lambda (all sign int frac)
                               (define f (regexp-replace #px"0+$" frac ""))
                               (string-append "#" sign (if (string=? int "") "0" int) "."
                                              (if (string=? f "") "0" f))))]
         [s (regexp-replace* #px"\\b(lsl|lsr|asr|ror|msl|mul|[su]xt[bhwx])#" s "\\1 #")]
         [s (regexp-replace* #px"([\\[{])\\s+" s "\\1")]
         [s (regexp-replace* #px"\\s+([\\]}])" s "\\1")]
         [s (regexp-replace* #px",\\s*lsl\\s+#0\\]" s "]")]
         ;; 评审 2 V-23: [x1, #8] ! -> [x1, #8]!; v0.s [1] -> v0.s[1] ({v0.s, v1.s} [1] 同)
         [s (regexp-replace* #px"\\]\\s+!" s "]!")]
         [s (regexp-replace* #px"(\\.[bhsdq]|\\})\\s+\\[" s "\\1[")])
    s))

;; 两个汇编器都收、MRS 没有的按助记符的写法, 换成同义的 MRS 写法 (只用于校验; 输出照原样,
;; syntax/data/custom-aliases.rktd 第 1 类)。返回 (values 助记符 操作数):
;;   PSEL 的 <Pd>、<Pn> 都写成 pn8 一类 (同一编码): 换成 p8。只换一个 (psel pn8, p9, ...)
;;     GNU as 拒, 不换
;;   UXTB/UXTH 的目的写成 x (uxtb x0, w1; 结果与 uxtb w0, w1 相同, 高 32 位为 0): 换成 w
;;   UXTW Xd, Wn -> UBFM Xd, Xn, #0, #31; BIC Rd, Rn, #imm -> AND Rd, Rn, #~imm (按 32/64 位
;;     取反, 能否编码由 AND 的位掩码检查判定) (评审 2 V-10: C 组 no-syntax 改拒后被拒)
(define gpr-num "([0-9]+|zr)")
(define (rewrite-assembler-aliases mnemonic s)
  (define (same s*) (values mnemonic s*))
  (cond
    [(and (equal? mnemonic "psel") (regexp-match #px"^(\\s*)pn([0-9]+)(\\s*,\\s*)pn([0-9]+)(.*)$" s))
     => (lambda (m) (same (string-append (list-ref m 1) "p" (list-ref m 2) (list-ref m 3) "p" (list-ref m 4) (list-ref m 5))))]
    [(and (member mnemonic '("uxtb" "uxth")) (regexp-match #px"^(\\s*)x([0-9]+|zr)(\\s*,\\s*w.*)$" s))
     => (lambda (m) (same (string-append (list-ref m 1) "w" (list-ref m 2) (list-ref m 3))))]
    [(and (equal? mnemonic "uxtw")
          (regexp-match (pregexp (string-append "^\\s*x" gpr-num "\\s*,\\s*w" gpr-num "\\s*$")) s))
     => (lambda (m) (values "ubfm" (format " x~a, x~a, #0, #31" (list-ref m 1) (list-ref m 2))))]
    [(and (equal? mnemonic "bic")
          (regexp-match (pregexp (string-append "^\\s*([xw])" gpr-num "\\s*,\\s*([xw])" gpr-num
                                                "\\s*,\\s*#(-?)(0x[0-9a-f]+|[0-9]+)\\s*$"))
                        s))
     => (lambda (m)
          (match-define (list _ rd d rn n sign digits) m)
          (define bits (if (equal? rd "x") 64 32))
          (define v0 (if (string-prefix? digits "0x") (string->number (substring digits 2) 16) (string->number digits)))
          (define v (if (equal? sign "-") (- v0) v0))
          (if (and (equal? rd rn) (< (abs v) (expt 2 bits)))
              (values "and" (format " ~a~a, ~a~a, #~a" rd d rn n
                                    (bitwise-and (bitwise-not v) (sub1 (expt 2 bits)))))
              (same s)))]
    ;; SVE INCP/DECP/SQ*/UQ* 的 Z 形式, 谓词不写元素 (decp z31.d, p7): 补成 Z 的元素
    [(and (regexp-match? #px"^(sq|uq)?(inc|dec)p$" mnemonic)
          (regexp-match #px"^(\\s*z[0-9]+\\.([bhsd])\\s*,\\s*p[0-9]+)\\s*$" s))
     => (lambda (m) (same (string-append (cadr m) "." (caddr m))))]
    ;; LDR 的字面量池 =<值> (literal-pool.rkt): 合法的换成占位标号, 按 LDR 字面量匹配; 不合法的不动
    ;; (匹配不上, 报错见 validator)
    [(match (literal-pool-operands mnemonic s) [(cons 'ok t) t] [_ #f])
     => (lambda (t) (same t))]
    ;; 系统寄存器的旧名 (mrs x0, trcextinselr; 解析器同, ast.rkt sysreg-aliases) -> 新名
    [(and (member mnemonic '("mrs" "msr"))
          (for/or ([a (in-list sysreg-aliases)])
            (and (regexp-match? (pregexp (format "(?<![a-z0-9_])~a(?![a-z0-9_])" (car a))) s) a)))
     => (lambda (a) (same (regexp-replace (pregexp (format "(?<![a-z0-9_])~a(?![a-z0-9_])" (car a))) s
                                          (symbol->string (cdr a)))))]
    ;; SVE 连续/聚合存取的单个 Z 寄存器不写花括号 (ld1b z0.b, p0/z, [x0]; 解析器同, ast.rkt): 补上
    [(and (sve-single-list-mnemonic? mnemonic)
          (regexp-match #px"^(\\s*)(z[0-9]+\\.[bhsdq])(\\s*,\\s*p[0-9]+(?:/[zm])?\\s*,.*)$" s))
     => (lambda (m) (same (string-append (list-ref m 1) "{" (list-ref m 2) "}" (list-ref m 3))))]
    ;; SVE FMOV 的 #0 是 DUP/CPY 的 #0.0 别名 (fmov z0.s, #0、fmov z0.h, p0/m, #0; 解析器同)
    [(and (equal? mnemonic "fmov")
          (regexp-match #px"^(\\s*z[0-9]+\\.[bhsd]\\s*,(?:\\s*p[0-9]+/m\\s*,)?\\s*#)0\\s*$" s))
     => (lambda (m) (same (string-append (cadr m) "0.0")))]
    ;; SVE 浮点立即数 (<const> 为 0.0/0.5/1.0/2.0 的字面量) 写成整数 (fsub ..., #1)
    [(and (member mnemonic '("fadd" "fsub" "fsubr" "fmul" "fmax" "fmin" "fmaxnm" "fminnm"))
          (regexp-match #px"^(\\s*z.*,\\s*#-?[0-9]+)\\s*$" s))
     => (lambda (m) (same (string-append (cadr m) ".0")))]
    ;; DUP/CPY/MOV Z 的通用寄存器源写成 <R><n|SP>: sp 即 R=X 的 31 号, MRS 写法拼出来是 xsp
    [(and (member mnemonic '("dup" "cpy" "mov"))
          (regexp-match #px"^(\\s*z.*,\\s*)sp\\s*$" s))
     => (lambda (m) (same (string-append (cadr m) "xsp")))]
    [else (same s)]))

;; AdvSIMD/标量的 FCM<cc> ..., #0 (clang 与 GNU as 都收) -> #0.0; SVE 的与 FCMP/FCMPE 不收 #0
(define (rewrite-fcm-zero mnemonic s)
  (if (and (regexp-match? #px"^fcm(eq|ge|gt|le|lt)$" mnemonic)
           (not (regexp-match? #px"(?<![a-z0-9_.])[zp][0-9]" s)))
      (regexp-replace #px",\\s*#0$" s ", #0.0")
      s))

;; beq -> b.eq、b.none -> b.eq (解析器同, parser/util/ast.rkt gnu-branch-mnemonic); hs/lo -> cs/cc
(define (rewrite-condition-suffix m)
  (regexp-replace #px"\\.(hs|lo)$" (gnu-branch-mnemonic m)
                  (lambda (all c) (if (equal? c "hs") ".cs" ".cc"))))

;; fp/lr -> x29/x30; 条件 hs/lo -> cs/cc, SVE 别名 none/any ... -> 同编码的条件码 (condition-aliases;
;; 写在标号位置上的换了也还是标号)
(define synonym-rx
  (pregexp (string-append "(?<![a-z0-9_.$])(fp|lr|hs|lo|"
                          (string-join (map (lambda (a) (symbol->string (car a))) condition-aliases) "|")
                          ")(?![a-z0-9_.$])")))

(define (rewrite-synonyms s)
  (regexp-replace* synonym-rx s
                   (lambda (all w)
                     (case w
                       [("fp") "x29"] [("lr") "x30"] [("hs") "cs"] [("lo") "cc"]
                       [else (symbol->string (cdr (assq (string->symbol w) condition-aliases)))]))))

(define (strip-comment s)
  (let loop ([i 0] [in-string? #f])
    (cond
      [(>= i (string-length s)) s]
      [in-string?
       (loop (add1 i) (not (char=? (string-ref s i) #\")))]
      [(char=? (string-ref s i) #\") (loop (add1 i) #t)]
      [(and (char=? (string-ref s i) #\/) (< (add1 i) (string-length s))
            (char=? (string-ref s (add1 i)) #\/))
       (substring s 0 i)]
      [(char=? (string-ref s i) #\;) (substring s 0 i)]
      [else (loop (add1 i) #f)])))

(define label-prefix #px"^(?:[A-Za-z_.$][A-Za-z0-9_.$]*|[0-9]+):\\s*")

(define (strip-labels s)
  (match (regexp-match label-prefix s)
    [(list m) (strip-labels (string-trim (substring s (string-length m))))]
    [_ s]))

;; 虚拟寄存器: 种类字母 + "." + 名字 (名字后可跟 .元素 或 /m)
;; 在转小写之前用: 虚拟寄存器的种类小写、名字同解析器 ([A-Za-z0-9_]+); 物理寄存器不分大小写
(define virtual-rx #px"(?<![A-Za-z0-9_.])([xwbhsdqvzp])\\.([A-Za-z0-9_]+)")
(define physical-rx #px"(?<![A-Za-z0-9_.])((?i:pn|[xwbhsdqvzp]))([0-9]+)(?![A-Za-z0-9_])")

(define (register-class k) (register-kind-file (string->symbol (string-downcase k))))

(define (rename-virtual-registers s [base 0])
  (define used
    (for/fold ([h (hash)]) ([m (in-list (regexp-match* physical-rx s #:match-select cdr))])
      (hash-update h (register-class (car m)) (lambda (l) (cons (string->number (cadr m)) l)) '())))
  (define-values (out _assigned _used)
    (for/fold ([out s] [assigned (hash)] [used used])
              ([m (in-list (remove-duplicates (regexp-match* virtual-rx s #:match-select cdr)))])
      (match-define (list kind name) m)
      (define cls (register-class kind))
      (define key (cons cls name))
      (define n (or (hash-ref assigned key #f)
                    (for/first ([i (in-naturals base)] #:unless (memv i (hash-ref used cls '()))) i)))
      (values (regexp-replace* (pregexp (string-append "(?<![A-Za-z0-9_.])" kind "\\." name "(?![A-Za-z0-9_])"))
                               out (string-append kind (number->string n)))
              (hash-set assigned key n)
              (hash-update used cls (lambda (l) (cons n l)) '()))))
  out)

(define (rewrite-lanes s)
  (regexp-replace* #px"@([0-9]+)" s "[\\1]"))

(define list-register-rx "(?:pn|[zvp])[0-9]+(?:\\.[0-9a-z]+)?")

(define (list-file-size kind) (if (member kind '("p" "pn")) 16 32))

(define (register-list-respellings text)
  (define commas (expand-register-ranges text))
  (define ranges (contract-register-lists commas))
  (remove-duplicates (filter (lambda (t) (not (equal? t text))) (list commas ranges))))

;; 区间两端种类与元素后缀须相同、至少两个寄存器 (评审 1 R1-4: {v0.4s-v1.2d}、
;; {v0.4s-z1.4s}、{v0.4s-v0.4s} 原先照展开); 不符时不展开 (MRS 不会匹配)
(define (expand-register-ranges text)
  (regexp-replace* #px"\\{\\s*(pn|[zvp])([0-9]+)(\\.[0-9a-z]+)?\\s*-\\s*(pn|[zvp])([0-9]+)(\\.[0-9a-z]+)?\\s*\\}"
                   text
                   (lambda (all kind a element kind2 b element2)
                     (if (or (not (equal? kind kind2)) (not (equal? element element2))
                             (equal? a b))
                         all
                         (expand-range kind a element b)))))

(define (expand-range kind a element b)
  (define r (list-file-size kind))
  (define n (add1 (modulo (- (string->number b) (string->number a)) r)))
  (format "{~a}"
          (string-join
           (for/list ([k (in-range n)])
             (format "~a~a~a" kind (modulo (+ (string->number a) k) r) (or element "")))
           ", ")))

(define (contract-register-lists text)
  (regexp-replace* (pregexp (string-append "\\{\\s*(" list-register-rx "(?:\\s*,\\s*" list-register-rx ")+)\\s*\\}"))
                   text
                   (lambda (all inner)
                     (define regs (regexp-split #px"\\s*,\\s*" inner))
                     (define parsed
                       (for/list ([r (in-list regs)])
                         (match-define (list _ kind n element) (regexp-match #px"^(pn|[zvp])([0-9]+)(.*)$" r))
                         (list kind (string->number n) element)))
                     (if (for/and ([x (in-list parsed)] [y (in-list (cdr parsed))])
                           (and (equal? (car x) (car y)) (equal? (caddr x) (caddr y))
                                (= (cadr y) (modulo (add1 (cadr x)) (list-file-size (car x))))))
                         (format "{~a-~a}" (car regs) (last regs))
                         all))))
