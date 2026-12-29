#lang racket/base

;; ============================================================
;; semantic/util/symbol-refs.rkt - 按符号引用的名字 (纯)
;; ============================================================
;;
;; 语句里按符号引用的名字: 指令操作数里的标号 (b/bl/adr/adrp/ldr 字面量、:lo12: 一类重定位、
;; 内存操作数的偏移)、指示参数里的标号 (.quad sym 一类数据、.call)。.inline 的目标不算:
;; 内联把函数体抄进来, 不引用符号。
;; 驱动用它判断函数要不要输出 (评审 2 F-20: 原先只看 bl, 只用于内联的函数被 adrp/adr/b
;; 引用时也被丢掉, 目标文件里成了未定义符号)。

(require racket/list
         racket/pvector
         racket/intmap
         "../../parser/util/ast.rkt"
         "control-flow.rkt"
         (only-in "branch-info.rkt" branch-instruction?))

(provide statement-symbol-refs
         function-symbol-refs
         statement-address-refs
         function-address-refs)

(define (symbols-in x)
  (cond
    [(ast-label? x) (if (symbol? (ast-label-name x)) (list (ast-label-name x)) '())]
    [(ast-pool? x) (symbols-in (ast-pool-value x))]
    [(ast-mem? x) (append (symbols-in (ast-mem-base x)) (symbols-in (ast-mem-offset x)))]
    [(ast-form? x) (append-map symbols-in (ast-form-pieces x))]
    [(pair? x) (append (symbols-in (car x)) (symbols-in (cdr x)))]
    [else '()]))

(define (statement-symbol-refs st)
  (cond
    [(ast-ins? st) (symbols-in (ast-ins-operands st))]
    [(and (ast-directive? st) (not (eq? (ast-directive-kind st) 'inline)))
     (symbols-in (ast-directive-args st))]
    [else '()]))

;; 函数里按符号引用的名字 (去重)
(define (function-symbol-refs fn)
  (remove-duplicates
   (for*/list ([kv (in-intmap-pairs (asm-function-blocks fn))]
               [st (in-pvector (basic-block-instructions (cdr kv)))]
               [name (in-list (statement-symbol-refs st))])
     name)))

;; 取地址的引用: 不是分支的指令 (adr/adrp/add/ldr 字面量 ...) 与数据指示 (.quad 一类) 里的。
;; 直接分支的目标 (b/bl/b.cond/cbz/tbz)、.call、符号属性的指示 (.globl/.type/.size) 不算。
;; 被这样引用的函数可以经算出的地址 (blr、br) 进入
(define (statement-address-refs st)
  (cond
    [(ast-ins? st) (if (branch-instruction? st) '() (symbols-in (ast-ins-operands st)))]
    [(and (ast-directive? st) (memq (ast-directive-kind st) '(byte byte2 byte4 byte8 byte16 byte32)))
     (symbols-in (ast-directive-args st))]
    [else '()]))

(define (function-address-refs fn)
  (remove-duplicates
   (for*/list ([kv (in-intmap-pairs (asm-function-blocks fn))]
               [st (in-pvector (basic-block-instructions (cdr kv)))]
               [name (in-list (statement-address-refs st))])
     name)))
