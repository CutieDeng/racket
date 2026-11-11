#!/usr/bin/env racket
#lang racket
(require "wiring.rkt")   ; 装配组件的接口 (docs/design-structure.md §5)

;; ============================================================
;; gen-instruction-spec.rkt
;; 从 MRS JSON 提取指令规范 - 唯一的核心数据生成器
;; ============================================================
;;
;; 生成: syntax/data/generated/instruction-spec.rktd

(require "../syntax/component/extract/loader.rkt"
         "../syntax/util/extract/syntax-variant.rkt"
         "../syntax/util/constraint.rkt"
         "../syntax/util/spec-entry.rkt"
         "../syntax/util/memory-spec.rkt")

(provide extract-instruction-spec
         save-instruction-spec)

;; ============================================================
;; 提取指令规范
;; ============================================================

;; 指令规范条目: 见 spec-entry.rkt
(define (extract-instruction-spec json-path)
  (define json-data (read-instructions-json json-path))
  (define rules (add-name-groups (get-assembly-rules json-data)))
  (define a64 (get-a64-instruction-set json-data))

  (define specs '())

  (define (walk node)
    (match (hash-ref node '_type #f)
      ["Instruction.InstructionSet"
       (for-each walk (hash-ref node 'children '()))]
      ["Instruction.InstructionGroup"
       (for-each walk (hash-ref node 'children '()))]
      ["Instruction.Instruction"
       (for ([spec (in-list (process-instruction rules node))])
         (set! specs (cons spec specs)))
       (for* ([alias (in-list (instruction-aliases node))]
              [spec (in-list (process-alias rules node alias))])
         (set! specs (cons spec specs)))]
      [_ (void)]))

  (walk a64)
  (reverse specs))

;; ============================================================
;; 单条指令 -> 条目
;; ============================================================
;; 模板构造 (extract/syntax-variant.rkt) 对选项规则只取第一个候选。改变操作数
;; 结构的选项 (见 expandable-choice) 先在这里展开成独立的符号序列, 每个序列出
;; 条目; 带 W/X 二选一寄存器的序列另出 X 变体 ("/X")。第一个序列 (全取第一
;; 候选, 与模板构造的取法相同) 沿用编码名, 其余为 "<编码名>/o<k>"。
(define (process-instruction rules node)
  (define encoding-id (hash-ref node 'name #f))
  (define assembly (hash-ref node 'assembly #f))
  (if (and encoding-id (hash? assembly))
      (for/fold ([acc '()] #:result (reverse acc))
                ([v (in-list (expand-variants rules node (get-symbol-list* assembly)))]
                 [k (in-naturals)])
        (append (reverse (process-variant rules node v encoding-id
                                          (if (zero? k) encoding-id (format "~a/o~a" encoding-id k))))
                acc))
      '()))

;; ------------------------------------------------------------
;; 别名
;; ------------------------------------------------------------
;; MRS 的别名 (InstructionAlias, 父指令的 children) 有自身的汇编语法、指向父
;; 编码字段的 _meta.encoded_in 与 condition (父编码字段的固定值, 如 CMP 的
;; Rd == '11111')。按指令同样展开出条目, 编码取父编码并代入 condition 的固定值,
;; 编码名为 "<父编码名>=<别名名>"。
;; 操作数到字段的取值有变换的别名 (encoded_in 不记变换) 不在此生成, 由
;; custom-aliases.rktd 的转换处理: 位域别名的移位量/lsb/width (UBFM/SBFM/BFM)、
;; MOV 宽立即数 (MOVZ/MOVN)、SVE 按位取反立即数 (BIC/EON/ORN 之于 AND/EOR/ORR)、
;; SVE DUPM 的 MOV。
(define transformed-aliases
  '(("^(UBFM|SBFM)_" "LSL" "LSR" "ASR" "UBFX" "UBFIZ" "SBFX" "SBFIZ")
    ("^BFM_" "BFI" "BFXIL" "BFC")
    ("^(MOVZ|MOVN)_" "MOV")
    ("^(and|eor|orr)_z_zi_$" "bic_z_zi_" "eon_z_zi_" "orn_z_zi_")
    ("^dupm_z_i_$" "mov_z_m_")))

(define (instruction-aliases node)
  (for/list ([c (in-list (let ([l (hash-ref node 'children '())]) (if (list? l) l '())))]
             #:when (and (hash? c) (equal? (hash-ref c '_type #f) "Instruction.InstructionAlias")))
    c))

(define (process-alias rules parent alias)
  (define parent-name (hash-ref parent 'name ""))
  (define alias-name (hash-ref alias 'name ""))
  (cond
    [(for/or ([t (in-list transformed-aliases)])
       (and (regexp-match? (pregexp (car t)) parent-name) (member alias-name (cdr t))))
     '()]
    [else
     (process-instruction
      rules
      (hash-set* alias
                 'name (format "~a=~a" parent-name alias-name)
                 'encoding (fix-encoding-fields (hash-ref parent 'encoding (hash))
                                                (condition-fixed-fields (hash-ref alias 'condition #f)))))]))

;; condition 里 "字段 == '位串'" (含 && 连接) 的固定值: ((字段 . 位串) ...)
(define (condition-fixed-fields c)
  (match c
    [(hash-table ('_type "AST.BinaryOp") ('op "&&") ('left l) ('right r) _ ...)
     (append (condition-fixed-fields l) (condition-fixed-fields r))]
    [(hash-table ('_type "AST.BinaryOp") ('op "==") ('left l) ('right r) _ ...)
     (match* (l r)
       [((hash-table ('_type "AST.Identifier") ('value (? string? f)) _ ...)
         (hash-table ('_type "Values.Value") ('value (? string? v)) _ ...))
        #:when (regexp-match? #rx"^'[01]+'$" v)
        (list (cons f v))]
       [(_ _) '()])]
    [_ '()]))

;; 把编码图中字段的值换成固定位串 ('xxxxx' -> '11111')
(define (fix-encoding-fields encoding fixed)
  (if (null? fixed)
      encoding
      (hash-set encoding 'values
                (for/list ([field (in-list (hash-ref encoding 'values '()))])
                  (define f (and (hash? field) (assoc (hash-ref field 'name #f) fixed)))
                  (if f
                      (hash-set field 'value (hash-set (hash-ref field 'value (hash)) 'value (cdr f)))
                      field)))))

;; MRS 允许而 clang 不接受的形式 (验收标准是 clang 与 GNU as 都接受):
;; (编码名 . 模板)
(define assembler-rejected-forms
  '(("MOVI_asimdimm_N_b" . "VUInteger.8B, UInteger, LSL, 0")))

;; 一个符号序列的条目
(define (process-variant rules node v encoding-id id)
  (define assembly (hash-set (hash-ref node 'assembly) 'symbols (variant-symbols v)))
  (define mnemonic (variant-mnemonic rules (variant-symbols v)))
  (define encoding (hash-ref node 'encoding (hash)))
  (define encoding-fixed (encoding-fixed-bits encoding))
  (cond
    [(not mnemonic) '()]
    ;; 展开的候选与编码图固定位冲突: 这一形式不属于本编码
    [(not (fixed-compatible? encoding-fixed (variant-fixed v))) '()]
    [else
     (define-values (template builder-parts marks) (analyze-assembly/marks rules assembly))
     (cond
       [(member (cons encoding-id template) assembler-rejected-forms) '()]
       [else
        (define operand-fields (extract-operand-fields* assembly))
        (define constraints
          (sve-bitmask-constraints
           (bitmask-constraints
            (narrow-32bit-constraints (extract-constraints* encoding) encoding)
            operand-fields)
           template))
        ;; 模板部分自身含逗号时 (SME ZA 数组 "ZA.S[WUInteger, UInteger, ..."),
        ;; 模板串按逗号切分与构造时的部分对不上, 位置不可靠: 不出按位置的约束
        (define positional? (= (length builder-parts) (length (template-parts template))))
        (define ctx
          (vctx rules encoding-id
                (hash-ref (hash-ref node '_meta (hash)) 'encoded_in (hash))
                (encoding-field-widths encoding)
                encoding-fixed (variant-fixed v) (variant-absent v)
                mnemonic (template-parts template) marks (variant-symbols v)))
        (define table (if positional? (operand-table ctx constraints) (make-operand-table '() '())))
        (define wx-positions (wx-choice-positions ctx))
        (cons (make-spec-entry id mnemonic template constraints operand-fields table)
              (if (null? wx-positions)
                  '()
                  (list (make-spec-entry (string-append id "/X") mnemonic
                                         (x-variant-template template wx-positions)
                                         constraints operand-fields table))))])]))

;; 一个符号序列的生成上下文
;;   encoded-in     MRS _meta.encoded_in: 汇编符号 display -> 编码字段
;;   field-widths   字段名 -> 位宽
;;   encoding-fixed 编码图里的固定位: 字段名 -> 位串 (x 为任意)
;;   variant-fixed  展开的候选固定的位: ((字段 . 位串) ...), 如 "2" 后缀的 Q
;;   absent         取了空候选的可选组里的 display 集合
;;   parts          模板各部分 (位置 1 起)
;;   marks          ((kind value 位置) ...), 见 analyze-assembly/marks
;;   symbols        展开后的汇编符号
(struct vctx (rules encoding-id encoded-in field-widths encoding-fixed variant-fixed
              absent mnemonic parts marks symbols))

(define (fields-of ctx display)
  (for/list ([f (in-list (hash-ref (vctx-encoded-in ctx) (string->symbol display) '()))])
    (hash-ref f 'value #f)))

;; ((位置 display) ...) 按出现顺序
(define (display-occurrences ctx)
  (for/list ([m (in-list (vctx-marks ctx))] #:when (eq? (first m) 'display))
    (list (third m) (second m))))

;; display -> 第一次出现的位置
(define (display-positions ctx)
  (for/fold ([h (hash)]) ([occ (in-list (display-occurrences ctx))])
    (if (hash-has-key? h (second occ)) h (hash-set h (second occ) (first occ)))))

(define (part-at ctx pos)
  (define parts (vctx-parts ctx))
  (and (<= 1 pos (length parts)) (list-ref parts (sub1 pos))))

(define (fixed-bit? ctx field bits)
  (equal? (hash-ref (vctx-encoding-fixed ctx) field #f) bits))

;; ------------------------------------------------------------
;; 选项展开
;; ------------------------------------------------------------
;; MRS 把可选部分写成选项规则, 其中一个候选不出文字 (只引用 symbols 为 null 的
;; 规则, 如 shift_default、Rn_default、s_2_0_absent_default)。括号外的这类选项,
;; 以及候选是 "关键字 + 数" 的选项 (ADD 立即数的 LSL #0 | LSL #12, 模板会把它
;; 拆成两部分且只留第一个数), 以及 "名字或 #数" 的选项 (DSB <option>|#<imm>,
;; PRFM <prfop>|#<imm5>), 把每个候选内联成一个符号序列; 内联后的符号里再有
;; 这类选项 (optional_extend 里的 imm3_option) 继续展开。hash/OPT_SPACE 只是
;; "#" 与空格的有无, 不展开。括号内的可选部分 (内存操作数的偏移) 由内存操作数
;; 的类型匹配处理, 不展开。
(struct variant (symbols fixed absent) #:transparent)

(define cosmetic-rules '("hash" "OPT_SPACE" "SPACE" "COMMA"))

(define split-keywords
  '("LSL" "LSR" "ASR" "ROR" "MSL" "UXTB" "UXTH" "UXTW" "UXTX" "SXTB" "SXTH" "SXTW" "SXTX"))

(define (expand-variants rules node symbols)
  (define encoded-in (hash-ref (hash-ref node '_meta (hash)) 'encoded_in (hash)))
  (define widths (encoding-field-widths (hash-ref node 'encoding (hash))))
  (let expand ([syms symbols] [depth 0])
    (match syms
      ['() (list (variant '() '() (set)))]
      [(cons s rest)
       (define lit (symbol-literal s))
       (define tails (expand rest (if lit (+ depth (bracket-delta lit)) depth)))
       (define r (and (zero? depth) (expandable-choice rules s)))
       (define heads
         (if r
             (for*/list ([alt (in-list (expansion-alternatives rules s r))]
                         [h (in-list (expand alt 0))])
               (variant (variant-symbols h)
                        (append (alternative-fixed-bits rules encoded-in widths r alt)
                                (variant-fixed h))
                        (if (empty-alternative? rules alt)
                            (set-union (variant-absent h) (list->set (choice-displays rules r)))
                            (variant-absent h))))
             (list (variant (list s) '() (set)))))
       (for*/list ([h (in-list heads)] [t (in-list tails)])
         (variant (append (variant-symbols h) (variant-symbols t))
                  (append (variant-fixed h) (variant-fixed t))
                  (set-union (variant-absent h) (variant-absent t))))])))

(define (symbol-literal s)
  (and (hash? s) (equal? (hash-ref s '_type #f) "Instruction.Symbols.Literal")
       (let ([v (hash-ref s 'value #f)]) (and (string? v) v))))

(define (rule-ref-id s)
  (and (hash? s) (equal? (hash-ref s '_type #f) "Instruction.Symbols.RuleReference")
       (let ([v (hash-ref s 'rule_id #f)]) (and (string? v) v))))

(define (bracket-delta lit)
  (- (length (regexp-match* #rx"[[{]" lit))
     (length (regexp-match* #rx"[]}]" lit))))

(define (rule-of rules rid)
  (let ([r (hash-ref rules (string->symbol rid) #f)]) (and (hash? r) r)))

(define (choice-rule? r)
  (and r (equal? (hash-ref r '_type #f) "Instruction.Rules.Choice")))

(define (assembly-symbols x)
  (let ([s (and (hash? x) (hash-ref x 'symbols #f))])
    (cond
      [(list? s) s]
      [(hash? s) (assembly-symbols s)]
      [else '()])))

(define (choice-alternative-symbols r)
  (for/list ([c (in-list (let ([l (hash-ref r 'choices '())]) (if (list? l) l '())))])
    (assembly-symbols c)))

;; 不出任何文字的符号序列
(define (empty-alternative? rules syms)
  (for/and ([s (in-list syms)])
    (define rid (rule-ref-id s))
    (define r (and rid (rule-of rules rid)))
    (and r (equal? (hash-ref r '_type #f) "Instruction.Rules.Rule")
         (empty-alternative? rules (assembly-symbols (hash-ref r 'symbols #f))))))

;; 符号序列的字面量 (经 Rule 展开, 跳过 # 与空格); 含其他记号 (数、寄存器号、
;; 选项) 时 #f
(define (alternative-literals rules syms)
  (let loop ([syms syms] [acc '()])
    (match syms
      ['() (reverse acc)]
      [(cons s rest)
       (define lit (symbol-literal s))
       (define rid (rule-ref-id s))
       (define r (and rid (rule-of rules rid)))
       (cond
         [lit (loop rest (cons lit acc))]
         [(member rid cosmetic-rules) (loop rest acc)]
         [(and r (equal? (hash-ref r '_type #f) "Instruction.Rules.Rule"))
          (define inner (alternative-literals rules (assembly-symbols (hash-ref r 'symbols #f))))
          (and inner (loop rest (append (reverse inner) acc)))]
         [else #f])])))

;; 单个字面量的候选 (如 "16B", "LSL", "#90"); 否则 #f
(define (simple-literal rules syms)
  (match (alternative-literals rules syms)
    [(list l) l]
    [_ #f]))

(define (expandable-choice rules s)
  (define rid (rule-ref-id s))
  (define r (and rid (not (member rid cosmetic-rules)) (rule-of rules rid)))
  (and (choice-rule? r)
       (let ([alts (choice-alternative-symbols r)])
         (or (ormap (lambda (a) (empty-alternative? rules a)) alts)
             (ormap (lambda (a)
                      (match (alternative-literals rules a)
                        [(list (? (lambda (k) (member k split-keywords))) _ _ ...) #t]
                        [_ #f]))
                    alts)
             (let ([shapes (map (lambda (a) (alternative-shape rules a)) alts)])
               (and (memq 'number shapes) (memq 'name shapes) #t))))
       r))

;; 展开的候选。"名字或 #数" 的选项, 名字候选合成一个选项规则 "<规则名>@name"
;; (见 add-name-groups), 只按名字/数分开; 其余选项每个候选一个
(define (expansion-alternatives rules s r)
  (define rid (rule-ref-id s))
  (define group (format "~a@name" rid))
  (if (rule-of rules group)
      (cons (list (hash '_type "Instruction.Symbols.RuleReference" 'rule_id group))
            (for/list ([a (in-list (choice-alternative-symbols r))]
                       #:unless (eq? (alternative-shape rules a) 'name))
              a))
      (choice-alternative-symbols r)))

;; 为 "名字或 #数" 且名字候选多于一个的选项规则加合成规则 "<规则名>@name":
;; 只含名字候选, display 同原规则
(define (add-name-groups rules)
  (for/fold ([acc rules]) ([(k r) (in-hash rules)]
                           #:when (choice-rule? (and (hash? r) r)))
    (define alts (let ([l (hash-ref r 'choices '())]) (if (list? l) l '())))
    (define shapes (for/list ([c (in-list alts)]) (alternative-shape rules (assembly-symbols c))))
    (define names (for/list ([c (in-list alts)] [sh (in-list shapes)] #:when (eq? sh 'name)) c))
    (if (and (memq 'number shapes) (> (length names) 1))
        (hash-set acc (string->symbol (format "~a@name" k)) (hash-set r 'choices names))
        acc)))

;; 候选的形状: 'number 只有一个数值记号 (# 可有可无), 'name 只有标识符字面量
;; (或其选项); 其他 (含寄存器名 SP/ZR/W/X) #f
(define register-literals '("SP" "WSP" "ZR" "XZR" "WZR" "W" "X"))

(define (alternative-shape rules syms [visited '()])
  (define items
    (let loop ([syms syms] [visited visited])
      (append*
       (for/list ([s (in-list syms)])
         (define lit (symbol-literal s))
         (define rid (rule-ref-id s))
         (define r (and rid (not (member rid visited)) (rule-of rules rid)))
         (cond
           [lit (list (if (and (regexp-match? #rx"^[A-Za-z][A-Za-z0-9]*$" lit)
                               (not (member (string-upcase lit) register-literals)))
                          'name
                          'other))]
           [(member rid cosmetic-rules) '()]
           [(not r) (list 'other)]
           [(equal? (hash-ref r '_type #f) "Instruction.Rules.Rule")
            (loop (assembly-symbols (hash-ref r 'symbols #f)) (cons rid visited))]
           [(choice-rule? r)
            (define inner (for/list ([a (in-list (choice-alternative-symbols r))])
                            (alternative-shape rules a (cons rid visited))))
            (list (if (and (pair? inner) (andmap (lambda (x) (eq? x 'name)) inner)) 'name 'other))]
           [else (list 'token)])))))
  (match items
    [(list 'token) 'number]
    [(list 'name ...) #:when (pair? items) 'name]
    [_ #f]))

;; 选项规则各候选里可达的 display
(define (choice-displays rules r)
  (let loop ([syms (append* (choice-alternative-symbols r))] [seen '()])
    (for/fold ([acc '()]) ([s (in-list syms)])
      (define rid (rule-ref-id s))
      (define rr (and rid (not (member rid seen)) (rule-of rules rid)))
      (cond
        [(not rr) acc]
        [else
         (define d (hash-ref rr 'display #f))
         (append (if (string? d) (list d) '())
                 (if (choice-rule? rr)
                     (loop (append* (choice-alternative-symbols rr)) (cons rid seen))
                     (loop (assembly-symbols (hash-ref rr 'symbols #f)) (cons rid seen)))
                 acc)]))))

;; 展开的候选固定的编码位: 选项规则有 display 且候选名带位串时 (s_2_1_present_present
;; 的 "2" 编码在 Q, 位串 "1")
(define (alternative-fixed-bits rules encoded-in widths r alt)
  (define d (hash-ref r 'display #f))
  (define fields (if (string? d)
                     (for/list ([f (in-list (hash-ref encoded-in (string->symbol d) '()))])
                       (hash-ref f 'value #f))
                     '()))
  (define rid (match alt [(list s) (rule-ref-id s)] [_ #f]))
  (define bits (and rid (pair? fields) (andmap string? fields) (rule-name-bits rid (length fields))))
  (if bits
      (for/list ([f (in-list fields)] [b (in-list bits)]
                 #:when (= (string-length b) (hash-ref widths f -1)))
        (cons f b))
      '()))

;; 候选规则名里的编码位串: <前缀>_<位串>..._<写法>, 位串个数 = 字段个数
;; (Tb_00_1_16B: size=00, Q=1)。MRS 只给每个写法一个代表位串 (R_00x_W 不含 W
;; 的 option=010), 所以只用于每个写法恰对应一个位型的选项 (排列、数值)
(define (rule-name-bits rid k)
  (define toks (string-split rid "_"))
  (define start
    (for/first ([t (in-list (cdr toks))] [j (in-naturals 1)]
                #:when (regexp-match? #rx"^[01x]+$" t))
      j))
  (and start (<= (+ start k) (length toks))
       (let ([bits (take (drop toks start) k)])
         (and (andmap (lambda (b) (regexp-match? #rx"^[01x]+$" b)) bits) bits))))

(define (bits-compatible? a b)
  (or (not (= (string-length a) (string-length b)))
      (for/and ([x (in-string a)] [y (in-string b)])
        (or (char=? x y) (char=? x #\x) (char=? y #\x)))))

;; 位串对 ((字段 . 位串) ...) 与固定位 (字段 -> 位串) 相容
(define (fixed-compatible? fixed pairs)
  (for/and ([p (in-list pairs)])
    (define f (hash-ref fixed (car p) #f))
    (or (not f) (bits-compatible? f (cdr p)))))

(define (encoding-fixed-bits encoding)
  (for*/hash ([field (in-list (hash-ref encoding 'values '()))]
              [name (in-value (hash-ref field 'name #f))]
              [v (in-value (hash-ref (hash-ref field 'value (hash)) 'value #f))]
              #:when (and (string? name) (string? v) (regexp-match? #rx"^'[01x]+'$" v)))
    (values name (substring v 1 (sub1 (string-length v))))))

;; 助记符: 第一个字面量 + 紧跟的纯字面量规则 (s_2 的 "2"); 遇到其他符号停止
;; (B.<cond> 的 "." 不并入)
(define (variant-mnemonic rules symbols)
  (match symbols
    [(cons (app symbol-literal (? string? head)) rest)
     (define suffix
       (let loop ([syms rest])
         (match syms
           [(cons s more)
            (define rid (rule-ref-id s))
            (define r (and rid (not (equal? rid "SPACE")) (rule-of rules rid)))
            (define lits (and r (equal? (hash-ref r '_type #f) "Instruction.Rules.Rule")
                              (alternative-literals rules (assembly-symbols (hash-ref r 'symbols #f)))))
            (if lits (string-append (apply string-append lits) (loop more)) "")]
           [_ ""])))
     (string->symbol (string-downcase (string-append head suffix)))]
    [_ #f]))

;; ------------------------------------------------------------
;; 操作数表: 按位置的立即数约束与操作数间关系
;; ------------------------------------------------------------
;; 操作数与字段的对应取自 MRS _meta.encoded_in; 位置取自模板构造的标记 (移位/
;; 扩展关键字与其量各占一个位置, 与 AST 一致), 并核对模板该位置确是整数。字段
;; 语义:
;;   imm*/uimm*/simm* 字段: 单字段沿用该字段约束, 多字段为拼接宽度 (SInteger 有符号)
;;   immh:immb, tsz*:imm*  移位量 (shift-imm left|right)
;;   b5:b40                TBZ/TBNZ 位号 [0, 63] (W 时 < 32, 见关系)
;;   a..h                  MOVI/ORR/BIC/MVNI imm8 [0, 255]; MOVI D 形式为字节掩码
;;   Q:imm4                EXT 下标 [0, 15] (8B 时 < 8, 见关系)
;;   scale                 定点转换 fbits [1, GPR 宽度]
;;   nzcv, CRm, CRm:op2, mask  拼接宽度
;;   imm12 (带 sh)         ADD/SUB 立即数 (addsub-imm)
;;   hw                    MOVZ/MOVN/MOVK 的 LSL 量 hw*16
;;   imm3 (<extend> 的量)  [0, 4] (ARM ARM; 字段宽 3 位)
;;   imm6 (sf=0 的移位量)  [0, 31]
;; 模板里的固定数 (LSL #12 的 12) 为单值。其他 (寄存器号、MSR pstate、SYS 的
;; op1/Cn/Cm/op2、FMOV 浮点立即数) 不出约束。
(define left-shift-mnemonics
  '(shl sli sqshl uqshl sqshlu sshll ushll sshll2 ushll2
    lsl sshllb sshllt ushllb ushllt))

(define (operand-table ctx constraints)
  (define parts (vctx-parts ctx))
  (define entries (choice-entries ctx))
  (define choice-positions (choice-mark-positions ctx))
  (define display-operands
    (for*/list ([(display pos) (in-hash (display-positions ctx))]
                [part (in-value (part-at ctx pos))]
                #:when (and part (regexp-match? #rx"^[US]Integer" part)
                            (not (eq? (vctx-mnemonic ctx) 'fmov)))
                [fields (in-value (fields-of ctx display))]
                #:when (and (pair? fields) (andmap string? fields))
                [c (in-value (operand-constraint ctx display fields
                                                 (regexp-match? #rx"^SInteger" part)
                                                 constraints pos))]
                #:when c)
      (list pos c)))
  (define literal-operands
    (for/list ([p (in-list parts)] [i (in-naturals 1)]
               #:when (and (regexp-match? #rx"^[0-9]+$" p) (not (memv i choice-positions))))
      (list i `(imm-values ,(string->number p)))))
  (make-operand-table
   (sort (append display-operands literal-operands) < #:key car)
   (append (tied-relations ctx)
           (gpr-width-relations ctx)
           (vector-index-relations ctx)
           (if (null? entries) '() (list `(choices ,@entries)))
           (implied-extend-relations ctx)
           (operand-forms-relations ctx)
           (memory-relations ctx))))

;; 内存操作数 (见 memory-spec.rkt): 逗号之后的 "[" 起, 到配对的 "]"
(define (memory-relations ctx)
  (define syms (vctx-symbols ctx))
  (define start
    (let loop ([ss syms] [i 0] [prev #f] [depth 0])
      (match ss
        ['() #f]
        [(cons s rest)
         (define lit (symbol-literal s))
         (define rid (rule-ref-id s))
         (cond
           [(and (equal? lit "[") (zero? depth) (equal? prev "COMMA")) i]
           [lit (loop rest (add1 i) lit
                      (+ depth (length (regexp-match* #rx"{" lit)) (- (length (regexp-match* #rx"}" lit)))))]
           [(member rid '("OPT_SPACE" "hash")) (loop rest (add1 i) prev depth)]
           [else (loop rest (add1 i) rid depth)])])))
  (define-values (content _end) (if start (memory-operand-symbols syms start) (values #f #f)))
  (define spec
    (and content
         (memory-forms (vctx-rules ctx) (vctx-encoded-in ctx) (vctx-field-widths ctx)
                       (vctx-encoding-fixed ctx) (vctx-mnemonic ctx) content)))
  ;; 位置: 基址符号 (括号内第一个带 display 的规则) 落入的模板部分
  (define base-display
    (and content
         (for/or ([s (in-list content)])
           (define r (and (rule-ref-id s) (rule-of (vctx-rules ctx) (rule-ref-id s))))
           (and r (let ([d (hash-ref r 'display #f)]) (and (string? d) d))))))
  (define pos
    (and base-display
         (for/first ([m (in-list (vctx-marks ctx))]
                     #:when (and (eq? (first m) 'display) (equal? (second m) base-display)
                                 (let ([p (part-at ctx (third m))]) (and p (regexp-match? #rx"^\\[" p)))))
           (third m))))
  ;; CAS/CASP 的 [Xn{, #0}]: clang 不收 #0 (GNU as 收), 只留无偏移
  (define forms
    (and spec
         (if (regexp-match? #rx"^casp?(a|al|l)?[bh]?$" (symbol->string (vctx-mnemonic ctx)))
             (remove '(literal 0) (second spec))
             (second spec))))
  (if (and spec pos)
      (list `(memory ,pos ,(first spec) ,forms))
      '()))

;; 操作数写法 (见 constraint.rkt operand-forms-relation), 由模板部分与 display 定:
;; SP/WSP 与 XZR/WZR 部分, 整数部分 (不是 <label> 的), 向量寄存器部分有无下标,
;; SIMD&FP 标量的宽度
(define (operand-forms-relations ctx)
  (define label-positions
    (for/list ([o (in-list (display-occurrences ctx))] #:when (equal? (second o) "<label>"))
      (first o)))
  (define entries
    (for*/list ([(p i) (in-indexed* (vctx-parts ctx))]
                [form (in-value
                       (cond
                         [(member p '("SP" "WSP")) 'sp]
                         [(member p '("XZR" "WZR")) 'zr]
                         [(and (regexp-match? #rx"^([US]Integer|[0-9]+)$" p)
                               (not (memv i label-positions)))
                          'imm]
                         [(regexp-match? #rx"^[VZ]UInteger\\.[0-9]*[BHSDQ]\\[" p) 'lane]
                         [(regexp-match? #rx"^[VZ]UInteger\\.[0-9]*[BHSDQ]$" p) 'whole]
                         ;; SIMD&FP 标量 (类型层 B/H/S/D/Q 同为 simd-scalar); 选项规则
                         ;; (<V>) 落在该位置时宽度可变, 不查
                         [(and (regexp-match? #rx"^[BHSDQ]UInteger$" p)
                               (not (memv i (choice-mark-positions ctx))))
                          (string->symbol (string-downcase (substring p 0 1)))]
                         ;; 寄存器列表的个数 ({Zn1.T-Zn4.T} 这样的区间写法个数看不出, 不查)
                         [(and (regexp-match? #rx"^{" p) (not (regexp-match? #rx"-" p))
                               (pair? (regexp-match* #rx"[VZP] ?UInteger" p)))
                          `(reglist ,(length (regexp-match* #rx"[VZP] ?UInteger" p)))]
                         [else #f]))]
                #:when form)
      (cons i form)))
  (if (null? entries) '() (list `(operand-forms ,@entries))))

(define (shift-fields? fields)
  (or (member "immh" fields)
      (and (ormap (lambda (f) (member f '("tszh" "tszl" "tsz" "tsize"))) fields)
           (ormap (lambda (f) (regexp-match? #rx"^imm" f)) fields))))

(define (imm-field? f) (regexp-match? #rx"^(imm|uimm|simm)" f))

(define (operand-constraint ctx display fields signed? constraints pos)
  (define mnemonic (vctx-mnemonic ctx))
  (define field-widths (vctx-field-widths ctx))
  (define parts (vctx-parts ctx))
  (define width (for/sum ([f (in-list fields)]) (hash-ref field-widths f 0)))
  (cond
    [(shift-fields? fields)
     `(shift-imm ,(if (memq mnemonic left-shift-mnemonics) 'left 'right))]
    ;; 后变址的偏移 ([Xn], #imm): 与括号内的偏移同样按访问大小缩放
    [(and (member display '("<imm>" "<simm>"))
          (let ([p (part-at ctx (sub1 pos))]) (and p (regexp-match? #rx"^\\[" p)))
          (access-scale mnemonic fields (vctx-encoding-fixed ctx)))
     => (lambda (scale) `(imm-range ,@(offset-range width signed? scale) ,scale))]
    ;; ADDG/SUBG #uimm6: 字段 imm6 是 offset/16
    [(and (memq mnemonic '(addg subg)) (equal? display "<uimm6>"))
     '(imm-range 0 1008 16)]
    ;; 逻辑立即数 (N:immr:imms): 用 bitmask-constraints 给出的整值约束
    [(and (assoc "imm__bitmask" constraints)
          (andmap (lambda (f) (member f '("N" "immr" "imms"))) fields))
     (cadr (assoc "imm__bitmask" constraints))]
    [(equal? fields '("b5" "b40")) '(imm-range 0 63 1)]
    [(equal? fields '("a" "b" "c" "d" "e" "f" "g" "h"))
     (if (regexp-match? #rx"^MOVI_asimdimm_D" (vctx-encoding-id ctx))
         '(byte-mask-imm)
         '(imm-range 0 255 1))]
    [(equal? fields '("Q" "imm4")) '(imm-range 0 15 1)]
    [(equal? fields '("scale"))
     `(imm-range 1 ,(if (ormap (lambda (p) (regexp-match? #rx"^W" p)) parts) 32 64) 1)]
    [(member fields '(("nzcv") ("CRm") ("CRm" "op2") ("mask")))
     `(imm-range 0 ,(sub1 (expt 2 width)) 1)]
    ;; ADD/SUB (立即数): 汇编器接受负数 (改用相反运算) 与 imm12<<12
    [(and (equal? fields '("imm12")) (hash-has-key? field-widths "sh"))
     `(addsub-imm ,(and (member "LSL" parts) #t))]
    [(equal? fields '("hw"))
     `(imm-values ,@(if (fixed-bit? ctx "sf" "0") '(0 16) '(0 16 32 48)))]
    ;; 扩展寄存器的量: ARM ARM 只允许 0-4
    [(and (equal? fields '("imm3")) (equal? display "<amount>")
          (hash-has-key? (vctx-encoded-in ctx) '|<extend>|))
     '(imm-range 0 4 1)]
    ;; 32 位移位寄存器形式: imm6<5> 须为 0
    [(and (equal? fields '("imm6")) (equal? display "<amount>") (fixed-bit? ctx "sf" "0"))
     '(imm-range 0 31 1)]
    [(not (andmap imm-field? fields)) #f]
    [signed?
     `(imm-range ,(- (expt 2 (sub1 width))) ,(sub1 (expt 2 (sub1 width))) 1)]
    ;; 单字段: 沿用该字段的约束 (含 32 位位域的收窄、SVE 位掩码)
    [(and (= (length fields) 1) (assoc (car fields) constraints))
     => cadr]
    [else `(imm-range 0 ,(sub1 (expt 2 width)) 1)]))

(define (encoding-field-widths encoding)
  (for*/hash ([field (in-list (hash-ref encoding 'values '()))]
              [name (in-value (hash-ref field 'name #f))]
              #:when name)
    (values name (hash-ref (hash-ref field 'range (hash)) 'width 0))))

;; ------------------------------------------------------------
;; 选项操作数 (choices)
;; ------------------------------------------------------------
;; 选项规则的各候选在类型层同类型 (排列、移位/扩展关键字、数值), 写错时类型匹配
;; 不拒。每个括号外、候选都是单个字面量的选项规则出一项 (位置 来源 候选), 见
;; constraint.rkt choice-relation。排列与数值的候选带编码位串 (取自候选规则名;
;; 规则名不带位串而候选恰好列全一个字段的全部取值时按顺序推出), 先按编码图与
;; 展开候选的固定位筛掉不可能的候选, 余下的在共用字段上互相核对。W/X 由
;; gpr-width 关系与 X 变体处理, 不在此列。模板里不来自选项规则的关键字
;; (MOVI 的 LSL/MSL) 与排列 (MOVI 的 .2D) 出单候选项。
(define (choice-entries ctx)
  (define from-choices
    (for*/list ([m (in-list (vctx-marks ctx))]
                #:when (eq? (first m) 'choice)
                [e (in-value (choice-entry ctx (second m) (third m)))]
                #:when e)
      e))
  ;; 有选项规则落在该位置的不算固定 (选项规则的候选不全是单字面量时不出项)
  (define (covered? pos _source)
    (memv pos (choice-mark-positions ctx)))
  (define fixed
    (for*/list ([(p i) (in-indexed* (vctx-parts ctx))]
                [e (in-value
                    (cond
                      ;; 移位/扩展关键字与固定标识符 (ISB 的 SY): 标识符操作数须为
                      ;; 该写法; 寄存器 (SP/XZR) 操作数不按此查
                      [(and (regexp-match? #rx"^[A-Z][A-Z0-9]*$" p) (not (covered? i 'keyword)))
                       (list i 'keyword (list (list p)))]
                      [(and (not (covered? i 'element))
                            (regexp-match #rx"^[VZP][^.{]*\\.([0-9]*[BHSDQ])(\\[|$)" p))
                       => (lambda (m) (list i 'element (list (list (cadr m)))))]
                      [else #f]))]
                #:when e)
      e))
  (sort (append from-choices fixed) < #:key first))

(define (choice-mark-positions ctx)
  (for/list ([m (in-list (vctx-marks ctx))] #:when (eq? (first m) 'choice)) (third m)))

(define (in-indexed* lst)
  (in-parallel (in-list lst) (in-naturals 1)))

(define (choice-entry ctx rid pos)
  (define rules (vctx-rules ctx))
  (define r (rule-of rules rid))
  (define part (part-at ctx pos))
  (define alts (if (choice-rule? r) (choice-alternative-symbols r) '()))
  (define lits (for/list ([a (in-list alts)])
                 (let ([l (simple-literal rules a)]) (and l (string-upcase l)))))
  (define source
    (cond
      [(or (null? lits) (memv #f lits) (not part) (regexp-match? #rx"^\\[" part)) #f]
      [(andmap (lambda (l) (member l '("W" "X"))) lits) #f]
      [(and (regexp-match? #rx"\\." part)
            (andmap (lambda (l) (regexp-match? #rx"^[0-9]*[BHSDQ]$" l)) lits))
       'element]
      [(andmap (lambda (l) (regexp-match? #rx"^[0-9]+$" l)) lits) 'number]
      [(andmap (lambda (l) (regexp-match? #rx"^[A-Z][A-Z0-9]*$" l)) lits) 'keyword]
      [else #f]))
  (and source
       (let* ([d (hash-ref r 'display #f)]
              [fields (if (string? d) (fields-of ctx d) '())]
              [bits (if (and (memq source '(element number)) (pair? fields) (andmap string? fields))
                        (alternative-bits ctx alts fields)
                        (map (lambda (_) '()) alts))]
              ;; 排列另加推出的位 (element-derived-bits)
              [bits (if (and (eq? source 'element) (pair? fields) (andmap string? fields))
                        (for/list ([l (in-list lits)] [b (in-list bits)])
                          (append b (element-derived-bits lits l fields b)))
                        bits)]
              ;; 仍没有位串时, 同一选项规则出现在几个位置 (sdiv Zdn.T, Pg/M, Zdn.T,
              ;; Zm.T) 须取同一写法: 以规则名为伪字段、候选序号为值
              [bits (if (and (memq source '(element number)) (andmap null? bits))
                        (for/list ([i (in-range (length alts))])
                          (list (cons (string-append "=" rid) (number->string i))))
                        bits)]
              ;; 同一写法出现多次且位串不同: 不带位串
              [bits (for/list ([l (in-list lits)] [b (in-list bits)])
                      (if (for/or ([l2 (in-list lits)] [b2 (in-list bits)])
                            (and (equal? l l2) (not (equal? b b2))))
                          '()
                          b))]
              [kept (remove-duplicates
                     (for/list ([l (in-list lits)] [b (in-list bits)]
                                #:when (and (fixed-compatible? (vctx-encoding-fixed ctx) b)
                                            (for/and ([vf (in-list (vctx-variant-fixed ctx))])
                                              (fixed-compatible? (hash (car vf) (cdr vf)) b))))
                       (cons l b)))])
         (list pos source kept))))

;; 排列候选推出的位 (MRS 规则名只给部分选项带位串, 如 USHLL 的 Tb_8B):
;;   "=rank:<字段>"  元素大小在本选项各元素大小中的序号, 每个非 Q 字段一个。
;;     共用字段的两个排列操作数按此序号对应 (加宽 Ta=8H/4S/2D 对 Tb=8B..4S,
;;     sunpklo T=H/S/D 对 Tb=B/H/S); MRS 带位串的操作数对 1666/1666 符合
;;   "Q"  字段含 Q 且本选项各写法都是 64/128 位整寄存器时, 128 位为 1;
;;     MRS 带位串的 4121/4121 符合 (FMLAL 的 2H/4H 不是整寄存器, 不推)
(define (element-literal-size l)
  (match (regexp-match #rx"^([0-9]*)([BHSDQ])$" l)
    [(list _ n e)
     (values (and (positive? (string-length n)) (string->number n))
             (case e [("B") 8] [("H") 16] [("S") 32] [("D") 64] [("Q") 128]))]
    [_ (values #f #f)]))

(define (element-derived-bits lits l fields bits)
  (define sizes
    (sort (remove-duplicates
           (for/list ([x (in-list lits)]) (let-values ([(_n e) (element-literal-size x)]) e)))
          <))
  (define-values (count esize) (element-literal-size l))
  (define full-width?
    (for/and ([x (in-list lits)])
      (let-values ([(n e) (element-literal-size x)]) (and n e (memv (* n e) '(64 128))))))
  (append
   (if (memv esize sizes)
       (for/list ([f (in-list fields)] #:unless (equal? f "Q"))
         (cons (string-append "=rank:" f) (number->string (index-of sizes esize))))
       '())
   (if (and (member "Q" fields) (not (assoc "Q" bits)) full-width? count)
       (list (cons "Q" (if (= (* count esize) 128) "1" "0")))
       '())))

;; 各候选的 ((字段 . 位串) ...)
(define (alternative-bits ctx alts fields)
  (define widths (vctx-field-widths ctx))
  (define ids (for/list ([a (in-list alts)]) (match a [(list s) (rule-ref-id s)] [_ #f])))
  (define parsed (for/list ([id (in-list ids)]) (and id (rule-name-bits id (length fields)))))
  (cond
    [(andmap values parsed)
     (for/list ([b (in-list parsed)])
       (for/list ([f (in-list fields)] [bb (in-list b)]
                  #:when (= (string-length bb) (hash-ref widths f -1)))
         (cons f bb)))]
    ;; 规则名不带位串, 候选恰为单个字段的全部取值: 按顺序 (MRS 带位串的选项
    ;; 均按位串升序排列)
    [(and (= (length fields) 1) (not (ormap values parsed))
          (= (length alts) (expt 2 (hash-ref widths (car fields) 0))))
     (define w (hash-ref widths (car fields)))
     (for/list ([i (in-range (length alts))])
       (list (cons (car fields)
                   (list->string
                    (for/list ([k (in-range (sub1 w) -1 -1)])
                      (if (bitwise-bit-set? i k) #\1 #\0))))))]
    [else (map (lambda (_) '()) alts)]))

;; 扩展寄存器形式省略了 {, <extend> {#<amount>}}
(define (implied-extend-relations ctx)
  (if (set-member? (vctx-absent ctx) "<extend>")
      (list `(implied-extend ,(for/list ([p (in-list (vctx-parts ctx))] [i (in-naturals 1)]
                                         #:when (member p '("SP" "WSP")))
                                i)
                             ,(hash-ref (display-positions ctx) "<R>" #f)))
      '()))

;; ------------------------------------------------------------
;; 绑定操作数 ("=tied")
;; ------------------------------------------------------------
;; 破坏性操作 (and Zdn.T, Zdn.T, #imm; fadda <V><dn>, Pg, <V><dn>, Zm.T) 的两个
;; 操作数位置是同一个汇编符号且编码在同一个寄存器字段。按 MRS _meta.encoded_in
;; 判断; 汇编规则名相等不能作依据: <V><d>, <V><n> 两处都以类型前缀规则开头,
;; 寄存器号在 Rd/Rn
(define (register-field? f)
  (regexp-match? #rx"^[RVZP][a-z][a-z0-9]*$" f))

(define (tied-relations ctx)
  (define pos->field
    (for/fold ([h (hash)])
              ([occ (in-list (display-occurrences ctx))])
      (match-define (list pos display) occ)
      (define reg (findf (lambda (f) (and (string? f) (register-field? f))) (fields-of ctx display)))
      ;; 键为 (字段 . 符号): <Ws>, <W(s+1)> 同在 Rs 但不是同一寄存器
      (if (and reg (not (hash-has-key? h pos))) (hash-set h pos (cons reg display)) h)))
  (define groups
    (for*/list ([key (in-list (sort (remove-duplicates (hash-values pos->field))
                                    string<? #:key (lambda (k) (string-append (car k) (cdr k)))))]
                [poss (in-value (sort (for/list ([(p k) (in-hash pos->field)]
                                                 #:when (equal? k key))
                                        p)
                                      <))]
                #:when (> (length poss) 1))
      (cons (car key) poss)))
  (if (null? groups)
      '()
      (list `(tied ,@groups))))

;; ------------------------------------------------------------
;; W/X 二选一的通用寄存器 (<R>)
;; ------------------------------------------------------------
;; 选项规则 (Choice) 的候选字面量正好是 W 与 X。宽度由与另一个汇编符号共用的
;; 编码字段决定 (见 constraint.rkt gpr-width-relation)
(define (wx-choice-rule? rules rid)
  (define r (hash-ref rules (string->symbol rid) #f))
  (and (hash? r)
       (equal? (hash-ref r '_type #f) "Instruction.Rules.Choice")
       (equal? (sort (choice-literals rules r) string<?) '("W" "X"))))

(define (choice-literals rules r)
  (remove-duplicates
   (for*/list ([c (in-list (let ([l (hash-ref r 'choices '())]) (if (list? l) l '())))]
               #:when (hash? c)
               [sym (in-list (let ([l (hash-ref c 'symbols '())]) (if (list? l) l '())))]
               #:when (hash? sym)
               [lit (in-list
                     (match (hash-ref sym '_type #f)
                       ["Instruction.Symbols.Literal" (list (hash-ref sym 'value ""))]
                       ["Instruction.Symbols.RuleReference"
                        (define rr (hash-ref rules (string->symbol (hash-ref sym 'rule_id "")) #f))
                        (define rr-syms (and (hash? rr) (hash-ref rr 'symbols #f)))
                        (if (hash? rr-syms)
                            (for/list ([t (in-list (let ([l (hash-ref rr-syms 'symbols '())]) (if (list? l) l '())))]
                                       #:when (and (hash? t)
                                                   (equal? (hash-ref t '_type #f) "Instruction.Symbols.Literal")))
                              (hash-ref t 'value ""))
                            '())]
                       [_ '()]))])
     lit)))

;; W/X 选项所在的位置 (模板该部分是 W 形式; 内存操作数里的不算)
(define (wx-choice-positions ctx)
  (sort (remove-duplicates
         (for/list ([m (in-list (vctx-marks ctx))]
                    #:when (and (eq? (first m) 'choice)
                                (wx-choice-rule? (vctx-rules ctx) (second m))
                                (let ([p (part-at ctx (third m))]) (and p (regexp-match? #rx"^W" p)))))
           (third m)))
        <))

;; X 变体模板: W/X 位置的 W 形式换成 X 形式 (WZR -> XZR)
(define (x-variant-template template positions)
  (string-join
   (for/list ([part (in-list (template-parts template))] [i (in-naturals 1)])
     (if (memv i positions) (regexp-replace #rx"^W" part "X") part))
   ", "))

;; <R> 与共用编码字段的另一符号之间的关系
(define (gpr-width-relations ctx)
  (define wx (wx-choice-positions ctx))
  (define r-fields (fields-of ctx "<R>"))
  (remove-duplicates
   (for*/list ([r-pos (in-list wx)]
               [occ (in-list (display-occurrences ctx))]
               #:unless (= (first occ) r-pos)
               [display (in-value (second occ))]
               #:when (and (pair? r-fields)
                           (pair? (set-intersect r-fields (fields-of ctx display))))
               [kind (in-value (cond
                                 [(equal? display "<R>") (and (< r-pos (first occ)) 'same)]
                                 [(member display '("<T>" "<Ts>")) 'element]
                                 [(equal? display "<imm>") 'bit]
                                 [(equal? display "<extend>") 'extend]
                                 [else #f]))]
               #:when kind)
     `(gpr-width ,kind ,r-pos ,(first occ)))))

;; EXT: 下标 (Q:imm4) 与排列 <T> 共用 Q
(define (vector-index-relations ctx)
  (define positions (display-positions ctx))
  (define t-pos (hash-ref positions "<T>" #f))
  (define idx-pos (hash-ref positions "<index>" #f))
  (if (and t-pos idx-pos (equal? (fields-of ctx "<index>") '("Q" "imm4")))
      (list `(vector-index ,idx-pos ,t-pos))
      '()))

(define (template-parts template)
  (if (and (string? template) (not (string=? (string-trim template) "")))
      (map string-trim (string-split template ","))
      '()))

;; 32 位位域/提取 (sf='0', N='0': UBFM/SBFM/BFM/EXTR 的 W 形式): ARM ARM 规定
;; immr<5>/imms<5> 须为 0, MRS 的 immr 字段值仍写作 'xxxxxx'; 收窄为 [0, 31]
(define (narrow-32bit-constraints constraints encoding)
  (define fixed
    (for/hash ([field (in-list (hash-ref encoding 'values '()))]
               #:when (hash-ref field 'name #f))
      (values (hash-ref field 'name)
              (hash-ref (hash-ref field 'value (hash)) 'value ""))))
  (if (and (equal? (hash-ref fixed "sf" #f) "'0'")
           (equal? (hash-ref fixed "N" #f) "'0'"))
      (for/list ([c (in-list constraints)])
        (if (member (car c) '("immr" "imms"))
            (list (car c) '(imm-range 0 31 1))
            c))
      constraints))

;; SVE 逻辑立即数 (AND/ORR/EOR/DUPM 的 imm13 = N:immr:imms): 位宽是 Zd 的元素大小
(define (sve-bitmask-constraints constraints template)
  (if (and (string? template) (regexp-match? #rx"^ZUInteger" template))
      (for/list ([c (in-list constraints)])
        (if (equal? (car c) "imm13")
            (list "imm13" '(bitmask-imm elem))
            c))
      constraints))

;; 逻辑立即数 (imm__bitmask_x / imm__bitmask_w 操作数): 汇编操作数是整个位掩码,
;; N:immr:imms 是它的编码而非取值范围; 用一条 bitmask-imm 约束替换 immr/imms
(define (bitmask-constraints constraints operand-fields)
  (define width
    (for/or ([f (in-list operand-fields)])
      (match (regexp-match #rx"^imm__bitmask_([xw])" f)
        [(list _ "x") 64]
        [(list _ "w") 32]
        [_ #f])))
  (if width
      (append (filter (lambda (c) (not (member (car c) '("immr" "imms")))) constraints)
              (list (list "imm__bitmask" `(bitmask-imm ,width))))
      constraints))

;; 提取约束
(define (extract-constraints* encoding)
  (define values (hash-ref encoding 'values '()))
  (for*/list ([field (in-list values)]
              [name (in-value (hash-ref field 'name #f))]
              #:when name
              [range (in-value (hash-ref field 'range (hash)))]
              [width (in-value (hash-ref range 'width #f))]
              #:when width
              [value-node (in-value (hash-ref field 'value (hash)))]
              [value-str (in-value (hash-ref value-node 'value ""))]
              #:when (variable-field? value-str)
              [constraint (in-value (field->constraint name width))]
              #:when constraint)
    (list name constraint)))

(define (variable-field? value-str)
  (and (string? value-str) (regexp-match? #rx"x" value-str)))

;; 字段到约束的映射
(define gpr-fields '("Rd" "Rn" "Rm" "Rt" "Rt2" "Rs" "Ra" "Rdn"))
(define simd-fields '("Vd" "Vn" "Vm" "Vt" "Vt2" "Va"))
(define sve-z-fields '("Zd" "Zn" "Zm" "Zt" "Za" "Zda" "Zdn" "Zdn1" "Zdn2" "Zt1" "Zt2"))
(define sve-p-fields '("Pd" "Pn" "Pm" "Pg" "Pt" "Pdm"))
(define sve-pn-fields '("PNg" "PNn" "PNd"))

(define (field->constraint name width)
  (define max-val (sub1 (expt 2 width)))
  (cond
    [(member name gpr-fields) `(reg-range 0 ,max-val)]
    [(member name simd-fields) `(reg-range 0 ,max-val)]
    [(member name sve-z-fields) `(reg-range 0 ,max-val)]
    [(member name sve-p-fields) `(reg-range 0 ,max-val)]
    [(member name sve-pn-fields) `(reg-range 0 ,max-val)]
    [(regexp-match? #rx"^imm" name) `(imm-range 0 ,max-val 1)]
    [(regexp-match? #rx"^off" name) `(imm-range 0 ,max-val 1)]
    [(string=? name "size") `(element-size B H S D)]
    [(string=? name "shift") `(imm-range 0 ,max-val 1)]
    [else #f]))

;; 提取操作数字段名序列 (用于检测绑定操作数)
;; 返回: (listof string) - 按操作数顺序的字段名
;; 例如: ("Zdn" "Pg" "Zdn" "Zm") - Zdn 出现两次表示绑定
(define (extract-operand-fields* assembly)
  (define symbols (get-symbol-list* assembly))
  (define fields '())
  (define after-space? #f)

  (for ([sym (in-list symbols)])
    (match (hash-ref sym '_type #f)
      ["Instruction.Symbols.RuleReference"
       (define rule-id (hash-ref sym 'rule_id #f))
       (when rule-id
         (cond
           [(equal? rule-id "SPACE")
            (set! after-space? #t)]
           [(and after-space?
                 (not (member rule-id '("COMMA" "OPT_SPACE" "hash")))
                 (operand-field? rule-id))
            (set! fields (cons rule-id fields))]))]
      [_ (void)]))

  (reverse fields))

;; 判断是否为操作数字段 (寄存器或立即数相关)
(define (operand-field? rule-id)
  (or (regexp-match? #rx"^[XWZBHSDQVP]" rule-id)  ; 寄存器
      (regexp-match? #rx"^imm" rule-id)            ; 立即数
      (regexp-match? #rx"^off" rule-id)            ; 偏移
      (regexp-match? #rx"^shift" rule-id)          ; 移位
      (member rule-id '("Rm" "Rn" "Rd" "Rt" "Rs" "Ra"))))

(define (get-symbol-list* assembly)
  (define symbols (hash-ref assembly 'symbols #f))
  (cond
    [(list? symbols) symbols]
    [(and (hash? symbols) (hash-ref symbols 'symbols #f)) => identity]
    [else '()]))

;; ============================================================
;; 保存指令规范
;; ============================================================

(define (save-instruction-spec specs output-path)
  (call-with-output-file output-path
    (lambda (out)
      (fprintf out ";; ============================================================\n")
      (fprintf out ";; instruction-spec.rktd - 指令规范 (核心数据)\n")
      (fprintf out ";; ============================================================\n")
      (fprintf out ";;\n")
      (fprintf out ";; 格式: (encoding-id mnemonic template constraints operand-fields operand-table)\n")
      (fprintf out ";;   见 syntax/util/spec-entry.rkt\n")
      (fprintf out ";;\n")
      (fprintf out ";; encoding-id: MRS 编码名; 变体加后缀:\n")
      (fprintf out ";;   /o<k>  可选组/候选展开的第 k 个形式 (模板构造只取第一个候选)\n")
      (fprintf out ";;   /X     W/X 二选一寄存器的 X 形式\n")
      (fprintf out ";;   <父编码>=<别名>  MRS 别名 (cmp/tst/mov ...)\n")
      (fprintf out ";; operand-table: 按操作数位置的约束与操作数间关系 (constraint.rkt)\n")
      (fprintf out ";;\n")
      (fprintf out ";; 这是唯一的核心数据文件，其他数据可从此计算:\n")
      (fprintf out ";;   - Layer2 签名: 从 template 通过 parse-template-signature 计算\n")
      (fprintf out ";;   - Layer1 类别: 从 Layer2 签名通过 layer2->layer1 计算\n")
      (fprintf out ";;\n")
      (fprintf out ";; 生成命令:\n")
      (fprintf out ";;   racket driver/gen-instruction-spec.rkt\n")
      (fprintf out ";;\n")
      (fprintf out ";; 总条目数: ~a\n" (length specs))
      (fprintf out ";; ============================================================\n\n")

      (for ([spec (in-list specs)])
        (fprintf out "~s\n" spec)))
    #:exists 'replace)

  (printf "已保存: ~a (~a 条记录)\n" output-path (length specs)))

;; ============================================================
;; 主程序
;; ============================================================

(module+ main
  (require racket/cmdline)

  (define json-path
    (make-parameter "AARCHMRS_OPENSOURCE_A_profile_FAT-2025-12/Instructions.json"))
  (define output-path
    (make-parameter "syntax/data/generated/instruction-spec.rktd"))

  (command-line
   #:program "gen-instruction-spec"
   #:once-each
   [("-j" "--json") path "Path to Instructions.json" (json-path path)]
   [("-o" "--output") path "Output file path" (output-path path)]
   #:args ()

   ;; 确保输出目录存在
   (define dir (path-only (output-path)))
   (when dir (make-directory* dir))

   (printf "从 ~a 提取指令规范...\n" (json-path))
   (define specs (extract-instruction-spec (json-path)))
   (save-instruction-spec specs (output-path))

   ;; 统计
   (printf "\n=== 统计 ===\n")
   (define mnemonics (remove-duplicates (map cadr specs)))
   (printf "总编码数: ~a\n" (length specs))
   (printf "助记符数: ~a\n" (length mnemonics))))
