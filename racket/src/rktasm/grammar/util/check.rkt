#lang racket/base

;; ============================================================
;; grammar/util/check.rkt - 匹配结果 (绑定) 的取值检查 (纯)
;; ============================================================
;;
;; 语法 (写法、可选组、寄存器种类与宽度、SP/ZR、下标、列表个数、排列与关键字的
;; 字面量) 已由 match.rkt 按 MRS 语法定下; 这里查语法管不到的:
;;
;;   1. 同一 display 出现几次 (<Zdn> 两次) 须是同一写法 (绑定操作数)
;;   2. 排列/数值选项的候选位串 (bits.rkt) 与编码固定位相容、共用字段的互相一致
;;   3. 数值落在字段里: 默认为字段可变位的宽度 (SInteger 有符号); 取值有变换的
;;      按 ARM ARM 的规则 (value-rule)
;;   4. W/X 寄存器与共用字段的操作数 (元素大小、另一个 <R>、TBZ 位号、扩展方式)
;;   5. 扩展寄存器形式省略扩展须有 SP 且为 X
;;   6. 内存寄存器偏移: Wm 配 UXTW/SXTW, Xm 配 LSL/SXTX 或不写, LSL 须写量
;;   7. MRS 允许而 clang 不收的写法
;;   8. 序列: 同名带序号、共用字段的几个 display (<Zt1>..<Zt4>、<Vt> <Vt2>、
;;      <offs1>:<offs4>) 的个数、步长、对齐
;;   9. 寄存器编号: x31/w31 不是寄存器名、成对寄存器以 xzr 开头、ZERO 瓦片号; 须为不同
;;      寄存器的操作数 (ARM ARM 的 CONSTRAINED UNPREDICTABLE; 规则在 reg-relations.rkt,
;;      与分配器共用)
;;  10. 8 位浮点立即数 (FMOV/FDUP/FCPY 的 imm8)
;;  11. 指令 condition 排除的寄存器字段值
;;
;; 返回违反消息的列表, 空表为通过。

(require racket/list
         racket/match
         racket/string
         "match.rkt"
         "bits.rkt"
         "reg-relations.rkt"
         "../../syntax/util/constraint.rkt"
         "../../syntax/util/memory-spec.rkt")

(provide check-bindings
         sequence-displays
         shift-immediate-fields?
         shift-immediate?
         left-shift-mnemonics
         text-element-sizes)

;; enc: 编码名 父编码名 encoded-in 字段宽度 固定位 指令组 (见 compile.rkt); text 为指令文本
(define (check-bindings rules enc-id parent encoded-in widths-alist fixed-alist group mnemonic0 binds0 text0
                        #:excluded [excluded '()])
  ;; 这里只比较语法 (助记符、寄存器名、关键字、排列后缀; 虚拟寄存器已换成编号,
  ;; 标号只以数值出现), 都不分大小写, 故按小写比较
  (define mnemonic (string->symbol (string-downcase (symbol->string mnemonic0))))
  (define binds (for/list ([b (in-list binds0)])
                  (struct-copy binding b [text (string-downcase (binding-text b))])))
  (define text (string-downcase text0))
  (define widths (make-immutable-hash widths-alist))
  (define fixed (make-immutable-hash fixed-alist))
  (define (fields-of d) (cond [(assoc d encoded-in) => cdr] [else '()]))
  (define c (ctx rules enc-id parent mnemonic widths fixed group fields-of binds text
                 (sequence-displays encoded-in)))
  (append (tied-violations binds)
          (sequence-violations c)
          (choice-violations c)
          (number-violations c)
          (gpr-width-violations c)
          (implied-extend-violations c encoded-in)
          (memory-index-violations c)
          (assembler-rejected c)
          (register-number-violations c encoded-in)
          (excluded-violations c excluded)
          (fp-constant-violations c)))

;; 通用寄存器的号: xN/wN 为 N, xzr/wzr 为 31 (sp/wsp 只在 <Xn|SP> 一类位置, 也是 31)
(define (gpr-number b)
  (define t (binding-text b))
  (cond [(member t '("xzr" "wzr" "sp" "wsp")) 31]
        [(regexp-match #px"^[xw]([0-9]+)$" t) => (lambda (m) (string->number (cadr m)))]
        [else #f]))

;; ------------------------------------------------------------
;; 11. 指令 condition 排除的寄存器字段值 (compile.rkt condition-excluded): SVE 标量+标量
;;     访存 [Xn, Xm] 的 Rm != 31 一类, xzr 写不进去 (评审 2 V-10)
;; ------------------------------------------------------------
(define (excluded-violations c excluded)
  (for*/list ([ex (in-list excluded)]
              [b (in-list (ctx-binds c))]
              #:when (equal? ((ctx-fields-of c) (binding-display b)) (list (car ex)))
              [v (in-value (gpr-number b))]
              #:when (and v (= v (string->number (cdr ex) 2))))
    (format "~a 不能是 ~a (编码条件 ~a != '~a')" (binding-display b) (binding-text b) (car ex) (cdr ex))))

;; ------------------------------------------------------------
;; 10. 浮点立即数 (FMOV/FDUP/FCPY 的 imm8; 评审 1 R3-4): ±n/16·2^r, n ∈ [16, 31],
;;     r ∈ [-3, 4] (0 不能编码; 两个汇编器都按这个收)。规则体含 Real 的 display 是浮点常数
;; ------------------------------------------------------------
(define (fp-constant-binding? c b)
  (match (hash-ref (ctx-rules c) (binding-rule b) #f)
    [(list 'rule _ body) (and (memq 'Real body) #t)]
    [_ #f]))

(define (fp-imm8? v)
  (and (real? v) (not (zero? v))
       (let ([a (abs (inexact->exact v))])
         (for*/or ([n (in-range 16 32)] [r (in-range -3 5)])
           (= a (* (/ n 16) (expt 2 r)))))))

(define (fp-constant-violations c)
  (for*/list ([b (in-list (ctx-binds c))]
              #:when (fp-constant-binding? c b)
              [nums (in-value (binding-numbers b))]
              #:when (= (length nums) 1)
              #:unless (fp-imm8? (car nums)))
    (format "~a 的值 ~a 不能编码为 8 位浮点立即数" (binding-display b) (binding-text b))))

;; ------------------------------------------------------------
;; 9. 寄存器编号 (评审 1 R1-6、R1-9、R1-12)
;; ------------------------------------------------------------
;; - x31/w31 不是寄存器名 (31 号写作 xzr/wzr 或 sp/wsp; GNU as 不收)
;; - 写回与状态寄存器的重叠 (ARM ARM CONSTRAINED UNPREDICTABLE; GNU as 都收, 按 clang
;;   21 逐个编码实测的拒收面, 见 reg-relations.rkt): LDR/STR 前/后变址 Rt = Rn; LDRAA/
;;   LDRAB 写回 Rt = Rn; STXR/STXP 的 Ws 等于传送寄存器或 Rn; MOPS 三个寄存器两两不同。
;;   LDNP、LDXP/LDAXP、STP 的 Rt = Rt2 与 STGP 写回两个汇编器都收
;; - 共用同一个寄存器字段的不同 display 同号 (SQDECP <Xdn>, ..., <Wdn>)
(define (register-number-violations c encoded-in)
  (define binds (ctx-binds c))
  (define id (ctx-enc-id c))
  (define (find d) (findf (lambda (b) (equal? (binding-display b) d)) binds))
  (define (num b) (and b (pair? (binding-numbers b)) (car (binding-numbers b))))
  (define (gpr? b) (regexp-match? #rx"^<[WX]" (binding-display b)))
  (define (same? a b) (and a b (num a) (num b) (= (num a) (num b))))
  (define mops? (mops-encoding? id))
  (define field-of (make-hash (for/list ([e (in-list encoded-in)]) (cons (car e) (cdr e)))))
  (filter
   values
   (append
    ;; <Xn> 一类直接写名字; <R><n> 一类 (WHILE*、INDEX、CTERM) 是 <R> 的 x/w 加 <n> 的号。
    ;; 例外: LDFF1* [Xn, Xm] 的 <Xm> 两个汇编器都收 x31 (即 xzr)
    (let loop ([bs binds] [r #f] [acc '()])
      (match bs
        ['() (reverse acc)]
        [(cons b rest)
         (define t (binding-text b))
         (define bad
           (cond
             [(and (gpr? b) (regexp-match? #rx"^[wx]31$" t)
                   (not (and (equal? (binding-display b) "<Xm>") (regexp-match? #rx"^ldff1.*_z_p_br_" id))))
              t]
             [(and r (regexp-match? #rx"^<[a-z](\\|SP)?>$" (binding-display b)) (equal? t "31"))
              (string-append r t)]
             [else #f]))
         (loop rest
               (and (equal? (binding-display b) "<R>") (member t '("x" "w")) t)
               (if bad
                   (cons (format "~a 不是寄存器名 (31 号写作 ~azr 或 ~a)" bad (substring bad 0 1)
                                 (if (equal? (substring bad 0 1) "x") "sp" "wsp"))
                         acc)
                   acc))]))
    ;; 须为不同寄存器的操作数 (reg-relations.rkt, 与分配器共用); 同一条消息只报一次
    (remove-duplicates
     (for/list ([r (in-list (distinct-register-pairs id binds))]
                #:when (or (same? (car r) (cadr r))
                           ;; wzr 与 xzr 是同一个寄存器 (stxr wzr, wzr, [x0] clang 拒; 基址 sp 不是)
                           (and (cadddr r)
                                (member (binding-text (car r)) '("xzr" "wzr"))
                                (member (binding-text (cadr r)) '("xzr" "wzr")))))
       (caddr r)))
    (list
     ;; IC/TLBI: 按 ARM ARM, IALLU/IALLUIS 与 *ALL* 的 TLBI 操作不带 <Xt>, 其余必须带;
     ;; TLBIP 的操作都带 <Xt1>, <Xt2> (语法写作可选, 两个汇编器都要求)
     (and (equal? id "TLBIP") (not (find "<Xt1>"))
          (format "~a 须带寄存器对" (binding-text (find "<tlbip_op>"))))
     ;; PLBI 同 TLBI, 另外 VMALLE1/ALLE1/ALLE2 的 IS/OS (广播) 变体可带 <Xt> (FEAT_TLBID; llvm 23 收,
     ;; GNU as 2.47 缺该特性) (评审 2 V-11 时按 llvm 23 与 GNU as 2.47 逐个操作实测补: plbi alle2,
     ;; x0 两者都拒)
     (let ([op (or (find "<ic_op>") (find "<tlbi_op>") (find "<plbi_op>"))])
       (and op (member id '("IC" "TLBI" "PLBI"))
            (let* ([name (binding-text op)]
                   [needs? (not (regexp-match? #rx"all" name))]
                   [optional? (and (equal? id "PLBI") (regexp-match? #rx"^(vmalle1|alle1|alle2)(is|os)" name))]
                   [has? (and (find "<Xt>") #t)])
              (cond [(and needs? (not has?)) (format "~a 须带寄存器" name)]
                    [(and (not needs?) has? (not optional?)) (format "~a 不带寄存器" name)]
                    [else #f]))))
     ;; GIC 的操作都带 <Xt> (gic cdaff 两个新版汇编器都拒); CDEOI 不带时只有 llvm 23 收、带时只有
     ;; GNU as 2.47 收, 没有两者都收的写法
     (let ([op (find "<gic_op>")])
       (and op (equal? id "GIC")
            (cond [(equal? (binding-text op) "cdeoi")
                   "GIC CDEOI: llvm 23 不收带寄存器的、GNU as 2.47 不收不带的, 没有两者都收的写法"]
                  [(not (find "<Xt>")) (format "~a 须带寄存器" (binding-text op))]
                  [else #f])))
     ;; ZERO {ZAn.<T>}: 瓦片号按元素大小 (B 0, H 0-1, S 0-3, D 0-7)
     (and (equal? id "zero_za_i_")
          (for/or ([m (in-list (regexp-match* #px"za([0-9]+)\\.([bhsd])" (ctx-text c) #:match-select cdr))])
            (and (>= (string->number (car m))
                     (case (cadr m) [("b") 1] [("h") 2] [("s") 4] [("d") 8]))
                 (format "za~a.~a 瓦片号超出范围" (car m) (cadr m)))))
     ;; MOPS 的寄存器 (SET* 的值 <Xs> 除外)、成对原子 (LDSETP、SWPP、RCW*P ...) 的寄存器
     ;; 不能是 xzr (GNU as / clang 都拒)
     (and (or mops? (regexp-match? #rx"^(swpp|ldclrp|ldsetp|rcws?(swp|clr|set)p)" (symbol->string (ctx-mnemonic c))))
          (for/or ([b (in-list binds)])
            (and (gpr? b) (member (binding-text b) '("xzr" "wzr"))
                 (not (and (equal? (binding-display b) "<Xs>") (regexp-match? #rx"_SET_" id)))))
          "MOPS 与成对原子的寄存器不能是 xzr")
     ;; 标号写成整数 (PC 偏移): 分支与 LDR 字面量须为 4 的倍数, ADRP 为 4096 的倍数
     (for/or ([b (in-list binds)])
       (and (equal? (binding-display b) "<label>")
            (pair? (binding-numbers b)) (exact-integer? (car (binding-numbers b)))
            (let ([v (car (binding-numbers b))]
                  [step (cond [(eq? (ctx-mnemonic c) 'adr) 1]
                              [(eq? (ctx-mnemonic c) 'adrp) 4096]
                              [else 4])])
              (and (not (zero? (modulo v step)))
                   (format "PC 偏移 ~a 须为 ~a 的倍数" v step)))))
     ;; MOVZ/MOVK/MOVN 的重定位自带移位 (:abs_g1: 即第 16-31 位), 不能再写 lsl (两个
     ;; 汇编器都拒)
     (and (is-reloc-mov? id (ctx-parent c))
          (for/or ([b (in-list binds)]) (memq 'reloc (binding-numbers b)))
          (for/or ([b (in-list binds)]) (equal? (binding-display b) "<shift>"))
          "MOVZ/MOVK/MOVN 的重定位修饰自带移位, 不能再写 lsl")
     ;; 重定位修饰只能在 relocation-positions 列的位置 (评审 1 R1-5: 原先任何整数位置都收)
     (for/or ([b (in-list binds)])
       (and (memq 'reloc (binding-numbers b))
            (let* ([m (regexp-match #px"^#?:([a-z0-9_]+):" (binding-text b))]
                   [classes (and m (assoc (string->symbol (cadr m)) relocation-positions))])
              (not (and classes
                        (for/or ([cls (in-list (cdr classes))])
                          (relocation-position? cls (or (ctx-parent c) id) id binds)))))
            (format "~a 处不能写重定位 ~a" (binding-display b) (binding-text b))))
     ;; 通用系统寄存器名 S<op0>_<op1>_C<n>_C<m>_<op2> 的数不能有前导零 (clang 拒)
     (and (memq (ctx-mnemonic c) '(mrs msr mrrs msrr sys sysl))
          (regexp-match? #px"(?<![a-z0-9_])s[0-9]+_[0-9]+_c[0-9]+_c[0-9]+_[0-9]+(?![a-z0-9_])" (ctx-text c))
          (regexp-match? #px"(?<![a-z0-9_])s(0[0-9]|[0-9]+_0[0-9]|[0-9]+_[0-9]+_c0[0-9]|[0-9]+_[0-9]+_c[0-9]+_c0[0-9]|[0-9]+_[0-9]+_c[0-9]+_c[0-9]+_0[0-9])" (ctx-text c))
          "通用系统寄存器名里的数不能有前导零")
     ;; SYSP 的 <Cm>: GNU as 2.42 只收 C0-C7 ("C0 - C7 expected"; 2.47 与 clang 21 收 C0-C15;
     ;; 验收按 clang 21 与 GNU as 2.42, 评审 2 V-18)。前导零两者都收 (c07、c007 都是 7; GNU as 按
     ;; C 的进制读, c08 报错): 原先按字符串比, c07 被拒 (评审 3 V-13)
     (let ([cm (find "<Cm>")])
       (and cm (equal? id "SYSP_CR_syspairinstrs")
            (not (regexp-match? #px"^[cC]0*[0-7]$" (binding-text cm)))
            (format "SYSP 的 <Cm> 须为 c0 到 c7 (GNU as 2.42), 实际 ~a" (binding-text cm))))
     ;; SYSP: GNU as 只收 C8、C9 的 <Cn>
     (let ([cn (find "<Cn>")])
       (and cn (equal? id "SYSP_CR_syspairinstrs") (not (member (binding-text cn) '("c8" "c9")))
            (format "SYSP 的 <Cn> 须为 c8 或 c9 (GNU as), 实际 ~a" (binding-text cn)))))
    ;; 共用同一个寄存器字段 (且不是序列) 的不同 display 同号
    (for*/list ([a (in-list binds)] [b (in-list binds)]
                #:when (string<? (binding-display a) (binding-display b))
                #:unless (hash-ref (ctx-sequences c) (binding-display a) #f)
                #:unless (hash-ref (ctx-sequences c) (binding-display b) #f)
                [fa (in-value (hash-ref field-of (binding-display a) #f))]
                [fb (in-value (hash-ref field-of (binding-display b) #f))]
                #:when (and fa fb (equal? fa fb) (= (length fa) 1)
                            (regexp-match? #rx"^R[a-z]" (car fa))
                            ;; xzr/wzr 按 31 (sqdecb xzr, w0: 评审 2 V-10 补 XZR 候选之后)
                            (gpr? a) (gpr? b) (gpr-number a) (gpr-number b)
                            (not (= (gpr-number a) (gpr-number b))))
                #:unless (equal? (binding-text a) (binding-text b)))
      (format "~a 与 ~a 须是同一寄存器: ~a 与 ~a" (binding-display a) (binding-display b)
              (binding-text a) (binding-text b))))))

;; ------------------------------------------------------------
;; 6. 内存寄存器偏移 [Xn, Wm|Xm{, extend {#amount}}]
;; ------------------------------------------------------------
;; MRS 的 <Wm>/<Xm> 与 <extend> 不共用字段, 宽度与扩展方式的关系 (ARM ARM):
;; Wm 配 UXTW/SXTW (必须写), Xm 配 LSL/SXTX 或不写; LSL 须写量 (clang 与 GNU as)
(define (memory-index-violations c)
  (define binds (ctx-binds c))
  (define (find d) (findf (lambda (b) (equal? (binding-display b) d)) binds))
  (define wm (find "<Wm>"))
  (define xm (find "<Xm>"))
  (define ext (find "<extend>"))
  (define amount (find "<amount>"))
  (cond
    [(not (and (or wm xm) (regexp-match? #rx"ldst_regoff" (ctx-enc-id c)))) '()]
    [else
     (define kw (and ext (binding-text ext)))
     (filter values
             (list (and wm (not (member kw '("uxtw" "sxtw")))
                        "W 偏移寄存器须写 uxtw 或 sxtw")
                   (and xm kw (not (member kw '("lsl" "sxtx")))
                        (format "X 偏移寄存器不能配 ~a" kw))
                   (and (equal? kw "lsl") (not amount) "lsl 须写量")))]))

;; ------------------------------------------------------------
;; 7. MRS 允许而 clang 不收的写法 (验收标准是 clang 与 GNU as 都收)
;; ------------------------------------------------------------
(define (assembler-rejected c)
  (define binds (ctx-binds c))
  (filter values
          (list
           ;; LDR/STR ZA[<Wv>, <offs>], [<Xn|SP>{, #<offs>, MUL VL}]: 两处 <offs> 相同
           ;; (绑定检查), 省略内存偏移即为 0
           (and (member (ctx-enc-id c) '("ldr_za_ri_" "str_za_ri_"))
                (not (regexp-match? #px"mul\\s+vl" (ctx-text c)))
                (for/or ([b (in-list binds)])
                  (and (equal? (binding-display b) "<offs>")
                       (not (equal? (binding-numbers b) '(0)))))
                "省略内存偏移时 <offs> 须为 0")
           ;; MOVI Vd.8B/16B, #imm, LSL #0
           (and (equal? (ctx-enc-id c) "MOVI_asimdimm_N_b")
                (regexp-match? #rx"lsl" (ctx-text c))
                "clang 不收 movi ... lsl #0")
           ;; CAS/CASP [Xn, #0]
           (and (regexp-match? #rx"^casp?(a|al|l)?[bh]?$" (symbol->string (ctx-mnemonic c)))
                (regexp-match? #px",\\s*#?0\\s*\\]" (ctx-text c))
                "clang 不收 cas/casp 的 [Xn, #0]")
           ;; LD64B/ST64B [Xn, #0] (评审 2 V-11 对拍时发现: GNU as 收, 原样输出 clang 21 拒)
           (and (memq (ctx-mnemonic c) '(ld64b st64b))
                (regexp-match? #px",\\s*#?0\\s*\\]" (ctx-text c))
                "clang 不收 ld64b/st64b 的 [Xn, #0]"))))

(struct ctx (rules enc-id parent mnemonic widths fixed group fields-of binds text sequences))

;; 重定位修饰 -> 可写的位置: clang 21 (llvm-mc -filetype=obj, 不生成目标文件看不到 fixup
;; 错误) 与 GNU as 2.42 都收的, 逐个修饰 × 指令位置 (访存按宽度细分) 对拍定的, 数据在
;; test/data/relocation-oracle.tsv。评审 2 V-6/V-13/V-22: 原先的表按不生成目标文件的 clang
;; 定, GOT/TLS 的 lo12 放到了全部宽度; MOV 别名继承了 MOVZ 的位置 (GNU as 拒); 字面量只认
;; 64 位 LDR。:pg_hi21: 只是输入写法 (GNU as 收、clang 不收), 输出时 ADRP 的页重定位不写修饰
;;   adrp     ADRP <label>                add      ADD (立即数, 32/64 位, 可 lsl #12)
;;   ldst     LDR/STR/PRFM 无符号偏移       ldst-noq 同上但不含 Q 寄存器
;;   ldst8    同上只限 8 字节 (X、D 寄存器与 PRFM)
;;   lit      PC 相对 19/14 位: LDR/LDRSW/PRFM (字面量)、CBZ/CBNZ、TBZ/TBNZ
;;   movzn-x/movzn-w  MOVZ/MOVN 64/32 位      movk-x/movk-w  MOVK 64/32 位 (都不含 MOV 别名)
(define relocation-positions
  (let ([mov-all '(movzn-x movzn-w movk-x movk-w)]
        [mov-zn '(movzn-x movzn-w)])
    `((pg_hi21 adrp) (pg_hi21_nc adrp)
      (lo12 add ldst) (got adrp lit) (got_lo12 ldst8) (gotpage_lo15 ldst8)
      (abs_g0 ,@mov-all) (abs_g0_nc ,@mov-all) (abs_g1 ,@mov-all) (abs_g1_nc ,@mov-all)
      (abs_g0_s ,@mov-zn) (abs_g1_s ,@mov-zn)
      (abs_g2 movzn-x movk-x) (abs_g2_nc movzn-x movk-x) (abs_g3 movzn-x movk-x) (abs_g2_s movzn-x)
      (prel_g0 ,@mov-zn) (prel_g1 ,@mov-zn) (prel_g0_nc ,@mov-all) (prel_g1_nc ,@mov-all)
      (prel_g2 movzn-x) (prel_g3 movzn-x) (prel_g2_nc movzn-x movk-x)
      (tprel_g2 movzn-x) (tprel_g1 ,@mov-zn) (tprel_g0 ,@mov-zn)
      (tprel_g1_nc ,@mov-all) (tprel_g0_nc ,@mov-all)
      (tprel_hi12 add) (tprel_lo12 add ldst-noq) (tprel_lo12_nc add ldst-noq)
      (dtprel_g2 movzn-x movk-x) (dtprel_g1 ,@mov-all) (dtprel_g1_nc ,@mov-all)
      (dtprel_g0 ,@mov-all) (dtprel_g0_nc ,@mov-all)
      (dtprel_hi12 add) (dtprel_lo12 add ldst-noq) (dtprel_lo12_nc add ldst-noq)
      (gottprel adrp lit) (gottprel_lo12 ldst8) (gottprel_g1 ,@mov-all) (gottprel_g0_nc ,@mov-all)
      (tlsdesc adrp lit) (tlsdesc_lo12 add ldst8))))

(define (is-reloc-mov? id parent)
  (or (regexp-match? #rx"^MOV[ZKN]_(32|64)_movewide$" id)
      (and parent (regexp-match? #rx"^MOV[ZKN]_(32|64)_movewide$" parent))))

;; MOVZ/MOVN/MOVK 只看编码本身 (id): MOV 别名的 base-id 是 MOVZ/MOVN, 但 GNU as 不收
;; mov x0, #:abs_g0:sym 一类
(define (relocation-position? cls base-id id binds)
  (define (is? rx) (or (regexp-match? rx base-id) (regexp-match? rx id)))
  (case cls
    [(adrp) (is? #rx"^ADRP_")]
    [(add) (is? #rx"^ADD_(32|64)_addsub_imm$")]
    [(ldst) (is? #rx"_ldst_pos$")]
    [(ldst-noq) (and (is? #rx"_ldst_pos$")
                     (not (for/or ([b (in-list binds)]) (equal? (binding-display b) "<Qt>"))))]
    [(ldst8) (is? #rx"^((LDR|STR)_(64|D)|PRFM_P)_ldst_pos$")]
    [(lit) (is? #rx"^((LDR_(32|64|S|D|Q)|LDRSW_64|PRFM_P)_loadlit|CBN?Z_(32|64)_compbranch|TBN?Z_only_testbranch)$")]
    [(movzn-x) (regexp-match? #rx"^MOV[ZN]_64_movewide$" id)]
    [(movzn-w) (regexp-match? #rx"^MOV[ZN]_32_movewide$" id)]
    [(movk-x) (regexp-match? #rx"^MOVK_64_movewide$" id)]
    [(movk-w) (regexp-match? #rx"^MOVK_32_movewide$" id)]))

;; ------------------------------------------------------------
;; 1. 绑定操作数
;; ------------------------------------------------------------
(define (tied-violations binds)
  (define seen (make-hash))
  (for*/list ([b (in-list binds)]
              [prev (in-value (hash-ref seen (binding-display b) #f))]
              #:unless (begin (unless prev (hash-set! seen (binding-display b) b)) #f)
              #:when (and prev (not (string=? (binding-text prev) (binding-text b)))))
    (format "~a 两处须相同: ~a 与 ~a" (binding-display b) (binding-text prev) (binding-text b))))

;; ------------------------------------------------------------
;; 2. 候选位串
;; ------------------------------------------------------------
(define (element-literal? l) (and l (regexp-match? #rx"^[0-9]*[BHSDQ]$" l)))
(define (numeric-literal? l) (and l (regexp-match? #rx"^[0-9]+$" l)))
;; 带位串的选项: 排列、数值, 或 "有/无" (助记符后缀 "2": 无为 Q=0, 有为 Q=1)。
;; W/X 与扩展方式不在此列 (规则名只给代表位串, 见 bits.rkt)
(define (bit-choice? lits)
  (and (pair? lits)
       (andmap (lambda (l) (or (element-literal? l) (numeric-literal? l) (equal? l ""))) lits)
       (not (andmap (lambda (l) (equal? l "")) lits))))

(define (choice-violations c)
  (define rules (ctx-rules c))
  (define picked
    (for*/list ([b (in-list (ctx-binds c))]
                #:when (binding-alternative b)
                [r (in-value (hash-ref rules (binding-rule b) #f))]
                #:when (and r (eq? (car r) 'choice))
                [lits (in-value (choice-alternative-literals rules (binding-rule b)))]
                #:when (bit-choice? lits)
                [fields (in-value ((ctx-fields-of c) (binding-display b)))])
      (define bits (list-ref (choice-alternative-bits rules (binding-rule b) fields (ctx-widths c)
                                                      (andmap element-literal? lits))
                             (binding-alternative b)))
      (cons b bits)))
  (append
   (for*/list ([p (in-list picked)]
               [fb (in-list (cdr p))]
               [f (in-value (hash-ref (ctx-fixed c) (car fb) #f))]
               #:when (and f (not (bits-compatible? f (cdr fb)))))
     (format "~a 写作 ~a 与编码不符" (binding-display (car p)) (binding-text (car p))))
   (let loop ([ps picked] [acc '()])
     (match ps
       ['() (reverse acc)]
       [(cons a rest)
        (define v
          (for*/first ([b (in-list rest)]
                       [fa (in-list (cdr a))]
                       [fb (in-value (assoc (car fa) (cdr b)))]
                       #:when (and fb (not (bits-compatible? (cdr fa) (cdr fb)))))
            (format "~a (~a) 与 ~a (~a) 不匹配"
                    (binding-display (car a)) (binding-text (car a))
                    (binding-display (car b)) (binding-text (car b)))))
        (loop rest (if v (cons v acc) acc))]))))

;; ------------------------------------------------------------
;; 3. 数值
;; ------------------------------------------------------------

;; 字段的可变位数 (固定位串里的 x 个数)
(define (free-bits c f)
  (define p (hash-ref (ctx-fixed c) f #f))
  (if p
      (for/sum ([ch (in-string p)]) (if (char=? ch #\x) 1 0))
      (hash-ref (ctx-widths c) f 0)))

;; 指令里的元素大小: 排列后缀 (.4s, .b) 与标量寄存器 (d0, h1)。取自文本:
;; MRS 把标量形式写成字面量加编号 ('D' <d>), 绑定里只有编号
(define (element-sizes c) (text-element-sizes (ctx-text c)))

;; SVE 立即数后写出的 LSL 量 (<shift> 绑定), 没写为 #f
(define (sve-shift-amount c)
  (for/or ([x (in-list (ctx-binds c))])
    (and (equal? (binding-display x) "<shift>")
         (cond [(regexp-match #px"#\\s*(0x[0-9a-f]+|[0-9]+)" (binding-text x))
                => (lambda (m) (let ([t (cadr m)])
                                 (if (string-prefix? t "0x") (string->number (substring t 2) 16) (string->number t))))]
               [else #f]))))

;; 指令文本里写出的元素大小 (位): 排列后缀与标量寄存器名
(define (text-element-sizes t)
  (append
   (for/list ([m (in-list (regexp-match* #px"\\.[0-9]*([bhsdq])\\b" t #:match-select cadr))])
     (letter-bits m))
   (for/list ([m (in-list (regexp-match* #px"(?<![a-z0-9_.])([bhsdq])[0-9]+\\b" t #:match-select cadr))])
     (letter-bits m))))

(define (letter-bits l) (case l [("b") 8] [("h") 16] [("s") 32] [("d") 64] [("q") 128] [else #f]))

;; 通用寄存器的数据宽度: sf 固定时按 sf, 否则按第一个 W/X 寄存器
(define (data-size c)
  (define sf (hash-ref (ctx-fixed c) "sf" #f))
  (cond
    [(equal? sf "0") 32]
    [(equal? sf "1") 64]
    [(for/first ([b (in-list (ctx-binds c))]
                 #:when (regexp-match? #rx"^[wx]([0-9]+|zr|sp)$|^w?sp$" (binding-text b)))
       (if (regexp-match? #rx"^w" (binding-text b)) 32 64))]
    [else 64]))

;; 移位量: 字段为 immh:immb 或 tsz/tszh/tszl/tsize 与 imm*; 尺寸写死在编码里的窄化右移只有 imm
;; 字段 (sqrshrn z0.b, {z0.h, z1.h}, #<const>), 由 display 与助记符认 (评审 2 V-11 时补: 原先
;; 不查范围, #0 也收)。编码为 左移 esize + 量、右移 2·esize - 量 (encode.rkt)
(define (shift-immediate? mnemonic d fields)
  (or (shift-immediate-fields? fields)
      (and (equal? d "<const>") (regexp-match? #rx"shr" (symbol->string mnemonic)))))

(define (shift-immediate-fields? fields)
  (or (and (member "immh" fields) #t)
      (and (ormap (lambda (f) (member f '("tszh" "tszl" "tsz" "tsize"))) fields)
           (ormap (lambda (f) (regexp-match? #rx"^imm" f)) fields))))

(define left-shift-mnemonics
  '(shl sli sqshl uqshl sqshlu sshll ushll sshll2 ushll2 lsl sshllb sshllt ushllb ushllt))

;; 元素下标的上限: AdvSIMD INS/DUP/UMOV/SMOV (imm5、imm4) 为 16/元素字节 - 1; SVE
;; DUP (按元素) 为 64/元素字节 - 1 (512 位), DUPQ 为 16/元素字节 - 1; FCMLA (按元素)
;; 为 向量字节/(2·元素字节) - 1。元素大小取自排列的文本
(define (lane-index-limit c b fields)
  (define d (binding-display b))
  (define id (ctx-enc-id c))
  (define (arrangement)
    (for/or ([x (in-list (ctx-binds c))])
      (and (member (binding-display x) '("<T>" "<Ts>"))
           (regexp-match #px"^([0-9]*)([bhsdq])$" (binding-text x)))))
  (define (bytes-of m) (case (caddr m) [("b") 1] [("h") 2] [("s") 4] [("d") 8] [("q") 16]))
  (define ts
    (for/or ([x (in-list (ctx-binds c))])
      (and (equal? (binding-display x) "<Ts>") (regexp-match #px"^([0-9]*)([bhsdq])$" (binding-text x)))))
  ;; 排列不是绑定 (MOV 别名的 .S 是字面量) 时取文本里下标前的元素后缀
  (define (text-element)
    (let ([m (regexp-match #px"\\.([bhsdq])\\[" (ctx-text c))]) (and m (list #f "" (cadr m)))))
  (cond
    ;; EXT 的字节下标: 8B 为 0-7 (GNU as; clang 收到 15), 16B 为 0-15
    [(and (equal? d "<index>") (equal? id "EXT_asimdext_only"))
     (define m (arrangement))
     (and m (sub1 (string->number (cadr m))))]
    [(and (member d '("<index>" "<index1>" "<index2>")) (or (member "imm5" fields) (member "imm4" fields)))
     (define m (or ts (arrangement) (text-element)))
     (and m (sub1 (quotient 16 (bytes-of m))))]
    [(and (equal? d "<imm>") (regexp-match? #rx"^(dup|mov)_z_zi_$" id))
     (define m (arrangement))
     (and m (sub1 (quotient 64 (bytes-of m))))]
    ;; PSEL <Pm>.<T>[<Wv>, <imm>]: B 0-15 ... D 0-1
    [(and (equal? d "<imm>") (regexp-match? #rx"^psel_" id))
     (define m (arrangement))
     (and m (sub1 (quotient 16 (bytes-of m))))]
    [(and (equal? d "<imm>") (regexp-match? #rx"^dupq_z_zi_$" id))
     (define m (arrangement))
     (and m (sub1 (quotient 16 (bytes-of m))))]
    [(and (equal? d "<index>") (equal? id "FCMLA_advsimd_elt"))
     (define m (for/or ([x (in-list (ctx-binds c))])
                 (and (equal? (binding-display x) "<T>")
                      (regexp-match #px"^([0-9]+)([hs])$" (binding-text x)))))
     (and m (sub1 (quotient (* (string->number (cadr m)) (bytes-of m)) (* 2 (bytes-of m)))))]
    [else #f]))

;; 有符号的范围 (lo < 0) 按文字的 int64 视图查: mul z0.h, z0.h, #0xffffffffffffffff 即 #-1,
;; ldur x0, [x1, #0xfffffffffffffff8] 即 #-8, 两个汇编器都收 (评审 3 V-9: 原先误拒)
(define (signed-view v lo)
  (if (< lo 0) (or (imm->int64 v) v) v))

(define (in-range? v lo hi [step 1])
  (and (exact-integer? v) (<= lo v hi) (zero? (modulo (- v lo) step))))

(define (range-message b lo hi [step 1])
  ;; xzr/wzr 没有数 (number-violations 按 31 号查), 显示原文
  (define v (if (pair? (binding-numbers b)) (car (binding-numbers b)) (binding-text b)))
  (if (= step 1)
      (format "~a 的值 ~a 超出 [~a, ~a]" (binding-display b) v lo hi)
      (format "~a 的值 ~a 须在 [~a, ~a] 且为 ~a 的倍数" (binding-display b) v lo hi step)))

(define bitfield-aliases '("LSL" "LSR" "ASR" "UBFX" "SBFX" "BFXIL" "UBFIZ" "SBFIZ" "BFI" "BFC"))

;; 取值规则: 返回 (lambda (b v) 消息或 #f), 或 'skip (不查), 或 #f (按默认)
(define (value-rule c b fields)
  (define d (binding-display b))
  (define m (ctx-mnemonic c))
  (define alias (and (ctx-parent c) (ctx-enc-id c)))
  (define parent (or (ctx-parent c) ""))
  (define ds (data-size c))
  (define (range lo hi [step 1])
    (lambda (b v) (and (not (in-range? (signed-view v lo) lo hi step))
                       (range-message b lo hi step))))
  (define width (for/sum ([f (in-list fields)]) (hash-ref (ctx-widths c) f 0)))
  (cond
    ;; 序列成员由 sequence-violations 查
    [(hash-ref (ctx-sequences c) d #f) 'skip]
    ;; 浮点常数由 fp-constant-violations 查
    [(fp-constant-binding? c b) 'skip]
    ;; 元素下标与排列共用字段 (imm5/imm4/tsz): 按元素大小 (评审 1 R1-2)
    [(lane-index-limit c b fields) => (lambda (hi) (range 0 hi))]
    ;; 寄存器号与字段值不等的 (ARM ARM): 3 位字段的 PN 为 PN8-PN15; 2 位的
    ;; <Ws> 与 PSEL、LDR/STR ZA 的 <Wv> 为 W12-W15, 其余 <Wv> 为 W8-W11; MOP4 的
    ;; <Zn>/<Zm> (3 位) 为 Z0-Z14 / Z16-Z30 的偶数; <Zk> (K:Zk) 为 Z20-Z23、Z28-Z31
    [(and (regexp-match? #rx"^pn[0-9]" (binding-text b)) (= width 3)) (range 8 15)]
    [(and (member d '("<Wv>" "<Ws>")) (= width 2))
     (if (or (equal? d "<Ws>") (memq m '(psel ldr str))) (range 12 15) (range 8 11))]
    [(and (regexp-match? #rx"mop4" (ctx-enc-id c)) (= width 3) (member d '("<Zn>" "<Zm>")))
     (if (equal? d "<Zn>") (range 0 14 2) (range 16 30 2))]
    [(and (equal? d "<Zk>") (equal? fields '("K" "Zk")))
     (lambda (b v) (and (not (or (<= 20 v 23) (<= 28 v 31)))
                        (format "<Zk> 须为 z20-z23 或 z28-z31, 实际 z~a" v)))]
    ;; 元素下标, 字段与元素大小选项共用 (大小标记之上的位为下标; MRS 的选项规则名
    ;; 只部分带位串, 别名的固定位也不全, 按 ARM ARM 的范围写):
    ;;   AdvSIMD 复制 (INS/UMOV/SMOV/DUP 元素与别名 MOV; imm5、imm4): 下标所在的
    ;;   寄存器为 128 位, [0, 128/元素位数 - 1]
    ;;   SVE DUP (indexed) 的 imm2:tsz: [0, 512/元素位数 - 1]
    [(and (regexp-match? #rx"^simd_dp/(asimdins|asisdone)$" (ctx-group c))
          (member d '("<index>" "<index1>" "<index2>")))
     (define es (element-sizes c))
     (if (null? es) 'skip (range 0 (sub1 (quotient 128 (apply min es)))))]
    [(and (equal? fields '("imm2" "tsz")) (equal? d "<imm>"))
     (define es (element-sizes c))
     (if (null? es) 'skip (range 0 (sub1 (quotient 512 (apply min es)))))]
    ;; 按元素 (AdvSIMD by-element): 下标与 Vm 分字段
    [(element-index-split c)
     => (lambda (split)
          (match-define (list index-max reg-display reg-max) split)
          (cond
            [(equal? d "<index>") (range 0 index-max)]
            [(equal? d reg-display) (range 0 reg-max)]
            [else #f]))]
    ;; 位域别名: 移位量 / lsb / width (ARM ARM 的别名定义)
    [(and alias (member alias bitfield-aliases) (member d '("<shift>" "<lsb>" "<width>")))
     (define w (if (regexp-match? #rx"_32" parent) 32 64))
     (define lsb (let ([x (findf (lambda (x) (equal? (binding-display x) "<lsb>")) (ctx-binds c))])
                   (and x (pair? (binding-numbers x)) (car (binding-numbers x)))))
     (cond
       [(equal? d "<width>")
        (lambda (b v) (and (exact-integer? lsb) (not (in-range? v 1 (- w lsb)))
                           (format "width ~a 超出 [1, ~a] (lsb = ~a, ~a 位)" v (- w lsb) lsb w)))]
       [else (range 0 (sub1 w))])]
    ;; MOV 立即数别名: 父编码是 ORR (目的可为 SP) 时只能是逻辑立即数 (mov wsp, #0 两个汇编器
    ;; 都不收); 其余为 MOVZ/MOVN/ORR 任一可编码 (mov-alias 的判定)
    [(and (equal? alias "MOV") (regexp-match? #rx"^ORR_" parent) (equal? d "<imm>"))
     (lambda (b v) (and (not (check-bitmask-imm v ds)) (format "~a 不是 ~a 位逻辑立即数" v ds)))]
    [(and (equal? alias "MOV") (regexp-match? #rx"^(MOVZ|MOVN|ORR)_" parent) (equal? d "<imm>"))
     (lambda (b v) (and (not (gpr-mov-imm? v ds)) (format "mov 立即数 ~a 不能用 MOVZ/MOVN/ORR 编码" v)))]
    ;; 以下取值规则按 clang 与 GNU as 实测 (评审 1 探测与 R1-12)
    ;; LD64B/ST64B/ST64BV/ST64BV0 的 <Xt>: x0-x22 的偶数 (Xt..Xt+7)
    [(and (equal? d "<Xt>") (regexp-match? #rx"^(LD64B|ST64BV?0?)_" (ctx-enc-id c))) (range 0 22 2)]
    ;; MOVT ZT0[<offs>]: 字节偏移, 8 的倍数
    [(and (equal? d "<offs>") (regexp-match? #rx"^movt_" (ctx-enc-id c))) (range 0 56 8)]
    ;; SVE 计数的 MUL #<imm>: imm4 存 <imm> - 1, 取 1-16
    [(and (equal? d "<imm>") (equal? fields '("imm4")) (regexp-match? #px",\\s*mul\\s+#" (ctx-text c)))
     (range 1 16)]
    ;; DSB nXS 的 #<imm>
    [(and (equal? d "<imm>") (equal? (ctx-enc-id c) "DSB_BOn_barriers"))
     (lambda (b v) (and (not (memv v '(16 20 24 28))) (format "DSB nXS 的 <imm> 须为 16/20/24/28, 实际 ~a" v)))]
    ;; CMPBR 的别名: CBGE/CBHS 的 <immp1> 编成 CBGT/CBHI #<imm>-1, CBLE/CBLS 的 <imms1> 编成
    ;; CBLT/CBLO #<imm>+1, 取 [1, 64] 与 [-1, 62] (clang 21 与 GNU as 2.47 实测; 评审 2 V-19: 原先
    ;; 按字段查成 [0, 63] 与有符号 [-32, 31], cbge x0, #0 误收、#64 误拒)
    [(and (equal? d "<immp1>") (equal? fields '("imm6"))) (range 1 64)]
    [(and (equal? d "<imms1>") (equal? fields '("imm6"))) (range -1 62)]
    ;; PRFM 寄存器偏移形式: GNU as 不收 24-31
    [(and (equal? d "<imm5>") (equal? (ctx-enc-id c) "PRFM_P_ldst_regoff")) (range 0 23)]
    ;; MSR <pstatefield>, #<imm>: 立即数在 CRm, DAIFSet/DAIFClr 取 4 位, 其余 0/1 (ALLINT、PM、
    ;; SVCR* 的 CRm<3:1> 是字段编码的一部分; SPSel、PAN 等 clang 收 0-15, GNU as 2.42 只收 0/1)
    [(and (equal? d "<imm>") (equal? (ctx-enc-id c) "MSR_SI_pstate"))
     (define field (for/or ([x (in-list (ctx-binds c))])
                     (and (equal? (binding-display x) "<pstatefield>") (binding-text x))))
     (if (member field '("daifset" "daifclr")) (range 0 15) (range 0 1))]
    ;; SVE DUP/CPY 立即数与 MOV 别名 (constraint.rkt sve-dup-imm?, 单一来源; 评审 2 V-9): 带移位按
    ;; 移位后的值; MOV 不写移位时另可用 DUPM 的位掩码 (sve-mov-imm?)
    [(and (member d '("<imm>" "<const>"))
          (or (regexp-match? #rx"^(cpy_z_[op]_i|dup_z_i)_$" (or (ctx-parent c) (ctx-enc-id c)))
              (and alias (member alias '("mov_z_i_" "mov_z_m_")))))
     (define e (let ([es (element-sizes c)]) (and (pair? es) (apply min es))))
     (define shift (sve-shift-amount c))
     (define dupm? (and alias (member alias '("mov_z_i_" "mov_z_m_")) (not shift)
                        (regexp-match? #rx"^dupm_" (or (ctx-parent c) ""))))
     (lambda (b v)
       (and e
            (not (if dupm? (sve-mov-imm? v e) (sve-dup-imm? v shift e)))
            (format "~a~a 不能编码为 ~a 位元素的 DUP/CPY 立即数" v (if shift (format ", lsl #~a" shift) "") e)))]
    ;; SVE 整数加减立即数 (constraint.rkt sve-arith-imm?; 评审 2 V-7)
    [(and (equal? d "<imm>")
          (regexp-match? #rx"^(add|sub|subr|sqadd|uqadd|sqsub|uqsub)_z_zi_$" (or (ctx-parent c) (ctx-enc-id c))))
     (define e (let ([es (element-sizes c)]) (and (pair? es) (apply min es))))
     (define shift (sve-shift-amount c))
     (lambda (b v)
       (and e (not (sve-arith-imm? v shift e))
            (format "~a~a 不能编码为 ~a 位元素的加减立即数" v (if shift (format ", lsl #~a" shift) "") e)))]
    [(and alias (member alias '("bic_z_zi_" "eon_z_zi_" "orn_z_zi_")) (member d '("<imm>" "<const>")))
     (define e (let ([es (element-sizes c)]) (and (pair? es) (apply min es))))
     (lambda (b v) (and e (let ([s (imm->int64 v)]) (not (and s (check-bitmask-imm (bitwise-not s) e))))
                        (format "~a 取反后不是 ~a 位逻辑立即数" v e)))]
    ;; 立即数移位量
    [(shift-immediate? m d fields)
     (define es (element-sizes c))
     (cond
       [(null? es) 'skip]
       [(memq m left-shift-mnemonics) (range 0 (sub1 (apply min es)))]
       ;; 四个寄存器窄化成一个 (SQRSHR z0.b, {z0.s-z3.s}, #<const>): 按源元素 (1-32/1-64;
       ;; 评审 1 R1-12: 原先取最小元素 1-8)
       [(regexp-match? #rx"_mz4_$" (ctx-enc-id c)) (range 1 (apply max es))]
       [else (range 1 (apply min es))])]
    ;; 逻辑立即数
    [(and (pair? fields) (andmap (lambda (f) (member f '("N" "immr" "imms"))) fields)
          (member d '("<imm>")))
     (lambda (b v) (and (not (check-bitmask-imm v ds)) (format "~a 不是 ~a 位逻辑立即数" v ds)))]
    [(equal? fields '("imm13"))
     (define e (let ([es (element-sizes c)]) (and (pair? es) (apply min es))))
     (lambda (b v) (and e (not (check-bitmask-imm v e)) (format "~a 不是 ~a 位逻辑立即数" v e)))]
    [(equal? fields '("b5" "b40")) (range 0 63)]
    [(equal? fields '("a" "b" "c" "d" "e" "f" "g" "h"))
     (if (regexp-match? #rx"^MOVI_asimdimm_D" (ctx-enc-id c))
         (lambda (b v) (and (not (check-byte-mask-imm v)) (format "~a 不是字节掩码 (每字节 0x00 或 0xff)" v)))
         (range 0 255))]
    [(equal? fields '("Q" "imm4"))
     (define bytes (for/or ([x (in-list (ctx-binds c))])
                     (match (binding-text x)
                       [(or "8b") 8] [(or "16b") 16] [_ #f])))
     (if bytes (range 0 (sub1 bytes)) (range 0 15))]
    [(equal? fields '("scale")) (range 1 ds)]
    ;; ADD/SUB 立即数: 负数改用相反运算, 未写 LSL 时 imm12<<12 也可
    [(and (equal? fields '("imm12")) (hash-has-key? (ctx-widths c) "sh"))
     (define shifted? (for/or ([x (in-list (ctx-binds c))]) (equal? (binding-display x) "<shift>")))
     (lambda (b v) (and (not (check-addsub-imm v shifted?))
                        (format "ADD/SUB 立即数 ~a 不能编码" v)))]
    [(equal? fields '("hw"))
     (define vals (if (= ds 32) '(0 16) '(0 16 32 48)))
     (lambda (b v) (and (not (memv v vals)) (format "LSL 量 ~a 应为 ~a" v (string-join (map number->string vals) "/"))))]
    ;; 扩展寄存器形式的扩展量 0-4; ADDPT/SUBPT 的 imm3 是 LSL 0-7 (clang 21 与 GNU as 2.47; 评审 2
    ;; V-21: 原先一并按 0-4 查, addpt x0, x1, x2, lsl #7 误拒)
    [(and (equal? fields '("imm3")) (equal? d "<amount>")
          (regexp-match? #rx"addsub_ext" (or (ctx-parent c) (ctx-enc-id c))))
     (range 0 4)]
    [(and (equal? fields '("imm6")) (equal? d "<amount>") (= ds 32)) (range 0 31)]
    [(and (memq m '(addg subg)) (equal? d "<uimm6>")) (range 0 1008 16)]
    ;; 32 位位域/提取的 immr/imms (sf=0, N=0)
    [(and (member fields '(("immr") ("imms"))) (equal? (hash-ref (ctx-fixed c) "sf" #f) "0")) (range 0 31)]
    ;; 多寄存器的 #<imm>, MUL VL: 按寄存器个数 n 缩放 (评审 1 R1-1)
    [(and (equal? d "<imm>") (regexp-match? #px",\\s*mul\\s+vl" (ctx-text c))
          (for/or ([x (in-list (ctx-binds c))])
            (let ([sq (hash-ref (ctx-sequences c) (binding-display x) #f)])
              (and sq (> (cadr sq) 1) (cadr sq)))))
     => (lambda (n)
          (define w (for/sum ([f (in-list fields)]) (free-bits c f)))
          (range (* n (- (expt 2 (sub1 w)))) (* n (sub1 (expt 2 (sub1 w)))) n))]
    ;; 内存偏移: 按访问大小缩放 (memory-spec.rkt); 无符号缩放偏移也收 [-256, 255]
    [(and (member d '("<pimm>" "<simm>" "<imm>"))
          ;; #imm, MUL VL 是向量长度的倍数, 不按字节缩放
          (not (regexp-match? #px",\\s*mul\\s+vl" (ctx-text c)))
          (access-scale m fields (ctx-fixed c)))
     => (lambda (scale)
          (define w (for/sum ([f (in-list fields)]) (hash-ref (ctx-widths c) f 0)))
          (define r (offset-range w (binding-signed? b) scale))
          (define unscaled? (and (equal? fields '("imm12")) (not (eq? m 'prfm))))
          (lambda (b v)
            (and (not (in-range? (signed-view v (car r)) (car r) (cadr r) scale))
                 (not (and unscaled? (in-range? v -256 255)))
                 (range-message b (car r) (cadr r) scale))))]
    [else #f]))

;; AdvSIMD 按元素 (MUL Vd.8H, Vn.8H, Vm.H[i] 一类): <index> 的字段带 size/sz 或与
;; 寄存器 (<m>/<Vm>) 共用字段时, 下标为 [0, 128/元素位数 - 1], 下标位数超过它独占的
;; 字段 (H、L) 的部分从共用字段借 (H 元素借 M, FP8 B 元素借 Rm<3>), 寄存器少这几位
;; (ARM ARM: .H 时 Vm 为 V0-V15, FP8 的 Vm 为 V0-V7)。
;; 返回 (list 下标上限 寄存器display 寄存器上限) 或 #f
(define size-fields '("size" "sz"))
(define (element-index-split c)
  (define index-fields ((ctx-fields-of c) "<index>"))
  (define reg (for/first ([d (in-list '("<m>" "<Vm>"))]
                          #:when (pair? ((ctx-fields-of c) d)))
                d))
  (define reg-fields (if reg ((ctx-fields-of c) reg) '()))
  (define shared (filter (lambda (f) (and (member f reg-fields) (not (member f size-fields)))) index-fields))
  (define group-bits
    (match (regexp-match #px"\\.([0-9]*)([bhsd])\\[" (ctx-text c))
      [(list _ n e) (* (if (string=? n "") 1 (string->number n)) (letter-bits e))]
      [_ #f]))
  (and (pair? index-fields) reg group-bits
       (regexp-match? #rx"asimdelem|asisdelem" (or (ctx-parent c) (ctx-enc-id c)))
       (or (pair? shared) (ormap (lambda (f) (member f size-fields)) index-fields))
       (let* ([w (lambda (fs) (for/sum ([f (in-list fs)]) (hash-ref (ctx-widths c) f 0)))]
              [need (integer-length (sub1 (quotient 128 group-bits)))]
              [own (w (filter (lambda (f) (not (or (member f shared) (member f size-fields)))) index-fields))]
              [borrowed (max 0 (- need own))])
         (list (sub1 (expt 2 need))
               reg
               (sub1 (expt 2 (- (w (filter (lambda (f) (not (member f size-fields))) reg-fields)) borrowed)))))))

;; ------------------------------------------------------------
;; 8. 序列
;; ------------------------------------------------------------
;; 同名 (去掉序号) 且字段相同的几个 display: display -> (list 序号 个数 字段)。
;; 序号的写法: <Zt1>..<Zt4> (<Vt> 为 1)、<Vn+1>..<Vn+3> 与 <Xt+1> (+k 为 k+1)、
;; <X(s+1)> (与 <Xs> 同组)。区间写法只出现首尾两个 ({<Zd1>.H-<Zd4>.H})
(define (sequence-displays encoded-in)
  (define (base+index d)
    (match d
      [(regexp #rx"^<([A-Za-z]+?)([0-9]*)>$" (list _ b i)) (cons b (if (string=? i "") 1 (string->number i)))]
      [(regexp #rx"^<([A-Za-z]+)\\+([0-9]+)>$" (list _ b k)) (cons b (add1 (string->number k)))]
      [(regexp #rx"^<([A-Z])\\(([a-z]+)\\+([0-9]+)\\)>$" (list _ r b k))
       (cons (string-append r b) (add1 (string->number k)))]
      [_ #f]))
  (for*/fold ([h (hash)])
             ([grp (in-list (group-by (lambda (p) (cons (cond [(base+index (car p)) => car] [else (car p)])
                                                        (cdr p)))
                                      encoded-in))]
              #:when (and (>= (length grp) 2) (andmap (lambda (p) (base+index (car p))) grp)))
    (define n (apply max (map (lambda (p) (cdr (base+index (car p)))) grp)))
    (for/fold ([h h]) ([p (in-list grp)])
      (hash-set h (car p) (list (cdr (base+index (car p))) n (cdr p))))))

;; 第 k 个的值 v_k (ARM ARM; 寄存器号 R 个: Z/V 32, P/PN 16):
;;   数 (偏移区间 <offs1>:<offs4>): v_1 为 n 的倍数, v_1/n 在字段里, v_k = v_1 + k - 1
;;   通用寄存器对 (CASP <Xs>, <X(s+1)>; MRRS <Xt>, <Xt+1>): 字段即 v_1, 为偶数,
;;     v_k = v_1 + k - 1
;;   寄存器, 两个字段 (1 位高位 + 低位, 跨步: {z0.b, z8.b}、{z1.b, z5.b, z9.b, z13.b}):
;;     低位 L 位, v_1 mod 16 < 2^L, v_k = v_1 + (k-1)·2^L
;;   寄存器, 一个字段且 2^W >= R: v_k = (v_1 + k - 1) mod R (AdvSIMD/SVE 列表可绕回)
;;   寄存器, 一个字段且 2^W < R (SME2 多向量): v_1 - 基 为 n 的倍数且 (v_1 - 基)/n 在
;;     字段里, v_k = v_1 + k - 1; 基为 16 (MOP4 的 <Zm1>) 或 0
(define (sequence-violations c)
  (define seqs (ctx-sequences c))
  ;; xzr/wzr 按 31 号 (评审 1 R1-7: 原先首个为 xzr 时整组不查)
  (define (number-of b)
    (cond [(and (pair? (binding-numbers b)) (exact-integer? (car (binding-numbers b)))) (car (binding-numbers b))]
          [(member (binding-text b) '("xzr" "wzr")) 31]
          [else #f]))
  (define members
    (for*/list ([b (in-list (ctx-binds c))]
                [s (in-value (hash-ref seqs (binding-display b) #f))]
                [v (in-value (number-of b))]
                #:when (and s v))
      (list (caddr s) (car s) (cadr s) v b)))
  (for*/list ([grp (in-list (group-by car members))]
              [first (in-value (findf (lambda (m) (= (cadr m) 1)) grp))]
              #:when first
              [msg (in-value (sequence-message c grp first))]
              #:when msg)
    msg))

(define (sequence-message c grp first)
  (match-define (list fields _ n v1 b1) first)
  (define W (for/sum ([f (in-list fields)]) (free-bits c f)))
  (define reg (cond [(regexp-match #rx"^(pn|[zvpxw])[0-9]" (binding-text b1)) => cadr] [else #f]))
  (define R (case reg [("p" "pn") 16] [("z" "v" "x" "w") 32] [else #f]))
  (define base (if (and (regexp-match? #rx"mop4" (ctx-enc-id c))
                        (regexp-match? #rx"^<Zm" (binding-display b1)))
                   16 0))
  (define-values (first-ok? first-rule expected)
    (cond
      [(member (binding-text b1) '("xzr" "wzr"))
       ;; SYSP/TLBIP 的寄存器对可为 xzr, xzr (Rt = 31: 不带寄存器); 其余成对的首个不能是 xzr
       (values (memq (ctx-mnemonic c) '(sysp tlbip)) "为偶数号寄存器 (SYSP/TLBIP 另可为 xzr, xzr)"
               (lambda (k) 31))]
      [(not R)
       (values (and (zero? (modulo v1 n)) (< (quotient v1 n) (expt 2 W)))
               (format "为 ~a 的倍数且不大于 ~a" n (* n (sub1 (expt 2 W))))
               (lambda (k) (+ v1 k -1)))]
      [(member reg '("x" "w"))
       (values (and (< v1 R) (zero? (modulo v1 n))) (format "为 ~a 的倍数" n)
               (lambda (k) (+ v1 k -1)))]
      [(= (length fields) 2)
       (define stride (expt 2 (sub1 W)))
       (values (and (< v1 R) (< (modulo v1 16) stride))
               (format "在 ~a~a-~a~a 或 ~a~a-~a~a" reg 0 reg (sub1 stride) reg 16 reg (+ 15 stride))
               (lambda (k) (+ v1 (* (sub1 k) stride))))]
      [(>= (expt 2 W) R)
       (values (< v1 R) (format "在 ~a0-~a~a" reg reg (sub1 R))
               (lambda (k) (modulo (+ v1 k -1) R)))]
      [else
       (values (and (>= v1 base) (zero? (modulo (- v1 base) n)) (< (quotient (- v1 base) n) (expt 2 W)))
               (format "为 ~a~a-~a~a 中 ~a 的倍数" reg base reg (+ base (* n (sub1 (expt 2 W)))) n)
               (lambda (k) (+ v1 k -1)))]))
  (cond
    [(not first-ok?) (format "~a 的值 ~a 须~a" (binding-display b1) (binding-text b1) first-rule)]
    [else
     (for/first ([m (in-list grp)]
                 #:unless (= (cadddr m) (expected (cadr m))))
       (format "~a 应为 ~a~a, 实际 ~a" (binding-display (list-ref m 4)) (or reg "")
               (expected (cadr m)) (binding-text (list-ref m 4))))]))

(define (number-violations c)
  (for*/list ([b (in-list (ctx-binds c))]
              [fields (in-value ((ctx-fields-of c) (binding-display b)))]
              #:when (and (pair? fields) (andmap string? fields))
              ;; xzr/wzr 按 31 号查 (LD64B 的 <Xt> 须为 x0-x22 的偶数; 评审 2 V-10 补 XZR 候选之后)
              [nums (in-value (let ([n (binding-numbers b)])
                                (if (and (null? n) (member (binding-text b) '("xzr" "wzr"))
                                         (regexp-match? #rx"^<[WX]" (binding-display b)))
                                    '(31)
                                    n)))]
              #:when (and (= (length nums) 1) (exact-integer? (car nums)))
              [v (in-value (car nums))]
              [rule (in-value (value-rule c b fields))]
              #:unless (eq? rule 'skip)
              [msg (in-value
                    (cond
                      ;; 实数只有浮点立即数收
                      [(not (exact-integer? v)) (format "~a 须为整数, 实际 ~a" (binding-display b) (binding-text b))]
                      [rule (rule b v)]
                      [else
                        ;; 默认: 字段可变位 (选项决定的共用字段不算; 字段全与选项共用时
                        ;; 取全部可变位为上限, 确切的范围由上面的规则给)
                        (let* ([own (for/sum ([f (in-list fields)]
                                              #:unless (shared-with-choice? c f b))
                                      (free-bits c f))]
                               [w (if (> own 0) own (for/sum ([f (in-list fields)]) (free-bits c f)))]
                               [signed? (binding-signed? b)]
                               [lo (if signed? (- (expt 2 (max 0 (sub1 w)))) 0)]
                               [hi (if signed? (sub1 (expt 2 (max 0 (sub1 w)))) (sub1 (expt 2 w)))])
                          (and (> w 0) (not (<= lo (signed-view v lo) hi)) (range-message b lo hi)))]))]
              #:when msg)
    msg))

;; 字段 f 是否也由某个选项绑定 (如 <T> 的 size/Q) 决定
(define (shared-with-choice? c f self)
  (for/or ([b (in-list (ctx-binds c))])
    (and (not (eq? b self)) (binding-alternative b)
         (member f ((ctx-fields-of c) (binding-display b))) #t)))

;; ------------------------------------------------------------
;; 4. W/X 寄存器 (<R>) 与共用字段的操作数
;; ------------------------------------------------------------
(define (gpr-width-violations c)
  (define rs (filter (lambda (b) (equal? (binding-display b) "<R>")) (ctx-binds c)))
  (define r-fields ((ctx-fields-of c) "<R>"))
  (for*/list ([r (in-list rs)]
              [x (in-list (ctx-binds c))]
              #:unless (eq? x r)
              #:when (pair? (filter (lambda (f) (member f r-fields)) ((ctx-fields-of c) (binding-display x))))
              [w (in-value (binding-text r))]
              [msg (in-value
                    (match (binding-display x)
                      ["<R>" (and (not (equal? w (binding-text x))) "两个通用寄存器须同为 W 或同为 X")]
                      [(or "<T>" "<Ts>")
                       (define e (letter-bits (regexp-replace #rx"^[0-9]*" (binding-text x) "")))
                       (and e (not (equal? w (if (= e 64) "x" "w")))
                            (format "~a 元素应配 ~a 寄存器" (binding-text x) (if (= e 64) "X" "W")))]
                      ["<imm>"
                       (define v (and (pair? (binding-numbers x)) (car (binding-numbers x))))
                       (and (equal? w "w") (exact-integer? v) (>= v 32)
                            (format "W 寄存器的位号须在 [0, 31], 实际 ~a" v))]
                      ["<extend>"
                       (define want (if (member (binding-text x) '("uxtx" "sxtx" "lsl")) "x" "w"))
                       (and (not (equal? w want))
                            (format "扩展方式 ~a 应配 ~a 寄存器" (binding-text x) (string-upcase want)))]
                      [_ #f]))]
              #:when msg)
    msg))

;; ------------------------------------------------------------
;; 5. 扩展寄存器形式 (ADD/SUB/CMP/CMN 的 <extend>): 省略扩展方式; LSL 不写移位量
;; ------------------------------------------------------------
;; add x0, sp, x2, lsl 与 add x0, x1, x2, lsl: clang 拒 "expected #imm after shift specifier",
;; GNU as 拒; 移位寄存器形式要求 #<amount>, 扩展寄存器形式的 {#<amount>} 可省, 原先由后者收下
;; (评审 2 V-16)。UXTX/SXTX 一类不写量两者都收
(define (implied-extend-violations c encoded-in)
  (define binds (ctx-binds c))
  (define (find d) (findf (lambda (b) (equal? (binding-display b) d)) binds))
  (cond
    [(and (regexp-match? #rx"addsub_ext" (or (ctx-parent c) (ctx-enc-id c)))
          (find "<extend>") (equal? (binding-text (find "<extend>")) "lsl")
          (not (find "<amount>")))
     (list "扩展方式 LSL 须写移位量")]
    [(and (assoc "<extend>" encoded-in)
          (regexp-match? #rx"addsub_ext" (or (ctx-parent c) (ctx-enc-id c)))
          (not (findf (lambda (b) (equal? (binding-display b) "<extend>")) binds)))
     (define sp? (for/or ([b (in-list binds)])
                   (and (member (binding-display b) '("<Xd|SP>" "<Xn|SP>" "<Wd|WSP>" "<Wn|WSP>"))
                        (member (binding-text b) '("sp" "wsp"))
                        #t)))
     (define r (findf (lambda (b) (equal? (binding-display b) "<R>")) binds))
     (append (if sp? '() (list "省略扩展方式只在目标或第一个源为 SP 时允许"))
             (if (and r (equal? (binding-text r) "w")) (list "省略扩展方式时 Rm 应为 X 寄存器") '()))]
    [else '()]))
