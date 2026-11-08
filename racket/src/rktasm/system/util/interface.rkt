#lang racket/base

;; system/util/interface.rkt - 接口声明 (docs/system-design.md §2.1)
;;
;; (define-interface <名> 字段 ...) 生成
;;   - 结构 <名>-impl, 字段即接口函数 (组件的构造函数 make-<名>-implementation 填);
;;   - 每个字段一个与字段同名的转发函数: 从当前系统取实现,
;;     (system-ref (current-system) '<名>), 再调用其中的字段。
;; 字段按形状声明, 转发照形状生成:
;;   (f a ...)          定长参数, 直接调用
;;   (f a ... . rest)   可变参数, apply
;;   (f #:kw)           带关键字, make-keyword-procedure + keyword-apply
;; 声明接口的模块照常 provide (struct-out <名>-impl) 与转发函数。

(require (for-syntax racket/base racket/syntax)
         "system.rkt")

(provide define-interface)

(define-syntax (define-interface stx)
  (syntax-case stx ()
    [(_ name field-spec ...)
     (let* ([specs (syntax->list #'(field-spec ...))]
            [field-of (lambda (spec) (car (syntax-e spec)))]
            [fields (map field-of specs)])
       (with-syntax ([impl (format-id #'name "~a-impl" #'name)]
                     [(field ...) fields]
                     [(forwarder ...)
                      (for/list ([spec (in-list specs)])
                        (define f (field-of spec))
                        (with-syntax ([f f]
                                      [get (format-id #'name "~a-impl-~a" #'name f)])
                          (syntax-case spec ()
                            [(_ kw)
                             (eq? (syntax-e #'kw) '#:kw)
                             #'(define f
                                 (make-keyword-procedure
                                  (lambda (kws kw-args . rest)
                                    (keyword-apply (get (system-ref (current-system) 'name)) kws kw-args rest))))]
                            [(_ a ...)
                             #'(define (f a ...)
                                 ((get (system-ref (current-system) 'name)) a ...))]
                            [(_ a ... . rest)
                             (identifier? #'rest)
                             #'(define (f a ... . rest)
                                 (apply (get (system-ref (current-system) 'name)) a ... rest))])))])
         #'(begin
             (struct impl (field ...))
             forwarder ...)))]))
