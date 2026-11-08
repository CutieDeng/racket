#lang racket

(require "../util/alias.rkt")   ; 纯定义 (P2b)

;; ============================================================
;; syntax/alias.rkt - 指令别名处理
;; ============================================================
;;
;; 处理 ARM64 汇编器别名 (如 mov, cmp, tst 等)
;;
;; 别名是汇编器语法糖，映射到真实指令编码：
;;   mov Xd, Xm    → orr Xd, xzr, Xm
;;   mov Xd, #imm  → movz/movn Xd, #imm
;;   cmp Xn, Xm    → subs xzr, Xn, Xm
;;   tst Xn, Xm    → ands xzr, Xn, Xm

(provide
  ;; 数据库 (文件由调用方给: syntax/data/alias-map.rktd, driver/wiring.rkt 的 syntax-data-dir)
  load-alias-map

  ;; 查询
  alias?
  get-alias-targets

  ;; 别名展开
  expand-alias
  try-alias-validation)

;; ============================================================
;; 别名数据库
;; ============================================================

;; 加载 S-表达式文件
(define (load-sexp-file path)
  (if (file-exists? path)
      (with-input-from-file path
        (lambda ()
          (let loop ([items '()])
            (define datum (read))
            (if (eof-object? datum)
                (reverse items)
                (loop (cons datum items))))))
      '()))

;; 装载别名映射
;; 格式: hash[alias-mnem -> (listof target-mnem)]
(define (load-alias-map alias-map-path)
  (define h (make-hash))
  (for ([item (load-sexp-file alias-map-path)])
    (match item
      [(list alias-mnem targets)
       (hash-set! h alias-mnem targets)]
      [_ (void)]))
  ;; 添加手工补充的常用别名
  (add-common-aliases! h)
  h)

;; ============================================================
;; 查询接口
;; ============================================================

;; 检查是否为别名 (alias-map: load-alias-map 的结果, 下同)
(define (alias? alias-map mnem)
  (hash-has-key? alias-map mnem))

;; 获取别名的目标指令列表
(define (get-alias-targets alias-map mnem)
  (hash-ref alias-map mnem '()))

;; ============================================================
;; 验证集成
;; ============================================================

;; 尝试使用别名验证
;; 返回: validation-result 或 #f
;;
;; validate-fn: (-> mnemonic operands validation-result)
(define (try-alias-validation alias-map mnem operands validate-fn)
  (define targets (get-alias-targets alias-map mnem))
  (cond
    [(null? targets) #f]
    [else
     ;; 首先尝试展开
     (define expansions (expand-alias mnem operands))
     (cond
       [expansions
        ;; 尝试每个展开
        (for/or ([exp (in-list expansions)])
          (define exp-mnem (car exp))
          (define exp-operands (cdr exp))
          (define result (validate-fn exp-mnem exp-operands))
          (and result
               (validation-ok? result)
               result))]
       ;; 如果没有展开规则，尝试直接用目标助记符
       [else
        (for/or ([target (in-list targets)])
          (define result (validate-fn target operands))
          (and result
               (validation-ok? result)
               result))])]))
