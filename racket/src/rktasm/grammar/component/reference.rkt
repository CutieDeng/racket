#lang racket/base

;; ============================================================
;; grammar/component/reference.rkt - 参考汇编器不认识的指令写成 .inst (组件)
;; ============================================================
;;
;; 读判定表 (syntax/data/reference-unknown.rktd) 与 MRS 编码的 32 位布局表
;; (syntax/data/generated/encoding-layout.rktd, driver/gen-encoding-layout.rkt 生成), 路径来自
;; 节配置 (grammar-reference-config), 各在第一次用时载入, 每个实例一份: 每条指令都问
;; reference-candidate-mnemonic?, 只要判定表 (58 项, 不到 3 ms); 布局表 (4349 项, 592 KB,
;; 本机约 115 ms) 到第一条候选指令才读 (评审 3 S-2: 原先一起读, 每次汇编固定多 0.1 s)。
;; 接口与 reference-inst 的判定见 grammar/util/reference.rkt。

(require racket/string
         racket/promise
         "../util/grammar.rkt"
         "../util/layout.rkt"
         "../util/normalize.rkt"
         "../util/reference.rkt"
         "../util/store.rkt"
         "../../system/util/config.rkt")

(provide make-grammar-reference-implementation)

(define (read-all path)
  (call-with-input-file path (lambda (in) (for/list ([x (in-port read in)]) x))))

;; 接口的实现 (docs/system-design.md §2.2; driver/wiring.rkt 组装)
(define (make-grammar-reference-implementation cfg)
  (define table-path (grammar-reference-config-table-file cfg))
  (define layout-path (grammar-reference-config-layout-file cfg))
  ;; delay/sync: 多个线程同时第一次用也只读一次
  (define table
    (delay/sync (for/hash ([x (in-list (read-all table-path))])
                  (values (car x) (cadr x)))))
  ;; 判定表里编码的助记符 (小写 symbol): 先按它筛, 其余指令不再匹配
  (define mnemonics
    (delay/sync (for*/hasheq ([e (in-list (grammar-encodings (current-grammar)))]
                              #:when (hash-ref (force table) (encoding-id e) #f)
                              [lit (in-value (for/first ([x (in-list (encoding-symbols e))] #:when (string? x)) x))]
                              #:when lit)
                  (values (string->symbol (string-downcase (string-trim lit))) #t))))
  (define layouts
    (delay/sync (for/hash ([d (in-list (read-all layout-path))])
                  (values (car d) (layout (car d) (cadr d) (caddr d) (cadddr d))))))

  (define (reference-candidate-mnemonic? m)
    (hash-ref (force mnemonics) m #f))

  (define (reference-inst-word text)
    (define t (instruction-text text))
    (and t (reference-inst (force table) (force layouts) (current-grammar) t)))

  (grammar-reference-impl reference-inst-word reference-candidate-mnemonic?))
