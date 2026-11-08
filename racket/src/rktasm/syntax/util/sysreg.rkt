#lang racket

;; 由 syntax/component/sysreg.rkt 拆出的纯定义 (docs/design-structure.md P2b);
;; 组件 require 本文件并再导出


(provide WHO
         norm)


(define WHO 'sysreg)

(define (norm s) (if (symbol? s) (symbol->string s) s))

;; ------------------------------------------------------------
;; 接口 (docs/system-design.md §2): syntax/component/sysreg.rkt 实现, driver/wiring.rkt 装进系统
;; ------------------------------------------------------------
(require "../../system/util/interface.rkt")
(provide (struct-out syntax-sysreg-impl)
         sysreg->structural
         sysreg-name?)
(define-interface syntax-sysreg
  (sysreg->structural s)
  (sysreg-name? s))
