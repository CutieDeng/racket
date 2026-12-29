#lang racket

;; 由 syntax/component/sysreg.rkt 拆出的纯定义 (docs/design-structure.md P2b);
;; 组件 require 本文件并再导出


(provide WHO
         norm
         retired-sysreg-name?)


(define WHO 'sysreg)

;; 表里的名字是大写; 汇编器认任意大小写 (mrs x0, cntvctss_el0), 查表不分大小写
;; (原先小写名查不到, 不翻成结构式)
(define (norm s) (string-upcase (if (symbol? s) (symbol->string s) s)))

;; MRS 的 Registers.json 列着、LLVM 标为已退役 (retired) 的名字: clang 21/23 与 GNU as 2.42/2.47
;; 都拒 (评审 3 V-12, 19 个; 原先查表翻成结构式 S3_3_C2_C2_4 一类收下)。生成的 sysreg-table、
;; sysreg-access、assembly-grammar 里仍有它们 (生成器的输入是 Registers.json), 由消费端排除:
;; syntax/component/sysreg.rkt 载表时跳过, 校验对 MRS/MSR 报错
(define retired-sysreg-names
  '("MPAMVIDCR_EL2" "MPAMVIDSR_EL2" "MPAMVIDSR_EL3"
    "TPMAX0_EL0" "TPMAX0_EL1" "TPMAX0_EL12" "TPMAX0_EL2"
    "TPMAX1_EL0" "TPMAX1_EL1" "TPMAX1_EL12" "TPMAX1_EL2"
    "TPMIN0_EL0" "TPMIN0_EL1" "TPMIN0_EL12" "TPMIN0_EL2"
    "TPMIN1_EL0" "TPMIN1_EL1" "TPMIN1_EL12" "TPMIN1_EL2"))

(define (retired-sysreg-name? s)
  (and (member (norm s) retired-sysreg-names) #t))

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
