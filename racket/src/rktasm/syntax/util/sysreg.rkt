#lang racket

;; 由 syntax/component/sysreg.rkt 拆出的纯定义 (docs/design-structure.md P2b);
;; 组件 require 本文件并再导出


(provide WHO
         norm)


(define WHO 'sysreg)

;; 表里的名字是大写; 汇编器认任意大小写 (mrs x0, cntvctss_el0), 查表不分大小写
;; (原先小写名查不到, 不翻成结构式)
(define (norm s) (string-upcase (if (symbol? s) (symbol->string s) s)))

;; ------------------------------------------------------------
;; 接口 (docs/design-structure.md §5): syntax/component/sysreg.rkt 的实现由 driver/wiring.rkt 装上
;; ------------------------------------------------------------
(provide (struct-out syntax-sysreg-impl)
         current-syntax-sysreg-impl
         sysreg->structural
         sysreg-name?)
(struct syntax-sysreg-impl (sysreg->structural sysreg-name?))
(define current-syntax-sysreg-impl (make-parameter #f))
(define (syntax-sysreg-impl-of who)
  (or (current-syntax-sysreg-impl)
      (error who "no implementation installed for ~a (require driver/wiring.rkt)"
             "syntax/component/sysreg.rkt")))
(define (sysreg->structural a0)
  ((syntax-sysreg-impl-sysreg->structural
    (syntax-sysreg-impl-of 'sysreg->structural))
   a0))
(define (sysreg-name? a0)
  ((syntax-sysreg-impl-sysreg-name?
    (syntax-sysreg-impl-of 'sysreg-name?))
   a0))
