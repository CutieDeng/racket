#lang racket

(require "../util/parser.rkt")   ; 纯定义 (P2b)

(require "../util/ast.rkt")

(provide parse-instruction
         parse-operand
         parse-register
         parse-immediate
         parse-shift
         parse-extend
         parse-memory
         parse-reglist
         split-mnemonic
         try-parse-register
         ;; 用于带位置信息的解析
         parse-instruction/stx
         syntax->srcloc
         ;; 元语法指令解析
         directive-form?
         parse-directive/stx)

;; 解析函数属性列表
;; 输入: ((abi aapcs64) (leaf) ...)
;; 输出: hash[symbol -> any]
(define (parse-function-attrs attrs)
  (for/hash ([attr (in-list attrs)])
    (match attr
      [(list 'noinline)
       ;; 语法预留：尚无语义。显式告警，避免"写了以为生效"
       (eprintf "parser: 警告: (noinline) 未实现，已忽略\n")
       (values 'noinline #t)]
      [(list key value) (values key value)]
      [(list key) (values key #t)]  ; 无值属性视为 #t
      [_ (error 'parse-function-attrs "无效属性: ~a" attr)])))

;; 解析元语法指令
(define (parse-directive/stx stx)
  (define datum (syntax->datum stx))
  (define loc (syntax->srcloc stx))
  (match datum
    ;; 函数声明：(: function name (attr ...) ...)
    [(list ': 'function name attrs ...)
     #:when (symbol? name)
     (define attr-hash (parse-function-attrs attrs))
     (ast-directive 'function name attr-hash loc)]
    ;; 局部槽: (: local 名字 字节数 [对齐])
    [(list ': 'local (? symbol? name) (? exact-integer? bytes))
     (ast-directive 'local name (list bytes #f) loc)]
    [(list ': 'local (? symbol? name) (? exact-integer? bytes) (? exact-integer? align))
     (ast-directive 'local name (list bytes align) loc)]
    [(list ': 'end-function)
     (ast-directive 'end-function #f '() loc)]
    [(list ': 'label name)
     (ast-directive 'label name '() loc)]
    [(list ': 'section name)
     (ast-directive 'section name '() loc)]
    [(list ': 'align n)
     (ast-directive 'align #f (list n) loc)]
    [(list ': 'global name)
     (ast-directive 'global name '() loc)]
    [(list ': 'extern name attrs ...)
     #:when (symbol? name)
     (ast-directive 'extern name (parse-extern-attrs attrs) loc)]
    ;; save!/load! 指令
    ;; 语法: (: save! reg ... [size-spec])
    ;;       (: load! reg ... [size-spec])
    ;; size-spec: N | <= N | *
    [(list ': 'save! args ...)
     (define-values (regs size-spec) (parse-save-load-args args stx))
     (ast-directive 'save! #f (list regs size-spec) loc)]
    [(list ': 'load! args ...)
     (define-values (regs size-spec) (parse-save-load-args args stx))
     (ast-directive 'load! #f (list regs size-spec) loc)]
    ;; 内联调用指令
    ;; 语法: (: inline function-name)
    [(list ': 'inline target)
     #:when (symbol? target)
     (ast-directive 'inline target '() loc)]
    ;; 弱 mov 指令 (合并提示)
    ;; 语法: (: = dst src)
    ;; 若 dst 和 src 分配到同一寄存器则不生成指令，否则生成 mov
    [(list ': '= dst src)
     (define dst-reg (try-parse-register/loc dst loc))
     (define src-reg (try-parse-register/loc src loc))
     (unless (and dst-reg src-reg)
       (error 'parse-directive "弱 mov 需要两个寄存器: ~a ~a" dst src))
     (ast-directive 'weak-mov #f (list dst-reg src-reg) loc)]
    [_ (error 'parse-directive "未知指令: ~a" datum)]))

;; 接口的实现 (docs/system-design.md §2.2; driver/wiring.rkt 组装); 组件没有配置与状态
(provide make-parser-parser-implementation)
(define (make-parser-parser-implementation)
  (parser-parser-impl parse-directive/stx))
