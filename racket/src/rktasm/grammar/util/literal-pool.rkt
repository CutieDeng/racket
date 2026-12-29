#lang racket/base

;; ============================================================
;; grammar/util/literal-pool.rkt - LDR 的字面量池写法 ldr x0, =<值> (纯)
;; ============================================================
;;
;; clang 21 与 GNU as 2.42 都收 ldr Xt|Wt, =<值>: 汇编器把值放进字面量池 (段末), 写成 PC 相对的
;; LDR 字面量 (评审 2 V-20; 2026-11-11 实测, Mach-O 同 ELF):
;;   值   整数字面量或常量表达式 (parser/util/const-expr.rkt); Wt 为 [-2^31, 2^32-1] (超出 clang 拒
;;        "Immediate too large for register"), Xt 为 [-(2^64-1), 2^64-1] (小于 -2^63 的按 64 位回绕;
;;        ±2^64 起 clang 拒 "literal value out of range for directive"); GNU as 都收 (截断并警告)
;;        符号 (含带引号的 "a-b")、数字局部标号 (1f)、. , 可带常量表达式加数
;;   评审 3 V-15: 原先 Xt 下限取 -2^63, 带引号的符号拒 (都是两者都收的写法)
;;   不收 带重定位修饰的 (=:lo12:sym、=sym@PAGE, 两者都拒); LDRSW、LDR St/Dt/Qt 一类 (clang 拒)
;;
;; literal-pool-operands: 助记符 (小写) × 操作数文本 (小写) ->
;;   #f                      不是 =<值> 的写法
;; Xt/Wt 可为虚拟寄存器 (x.name; validator 按源行查)
;;   (cons 'ok 操作数文本)   =<值> 换成占位标号 (供 MRS 按 LDR 字面量 <label> 匹配)
;;   (cons 'error 消息)

(require racket/string
         (only-in "../../parser/util/ast.rkt" synthetic-prefix)
         racket/match
         "../../parser/util/integer-literal.rkt"
         "../../parser/util/const-expr.rkt")

(provide literal-pool-operands
         literal-pool-placeholder)

;; MRS 匹配用的标号 (print.rkt 打印 ast-pool 时同)
(define literal-pool-placeholder (string-append synthetic-prefix "pool"))

;; 符号 (名字、数字局部标号、.) 加常量表达式 (const-expr.rkt parse-symbol-addend; 评审 3 F-1:
;; 原先只收一个整数加数, =ext - 8 + 16 拒)
(define (symbol-value? value)
  (match (regexp-match #px"^([a-z_.$][a-z0-9_.$]*|[0-9]+[fb]|\\.|\"[^\"\\\\]+\")(.*)$" value)
    [(list _ _ rest) (and (parse-symbol-addend rest) #t)]
    [_ #f]))

(define (literal-pool-operands mnemonic operands)
  (define m (regexp-match #px"^(\\s*)([^,]*?)(\\s*,\\s*)=\\s*(.*?)\\s*$" operands))
  (cond
    [(not m) #f]
    [else
     (define-values (lead rt sep value) (apply values (cdr m)))
     (define width (cond [(regexp-match? #px"^x(?:[0-9]+|zr|\\.[a-z0-9_]+)$" rt) 64]
                         [(regexp-match? #px"^w(?:[0-9]+|zr|\\.[a-z0-9_]+)$" rt) 32]
                         [else #f]))
     (define n (or (parse-gnu-integer value) (parse-gnu-constant-expression value)))
     (cond
       [(not (and (equal? mnemonic "ldr") width))
        (cons 'error "=<值> 只能用于 LDR Xt/Wt (clang 拒 ldrsw、ldr s0 一类)")]
       [(regexp-match? #px"[:@]" value)
        (cons 'error (format "=~a: 字面量池的值不能带重定位修饰 (两个汇编器都拒)" value))]
       [n
        (define lo (if (= width 64) (- 1 (arithmetic-shift 1 64)) (- (arithmetic-shift 1 31))))
        (define hi (sub1 (arithmetic-shift 1 width)))
        (if (<= lo n hi)
            (cons 'ok (string-append lead rt sep literal-pool-placeholder))
            (cons 'error (format "=~a 超出 ~a 位寄存器的范围 [~a, ~a] (clang 拒)" value width lo hi)))]
       [(symbol-value? value)
        (cons 'ok (string-append lead rt sep literal-pool-placeholder))]
       [else (cons 'error (format "=~a: 不是整数、常量表达式或符号" value))])]))
