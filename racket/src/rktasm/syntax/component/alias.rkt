#lang racket

;; ============================================================
;; syntax/component/alias.rkt - 指令别名处理
;; ============================================================
;;
;; 处理 ARM64 汇编器别名 (如 mov, cmp, tst 等)
;;
;; 别名是汇编器语法糖，映射到真实指令编码：
;;   mov Xd, Xm    → orr Xd, xzr, Xm
;;   mov Xd, #imm  → movz/movn Xd, #imm
;;   cmp Xn, Xm    → subs xzr, Xn, Xm
;;   tst Xn, Xm    → ands xzr, Xn, Xm

(require "../util/alias.rkt")   ; 纯定义 (P2b)

(provide
  ;; 数据库 (文件由调用方给: syntax/data/alias-map.rktd, driver/wiring.rkt 的 syntax-data-dir)
  load-alias-map

  ;; 查询
  alias?
  get-alias-targets

  ;; 别名展开
  expand-alias)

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

