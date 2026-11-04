#lang racket

(require "../../util/extract/syntax-variant.rkt")   ; 纯定义 (P2b)

(require "../../util/extract/loader.rkt"
         "../../util/extract/rule-resolver.rkt")

(provide extract-syntax-variant
         extract-syntax-variant?
         extract-syntax-variant-encoding-id
         extract-syntax-variant-operand-names
         extract-syntax-variant-syntax-class
         extract-syntax-variant-template

         build-syntax-variant-db
         build-syntax-variant-db-from-json
         analyze-assembly/marks
         save-syntax-variant-db

         ;; 按大类聚合
         group-by-syntax-class)

;; ============================================================
;; Extract from JSON
;; ============================================================

(define (build-syntax-variant-db-from-json json-path)
  (define json-data (read-instructions-json json-path))
  (define rules (get-assembly-rules json-data))
  (define a64 (get-a64-instruction-set json-data))
  (build-syntax-variant-db rules a64))

;; Save two-layer mapping:
;;   1. instruction-variants.rktd: (encoding-id syntax-variant-id)
;;   2. variant-class.rktd: (syntax-variant-id syntax-class)
(define (save-syntax-variant-db db dir)
  ;; Collect all variants and assign IDs based on operand pattern
  (define variant-to-class (make-hash))  ; variant-id -> class
  (define instruction-to-variant '())     ; (encoding-id . variant-id)

  (for* ([variants (in-hash-values db)]
         [v (in-list variants)])
    (define variant-id (extract-syntax-variant-template v))
    (define encoding-id (extract-syntax-variant-encoding-id v))
    (define cls (extract-syntax-variant-syntax-class v))

    ;; Record instruction -> variant
    (set! instruction-to-variant
          (cons (list encoding-id variant-id)
                instruction-to-variant))

    ;; Record variant -> class (may have duplicates, that's ok)
    (hash-set! variant-to-class variant-id cls))

  ;; Layer 1: 具体指令 -> 语法变体
  (call-with-output-file (build-path dir "instruction-variants.rktd")
    (lambda (out)
      (fprintf out ";; 具体指令 -> 语法变体\n")
      (fprintf out ";; (encoding-id syntax-variant)\n\n")
      (for ([pair (sort instruction-to-variant string<? #:key car)])
        (fprintf out "~s\n" pair)))
    #:exists 'replace)

  ;; Layer 2: 语法变体 -> 大类
  (call-with-output-file (build-path dir "variant-class.rktd")
    (lambda (out)
      (fprintf out ";; 语法变体 -> 大类\n")
      (fprintf out ";; (syntax-variant syntax-class)\n\n")
      (for ([(variant-id cls) (in-hash variant-to-class)])
        (fprintf out "~s\n" (list variant-id cls))))
    #:exists 'replace)

  (printf "已保存:\n")
  (printf "  ~a/instruction-variants.rktd (~a 条指令)\n"
          dir (length instruction-to-variant))
  (printf "  ~a/variant-class.rktd (~a 种变体)\n"
          dir (hash-count variant-to-class)))
