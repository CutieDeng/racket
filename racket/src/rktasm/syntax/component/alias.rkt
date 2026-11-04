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

(require racket/runtime-path)

(provide
  ;; 数据库
  get-alias-map

  ;; 查询
  alias?
  get-alias-targets

  ;; 别名展开
  expand-alias
  try-alias-validation)

;; ============================================================
;; 别名数据库
;; ============================================================

(define-runtime-path alias-map-path "../data/alias-map.rktd")

;; 内存缓存
(define *alias-map* (box #f))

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

;; 获取别名映射 (懒加载)
;; 格式: hash[alias-mnem -> (listof target-mnem)]
(define (get-alias-map)
  (unless (unbox *alias-map*)
    (define h (make-hash))
    (for ([item (load-sexp-file alias-map-path)])
      (match item
        [(list alias-mnem targets)
         (hash-set! h alias-mnem targets)]
        [_ (void)]))
    ;; 添加手工补充的常用别名
    (add-common-aliases! h)
    (set-box! *alias-map* h))
  (unbox *alias-map*))

;; ============================================================
;; 查询接口
;; ============================================================

;; 检查是否为别名
(define (alias? mnem)
  (hash-has-key? (get-alias-map) mnem))

;; 获取别名的目标指令列表
(define (get-alias-targets mnem)
  (hash-ref (get-alias-map) mnem '()))

;; ============================================================
;; 验证集成
;; ============================================================

;; 尝试使用别名验证
;; 返回: validation-result 或 #f
;;
;; validate-fn: (-> mnemonic operands validation-result)
(define (try-alias-validation mnem operands validate-fn)
  (define targets (get-alias-targets mnem))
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

;; ============================================================
;; 测试
;; ============================================================

(module+ test
  (displayln "=== 别名数据库测试 ===")
  (define m (get-alias-map))
  (printf "已加载 ~a 个别名\n\n" (hash-count m))

  (displayln "核心别名:")
  (for ([mnem '(mov cmp cmn tst mvn neg negs mul)])
    (printf "  ~a → ~a\n" mnem (get-alias-targets mnem)))

  (newline)
  (displayln "别名检查:")
  (for ([mnem '(mov add sub ldr str cmp)])
    (printf "  ~a: ~a\n" mnem (if (alias? mnem) "是别名" "不是别名"))))
