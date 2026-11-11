#lang racket

;; ============================================================
;; syntax/util/spec-entry.rkt - instruction-spec.rktd 条目的数据模型 (纯)
;; ============================================================
;;
;; 条目: (enc-id mnemonic template constraints operand-fields operand-table)
;;   enc-id        : string   编码名; 变体加后缀: "/o<k>" 选项展开的第 k 个形式,
;;                            "/X" W/X 二选一的 X 形式; MRS 别名为 "<父编码名>=<别名>"
;;   mnemonic      : symbol
;;   template      : string   类型模板, 如 "XZR, XZR, UInteger"
;;   constraints   : ((字段名 约束) ...)   按编码字段的取值范围
;;   operand-fields: (规则名 ...)          汇编规则名 (别名生成器读)
;;   operand-table : ((operands (位置 约束) ...) (relations 关系 ...))
;;                   按操作数位置 (1 起) 的约束与操作数间关系
;; 旧数据可能缺后两项 (4 / 5 元素), 访问函数给空值。

(provide spec-entry?
         spec-entry-id
         spec-entry-mnemonic
         spec-entry-template
         spec-entry-constraints
         spec-entry-operand-fields
         spec-entry-operand-table
         make-spec-entry
         make-operand-table
         operand-table-operands
         operand-table-relations)

(define (spec-entry? e)
  (and (list? e) (>= (length e) 4) (string? (first e)) (symbol? (second e))))

(define (spec-entry-id e) (first e))
(define (spec-entry-mnemonic e) (second e))
(define (spec-entry-template e) (third e))
(define (spec-entry-constraints e) (fourth e))
(define (spec-entry-operand-fields e) (if (>= (length e) 5) (fifth e) '()))
(define (spec-entry-operand-table e) (if (>= (length e) 6) (sixth e) '()))

(define (make-spec-entry id mnemonic template constraints operand-fields operand-table)
  (list id mnemonic template constraints operand-fields operand-table))

(define (make-operand-table operands relations)
  (list (cons 'operands operands) (cons 'relations relations)))

;; ((位置 约束-sexp) ...)
(define (operand-table-operands table)
  (cond [(assq 'operands table) => cdr] [else '()]))

;; (关系-sexp ...)
(define (operand-table-relations table)
  (cond [(assq 'relations table) => cdr] [else '()]))
