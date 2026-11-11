#lang racket

;; 由 parser/component/frontend.rkt 拆出的纯定义 (docs/design-structure.md P2b);
;; 组件 require 本文件并再导出

(require "ast.rkt"
         "parser.rkt"
         "gnu-parser.rkt"
         "unroll.rkt"
         "../../syntax/util/validator.rkt"
         "../../grammar/util/names.rkt"
         racket/struct)

(provide (struct-out parse-result)
         (struct-out parse-error)
         (struct-out parse-results)
         parse-result-ok?
         parse-result-error?
         parse-result-instruction?
         parse-result-directive?
         clean-parse-message
         augment-error-prov
         make-parse-results
         format-srcloc
         format-parse-error
         format-parse-results-summary
         format-parse-errors-report
         parse-results-has-errors?
         parse-results-for-each
         parse-results-filter-ok
         parse-results-filter-errors
         parse-results-filter-instructions
         parse-results-filter-directives
         make-read-error-srcloc)


;; ============================================================
;; 数据结构
;; ============================================================

;; 单条解析结果
;; instruction 字段现在可以是 ast-ins | ast-directive | #f
(struct parse-result
  (instruction        ; ast-ins | ast-directive | #f
   srcloc            ; srcloc
   validation        ; validation-result | #f
   parse-error)      ; parse-error | #f
  #:transparent)

;; 解析错误信息
(struct parse-error
  (message           ; string
   srcloc           ; srcloc
   kind)            ; 'syntax | 'read | 'validation
  #:transparent)

;; 批量解析结果
(struct parse-results
  (source           ; path-string | 'string
   items            ; (listof parse-result)
   total-count      ; number
   success-count    ; number
   error-count)     ; number
  #:transparent)

;; ============================================================
;; 谓词
;; ============================================================

(define (parse-result-ok? r)
  (and (parse-result? r)
       (not (parse-result-parse-error r))))

(define (parse-result-error? r)
  (and (parse-result? r)
       (parse-result-parse-error r)))

;; 判断是否为指令解析结果
(define (parse-result-instruction? r)
  (and (parse-result-ok? r)
       (ast-ins? (parse-result-instruction r))))

;; 判断是否为元语法指令解析结果
(define (parse-result-directive? r)
  (and (parse-result-ok? r)
       (ast-directive? (parse-result-instruction r))))

(define (clean-parse-message raw-msg)
  (cond
    ;; 匹配失败错误
    [(regexp-match #rx"^match: no matching clause for (.+)$" raw-msg)
     => (lambda (m) (format "无法解析: ~a" (cadr m)))]
    ;; 自定义错误 (parse-instruction: ... / gnu-parser: ...)
    [(regexp-match #rx"^(?:parse-[^:]+|gnu-parser): (.+)$" raw-msg)
     => (lambda (m) (cadr m))]
    ;; 其他错误保持原样
    [else raw-msg]))

;; If a line came from `.for` expansion (prov = (bindings-alist . template)) and
;; its parse/validation produced an error, append the iteration, the ORIGINAL
;; `${…}` template, and the expanded instruction to the message — so a failure
;; on generated code is fully traceable (how it was written + what it became).
;; Covers both thrown parse errors and validation-result errors uniformly.
(define (augment-error-prov result prov line-number line-text)
  (cond
    [(and prov (parse-result-error? result))
     (define binds
       (string-join (for/list ([b (in-list (car prov))]) (format "~a=~a" (car b) (cdr b))) ", "))
     (define template (cdr prov))
     (define (add-note base)
       (format "~a\n  (.for 展开自第 ~a 行, ~a; 模板: ~a; 展开后: ~a)"
               base line-number binds (string-trim template) (string-trim line-text)))
     (define e (parse-result-parse-error result))
     (define v (parse-result-validation result))
     ;; validation errors display the validation-result message (+ hints);
     ;; read/syntax errors display the parse-error message. Augment both.
     (define v2
       (if (and v (validation-result-error-message v))
           (struct-copy validation-result v
                        [error-message (add-note (validation-result-error-message v))])
           v))
     (parse-result (parse-result-instruction result)
                   (parse-result-srcloc result)
                   v2
                   (parse-error (add-note (parse-error-message e))
                                (parse-error-srcloc e)
                                (parse-error-kind e)))]
    [else result]))

;; ============================================================
;; 构造 parse-results
;; ============================================================

(define (make-parse-results source items)
  (define total (length items))
  (define errors (count parse-result-error? items))
  (parse-results source
                 items
                 total
                 (- total errors)
                 errors))

;; ============================================================
;; 格式化函数
;; ============================================================

;; 格式化位置 "file:line:col"
(define (format-srcloc loc)
  (match loc
    [(srcloc src line col _ _)
     (define src-str
       (cond
         [(not src) "<unknown>"]
         [(path? src) (path->string src)]
         [(symbol? src) (symbol->string src)]
         [else (format "~a" src)]))
     (if (and line col)
         (format "~a:~a:~a" src-str line col)
         src-str)]
    [_ "<unknown>"]))

;; 格式化错误
(define (format-parse-error err)
  (match err
    [(parse-error msg loc kind)
     (format "[~a] ~a: ~a"
             (case kind
               [(syntax) "语法错误"]
               [(read) "读取错误"]
               [(validation) "验证错误"])
             (format-srcloc loc)
             msg)]))

;; 格式化结果摘要
(define (format-parse-results-summary results)
  (match results
    [(parse-results source items total success errors)
     (define src-str
       (cond
         [(path? source) (path->string source)]
         [(symbol? source) (symbol->string source)]
         [else (format "~a" source)]))
     (string-join
      (list (format "解析结果: ~a" src-str)
            (format "  总计: ~a 条指令" total)
            (format "  成功: ~a" success)
            (format "  错误: ~a" errors))
      "\n")]))

;; 格式化所有错误的汇总报告
(define (format-parse-errors-report results)
  (define errors (parse-results-filter-errors results))
  (if (null? errors)
      "无错误"
      (string-join
       (cons (format "发现 ~a 个错误:" (length errors))
             (for/list ([err (in-list errors)]
                        [i (in-naturals 1)])
               (format "  ~a. ~a"
                       i
                       (format-parse-error (parse-result-parse-error err)))))
       "\n")))

;; 检查是否有错误
(define (parse-results-has-errors? results)
  (> (parse-results-error-count results) 0))

;; ============================================================
;; 辅助函数
;; ============================================================

;; 遍历所有解析结果
(define (parse-results-for-each results proc)
  (for-each proc (parse-results-items results)))

;; 过滤成功的解析结果
(define (parse-results-filter-ok results)
  (filter parse-result-ok? (parse-results-items results)))

;; 过滤错误的解析结果
(define (parse-results-filter-errors results)
  (filter parse-result-error? (parse-results-items results)))

;; 过滤指令解析结果 (不包括元语法指令)
(define (parse-results-filter-instructions results)
  (filter parse-result-instruction? (parse-results-items results)))

;; 过滤元语法指令解析结果
(define (parse-results-filter-directives results)
  (filter parse-result-directive? (parse-results-items results)))

;; ============================================================
;; 内部辅助函数
;; ============================================================

;; 从读取异常中提取源位置
;; 注意: exn:fail:read-srclocs 返回的是 Racket 内置的 srcloc 结构
(define (make-read-error-srcloc e source)
  (define read-srclocs (exn:fail:read-srclocs e))
  (if (pair? read-srclocs)
      (let* ([loc (car read-srclocs)]
             [fields (struct->list loc)])
        ;; fields: (source line column position span)
        (match fields
          [(list _ line col pos span)
           (srcloc source line col pos span)]
          [_ (srcloc source #f #f #f #f)]))
      (srcloc source #f #f #f #f)))

;; ------------------------------------------------------------
;; 接口 (docs/design-structure.md §5): parser/component/frontend.rkt 的实现由 driver/wiring.rkt 装上
;; ------------------------------------------------------------
(provide (struct-out parser-frontend-impl)
         current-parser-frontend-impl
         parse-file
         parse-string)
(struct parser-frontend-impl (parse-file parse-string))
(define current-parser-frontend-impl (make-parameter #f))
(define (parser-frontend-impl-of who)
  (or (current-parser-frontend-impl)
      (error who "no implementation installed for ~a (require driver/wiring.rkt)"
             "parser/component/frontend.rkt")))
;; 带关键字的转发: 签名与实现相同 (没给的关键字不传, 缺省值只在实现里); 原先
;; make-keyword-procedure + keyword-apply 收任意参数, 每次调用多一层 (评审 1 R4-6)
(define absent (string->uninterned-symbol "absent"))
;; 给出的关键字 (按关键字序, keyword-apply 要求) 与值
(define (present-keywords . kw+vals)
  (sort (let loop ([l kw+vals])
          (cond [(null? l) '()]
                [(eq? (cadr l) absent) (loop (cddr l))]
                [else (cons (cons (car l) (cadr l)) (loop (cddr l)))]))
        keyword<? #:key car))
(define (parse-file path #:validate? [validate? absent] #:syntax [syntax-mode absent])
  (define kvs (present-keywords '#:validate? validate? '#:syntax syntax-mode))
  (keyword-apply (parser-frontend-impl-parse-file (parser-frontend-impl-of 'parse-file))
                 (map car kvs) (map cdr kvs) (list path)))
(define (parse-string str #:source [source absent] #:validate? [validate? absent] #:syntax [syntax-mode absent])
  (define kvs (present-keywords '#:source source '#:validate? validate? '#:syntax syntax-mode))
  (keyword-apply (parser-frontend-impl-parse-string (parser-frontend-impl-of 'parse-string))
                 (map car kvs) (map cdr kvs) (list str)))
