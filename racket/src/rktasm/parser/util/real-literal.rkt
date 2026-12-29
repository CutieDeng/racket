#lang racket/base

;; ============================================================
;; parser/util/real-literal.rkt - GNU 写法的浮点字面量 (纯)
;; ============================================================
;;
;; 浮点立即数 (FMOV、SVE FADD/FMUL/FMAX 一类的 <const>、FCM<cc>/FCMP 的 #0.0) 的字面量, 按 clang 21
;; 与 GNU as 2.42 都收的写法 (2026-11-12 实测 90 行; 评审 3 V-14)。GNU as 收任何 strtod 写法; clang
;; 按 LLVM AsmLexer 读: 以 0 开头且其后不是 . 的走八进制整数, 所以 00.5、01e1、0e0 拒:
;;   [整数部分] . [小数部分] [指数]     整数部分为空、0 或不以 0 开头 (1.、.5、1.e1、0.5e+1)
;;   不以 0 开头的整数 指数              1e1、10e-1、5e-1
;; 可带一个 + 或 - (+ 是否收由位置决定, 见 grammar/util/normalize.rkt)。原先只收带 . 且有小数位的
;; (#1e1、#1.、#5e-1 两者都收, rktasm 报 "解析器尚不支持"; #00.5 clang 拒, rktasm 收)
;;
;; gnu-real-literal-value: 文本 (不带 #) -> flonum (就近舍入) | #f
;; gnu-real-literal-exact: 文本 (不带 #) -> 精确有理数 | #f (#0.5000000000000000000000001 不是 0.5)

(require racket/string)

(provide gnu-real-literal-value
         gnu-real-literal-exact)

(define real-literal-rx
  #px"^([+-]?)((?:0|[1-9][0-9]*)?\\.[0-9]*(?:[eE][+-]?[0-9]+)?|[1-9][0-9]*[eE][+-]?[0-9]+)$")

(define (gnu-real-literal-exact text)
  (define m (regexp-match real-literal-rx (string-trim text)))
  (and m
       (regexp-match? #px"^[.]?[0-9]" (caddr m))
       (string->number (string-append (cadr m) (caddr m)) 10 'number-or-false 'decimal-as-exact)))

(define (gnu-real-literal-value text)
  (define e (gnu-real-literal-exact text))
  (and e (exact->inexact e)))
