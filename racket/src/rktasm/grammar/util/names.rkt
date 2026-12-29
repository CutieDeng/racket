#lang racket/base

;; ============================================================
;; grammar/util/names.rkt - 架构名操作数 (纯)
;; ============================================================
;;
;; 解析器把不是寄存器、数、条件码、移位/扩展的标识符一律读成 ast-label。匹配到的编码
;; 在该位置是 <label> (分支目标、ADR/ADRP、LDR 字面量; MRS 里唯一取符号的 display)
;; 时才是符号; 其余位置 (屏障选项 ish、预取操作 pldl1keep、SVE 模式 vl8、
;; TLBI/DC/IC/AT 操作、BTI 目标、系统寄存器 ...) 是架构名, 改为 ast-name: 输出原样
;; (不加 Apple 的符号前缀 "_"), 不参与标号改名。
;;
;; architectural-names: grammar × ast-ins -> ast-ins。没有不带重定位的 ast-label
;; 操作数, 或没有编码匹配 (汇编器扩展写法) 时原样返回。
;;
;; 落在寄存器 display (<Xd>、<Vn>.<T> ...) 上的标号不改: 那是解析器没认出的寄存器
;; 写法, 改成架构名会让 use-def 与寄存器分配看不见这个寄存器。
;; architectural-names/labels 另外返回这些标号的名字, 由前端报错。
;;
;; 反过来, 寄存器名写在 <label> 位置 (cbz x0, b1; 标号叫 b1): 解析器读成寄存器, 输出
;; 原样, 而 b1: 的定义按标号改名, 引用成了未定义符号 (B1 时整块当不可达删掉)。clang 拒,
;; GNU as 收成外部符号的重定位; 按验收规则不收。register-names-at-labels 返回这些寄存器
;; 的写法, 由前端报错 (评审 2 V-5)。
;;
;; 标号取条件、移位、扩展名 (b lsl、b.eq ne、adr x0, Uxtw; 两个汇编器都当标号): 解析器先读成
;; ast-cond / ast-shift / ast-extend, 原先照此输出 (b LSL: 未定义符号), 定义处 lsl: 的块当不可达
;; 删掉 (评审 2 V-24 时发现)。keyword-labels 把落在 <label> 上的改回 ast-label。clang 在一部分位置
;; 把移位、扩展名读成移位/扩展 (cbz x0, lsl), keyword-names-at-labels 返回这些标号名, 由前端报错。

(require racket/list
         racket/match
         "../../parser/util/ast.rkt"
         "match.rkt"
         "use-def.rkt")

(provide architectural-names
         architectural-names/labels
         register-names-at-labels
         register-labels
         keyword-labels
         keyword-names-at-labels
         reserved-names-at-labels)

;; 寄存器 display: <Xd>、<Wn|WSP>、<Vt2>、<Zda>、<PNg>、<X(t+1)> ...; 不含 ZA 瓦片
;; (<ZAda> 裸写时读成标号, 是架构名)。按字段名判不行: PRFM 的 <prfop> 在 Rt 字段
(define register-display-rx #px"^<(?:(?:[WXBHSDQVZRP]|PN)[a-z0-9]|[WX]\\()")

(define (bare-label? op)
  (and (ast-label? op) (not (ast-label-reloc op)) (zero? (ast-label-addend op))))

(define (architectural-names g ins)
  (let-values ([(ins* _) (architectural-names/labels g ins)]) ins*))

;; (values ast-ins 落在寄存器 display 上的标号名表)
(define (architectural-names/labels g ins)
  (define ops (ast-ins-operands ins))
  (cond
    [(not (ormap bare-label? ops)) (values ins '())]
    [else
     (define-values (e binds spans) (instruction-match g ins))
     (cond
       [(not e) (values ins '())]
       [else
        (define (binding-at? span ok?)
          (for/or ([b (in-list binds)])
            (and (ok? b)
                 (< (binding-start b) (cdr span))
                 (> (binding-end b) (car span)))))
        (define (label-binding? b) (equal? (binding-display b) "<label>"))
        (define (register-binding? b)
          (regexp-match? register-display-rx (binding-display b)))
        (define-values (ops* bad)
          (for/fold ([acc '()] [bad '()] #:result (values (reverse acc) (reverse bad)))
                    ([op (in-list ops)] [span (in-list spans)])
            (cond
              [(not (bare-label? op)) (values (cons op acc) bad)]
              [(binding-at? span label-binding?) (values (cons op acc) bad)]
              [(binding-at? span register-binding?)
               (values (cons op acc) (cons (ast-label-name op) bad))]
              [else (values (cons (ast-name (ast-label-name op) (ast-label-loc op)) acc) bad)])))
        (values (struct-copy ast-ins ins [operands ops*]) bad)])]))

;; 可能取 <label> 的助记符 (分支、ADR/ADRP、LDR/LDRSW/PRFM 字面量、CMPBR)
(define label-mnemonic-rx #px"^(b|bc|bl|cbn?z|tbn?z|adrp?|ldr|ldrsw|prfm|cb[a-z]+|aut(ia|ib)sppc|reta[ab]sppc)$")

;; 寄存器在报错里的写法 (sp、wsp、xzr; 原先一律 "种类+号", sp 写成 "xsp")
(define (register-spelling op)
  (match (ast-reg-id op)
    ['sp (if (eq? (ast-reg-kind op) 'x) "sp" "wsp")]
    ['zr (if (eq? (ast-reg-kind op) 'x) "xzr" "wzr")]
    [id (format "~a~a" (ast-reg-kind op) id)]))

;; 寄存器名落在 <label> 上 (b z1、adr x0, x1; 标号叫这个名字), 两个汇编器当标号的: 改成 ast-label。
;; 实测 (clang 21 与 GNU as 2.42, 25 个名字 × 9 种标号位置, 2026-11-12): ADR/ADRP 的标号取任何
;; 寄存器名都收; 其余位置 SVE 的 z/p/pn (可带元素后缀、大写) 收, GPR/FPR 名 clang 拒 (由
;; register-names-at-labels 报)。名字取源行的写法 (spelling); 没有源行 (S 表达式) 时不改。
;; 评审 3 V-6: 原先这些都报 "标号不能取寄存器名; clang 拒"
(define (register-labels g ins spelling)
  (define ops (ast-ins-operands ins))
  (define m (symbol->string (ast-ins-mnemonic ins)))
  (cond
    [(not (and spelling (pair? ops) (ast-reg? (last ops))
               (regexp-match? label-mnemonic-rx m)
               (or (member m '("adr" "adrp")) (memq (ast-reg-kind (last ops)) '(z p pn)))
               (regexp-match? #px"^[A-Za-z_.$][A-Za-z0-9_.$]*$" spelling)))
     ins]
    [else
     (define-values (e binds spans) (instruction-match g ins))
     (define span (and e (last spans)))
     (if (and e (for/or ([b (in-list binds)])
                  (and (equal? (binding-display b) "<label>")
                       (< (binding-start b) (cdr span))
                       (> (binding-end b) (car span)))))
         (struct-copy ast-ins ins
                      [operands (append (drop-right ops 1)
                                        (list (ast-label (string->symbol spelling) #f 0 (ast-srcloc ins))))])
         ins)]))

;; 落在 <label> 上的寄存器操作数的写法 ("b1" ...)
(define (register-names-at-labels g ins)
  (define ops (ast-ins-operands ins))
  (cond
    ;; 正常写法里 <label> 是最后一个操作数 (标号); 最后一个是寄存器时才匹配
    [(not (and (regexp-match? label-mnemonic-rx (symbol->string (ast-ins-mnemonic ins)))
               (pair? ops) (ast-reg? (last ops))))
     '()]
    [else
     (define-values (e binds spans) (instruction-match g ins))
     (if (not e)
         '()
         (for/list ([op (in-list ops)] [span (in-list spans)]
                    #:when (and (ast-reg? op)
                                (for/or ([b (in-list binds)])
                                  (and (equal? (binding-display b) "<label>")
                                       (< (binding-start b) (cdr span))
                                       (> (binding-end b) (car span))))))
           (register-spelling op)))]))

;; 最后一个操作数是解析器认作条件、移位、扩展的词 (不带量) 且落在 <label> 上: 改成 ast-label。
;; spelling: 源行里这个操作数的原文 (标号区分大小写, 解析器的关键字已转小写, SVE 条件别名已换成
;; 条件码); 没有源行 (S 表达式) 或原文不是一个词时取关键字本身
(define (keyword-operand-name op)
  (cond
    [(ast-cond? op) (ast-cond-code op)]
    [(and (ast-shift? op) (not (ast-shift-amount op))) (ast-shift-kind op)]
    [(and (ast-extend? op) (not (ast-extend-amount op))) (ast-extend-kind op)]
    [else #f]))

(define (keyword-labels g ins spelling)
  (define ops (ast-ins-operands ins))
  (define kw (and (pair? ops) (keyword-operand-name (last ops))))
  (define label-mnemonic? (regexp-match? label-mnemonic-rx (symbol->string (ast-ins-mnemonic ins))))
  (define (last-at-label? e binds spans)
    (define span (and e (last spans)))
    (and e (for/or ([b (in-list binds)])
             (and (equal? (binding-display b) "<label>")
                  (< (binding-start b) (cdr span))
                  (> (binding-end b) (car span))))))
  (cond
    [(and kw label-mnemonic?)
     (define-values (e binds spans) (instruction-match g ins))
     (cond
       [(last-at-label? e binds spans)
        ;; 原文是这个词 (SVE 别名 first 读成 mi, 原文仍是 first)
        (define name (if (and spelling (regexp-match? #px"^[A-Za-z_.$][A-Za-z0-9_.$]*$" spelling))
                         spelling
                         (symbol->string kw)))
        (struct-copy ast-ins ins
                     [operands (append (drop-right ops 1)
                                       (list (ast-label (string->symbol name) #f 0 (ast-srcloc (last ops)))))])]
       [else ins])]
    ;; 词与 ± 加数之间有空白 (b lsl + 4、adr x0, mul - 4; 两个汇编器都当标号加常数): 解析器把
    ;; 这一个源操作数读成移位/扩展/MUL 与立即数两个操作数, 原先照此输出 b LSL #4 (两者都拒)。
    ;; 源操作数的原文是 "词 空白 ±..." 且改成标号加数后落在 <label> 上时改回 (评审 3 V-3)。
    ;; b lsl, 4 是两个源操作数, 原文 "4", 不改
    [(and label-mnemonic? spelling (>= (length ops) 2)
          (keyword-operand-name (list-ref ops (- (length ops) 2)))
          (ast-imm? (last ops))
          (regexp-match #px"^([A-Za-z]+)\\s+[+-]" spelling))
     => (lambda (m)
          (define kw-op (list-ref ops (- (length ops) 2)))
          (define cand
            (struct-copy ast-ins ins
                         [operands (append (drop-right ops 2)
                                           (list (ast-label (string->symbol (cadr m)) #f (ast-imm-value (last ops))
                                                            (ast-srcloc kw-op))))]))
          (define-values (e binds spans) (instruction-match g cand))
          (if (last-at-label? e binds spans) cand ins))]
    [else ins]))

;; clang 21 在不是第一个操作数的标号位置把移位、扩展名 (不分大小写, 可带加数) 读成移位/扩展:
;; cbz x0, lsl "expected #imm after shift specifier"、cbz x0, uxtw "expected label or encodable integer
;; pc offset"; CBZ/CBNZ/TBZ/TBNZ、LDR/LDRSW 字面量、CMPBR 都是。ADR/ADRP/PRFM 与第一个操作数
;; (b lsl、b.eq uxtw) 当标号; 条件名处处当标号; GNU as 2.42 全当标号 (2026-11-11 实测 595 个程序)。
;; 按验收规则拒: 返回标号名或 #f
(define clang-keyword-label-rx #px"^(?i:lsl|lsr|asr|ror|msl|[su]xt[bhwx])$")

(define (keyword-names-at-labels ins)
  (define ops (ast-ins-operands ins))
  (define m (symbol->string (ast-ins-mnemonic ins)))
  (and (>= (length ops) 2)
       (ast-label? (last ops))
       (not (ast-label-reloc (last ops)))
       (regexp-match? label-mnemonic-rx m)
       (not (member m '("adr" "adrp" "prfm")))
       (let ([n (format "~a" (ast-label-name (last ops)))])
         (and (regexp-match? clang-keyword-label-rx n) n))))

;; ZT0、NZCV、VGx2/VGx4、VG 作标号名 (不分大小写): ADR/ADRP 之外 clang 21 拒 ("expected label or
;; encodable integer pc offset" 一类), GNU as 2.42 收; 第一个操作数 (b zt0) 也拒。按验收规则拒:
;; 返回标号名或 #f (评审 3 V-6: 原先收, 改名后输出两者都能汇编)
(define clang-reserved-label-rx #px"^(?i:zt0|nzcv|vgx[24]|vg)$")

(define (reserved-names-at-labels ins)
  (define ops (ast-ins-operands ins))
  (define m (symbol->string (ast-ins-mnemonic ins)))
  (and (pair? ops)
       (ast-label? (last ops))
       (not (ast-label-reloc (last ops)))
       (regexp-match? label-mnemonic-rx m)
       (not (member m '("adr" "adrp")))
       (let ([n (format "~a" (ast-label-name (last ops)))])
         (and (regexp-match? clang-reserved-label-rx n) n))))
