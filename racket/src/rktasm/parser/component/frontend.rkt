#lang racket
(require "../util/frontend-core.rkt")   ; 纯定义 (P2b)

;; ============================================================
;; parser/component/frontend.rkt - 前端语法解析层
;; ============================================================
;;
;; 提供从字符串和文件解析 S-expression / GNU 风格汇编指令的功能，
;; 完整保留源码位置信息用于调试。

(require "../util/frontend.rkt")   ; 纯定义 (P2b)
(require "../util/ast.rkt"
         "../util/parser.rkt"
         "../util/gnu-parser.rkt"
         "../util/unroll.rkt"
         "../util/local-refs.rkt"
         (only-in "../util/gnu-writer.rkt" ins->text)
         "../../syntax/util/validator.rkt"
         "../../grammar/util/names.rkt"
         (only-in "../../grammar/util/normalize.rkt" source-instruction last-operand-start)
         "../../grammar/util/store.rkt"
         racket/struct)

(provide
 ;; 数据结构
 (struct-out parse-result)
 (struct-out parse-error)
 (struct-out parse-results)

 ;; 谓词
 parse-result-ok?
 parse-result-error?
 parse-result-instruction?
 parse-result-directive?

 ;; 字符串解析
 parse-instruction-string
 parse-string

 ;; 文件解析
 parse-file
 parse-port

 ;; 格式化
 format-srcloc
 format-parse-error
 format-parse-results-summary
 format-parse-errors-report

 ;; 辅助函数
 parse-results-for-each
 parse-results-filter-ok
 parse-results-filter-errors
 parse-results-filter-instructions
 parse-results-filter-directives

 ;; 错误汇报
 report-parse-errors
 parse-results-has-errors?)

;; ============================================================
;; 字符串解析
;; ============================================================

;; ============================================================
;; 文件解析
;; ============================================================

;; 解析文件
(define (parse-file path #:validate? [validate? #f] #:syntax [syntax-mode 'sexp])
  (call-with-input-file path
    (lambda (in)
      (parse-port in path #:validate? validate? #:syntax syntax-mode))))

;; ============================================================
;; 单条指令解析
;; ============================================================

;; 统一汇报错误 (输出到当前输出端口)
(define (report-parse-errors results [port (current-output-port)])
  (when (parse-results-has-errors? results)
    (displayln (format-parse-errors-report results) port))
  (parse-results-has-errors? results))

;; 接口的实现 (docs/system-design.md §2.2; driver/wiring.rkt 组装); 组件没有配置与状态。parse-string 的
;; 实现是 frontend-core 的 parse-string/impl (本模块的 parse-string 是接口的转发函数, 填它会转回自己)
(provide make-parser-frontend-implementation)
(define (make-parser-frontend-implementation)
  (parser-frontend-impl parse-file parse-string/impl))
