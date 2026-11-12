#lang racket/base

;; ============================================================
;; grammar/component/reference.rkt - 参考汇编器不认识的指令写成 .inst (组件)
;; ============================================================
;;
;; 读 syntax/data/reference-unknown.rktd (判定表) 与 syntax/data/generated/encoding-layout.rktd
;; (MRS 编码的 32 位布局, driver/gen-encoding-layout.rkt 生成), 各在第一次用时载入: 每条指令都
;; 问 reference-candidate-mnemonic?, 只要判定表 (58 项, 不到 3 ms); 布局表 (4349 项, 592 KB,
;; 本机约 115 ms) 到第一条候选指令才读 (评审 3 S-2: 原先一起读, 每次汇编固定多 0.1 s)。
;; reference-inst-word: GNU 指令文本 (物理寄存器) -> #f | (cons 'ok 指令字) | (cons 'error 消息),
;; 见 grammar/util/reference.rkt。

(require racket/runtime-path
         racket/string
         "../util/grammar.rkt"
         "../util/layout.rkt"
         "../util/normalize.rkt"
         "../util/reference.rkt"
         "../util/store.rkt")

(provide reference-inst-word
         reference-candidate-mnemonic?)

(define-runtime-path table-path "../../syntax/data/reference-unknown.rktd")
(define-runtime-path layout-path "../../syntax/data/generated/encoding-layout.rktd")

(define (read-all path)
  (call-with-input-file path (lambda (in) (for/list ([x (in-port read in)]) x))))

(define table #f)
(define layouts #f)
(define mnemonics #f)   ; 判定表里编码的助记符 (小写 symbol): 先按它筛, 其余指令不再匹配

(define (ensure-layouts!)
  (unless layouts
    (set! layouts
          (for/hash ([d (in-list (read-all layout-path))])
            (values (car d) (layout (car d) (cadr d) (caddr d) (cadddr d)))))))

(define (ensure-table!)
  (unless table
    (set! table
          (for/hash ([x (in-list (read-all table-path))])
            (values (car x) (cadr x))))
    (set! mnemonics
          (for*/hasheq ([e (in-list (grammar-encodings (current-grammar)))]
                        #:when (hash-ref table (encoding-id e) #f)
                        [lit (in-value (for/first ([x (in-list (encoding-symbols e))] #:when (string? x)) x))]
                        #:when lit)
            (values (string->symbol (string-downcase (string-trim lit))) #t)))))

(define (reference-candidate-mnemonic? m)
  (ensure-table!)
  (hash-ref mnemonics m #f))

(define (reference-inst-word text)
  (ensure-table!)
  (ensure-layouts!)
  (define t (instruction-text text))
  (and t (reference-inst table layouts (current-grammar) t)))
