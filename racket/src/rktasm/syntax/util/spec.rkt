#lang racket

;; 由 syntax/component/spec.rkt 拆出的纯定义 (docs/design-structure.md P2b);
;; 组件 require 本文件并再导出

(require "operand-type.rkt"
         "class.rkt"
         "constraint.rkt"
         "spec-entry.rkt")

(provide sexp->constraint
         sexp->relation
         spec-entry->encoding
         compute-layer1
         get-encoding-operand-fields)


;; 将 S-表达式转换为约束结构
(define (sexp->constraint sexp)
  (match sexp
    [(list 'reg-range min max)
     (reg-range min max)]
    [(list 'imm-range min max step)
     (imm-range min max step)]
    [(list 'imm-values vals ...)
     (imm-values vals)]
    [(list 'bitmask-imm width)
     (bitmask-imm width)]
    [(list 'shift-imm dir)
     (shift-imm dir)]
    [(list 'byte-mask-imm)
     (byte-mask-imm)]
    [(list 'addsub-imm shifted?)
     (addsub-imm shifted?)]
    [(list 'element-size sizes ...)
     (element-size sizes)]
    [_ #f]))

;; 操作数间关系 (spec 条目操作数表的 relations)
(define (sexp->relation sexp)
  (match sexp
    [(list 'tied groups ...) (tied-operands groups)]
    [(list 'gpr-width kind r-pos other-pos) (gpr-width-relation kind r-pos other-pos)]
    [(list 'vector-index imm-pos vec-pos) (vector-index-relation imm-pos vec-pos)]
    [(list 'choices entries ...) (choice-relation entries)]
    [(list 'implied-extend sps r-pos) (implied-extend-relation sps r-pos)]
    [(list 'operand-forms entries ...) (operand-forms-relation entries)]
    [(list 'memory pos base forms) (memory-relation pos base forms)]
    [_ #f]))

;; 索引里的编码条目: (enc-id template constraints operand-fields)
(define (spec-entry->encoding spec)
  (list (spec-entry-id spec) (spec-entry-template spec)
        (spec-entry-constraints spec) (spec-entry-operand-fields spec)))

(define (compute-layer1 signature)
  (define mem-idx
    (for/first ([i (in-naturals)]
                [t (in-list signature)]
                #:when (eq? t 'memory))
      i))
  (define has-mem? (and mem-idx #t))
  (define pre (or mem-idx (length signature)))
  (define post (if has-mem? (- (length signature) mem-idx 1) 0))
  (classify-operand-count pre has-mem? post))

;; 从编码条目获取操作数字段列表
;; encoding: (enc-id template constraints operand-fields) 或 (enc-id template constraints)
;; 返回: (listof string) 或 '()
(define (get-encoding-operand-fields encoding)
  (cond
    [(and (list? encoding) (>= (length encoding) 4))
     (list-ref encoding 3)]
    [else '()]))

;; ------------------------------------------------------------
;; 接口 (docs/design-structure.md §5): syntax/component/spec.rkt 的实现由 driver/wiring.rkt 装上
;; ------------------------------------------------------------
(provide (struct-out syntax-spec-impl)
         current-syntax-spec-impl
         clear-all-caches!
         get-constraint-db
         get-integrated-table
         get-layer1-index
         get-layer2-index
         get-mnemonic-index
         get-operand-table-db
         get-spec-db
         layer2->layer1/cached
         lookup-by-mnemonic
         lookup-encodings
         lookup-layer1-classes
         lookup-layer2-sigs
         preload-all!
         template->layer2/cached)
(struct syntax-spec-impl (clear-all-caches!
                          get-constraint-db
                          get-integrated-table
                          get-layer1-index
                          get-layer2-index
                          get-mnemonic-index
                          get-operand-table-db
                          get-spec-db
                          layer2->layer1/cached
                          lookup-by-mnemonic
                          lookup-encodings
                          lookup-layer1-classes
                          lookup-layer2-sigs
                          preload-all!
                          template->layer2/cached))
(define current-syntax-spec-impl (make-parameter #f))
(define (syntax-spec-impl-of who)
  (or (current-syntax-spec-impl)
      (error who "no implementation installed for ~a (require driver/wiring.rkt)"
             "syntax/component/spec.rkt")))
(define (clear-all-caches!)
  ((syntax-spec-impl-clear-all-caches! (syntax-spec-impl-of 'clear-all-caches!))))
(define (get-constraint-db)
  ((syntax-spec-impl-get-constraint-db (syntax-spec-impl-of 'get-constraint-db))))
(define (get-integrated-table)
  ((syntax-spec-impl-get-integrated-table (syntax-spec-impl-of 'get-integrated-table))))
(define (get-layer1-index)
  ((syntax-spec-impl-get-layer1-index (syntax-spec-impl-of 'get-layer1-index))))
(define (get-layer2-index)
  ((syntax-spec-impl-get-layer2-index (syntax-spec-impl-of 'get-layer2-index))))
(define (get-mnemonic-index)
  ((syntax-spec-impl-get-mnemonic-index (syntax-spec-impl-of 'get-mnemonic-index))))
(define (get-operand-table-db)
  ((syntax-spec-impl-get-operand-table-db (syntax-spec-impl-of 'get-operand-table-db))))
(define (get-spec-db) ((syntax-spec-impl-get-spec-db (syntax-spec-impl-of 'get-spec-db))))
(define (layer2->layer1/cached a0)
  ((syntax-spec-impl-layer2->layer1/cached
    (syntax-spec-impl-of 'layer2->layer1/cached))
   a0))
(define (lookup-by-mnemonic a0)
  ((syntax-spec-impl-lookup-by-mnemonic
    (syntax-spec-impl-of 'lookup-by-mnemonic))
   a0))
(define (lookup-encodings a0 a1 a2)
  ((syntax-spec-impl-lookup-encodings
    (syntax-spec-impl-of 'lookup-encodings))
   a0 a1 a2))
(define (lookup-layer1-classes a0)
  ((syntax-spec-impl-lookup-layer1-classes
    (syntax-spec-impl-of 'lookup-layer1-classes))
   a0))
(define (lookup-layer2-sigs a0 a1)
  ((syntax-spec-impl-lookup-layer2-sigs
    (syntax-spec-impl-of 'lookup-layer2-sigs))
   a0 a1))
(define (preload-all!) ((syntax-spec-impl-preload-all! (syntax-spec-impl-of 'preload-all!))))
(define (template->layer2/cached a0)
  ((syntax-spec-impl-template->layer2/cached
    (syntax-spec-impl-of 'template->layer2/cached))
   a0))
