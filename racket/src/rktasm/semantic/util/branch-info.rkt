#lang racket

;; 由 semantic/component/branch-info.rkt 拆出的纯定义 (docs/design-structure.md P2b);
;; 组件 require 本文件并再导出

(require "../../parser/util/ast.rkt")

(provide (struct-out branch-info)
         (struct-out target-info))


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
   condition-src)  ; #f | 'suffix | 'register | 'bit | 'compare
  #:transparent)

;; 分支目标信息
(struct target-info
  (kind            ; 'label | 'register
   value)          ; symbol | ast-reg
  #:transparent)

;; ------------------------------------------------------------
;; 接口 (docs/design-structure.md §5): semantic/component/branch-info.rkt 的实现由 driver/wiring.rkt 装上
;; ------------------------------------------------------------
(provide (struct-out semantic-branch-info-impl)
         current-semantic-branch-info-impl
         branch-instruction?
         call-instruction?
         conditional-branch?
         extract-branch-target
         return-instruction?
         unconditional-branch?
         indirect-jump?)
(struct semantic-branch-info-impl (branch-instruction?
                                   call-instruction?
                                   conditional-branch?
                                   extract-branch-target
                                   return-instruction?
                                   unconditional-branch?))
(define current-semantic-branch-info-impl (make-parameter #f))
(define (semantic-branch-info-impl-of who)
  (or (current-semantic-branch-info-impl)
      (error who "no implementation installed for ~a (require driver/wiring.rkt)"
             "semantic/component/branch-info.rkt")))
(define (branch-instruction? a0)
  ((semantic-branch-info-impl-branch-instruction?
    (semantic-branch-info-impl-of 'branch-instruction?))
   a0))
(define (call-instruction? a0)
  ((semantic-branch-info-impl-call-instruction?
    (semantic-branch-info-impl-of 'call-instruction?))
   a0))
(define (conditional-branch? a0)
  ((semantic-branch-info-impl-conditional-branch?
    (semantic-branch-info-impl-of 'conditional-branch?))
   a0))
(define (extract-branch-target a0)
  ((semantic-branch-info-impl-extract-branch-target
    (semantic-branch-info-impl-of 'extract-branch-target))
   a0))
(define (return-instruction? a0)
  ((semantic-branch-info-impl-return-instruction?
    (semantic-branch-info-impl-of 'return-instruction?))
   a0))
(define (unconditional-branch? a0)
  ((semantic-branch-info-impl-unconditional-branch?
    (semantic-branch-info-impl-of 'unconditional-branch?))
   a0))

;; 间接跳转 (不是调用、不是返回): br、braa ... 的尾调用。按分支表 (branch-patterns.rktd) 判,
;; 活跃分析与 ABI 隐式读原先各列一份助记符 (评审 2 S-7)
(define (indirect-jump? ins)
  (and (unconditional-branch? ins)
       (not (call-instruction? ins))
       (not (return-instruction? ins))
       (match (extract-branch-target ins)
         [(target-info 'register _) #t]
         [_ #f])))
