#lang racket

;; 由 semantic/component/branch-info.rkt 拆出的纯定义 (docs/design-structure.md P2b);
;; 组件 require 本文件并再导出

(require "../../parser/util/ast.rkt")

(provide (struct-out branch-info)
         (struct-out target-info)
         return)


;; ============================================================
;; 数据结构
;; ============================================================

;; 分支指令信息
(struct branch-info
  (mnemonic        ; symbol - 助记符 (不含 suffix)
   branch-type     ; 'unconditional | 'conditional
   target-type     ; 'direct | 'indirect
   is-call?        ; boolean - 是否保存返回地址
   is-return?      ; boolean - 是否为返回指令
   condition-src)  ; #f | 'suffix | 'register | 'bit
  #:transparent)

;; 分支目标信息
(struct target-info
  (kind            ; 'label | 'register
   value)          ; symbol | ast-reg
  #:transparent)

;; ============================================================
;; 返回语法支持
;; ============================================================

(define-syntax-rule (return v)
  (begin v))

;; ------------------------------------------------------------
;; 接口 (docs/system-design.md §2): semantic/component/branch-info.rkt 实现, driver/wiring.rkt 装进系统
;; ------------------------------------------------------------
(require "../../system/util/interface.rkt")
(provide (struct-out semantic-branch-info-impl)
         branch-instruction?
         call-instruction?
         conditional-branch?
         extract-branch-target
         return-instruction?
         unconditional-branch?)
(define-interface semantic-branch-info
  (branch-instruction? ins)
  (call-instruction? ins)
  (conditional-branch? ins)
  (extract-branch-target ins)
  (return-instruction? ins)
  (unconditional-branch? ins))
