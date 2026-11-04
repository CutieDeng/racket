#lang racket

;; 由 syntax/component/sysreg.rkt 拆出的纯定义 (docs/design-structure.md P2b);
;; 组件 require 本文件并再导出


(provide WHO
         norm)


(define WHO 'sysreg)

(define (norm s) (if (symbol? s) (symbol->string s) s))
