#lang racket

(require "../util/class.rkt")   ; 纯定义 (P2b)

(provide
  ;; 语法大类
  syntax-class?
  syntax-class->string
  parse-syntax-class

  ;; 语法大类数据库
  syntax-class-db?
  load-syntax-class-db
  lookup-syntax-classes
  all-mnemonics

  ;; 分类工具
  classify-operand-count
  has-memory?
  has-post-index?
  get-pre-count
  get-post-count)

;; 从 .rktd 文件加载数据库
;; 文件格式: 每行一个 (mnemonic (class1 class2 ...))
(define (load-syntax-class-db path)
  (define db (make-hash))
  (with-input-from-file path
    (lambda ()
      (let loop ()
        (define datum (read))
        (unless (eof-object? datum)
          (match datum
            [(list mnem classes)
             (hash-set! db mnem classes)]
            [_ (void)])
          (loop)))))
  db)
