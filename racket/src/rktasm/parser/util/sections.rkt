#lang racket/base

;; ============================================================
;; parser/util/sections.rkt - 代码段名 (纯)
;; ============================================================
;;
;; 代码段: .text、.text.<后缀> (.text.hot、.text.unlikely 一类)、Mach-O 写法的 __TEXT,__text。
;; 段名可带标志与类型 (.text.hot,"ax",%progbits), 基名取逗号之前; __TEXT,__text 与 .text 同为
;; 默认代码段。gnu-parser 判段的种类、control-flow 记函数所在的段、emit 按段输出函数都用这里
;; (评审 3 F-14: 原先只认 .text, .text.hot 与 __TEXT,__text 当数据段, 其中的函数报 "指令在
;; 函数定义外"; 函数总输出到 .text)。
;;
;;   text-section-name?    段名是不是代码段
;;   text-section-base     代码段的基名 (默认代码段为 ".text")
;;   default-text-section? 是不是默认代码段 (.text 或 __TEXT,__text)

(require racket/string)

(provide text-section-name?
         text-section-base
         default-text-section?)

(define (mach-o-text? s)
  (regexp-match? #px"^\\s*__text\\s*,\\s*__text\\s*(,|$)" s))

(define (text-section-name? name)
  (define s (string-downcase (format "~a" name)))
  (or (regexp-match? #rx"(^|[ \t,])\\.text($|[ \t,])" s)
      (regexp-match? #px"^\\s*\\.text\\.[^\\s,]+" s)
      (mach-o-text? s)))

(define (text-section-base name)
  (define s (string-downcase (format "~a" name)))
  (cond
    [(mach-o-text? s) ".text"]
    [(regexp-match #px"^\\s*(\\.text(?:\\.[^\\s,]+)?)" s) => cadr]
    [else ".text"]))

(define (default-text-section? name)
  (equal? (text-section-base name) ".text"))
