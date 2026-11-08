#lang racket

(require "../util/variant.rkt")   ; 纯定义 (P2b)

(provide
  ;; 语法变体结构
  (struct-out syntax-variant)

  ;; 数据库操作
  load-variant-db
  load-variant-db/default
  load-instruction-variants
  load-variant-classes

  ;; 查询
  lookup-variants-by-mnemonic
  lookup-variant-by-encoding
  lookup-class-by-template
  get-template-class

  ;; 分组工具
  group-variants-by-class
  group-variants-by-mnemonic

  ;; 路径
  default-data-dir)

;; ============================================================
;; 数据库加载
;; ============================================================

(require racket/runtime-path)

;; 默认数据目录 (相对于此文件)
(define-runtime-path default-data-dir "../data")

;; 完整数据库结构:
;; - variants: hash[mnemonic -> (listof syntax-variant)]
;; - encoding-map: hash[encoding-id -> syntax-variant]
;; - template-class: hash[template -> syntax-class]

;; 从默认目录加载
(define (load-variant-db/default)
  (load-variant-db default-data-dir))

;; 从目录加载完整数据库
;; 需要: instruction-variants.rktd, variant-class.rktd
(define (load-variant-db dir)
  (define instruction-variants-path (build-path dir "instruction-variants.rktd"))
  (define variant-class-path (build-path dir "variant-class.rktd"))

  ;; 先加载 template -> class 映射
  (define template-class (load-variant-classes variant-class-path))

  ;; 加载 encoding -> template 映射
  (define encoding-template (load-instruction-variants instruction-variants-path))

  ;; 构建完整数据库
  (define by-mnemonic (make-hash))
  (define by-encoding (make-hash))

  (for ([(encoding-id template) (in-hash encoding-template)])
    (define mnemonic (extract-mnemonic-from-encoding encoding-id))
    (define cls (hash-ref template-class template 'unknown))
    (define variant (syntax-variant encoding-id '() cls template))

    (hash-set! by-encoding encoding-id variant)
    (hash-update! by-mnemonic mnemonic
                  (lambda (lst) (cons variant lst))
                  '()))

  ;; 反转列表保持顺序
  (for ([(k v) (in-hash by-mnemonic)])
    (hash-set! by-mnemonic k (reverse v)))

  (values by-mnemonic by-encoding template-class))

;; 加载 instruction-variants.rktd
;; 格式: ("encoding-id" "template")
(define (load-instruction-variants path)
  (define db (make-hash))
  (with-input-from-file path
    (lambda ()
      (let loop ()
        (define datum (read))
        (unless (eof-object? datum)
          (match datum
            [(list encoding-id template)
             (hash-set! db encoding-id template)]
            [_ (void)])
          (loop)))))
  db)

;; 加载 variant-class.rktd
;; 格式: ("template" syntax-class)
(define (load-variant-classes path)
  (define db (make-hash))
  (with-input-from-file path
    (lambda ()
      (let loop ()
        (define datum (read))
        (unless (eof-object? datum)
          (match datum
            [(list template cls)
             (hash-set! db template cls)]
            [_ (void)])
          (loop)))))
  db)
