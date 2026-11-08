#lang racket
(require "../driver/wiring.rkt")   ; 装配组件的接口 (docs/design-structure.md §5)

;; 校验路径 (syntax/component/validator.rkt validate-instruction/mrs): 每条指令印成文本
;; (grammar/util/print.rkt) 按 MRS 语法校验, GNU 与 S 表达式输入一样, 不看源行。
;; 原先只校验 "一行一条指令" 的 GNU 源行文本 (normalize.rkt 改写), 改写不了的写法
;; (组写法 zN*k.T、名字含 $ - 的虚拟寄存器) 与 S 表达式输入都只经旧实现。

(require rackunit
         "../parser/component/frontend.rkt")

;; 一条指令放进函数里经 frontend 解析与校验: 通过为 #f, 否则为第一条错误消息
(define (error-of syntax line)
  (define src
    (if (eq? syntax 'sexp)
        (format "(: function f)\n(: label entry)\n  ~a\n  (ret)\n(: end-function)\n" line)
        (format ".asmp.function f abi=naked export\nf:\n  ~a\n  ret\n.asmp.end_function\n" line)))
  (define r (parse-string src #:source 'mrs-validation-test #:syntax syntax #:validate? #t))
  (for/first ([x (in-list (parse-results-items r))] #:when (parse-result-parse-error x))
    (parse-error-message (parse-result-parse-error x))))

(define (check-accepted syntax lines)
  (for ([l (in-list lines)]) (check-false (error-of syntax l) l)))
(define (check-rejected syntax lines)
  (for ([l (in-list lines)]) (check-true (string? (error-of syntax l)) l)))

(test-case "rktasm group syntax zN*k.T is checked by the MRS grammar"
  (check-accepted 'gnu '("add z0*2.h, z0*2.h, z4.h" "add z.a*2.h, z.a*2.h, z4.h"))
  ;; {z1.h-z2.h}: 多向量的首寄存器须为 2 的倍数 (clang 拒)
  (check-rejected 'gnu '("add z1*2.h, z1*2.h, z4.h")))

(test-case "virtual register names with characters the parser accepts are numbered"
  (check-accepted 'gnu '("ldr x.a$b, [x.c$d], #8" "ldr x.a-b, [x.c], #8"))
  ;; 回写的基址与数据是同一个寄存器 (ARM ARM 不可预测)
  (check-rejected 'gnu '("ldr x.a$b, [x.a$b], #8" "ldr x.a-b, [x.a-b], #8")))

(test-case "S-expression input is checked by the MRS grammar"
  (check-accepted 'sexp '("(add x0 x1 x2)" "(stxr w2 x1 (x0))" "(dup z0.D x1)" "(ldr x0 (x1 8))"))
  (check-rejected 'sexp '("(stxr w1 x1 (x0))" "(ldp x1 x1 (x0))" "(dup z0.D w1)"
                          "(lastb w0 p2 z0.D)" "(ldr x0 (x0 8 !))")))
