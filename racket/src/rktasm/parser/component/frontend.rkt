#lang racket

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

;; 解析单条指令
(define (parse-instruction-string str [source 'string])
  (define in (open-input-string str))
  (port-count-lines! in)
  (with-handlers
    ([exn:fail:read?
      (lambda (e)
        (parse-result #f
                      (make-read-error-srcloc e source)
                      #f
                      (parse-error (exn-message e)
                                   (make-read-error-srcloc e source)
                                   'read)))])
    (define stx (read-syntax source in))
    (if (eof-object? stx)
        (parse-result #f
                      (srcloc source 1 0 1 0)
                      #f
                      (parse-error "空输入" (srcloc source 1 0 1 0) 'read))
        (parse-single-stx stx #f))))

;; 解析多条指令
(define (parse-string str
                      #:source [source 'string]
                      #:validate? [validate? #f]
                      #:syntax [syntax-mode 'sexp])
  (define in (open-input-string str))
  (parse-port in source #:validate? validate? #:syntax syntax-mode))

;; ============================================================
;; 文件解析
;; ============================================================

;; 解析文件
(define (parse-file path #:validate? [validate? #f] #:syntax [syntax-mode 'sexp])
  (call-with-input-file path
    (lambda (in)
      (parse-port in path #:validate? validate? #:syntax syntax-mode))))

;; 从端口解析
(define (parse-port in source #:validate? [validate? #f] #:syntax [syntax-mode 'sexp])
  (port-count-lines! in)
  (case (normalize-input-syntax syntax-mode)
    [(sexp) (parse-sexpr-port in source #:validate? validate?)]
    [(gnu) (parse-gnu-port in source #:validate? validate?)]))

(define (normalize-input-syntax syntax-mode)
  (case syntax-mode
    [(sexp s-expression lisp) 'sexp]
    [(gnu gas) 'gnu]
    [else
     (error 'parse-port "未知输入语法: ~a (可选: sexp, gnu)" syntax-mode)]))

(define (parse-sexpr-port in source #:validate? [validate? #f])
  (let loop ([acc '()])
    (with-handlers
      ([exn:fail:read?
        (lambda (e)
          (define err-result
            (parse-result #f
                          (make-read-error-srcloc e source)
                          #f
                          (parse-error (exn-message e)
                                       (make-read-error-srcloc e source)
                                       'read)))
          ;; 读取错误后继续尝试读取剩余内容
          (loop (cons err-result acc)))])
      (define stx (read-syntax source in))
      (cond
        [(eof-object? stx)
         (make-parse-results source (reverse acc))]
        [else
         (define result (parse-single-stx stx validate?))
         (loop (cons result acc))]))))

(define (parse-gnu-port in source #:validate? [validate? #f])
  (port-count-lines! in)
  ;; Read all numbered lines, then expand compile-time `.for` loops (a true
  ;; no-op for `.for`-free source). Each expanded line keeps its originating
  ;; source line number for diagnostics.
  (define raw-lines
    (let loop ([n 1] [acc '()])
      (define l (read-line in 'any))
      (if (eof-object? l) (reverse acc) (loop (add1 n) (cons (list l n #f) acc)))))
  (define exp-lines-or-err
    (with-handlers ([exn:fail? (lambda (e) e)]) (expand-for-lines raw-lines source)))
  (cond
    [(exn? exp-lines-or-err)
     (define sl (srcloc source 1 0 1 0))
     (make-parse-results
      source
      (list (parse-result #f sl #f
                          (parse-error (exn-message exp-lines-or-err) sl 'syntax))))]
    [else
     (let loop ([ls exp-lines-or-err]
                [state (make-gnu-state)]
                [last-line 1]
                [acc '()])
       (cond
         [(null? ls)
          (define finish-items (finish-gnu-state state source last-line))
          (define finish-results
            (for/list ([item (in-list finish-items)])
              (parse-ast-item item validate?)))
          ;; 数字局部标号、.±N、本函数标号±N 改写成标号 (parser/util/local-refs.rkt)
          (make-parse-results source
                              (resolve-local-references
                               (reverse (append (reverse finish-results) acc))))]
         [else
          (define line-text (caar ls))
          (define line-number (cadr (car ls)))
          (define line-prov (caddr (car ls)))
          (define-values (line-results0 next-state)
            (with-handlers
              ([exn:fail?
                (lambda (e)
                  (values (list (make-line-parse-error source
                                                       line-number
                                                       line-text
                                                       e))
                          state))])
              (define-values (items new-state)
                (parse-gnu-line/state line-text source line-number state))
              ;; 一行一条指令时把源行交给校验 (MRS 语法校验按文本匹配)
              (define text (and (= 1 (length (filter ast-ins? items))) line-text))
              (values (for/list ([item (in-list items)])
                        (parse-ast-item item validate? text))
                      new-state)))
          ;; enrich any error with `.for` provenance (iteration + expanded instr)
          (define line-results
            (if line-prov
                (map (lambda (r) (augment-error-prov r line-prov line-number line-text)) line-results0)
                line-results0))
          (loop (cdr ls)
                next-state
                line-number
                (append (reverse line-results) acc))]))]))

;; ============================================================
;; 单条指令解析
;; ============================================================

(define (parse-single-stx stx validate?)
  (with-handlers
    ([exn:fail?
      (lambda (e)
        (parse-result #f
                      (syntax->srcloc stx)
                      #f
                      (parse-error (clean-parse-message (exn-message e))
                                   (syntax->srcloc stx)
                                   'syntax)))])
    ;; 判断是指令还是元语法指令
    (parse-ast-item
     (if (directive-form? stx)
         (parse-directive/stx stx)
         (parse-instruction/stx stx))
     validate?)))

(define (parse-ast-item item validate? [text #f])
  (cond
    [(ast-directive? item)
     ;; 元语法指令 - 不进行指令级验证
     (parse-result item (ast-srcloc item) #f #f)]
    [(ast-ins? item)
     ;; 标号取条件、移位、扩展名 (b lsl): 改回标号, 名字按源行的写法 (grammar/util/names.rkt)
     (define spelling
       (match (and text (source-instruction text))
         [(cons _ ops) (string-trim (substring ops (last-operand-start ops)))]
         [_ #f]))
     (define-values (ins bad-labels)
       (architectural-names/labels (current-grammar) (keyword-labels (current-grammar) item spelling)))
     (define bad-regs (if validate? (register-names-at-labels (current-grammar) ins) '()))
     (define bad-keyword (and validate? (keyword-names-at-labels ins)))
     (cond
       [(and validate? (pair? bad-labels))
        (parse-result ins
                      (ast-srcloc ins)
                      #f
                      (parse-error (format "寄存器位置上是符号 ~a (不是寄存器名)"
                                           (string-join (map ~a bad-labels) ", "))
                                   (ast-srcloc ins)
                                   'validation))]
       [(pair? bad-regs)
        (parse-result ins
                      (ast-srcloc ins)
                      #f
                      (parse-error (format "标号位置上是寄存器名 ~a (标号不能取寄存器名; clang 拒)"
                                           (string-join bad-regs ", "))
                                   (ast-srcloc ins)
                                   'validation))]
       [bad-keyword
        (parse-result ins
                      (ast-srcloc ins)
                      #f
                      (parse-error (format "标号 ~a 是移位/扩展名: clang 在这个位置把它读成移位/扩展 (拒)"
                                           bad-keyword)
                                   (ast-srcloc ins)
                                   'validation))]
       [else (parse-instruction-item ins validate? text)])]
    [else
     (error 'parse-ast-item "期待 AST 指令或元语法指令，得到: ~a" item)]))

;; 指令: 架构名已按 MRS 匹配改写 (grammar/util/names.rkt)
;; text 是源行 (GNU 前端); S 表达式输入没有源行, 写成 GNU 文本 (gnu-writer.rkt) 再按 MRS
;; 校验 (评审 2 V-4, 用户定 A: 原先走旧校验器, (fmov d0 0.1)、(ldp x0 x0 (x1))、
;; (stxr w0 x0 (x1))、(ptrue p0.s 32) 全收, 两个汇编器都拒)
(define (parse-instruction-item item validate? text)
  (define text*
    (or text
        (and validate?
             (with-handlers ([exn:fail? (lambda (e) e)])
               (ins->text item "")))))
  (define validation
    (and validate?
         (if (exn? text*)
             (validation-result #f 'layer1 (ast-ins-mnemonic item) #f '() '()
                                (format "写不成 GNU 汇编文本: ~a" (exn-message text*)) '())
             (validate-instruction/text item text*))))
  (define has-validation-error?
    (and validation (validation-error? validation)))
  (if has-validation-error?
      (parse-result item
                    (ast-srcloc item)
                    validation
                    (parse-error (validation-result-error-message validation)
                                 (ast-srcloc item)
                                 'validation))
      (parse-result item (ast-srcloc item) validation #f)))

(define (make-line-parse-error source line-number line-text e)
  (define err-loc (srcloc source line-number 0 #f (string-length line-text)))
  (define message (clean-parse-message (exn-message e)))
  (parse-result #f
                err-loc
                #f
                (parse-error (if (and (not (exn:fail:gnu-input? e)) (mrs-accepts-line? line-text))
                                 (string-append message " (按 MRS 汇编语法合法; rktasm 的解析器尚不支持此写法)")
                                 message)
                             err-loc
                             'syntax)))

;; 统一汇报错误 (输出到当前输出端口)
(define (report-parse-errors results [port (current-output-port)])
  (when (parse-results-has-errors? results)
    (displayln (format-parse-errors-report results) port))
  (parse-results-has-errors? results))

;; 接口的实现 (docs/design-structure.md §5; driver/wiring.rkt 装上)
(provide parser-frontend-implementation)
(define parser-frontend-implementation
  (parser-frontend-impl parse-file parse-string))
