#lang racket/base

;; ============================================================
;; grammar/util/compile.rkt - MRS Instructions.json -> 汇编语法数据 (纯)
;; ============================================================
;;
;; 输入是读好的 JSON (jsexpr); 输出:
;;
;;   (assembly-grammar
;;    (tokens (名字 正则) ...)                     MRS 终结符 (UInteger, SPACE, COMMA ...)
;;    (rules (规则名 rule   display 符号表) ...    序列规则; symbols 为 null 时符号表为 ()
;;           (规则名 choice display (符号表 ...)) ...)  选项规则, 每个候选一个符号表
;;    (encodings (编码名 父编码名|#f 符号表 encoded-in 字段宽度 固定位 指令组) ...))
;;
;; 符号: 字符串为字面量, 符号 (symbol) 为规则引用。display 为字符串或 #f。
;;   encoded-in: ((display 字段 ...) ...)
;;   字段宽度  : ((字段 . 位宽) ...)
;;   固定位    : ((字段 . 位串) ...), 位串不含引号, 可含 x; 别名代入 condition 的
;;               "字段 == '位串'" (含 && 连接)
;;   指令组    : 指令在 A64 指令组树里的路径, 如 "ldst/memop"、"sve/sve_memcld/sve_mem_cld_si"
;;               (别名取父指令的); grammar/util/effects.rkt 按它分访存与屏障
;; 只收 A64 指令集里的编码与别名, 以及它们可达的规则。
;;
;; <systemreg> 选项 (MRS/MSR/MRRS/MSRR) 在 Instructions.json 里只列两个代表名
;; (ACTLR_EL3、ACTLR_EL2); 全部具名系统寄存器在 Registers.json。system-registers
;; 给出时 (名字列表, 由 driver 从 Registers.json 导出的 sysreg-table.rktd 读),
;; 这些选项的候选换成每个名字一个字面量。名字到 op0/op1/CRn/CRm/op2 的编码仍由
;; syntax/sysreg.rkt 查; 语法只判写法。

(require racket/list
         racket/match
         racket/set
         racket/string)

(provide compile-grammar)

;; system-register-access: 名字 -> (mrs msr mrrs msrr 的子集), 给 MRS/MSR/MRRS/MSRR 各自的
;; <systemreg> 只留能那样访问的 (sysreg-access.rktd)
(define (compile-grammar json #:system-registers [system-registers #f]
                         #:system-register-access [access #f])
  (define rules (hash-ref json 'assembly_rules))
  (define a64
    (for/first ([c (in-list (hash-ref json 'instructions))]
                #:when (equal? (hash-ref c 'name #f) "A64"))
      c))
  (define encodings (collect-encodings a64))
  (define reachable
    (for*/fold ([seen (set)]) ([e (in-list encodings)]
                               [s (in-list (encoding-symbols (car e)))])
      (reach rules s seen)))
  (define compiled-rules
    (for/list ([rid (in-list (sort (set->list reachable) symbol<?))]
               #:unless (equal? (hash-ref (hash-ref rules rid) '_type #f)
                                "Instruction.Rules.Token"))
      (with-system-registers (compile-rule rid (hash-ref rules rid)) system-registers)))
  (define compiled-encodings
    (for/list ([e (in-list encodings)])
      (match-define (list node parent group) e)
      (append (compile-encoding node parent)
              (list group (condition-excluded (hash-ref (or parent node) 'condition #f))))))
  ;; (编码 . 新增规则)
  (define corrected-encodings (map (correct-encoding compiled-rules access) compiled-encodings))
  (define extra-rules
    (let ([seen (make-hash)])
      (for*/list ([ce (in-list corrected-encodings)] [r (in-list (cdr ce))]
                  #:unless (hash-ref seen (car r) #f))
        (hash-set! seen (car r) #t)
        r)))
  `(assembly-grammar
    (tokens
     ,@(for/list ([(k r) (in-hash rules)]
                  #:when (equal? (hash-ref r '_type #f) "Instruction.Rules.Token"))
         (list k (hash-ref r 'pattern ""))))
    (rules ,@(append (map correct-rule compiled-rules) corrected-rules extra-rules))
    (encodings ,@(map car corrected-encodings))))

;; ------------------------------------------------------------
;; MRS 数据的更正 (评审 1 C 组)
;; ------------------------------------------------------------
;; 1. FMOV (标量/向量, 立即数) 的 <imm> 是浮点常数, MRS 写成 SInteger (SVE 的 FMOV/FDUP/
;;    FCPY 写成 Real): 换成 Real, 能写 #1.0、#-0.5 (取值能否编码由 check.rkt 查)
;; 2. 'GCSPOPM' SPACE 可选组, 而可选组自己以 SPACE 开头 (GCSPOPM、TEXIT): 去掉外面的
;;    SPACE, 否则 "gcspopm x2" 要两段空白
;; 3. ZERO 的 <mask>: .S/.D 有瓦片列表, .H 只有单个 (clang 与 GNU as 都收 {za0.h, za1.h}):
;;    补 .H 列表
;; 4. DSB 的 nXS 形式还有 #<imm> 写法 (#16、#20、#24、#28; ARM ARM): 补上
;; 6. MRS/MSR/MRRS/MSRR 共用一份 <systemreg>: 按访问分开 (MRS 只收可读的、MSR 只收可写的、
;;    MRRS/MSRR 只收 128 位的; clang 拒, GNU as 收; 评审 1 R1-12、R1-13)
;; 5. 通用寄存器写成 ("X" 数)/("W" 数) 的规则 (<Xd>、<Xm>、<Wdn> ...): 31 号是 XZR/WZR, 但 MRS
;;    只在部分编码另列 XZR 候选, 其余 xzr 写不进去 (rdvl xzr、ld1b {..}, pn8/z, [sp, xzr]、
;;    whilelo {p0.s, p1.s}, xzr, x1 两个汇编器都收; 评审 2 V-10: C 组 no-syntax 改拒后这些行
;;    被拒, 原先回退旧实现收下)。换成另加 XZR/WZR 候选的副本 (原规则别处也用); <Xn|SP> 一类
;;    (31 号是 SP) 与已有 XZR 候选的不加。31 号另有含义的 (后变址的 Xm 一类) 由 check.rkt 拒;
;;    成对规则 (CASP、MRRS/MSRR、SYSP/TLBIP) 由 check.rkt 的序列检查按 31 号查
;; 7. SVE 的 <pattern>、<prfop> 的数值写法是 #<uimm5>/#<uimm4> (ARM ARM; 两个汇编器都收
;;    cntb x0, #31), MRS 写成不带 # 的整数: 补可省的 #
(define fp-constant-encodings
  #rx"^FMOV_[HSD]_floatimm$|^FMOV_asimdimm_(H_h|S_s|D2_d)$")

(define corrected-rules
  '((fp_const_imm rule "<imm>" (Real))
    (H_tile_list rule #f (H_tile_list_rec))
    (H_tile_list_rec choice #f ((ZAn_H COMMA H_tile_list_rec) (ZAn_H)))
    (dsb_nxs_choice choice #f ((imm2_option "nXS") (hash dsb_nxs_imm)))
    (dsb_nxs_imm rule "<imm>" (UInteger))))

;; 规则的更正 (上面 3: <mask> 的 .H 候选换成列表; 7: <pattern>、<prfop> 的 #)
(define (correct-rule r)
  (match r
    [(list 'mask__2 'choice d alts)
     (list 'mask__2 'choice d (for/list ([a (in-list alts)]) (if (equal? a '(ZAn_H)) '(H_tile_list) a)))]
    [(list (and n (or 'pattern_uimm5 'prfop_uimm4)) 'rule d '(UInteger))
     (list n 'rule d '(hash UInteger))]
    [_ r]))

(define ((correct-encoding rules [access #f]) enc)
  (match-define (list id parent symbols encoded-in widths fixed group excluded) enc)
  (define rule-of (for/hash ([r (in-list rules)]) (values (car r) r)))
  (define (display-of s) (let ([r (hash-ref rule-of s #f)]) (and r (caddr r))))
  ;; 候选为空, 或只由空规则 (Rt_default 一类缺省值) 组成
  (define (empty-alt? a)
    (for/and ([x (in-list a)])
      (match (hash-ref rule-of x #f) [(list _ 'rule _ '()) #t] [_ #f])))
  (define (starts-with-space? s)
    (match (hash-ref rule-of s #f)
      [(list _ 'choice _ alts)
       (and (for/or ([a (in-list alts)]) (and (pair? a) (eq? (car a) 'SPACE)))
            (for/and ([a (in-list alts)]) (or (empty-alt? a) (eq? (car a) 'SPACE))))]
      [_ #f]))
  (define symbols1
    (if (regexp-match? fp-constant-encodings id)
        (for/list ([s (in-list symbols)])
          (if (and (symbol? s) (equal? (display-of s) "<imm>")) 'fp_const_imm s))
        symbols))
  (define symbols2
    (let loop ([ss symbols1])
      (match ss
        [(list* 'SPACE (? symbol? x) rest) #:when (starts-with-space? x) (cons x (loop rest))]
        [(cons s rest) (cons s (loop rest))]
        ['() '()])))
  (define-values (symbols3 encoded-in3)
    (if (equal? id "DSB_BOn_barriers")
        (values (let loop ([ss symbols2])
                  (match ss
                    [(list* 'imm2_option "nXS" rest) (cons 'dsb_nxs_choice rest)]
                    [(cons x rest) (cons x (loop rest))]
                    ['() '()]))
                (sort (cons '("<imm>" "imm2") encoded-in) string<? #:key car))
        (values symbols2 encoded-in)))
  (define new-rules '())
  ;; 31 号是 SP 的位置 (<Xn|SP>、<n|SP>、display 为 #f 而候选里有 SP 的), 与已列 XZR/WZR 候选的
  (define (literal-alt? a lits)
    (match a
      [(list (? symbol? x)) (match (hash-ref rule-of x #f) [(list _ 'rule _ (list (? string? l))) (member l lits)] [_ #f])]
      [(list (? string? l)) (member l lits)]
      [_ #f]))
  (define (keep-as-is? r)
    (match r
      [(list _ _ (? string? d) _) #:when (regexp-match? #rx"SP" d) #t]
      [(list _ 'choice _ alts) (for/or ([a (in-list alts)]) (literal-alt? a '("SP" "WSP" "XZR" "WZR")))]
      [_ #f]))
  ;; display 对应字段的总位数 (<Wv> 一类 2 位的选择寄存器写不出 31 号, 不加)
  (define (field-bits d)
    (define fs (cond [(and d (assoc d encoded-in)) => cdr] [else #f]))
    (and fs (for/sum ([f (in-list fs)]) (cond [(assoc f widths) => cdr] [else 0]))))
  ;; 递归规则 (瓦片列表一类) 处理中再遇到时按原样 (它们不含通用寄存器)
  (define zr-memo (make-hash))
  (define (zr-copy s [disp #f])
    (define key (cons s disp))
    (cond
      [(hash-ref zr-memo key #f) => values]
      [else
       (hash-set! zr-memo key s)
       (define r (zr-copy* s disp))
       (hash-set! zr-memo key r)
       r]))
  (define (zr-copy* s disp0)
    (define rule (hash-ref rule-of s #f))
    (define disp (or (and rule (caddr rule)) disp0))
    (match rule
      [(? keep-as-is?) s]
      [(list _ 'rule d (list (and r (or "X" "W")) 'UInteger))
       #:when (memv (field-bits disp) '(#f 5))
       (define id* (string->symbol (format "~a/zr" s)))
       (set! new-rules (cons (list id* 'choice d (list (list r 'UInteger) (list (string-append r "ZR"))))
                             new-rules))
       id*]
      [(list _ kind d body)
       #:when (memq kind '(rule choice))
       (define (walk syms) (for/list ([x (in-list syms)]) (if (symbol? x) (zr-copy x disp) x)))
       (define body* (if (eq? kind 'rule) (walk body) (map walk body)))
       (cond
         [(equal? body* body) s]
         [else
          (define id* (string->symbol (format "~a/zr" s)))
          (set! new-rules (cons (list id* kind d body*) new-rules))
          id*])]
      [_ s]))
  (define symbols4 (for/list ([x (in-list symbols3)]) (if (symbol? x) (zr-copy x) x)))
  (define access-kind
    (and access (cond [(regexp-match #rx"^(MRS|MSR|MRRS|MSRR)_(RS|SR)_systemmove" id)
                       => (lambda (m) (string->symbol (string-downcase (cadr m))))]
                      [else #f])))
  (define (sysreg-copy s)
    (match (hash-ref rule-of s #f)
      [(list _ 'choice "<systemreg>" alts)
       (define id* (string->symbol (format "~a/~a" s access-kind)))
       (set! new-rules
             (cons (list id* 'choice "<systemreg>"
                         (for/list ([a (in-list alts)]
                                    #:when (memq access-kind
                                                 (hash-ref access (string-upcase (car a)) '())))
                           a))
                   new-rules))
       id*]
      [(list _ kind d body)
       #:when (memq kind '(rule choice))
       (define (walk syms) (for/list ([x (in-list syms)]) (if (symbol? x) (sysreg-copy x) x)))
       (define body* (if (eq? kind 'rule) (walk body) (map walk body)))
       (cond
         [(equal? body* body) s]
         [else
          (define id* (string->symbol (format "~a/~a" s access-kind)))
          (set! new-rules (cons (list id* kind d body*) new-rules))
          id*])]
      [_ s]))
  (define symbols5 (if access-kind (for/list ([x (in-list symbols4)]) (if (symbol? x) (sysreg-copy x) x)) symbols4))
  (cons (list id parent symbols5 encoded-in3 widths fixed group excluded) new-rules))

;; <systemreg> 选项的候选 -> 每个具名系统寄存器一个字面量 (大写, 按名排序)
(define (with-system-registers r names)
  (match r
    [(list rid 'choice "<systemreg>" _)
     #:when names
     (list rid 'choice "<systemreg>"
           (for/list ([n (in-list (sort (map string-upcase names) string<?))]) (list n)))]
    [_ r]))

;; ((节点 父节点|#f 指令组) ...): 指令与其别名 (别名的编码取父指令); 指令组为
;; 指令组名的路径 (不含指令集 A64)
(define (collect-encodings set-node)
  (let walk ([n set-node] [path '()])
    (cond
      [(not (hash? n)) '()]
      [else
       (match (hash-ref n '_type #f)
         ["Instruction.InstructionSet"
          (append-map (lambda (c) (walk c path)) (hash-ref n 'children '()))]
         ["Instruction.InstructionGroup"
          (define p (append path (list (format "~a" (hash-ref n 'name "")))))
          (append-map (lambda (c) (walk c p)) (hash-ref n 'children '()))]
         ["Instruction.Instruction"
          (define group (string-join path "/"))
          (cons (list n #f group)
                (for/list ([c (in-list (let ([l (hash-ref n 'children '())]) (if (list? l) l '())))]
                           #:when (and (hash? c)
                                       (equal? (hash-ref c '_type #f) "Instruction.InstructionAlias")))
                  (list c n group)))]
         [_ '()])])))

(define (symbol-list x)
  (let ([s (and (hash? x) (hash-ref x 'symbols #f))])
    (cond [(list? s) s] [(hash? s) (symbol-list s)] [else '()])))

(define (encoding-symbols node) (symbol-list (hash-ref node 'assembly (hash))))

(define (compile-symbol s)
  (match (hash-ref s '_type #f)
    ["Instruction.Symbols.Literal" (hash-ref s 'value "")]
    ["Instruction.Symbols.RuleReference" (string->symbol (hash-ref s 'rule_id ""))]
    [other (error 'compile-grammar "未知符号类型: ~a" other)]))

(define (reach rules s seen)
  (match (hash-ref s '_type #f)
    ["Instruction.Symbols.RuleReference"
     (define rid (string->symbol (hash-ref s 'rule_id "")))
     (cond
       [(set-member? seen rid) seen]
       [else
        (define r (hash-ref rules rid))
        (define seen2 (set-add seen rid))
        (match (hash-ref r '_type #f)
          ["Instruction.Rules.Rule"
           (for/fold ([acc seen2]) ([x (in-list (symbol-list (hash-ref r 'symbols #f)))])
             (reach rules x acc))]
          ["Instruction.Rules.Choice"
           (for*/fold ([acc seen2])
                      ([c (in-list (hash-ref r 'choices '()))]
                       [x (in-list (symbol-list c))])
             (reach rules x acc))]
          [_ seen2])])]
    [_ seen]))

(define (rule-display r)
  (let ([d (hash-ref r 'display #f)]) (and (string? d) d)))

(define (compile-rule rid r)
  (match (hash-ref r '_type #f)
    ["Instruction.Rules.Rule"
     (list rid 'rule (rule-display r) (map compile-symbol (symbol-list (hash-ref r 'symbols #f))))]
    ["Instruction.Rules.Choice"
     (list rid 'choice (rule-display r)
           (for/list ([c (in-list (hash-ref r 'choices '()))])
             (map compile-symbol (symbol-list c))))]))

(define (compile-encoding node parent)
  (define encoding (hash-ref (or parent node) 'encoding (hash)))
  (define values-list (hash-ref encoding 'values '()))
  (define widths
    (for*/list ([f (in-list values-list)]
                [name (in-value (hash-ref f 'name #f))]
                #:when name)
      (cons name (hash-ref (hash-ref f 'range (hash)) 'width 0))))
  (define condition-fixed (if parent (condition-fields (hash-ref node 'condition #f)) '()))
  (define fixed
    (for*/list ([f (in-list values-list)]
                [name (in-value (hash-ref f 'name #f))]
                [v (in-value (hash-ref (hash-ref f 'value (hash)) 'value #f))]
                #:when (and name (string? v) (regexp-match? #rx"^'[01x]+'$" v)))
      (cons name (or (let ([c (assoc name condition-fixed)]) (and c (cdr c)))
                     (substring v 1 (sub1 (string-length v)))))))
  (define encoded-in
    (for/list ([(d fs) (in-hash (hash-ref (hash-ref node '_meta (hash)) 'encoded_in (hash)))])
      (cons (symbol->string d)
            (for/list ([f (in-list fs)]) (hash-ref f 'value #f)))))
  (list (hash-ref node 'name "")
        (and parent (hash-ref parent 'name ""))
        (map compile-symbol (encoding-symbols node))
        (sort encoded-in string<? #:key car)
        widths
        fixed))

;; 指令 condition 里 "寄存器字段 != '位串'" (&& 连接; || 之下的不算): 该字段不能取的值。
;; MRS 把 "Rm == 11111 是另一种编码" 写在这里 (SVE 标量+标量访存、PRF* 一类 126 处; ARM ARM
;; 同): 31 号写成 xzr 两个汇编器都拒。评审 2 V-10 补通用寄存器的 XZR 候选时随之需要
(define (condition-excluded c)
  (match c
    [(hash-table ('_type "AST.BinaryOp") ('op "&&") ('left l) ('right r) _ ...)
     (append (condition-excluded l) (condition-excluded r))]
    [(hash-table ('_type "AST.BinaryOp") ('op "!=") ('left l) ('right r) _ ...)
     (match* (l r)
       [((hash-table ('_type "AST.Identifier") ('value (? string? f)) _ ...)
         (hash-table ('_type "Values.Value") ('value (? string? v)) _ ...))
        #:when (and (regexp-match? #rx"^R[a-z0-9]*$" f) (regexp-match? #rx"^'[01]+'$" v))
        (list (cons f (substring v 1 (sub1 (string-length v)))))]
       [(_ _) '()])]
    [_ '()]))

;; condition 里 "字段 == '位串'" 的固定值 (&& 连接); 位串去掉引号
(define (condition-fields c)
  (match c
    [(hash-table ('_type "AST.BinaryOp") ('op "&&") ('left l) ('right r) _ ...)
     (append (condition-fields l) (condition-fields r))]
    [(hash-table ('_type "AST.BinaryOp") ('op "==") ('left l) ('right r) _ ...)
     (match* (l r)
       [((hash-table ('_type "AST.Identifier") ('value (? string? f)) _ ...)
         (hash-table ('_type "Values.Value") ('value (? string? v)) _ ...))
        #:when (regexp-match? #rx"^'[01]+'$" v)
        (list (cons f (substring v 1 (sub1 (string-length v)))))]
       [(_ _) '()])]
    [_ '()]))
