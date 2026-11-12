#lang racket/base

;; system/util/interface.rkt - 接口声明 (docs/system-design.md §2.1)
;;
;; (define-interface <名> 字段 ...) 生成
;;   - 结构 <名>-impl, 字段即接口函数 (组件的构造函数 make-<名>-implementation 填);
;;   - 每个字段一个与字段同名的转发函数: 从当前系统取实现,
;;     (system-ref (current-system) '<名>), 再调用其中的字段。
;; 字段按形状声明, 转发照形状生成:
;;   (f a ...)              定长参数, 直接调用
;;   (f a ... . rest)       可变参数, apply
;;   (f a ... [o] ... #:k ...)
;;                          与实现同签名: a 必选, [o] 可选位置参数, #:k 可选关键字。没给的可选参数
;;                          标为 absent、不传, 缺省值只在实现里; 传了没声明的关键字在调用处报错
;;                          (评审 1 R4-6: 原先 make-keyword-procedure + keyword-apply 收任意关键字,
;;                          传错到实现里才报)
;; 声明接口的模块照常 provide (struct-out <名>-impl) 与转发函数。

(require (for-syntax racket/base racket/syntax)
         "system.rkt")

(provide define-interface)

;; 没给的可选参数
(define absent (string->uninterned-symbol "absent"))

;; (forward f positional optional '#:k1 v1 ...): 位置参数 + optional 里在第一个 absent 之前的,
;; 关键字只传值不是 absent 的 (按关键字序, keyword-apply 要求)
(define (forward f positional optional . kw+vals)
  (define given
    (let loop ([os optional])
      (if (or (null? os) (eq? (car os) absent)) '() (cons (car os) (loop (cdr os))))))
  (define kvs
    (sort (let loop ([l kw+vals])
            (cond [(null? l) '()]
                  [(eq? (cadr l) absent) (loop (cddr l))]
                  [else (cons (cons (car l) (cadr l)) (loop (cddr l)))]))
          keyword<? #:key car))
  (keyword-apply f (map car kvs) (map cdr kvs) (append positional given)))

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
                          (define whole (syntax->list spec))
                          (cond
                            ;; (f a ... . rest)
                            [(not whole)
                             (syntax-case spec ()
                               [(_ a ... . rest)
                                (identifier? #'rest)
                                #'(define (f a ... . rest)
                                    (apply (get (system-ref (current-system) 'name)) a ... rest))])]
                            [else
                             (define items (cdr whole))
                             (define required (filter identifier? items))
                             (define optional
                               (for/list ([i (in-list items)]
                                          #:when (let ([l (syntax->list i)]) (and l (= 1 (length l)) (identifier? (car l)))))
                                 (car (syntax->list i))))
                             (define keywords (filter (lambda (i) (keyword? (syntax-e i))) items))
                             (for ([i (in-list items)])
                               (when (eq? (syntax-e i) '#:kw)
                                 (raise-syntax-error 'define-interface "旧写法 (f #:kw) 收任意关键字; 写出实现的签名 (f a ... [o] ... #:k ...)" spec i))
                               (unless (or (identifier? i) (keyword? (syntax-e i))
                                           (let ([l (syntax->list i)]) (and l (= 1 (length l)) (identifier? (car l)))))
                                 (raise-syntax-error 'define-interface "字段参数应为名字、[可选名字] 或关键字" spec i)))
                             ;; 顺序: 必选, 可选位置, 关键字
                             (let loop ([is items] [stage 0])
                               (unless (null? is)
                                 (define s (cond [(identifier? (car is)) 0]
                                                 [(keyword? (syntax-e (car is))) 2]
                                                 [else 1]))
                                 (when (< s stage)
                                   (raise-syntax-error 'define-interface "参数顺序应为 必选、[可选]、#:关键字" spec (car is)))
                                 (loop (cdr is) s)))
                             (cond
                               [(and (null? optional) (null? keywords))
                                (with-syntax ([(a ...) required])
                                  #'(define (f a ...)
                                      ((get (system-ref (current-system) 'name)) a ...)))]
                               [else
                                (define kw-ids
                                  (for/list ([k (in-list keywords)])
                                    (format-id spec "kw-~a" (keyword->string (syntax-e k)))))
                                (with-syntax ([(a ...) required]
                                              [(o ...) optional]
                                              [((kw-formal ...) ...)
                                               (for/list ([k (in-list keywords)] [id (in-list kw-ids)])
                                                 (list k #`[#,id absent]))]
                                              [((kw-arg ...) ...)
                                               (for/list ([k (in-list keywords)] [id (in-list kw-ids)])
                                                 (list #`'#,k id))])
                                  #'(define (f a ... [o absent] ... kw-formal ... ...)
                                      (forward (get (system-ref (current-system) 'name))
                                               (list a ...) (list o ...) kw-arg ... ...)))])])))])
         #'(begin
             (struct impl (field ...))
             forwarder ...)))]))
