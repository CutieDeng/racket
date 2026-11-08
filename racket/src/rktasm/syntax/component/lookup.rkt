#lang racket

(require "../util/lookup.rkt")   ; 纯定义 (P2b)

(require "../util/class.rkt"
         "../util/variant.rkt"
         "../util/operand-type.rkt"
         "../util/constraint.rkt")

(provide
  ;; 数据库加载
  load-integrated-db
  load-integrated-db/default

  ;; 层级查找
  lookup-layer1-classes      ; mnemonic -> (listof layer1-class)
  lookup-layer2-signatures   ; mnemonic layer1-class -> (listof layer2-sig)
  lookup-layer3-encodings    ; mnemonic layer1-class layer2-sig -> (listof encoding-info)

  ;; 反向查找
  find-matching-encodings    ; mnemonic actual-class actual-sig values -> (listof encoding-info)

  ;; 诊断辅助
  diagnose-mnemonic-error    ; mnemonic -> error-info
  diagnose-layer1-error      ; mnemonic actual-class -> error-info
  diagnose-layer2-error      ; mnemonic actual-class actual-sig -> error-info

  ;; 编码信息结构
  (struct-out encoding-info))

;; 整合数据库结构
;; hash[mnemonic -> (listof layer1-group)]
;; layer1-group = (layer1-class . (listof layer2-group))
;; layer2-group = (layer2-sig . (listof encoding-info))

;; ============================================================
;; 加载数据库
;; ============================================================

(define (load-integrated-db data-dir)
  (define db (make-hash))

  ;; 加载 Layer1 索引
  (define layer1-index (make-hash))
  (with-input-from-file (build-path data-dir "index-layer1.rktd")
    (lambda ()
      (let loop ()
        (define datum (read))
        (unless (eof-object? datum)
          (match datum
            [(list mnem classes)
             (hash-set! layer1-index mnem classes)]
            [_ (void)])
          (loop)))))

  ;; 加载完整表
  (with-input-from-file (build-path data-dir "integrated-table.rktd")
    (lambda ()
      (let loop ()
        (define datum (read))
        (unless (eof-object? datum)
          (when (pair? datum)
            (define mnem (car datum))
            (define hierarchy (parse-hierarchy (cdr datum)))
            (hash-set! db mnem hierarchy))
          (loop)))))

  (values db layer1-index))

(define (load-integrated-db/default)
  (load-integrated-db "syntax/data"))
