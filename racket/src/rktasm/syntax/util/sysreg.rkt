#lang racket

;; 由 syntax/component/sysreg.rkt 拆出的纯定义 (docs/design-structure.md P2b);
;; 组件 require 本文件并再导出


(provide WHO
         norm)


(define WHO 'sysreg)

(define (norm s) (if (symbol? s) (symbol->string s) s))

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
      (error who "no implementation installed for syntax/component/sysreg.rkt (require driver/wiring.rkt)")))
(define (sysreg->structural a0) ((syntax-sysreg-impl-sysreg->structural (syntax-sysreg-impl-of 'sysreg->structural)) a0))
(define (sysreg-name? a0) ((syntax-sysreg-impl-sysreg-name? (syntax-sysreg-impl-of 'sysreg-name?)) a0))
