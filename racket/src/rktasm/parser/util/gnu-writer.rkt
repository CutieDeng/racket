#lang racket/base

;; 由 parser/component/gnu-writer.rkt 拆出的纯定义 (docs/design-structure.md P2b);
;; 组件 require 本文件并再导出

(require racket/match
         racket/list
         racket/string
         "ast.rkt"
         "frontend.rkt")

(provide rx
         rw
         rv
         rq
         rd
         rs-reg
         xzr
         wzr
         rsp
         im
         lab
         sh
         ext
         cnd
         mem
         mem-pre
         mem-post
         regs
         ins
         lbl
         doc
         rem
         blank
         fn-begin
         fn-end
         save-all
         restore-all
         save-regs
         restore-regs
         ctx-decl
         ast-strip-loc
         gnu-line->lines
         flatten-lines
         program-ast-items
         ins->text)


;; ============================================================
;; 操作数构造器
;; ============================================================

;; 寄存器: id 为 symbol → 虚拟 (x.name), 为 number → 物理 (x4)。
;; element 接受 symbol 或 string ("4s"/"2d"/"16b" 以数字开头, string 更顺手)。
(define (make-reg kind id [element #f])
  (ast-reg kind id #f #f
           (and element
                (if (string? element) (string->symbol element) element))
           #f no-srcloc))

(define (rx id) (make-reg 'x id))
(define (rw id) (make-reg 'w id))
(define (rv id [element #f]) (make-reg 'v id element))
(define (rq id) (make-reg 'q id))
(define (rd id) (make-reg 'd id))
(define (rs-reg id) (make-reg 's id))

(define xzr (ast-reg 'x 'zr #f #f #f #f no-srcloc))
(define wzr (ast-reg 'w 'zr #f #f #f #f no-srcloc))
(define rsp (ast-reg 'x 'sp #f #f #f #f no-srcloc))

(define (im v)
  (unless (exact-integer? v)
    (error 'gnu-writer "immediate must be an exact integer: ~a" v))
  (ast-imm v no-srcloc))

(define (lab name)
  (ast-label (if (string? name) (string->symbol name) name) #f 0 no-srcloc))

(define (sh kind [amount #f])
  (unless (memq kind '(lsl lsr asr ror msl))
    (error 'gnu-writer "unknown shift kind: ~a" kind))
  (ast-shift kind amount no-srcloc))

(define (ext kind [amount #f])
  (unless (memq kind '(uxtb uxth uxtw uxtx sxtb sxth sxtw sxtx))
    (error 'gnu-writer "unknown extend kind: ~a" kind))
  (ast-extend kind amount no-srcloc))

(define (cnd code)
  (unless (memq code '(eq ne cs hs cc lo mi pl vs vc hi ls ge lt gt le al nv))
    (error 'gnu-writer "unknown condition code: ~a" code))
  (ast-cond code no-srcloc))

;; [base], [base, #off], [base, xoff]
(define (mem base [offset #f])
  (ast-mem base (normalize-mem-offset offset) 'offset #f #f no-srcloc))

;; [base, #off]!
(define (mem-pre base offset)
  (ast-mem base (normalize-mem-offset offset) 'pre #f #f no-srcloc))

;; [base], #off
(define (mem-post base offset)
  (ast-mem base (normalize-mem-offset offset) 'post #f #f no-srcloc))

(define (normalize-mem-offset offset)
  (cond
    [(not offset) #f]
    [(exact-integer? offset) (ast-imm offset no-srcloc)]
    ;; 标号偏移 ([x0, :lo12:tbl]; 评审 3 F-18: 原先报 bad memory offset)
    [(or (ast-imm? offset) (ast-reg? offset) (ast-label? offset)) offset]
    [else (error 'gnu-writer "bad memory offset: ~a" offset)]))

;; { r1, r2, ... }
(define (regs . rs)
  (when (null? rs)
    (error 'gnu-writer "register list cannot be empty"))
  (for ([r (in-list rs)])
    (unless (ast-reg? r)
      (error 'gnu-writer "register list element must be a register: ~a" r)))
  (ast-reglist rs no-srcloc))

;; ============================================================
;; 行构造器
;; ============================================================

;; 注释与空行是纯排版行, 不参与回读比对
(struct gw-comment (kind text) #:transparent)   ; kind: 'doc (;;) | 'line (//)
(struct gw-blank () #:transparent)

;; 指令位置的带量 shift/extend 拆成两个操作数 (ast-shift kind #f) + (ast-imm n),
;; 与 gnu-parser 的表示一致 (见 ast.rkt: "普通指令中 amount 作为独立 ast-imm
;; 跟随"; 内存寻址内 amount 才存在 shift/extend 字段里)。
(define (split-shift-amount op)
  (match op
    [(ast-shift kind (? values amount) _)
     (list (ast-shift kind #f no-srcloc) (ast-imm amount no-srcloc))]
    [(ast-extend kind (? values amount) _)
     (list (ast-extend kind #f no-srcloc) (ast-imm amount no-srcloc))]
    [_ (list op)]))

(define (ins mnemonic #:suffix [suffix #f] . operands)
  (unless (symbol? mnemonic)
    (error 'gnu-writer "mnemonic must be a symbol: ~a" mnemonic))
  (ast-ins mnemonic suffix (append-map split-shift-amount operands) no-srcloc))

(define (lbl name)
  (ast-directive 'label
                 (if (string? name) (string->symbol name) name)
                 '() no-srcloc))

(define (doc . texts) (map (lambda (t) (gw-comment 'doc t)) texts))
(define (rem text) (gw-comment 'line text))
(define blank (gw-blank))

;; .function NAME [export] ( [context c ...,] in: ..., out: ..., inout: ... )
;; params: (listof (list 'in|'out|'inout ast-reg)), 顺序即签名顺序。
(define (fn-begin name
                  #:export? [export? #f]
                  #:in [in-regs '()]
                  #:out [out-regs '()]
                  #:inout [inout-regs '()]
                  #:params [params* #f]
                  #:contexts [contexts '()])
  (define params
    (or params*
        (append (map (lambda (r) (list 'in r)) in-regs)
                (map (lambda (r) (list 'out r)) out-regs)
                (map (lambda (r) (list 'inout r)) inout-regs))))
  (for ([p (in-list params)])
    (match p
      [(list (or 'in 'out 'inout) (? ast-reg? r))
       (unless (symbol? (ast-reg-id r))
         (error 'gnu-writer ".function parameter must be virtual: ~a" (ast->string r)))]
      [_ (error 'gnu-writer "bad .function parameter: ~a" p)]))
  (define attrs0 (hash 'function-params params))
  (define attrs1 (if export? (hash-set attrs0 'export #t) attrs0))
  (define attrs (if (null? contexts) attrs1 (hash-set attrs1 'contexts contexts)))
  (ast-directive 'function
                 (if (string? name) (string->symbol name) name)
                 attrs no-srcloc))

(define (fn-end) (ast-directive 'end-function #f '() no-srcloc))

(define (save-all)    (ast-directive 'save! #f (list 'all (list 'auto)) no-srcloc))
(define (restore-all) (ast-directive 'load! #f (list 'all (list 'auto)) no-srcloc))
(define (save-regs . rs)    (ast-directive 'save! #f (list rs (list 'unlimited)) no-srcloc))
(define (restore-regs . rs) (ast-directive 'load! #f (list rs (list 'unlimited)) no-srcloc))

;; .context NAME (scope S) field=reg ...
;; fields: (listof (cons field-symbol phys-ast-reg)), 声明序即渲染序。
(define (ctx-decl name fields #:scope [scope 'library])
  (unless (memq scope '(library process signal))
    (error 'gnu-writer ".context scope must be library/process/signal: ~a" scope))
  (for ([f (in-list fields)])
    (match f
      [(cons (? symbol?) (? ast-reg? r))
       (unless (number? (ast-reg-id r))
         (error 'gnu-writer ".context field ~a must map to a physical register" (car f)))]
      [_ (error 'gnu-writer "bad .context field: ~a" f)]))
  (ast-directive 'context
                 (if (string? name) (string->symbol name) name)
                 (list scope fields) no-srcloc))

;; ============================================================
;; srcloc 剥离 (结构比较用)
;; ============================================================

(define (ast-strip-loc x)
  (match x
    ;; 局部槽引用的槽记在 loc 里 (frame-note 'local): 只剥位置, 留下槽
    [(? local-ref? r) (make-local-ref (frame-note-depth (ast-reg-loc r)) no-srcloc)]
    [(ast-reg k i g ix e p _) (ast-reg k i g ix e p no-srcloc)]
    [(ast-imm v _) (ast-imm v no-srcloc)]
    [(ast-label n r a _) (ast-label n r a no-srcloc)]
    [(ast-pool v _) (ast-pool (if (ast-label? v) (ast-strip-loc v) v) no-srcloc)]
    [(ast-name n _) (ast-name n no-srcloc)]
    [(ast-form ps _) (ast-form (for/list ([x (in-list ps)]) (if (string? x) x (ast-strip-loc x))) no-srcloc)]
    [(ast-shift k a _) (ast-shift k a no-srcloc)]
    [(ast-extend k a _) (ast-extend k a no-srcloc)]
    [(ast-cond c _) (ast-cond c no-srcloc)]
    [(ast-mem b o m s e _)
     (ast-mem (ast-strip-loc b)
              (and o (ast-strip-loc o))
              m
              (and s (ast-strip-loc s))
              (and e (ast-strip-loc e))
              no-srcloc)]
    [(ast-reglist rs _) (ast-reglist (map ast-strip-loc rs) no-srcloc)]
    [(ast-ins m s ops _) (ast-ins m s (map ast-strip-loc ops) no-srcloc)]
    [(ast-directive k n args _)
     (ast-directive k n (ast-strip-loc args) no-srcloc)]
    [(? hash?)
     (for/hash ([(k v) (in-hash x)]) (values k (ast-strip-loc v)))]
    [(? list?) (map ast-strip-loc x)]
    [(cons a d) (cons (ast-strip-loc a) (ast-strip-loc d))]
    [_ x]))

;; ============================================================
;; 渲染: 操作数
;; ============================================================

;; 下标写成 v1.s[1] (gnu-parser 读回同一个 AST; 评审 1 R3-10: 原先遇到下标就报错)。
;; 寄存器组 (*n) 不是 GNU 写法, 仍报错
;; 组里选一个 (z0*4@2) 写成那一个寄存器; 整组 (z0*4) 写成区间, 由 operand->text 加花括号
(define (reg->text r0)
  (define r (ast-reg-group-member r0))
  (match-define (ast-reg kind id group-size index element pred-mode _) r)
  (cond
    [(and group-size (not index) (exact-integer? id))
     (string-append (reg->text/no-index (struct-copy ast-reg r [group-size #f]))
                    (if (> group-size 1)
                        (string-append " - " (reg->text/no-index (struct-copy ast-reg r [id (+ id group-size -1)] [group-size #f] [pred-mode #f])))
                        ""))]
    [group-size
     (error 'gnu-writer "virtual register group not supported by writer: ~a" (ast->string r))]
    [else
     (string-append (reg->text/no-index (struct-copy ast-reg r [index #f]))
                    (if index (format "[~a]" index) ""))]))

(define (reg->text/no-index r)
  (match-define (ast-reg kind id group-size index element pred-mode _) r)
  (define prefix (symbol->string kind))
  (define base
    (match id
      ['sp (if (eq? kind 'x) "sp" "wsp")]
      ['zr (if (eq? kind 'x) "xzr" "wzr")]
      ;; 局部槽引用 (解析出来、还没排槽的): local、local.名字
      [_ #:when (and (local-ref? r) (not (exact-integer? (frame-note-depth (ast-reg-loc r)))))
         (let ([slot (frame-note-depth (ast-reg-loc r))]) (if slot (format "local.~a" slot) "local"))]
      [(? symbol? name) (string-append prefix "." (symbol->string name))]
      [(? number? n) (string-append prefix (number->string n))]))
  (define with-elem
    (if element (string-append base "." (symbol->string element)) base))
  (if pred-mode
      (string-append with-elem "/" (symbol->string pred-mode))
      with-elem))

(define (operand->text op)
  (match op
    [(ast-reg _ _ (? exact-integer?) #f _ _ _) (format "{ ~a }" (reg->text op))]
    [(? ast-reg?) (reg->text op)]
    [(ast-imm v _) (string-append "#" (number->string v))]
    [(ast-label name reloc addend _)
     (check-writable-label name)
     (string-append (gnu-relocation-prefix reloc) (label-name->text name) (addend-suffix addend))]
    [(ast-pool v _) (string-append "=" (if (ast-label? v) (operand->text v) (number->string v)))]
    [(ast-name name _) (format "~a" name)]
    [(ast-form pieces _)
     (apply string-append (for/list ([x (in-list pieces)]) (if (string? x) x (reg->text x))))]
    [(ast-shift kind amount _)
     (if amount
         (format "~a #~a" kind amount)
         (symbol->string kind))]
    [(ast-extend kind amount _)
     (if amount
         (format "~a #~a" kind amount)
         (symbol->string kind))]
    [(ast-cond code _) (symbol->string code)]
    [(ast-mem base offset index-mode shift extend _)
     (define inner
       (string-join
        (filter values
                (list (reg->text base)
                      (and offset (operand->text offset))
                      (and shift (operand->text shift))
                      (and extend (operand->text extend))))
        ", "))
     (case index-mode
       [(offset) (format "[~a]" inner)]
       [(pre) (format "[~a]!" inner)]
       [(post) (format "[~a], ~a"
                       (reg->text base)
                       (operand->text offset))]
       [else (error 'gnu-writer "unsupported memory index mode: ~a" index-mode)])]
    ;; 列表的公共下标写在列表后: { v0.s, v1.s }[1]
    [(ast-reglist rs _)
     (define idx (and (pair? rs) (ast-reg-index (car rs))
                      (for/and ([r (in-list rs)]) (equal? (ast-reg-index r) (ast-reg-index (car rs))))
                      (ast-reg-index (car rs))))
     (define body (string-join (for/list ([r (in-list rs)])
                                 (reg->text (if idx (struct-copy ast-reg r [index #f]) r)))
                               ", "))
     (if idx (format "{ ~a }[~a]" body idx) (format "{ ~a }" body))]
    [_ (error 'gnu-writer "unsupported operand: ~a" op)]))

;; ============================================================
;; 渲染: 指令与指示
;; ============================================================

;; 操作数连接规则与 codegen/emit.rkt 一致: shift/extend 之后的操作数
;; 用空格连接 (movk x1, #5, lsl #16 中 lsl 与 #16), 其余用 ", "。
(define (ins->text i indent)
  (match-define (ast-ins mnem suffix operands _) i)
  (define head
    (if suffix
        (format "~a~a.~a" indent mnem suffix)
        (format "~a~a" indent mnem)))
  (if (null? operands)
      head
      (string-append
       head " "
       (let loop ([ops operands] [prev #f] [acc '()])
         (match ops
           ['() (apply string-append (reverse acc))]
           [(cons op rest)
            (define sep
              (cond [(null? acc) ""]
                    [(or (ast-shift? prev) (ast-extend? prev)) " "]
                    [else ", "]))
            (loop rest op (cons (string-append sep (operand->text op)) acc))])))))

;; 参数列表 → "in: x.r, x.a, out: x.q" (模式变化处标注模式)
(define (params->text params)
  (let loop ([ps params] [mode #f] [acc '()])
    (match ps
      ['() (string-join (reverse acc) ", ")]
      [(cons (list m r) rest)
       (define piece
         (if (eq? m mode)
             (reg->text r)
             (format "~a: ~a" m (reg->text r))))
       (loop rest m (cons piece acc))])))

;; context-regs、context-fields、file-context-regs 由 apply-contexts 从 .context 声明推出
;; (字段占用的寄存器), 不写回
(define supported-function-attrs '(function-params export contexts context-regs context-fields file-context-regs
                                                   align abi profile frame spill))

;; 合成标号写不回: 解析时数字局部标号 (1: / 1b / 1f)、.±N、标号±N 已换成 __asmp_ 开头的
;; 标号, 原写法丢了; 写出合成名读回时被拒 (保留名)。原先只在读回检查里报 "保留名" (评审 2 F-12)
;; 操作数里的标号名: GNU 符号字符 ([A-Za-z0-9_.$], 不以数字开头) 之外的加引号, 否则 GNU 解析器
;; 把 math.add-one 读成表达式 math.add - one (评审 3 F-11: a09193fb6e 起 S 表达式按这段文本校验,
;; (bl math.add-one) 被拒; 输出一直加引号)
;; 名字读回会成别的东西时也加引号: 寄存器名 (x0、b1、z3.d)、条件、移位与扩展关键字 (评审 3 F-18:
;; 原先 bl x0 读回成寄存器, 报 "reparse mismatch")。. 与数字标号形状的名字加引号也分不开 (gnu-parser
;; 对带引号的 "." "1f" 报错), 写之前报
(define reserved-label-name-rx
  (pregexp (string-append "^(?i:(?:[xwbhsdqvz][0-9]+|p[0-9]+|pn[0-9]+|sp|wsp|xzr|wzr|fp|lr)(?:[.].*)?"
                          "|eq|ne|cs|hs|cc|lo|mi|pl|vs|vc|hi|ls|ge|lt|gt|le|al|nv"
                          "|lsl|lsr|asr|ror|msl|[su]xt[bhwx]|mul)$")))

(define (label-name->text name)
  (define s (format "~a" name))
  (cond
    ;; S 表达式的 :lo12:sym 一类: 重定位写在名字里, 前缀原样, 符号照下面的规则
    [(regexp-match #px"^(:[a-z0-9_]+:)(.+)$" s)
     => (lambda (m) (string-append (cadr m) (label-name->text (caddr m))))]
    [(regexp-match? #px"^(?:[.]|[0-9]+[fb]?)$" s)
     (error 'gnu-writer "标号名 ~a 写成 GNU 文本是本条位置或数字标号 (前端改写成合成标号), 写不回; 生成器请用具名标号" s)]
    [(regexp-match? reserved-label-name-rx s) (string-append "\"" s "\"")]
    [(regexp-match? #px"^[A-Za-z_.$][A-Za-z0-9_.$]*$" s) s]
    [(regexp-match? #rx"[\"\\\n]" s)
     (error 'gnu-writer "标号名 ~s 含引号、反斜杠或换行, 写不成 GNU 的带引号符号" s)]
    [else (string-append "\"" s "\"")]))

(define (check-writable-label name)
  (when (synthetic-name? name)
    (error 'gnu-writer
           "合成标号 ~a 写不回源码 (数字局部标号、.±N、标号±N 在解析时换成了它); 生成器请用具名标号"
           name)))

(define (directive->lines d indent)
  (match d
    [(ast-directive 'function name attrs _)
     (for ([k (in-hash-keys attrs)])
       (unless (memq k supported-function-attrs)
         (error 'gnu-writer ".function attribute not supported by writer: ~a" k)))
     (when (hash-ref attrs 'align #f)
       (error 'gnu-writer ".function align attribute not supported by writer"))
     (define export? (hash-ref attrs 'export #f))
     (define contexts (hash-ref attrs 'contexts '()))
     (define params (hash-ref attrs 'function-params '()))
     ;; abi=、profile= (评审 3 F-18: 原先报 attribute not supported)
     (define attr-text
       (string-append* (for/list ([k (in-list '(abi profile frame spill))] #:when (hash-ref attrs k #f))
                         (format " ~a=~a" k (hash-ref attrs k)))))
     (define head (format ".function ~a~a~a" name (if export? " export" "") attr-text))
     ;; 没有签名 (.asmp.function、普通 GNU 函数) 写成 .asmp.function; 写成 .function NAME ()
     ;; 读回是空签名, ret 不再读返回寄存器 (docs/abi-contract.md §6; 评审 2 F-12 时发现)
     (define unsigned? (not (hash-has-key? attrs 'function-params)))
     (when (and unsigned? (pair? contexts))
       (error 'gnu-writer "没有签名的函数 ~a 带上下文, writer 不支持 (.function 的签名里写 context)" name))
     (define ctx-part
       (and (not (null? contexts))
            (format "context ~a"
                    (string-join (map symbol->string contexts) " "))))
     (cond
       [unsigned? (list (format ".asmp.function ~a~a~a" name attr-text (if export? " export" "")))]
       ;; 语料风格 1: 无参数 → 单行 (上下文内核)
       [(null? params)
        (if ctx-part
            (list (format "~a (~a)" head ctx-part))
            (list (format "~a ()" head)))]
       ;; 语料风格 2: 有参数、无上下文 → 三行头 (导出内核)
       [(null? contexts)
        (list (format "~a (" head)
              (format "~a~a" indent (params->text params))
              ")")]
       ;; 一般式: 单行
       [else
        (list (format "~a ( ~a, ~a )" head ctx-part (params->text params)))])]
    [(ast-directive 'end-function _ _ _) (list ".end")]
    [(ast-directive 'label name _ _) (check-writable-label name) (list (format "~a:" name))]
    [(ast-directive (and kind (or 'save! 'load!)) _ (list spec _) _)
     (define word (if (eq? kind 'save!) ".save" ".restore"))
     (define arg
       (match spec
         ['all "all"]
         [(? list? rs) (string-join (map reg->text rs) ", ")]
         [_ (error 'gnu-writer "bad ~a spec: ~a" word spec)]))
     (list (format "~a~a ~a" indent word arg))]
    [(ast-directive 'context name (list scope fields) _)
     (list (format ".context ~a (scope ~a) ~a"
                   name scope
                   (string-join
                    (for/list ([f (in-list fields)])
                      (format "~a=~a" (car f) (reg->text (cdr f))))
                    " ")))]
    ;; M3 frame directives (see parser/gnu-parser.rkt parse-frame/alloca-directive)
    [(ast-directive 'frame _ (list local-bytes) _)
     (list (format "~a.frame ~a" indent local-bytes))]
    [(ast-directive 'alloca _ (list reg shift) _)
     (list (format "~a.alloca ~a, ~a" indent (reg->text reg) shift))]
    [(ast-directive 'local name (list bytes align) _)
     (list (if align
               (format "~a.local ~a, ~a, ~a" indent name bytes align)
               (format "~a.local ~a, ~a" indent name bytes)))]
    ;; .align / .p2align (parser folds both to 'align; body alignment before hot loops)
    [(ast-directive 'align _ (list n) _)
     (list (format "~a.align ~a" indent n))]
    [(ast-directive kind _ _ _)
     (error 'gnu-writer "directive not supported by writer: .~a" kind)]))

;; 单个"行值" → (listof string)。string 直接透传 (逃生舱, 仍受回读校验)。
(define (gnu-line->lines line indent)
  (match line
    [(? string?) (list line)]
    [(gw-blank) (list "")]
    [(gw-comment 'doc text) (list (format ";; ~a" text))]
    [(gw-comment 'line text) (list (format "~a// ~a" indent text))]
    [(? ast-ins?) (list (ins->text line indent))]
    [(? ast-directive?) (directive->lines line indent)]
    [_ (error 'gnu-writer "unsupported program line: ~a" line)]))

;; ============================================================
;; 程序序列化 + 回读自校验
;; ============================================================

;; lines 可嵌套列表 (doc 返回列表), 先展平。
(define (flatten-lines lines)
  (for/fold ([acc '()] #:result (reverse acc))
            ([l (in-list lines)])
    (if (list? l)
        (append (reverse (flatten-lines l)) acc)
        (cons l acc))))

(define (program-ast-items lines)
  (filter (lambda (l) (or (ast-ins? l) (ast-directive? l)))
          lines))

;; ------------------------------------------------------------
;; 以下由 parser/component/gnu-writer.rkt 移来的纯定义 (评审 2 S-5)
(provide check-program
         gnu-program->string
         parse-gnu-file->items)

;; 回读校验: 序列化文本 → gnu-parser → 与构造的 AST 逐条比对 (忽略 srcloc)。
;; 纯文本行 (逃生舱 string) 也会被解析并计入回读侧, 因此构造侧无法预期它们;
;; 含 string 行的程序跳过逐条比对, 只做"可解析"校验。
(define (check-program lines text)
  (define results (parse-string text #:source 'gnu-writer #:syntax 'gnu))
  (when (parse-results-has-errors? results)
    (error 'gnu-writer
           "serialized program does not reparse:\n~a"
           (format-parse-errors-report results)))
  (define has-raw? (ormap string? lines))
  (unless has-raw?
    (define expected (map (lambda (i) (ast-strip-loc (normalize-for-reparse i))) (program-ast-items lines)))
    (define got
      (map ast-strip-loc
           (filter values
                   (map parse-result-instruction
                        (parse-results-filter-ok results)))))
    (unless (= (length expected) (length got))
      (error 'gnu-writer
             "reparse item count mismatch: built ~a, reparsed ~a"
             (length expected) (length got)))
    (for ([e (in-list expected)]
          [g (in-list got)]
          [i (in-naturals)])
      (unless (equal? e g)
        (error 'gnu-writer
               "reparse mismatch at item ~a:\n  built:    ~a\n  reparsed: ~a"
               i (ast->string e) (ast->string g))))))

;; 写不回的构造在写之前报 (评审 3 F-18: 原先读回比对时报 "reparse item count mismatch" 一类):
;;   本函数标号带加数 (b L1+4): 前端把它改写成合成标号, 读回多一项
;;   mrs/msr 的标号操作数: 系统寄存器名读回是另一种操作数
(define (check-writable-program lines)
  (let loop ([ls lines] [local '()])
    (unless (null? ls)
      (define l (car ls))
      (match l
        [(ast-directive 'function _ _ _)
         ;; 本函数定义的标号 (到 end-function 为止)
         (define labels
           (let collect ([r (cdr ls)] [acc '()])
             (match r
               ['() acc]
               [(cons (ast-directive 'end-function _ _ _) _) acc]
               [(cons (ast-directive 'label n _ _) rest) (collect rest (cons n acc))]
               [(cons _ rest) (collect rest acc)])))
         (loop (cdr ls) labels)]
        [(ast-ins m _ ops _)
         (for ([op (in-list ops)])
           (define l* (cond [(ast-label? op) op]
                            [(and (ast-mem? op) (ast-label? (ast-mem-offset op))) (ast-mem-offset op)]
                            [else #f]))
           (when (and l* (not (zero? (ast-label-addend l*))) (memq (ast-label-name l*) local))
             (error 'gnu-writer "本函数标号带加数 (~a~a~a) 写成 GNU 文本后由前端改写成合成标号, 写不回; 生成器请在目标处另加标号"
                    (ast-label-name l*) (if (positive? (ast-label-addend l*)) "+" "") (ast-label-addend l*)))
           (when (and (ast-label? op) (memq m '(mrs msr)))
             (error 'gnu-writer "~a 的系统寄存器 ~a 用 ast-name 构造, 不是标号 (标号读回成系统寄存器名)" m (ast-label-name op))))
         (loop (cdr ls) local)]
        [_ (loop (cdr ls) local)]))))

;; 回读比对前按解析器的规则规整构造的 AST: adrp 的裸标号是页重定位 (gnu-parser.rkt 记成 'PAGE)
(define (normalize-for-reparse item)
  (match item
    [(ast-ins 'adrp sfx (list rd (ast-label name #f addend lloc)) loc)
     (ast-ins 'adrp sfx (list rd (ast-label name 'PAGE addend lloc)) loc)]
    [_ item]))

(define (gnu-program->string lines0
                             #:indent [indent "  "]
                             #:check? [check? #t])
  (define lines (flatten-lines lines0))
  (check-writable-program lines)
  (define text
    (string-append
     (string-join
      (append* (for/list ([l (in-list lines)]) (gnu-line->lines l indent)))
      "\n")
     "\n"))
  (when check?
    (check-program lines text))
  text)

;; 解析 .asm 文件为剥 loc 的 AST 条目列表; 解析错误即报。
;; 用途: 语料往返测试; 迁移期新旧 .asm 的 AST 级对拍。
(define (parse-gnu-file->items path)
  (define results (parse-file path #:syntax 'gnu))
  (when (parse-results-has-errors? results)
    (error 'gnu-writer "parse errors in ~a:\n~a"
           path (format-parse-errors-report results)))
  (map ast-strip-loc
       (filter values
               (map parse-result-instruction
                    (parse-results-filter-ok results)))))
