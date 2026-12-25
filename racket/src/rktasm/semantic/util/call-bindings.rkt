#lang racket/base

;; ============================================================
;; semantic/util/call-bindings.rkt - .call / .inline 的绑定表 (纯)
;; ============================================================
;;
;; 形参的键是 (种类 . 名字): 同一个签名里 w.v 与 x.v 是两个形参。内联展开 (inline.rkt)、
;; 调用约定副本的规划 (ipa-callconv.rkt)、调度 (pipeline/util/schedule.rkt) 共用这一个键;
;; 原先调度另写一份, 只按名字, out: x.v 的方式被后写的 in: w.v 盖掉, 出参的使用排到 .call 之前。

(require racket/match
         "../../parser/util/ast.rkt")

(provide formal-key
         lookup-binding
         call-directive-bindings
         call-directive-option)

(define (formal-key reg)
  (cons (ast-reg-kind reg) (ast-reg-id reg)))

;; 绑定表 ((形参 实参) ...) 里形参 formal 的实参 | #f
(define (lookup-binding bindings formal)
  (for/first ([binding (in-list bindings)]
              #:when (match binding
                       [(list (? ast-reg? f) _) (equal? (formal-key f) (formal-key formal))]
                       [_ #f]))
    (cadr binding)))

;; .call 的参数: 绑定表, 或带选项的 hash ('bindings 一项是绑定表)
(define (call-directive-bindings args)
  (cond [(hash? args) (hash-ref args 'bindings '())]
        [(list? args) args]
        [else '()]))

(define (call-directive-option args key [default #f])
  (if (hash? args)
      (hash-ref args key default)
      default))
