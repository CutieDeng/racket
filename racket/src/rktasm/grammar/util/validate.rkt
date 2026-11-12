#lang racket/base

;; ============================================================
;; grammar/util/validate.rkt - 用 MRS 语法校验一条指令文本 (纯)
;; ============================================================
;;
;; validate-text: grammar (grammar.rkt) × 指令文本 (GNU 写法, 小写; 见
;; normalize.rkt) -> 结果
;;   (list 'ok 编码名 ...)            至少一个编码的一种匹配通过取值检查
;;   (list 'invalid 消息 编码名 ...)  有编码在语法上匹配, 但取值都不通过
;;   (list 'no-syntax)                没有编码在语法上匹配
;; 寄存器列表的其他写法 (normalize.rkt 的 register-list-respellings) 也试: 原文
;; 不通过而某个写法通过的为 ok; 都不通过时取原文的结果, 原文无匹配时取第一个
;; 有匹配的写法的结果。

(require racket/list
         racket/string
         "grammar.rkt"
         "match.rkt"
         "check.rkt"
         "normalize.rkt")

(provide validate-text)

(define (validate-text g text)
  (define r (validate-spelling g text))
  (cond
    [(eq? (car r) 'ok) r]
    [else
     (define others (map (lambda (t) (validate-spelling g t)) (register-list-respellings text)))
     (or (findf (lambda (x) (eq? (car x) 'ok)) others)
         (and (eq? (car r) 'no-syntax) (findf (lambda (x) (eq? (car x) 'invalid)) others))
         r)]))

(define (validate-spelling g text)
  (define mnemonic (string->symbol (car (regexp-match #px"^[^\\s]*" text))))
  (define attempts
    (for*/list ([e (in-list (candidate-encodings g text))]
                [binds (in-list (match-text (grammar-rules g) (grammar-tokens g)
                                            (encoding-symbols e) text))])
      (cons e (check-bindings (grammar-rules g) (encoding-id e) (encoding-parent e)
                              (encoding-encoded-in e) (encoding-widths e) (encoding-fixed e)
                              (encoding-group e) mnemonic binds text #:excluded (encoding-excluded e)))))
  (define passed (for/list ([a (in-list attempts)] #:when (null? (cdr a))) (car a)))
  (cond
    [(pair? passed) (cons 'ok (remove-duplicates (map encoding-id passed)))]
    [(pair? attempts)
     (list* 'invalid (car (cdar attempts)) (remove-duplicates (map (lambda (a) (encoding-id (car a))) attempts)))]
    [else (list 'no-syntax)]))
