#lang racket/base

;; ============================================================
;; semantic/util/origin-loc.rkt - 展开生成的指令从哪里来 (纯)
;; ============================================================
;;
;; .call 降成的搬移与 bl、.inline 展开进来的指令在源码位置之外记着来历, 供展开之后的分析
;; 认出它们 (用它的流动分析已去掉, 见 docs/abi-contract.md 第 9 节)。源码位置不能当身份: .for 的每一遍、同一个函数的
;; 每次内联都是同一个位置, 内联体的第一条指令换成 .inline 那一行的位置。
;;
;; 来历挂在位置上 (ast.rkt 的 srcloc 的子结构, 与 frame-note 同一做法), 因为各个 pass 改写指令时都
;; 保留位置。输出 (.loc) 与报错只用 srcloc 的字段, 与普通的位置相同。
;;   call-site      一次 .call 的展开, 按 eq? 区分; outs: 出参 (out:、inout:) 绑到的物理 GPR 编号
;;   inline-origin  内联进来的函数、它 import 的上下文的字段寄存器与 ((编号 . 上下文名) ...)
;;                  (嵌套内联时是最里层的)

(require (only-in "../../parser/util/ast.rkt"
                  srcloc srcloc? srcloc-source srcloc-line srcloc-column srcloc-position srcloc-span))

(provide call-site
         call-site?
         call-site-outs
         inline-origin
         inline-origin?
         inline-origin-function
         inline-origin-regs
         inline-origin-owners
         loc-call-site
         loc-inline-origin
         loc-with-call-site
         loc-with-inline-origin
         loc-with-origin-of)

(struct call-site (outs))
(struct inline-origin (function regs owners))
(struct origin-loc srcloc (site inlined) #:transparent)

(define (fields loc)
  (if (srcloc? loc)
      (values (srcloc-source loc) (srcloc-line loc) (srcloc-column loc) (srcloc-position loc) (srcloc-span loc))
      (values #f #f #f #f #f)))

(define (make loc site inlined)
  (define-values (source line column position span) (fields loc))
  (if (or site inlined)
      (origin-loc source line column position span site inlined)
      (srcloc source line column position span)))

(define (loc-call-site loc) (and (origin-loc? loc) (origin-loc-site loc)))
(define (loc-inline-origin loc) (and (origin-loc? loc) (origin-loc-inlined loc)))

(define (loc-with-call-site loc site)
  (make loc site (loc-inline-origin loc)))

;; 已有的 (更里层的) 内联来历不换
(define (loc-with-inline-origin loc origin)
  (if (loc-inline-origin loc)
      loc
      (make loc (loc-call-site loc) origin)))

;; 位置 loc, 来历取自 old
(define (loc-with-origin-of loc old)
  (if (origin-loc? old)
      (make loc (origin-loc-site old) (origin-loc-inlined old))
      loc))
