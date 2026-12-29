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
;; 接口 (docs/system-design.md §2): semantic/component/branch-info.rkt 实现, driver/wiring.rkt 装进系统
;; ------------------------------------------------------------
(require "../../system/util/interface.rkt")
(provide (struct-out semantic-branch-info-impl)
         branch-instruction?
         call-instruction?
         conditional-branch?
         extract-branch-target
         return-instruction?
         unconditional-branch?
         function-return?
         indirect-jump?
         tail-call-target)
(define-interface semantic-branch-info
  (branch-instruction? ins)
  (call-instruction? ins)
  (conditional-branch? ins)
  (extract-branch-target ins)
  (return-instruction? ins)
  (unconditional-branch? ins))

;; 从函数返回到调用方 (ret、retaa、retab、retaasppc ...)。分支表的 "返回" 还含异常返回 (eret 一族)
;; 与调试返回 (drps): 它们去 ELR_ELx / DLR_EL0 里的地址, 不是调用方
(define (function-return? ins)
  (and (return-instruction? ins)
       (not (memq (ast-ins-mnemonic ins) '(eret eretaa eretab drps)))))

;; 间接跳转 (不是调用、不是返回): br、braa ... 的尾调用。按分支表 (branch-patterns.rktd) 判,
;; 活跃分析与 ABI 隐式读原先各列一份助记符 (评审 2 S-7)
(define (indirect-jump? ins)
  (and (unconditional-branch? ins)
       (not (call-instruction? ins))
       (not (return-instruction? ins))
       (match (extract-branch-target ins)
         [(target-info 'register _) #t]
         [_ #f])))

;; 直接尾调用的目标名: 跳转 (不是调用、不是返回; 条件跳转也算) 到 local-label? 不认的标号 (别的
;; 函数或外部符号) 时返回目标名, 否则 #f。条件尾调用 (b.eq g、cbz x0, g、tbz、CB<cc>、bc.cond)
;; 取到时同样把控制交给被调方。评审 3 R-6/U-1: 原先 ABI 隐式读、活跃分析、写内存摘要各认一遍,
;; 都只认不带后缀的 b; 契约检查 (fixed) 不看尾调用 (R-10)
(define (tail-call-target ins local-label?)
  (and (branch-instruction? ins)
       (not (call-instruction? ins))
       (not (return-instruction? ins))
       (match (extract-branch-target ins)
         [(target-info 'label name) (and (not (local-label? name)) name)]
         [_ #f])))
