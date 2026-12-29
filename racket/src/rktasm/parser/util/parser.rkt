#lang racket

;; 由 parser/component/parser.rkt 拆出的纯定义 (docs/design-structure.md P2b);
;; 组件 require 本文件并再导出

(require "ast.rkt")

;; S 表达式里的数 (评审 3 V-5): 立即数是精确整数或有限的浮点数 (FMOV 一类的浮点立即数), 偏移与
;; 移位/扩展量是精确整数。Racket 的有理数 (3/2)、复数、+inf.0 写不成汇编器认的写法: 原先
;; (fmov d0 3/2) 输出 #3/2 (两个汇编器都拒), 校验按整数除法得 1 而通过; (ldr x0 (x1 17/2))
;; 输出 [x1, #17/2], 汇编器得 8
(define (sexp-immediate n)
  (unless (or (exact-integer? n) (and (flonum? n) (not (nan? n)) (not (infinite? n))))
    (error 'parse-operand "立即数 ~a 不是整数或有限的小数 (有理数写成小数, 如 1.5)" n))
  n)

(define (sexp-integer what n)
  (unless (exact-integer? n)
    (error 'parse-operand "~a ~a 不是整数" what n))
  n)

(provide parse-instruction
         parse-instruction/stx
         syntax->srcloc
         split-mnemonic
         parse-operand
         try-parse-register
         try-parse-register/loc
         parse-register
         parse-immediate
         parse-shift
         parse-extend
         parse-memory
         parse-reglist
         directive-form?
         parse-save-load-args
         parse-extern-attrs)


;; ============================================================
;; Lisp 风格汇编解析器
;; ============================================================
;;
;; 语法设计:
;;   (add x0 x1 x2)              ; 基础算术
;;   (add x0 x1 x2 lsl 3)        ; 带移位 (平铺)
;;   (add x0 x1 w2 sxtw)         ; 带扩展
;;   (ldr x0 (x1 16))            ; 内存 offset
;;   (ldr x0 (x1 16 !))          ; pre-index
;;   (b.eq loop)                 ; 条件分支
;;
;; 高级语法:
;;   p0/m, p.check/z             ; 谓词寄存器 + 模式
;;   z0.B, z.x.B                 ; Z 寄存器 + 元素大小
;;   z0*4, z.x*4                 ; 连续寄存器组
;;   z0*4@2                      ; 组内索引
;;   { z0.B z1.B z2.B }          ; 显式寄存器组

;; 关键字集合
;; 大小写: 助记符、寄存器种类字母与编号、谓词模式 (/m /z)、关键字 (移位、扩展、条件码)
;; 不分大小写, 读成小写的符号; 虚拟寄存器名 (x.Name)、标号与符号名区分大小写
(define shift-keywords '(lsl lsr asr ror msl))
(define extend-keywords '(uxtb uxth uxtw uxtx sxtb sxth sxtw sxtx))
(define cond-keywords '(eq ne cs hs cc lo mi pl vs vc hi ls ge lt gt le al nv))

;; 符号按关键字读: 小写的符号, 不是符号时 #f
(define (keyword-ci x)
  (and (symbol? x) (string->symbol (string-downcase (symbol->string x)))))

;; ============================================================
;; 大小写: 助记符不区分大小写
;; ============================================================

;; 规范化助记符 (转小写)
(define (normalize-mnemonic sym)
  (string->symbol (string-downcase (symbol->string sym))))

;; ============================================================
;; 指令解析
;; ============================================================

;; 从 S-expression 解析 (无位置信息)
(define (parse-instruction sexp)
  (match sexp
    [(cons mnem rest)
     (define-values (base suffix) (split-mnemonic mnem))
     (define operands (parse-operand-list rest))
     (ast-ins base suffix operands no-srcloc)]
    [_
     (error 'parse-instruction "无效的指令格式，期望 (指令名 操作数...)，实际: ~a" sexp)]))

;; 从 syntax 对象解析 (带位置信息)
(define (parse-instruction/stx stx)
  (define sexp (syntax->datum stx))
  (define loc (syntax->srcloc stx))
  (match sexp
    [(cons mnem rest)
     (define-values (base suffix) (split-mnemonic mnem))
     (define operands (parse-operand-list/stx (cdr (syntax->list stx))))
     (ast-ins base suffix operands loc)]
    [_
     (error 'parse-instruction "无效的指令格式，期望 (指令名 操作数...)，实际: ~a" sexp)]))

;; 从 syntax 提取 srcloc
(define (syntax->srcloc stx)
  (srcloc (syntax-source stx)
          (syntax-line stx)
          (syntax-column stx)
          (syntax-position stx)
          (syntax-span stx)))

;; 分离助记符: b.eq -> 'b, 'eq (并规范化大小写)
(define (split-mnemonic mnem)
  (define str (symbol->string mnem))
  ;; 先转小写再匹配条件码
  (define normalized-str (string-downcase str))
  (match (regexp-match #rx"^([^.]+)\\.(eq|ne|cs|hs|cc|lo|mi|pl|vs|vc|hi|ls|ge|lt|gt|le|al|nv)$" normalized-str)
    [(list _ base suffix)
     (values (string->symbol base) (string->symbol suffix))]
    [_ (values (string->symbol normalized-str) #f)]))

;; ============================================================
;; 操作数列表解析
;; ============================================================

(define (parse-operand-list items)
  (match items
    ['() '()]
    ;; shift + amount
    [(cons (? shift-keyword? kw) (cons (? number? amt) rest))
     (cons (ast-shift (keyword-ci kw) #f no-srcloc)
           (cons (ast-imm (sexp-integer "移位/扩展量" amt) no-srcloc)
                 (parse-operand-list rest)))]
    ;; shift only
    [(cons (? shift-keyword? kw) rest)
     (cons (ast-shift (keyword-ci kw) #f no-srcloc)
           (parse-operand-list rest))]
    ;; extend + amount
    [(cons (? extend-keyword? kw) (cons (? number? amt) rest))
     (cons (ast-extend (keyword-ci kw) #f no-srcloc)
           (cons (ast-imm (sexp-integer "移位/扩展量" amt) no-srcloc)
                 (parse-operand-list rest)))]
    ;; extend only
    [(cons (? extend-keyword? kw) rest)
     (cons (ast-extend (keyword-ci kw) #f no-srcloc)
           (parse-operand-list rest))]
    ;; 其他
    [(cons item rest)
     (cons (parse-operand item) (parse-operand-list rest))]))

;; 带位置信息的版本
(define (parse-operand-list/stx stx-list)
  (match stx-list
    ['() '()]
    [(cons stx rest)
     (define datum (syntax->datum stx))
     (define loc (syntax->srcloc stx))
     (match* (datum rest)
       ;; shift + amount
       [((? shift-keyword? kw) (cons amt-stx rest2))
        #:when (number? (syntax->datum amt-stx))
        (cons (ast-shift (keyword-ci kw) #f loc)
              (cons (ast-imm (sexp-integer "移位/扩展量" (syntax->datum amt-stx)) (syntax->srcloc amt-stx))
                    (parse-operand-list/stx rest2)))]
       ;; shift only
       [((? shift-keyword? kw) _)
        (cons (ast-shift (keyword-ci kw) #f loc)
              (parse-operand-list/stx rest))]
       ;; extend + amount
       [((? extend-keyword? kw) (cons amt-stx rest2))
        #:when (number? (syntax->datum amt-stx))
        (cons (ast-extend (keyword-ci kw) #f loc)
              (cons (ast-imm (sexp-integer "移位/扩展量" (syntax->datum amt-stx)) (syntax->srcloc amt-stx))
                    (parse-operand-list/stx rest2)))]
       ;; extend only
       [((? extend-keyword? kw) _)
        (cons (ast-extend (keyword-ci kw) #f loc)
              (parse-operand-list/stx rest))]
       ;; 其他
       [(_ _)
        (cons (parse-operand/stx stx) (parse-operand-list/stx rest))])]))

(define (shift-keyword? x)
  (and (memq (keyword-ci x) shift-keywords) #t))

(define (extend-keyword? x)
  (and (memq (keyword-ci x) extend-keywords) #t))

(define (cond-keyword? x)
  (and (memq (keyword-ci x) cond-keywords) #t))

;; ============================================================
;; 单个操作数解析
;; ============================================================

(define (parse-operand sexp)
  (match sexp
    ;; 显式寄存器组 或 内存
    [(? pair?)
     (cond
       [(reglist-sexp? sexp) (parse-reglist sexp)]
       [(memory-sexp? sexp) (parse-memory sexp)]
       [else (parse-memory sexp)])]  ;; 默认尝试内存
    ;; 立即数
    [(? number? n)
     (ast-imm (sexp-immediate n) no-srcloc)]
    ;; 符号 (可能带 @RELOC 修饰符)
    [(? symbol? sym)
     (or (try-parse-register sym)
         ;; 条件码
         (and (cond-keyword? sym)
              (ast-cond (keyword-ci sym) no-srcloc))
         (parse-label-with-reloc sym no-srcloc))]))

;; 解析可能带 relocation 修饰符的标签
;; 支持: name, name@PAGE, name@PAGEOFF, name@GOTPAGE, name@GOTPAGEOFF
(define (parse-label-with-reloc sym loc)
  (define str (symbol->string sym))
  (define match-result (regexp-match #rx"^(.+)@(PAGE|PAGEOFF|GOTPAGE|GOTPAGEOFF)$" str))
  (cond
    [match-result
     (define name (string->symbol (cadr match-result)))
     (define reloc (string->symbol (caddr match-result)))
     (ast-label name reloc 0 loc)]
    ;; 检查错误的 @ 用法
    [(regexp-match? #rx"@" str)
     (define parts (regexp-match #rx"^(.+)@(.*)$" str))
     (if parts
         (error 'parse-label
                "未知的 relocation 修饰符: @~a (支持: @PAGE, @PAGEOFF, @GOTPAGE, @GOTPAGEOFF)"
                (caddr parts))
         (error 'parse-label "无效的 @ 语法: ~a" sym))]
    [else
     (ast-label sym #f 0 loc)]))

(define (parse-operand/stx stx)
  (define sexp (syntax->datum stx))
  (define loc (syntax->srcloc stx))
  (match sexp
    [(? pair?)
     (cond
       [(reglist-sexp? sexp) (parse-reglist/stx stx)]
       [(memory-sexp? sexp) (parse-memory/stx stx)]
       [else (parse-memory/stx stx)])]
    [(? number? n)
     (ast-imm (sexp-immediate n) loc)]
    [(? symbol? sym)
     (or (try-parse-register/loc sym loc)
         ;; 条件码
         (and (cond-keyword? sym)
              (ast-cond (keyword-ci sym) loc))
         ;; 检查是否看起来像寄存器但解析失败
         (begin
           (let ([str (symbol->string sym)])
             (when (and (regexp-match? #rx"^(?i:[xwzvpbhsdq])\\." str)
                        (not (regexp-match? #rx"@" str)))  ; 排除 reloc 情况
               ;; 提供更具体的错误信息
               (define hint
                 (cond
                   ;; 检查是否是元素后缀问题
                   [(regexp-match #rx"^(?i:[xwzvpbhsdq])\\.[^.]+\\.(.+)$" str)
                    => (lambda (m)
                         (format "无效的元素后缀 '.~a'，有效后缀: B/H/S/D/Q 或 4S/8B/16B 等" (cadr m)))]
                   ;; 其他情况
                   [else "格式应为 'v.name' 或 'v.name.4s'"]))
               (error 'parse-register "无效的虚拟寄存器: ~a (~a)" sym hint)))
           (parse-label-with-reloc sym loc)))]))

;; 判断是否为显式寄存器组
;; 支持单个或多个向量寄存器: {z0.B} 或 {z0.B z1.B}
(define (reglist-sexp? sexp)
  (match sexp
    [(list (? looks-like-vector-reg?) _ ...) #t]
    [_ #f]))

(define (looks-like-vector-reg? sym)
  (and (symbol? sym)
       (let ([str (symbol->string sym)])
         (or (regexp-match? #rx"^(?i:[zv])[0-9]+(\\*[0-9]+)?(@[0-9]+)?\\.[a-zA-Z0-9]+$" str)
             (regexp-match? #rx"^(?i:[zv])\\.[^.\\*@]+(\\*[0-9]+)?(@[0-9]+)?\\.[a-zA-Z0-9]+$" str)))))

;; 判断是否为内存
(define (memory-sexp? sexp)
  (match sexp
    [(list (? looks-like-register?) _ ...) #t]
    [(list '! _ ...) #t]
    [_ #f]))

(define (looks-like-register? sym)
  (and (symbol? sym)
       (let ([str (symbol->string sym)])
         (or (regexp-match? #rx"^(?i:[xwzvpbhsdq])[0-9]" str)
             (regexp-match? #rx"^(?i:[xwzvpbhsdq])\\." str)
             (regexp-match? #px"^local([.][A-Za-z_][A-Za-z0-9_]*)?$" str)
             (member (string-downcase str) '("sp" "wsp" "xzr" "wzr" "xsp"))))))

;; ============================================================
;; 寄存器解析
;; ============================================================

(define (try-parse-register sym)
  (try-parse-register/loc sym no-srcloc))

(define (try-parse-register/loc sym loc)
  (define str (symbol->string sym))
  (or (parse-named-register str loc)
      (parse-physical-register str loc)
      (parse-virtual-register str loc)
      ;; 物理寄存器名不分大小写 (GNU as 与 LLVM 都认 X0、SP、V2.4S、P8/M); 虚拟寄存器
      ;; 的名字区分大小写, 不在此列
      (let ([lower (string-downcase str)])
        (and (not (string=? lower str))
             ;; local、local.名字 只认小写 (LOCAL 仍是普通的符号名)
             (or (let ([r (parse-named-register lower loc)]) (and r (not (local-ref? r)) r))
                 (parse-physical-register lower loc))))))

(define (parse-named-register str loc)
  (match str
    ["sp" (ast-reg 'x 'sp #f #f #f #f loc)]
    ["wsp" (ast-reg 'w 'sp #f #f #f #f loc)]
    ["xsp" (ast-reg 'x 'sp #f #f #f #f loc)]
    ["xzr" (ast-reg 'x 'zr #f #f #f #f loc)]
    ["wzr" (ast-reg 'w 'zr #f #f #f #f loc)]
    ["fp" (ast-reg 'x 29 #f #f #f #f loc)]
    ["lr" (ast-reg 'x 30 #f #f #f #f loc)]
    ;; 局部槽引用 (docs/frame-ir-design.md 4.7): local 是匿名区, local.名字 是 .local 声明的槽
    ["local" (make-local-ref #f loc)]
    [(pregexp #px"^local[.]([A-Za-z_][A-Za-z0-9_]*)$" (list _ name)) (make-local-ref (string->symbol name) loc)]
    [_ #f]))

;; 物理寄存器: x0, z31.B, p7/m, z0*4@2.D, v0.s@0, pn8/z (谓词计数器视图, 与 p8 同一
;; 寄存器; 只有物理写法: 3 位字段只能是 PN8-PN15, 寄存器分配没有这个类)
;; 种类字母与谓词模式不分大小写 (X0、V1.4S、P0/Z), 读成小写; 元素后缀照原文
;; 支持两种 @ 语法:
;;   - z0*4@2.D : 寄存器组内索引 (*group 在 @index 前)
;;   - v0.s@0   : SIMD lane 索引 (.element 在 @index 前)
(define (ci-symbol s) (and s (string->symbol (string-downcase s))))

(define (parse-physical-register str loc)
  ;; 先尝试 .element@index 语法 (SIMD lane 访问)
  (match (regexp-match #rx"^(?i:(pn|[xwzvpbhsdq]))([0-9]+)(\\.([-a-zA-Z0-9]+))(@([0-9]+))?(/(?i:([mz])))?$" str)
    [(list _ kind-s id-s _ elem-s _ index-s _ pred-s)
     (ast-reg (ci-symbol kind-s)
              (string->number id-s)
              #f  ; 无 group-size
              (and index-s (string->number index-s))
              (and elem-s (string->symbol elem-s))
              (ci-symbol pred-s)
              loc)]
    [_
     ;; 再尝试 *group@index.element 语法 (寄存器组)
     (match (regexp-match #rx"^(?i:(pn|[xwzvpbhsdq]))([0-9]+)(\\*([0-9]+))?(@([0-9]+))?(\\.([-a-zA-Z0-9]+))?(/(?i:([mz])))?$" str)
       [(list _ kind-s id-s _ group-s _ index-s _ elem-s _ pred-s)
        (ast-reg (ci-symbol kind-s)
                 (string->number id-s)
                 (and group-s (string->number group-s))
                 (and index-s (string->number index-s))
                 (and elem-s (string->symbol elem-s))
                 (ci-symbol pred-s)
                 loc)]
       [_ #f])]))

;; 虚拟寄存器: x.foo, z.vec*4@2.D, v.name.4s, p.mask/z, v.x.s@0
;; 种类字母与谓词模式不分大小写 (X.foo 即 x.foo); 名字区分大小写 (x.Km 与 x.km 是
;; 两个寄存器)
;; 支持两种 @ 语法:
;;   - z.vec*4@2.D : 寄存器组内索引
;;   - v.x.s@0     : SIMD lane 索引
;; 元素后缀严格匹配: B, H, S, D, Q 及 NEON 排列 (8B, 4S, 16b 等，大小写均可)
;; GPR (x, w) 不允许元素后缀
;; 名字只含字母、数字、下划线: 原先除 . * @ / 外都收, x.n! 成了名为 "n!" 的寄存器,
;; 写回记号 ! 丢了 (评审 1 R3-2)
(define (parse-virtual-register str loc)
  ;; 先尝试 .element@index 语法 (SIMD lane 访问)
  (match (regexp-match #rx"^(?i:([xwzvpbhsdq]))\\.([A-Za-z0-9_]+)(\\.(1?[0-9]?[BHSDQbhsdq]))(@([0-9]+))?(/(?i:([mz])))?$" str)
    [(list _ kind-s name-s _ elem-s _ index-s _ pred-s)
     (ast-reg (ci-symbol kind-s)
              (string->symbol name-s)
              #f  ; 无 group-size
              (and index-s (string->number index-s))
              (and elem-s (string->symbol elem-s))
              (ci-symbol pred-s)
              loc)]
    [_
     ;; 再尝试 *group@index.element 语法 (寄存器组)
     (match (regexp-match #rx"^(?i:([xwzvpbhsdq]))\\.([A-Za-z0-9_]+)(\\*([0-9]+))?(@([0-9]+))?(\\.(1?[0-9]?[BHSDQbhsdq]))?(/(?i:([mz])))?$" str)
       [(list _ kind-s name-s _ group-s _ index-s _ elem-s _ pred-s)
        (ast-reg (ci-symbol kind-s)
                 (string->symbol name-s)
                 (and group-s (string->number group-s))
                 (and index-s (string->number index-s))
                 (and elem-s (string->symbol elem-s))
                 (ci-symbol pred-s)
                 loc)]
       [_ #f])]))

(define (parse-register sym)
  (or (try-parse-register sym)
      (error 'parse-register "invalid register: ~a" sym)))

(define (parse-register/loc sym loc)
  (or (try-parse-register/loc sym loc)
      (error 'parse-register "invalid register: ~a" sym)))

;; ============================================================
;; 简单构造函数
;; ============================================================

(define (parse-immediate n)
  (ast-imm (sexp-immediate n) no-srcloc))

(define (parse-shift kind)
  (ast-shift kind #f no-srcloc))

(define (parse-extend kind)
  (ast-extend kind #f no-srcloc))

;; ============================================================
;; 内存寻址解析
;; ============================================================

(define (parse-memory sexp)
  (parse-memory/loc sexp no-srcloc))

(define (parse-memory/stx stx)
  (parse-memory/loc (syntax->datum stx) (syntax->srcloc stx)))

(define (parse-memory/loc sexp loc)
  (match sexp
    ;; Pre-index: (base offset !)
    [(list base-sym offset-expr '!)
     (ast-mem (parse-register base-sym)
              (parse-offset offset-expr)
              'pre #f #f loc)]
    ;; Pre-index with shift: (base reg shift amount !)
    [(list base-sym reg-sym (? shift-keyword? sk) (? number? (app (lambda (a) (sexp-integer "移位/扩展量" a)) amt)) '!)
     (ast-mem (parse-register base-sym)
              (parse-register reg-sym)
              'pre
              (ast-shift (keyword-ci sk) amt no-srcloc)
              #f loc)]
    ;; Pre-index with extend: (base reg extend !) 或 (base reg extend amount !)
    [(list base-sym reg-sym (? extend-keyword? ek) '!)
     (ast-mem (parse-register base-sym)
              (parse-register reg-sym)
              'pre #f
              (ast-extend (keyword-ci ek) #f no-srcloc) loc)]
    [(list base-sym reg-sym (? extend-keyword? ek) (? number? (app (lambda (a) (sexp-integer "移位/扩展量" a)) amt)) '!)
     (ast-mem (parse-register base-sym)
              (parse-register reg-sym)
              'pre #f
              (ast-extend (keyword-ci ek) amt no-srcloc) loc)]
    ;; Simple: (base)
    [(list base-sym)
     (ast-mem (parse-register base-sym) #f 'offset #f #f loc)]
    ;; Offset: (base offset)
    [(list base-sym offset-expr)
     (ast-mem (parse-register base-sym)
              (parse-offset offset-expr)
              'offset #f #f loc)]
    ;; Register offset with shift: (base reg shift amount)
    [(list base-sym reg-sym (? shift-keyword? sk) (? number? (app (lambda (a) (sexp-integer "移位/扩展量" a)) amt)))
     (ast-mem (parse-register base-sym)
              (parse-register reg-sym)
              'offset
              (ast-shift (keyword-ci sk) amt no-srcloc)
              #f loc)]
    ;; Register offset with extend: (base reg extend) 或 (base reg extend amount)
    [(list base-sym reg-sym (? extend-keyword? ek))
     (ast-mem (parse-register base-sym)
              (parse-register reg-sym)
              'offset #f
              (ast-extend (keyword-ci ek) #f no-srcloc) loc)]
    [(list base-sym reg-sym (? extend-keyword? ek) (? number? (app (lambda (a) (sexp-integer "移位/扩展量" a)) amt)))
     (ast-mem (parse-register base-sym)
              (parse-register reg-sym)
              'offset #f
              (ast-extend (keyword-ci ek) amt no-srcloc) loc)]))

(define (parse-offset sexp)
  (match sexp
    [(? number? n) (ast-imm (sexp-integer "偏移" n) no-srcloc)]
    [(? symbol? sym)
     ;; 优先尝试解析为寄存器，失败则解析为标签
     (or (try-parse-register sym)
         (parse-label-with-reloc sym no-srcloc))]))

;; ============================================================
;; 寄存器组解析
;; ============================================================

(define (parse-reglist sexp)
  (ast-reglist (map parse-register sexp) no-srcloc))

(define (parse-reglist/stx stx)
  (define items (syntax->list stx))
  (define loc (syntax->srcloc stx))
  (ast-reglist
   (for/list ([item (in-list items)])
     (parse-register/loc (syntax->datum item) (syntax->srcloc item)))
   loc))

;; ============================================================
;; 元语法指令解析
;; ============================================================
;;
;; 语法设计:
;;   (: function main)      ; 函数声明开始
;;   (: end-function)       ; 函数结束标记
;;   (: label loop)         ; 标签声明
;;   (: section .text)      ; 节声明
;;   (: align 16)           ; 对齐
;;   (: global main)        ; 全局符号

;; 识别元语法形式: (: kind ...)
(define (directive-form? stx)
  (define datum (syntax->datum stx))
  (match datum
    [(list ': kind rest ...) #t]
    [_ #f]))

;; 解析 save!/load! 参数
;; 语法: reg ... [size-spec]
;; size-spec: N | <= N | *
;; 返回: (values (listof ast-reg) size-spec)
;; size-spec 结构: (list 'exact N) | (list 'at-most N) | (list 'unlimited)
(define (parse-save-load-args args stx)
  (define loc (syntax->srcloc stx))

  ;; 特殊情况: (: save! all) / (: load! all)
  (if (and (= (length args) 1) (eq? (car args) 'all))
      (values 'all (list 'auto))
      ;; 正常情况
      (let ()
        ;; 从末尾识别 size-spec
        (define-values (reg-args size-spec)
          (match (reverse args)
            ;; (: save! ... *)
            [(cons '* rest)
             (values (reverse rest) (list 'unlimited))]
            ;; (: save! ... <= N)
            [(list* n '<= rest) #:when (integer? n)
             (values (reverse rest) (list 'at-most n))]
            ;; (: save! ... N) - 末尾是数字，作为 exact
            [(cons n rest) #:when (integer? n)
             (values (reverse rest) (list 'exact n))]
            ;; 无 size-spec，默认 unlimited
            [_
             (values args (list 'unlimited))]))

        ;; 解析寄存器列表
        (define regs
          (for/list ([arg (in-list reg-args)])
            (unless (symbol? arg)
              (error 'parse-save-load "期望寄存器符号，得到: ~a" arg))
            (define reg-result (try-parse-register/loc arg loc))
            (unless reg-result
              (error 'parse-save-load "无效的寄存器: ~a" arg))
            reg-result))

        (when (null? regs)
          (error 'parse-save-load "save!/load! 需要至少一个寄存器"))

        (values regs size-spec))))

(define (parse-extern-attrs attrs)
  (define kind 'func)
  (define abi-name #f)
  (define noreturn? #f)
  (for ([attr (in-list attrs)])
    (match attr
      [(list 'var) (set! kind 'var)]
      [(list 'noreturn) (set! noreturn? #t)]
      [(list 'func) (set! kind 'func)]
      [(list 'abi name)
       (set! abi-name name)]
      [_ (error 'parse-extern-attrs "无效 extern 属性: ~a" attr)]))
  (when (and noreturn? (eq? kind 'var))
    (error 'parse-extern-attrs "noreturn 只用于函数, 不能与 var 同用"))
  (filter values
          (list kind
                (and noreturn? 'noreturn)
                (and abi-name (list 'abi abi-name)))))

;; ------------------------------------------------------------
;; 接口 (docs/system-design.md §2): parser/component/parser.rkt 实现, driver/wiring.rkt 装进系统
;; ------------------------------------------------------------
(require "../../system/util/interface.rkt")
(provide (struct-out parser-parser-impl)
         parse-directive/stx)
(define-interface parser-parser
  (parse-directive/stx stx))
