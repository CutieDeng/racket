#lang racket/base

;; driver/wiring-x86.rkt - x86 入口的装配 (docs/system-design.md §2.3): 实例化时把只含 x86-spec
;; 与 x86-decode 两个接口的系统设为 current-system 的值 (解码表与 x86-spec 的表同在 x86/data)。
;; x86 入口 (driver/x86-as.rkt、driver/x86-disasm.rkt) 与 x86 的测试 require 本模块; AArch64 的组件由 driver/wiring.rkt 装, 两者互不装载 (评审 1 R4-2: 原先同一个装配
;; 让 x86 入口装载全部 AArch64 组件与系统寄存器表, x86-as 装载的 rktasm 模块 67 个, 拆开后 10 个)。

(require racket/runtime-path
         "../x86/component/spec.rkt"
         "../x86/component/decode.rkt"
         "../system/util/system.rkt"
         "../system/util/config.rkt")

(define-runtime-path x86-data-dir "../x86/data")
(define-runtime-path x86-config-dir "../config")

(current-system (system (hasheq 'x86-spec (make-x86-spec-implementation (x86-spec-config x86-data-dir x86-config-dir))
                                'x86-decode (make-x86-decode-implementation (x86-decode-config x86-data-dir #f)))))
