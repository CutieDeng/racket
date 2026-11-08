#lang racket/base

;; driver/wiring-x86.rkt - x86 模块的装配 (docs/design-structure.md §5): 实例化时把
;; x86/component/spec.rkt 的实现装上。x86 入口 (driver/x86-as.rkt) 与 x86 的测试 require
;; 本模块; AArch64 的组件由 driver/wiring.rkt 装 (评审 1 R4-2: 原先同一个装配让 x86
;; 入口装载全部 AArch64 组件与系统寄存器表)。

(require "../x86/component/spec.rkt"
         (only-in "../x86/util/spec.rkt" current-x86-spec-impl))

(current-x86-spec-impl x86-spec-implementation)
