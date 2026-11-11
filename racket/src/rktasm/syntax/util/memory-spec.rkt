#lang racket

;; ============================================================
;; syntax/util/memory-spec.rkt - 从 MRS 推出内存操作数的写法 (纯)
;; ============================================================
;;
;; 输入: 一个编码的汇编符号里内存操作数 "[" 与 "]" 之间的符号、encoded_in、
;; 编码固定位、助记符; 输出内存操作数的写法表 (constraint.rkt memory-relation):
;;
;;   base  : (x)            <Xn|SP>: X 寄存器或 SP
;;           (z 元素 ...)    <Zn>.T: 向量基址 (SVE gather)
;;   forms : 偏移写法的列表, 任一符合即可:
;;           (none)                      [base]
;;           (imm lo hi step)            [base, #imm], 字节, lo <= v <= hi, v 是 step 的倍数
;;           (imm-vl lo hi)              [base, #imm, MUL VL]
;;           (literal n)                 [base, #n] (CASP 的 #0)
;;           (reg (宽度 ...) (修饰 ...))  [base, Xm|Wm{, 修饰}]
;;           (zreg (元素 ...) (修饰 ...)) [base, Zm.T{, 修饰}]
;;           修饰: (关键字 宽度 (量 ...)), 关键字 "" 表示不写修饰; 量里 none 表示不写量
;;
;; 偏移的缩放 (access-scale) MRS 不记 (operation 为 "Not specified"), 按 ARM ARM
;; 的解码规则由编码固定位推出, 见各函数注释。推不出的形式返回 #f (不出约束)。

(provide memory-forms
         memory-operand-symbols
         access-scale
         offset-range)

;; ------------------------------------------------------------
;; 缩放
;; ------------------------------------------------------------

;; 偏移字段的缩放 (字节): fields 为偏移所在的编码字段, fixed 为编码固定位
;; (字段 -> 位串), mnemonic 为符号。#f 表示推不出
;;   imm12 (无符号偏移)   2^size; SIMD&FP (VR=1) 且 opc<1>=1、size=00 为 16 (Q)
;;   imm7 (成对)          GPR (VR=0): opc=00 或 01 (LDPSW) 为 4, opc=10 为 8;
;;                        SIMD&FP: 4 << opc, opc=11 (LDTP/STTP Q) 为 16
;;   imm9                 1 (LDUR/LDAPUR、前后变址); 标签指令 (STG 等) 为 16
;;   simm7 (STGP)         16
;;   S:imm9 (LDRAA/LDRAB) 8
;;   SVE imm5 (Zn 基址) / imm6 (LD1R*) 为元素访问大小 (助记符的 b/h/w/d)
;;   SVE imm4 (LD1RQ* / LD1RO*) 为 16 / 32
(define tag-mnemonics '(stg stzg st2g stz2g ldg stgp))

(define (access-scale mnemonic fields fixed)
  (define (fx f) (hash-ref fixed f #f))
  (cond
    [(memq mnemonic tag-mnemonics) 16]
    [(equal? fields '("imm12"))
     (define size (fx "size"))
     (define v (or (fx "VR") (fx "V")))
     (define opc (fx "opc"))
     (cond
       [(not (and size (regexp-match? #rx"^[01][01]$" size))) #f]
       [(and (equal? v "1") opc (regexp-match? #rx"^1" opc) (equal? size "00")) 16]
       [else (expt 2 (string->number size 2))])]
    [(equal? fields '("imm7"))
     (define v (or (fx "VR") (fx "V")))
     (define opc (fx "opc"))
     (cond
       [(not (and opc (regexp-match? #rx"^[01][01]$" opc))) #f]
       [(equal? v "1") (if (equal? opc "11") 16 (arithmetic-shift 4 (string->number opc 2)))]
       [(equal? v "0") (if (regexp-match? #rx"^1" opc) 8 4)]
       [else #f])]
    [(equal? fields '("imm9")) 1]
    [(equal? fields '("S" "imm9")) 8]
    [(member fields '(("imm5") ("imm6"))) (sve-element-bytes mnemonic)]
    [(equal? fields '("imm4"))
     (cond
       [(regexp-match? #rx"^ld1rq" (symbol->string mnemonic)) 16]
       [(regexp-match? #rx"^ld1ro" (symbol->string mnemonic)) 32]
       [else #f])]
    [else #f]))

;; SVE 访存助记符的元素大小: ld1b/ld1sb/ldff1h/st1w/prfd/ld1rd ...
(define (sve-element-bytes mnemonic)
  (match (regexp-match #rx"^(?:ld|st|ldff|ldnf|ldnt|stnt)1r?s?([bhwdq])$|^prf([bhwd])$"
                       (symbol->string mnemonic))
    [(list _ a b)
     (case (or a b)
       [("b") 1] [("h") 2] [("w") 4] [("d") 8] [("q") 16] [else #f])]
    [_ #f]))

;; 字段宽度给出的取值范围 (乘以缩放)
(define (offset-range width signed? scale)
  (if signed?
      (list (* scale (- (expt 2 (sub1 width)))) (* scale (sub1 (expt 2 (sub1 width)))))
      (list 0 (* scale (sub1 (expt 2 width))))))

;; ------------------------------------------------------------
;; 括号内符号 -> 写法
;; ------------------------------------------------------------

;; 记号:
;;   (lit 字符串)                     字面量 (",", ".", "LSL", "MUL", "VL", "0" ...)
;;   (reg display)                    寄存器 (<Xn|SP>, <Xm>, <Wm>, <Zm> ...)
;;   (imm display 字段 signed?)       立即数 (<pimm>, <simm>, <imm>, <amount> ...)
;;   (choice display (字面量 ...))    单字面量候选的选项 (<extend>, <mod>, <T>, <amount>)
(define cosmetic '("hash" "OPT_SPACE" "SPACE"))

(define (rule-of rules rid)
  (let ([r (hash-ref rules (string->symbol rid) #f)]) (and (hash? r) r)))

(define (symbols-of x)
  (let ([s (and (hash? x) (hash-ref x 'symbols #f))])
    (cond [(list? s) s] [(hash? s) (symbols-of s)] [else '()])))

(define (rule-type r) (hash-ref r '_type #f))

;; 立即数字面量的 "#" 前缀 ('#0')
(define (strip-hash l)
  (if (regexp-match? #rx"^#" l) (substring l 1) l))

;; 汇编符号里内存操作数的内容: 从第 start 个符号 (字面量 "[") 之后到配对的 "]"。
;; 字面量可以把 "]" 连在内容后 ('3]', '.D]'): 取 "]" 之前的部分。返回
;; (values 内容符号 "]"所在符号的序号) 或 (values #f #f)
(define (memory-operand-symbols syms start)
  (let loop ([i (add1 start)] [acc '()])
    (cond
      [(>= i (length syms)) (values #f #f)]
      [else
       (define s (list-ref syms i))
       (define v (and (equal? (hash-ref s '_type #f) "Instruction.Symbols.Literal")
                      (hash-ref s 'value #f)))
       (cond
         [(and (string? v) (regexp-match #rx"^([^]]*)\\]" v))
          => (lambda (m)
               (values (reverse (if (string=? (cadr m) "")
                                    acc
                                    (cons (hash-set s 'value (cadr m)) acc)))
                       i))]
         [(and (string? v) (regexp-match? #rx"\\[" v)) (values #f #f)]
         [else (loop (add1 i) (cons s acc))])])))

;; 规则展开出的字面量串; 含数值记号或选项时 #f
(define (rule-literals rules syms)
  (let loop ([syms syms] [acc '()])
    (match syms
      ['() (reverse acc)]
      [(cons s rest)
       (define rid (and (equal? (hash-ref s '_type #f) "Instruction.Symbols.RuleReference")
                        (hash-ref s 'rule_id #f)))
       (cond
         [(equal? (hash-ref s '_type #f) "Instruction.Symbols.Literal")
          (loop rest (cons (strip-hash (hash-ref s 'value "")) acc))]
         [(member rid cosmetic) (loop rest acc)]
         [(equal? rid "COMMA") (loop rest (cons "," acc))]
         [(and rid (rule-of rules rid))
          => (lambda (r)
               (and (equal? (rule-type r) "Instruction.Rules.Rule")
                    (let ([inner (rule-literals rules (symbols-of (hash-ref r 'symbols #f)))])
                      (and inner (loop rest (append (reverse inner) acc))))))]
         [else #f])])))

;; 规则展开出的数值记号 (UInteger / SInteger); 否则 #f
(define (rule-number-token rules r)
  (match (symbols-of (hash-ref r 'symbols #f))
    [(list s)
     (define rid (hash-ref s 'rule_id #f))
     (cond
       [(member rid '("UInteger" "SInteger")) rid]
       [(and rid (rule-of rules rid))
        => (lambda (r2)
             (and (equal? (rule-type r2) "Instruction.Rules.Rule") (rule-number-token rules r2)))]
       [else #f])]
    [_ #f]))

;; 符号序列 -> 记号序列的列表 (无 display 的选项按候选分支)
(define (token-sequences rules encoded-in syms)
  (define (fields-of d)
    (for/list ([f (in-list (hash-ref encoded-in (string->symbol d) '()))]) (hash-ref f 'value #f)))
  (let walk ([syms syms])
    (match syms
      ['() '(())]
      [(cons s rest)
       (define tails (walk rest))
       (define heads
         (cond
           [(equal? (hash-ref s '_type #f) "Instruction.Symbols.Literal")
            (list (list `(lit ,(strip-hash (hash-ref s 'value "")))))]
           [else
            (define rid (hash-ref s 'rule_id #f))
            (define r (and rid (rule-of rules rid)))
            (define d (and r (hash-ref r 'display #f)))
            (cond
              [(member rid cosmetic) '(())]
              [(equal? rid "COMMA") (list (list '(lit ",")))]
              [(not r) (list (list `(unknown ,rid)))]
              [(string? d)
               (define lits
                 (and (equal? (rule-type r) "Instruction.Rules.Choice")
                      (for/list ([c (in-list (hash-ref r 'choices '()))])
                        (match (rule-literals rules (symbols-of c))
                          [(list l) l]
                          [_ #f]))))
               (define single (and (equal? (rule-type r) "Instruction.Rules.Rule")
                                   (rule-literals rules (symbols-of (hash-ref r 'symbols #f)))))
               (define num (and (equal? (rule-type r) "Instruction.Rules.Rule")
                                (rule-number-token rules r)))
               (cond
                 [num (list (list `(imm ,d ,(fields-of d) ,(equal? num "SInteger"))))]
                 [(and lits (pair? lits) (andmap values lits)
                       (not (regexp-match? #rx"^<[XWZ]" d)))
                  (list (list `(choice ,d ,lits)))]
                 [(and single (= (length single) 1) (not (regexp-match? #rx"^<[XWZ]" d)))
                  (list (list `(lit ,(car single))))]
                 [else (list (list `(reg ,d)))])]
              [(equal? (rule-type r) "Instruction.Rules.Choice")
               (append* (for/list ([c (in-list (hash-ref r 'choices '()))])
                          (walk (symbols-of c))))]
              [(equal? (rule-type r) "Instruction.Rules.Rule")
               (walk (symbols-of (hash-ref r 'symbols #f)))]
              [else (list (list `(unknown ,rid)))])]))
       (for*/list ([h (in-list heads)] [t (in-list tails)]) (append h t))])))

;; 内存操作数的写法: (list base forms) 或 #f
;;   syms: "[" 之后、"]" 之前的符号; widths: 字段名 -> 位宽
(define (memory-forms rules encoded-in widths fixed mnemonic syms)
  (define seqs (token-sequences rules encoded-in syms))
  (define parsed (for/list ([seq (in-list seqs)]) (parse-sequence seq mnemonic widths fixed)))
  (cond
    [(or (null? parsed) (memv #f parsed)) #f]
    [else
     (define bases (remove-duplicates (map car parsed)))
     (and (= (length bases) 1)
          (list (car bases)
                (remove-duplicates (append-map cdr parsed))))]))

;; 一条记号序列 -> (list* base forms) 或 #f
(define (parse-sequence seq mnemonic widths fixed)
  (define (element-literal? l) (regexp-match? #rx"^[0-9]*[BHSDQ]$" l))
  (define (elements-after rest)
    ;; ". T" / ".T": 返回 (values 元素列表 剩余)
    (match rest
      [(list* `(lit ".") `(lit ,e) more) #:when (element-literal? e) (values (list e) more)]
      [(list* `(lit ".") `(choice ,_ ,ls) more) (values ls more)]
      [(list* `(lit ,e) more) #:when (regexp-match? #rx"^\\.[0-9]*[BHSDQ]$" e)
                              (values (list (substring e 1)) more)]
      [_ (values #f rest)]))
  (define-values (base rest)
    (match seq
      [(cons `(reg ,d) more)
       (cond
         [(equal? d "<Xn|SP>") (values '(x) more)]
         [(regexp-match? #rx"^<Z" d)
          (define-values (els more2) (elements-after more))
          (values (and els `(z ,@els)) more2)]
         [else (values #f more)])]
      [_ (values #f seq)]))
  (and base
       (let ([forms (parse-offset rest mnemonic widths fixed)])
         (and forms (cons base forms)))))

;; 偏移部分 -> 写法的列表 或 #f
;; 无符号缩放偏移 (imm12) 另收 [-256, 255] 的非缩放偏移: clang 与 GNU as 都把
;; 这样的 LDR/STR 换成 LDUR/STUR (PRFM 换 PRFUM 只有 GNU as 收, 不算)
(define (parse-offset rest mnemonic widths fixed)
  (match rest
    ['() '((none))]
    [(list `(lit ",") `(imm ,_ ,fields ,signed?) `(lit ",") `(lit "MUL") `(lit "VL"))
     (define w (fields-width fields widths fixed))
     (and w `((imm-vl ,@(offset-range w signed? 1))))]
    [(list `(lit ",") `(imm ,_ ,fields ,signed?))
     (define w (fields-width fields widths fixed))
     (define scale (access-scale mnemonic fields fixed))
     (and w scale
          (cons `(imm ,@(offset-range w signed? scale) ,scale)
                (if (and (equal? fields '("imm12")) (not (eq? mnemonic 'prfm)))
                    '((imm -256 255 1))
                    '())))]
    [(list `(lit ",") `(lit ,n)) #:when (string->number n)
     `((literal ,(string->number n)))]
    [(list* `(lit ",") `(reg ,d) more)
     (cond
       [(regexp-match? #rx"^<Z" d)
        (define-values (els more2)
          (match more
            [(list* `(lit ".") `(lit ,e) m) (values (list e) m)]
            [(list* `(lit ".") `(choice ,_ ,ls) m) (values ls m)]
            [(list* `(lit ,e) m) #:when (regexp-match? #rx"^\\.[0-9]*[BHSDQ]$" e)
                                 (values (list (substring e 1)) m)]
            [_ (values #f more)]))
        (define mods (parse-modifiers more2 'z))
        (and els mods `((zreg ,els ,mods)))]
       [(member d '("<Xm>" "<Wm>"))
        (define mods (parse-modifiers more (if (equal? d "<Xm>") 'x 'w)))
        (and mods `((reg ,mods)))]
       [else #f])]
    [_ #f]))

;; 寄存器偏移之后的修饰: ((关键字 宽度 (量 ...)) ...) 或 #f
;;   width: 'x / 'w 为偏移寄存器写在 MRS 里的宽度; 'z 为向量 (不分宽度)
;;   GPR 偏移的宽度随关键字: UXTW/SXTW 用 W, 其余 (LSL/SXTX/不写) 用 X
(define (parse-modifiers rest width)
  (define (reg-width kw)
    (cond
      [(eq? width 'z) 'z]
      [(member kw '("UXTW" "SXTW")) 'w]
      [else 'x]))
  (define (amounts-of toks)
    (match toks
      ['() '(none)]
      [(list `(lit ,n)) #:when (string->number n) (list (string->number n))]
      [(list `(lit ,n) `(lit ,m)) #:when (and (string->number n) (string->number m)) #f]
      [(list `(choice ,_ ,ls)) #:when (andmap string->number ls) (map string->number ls)]
      [(list `(imm ,_ ,_ ,_)) #f]
      [_ #f]))
  (match rest
    ;; 不写修饰的 X 偏移也收 LSL #0 (clang 与 GNU as 都收 [x0, x1, lsl #0])
    ['() (if (eq? width 'z)
             (list (list "" 'z '(none)))
             (list (list "" (reg-width "") '(none)) (list "LSL" 'x '(0))))]
    [(list* `(lit ",") kw-tok amount-toks)
     (define kws
       (match kw-tok
         [`(lit ,k) (list k)]
         [`(choice ,_ ,ls) ls]
         [_ #f]))
     (define amounts (amounts-of amount-toks))
     (and kws amounts
          (for*/list ([k (in-list kws)]
                      ;; LSL 须写量 (clang 与 GNU as 都不收 [x1, x2, lsl])
                      [as (in-value (if (equal? (string-upcase k) "LSL") (remq 'none amounts) amounts))]
                      #:when (pair? as))
            (list (string-upcase k) (reg-width (string-upcase k)) as)))]
    [_ #f]))

;; 偏移字段的总位宽; 字段缺失或被编码固定时 #f
(define (fields-width fields widths fixed)
  (and (pair? fields) (andmap string? fields)
       ;; fixed 含部分固定的位串 ("xx1"); 只有不含 x 的才算固定
       (not (ormap (lambda (f) (let ([b (hash-ref fixed f #f)]) (and b (not (regexp-match? #rx"x" b)))))
                   fields))
       (andmap (lambda (f) (hash-ref widths f #f)) fields)
       (for/sum ([f (in-list fields)]) (hash-ref widths f))))
