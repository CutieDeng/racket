#lang racket

;; 由 parser/component/gnu-parser.rkt 拆出的纯定义 (docs/design-structure.md P2b);
;; 组件 require 本文件并再导出

(require "ast.rkt"
         "parser.rkt"
         "integer-literal.rkt"
         "const-expr.rkt"
         "real-literal.rkt"
         "sections.rkt"
         "comments.rkt"
         racket/string)

(provide (struct-out gnu-state)
         (struct-out exn:fail:gnu-input)
         make-gnu-state
         loc
         split-comment
         strip-comment
         blank-or-comment?
         parse-symbol-token
         parse-managed-symbol-token
         parse-number-token
         parse-instruction-line
         parse-list-after-directive
         parse-token-list-after-directive
         parse-name-list-after-directive
         parse-string-list
         canonical-data-directive
         parse-data-values
         section-kind
         parse-asmp-attrs
         asmp-extern-args
         parse-inline-call
         parse-call-start
         continue-call
         parse-context-directive
         parse-function-start
         continue-function-signature
         parse-inline-function-start
         continue-inline-function-signature
         parse-frame-directive
         parse-local-directive
         parse-alloca-directive
         parse-save-load-directive
         parse-label-prefix
         finish-gnu-state)


(struct gnu-state
  (in-function?
   current-function
   globals
   function-types
   pending-align
   section
   pending-inline-function
   pending-function
   pending-call
   text-section     ; 当前代码段的名字 (默认 ".text"; 评审 3 F-14)
   label-function)  ; 由标号开始的 (GNU 写法) 函数名; 与 current-function 相同时当前函数是它
  #:transparent)

(define (make-gnu-state)
  (gnu-state #f #f (set) (set) #f 'text #f #f #f ".text" #f))

(define (loc source line [column 0] [span 0])
  (srcloc source line column #f span))

;; 切分一行的代码与尾注释：返回 (values code comment-or-#f)。
;; comment 不含注释引导符（`;` 或 `//`），未去除首尾空白。
(define (split-comment s)
  (let loop ([i 0] [in-string? #f] [escaped? #f])
    (cond
      [(>= i (string-length s)) (values s #f)]
      [escaped? (loop (add1 i) in-string? #f)]
      [in-string?
       (define c (string-ref s i))
       (cond
         [(char=? c #\\) (loop (add1 i) #t #t)]
         [(char=? c #\") (loop (add1 i) #f #f)]
         [else (loop (add1 i) #t #f)])]
      [else
       (define c (string-ref s i))
       (cond
         [(char=? c #\") (loop (add1 i) #t #f)]
         [(char=? c #\;) (values (substring s 0 i) (substring s (add1 i)))]
         [(and (char=? c #\/)
               (< (add1 i) (string-length s))
               (char=? (string-ref s (add1 i)) #\/))
          (values (substring s 0 i) (substring s (+ i 2)))]
         [else (loop (add1 i) #f #f)])])))

(define (strip-comment s)
  (define-values (code _comment) (split-comment s))
  code)

(define (blank-or-comment? s)
  (string=? (string-trim (strip-comment s)) ""))

(define (trim-token s)
  (string-trim s))

(define (symbol-ci s)
  (string->symbol (string-downcase s)))

(define (valid-symbol-start? c)
  (or (char-alphabetic? c)
      (char=? c #\_)
      (char=? c #\.)
      (char=? c #\$)))

(define (valid-symbol-char? c)
  (or (valid-symbol-start? c)
      (char-numeric? c)))

(define (parse-symbol-token s)
  (define trimmed (string-trim s))
  (when (string=? trimmed "")
    (error 'gnu-parser "empty symbol"))
  (unless (valid-symbol-start? (string-ref trimmed 0))
    (error 'gnu-parser "invalid symbol: ~a" trimmed))
  (for ([c (in-string trimmed)])
    (unless (valid-symbol-char? c)
      (error 'gnu-parser "invalid symbol: ~a" trimmed)))
  (string->symbol trimmed))

(define managed-symbol-pattern
  #rx"^[A-Za-z_][A-Za-z0-9_$-]*(\\.[A-Za-z_][A-Za-z0-9_$-]*)*$")

(define managed-symbol-head-pattern
  #rx"^([A-Za-z_][A-Za-z0-9_$-]*(?:\\.[A-Za-z_][A-Za-z0-9_$-]*)*)(?:[ \t]+(.*))?$")

(define (parse-managed-symbol-token s what)
  (define trimmed (string-trim s))
  (unless (regexp-match? managed-symbol-pattern trimmed)
    (error 'gnu-parser
           "invalid ~a name: ~a (expected segment(.segment)*; segment starts with letter/_ and may contain -.$)"
           what
           trimmed))
  (string->symbol trimmed))

(define (parse-number-token s)
  (define trimmed0 (string-trim s))
  (define trimmed
    (if (string-prefix? trimmed0 "#")
        (string-trim (substring trimmed0 1))
        trimmed0))
  ;; 符号与数之间可有空白 (#- 4、# -4; 评审 1 手写批次: #-0x10、#+4)
  (define compact (regexp-replace #px"^([+-])\\s+" trimmed "\\1"))
  ;; GNU 的整数字面量: 0x 十六进制、0b 二进制、0 开头八进制、其余十进制 (integer-literal.rkt; 原先
  ;; 按 Racket 的 string->number 读, 010 读成 10、0b101 不收)。浮点由 parse-real-token 读。
  ;; 不是字面量时按常量表达式求值 (#~2、#(31-2); const-expr.rkt, 评审 2 V-23)
  (or (parse-gnu-integer compact)
      (parse-gnu-constant-expression compact)))

(define (gnu-reloc->ast kind text)
  (or (gnu-relocation-kind kind)
      (error 'gnu-parser
             "unsupported relocation modifier: ~a (supported: :pg_hi21:, :lo12:, :got:, :got_lo12: and the ELF-only ~a)"
             text
             (string-join (for/list ([k (in-list elf-only-relocations)]) (format ":~a:" k)) ", "))))

;; 符号表达式: 名字 [±数]。名字为标识符、"带引号的名字"、. (本条指令的位置) 或数字局部
;; 标号的引用 1f/1b。返回 (values 名字 加数); 名字 '|.| 与 '|1f| 一类由
;; parser/util/local-refs.rkt 改写成标号。写成名字之外的形式 (math.add-one 一类托管名)
;; 照旧按 parse-symbol-token 报错
(define (parse-symbol-expression text)
  (define t (string-trim text))
  (define-values (name rest)
    (cond
      ;; 带引号的是普通符号名: "." 是名为 . 的符号, "1f" 是名为 1f 的符号 (两个汇编器都这样读,
      ;; 输出 R_AARCH64_CALL26 .)。rktasm 里 . 与 1f 另有含义 (本条位置、数字标号), 名字相同就
      ;; 分不开: 报错 (评审 3 F-17: 原先 bl "." 改写成调本条指令, 静默调自己; bl "1f" 当数字标号)
      [(regexp-match #px"^\"([^\"\\\\]+)\"(.*)$" t)
       => (lambda (m)
            (when (regexp-match? #px"^(?:\\.|[0-9]+[fb]?)$" (cadr m))
              (input-error "带引号的 \"~a\" 是名为 ~a 的普通符号, 与 rktasm 的 . / 数字标号同名, 不收" (cadr m) (cadr m)))
            (values (string->symbol (cadr m)) (caddr m)))]
      [(regexp-match #px"^([0-9]+[fb])(?![A-Za-z0-9_.$])(.*)$" t)
       => (lambda (m) (values (string->symbol (cadr m)) (caddr m)))]
      ;; 1F/1B 两个汇编器都拒 (评审 2 F-6: 原先转小写收下)
      [(regexp-match? #px"^[0-9]+[FB](?![A-Za-z0-9_.$])" t)
       (input-error "数字局部标号的方向写小写 (1f/1b): ~a" t)]
      [(regexp-match #px"^\\.(?![A-Za-z0-9_.$])(.*)$" t)
       => (lambda (m) (values '|.| (cadr m)))]
      [(regexp-match #px"^([A-Za-z_.$][A-Za-z0-9_.$]*)(.*)$" t)
       => (lambda (m) (values (cadr m) (caddr m)))]
      [else (values #f #f)]))
  ;; 名字之后的加数按 const-expr.rkt parse-symbol-addend: sym - 8 + 16 是 sym + 8 (评审 3 F-1:
  ;; 原先把第一个 - 当符号、其后整段当操作数, 得 sym - 24; 同时拒了两个汇编器都收的 sym+-4)
  (define addend (and rest (parse-symbol-addend rest)))
  (define-values (sym n)
    (cond
      [(and name addend) (values (if (string? name) (parse-symbol-token name) name) addend)]
      [else (values (parse-symbol-token t) 0)]))
  (check-reserved-name sym)
  (values sym n))

;; __asmp_ 开头的名字留给 local-refs 的合成标号 (__asmp_at<k>、__asmp_n<n>_<k>): 用户写同名
;; 标号时分支目标静默改变 (评审 2 F-9)
(define (check-reserved-name sym)
  (when (synthetic-name? sym)
    (input-error "以 __asmp_ 开头的名字留给 rktasm 的合成标号: ~a" sym)))

(define (parse-label-token text label-loc)
  (define trimmed0 (string-trim text))
  ;; GAS commonly allows #:lo12:sym in immediate-looking operand positions.
  ;; 修饰里可有空白 (:lo12: ext、: lo12:ext、:lo12 :ext 两个汇编器都收; 评审 3 F-21: 原先前一种
  ;; 校验拒、后两种解析拒)
  (define trimmed
    (regexp-replace #px"^:\\s*([A-Za-z_][A-Za-z0-9_]*)\\s*:\\s*"
                    (if (string-prefix? trimmed0 "#:")
                        (substring trimmed0 1)
                        trimmed0)
                    ":\\1:"))
  (define (label name reloc addend)
    (when (and reloc (eq? name '|.|))
      (input-error "重定位修饰不能用于 . (本条指令的位置): ~a" text))
    (ast-label name reloc addend label-loc))
  (cond
    [(regexp-match #rx"^:([A-Za-z_][A-Za-z0-9_]*):(.+)$" trimmed)
     => (lambda (m)
          (define reloc (gnu-reloc->ast (cadr m) trimmed))
          (define-values (name addend) (parse-symbol-expression (caddr m)))
          (label name reloc addend))]
    ;; Apple 写法 sym@PAGEOFF, 可带加数 sym@PAGEOFF+8
    ;; 后缀不分大小写 (clang 收 sym@pageoff; 评审 2 F-5)
    [(regexp-match #px"^(.+)@(?i:(GOTPAGEOFF|GOTPAGE|PAGEOFF|PAGE))(\\s*[-+].*)?$" trimmed)
     => (lambda (m)
          (define-values (name addend0) (parse-symbol-expression (cadr m)))
          (define addend1
            (match (and (cadddr m) (string-trim (cadddr m)))
              [#f 0]
              [(pregexp #px"^([+-])\\s*(0[xX][0-9a-fA-F]+|[0-9]+)$" (list _ sign num))
               (define n (parse-number-token num))
               (if (equal? sign "-") (- n) n)]
              [bad (input-error "符号加数须为整数: ~a" bad)]))
          (label name (string->symbol (string-upcase (caddr m))) (+ addend0 addend1)))]
    [(or (string-prefix? trimmed ":")
         (regexp-match? #rx"@" trimmed))
     (error 'gnu-parser "invalid or unsupported relocation expression: ~a" text)]
    [else
     (define-values (name addend) (parse-symbol-expression trimmed))
     (label name #f addend)]))

(define (split-top-level s #:separator [separator #\,])
  (define parts '())
  (define current '())
  (define bracket-depth 0)
  (define brace-depth 0)
  (define in-string? #f)
  (define escaped? #f)
  (for ([c (in-string s)])
    (cond
      [escaped?
       (set! escaped? #f)
       (set! current (cons c current))]
      [in-string?
       (cond
         [(char=? c #\\)
          (set! escaped? #t)
          (set! current (cons c current))]
         [(char=? c #\")
          (set! in-string? #f)
          (set! current (cons c current))]
         [else
          (set! current (cons c current))])]
      [(char=? c #\")
       (set! in-string? #t)
       (set! current (cons c current))]
      [(char=? c #\[)
       (set! bracket-depth (add1 bracket-depth))
       (set! current (cons c current))]
      [(char=? c #\])
       (set! bracket-depth (sub1 bracket-depth))
       (set! current (cons c current))]
      [(char=? c #\{)
       (set! brace-depth (add1 brace-depth))
       (set! current (cons c current))]
      [(char=? c #\})
       (set! brace-depth (sub1 brace-depth))
       (set! current (cons c current))]
      [(and (char=? c separator)
            (= bracket-depth 0)
            (= brace-depth 0))
       (set! parts (cons (string-trim (list->string (reverse current))) parts))
       (set! current '())]
      [else
       (set! current (cons c current))]))
  (define tail (string-trim (list->string (reverse current))))
  (reverse (filter (lambda (part) (not (string=? part "")))
                   (cons tail parts))))

(define shift-keywords '(lsl lsr asr ror msl))
(define extend-keywords '(uxtb uxth uxtw uxtx sxtb sxth sxtw sxtx))
(define cond-keywords '(eq ne cs hs cc lo mi pl vs vc hi ls ge lt gt le al nv))

;; 关键字与量: "lsl #12"、"lsl#12"、"lsl# 12"、"lsl #(31 - 2)" (两个汇编器都收; 后两种评审 2 V-23)
;; 都是 ("lsl" "#...")。关键字后须有空白或 #: "lsl12" GNU as 收、clang 不收
(define (modifier-pieces text)
  (define t (string-trim text))
  (match (regexp-match #px"^([A-Za-z]+)(?:\\s+|(?=#))(.+)$" t)
    [(list _ kw rest) (list kw rest)]
    [_ (list t)]))

(define (parse-shift-or-extend text source line)
  (define pieces (modifier-pieces text))
  (match pieces
    [(list kw)
     (define sym (symbol-ci kw))
     (cond
       [(memq sym shift-keywords) (list (ast-shift sym #f (loc source line)))]
       [(memq sym extend-keywords) (list (ast-extend sym #f (loc source line)))]
       [else #f])]
    [(list kw amount)
     (define sym (symbol-ci kw))
     (define n (parse-number-token amount))
     (and n
          (cond
            ;; SVE 计数的 MUL #<imm> (cntd x0, all, mul #4; 评审 1 R3-5): 只认带量的写法
            [(or (memq sym shift-keywords) (eq? sym 'mul))
             (list (ast-shift sym #f (loc source line))
                   (ast-imm n (loc source line)))]
            [(memq sym extend-keywords)
             (list (ast-extend sym #f (loc source line))
                   (ast-imm n (loc source line)))]
            [else #f]))]
    [_ #f]))

(define (parse-memory-modifier text source line)
  (define pieces (modifier-pieces text))
  (match pieces
    [(list kw)
     (define sym (symbol-ci kw))
     (cond
       [(memq sym shift-keywords) (values (ast-shift sym #f (loc source line)) #f)]
       [(memq sym extend-keywords) (values #f (ast-extend sym #f (loc source line)))]
       [else (error 'gnu-parser "invalid memory modifier: ~a" text)])]
    [(list kw amount)
     (define sym (symbol-ci kw))
     (define n (parse-number-token amount))
     (unless n
       (error 'gnu-parser "invalid memory modifier amount: ~a" amount))
     (cond
       [(memq sym shift-keywords) (values (ast-shift sym n (loc source line)) #f)]
       [(memq sym extend-keywords) (values #f (ast-extend sym n (loc source line)))]
       [else (error 'gnu-parser "invalid memory modifier: ~a" text)])]
    [_ (error 'gnu-parser "invalid memory modifier: ~a" text)]))

(define (parse-reg text source line)
  (or (try-parse-register (string->symbol (string-trim text)))
      (error 'gnu-parser "invalid register: ~a" text)))

(define (parse-memory text source line #:post-offset [post-offset #f])
  (define trimmed (string-trim text))
  (define pre? (string-suffix? trimmed "!"))
  (define body0 (if pre? (string-trim (substring trimmed 0 (sub1 (string-length trimmed)))) trimmed))
  (unless (and (string-prefix? body0 "[") (string-suffix? body0 "]"))
    (error 'gnu-parser "invalid memory operand: ~a" text))
  (define inner (substring body0 1 (sub1 (string-length body0))))
  (define parts (split-top-level inner))
  (when (null? parts)
    (error 'gnu-parser "memory operand needs a base register: ~a" text))
  (define base (parse-reg (car parts) source line))
  (define offset #f)
  (define shift #f)
  (define extend #f)
  (match (cdr parts)
    ['() (void)]
    ;; SVE: [Xn, #imm, MUL VL]; MUL VL 记作移位 |mul vl| (输出按种类名原样写回)
    [(list off (pregexp #px"^(?i:mul\\s+vl)$"))
     (define n (parse-number-token off))
     (unless n
       (error 'gnu-parser "invalid SVE VL offset: ~a" off))
     (set! offset (ast-imm n (loc source line)))
     (set! shift (ast-shift '|mul vl| #f (loc source line)))]
    [(list off)
     (define n (parse-number-token off))
     (set! offset
           (if n
               (ast-imm n (loc source line))
               (or (try-parse-register (string->symbol (string-trim off)))
                   (parse-label-token off (loc source line)))))]
    [(list off modifier)
     (set! offset (parse-reg off source line))
     (define-values (s e) (parse-memory-modifier modifier source line))
     (set! shift s)
     (set! extend e)]
    [_
     (error 'gnu-parser "unsupported memory operand: ~a" text)])
  (cond
    [post-offset
     (ast-mem base (ast-imm post-offset (loc source line)) 'post shift extend (loc source line))]
    [pre?
     (ast-mem base offset 'pre shift extend (loc source line))]
    [else
     (ast-mem base offset 'offset shift extend (loc source line))]))

;; 输入本身写错 (不是解析器还不支持的写法): 前端报错时不附 "按 MRS 语法合法" 的说明
;; (评审 1 R3-8)
(struct exn:fail:gnu-input exn:fail ())
(define (input-error fmt . args)
  (raise (exn:fail:gnu-input (string-append "gnu-parser: " (apply format fmt args))
                             (current-continuation-marks))))

(define (parse-reglist text source line)
  (define trimmed (string-trim text))
  (unless (and (string-prefix? trimmed "{") (string-suffix? trimmed "}"))
    (error 'gnu-parser "invalid register list: ~a" text))
  (define inner (string-trim (substring trimmed 1 (sub1 (string-length trimmed)))))
  (define regs
    (apply append
           (for/list ([part (in-list (split-top-level inner))])
             (define range-parts (regexp-split #rx"[ \t]*-[ \t]*" part))
             (match range-parts
               [(list one)
                (list (parse-reg one source line))]
               [(list first last)
                (define r0 (parse-reg first source line))
                (define r1 (parse-reg last source line))
                (when (or (symbol? (ast-reg-id r0)) (symbol? (ast-reg-id r1)))
                  (input-error "寄存器区间只能写物理寄存器 (虚拟寄存器的编号由分配决定, 要逐个写出): ~a" part))
                ;; 两端种类、元素后缀相同, 至少两个 (评审 1 R1-4)
                (unless (and (eq? (ast-reg-kind r0) (ast-reg-kind r1))
                             (equal? (ast-reg-element r0) (ast-reg-element r1))
                             (number? (ast-reg-id r0))
                             (number? (ast-reg-id r1))
                             (< (ast-reg-id r0) (ast-reg-id r1)))
                  (error 'gnu-parser "invalid register range: ~a" part))
                (for/list ([i (in-range (ast-reg-id r0) (add1 (ast-reg-id r1)))])
                  (struct-copy ast-reg r0 [id i]))]
               [_ (error 'gnu-parser "invalid register list element: ~a" part)]))))
  (ast-reglist regs (loc source line)))

;; GNU 的元素下标 reg[n] (rktasm 写法 reg@n): 寄存器带下标
(define (parse-indexed-register text)
  (match (regexp-match #px"^(.+?)\\s*\\[\\s*([^],#]+?)\\s*\\]$" text)
    [(list _ head n)
     (define r (try-parse-register (string->symbol (string-trim head))))
     ;; v0.b[010] 即 [8]; 下标可写常量表达式 (v0.s[1+1]; 评审 3 V-16)
     (define i (or (parse-gnu-integer n) (parse-gnu-constant-expression n)))
     (and r i (not (ast-reg-index r)) (not (ast-reg-group-size r))
          (struct-copy ast-reg r [index i]))]
    [_ #f]))

;; 没有专门结构的操作数 -> ast-form (parser/ast.rkt): 标识符里能读成寄存器的为
;; ast-reg (须为物理寄存器), 其余原样。只用于带 [ ] { } ! 的写法, 其余的读不成时仍按
;; 标签报错
(define form-token-rx
  #px"(?<![A-Za-z0-9_.])[A-Za-z_][A-Za-z0-9_]*(?:\\.[A-Za-z0-9]+)?(?:/[mzMZ])?")

(define (form-text? text)
  (regexp-match? #rx"[][{}!]" text))

(define (parse-form text source line)
  (define t (string-trim text))
  (define (push-text acc s) (if (and (pair? acc) (string? (car acc))) (cons (string-append (car acc) s) (cdr acc)) (cons s acc)))
  (define pieces
    (let loop ([pos 0] [acc '()])
      (match (regexp-match-positions form-token-rx t pos)
        [#f (reverse (if (< pos (string-length t)) (push-text acc (substring t pos)) acc))]
        [(list (cons s e))
         (define tok (substring t s e))
         (define r (try-parse-register (string->symbol tok)))
         (define acc1 (if (> s pos) (push-text acc (substring t pos s)) acc))
         (cond
           [(and r (symbol? (ast-reg-id r)) (not (memq (ast-reg-id r) '(sp zr))))
            (error 'gnu-parser "registers in this operand must be physical: ~a" text)]
           [r (loop e (cons (struct-copy ast-reg r [loc (loc source line)]) acc1))]
           [else (loop e (push-text acc1 tok))])])))
  (ast-form pieces (loc source line)))

;; 正在读 FMOV/FDUP/FCPY 的操作数 (立即数是浮点常数; ast.rkt fp-constant-mnemonic?)
(define fp-constant-immediates? (make-parameter #f))

;; 浮点常数位置的整数写法: 十进制 (0 开头也是十进制, #010 是 10; 评审 3 V-1: 原先按整数立即数
;; 读成八进制 8, 输出 #8)。0x、0b 与常量表达式报错 (评审 3 V-4: GNU as 都拒, clang 把 #0x1 按
;; 8 位编码读成 2.125; 原先换成十进制收下)
(define (parse-fp-constant-integer text)
  (define t (regexp-replace #rx"^#\\s*" text ""))
  (cond
    [(regexp-match? #px"^[+-]?[0-9]+$" t) (string->number (regexp-replace #px"^\\+" t "") 10)]
    ;; 十六进制的 0 两个汇编器都按 0 收 (fmov z0.s, #0x0)
    [(regexp-match? #px"^0x0+$" t) 0]
    [(parse-number-token text)
     (input-error "浮点立即数写十进制整数或小数, 不写 0x、0b 或表达式 (GNU as 拒, clang 把 #0x.. 当 8 位编码): ~a" text)]
    [else #f]))

;; 浮点立即数 #0.5、#-1.25、#1.0e1、#1e1、#.5 (FMOV、SVE FADD/FMUL/FMAX ... #0.5/#1.0/#2.0);
;; 写法见 real-literal.rkt (评审 3 V-14: 原先只认带 . 且有小数位的, #00.5 也收)
(define (parse-real-token text)
  (gnu-real-literal-value (regexp-replace #rx"^#\\s*" text "")))

(define (parse-operand-piece text source line)
  (define trimmed (string-trim text))
  (cond
    [(string=? trimmed "") '()]
    [(string-prefix? trimmed "[")
     (list (parse-memory trimmed source line))]
    ;; LDR 的字面量池 =<值> (评审 2 V-20): 整数或常量表达式, 否则按符号 (sym+8、1f、.)
    [(regexp-match #px"^=\\s*(.+)$" trimmed)
     => (lambda (m)
          (define v (cadr m))
          (define n (parse-number-token v))
          (list (ast-pool (or n (parse-label-token v (loc source line))) (loc source line))))]
    ;; 寄存器列表的公共下标 {v0.s, v1.s}[1] (rktasm 写法 {v0.s, v1.s}@1): 每个寄存器带下标
    [(regexp-match #px"^(\\{.*\\})\\s*(?:\\[\\s*([^],#]+?)\\s*\\]|@([0-9]+))$" trimmed)
     => (lambda (m)
          (define rl (parse-reglist (cadr m) source line))
          (define i (if (caddr m)
                        (or (parse-gnu-integer (caddr m))
                            (parse-gnu-constant-expression (caddr m))   ; {v0.s}[1+1] (评审 3 V-16)
                            (error 'gnu-parser "invalid register list index: ~a" text))
                        (string->number (cadddr m))))
          (list (ast-reglist (for/list ([r (in-list (ast-reglist-regs rl))])
                               (when (ast-reg-index r)
                                 (error 'gnu-parser "register list element already has an index: ~a" text))
                               (struct-copy ast-reg r [index i]))
                             (ast-reglist-loc rl))))]
    ;; 读不成列表时再按 ast-form 读 (ZA 一类); 也读不成时报列表的错 (原先报 form 的错,
    ;; 看不出是列表写错; 评审 1 R3-8)
    [(string-prefix? trimmed "{")
     (list (with-handlers* ([exn:fail:gnu-input? raise]
                            [exn:fail? (lambda (e)
                                         (with-handlers* ([exn:fail? (lambda (_) (raise e))])
                                           (parse-form trimmed source line)))])
             (parse-reglist trimmed source line)))]
    [(parse-shift-or-extend trimmed source line) => values]
    [else
     (define n (if (fp-constant-immediates?)
                   (parse-fp-constant-integer trimmed)
                   (parse-number-token trimmed)))
     (cond
       [n (list (ast-imm n (loc source line)))]
       [(parse-real-token trimmed) => (lambda (x) (list (ast-imm x (loc source line))))]
       [(try-parse-register (string->symbol trimmed))
        => (lambda (r) (list r))]
       [(parse-indexed-register trimmed) => list]
       [(member (symbol-ci trimmed) cond-keywords)
        (list (ast-cond (symbol-ci trimmed) (loc source line)))]
       ;; SVE 的条件别名 (csel x0, x1, x2, none): 同编码的条件码 (ast.rkt condition-aliases)
       [(assq (symbol-ci trimmed) condition-aliases)
        => (lambda (a) (list (ast-cond (cdr a) (loc source line))))]
       ;; "a{b" 一类带引号的名字 (评审 2 F-10: 原先含 [ ] { } ! 的读成 ast-form)
       [(regexp-match? #px"^\"[^\"]+\"" trimmed) (list (parse-label-token trimmed (loc source line)))]
       [(form-text? trimmed) (list (parse-form trimmed source line))]
       [else
        (list (parse-label-token trimmed (loc source line)))])]))

;; 操作数里的 { } 与 [ ] 须配对 (字符串里的不算)
(define (check-brackets text)
  (let loop ([cs (string->list text)] [stack '()] [in-string? #f])
    (cond
      [(null? cs)
       (unless (null? stack) (input-error "括号不配对 (缺 ~a): ~a" (car stack) (string-trim text)))]
      [in-string? (loop (cdr cs) stack (not (char=? (car cs) #\")))]
      [else
       (case (car cs)
         [(#\") (loop (cdr cs) stack #t)]
         [(#\{) (loop (cdr cs) (cons #\} stack) #f)]
         [(#\[) (loop (cdr cs) (cons #\] stack) #f)]
         [(#\} #\])
          (if (and (pair? stack) (char=? (car stack) (car cs)))
              (loop (cdr cs) (cdr stack) #f)
              (input-error "括号不配对 (多余的 ~a): ~a" (car cs) (string-trim text)))]
         [else (loop (cdr cs) stack #f)])])))

(define (parse-operands text source line)
  (check-brackets text)
  (define raw-parts (if (string=? (string-trim text) "")
                        '()
                        (split-top-level text)))
  (let loop ([parts raw-parts] [out '()])
    (match parts
      ['() (reverse out)]
      [(cons part rest)
       (cond
         [(and (string-prefix? (string-trim part) "[")
               (not (string-suffix? (string-trim part) "!"))
               (pair? rest)
               (parse-number-token (car rest)))
          => (lambda (post)
               (loop (cdr rest)
                     (cons (parse-memory part source line #:post-offset post) out)))]
         ;; 后变址的寄存器偏移 [Xn], Xm (AdvSIMD LD1..LD4/ST1..ST4)
         [(and (string-prefix? (string-trim part) "[")
               (not (string-suffix? (string-trim part) "!"))
               (pair? rest)
               (let ([r (try-parse-register (string->symbol (string-trim (car rest))))])
                 (and r (eq? (ast-reg-kind r) 'x) (not (ast-reg-element r)) r)))
          => (lambda (post)
               (define m (parse-memory part source line))
               (loop (cdr rest)
                     (cons (struct-copy ast-mem m [offset post] [index-mode 'post]) out)))]
         [else
          (loop rest
                (append (reverse (parse-operand-piece part source line)) out))])])))

(define (parse-instruction-line text source line)
  (define m (regexp-match #rx"^([^ \t]+)(?:[ \t]+(.*))?$" (string-trim text)))
  (unless m
    (error 'gnu-parser "invalid instruction: ~a" text))
  (define-values (mnem suffix)
    (split-mnemonic (string->symbol (gnu-branch-mnemonic (string-downcase (cadr m))))))
  (define operands0
    (parameterize ([fp-constant-immediates? (fp-constant-mnemonic? mnem)])
      (parse-operands (or (caddr m) "") source line)))
  ;; GNU 写法里 ADRP 的裸符号就是页重定位 (adrp x0, sym 即 sym@PAGE): 记成 'PAGE。原先留作
  ;; 没有重定位, Apple 输出成 adrp x0, _sym, clang 拒 ("ADR/ADRP relocations must be GOT
  ;; relative")。本函数的标号与 . 一类 (parser/util/local-refs.rkt 改写) 除外
  (define operands
    (match* (mnem operands0)
      ;; . 与数字标号同样 (local-refs 改写成合成标号时保留重定位; 评审 2 F-6: 原先除外,
      ;; Apple 输出 adrp x0, Lf$__asmp_at1 clang 拒)
      [('adrp (list rd (and l (ast-label name #f addend lloc))))
       (list rd (ast-label name 'PAGE addend lloc))]
      ;; GNU 写法的另一种拼写换成规范写法 (ast.rkt; 评审 2 V-20), 后面的匹配、use-def 与输出按它:
      ;; SVE 单个 Z 寄存器不写花括号 -> {z0.b}
      [((? (lambda (s) (sve-single-list-mnemonic? (symbol->string s))))
        (list* (and z (ast-reg 'z _ #f #f (? symbol?) #f zloc)) (and p (ast-reg 'p _ _ _ _ _ _)) rest))
       (list* (ast-reglist (list z) zloc) p rest)]
      ;; 系统寄存器的旧名 (mrs x0, trcextinselr) -> 新名 (ast.rkt sysreg-aliases)
      [((or 'mrs 'msr) _)
       (for/list ([op (in-list operands0)])
         (match op
           [(ast-label name #f 0 lloc)
            (define a (assq (string->symbol (string-downcase (symbol->string name))) sysreg-aliases))
            (if a (ast-label (cdr a) #f 0 lloc) op)]
           [_ op]))]
      ;; SVE FMOV 的 #0 (fmov z0.s, #0、fmov z0.h, p0/m, #0) 是 DUP/CPY 的 #0.0 别名 -> #0.0
      [('fmov (list (and z (ast-reg 'z _ _ _ _ _ _)) more ... (ast-imm 0 iloc)))
       (append (cons z more) (list (ast-imm 0.0 iloc)))]
      [(_ _) operands0]))
  (ast-ins mnem suffix operands (loc source line)))

(define (parse-list-after-directive rest)
  (filter (lambda (s) (not (string=? s "")))
          (map string-trim (split-top-level rest))))

(define (parse-token-list-after-directive rest)
  (filter (lambda (s) (not (string=? s "")))
          (regexp-split #rx"[ \t,]+" (string-trim rest))))

;; .extern/.globl 的名字表: 名字或 "带引号的名字" (引号里可有空白与逗号)
(define (parse-name-list-after-directive rest)
  (for/list ([m (in-list (regexp-match* #px"\"[^\"]+\"|[^ \t,\"]+" (string-trim rest)))])
    (if (string-prefix? m "\"")
        (string->symbol (substring m 1 (sub1 (string-length m))))
        (parse-symbol-token m))))


;; GNU 字符串字面量 -> 字节串 (评审 3 F-3: 原先按 Racket 的 read 读, "\001" 读成 U+0001 再按
;; Racket 的 write 写成 "\u0001" (llvm-mc 拒, GNU as 写出 "u0001"), "caf\303\251" 读成两个字符
;; 再按 UTF-8 写成 4 个字节)。clang 21 与 GNU as 2.42 实测 (19 种写法) 都收且字节相同的:
;;   \b \f \n \r \t \" \\; 1-3 位八进制 (\1234 是 \123 加 "4"); \x 加十六进制位 (取低 8 位,
;;   \x4142 是 0x42); 其余字符按 UTF-8 的字节 (含原样的 tab)
;; 报错的: \q \e \a \v 与行尾的 \ (clang 拒); 八进制后紧跟 8/9 且不满 3 位 (\08: clang 读成 0 与
;; "8", GNU as 读成 8)
(define (parse-string-literal text)
  (define trimmed (string-trim text))
  (unless (and (>= (string-length trimmed) 2)
               (string-prefix? trimmed "\"")
               (string-suffix? trimmed "\""))
    (error 'gnu-parser "expected string literal: ~a" text))
  (define body (substring trimmed 1 (sub1 (string-length trimmed))))
  (define n (string-length body))
  (define (bad why) (error 'gnu-parser "字符串 ~a: ~a" trimmed why))
  (define (octal? c) (and (char<=? #\0 c) (char<=? c #\7)))
  (define (hex-value c)
    (cond [(char<=? #\0 c #\9) (- (char->integer c) 48)]
          [(char<=? #\a (char-downcase c) #\f) (+ 10 (- (char->integer (char-downcase c)) 97))]
          [else #f]))
  (define out (open-output-bytes))
  (let loop ([i 0])
    (when (< i n)
      (define c (string-ref body i))
      (cond
        [(char=? c #\") (bad "中间的 \" 没有转义")]
        [(char=? c #\newline) (bad "字符串里有换行")]
        [(not (char=? c #\\))
         (write-string (string c) out)
         (loop (add1 i))]
        [(= (add1 i) n) (bad "结尾的 \\ 没有转义的字符")]
        [else
         (define e (string-ref body (add1 i)))
         (cond
           [(assv e '((#\b . 8) (#\f . 12) (#\n . 10) (#\r . 13) (#\t . 9) (#\" . 34) (#\\ . 92)))
            => (lambda (p) (write-byte (cdr p) out) (loop (+ i 2)))]
           [(octal? e)
            (define end (let scan ([j (add1 i)]) (if (and (< j n) (< (- j i) 4) (octal? (string-ref body j))) (scan (add1 j)) j)))
            (when (and (< (- end i) 4) (< end n) (memv (string-ref body end) '(#\8 #\9)))
              (bad (format "\\~a 之后是 ~a: clang 读成八进制加 \"~a\", GNU as 读成十进制, 两者不同"
                           (substring body (add1 i) end) (string-ref body end) (string-ref body end))))
            (write-byte (bitwise-and (string->number (substring body (add1 i) end) 8) 255) out)
            (loop end)]
           [(char=? e #\x)
            (define end (let scan ([j (+ i 2)]) (if (and (< j n) (hex-value (string-ref body j))) (scan (add1 j)) j)))
            (when (= end (+ i 2)) (bad "\\x 之后没有十六进制位"))
            (write-byte (bitwise-and (string->number (substring body (+ i 2) end) 16) 255) out)
            (loop end)]
           [else (bad (format "转义 \\~a: clang 拒 (GNU as 当 ~a)" e e))])])))
  (get-output-bytes out))

(define (parse-string-list rest)
  (define parts (split-top-level rest))
  (when (null? parts)
    (error 'gnu-parser ".ascii/.asciz needs at least one string literal"))
  (map parse-string-literal parts))

(define (canonical-data-directive directive)
  (case (string->symbol (string-downcase directive))
    [(byte) 'byte]
    [(byte2 2byte short hword) 'byte2]
    [(byte4 4byte long word) 'byte4]
    [(byte8 8byte quad xword) 'byte8]
    [(byte16 octa) 'byte16]
    [(byte32) 'byte32]
    [else #f]))

(define (data-directive-width kind)
  (case kind
    [(byte) 1]
    [(byte2) 2]
    [(byte4) 4]
    [(byte8) 8]
    [(byte16) 16]
    [(byte32) 32]
    [else (error 'gnu-parser "unknown data directive: ~a" kind)]))

;; 符号数据 2-8 字节 (ELF 有 ABS16/32/64; .byte sym 两个汇编器都拒: clang "1-byte data relocations
;; not supported", GNU as "cannot represent BFD_RELOC_8"; 评审 3 F-17 时发现, 原先收)
(define (symbol-data-width-supported? kind)
  (<= 2 (data-directive-width kind) 8))

(define (data-integer-range-ok? kind n)
  (define bits (* 8 (data-directive-width kind)))
  (<= (- (expt 2 (sub1 bits))) n (sub1 (expt 2 bits))))

(define (parse-data-value kind text source line)
  (define trimmed (string-trim text))
  ;; .quad "foo bar" 是带引号的符号名 (两个汇编器都输出 R_AARCH64_ABS64 foo bar; 评审 3 F-17:
  ;; 原先当字符串拒); 名字里有引号或反斜杠的仍拒
  (when (and (string-prefix? trimmed "\"")
             (not (regexp-match? #px"^\"[^\"\\\\]+\"(?:\\s*[-+].*)?$" trimmed)))
    (error 'gnu-parser ".~a expects integers or label expressions; use .ascii/.asciz for strings" kind))
  (define n (parse-number-token trimmed))
  (cond
    [n
     (unless (data-integer-range-ok? kind n)
       (error 'gnu-parser ".~a integer out of range: ~a" kind n))
     n]
    [else
     (unless (symbol-data-width-supported? kind)
       (error 'gnu-parser ".~a supports integer values only; symbolic data needs 2 to 8 bytes (.hword to .quad)" kind))
     (define l (parse-label-token trimmed (loc source line)))
     ;; .quad :lo12:sym、.quad sym@PAGE 两个汇编器都拒 (评审 2 F-5: 原先 @PAGE 被去掉成 sym)
     (when (ast-label-reloc l)
       (error 'gnu-parser ".~a: relocation modifiers are not allowed in data: ~a" kind trimmed))
     l]))

(define (parse-data-values kind rest source line)
  (define parts (split-top-level rest))
  (when (null? parts)
    (error 'gnu-parser ".~a needs at least one value" kind))
  (map (lambda (part) (parse-data-value kind part source line))
       parts))

;; 段名 -> 'text | 'data (代码段的判定见 sections.rkt)
(define (section-kind name)
  (if (text-section-name? name) 'text 'data))

(define (parse-asmp-attrs parts)
  (for/hash ([part (in-list parts)])
    (define pieces (regexp-split #rx"=" part))
    (match pieces
      [(list key value)
       (values (string->symbol (string-downcase (string-trim key)))
               (string->symbol (string-trim value)))]
      [(list key)
       (values (string->symbol (string-downcase (string-trim key))) #t)]
      [_ (error 'gnu-parser "invalid .asmp.function attribute: ~a" part)])))

;; .asmp.extern 的属性: func | var | kind=func|var、abi=<名字>、noreturn[=false]。
;; 不认识的报错: 原先静默忽略, 写了 noreturn 以为生效
(define (asmp-extern-args attrs)
  (for ([(key value) (in-hash attrs)])
    (unless (case key
              [(func var) (eq? value #t)]
              [(kind) (memq value '(func var))]
              [(abi) (not (eq? value #t))]
              [(noreturn) (memq value '(#t true yes |1| false no |0|))]
              [else #f])
      (error 'gnu-parser ".asmp.extern 的属性不认识: ~a; 可选: func、var、abi=<名字>、noreturn"
             (if (eq? value #t) key (format "~a=~a" key value)))))
  (define kind
    (cond
      [(eq? (hash-ref attrs 'kind #f) 'var) 'var]
      [(hash-ref attrs 'var #f) 'var]
      [else 'func]))
  (define abi-name (hash-ref attrs 'abi #f))
  (define noreturn? (not (memq (hash-ref attrs 'noreturn 'false) '(false no |0|))))
  (when (and noreturn? (eq? kind 'var))
    (error 'gnu-parser ".asmp.extern 的 noreturn 只用于函数, 不能与 var 同用"))
  (filter values
          (list kind
                (and noreturn? 'noreturn)
                (and abi-name (list 'abi abi-name)))))

(define (parse-named-binding kind part source line)
  (define m (regexp-match #rx"^([^=]+)=(.+)$" part))
  (if m
      (let ([formal (string-trim (cadr m))]
            [actual (string-trim (caddr m))])
        (define formal-reg (parse-reg formal source line))
        (unless (symbol? (ast-reg-id formal-reg))
          (error 'gnu-parser ".~a binding formal must be virtual: ~a" kind formal))
        (list formal-reg (parse-reg actual source line)))
      (error 'gnu-parser "invalid .~a binding: ~a" kind part)))

(define (parse-inline-binding part source line)
  (parse-named-binding "inline" part source line))

(define (parse-inline-bindings parts source line)
  (for/list ([part (in-list parts)])
    (parse-inline-binding part source line)))

(define (parse-call-bindings parts source line)
  (for/list ([part (in-list parts)])
    (parse-named-binding "call" part source line)))

(define (split-call-options arg-text source line)
  (let loop ([text (string-trim arg-text)] [attrs (hash)])
    (cond
      [(regexp-match #rx"^(abi|variant|version|feature)=([^ \t()]+)[ \t]*(.*)$" text)
       => (lambda (m)
            (define key (string->symbol (cadr m)))
            (define value (caddr m))
            (define attr-key
              (case key
                [(abi) 'abi]
                [(variant version) 'variant-id]
                [(feature) 'target-feature]))
            (define what
              (case key
                [(abi) "call ABI"]
                [(variant version) "call variant"]
                [(feature) "call target feature"]))
            (define parsed
              (parse-managed-symbol-token value what))
            (loop (string-trim (cadddr m))
                  (hash-set attrs attr-key parsed)))]
      [else (values attrs text)])))

(define (call-directive-args bindings attrs)
  (if (zero? (hash-count attrs))
      bindings
      (hash-set attrs 'bindings bindings)))

(define (parse-paren-list text what)
  (define trimmed (string-trim text))
  (unless (and (string-prefix? trimmed "(")
               (string-suffix? trimmed ")"))
    (error 'gnu-parser "~a must use (...) syntax: ~a" what text))
  (split-top-level (substring trimmed 1 (sub1 (string-length trimmed)))))

(define (parse-inline-call rest source line)
  (define m (regexp-match managed-symbol-head-pattern rest))
  (unless m
    (error 'gnu-parser ".inline needs a target"))
  (define target (parse-managed-symbol-token (cadr m) "inline target"))
  (define arg-text (string-trim (or (caddr m) "")))
  (define parts (parse-paren-list arg-text ".inline arguments"))
  (values target (parse-inline-bindings parts source line)))

(define (parse-call rest source line)
  (define m (regexp-match managed-symbol-head-pattern rest))
  (unless m
    (error 'gnu-parser ".call needs a target"))
  (define target (parse-managed-symbol-token (cadr m) "call target"))
  (define arg-text (string-trim (or (caddr m) "")))
  (define-values (attrs paren-text) (split-call-options arg-text source line))
  (define parts (parse-paren-list paren-text ".call arguments"))
  (values target (call-directive-args (parse-call-bindings parts source line) attrs)))

(define (make-call-item target arg-text source line)
  (define-values (attrs paren-text) (split-call-options arg-text source line))
  (define parts (parse-paren-list paren-text ".call arguments"))
  (ast-directive 'call
                 target
                 (call-directive-args (parse-call-bindings parts source line) attrs)
                 (loc source line)))

(define (parse-call-start rest source line st)
  (define m (regexp-match managed-symbol-head-pattern rest))
  (unless m
    (error 'gnu-parser ".call needs a target"))
  (define target (parse-managed-symbol-token (cadr m) "call target"))
  (define arg-text (string-trim (or (caddr m) "")))
  (cond
    [(inline-signature-complete? arg-text)
     (values (list (make-call-item target arg-text source line)) st)]
    [else
     (values '()
             (struct-copy gnu-state st
                          [pending-call (list target (list arg-text) line)]))]))

(define (continue-call text source line st)
  (match (gnu-state-pending-call st)
    [(list target pieces start-line)
     (define pieces* (append pieces (list text)))
     (define arg-text (string-join pieces* " "))
     (if (inline-signature-complete? arg-text)
         (values (list (make-call-item target arg-text source start-line))
                 (struct-copy gnu-state st [pending-call #f]))
         (values '()
                 (struct-copy gnu-state st
                              [pending-call (list target pieces* start-line)])))]))

;; ============================================================
;; .context 声明解析
;; ============================================================
;;
;; 语法: .context NAME  field=reg  field=reg ...
;;   NAME  : 命名上下文标识
;;   field : 上下文字段名 (虚拟寄存器名, 如 a0/acc0)
;;   reg   : 物理寄存器 (x4/x14/w0 等)
;;
;; 产出 (ast-directive 'context NAME field-map loc), 其中 field-map 为
;; assoc-list: (listof (cons field-symbol phys-ast-reg))。
;; 该 directive 由 semantic/apply-contexts.rkt 在 CFG 构建前消费并剥离。

(define (parse-context-field tok source line)
  (define mm (regexp-match #rx"^([A-Za-z_][A-Za-z0-9_]*)=(.+)$" tok))
  (unless mm
    (error 'gnu-parser
           "invalid .context field mapping: ~a (expected field=reg)" tok))
  (define field (string->symbol (cadr mm)))
  (define reg (parse-reg (caddr mm) source line))
  (unless (number? (ast-reg-id reg))
    (error 'gnu-parser
           ".context field ~a must map to a physical register, got: ~a"
           field (caddr mm)))
  (cons field reg))

(define (parse-context-fields body source line name)
  (define tokens
    (filter (lambda (s) (not (string=? s "")))
            (regexp-split #rx"[ \t,]+" (string-trim body))))
  (when (null? tokens)
    (error 'gnu-parser
           ".context ~a needs at least one field=reg mapping" name))
  (for/list ([tok (in-list tokens)])
    (parse-context-field tok source line)))

(define (parse-context-directive rest source line)
  (define m (regexp-match managed-symbol-head-pattern rest))
  (unless m
    (error 'gnu-parser ".context needs a name"))
  (define name (parse-managed-symbol-token (cadr m) "context"))
  (define body0 (string-trim (or (caddr m) "")))
  ;; 可选前导 (scope library|process|signal [reserve=...])。默认 library。
  ;; scope 与"寄存器如何映射"(field=reg)正交, 见 docs §3.4。
  (define-values (scope body)
    (let ([sm (regexp-match #px"^\\(scope[ \t]+([a-z]+)[^)]*\\)[ \t]*(.*)$" body0)])
      (if sm
          (let ([sc (string->symbol (cadr sm))])
            (unless (memq sc '(library process signal))
              (error 'gnu-parser
                     ".context ~a: 未知 scope '~a' (须 library/process/signal)" name sc))
            (values sc (string-trim (caddr sm))))
          (values 'library body0))))
  ;; args = (list scope field-map-assoc); apply-contexts 消费。
  (ast-directive 'context name
                 (list scope (parse-context-fields body source line name))
                 (loc source line)))

(define (make-inline-param mode reg-text source line)
  (define reg (parse-reg reg-text source line))
  (unless (symbol? (ast-reg-id reg))
    (error 'gnu-parser "inline parameter must be virtual: ~a" reg-text))
  (list mode reg))

(define (parse-inline-param-piece part current-mode source line)
  (define trimmed (string-trim part))
  (cond
    [(regexp-match #rx"^(inout|in|out)[ \t]*:[ \t]*(.*)$" trimmed)
     => (lambda (m)
          (define mode (string->symbol (cadr m)))
          (define rest (string-trim (caddr m)))
          (values (if (string=? rest "")
                      '()
                      (list (make-inline-param mode rest source line)))
                  mode))]
    [(regexp-match #rx"^(inout|in|out)[ \t]+(.+)$" trimmed)
     => (lambda (m)
          (define mode (string->symbol (cadr m)))
          (values (list (make-inline-param mode (caddr m) source line))
                  mode))]
    [current-mode
     (values (list (make-inline-param current-mode trimmed source line))
             current-mode)]
    [else
     (error 'gnu-parser "invalid inline parameter: ~a" part)]))

(define (parse-inline-params/parts parts source line)
  (let loop ([parts parts]
             [current-mode #f]
             [out '()])
    (match parts
      ['() (reverse out)]
      [(cons part rest)
       (define-values (params next-mode)
         (parse-inline-param-piece part current-mode source line))
       (loop rest next-mode (append (reverse params) out))])))

(define (parse-inline-params text source line)
  (parse-inline-params/parts (parse-paren-list text ".function signature")
                             source line))

;; ----------------------------------------------------------------
;; .function 签名里的 (context NAME ...) 条目
;; ----------------------------------------------------------------
;; 签名 (逗号分隔) 中形如 `context NAME [NAME ...]` 的条目声明该函数 import
;; 一个或多个上下文 (见 .context)。它们不是调用参数, 从参数列表剥离后单独
;; 记入函数 attrs 的 'contexts 键。

(define (signature-context-part? part)
  (regexp-match? #rx"^context([ \t]|$)" (string-trim part)))

(define (signature-context-names parts)
  (append*
   (for/list ([part (in-list parts)]
              #:when (signature-context-part? part))
     (define m (regexp-match #rx"^context[ \t]+(.*)$" (string-trim part)))
     (define names-text (if m (string-trim (cadr m)) ""))
     (define names
       (filter (lambda (s) (not (string=? s "")))
               (regexp-split #rx"[ \t,]+" names-text)))
     (when (null? names)
       (error 'gnu-parser ".function (context ...) needs a context name"))
     (map string->symbol names))))

(define (signature-param-parts parts)
  (filter (lambda (part) (not (signature-context-part? part))) parts))

;; 把签名文本切成 (values 括号部分 括号后尾随属性)。
;; 支持 `.function foo (context c, in: x.a) export` —— 括号后的 `export`
;; 作为额外属性并回 attrs-text。若无匹配右括号则整体视为括号部分。
(define (split-signature-trailing signature-text)
  (define s (string-trim signature-text))
  (define open (for/first ([i (in-range (string-length s))]
                           #:when (char=? (string-ref s i) #\())
                 i))
  (cond
    [(not open) (values s "")]
    [else
     (define close
       (let loop ([i open] [depth 0])
         (cond
           [(>= i (string-length s)) #f]
           [(char=? (string-ref s i) #\() (loop (add1 i) (add1 depth))]
           [(char=? (string-ref s i) #\))
            (if (= depth 1) i (loop (add1 i) (sub1 depth)))]
           [else (loop (add1 i) depth)])))
     (if close
         (values (substring s open (add1 close))
                 (string-trim (substring s (add1 close))))
         (values (substring s open) ""))]))

(define (parse-function-params text source line)
  (parse-inline-params text source line))

(define (inline-signature-complete? text)
  (and (regexp-match? #rx"\\(" text)
       (regexp-match? #rx"\\)" text)))

(define (make-inline-function-items name signature-text source line pending-align close?)
  (define params (parse-inline-params signature-text source line))
  (define attrs0 (hash 'inline-only #t
                       'inline-params params))
  (define attrs (if pending-align
                    (hash-set attrs0 'align pending-align)
                    attrs0))
  (append (if close?
              (list (ast-directive 'end-function #f '() (loc source line)))
              '())
          (list (ast-directive 'function name attrs (loc source line)))))

(define (parse-function-attrs text)
  (for/fold ([attrs (hash)])
            ([part (in-list (filter (lambda (s) (not (string=? s "")))
                                    (regexp-split #rx"[ \t]+" (string-trim text))))])
    (cond
      [(regexp-match #rx"^([^=]+)=(.+)$" part)
       => (lambda (m)
            (define key (string->symbol (string-downcase (string-trim (cadr m)))))
            (define value (string-trim (caddr m)))
            (case key
              [(profile)
               (hash-set attrs 'profile
                         (parse-managed-symbol-token value ".function profile"))]
              [(abi)
               (hash-set attrs 'abi
                         (parse-managed-symbol-token value ".function ABI"))]
              [(variant-of logical logical-name)
               (hash-set attrs 'variant-of
                         (parse-managed-symbol-token value ".function variant-of"))]
              [(version version-id)
               (hash-set attrs 'version-id
                         (parse-managed-symbol-token value ".function version"))]
              [(feature target target-feature)
               (hash-set attrs 'target-feature
                         (parse-managed-symbol-token value ".function target feature"))]
              [(visibility)
               (hash-set attrs 'visibility
                         (string->symbol (string-downcase value)))]
              [(binding)
               (hash-set attrs 'binding
                         (string->symbol (string-downcase value)))]
              [(header)
               (hash-set attrs 'header
                         (string->symbol (string-downcase value)))]
              ;; 栈帧分析方式与溢出去向 (docs/frame-ir-design.md 4.11); 取值在分配之前检查
              [(frame spill)
               (hash-set attrs key (string->symbol (string-downcase value)))]
              [else
               (error 'gnu-parser "invalid .function attribute: ~a" part)]))]
      [else
       (case (string->symbol (string-downcase part))
         [(export) (hash-set attrs 'export #t)]
         ;; 最后一项不返回 (调用不返回的函数): 不查函数末尾落出去
         [(noreturn) (hash-set attrs 'noreturn #t)]
         [(weak) (hash-set attrs 'binding 'weak)]
         [(header) (hash-set attrs 'header #t)]
         [(no-header noheader) (hash-set attrs 'no-header #t)]
         [else (error 'gnu-parser "invalid .function attribute: ~a" part)])])))

(define (split-function-attrs/signature text)
  (define trimmed (string-trim text))
  (define open-pos
    (for/first ([i (in-range (string-length trimmed))]
                #:when (char=? (string-ref trimmed i) #\())
      i))
  ;; 没有括号: 签名为 #f (没有声明签名), 与写了空表 () 区分
  (if open-pos
      (values (string-trim (substring trimmed 0 open-pos))
              (string-trim (substring trimmed open-pos)))
      (values trimmed #f)))

(define (make-function-items name attrs-text signature-text source line pending-align)
  ;; 括号后的尾随属性 (如 `(context c) export`) 并入 attrs-text
  (define-values (paren-text trailing-attrs) (split-signature-trailing (or signature-text "()")))
  (define full-attrs-text
    (string-trim (string-append (string-trim attrs-text) " " trailing-attrs)))
  (define parts (parse-paren-list paren-text ".function signature"))
  (define contexts (signature-context-names parts))
  (define params (parse-inline-params/parts (signature-param-parts parts) source line))
  ;; 不写参数表 (.function f export) 是没有声明签名: 不记 'function-params, 调用与返回处按
  ;; 契约 ABI 的 args/return 读 (保守), 与 .asmp.function 相同。写了 () 才是声明 "没有入参、
  ;; 没有返回": 原先两种写法都当成后者, ret 不读任何寄存器, mov x0, #77 之后 x0 被分给
  ;; 虚拟寄存器 (add x0, x8, #10)
  (define base-attrs (if signature-text
                         (hash-set (parse-function-attrs full-attrs-text)
                                   'function-params
                                   params)
                         (parse-function-attrs full-attrs-text)))
  (define attrs0 (if (null? contexts)
                     base-attrs
                     (hash-set base-attrs 'contexts contexts)))
  (define attrs (if pending-align
                    (hash-set attrs0 'align pending-align)
                    attrs0))
  (list (ast-directive 'function name attrs (loc source line))))

(define (parse-function-start rest source line st)
  (when (gnu-state-in-function? st)
    (error 'gnu-parser ".function cannot start before .end"))
  (define m (regexp-match managed-symbol-head-pattern rest))
  (unless m
    (error 'gnu-parser ".function needs a name"))
  (define name (parse-managed-symbol-token (cadr m) "function"))
  (define tail (string-trim (or (caddr m) "")))
  (define-values (attrs-text signature-text) (split-function-attrs/signature tail))
  (cond
    [(or (not signature-text) (inline-signature-complete? signature-text))
     (values (make-function-items name attrs-text signature-text source line (gnu-state-pending-align st))
             (struct-copy gnu-state st
                          [in-function? #t]
                          [current-function name]
                          [pending-align #f]))]
    [else
     (values '()
             (struct-copy gnu-state st
                          [pending-align #f]
                          [pending-function
                           (list name attrs-text (list signature-text) line (gnu-state-pending-align st))]))]))

(define (continue-function-signature text source line st)
  (match (gnu-state-pending-function st)
    [(list name attrs-text pieces start-line pending-align)
     (define pieces* (append pieces (list text)))
     (define signature-text (string-join pieces* " "))
     (if (inline-signature-complete? signature-text)
         (values (make-function-items name attrs-text signature-text source start-line pending-align)
                 (struct-copy gnu-state st
                              [in-function? #t]
                              [current-function name]
                              [pending-function #f]))
         (values '()
                 (struct-copy gnu-state st
                              [pending-function
                               (list name attrs-text pieces* start-line pending-align)])))]))

(define (parse-inline-function-start rest source line st)
  (define m (regexp-match managed-symbol-head-pattern rest))
  (unless m
    (error 'gnu-parser ".inline-function needs a name"))
  (define name (parse-managed-symbol-token (cadr m) "inline function"))
  (define signature-text (string-trim (or (caddr m) "()")))
  (define close? (gnu-state-in-function? st))
  (cond
    [(inline-signature-complete? signature-text)
     (values (make-inline-function-items name signature-text source line (gnu-state-pending-align st) close?)
             (struct-copy gnu-state st
                          [in-function? #t]
                          [current-function name]
                          [pending-align #f]))]
    [else
     (values (if close?
                 (list (ast-directive 'end-function #f '() (loc source line)))
                 '())
             (struct-copy gnu-state st
                          [in-function? #f]
                          [current-function #f]
                          [pending-align #f]
                          [pending-inline-function
                           (list name (list signature-text) line (gnu-state-pending-align st))]))]))

(define (continue-inline-function-signature text source line st)
  (match (gnu-state-pending-inline-function st)
    [(list name pieces start-line pending-align)
     (define pieces* (append pieces (list text)))
     (define signature-text (string-join pieces* " "))
     (if (inline-signature-complete? signature-text)
         (values (make-inline-function-items name signature-text source start-line pending-align #f)
                 (struct-copy gnu-state st
                              [in-function? #t]
                              [current-function name]
                              [pending-inline-function #f]))
         (values '()
                 (struct-copy gnu-state st
                              [pending-inline-function
                               (list name pieces* start-line pending-align)])))]))

(define (function-start-label? label st)
  ;; 数字局部标号 (1:) 不开函数 (评审 2 F-13: 顶层 1: 原先报 "function '1' 名字非法")
  (define local-label?
    (or (string-prefix? (symbol->string label) ".")
        (regexp-match? #rx"^[0-9]+$" (symbol->string label))))
  (and (eq? (gnu-state-section st) 'text)
       (or (set-member? (gnu-state-globals st) label)
           (set-member? (gnu-state-function-types st) label)
           (and (not (gnu-state-in-function? st))
                (not local-label?)))))

(define (start-function-items label st source line)
  ;; 'label-function: 由标号起头的普通 GNU 函数 (不是 .function / .asmp.function 声明的)
  (define attrs0
    (if (set-member? (gnu-state-globals st) label)
        (hash 'export #t 'label-function #t)
        (hash 'label-function #t)))
  (define attrs
    (if (gnu-state-pending-align st)
        (hash-set attrs0 'align (gnu-state-pending-align st))
        attrs0))
  (define close (if (gnu-state-in-function? st)
                    (list (ast-directive 'end-function #f '() (loc source line)))
                    '()))
  (define items
    (append close
            (list (ast-directive 'function label attrs (loc source line))
                  (ast-directive 'label label '() (loc source line)))))
  (values items
          (struct-copy gnu-state st
                       [in-function? #t]
                       [current-function label]
                       [label-function label]
                       [pending-align #f])))

;; .frame [N]  -> (ast-directive 'frame #f (list local-bytes) loc)
;;   local-bytes: 保留的 FP-relative 本地槽字节数 (无参数则 0)
(define (parse-frame-directive rest source line)
  (define trimmed (string-trim rest))
  (define local-bytes
    (cond
      [(string=? trimmed "") 0]
      [(parse-number-token trimmed) => values]
      [else (error 'gnu-parser "~a:~a: .frame 参数须为字节数, 得: ~a"
                   source line trimmed)]))
  (when (negative? local-bytes)
    (error 'gnu-parser "~a:~a: .frame 本地字节数不能为负: ~a" source line local-bytes))
  (ast-directive 'frame #f (list local-bytes) (loc source line)))

;; .local 名字, 字节数 [, 对齐]  -> (ast-directive 'local 名字 (list 字节数 对齐) loc)
;;   对齐默认取字节数与 8 的较小者向上到 2 的幂 (1、2、4、8); 取值在排槽时检查 (frame-locals.rkt)
(define (parse-local-directive rest source line)
  (define parts (filter (lambda (s) (not (string=? s "")))
                        (regexp-split #rx"[ \t,]+" (string-trim rest))))
  (define (num text what)
    (or (parse-number-token text)
        (error 'gnu-parser "~a:~a: .local 的~a须为整数, 得: ~a" source line what text)))
  (match parts
    [(list (pregexp #px"^[A-Za-z_][A-Za-z0-9_]*$" (list name)) bytes)
     (ast-directive 'local (string->symbol name) (list (num bytes "字节数") #f) (loc source line))]
    [(list (pregexp #px"^[A-Za-z_][A-Za-z0-9_]*$" (list name)) bytes align)
     (ast-directive 'local (string->symbol name) (list (num bytes "字节数") (num align "对齐")) (loc source line))]
    [_ (error 'gnu-parser "~a:~a: .local 的写法: .local 名字, 字节数 [, 对齐]; 得: ~a" source line (string-trim rest))]))

;; .alloca xN [, k]  -> (ast-directive 'alloca #f (list reg shift) loc)
;;   发射 `sub sp, sp, xN, lsl #k`; shift k 默认 0
(define (parse-alloca-directive rest source line)
  (define parts (filter (lambda (s) (not (string=? s "")))
                        (regexp-split #rx"[ \t,]+" (string-trim rest))))
  (when (null? parts)
    (error 'gnu-parser "~a:~a: .alloca 需要一个寄存器操作数" source line))
  (define reg (parse-reg (car parts) source line))
  (unless (and (gpr-kind? (ast-reg-kind reg)) (number? (ast-reg-id reg)))
    (error 'gnu-parser "~a:~a: .alloca 操作数须为物理 GPR, 得: ~a" source line (car parts)))
  (define shift
    (cond
      [(null? (cdr parts)) 0]
      [(parse-number-token (cadr parts)) => values]
      [else (error 'gnu-parser "~a:~a: .alloca 移位量须为整数, 得: ~a"
                   source line (cadr parts))]))
  (unless (<= 0 shift 4)
    (error 'gnu-parser "~a:~a: .alloca lsl 移位量须在 [0,4]: ~a" source line shift))
  (ast-directive 'alloca #f (list reg shift) (loc source line)))

(define (parse-save-load-directive kind rest source line)
  (define parts (regexp-split #rx"[ \t,]+" (string-trim rest)))
  (cond
    [(equal? parts '("all"))
     (ast-directive kind #f (list 'all (list 'auto)) (loc source line))]
    [else
     (define regs (map (lambda (p) (parse-reg p source line)) parts))
     (ast-directive kind #f (list regs (list 'unlimited)) (loc source line))]))

(define (parse-label-prefix text source line st)
  (let loop ([remaining (string-trim text)] [items '()] [state st])
    ;; 数字局部标号 1: 2: ... 的名字是 '|1|, 由 parser/util/local-refs.rkt 改成唯一的名字
    (define m (or (regexp-match #rx"^([A-Za-z_.$][A-Za-z0-9_.$]*):(.*)$" remaining)
                  (regexp-match #rx"^([0-9]+):(.*)$" remaining)))
    (if (not m)
        (values (reverse items) remaining state)
        (let* ([label (string->symbol (cadr m))]
               [rest (string-trim (caddr m))])
          (check-reserved-name label)
          ;; 数据段里定义的标号带 '(data): 函数中途切到 .rodata 定义的表不是代码位置,
          ;; tbl+8 的加数留给链接器 (parser/util/local-refs.rkt; 评审 2 F-2)
          (define-values (new-items new-state)
            (if (function-start-label? label state)
                (start-function-items label state source line)
                (values (list (ast-directive 'label label (if (eq? (gnu-state-section state) 'text) '() '(data))
                                             (loc source line)))
                        state)))
          (loop rest (append (reverse new-items) items) new-state)))))

(define (finish-gnu-state state source line-number)
  (cond
    [(gnu-state-pending-call state)
     (error 'gnu-parser "unterminated .call arguments")]
    [(gnu-state-pending-function state)
     (error 'gnu-parser "unterminated .function signature")]
    [(gnu-state-pending-inline-function state)
     (error 'gnu-parser "unterminated .inline-function signature")]
    [(gnu-state-in-function? state)
     (list (ast-directive 'end-function #f '() (loc source line-number)))]
    [else '()]))

;; ------------------------------------------------------------
;; 接口 (docs/system-design.md §2): parser/component/gnu-parser.rkt 实现, driver/wiring.rkt 装进系统
;; ------------------------------------------------------------
(require "../../system/util/interface.rkt")
(provide (struct-out parser-gnu-parser-impl)
         parse-gnu-line/state)
(define-interface parser-gnu-parser
  (parse-gnu-line/state line-text source line-number state))

;; ------------------------------------------------------------
;; 以下由 parser/component/gnu-parser.rkt 移来的纯定义 (评审 2 S-5)
(provide switch-to-text-section
         check-data-placement)

;; 函数里切回代码段: 发出 .section .text 记号, CFG 据此结束 "函数中途的数据段区间"
;; (区间里的数据与标号提到函数外; semantic/util/control-flow.rkt; 评审 2 F-2/F-16)
;; 切回代码段: 当前不在代码段时产生段项。函数外同样要: 模块项按顺序在全部函数之后输出,
;; 不产生段项时其后的 .inst、标号、数据留在前一个数据段 (评审 3 F-2: 原先只在函数里产生,
;; .rodata 之后的 .text; .Lstub: .inst … 落进 .rodata, ELF 运行 SIGILL)
;; 切到代码段 name: 从数据段切回, 或换到另一个代码段 (.text -> .text.hot) 时产生段项 (评审 3 F-14:
;; 原先代码段之间不产生段项, 段名一律当 .text)。换到另一个代码段时, 标号开始的函数 (GNU 写法, 可以
;; 没有 .size) 在此结束: 函数的代码不跨代码段, 下一个函数从新段的标号开始。.asmp.function 一类显式
;; 函数不在此结束, 中途换段由 CFG 报不支持。返回 (values 项 新状态)
(define (switch-to-text-section st source line name)
  (define other-text?
    (not (equal? (text-section-base name) (text-section-base (gnu-state-text-section st)))))
  (define marker
    (if (or (not (eq? (gnu-state-section st) 'text)) other-text?)
        (list (ast-directive 'section (if (default-text-section? name) ".text" name) '() (loc source line)))
        '()))
  (define close-label-function?
    (and other-text?
         (gnu-state-in-function? st)
         (eq? (gnu-state-label-function st) (gnu-state-current-function st))))
  (define st* (struct-copy gnu-state st [section 'text] [text-section name]))
  (if close-label-function?
      (values (cons (ast-directive 'end-function #f '() (loc source line)) marker)
              (struct-copy gnu-state st* [in-function? #f] [current-function #f]))
      (values marker st*)))

;; 函数里代码段的数据: rktasm 改变函数体的布局 (溢出代码、块重排、跳转补删), 数据在代码
;; 中间的位置与字节数都保不住; 原先 CFG 静默丢掉 (评审 2 F-16)。报错, 放到函数外或数据段
(define (check-data-placement st directive)
  (when (and (gnu-state-in-function? st) (eq? (gnu-state-section st) 'text))
    (error 'gnu-parser
           ".~a inside a function's code is not supported: rktasm rewrites the function body; put the data outside the function or in a data section"
           directive)))
