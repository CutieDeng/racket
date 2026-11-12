#lang racket
(require "../driver/wiring.rkt")   ; 装配组件的接口 (docs/design-structure.md §5)

;; ============================================================
;; 分支指令分类 (semantic/component/branch-info.rkt)
;; ============================================================
;; 原为该模块里只打印的 module+ test (组件不能 require 装配, 跑不起来; 评审 1 R4-1)

(require rackunit
         rackunit/text-ui
         "../parser/util/ast.rkt"
         "../parser/util/parser.rkt"
         "../semantic/util/branch-info.rkt")   ; 接口的转发函数 (经 wiring 装的系统)

;; 直接/间接按取出的目标: 标号为直接, 寄存器为间接 (返回取 x30, 算间接)。组件里按分支表
;; target-type 的两个判定没有别的使用者, 合并 v9.3-dev 的 system 层时去掉
(define (direct-branch? i)
  (match (extract-branch-target i) [(target-info 'label _) #t] [_ #f]))
(define (indirect-branch? i)
  (match (extract-branch-target i) [(target-info 'register _) #t] [_ #f]))

(define (classify sexp)
  (define i (parse-instruction sexp))
  (list (and (branch-instruction? i) #t)
        (unconditional-branch? i) (conditional-branch? i)
        (direct-branch? i) (indirect-branch? i)
        (call-instruction? i) (return-instruction? i)))

;; 目标: 标号名、寄存器号或 #f
(define (target sexp)
  (define t (extract-branch-target (parse-instruction sexp)))
  (match t
    [#f #f]
    [(target-info 'label name) name]
    [(target-info 'register r) (list (ast-reg-kind r) (ast-reg-id r))]))

(define branch-info-tests
  (test-suite
   "分支指令分类"

   ;;                                  分支 无条件 条件 直接 间接 调用 返回
   (test-case "b / bl"
     (check-equal? (classify '(b loop))     '(#t #t #f #t #f #f #f))
     (check-equal? (target '(b loop)) 'loop)
     (check-equal? (classify '(bl printf))  '(#t #t #f #t #f #t #f))
     (check-equal? (target '(bl printf)) 'printf))

   (test-case "条件分支"
     (check-equal? (classify '(b.eq done))      '(#t #f #t #t #f #f #f))
     (check-equal? (target '(b.eq done)) 'done)
     (check-equal? (classify '(cbz x0 exit))    '(#t #f #t #t #f #f #f))
     (check-equal? (target '(cbz x0 exit)) 'exit)
     (check-equal? (classify '(tbz x0 5 error)) '(#t #f #t #t #f #f #f))
     (check-equal? (target '(tbz x0 5 error)) 'error))

   (test-case "间接分支、调用与返回"
     (check-equal? (classify '(br x16))  '(#t #t #f #f #t #f #f))
     (check-equal? (target '(br x16)) '(x 16))
     (check-equal? (classify '(blr x16)) '(#t #t #f #f #t #t #f))
     (check-equal? (classify '(ret))     '(#t #t #f #f #t #f #t))
     (check-equal? (target '(ret)) '(x 30))
     (check-equal? (target '(ret x30)) '(x 30)))

   ;; 评审 2 S-7 之后查到: 分支表原先没有 BC.cond (FEAT_HBC)、CB<cc> (FEAT_CMPBR)、
   ;; PAuth_LR 的返回与 ERET, 都判成非分支
   (test-case "bc.cond、CB<cc>、PAuth_LR 返回与 eret"
     (check-equal? (classify '(bc.eq done))          '(#t #f #t #t #f #f #f))
     (check-equal? (target '(bc.eq done)) 'done)
     (check-equal? (classify '(cbgt x0 1 done))      '(#t #f #t #t #f #f #f))
     (check-equal? (target '(cbgt x0 1 done)) 'done)
     (check-equal? (target '(cbbeq w0 w1 done)) 'done)
     (check-equal? (target '(cbhls w0 w1 done)) 'done)
     (check-equal? (classify '(retaasppc sign))      '(#t #t #f #f #t #f #t))
     ;; 操作数是修饰用的标签或寄存器, 返回地址是 x30
     (check-equal? (target '(retaasppc sign)) '(x 30))
     (check-equal? (target '(retabsppcr x16)) '(x 30))
     (check-equal? (classify '(eret))                '(#t #t #f #f #t #f #t))
     (check-equal? (classify '(eretab))              '(#t #t #f #f #t #f #t))
     ;; 评审 3 U-9: drps (调试状态返回) 原先不在表里
     (check-equal? (classify '(drps))                '(#t #t #f #f #t #f #t))
     (check-equal? (target '(ret x5)) '(x 5)))

   (test-case "非分支指令: 判定为假, 没有目标"
     (check-equal? (classify '(add x0 x1 x2)) '(#f #f #f #f #f #f #f))
     (check-equal? (classify '(mov x0 1))     '(#f #f #f #f #f #f #f))
     ;; 原先报 contract violation (早退的 return 宏不返回)
     (check-false (target '(add x0 x1 x2)))
     (check-false (target '(mov x0 1))))))

(module+ test
  (void (run-tests branch-info-tests)))
