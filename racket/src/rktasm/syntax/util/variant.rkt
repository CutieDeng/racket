#lang racket

;; 由 syntax/component/variant.rkt 拆出的纯定义 (docs/design-structure.md P2b);
;; 组件 require 本文件并再导出


(provide (struct-out syntax-variant)
         lookup-variants-by-mnemonic
         lookup-variant-by-encoding
         lookup-class-by-template
         get-template-class
         group-variants-by-class
         group-variants-by-mnemonic
         extract-mnemonic-from-encoding)


;; ============================================================
;; 语法变体 (Syntax Variant)
;; ============================================================
;;
;; 两层结构:
;;   1. 具体指令编码 -> 语法变体模板
;;   2. 语法变体模板 -> 语法大类
;;
;; 例如:
;;   "ADD_64_addsub_shift" -> "XZR, XZR, XZR, LSL, UInteger" -> c5
;;   "LDR_64_ldst_immpost" -> "XZR, [XZR], SInteger" -> c1m1

;; 语法变体
;; encoding-id: 指令编码标识符 (如 "ADD_64_addsub_shift")
;; operand-names: 操作数名称列表 (如 '("Xd" "Xn" "Xm" "shift" "amount"))
;; syntax-class: 语法大类 (如 'c5)
;; template: 模板字符串 (如 "XZR, XZR, XZR, LSL, UInteger")
(struct syntax-variant
  (encoding-id
   operand-names
   syntax-class
   template)
  #:transparent)

;; ============================================================
;; 查询函数
;; ============================================================

;; 根据助记符查询所有变体
(define (lookup-variants-by-mnemonic db mnemonic)
  (hash-ref db mnemonic '()))

;; 根据编码 ID 查询变体
(define (lookup-variant-by-encoding encoding-db encoding-id)
  (hash-ref encoding-db encoding-id #f))

;; 根据模板查询语法大类
(define (lookup-class-by-template template-db template)
  (hash-ref template-db template #f))

;; 获取模板对应的语法大类
(define (get-template-class template-db template)
  (hash-ref template-db template 'unknown))

;; ============================================================
;; 分组工具
;; ============================================================

;; 按语法大类分组
(define (group-variants-by-class variants)
  (define groups (make-hash))
  (for ([v (in-list variants)])
    (hash-update! groups (syntax-variant-syntax-class v)
                  (lambda (lst) (cons v lst))
                  '()))
  (for ([(k v) (in-hash groups)])
    (hash-set! groups k (reverse v)))
  groups)

;; 按助记符分组
(define (group-variants-by-mnemonic variants)
  (define groups (make-hash))
  (for ([v (in-list variants)])
    (define mnem (extract-mnemonic-from-encoding (syntax-variant-encoding-id v)))
    (hash-update! groups mnem
                  (lambda (lst) (cons v lst))
                  '()))
  (for ([(k v) (in-hash groups)])
    (hash-set! groups k (reverse v)))
  groups)

;; ============================================================
;; 辅助函数
;; ============================================================

;; 从编码 ID 提取助记符
;; "ADD_64_addsub_shift" -> 'add
(define (extract-mnemonic-from-encoding encoding-id)
  (define str (if (string? encoding-id) encoding-id (symbol->string encoding-id)))
  (define parts (string-split str "_"))
  (if (pair? parts)
      (string->symbol (string-downcase (car parts)))
      'unknown))
