#lang racket/base

;; ============================================================
;; parser/util/integer-literal.rkt - GNU 写法的整数字面量 (纯)
;; ============================================================
;;
;; GNU as 与 clang 读整数字面量的规则 (2026-11-11 实测 clang 21、GNU as 2.42): 0x 开头十六进制、
;; 0b 开头二进制、其余以 0 开头的为八进制 (#010 即 8, #08 两者都拒)、其余十进制。原先一律按十进制
;; 读: mov x0, #010 输出 mov x0, #10, .quad 010 输出 .8byte 10 (两个汇编器都是 8); 0b101 不收。
;;
;; parse-gnu-integer: 文本 (可带一个 + 或 -, 大小写不论) -> 精确整数 | #f (不是整数字面量或 08 一类)
;; gnu-integer-literal-rx: 校验文本 (已转小写) 里的整数字面量 (不带符号), 按八进制、二进制、十六进制
;;   写的由 grammar/util/normalize.rkt 换成十进制

(provide parse-gnu-integer
         gnu-integer-literal-rx)

(define (parse-gnu-integer s)
  (define m (regexp-match #px"^([+-]?)(?:0[xX]([0-9a-fA-F]+)|0[bB]([01]+)|(0[0-7]*)|([1-9][0-9]*))$" s))
  (and m
       (let* ([v (cond [(list-ref m 2) (string->number (list-ref m 2) 16)]
                       [(list-ref m 3) (string->number (list-ref m 3) 2)]
                       [(list-ref m 4) (string->number (list-ref m 4) 8)]
                       [else (string->number (list-ref m 5) 10)])])
         (if (equal? (list-ref m 1) "-") (- v) v))))

;; 不跟在字母、数字、下划线、点、$、冒号之后, 后面也不接这些 (x10、.16b、1f、#0.5 不算)
(define gnu-integer-literal-rx
  #px"(?<![a-z0-9_.$:])(0x[0-9a-f]+|0b[01]+|0[0-7]+)(?![0-9a-z_.$])")
