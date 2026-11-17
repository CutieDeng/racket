#lang racket

;; parser/util/frontend-core.rkt - 由 parser/component/frontend.rkt 拆出的纯定义 (docs/design-structure.md P2b; 评审 2 S-5)
;; 组件 require 本文件并再导出

(require "frontend.rkt"
         "ast.rkt"
         "parser.rkt"
         "gnu-parser.rkt"
         "unroll.rkt"
         "local-refs.rkt"
         (only-in "gnu-writer.rkt" ins->text)
         "../../syntax/util/validator.rkt"
         "../../grammar/util/names.rkt"
         (only-in "../../grammar/util/normalize.rkt" source-instruction last-operand-start)
         "../../grammar/util/store.rkt"
         racket/struct)

(provide parse-instruction-string
         parse-string/impl
         parse-port
         normalize-input-syntax
         parse-sexpr-port
         parse-gnu-port
         parse-single-stx
         parse-ast-item
         parse-instruction-item
         make-line-parse-error)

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
       (architectural-names/labels (current-grammar)
                                   (register-labels (current-grammar) (keyword-labels (current-grammar) item spelling) spelling)))
     (define bad-regs (if validate? (register-names-at-labels (current-grammar) ins) '()))
     (define bad-keyword (and validate? (keyword-names-at-labels ins)))
     (define bad-reserved (and validate? (reserved-names-at-labels ins)))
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
       [bad-reserved
        (parse-result ins
                      (ast-srcloc ins)
                      #f
                      (parse-error (format "标号 ~a: clang 在 ADR/ADRP 之外的标号位置不收这个名字 (拒)" bad-reserved)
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
  ;; 局部槽引用 (local、local.名字; docs/frame-ir-design.md 4.7) 在语法上是 x29: 校验用的文本
  ;; 由换成普通 x29 的指令写出, 不用源行
  (define (plain-operand op)
    (cond [(local-ref? op) (struct-copy ast-reg op [loc no-srcloc])]
          [(ast-mem? op) (struct-copy ast-mem op [base (plain-operand (ast-mem-base op))])]
          [else op]))
  (define local? (and (ast-ins? item)
                      (for/or ([op (in-list (ast-ins-operands item))])
                        (or (local-ref? op) (and (ast-mem? op) (local-ref? (ast-mem-base op)))))))
  (define text*
    (or (and (not local?) text)
        (and validate?
             (with-handlers ([exn:fail? (lambda (e) e)])
               (ins->text (if local?
                              (struct-copy ast-ins item [operands (map plain-operand (ast-ins-operands item))])
                              item)
                          "")))))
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

;; 解析多条指令 (接口 parser/util/frontend.rkt 的 parse-string 的实现)
(define (parse-string/impl str
                           #:source [source 'string]
                           #:validate? [validate? #f]
                           #:syntax [syntax-mode 'sexp])
  (define in (open-input-string str))
  (parse-port in source #:validate? validate? #:syntax syntax-mode))
