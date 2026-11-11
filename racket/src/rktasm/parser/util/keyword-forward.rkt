#lang racket/base

;; ============================================================
;; parser/util/keyword-forward.rkt - 接口转发里的可选关键字 (纯)
;; ============================================================
;;
;; 接口包装 (docs/design-structure.md §5) 的签名与实现相同: 没给的关键字不传, 缺省值只在
;; 实现里 (原先 make-keyword-procedure + keyword-apply 收任意参数, 每次调用多一层, 评审 1
;; R4-6)。没给的关键字用 absent 标出。评审 2 S-14: 原先前端、分配器、类型三处各定义一个
;; absent 并各写一遍转发。

(provide absent
         apply-present-keywords)

(define absent (string->uninterned-symbol "absent"))

;; (apply-present-keywords f positional '#:k1 v1 '#:k2 v2 ...): 只把值不是 absent 的关键字
;; 交给 f (按关键字序, keyword-apply 要求)
(define (apply-present-keywords f positional . kw+vals)
  (define kvs
    (sort (let loop ([l kw+vals])
            (cond [(null? l) '()]
                  [(eq? (cadr l) absent) (loop (cddr l))]
                  [else (cons (cons (car l) (cadr l)) (loop (cddr l)))]))
          keyword<? #:key car))
  (keyword-apply f (map car kvs) (map cdr kvs) positional))
