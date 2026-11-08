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
;;   8. 序列: 同名带序号、共用字段的几个 display (<Zt1>..<Zt4>、<Vt> <Vt2>、
;;      <offs1>:<offs4>) 的个数、步长、对齐
;;   9. 寄存器重叠: 独占存储的状态寄存器、成对加载的两个目标、回写的基址 (ARM ARM
;;      的 CONSTRAINED UNPREDICTABLE)
;;  10. SVE 宽立即数 (imm8 + sh): 8 位元素不能写 lsl #8
;;
;; 返回违反消息的列表, 空表为通过。

(require racket/list
         racket/match
         racket/string
         "match.rkt"
         "bits.rkt"
         "../../syntax/util/constraint.rkt"
         "../../syntax/util/memory-spec.rkt")

(provide check-bindings
         fp-imm8-encoding?
         fp-imm8-value
         sequence-displays)

;; enc: 编码名 父编码名 encoded-in 字段宽度 固定位 指令组 (见 compile.rkt); text 为指令文本
(define (check-bindings rules enc-id parent encoded-in widths-alist fixed-alist group mnemonic0 binds0 text0)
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
          (overlap-violations c)
          (wide-imm-violations c)))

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
                "clang 不收 cas/casp 的 [Xn, #0]"))))

;; ------------------------------------------------------------
;; 9. 寄存器重叠 (ARM ARM 的 CONSTRAINED UNPREDICTABLE)
;; ------------------------------------------------------------
;; 按指令组 (encoding-group) 与编码固定位选编码, 条款取自 ARM ARM 各指令的解码伪码:
;;   独占存储 (ldst/ldstexcl*, L=0): 状态寄存器 Ws 与 Rt/Rt2/Rn 相同
;;   成对加载 t == t2: ldst/ldstpair_{off,pre,post} (LDP、LDPSW、LDTP, 含 SIMD/FP)、
;;     ldst/ldstnapair_offs (LDNP)、ldst/ldstexclp (LDXP/LDAXP), 均 L=1; LDIAPP
;;     (ldst/ldiappstilp, L=1, opc2=000x; 解码同 LDP)
;;   回写 wback && (t == n || t2 == n) && n != 31, 只比通用寄存器: ldst/ldst_imm{pre,post}、
;;     ldst/ldstpair_{pre,post} (STGP 除外)、ldst/ldapstl_writeback、ldst/ldst_pac 且
;;     W=1、ldst/ldiappstilp 且 opc2=0000 (LDIAPP 后变址、STILP 前变址; 解码同 LDP/STP)
;; STGP (ldstpair, opc=01 VR=0 L=0) 的解码没有回写重叠的条款 (先读 Rt/Rt2, 再写回 Rn),
;; clang 也收, 不拒。clang 21 收而 ARM ARM 定为不可预测的 (LDXP/LDAXP/LDNP 与通用
;; 寄存器 LDP 前/后变址、LDPSW 前变址的 Rt == Rt2; LDPSW 后变址的回写重叠) 没有正当
;; 用途, 一并拒收。SIMD/FP 的 Rt 与 Rn 编号相同不算重叠。
(define (overlap-violations c)
  (define group (ctx-group c))
  (define (fixed f) (hash-ref (ctx-fixed c) f #f))
  (define (in-group? rx) (regexp-match? rx group))
  (define (reg field [rx #rx"^<"])
    (for/or ([b (in-list (ctx-binds c))])
      (and (equal? ((ctx-fields-of c) (binding-display b)) (list field))
           (regexp-match? rx (binding-display b))
           (pair? (binding-numbers b))
           (car (binding-numbers b)))))
  (define (gpr field) (reg field #rx"^<[WX]"))
  (define (same? a b) (and a b (= a b)))
  (define load? (equal? (fixed "L") "1"))
  (define stgp? (and (in-group? #rx"^ldst/ldstpair_")
                     (equal? (fixed "opc") "01") (equal? (fixed "VR") "0") (not load?)))
  (define ldiapp-stilp? (and (in-group? #rx"^ldst/ldiappstilp$")
                             (member (fixed "opc2") '("0000" "0001"))))
  (define s (gpr "Rs"))
  (define t (gpr "Rt"))
  (define t2 (gpr "Rt2"))
  (define n (gpr "Rn"))
  (define pair-load?
    (and load?
         (or (in-group? #rx"^ldst/(ldstpair_(off|pre|post)|ldstnapair_offs|ldstexclp)$")
             ldiapp-stilp?)))
  (define writeback?
    (or (in-group? #rx"^ldst/(ldst_immpre|ldst_immpost|ldapstl_writeback)$")
        (and (in-group? #rx"^ldst/ldstpair_(pre|post)$") (not stgp?))
        (and (in-group? #rx"^ldst/ldst_pac$") (equal? (fixed "W") "1"))
        (and ldiapp-stilp? (equal? (fixed "opc2") "0000"))))
  (filter values
          (list
           (and (in-group? #rx"^ldst/ldstexcl") (not load?)
                (or (same? s t) (same? s t2) (same? s n))
                "独占存储的状态寄存器不能与数据或基址寄存器相同")
           (and pair-load? (same? (reg "Rt") (reg "Rt2"))
                "成对加载的两个目标寄存器不能相同")
           (and writeback? (or (same? n t) (same? n t2))
                "回写的基址寄存器不能与数据寄存器相同"))))

(struct ctx (rules enc-id parent mnemonic widths fixed group fields-of binds text sequences))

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
(define (element-sizes c)
  (define t (ctx-text c))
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

(define left-shift-mnemonics
  '(shl sli sqshl uqshl sqshlu sshll ushll sshll2 ushll2 lsl sshllb sshllt ushllb ushllt))

(define (in-range? v lo hi [step 1])
  (and (exact-integer? v) (<= lo v hi) (zero? (modulo (- v lo) step))))

(define (range-message b lo hi [step 1])
  (if (= step 1)
      (format "~a 的值 ~a 超出 [~a, ~a]" (binding-display b) (car (binding-numbers b)) lo hi)
      (format "~a 的值 ~a 须在 [~a, ~a] 且为 ~a 的倍数" (binding-display b) (car (binding-numbers b)) lo hi step)))

(define bitfield-aliases '("LSL" "LSR" "ASR" "UBFX" "SBFX" "BFXIL" "UBFIZ" "SBFIZ" "BFI" "BFC"))

;; 取值规则: 返回 (lambda (b v) 消息或 #f), 或 'skip (不查), 或 #f (按默认)
(define (value-rule c b fields)
  (define d (binding-display b))
  (define m (ctx-mnemonic c))
  (define alias (and (ctx-parent c) (ctx-enc-id c)))
  (define parent (or (ctx-parent c) ""))
  (define ds (data-size c))
  (define (range lo hi [step 1])
    (lambda (b v) (and (not (in-range? v lo hi step)) (range-message b lo hi step))))
  (define width (for/sum ([f (in-list fields)]) (hash-ref (ctx-widths c) f 0)))
  (cond
    ;; 序列成员由 sequence-violations 查
    [(hash-ref (ctx-sequences c) d #f) 'skip]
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
    ;; MSR (immediate): 立即数在 CRm; ALLINT、PM、SVCRSM/SVCRZA/SVCRSMZA 的 CRm<3:1>
    ;; 是字段编码的一部分, 立即数只有 CRm<0> (ARM ARM)。MRS 的 <pstatefield> 候选不带位串
    [(and (equal? (ctx-group c) "control/pstate") (equal? d "<imm>"))
     (define field (for/first ([x (in-list (ctx-binds c))]
                               #:when (equal? (binding-display x) "<pstatefield>"))
                     (binding-text x)))
     (if (member field '("allint" "pm" "svcrsm" "svcrza" "svcrsmza")) (range 0 1) (range 0 15))]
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
    ;; SVE 宽立即数 (§10): MOV (DUP 别名) 不写移位时按下面的 DUP/DUPM 判定
    [(and (equal? d "<imm>") (equal? fields '("imm8")) (sve-wide-imm-kind c)
          (not (and (equal? alias "mov_z_i_") (not (wide-imm-shift c)))))
     (define signed? (eq? (sve-wide-imm-kind c) 'signed))
     ;; 写 lsl #0 与省略相同 (clang 收 add z0.s, z0.s, #256, lsl #0)
     (define shifted? (eqv? (wide-imm-shift c) 8))
     (define e (let ([es (element-sizes c)]) (if (pair? es) (apply min es) 64)))
     (lambda (b v)
       (and (not (wide-imm-ok? v e shifted? signed?))
            (format "SVE 立即数 ~a 不能编码 (~a 8 位数~a)" (binding-text b)
                    (if signed? "有符号" "无符号")
                    (cond [shifted? ""] [(= e 8) ", 8 位元素不能移位"] [else ", 或其 256 倍"]))))]
    ;; MOV 立即数别名: MOVZ/MOVN/ORR 任一可编码 (mov-alias 的判定)
    [(and (equal? alias "MOV") (regexp-match? #rx"^(MOVZ|MOVN|ORR)_" parent) (equal? d "<imm>"))
     (lambda (b v) (and (not (gpr-mov-imm? v ds)) (format "mov 立即数 ~a 不能用 MOVZ/MOVN/ORR 编码" v)))]
    [(and alias (member alias '("mov_z_i_" "mov_z_m_")) (member d '("<imm>" "<const>")))
     (define e (let ([es (element-sizes c)]) (and (pair? es) (apply min es))))
     (lambda (b v) (and e (not (sve-mov-imm? v e)) (format "mov 立即数 ~a 不能用 DUP/DUPM 编码" v)))]
    [(and alias (member alias '("bic_z_zi_" "eon_z_zi_" "orn_z_zi_")) (member d '("<imm>" "<const>")))
     (define e (let ([es (element-sizes c)]) (and (pair? es) (apply min es))))
     (lambda (b v) (and e (let ([s (imm->int64 v)]) (not (and s (check-bitmask-imm (bitwise-not s) e))))
                        (format "~a 取反后不是 ~a 位逻辑立即数" v e)))]
    ;; 立即数移位量
    [(or (member "immh" fields)
         (and (ormap (lambda (f) (member f '("tszh" "tszl" "tsz" "tsize"))) fields)
              (ormap (lambda (f) (regexp-match? #rx"^imm" f)) fields)))
     (define es (element-sizes c))
     (cond
       [(null? es) 'skip]
       [(memq m left-shift-mnemonics) (range 0 (sub1 (apply min es)))]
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
    [(and (equal? fields '("imm3")) (equal? d "<amount>")) (range 0 4)]
    [(and (equal? fields '("imm6")) (equal? d "<amount>") (= ds 32)) (range 0 31)]
    [(and (memq m '(addg subg)) (equal? d "<uimm6>")) (range 0 1008 16)]
    ;; 32 位位域/提取的 immr/imms (sf=0, N=0)
    [(and (member fields '(("immr") ("imms"))) (equal? (hash-ref (ctx-fixed c) "sf" #f) "0")) (range 0 31)]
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
            (and (not (in-range? v (car r) (cadr r) scale))
                 (not (and unscaled? (in-range? v -256 255)))
                 (range-message b (car r) (cadr r) scale))))]
    [else #f]))

;; ------------------------------------------------------------
;; 10. SVE 宽立即数 (imm8 + sh)
;; ------------------------------------------------------------
;; ADD/SUB/SUBR/SQADD/SQSUB/UQADD/UQSUB (立即数, sve_int_arith_imm0) 的 imm8 无符号,
;; DUP/CPY (立即数, sve_int_dup_imm、sve_int_dup_imm_pred; 含 MOV 别名) 有符号; 写
;; <shift> (lsl #8) 时值为 imm8 << 8。ARM ARM: size:sh = 001 (8 位元素且移位) 未定义。
;; 汇编器 (clang) 对省略 <shift> (或写 lsl #0) 的值: 8 位数, 或 8 位数的 256 倍 (取
;; sh=1, 8 位元素除外); DUP/CPY 的值先按元素位宽回绕 (dup z0.b, #255 即 -1, dup z0.h, #0xff00 即
;; -1 << 8)。MRS 只记 imm8 与 sh 两个字段
(define (sve-wide-imm-kind c)
  (define g (ctx-group c))
  (cond [(regexp-match? #rx"/sve_int_arith_imm0$" g) 'unsigned]
        [(regexp-match? #rx"/sve_int_dup_imm(_pred)?$" g) 'signed]
        [else #f]))

;; 写出的 <shift> 的量: #f (省略)、0 或 8
(define (wide-imm-shift c)
  (for/or ([b (in-list (ctx-binds c))])
    (and (equal? (binding-display b) "<shift>")
         (if (regexp-match? #px"#\\s*8$" (binding-text b)) 8 0))))

(define (wide-imm-ok? v e shifted? signed?)
  (define (in8? x) (if signed? (<= -128 x 127) (<= 0 x 255)))
  (define (wrap x) (if (and signed? (<= (expt 2 (sub1 e)) x (sub1 (expt 2 e)))) (- x (expt 2 e)) x))
  (define (shifted-in8? x) (and (zero? (modulo x 256)) (in8? (quotient x 256))))
  (define s (wrap v))
  (cond
    ;; 写 lsl #8: 值为 imm << 8, DUP/CPY 同样按元素位宽回绕 (dup z0.h, #255, lsl #8 即 -1 << 8)
    [shifted? (if signed? (shifted-in8? (wrap (* v 256))) (in8? v))]
    [(= e 8) (in8? s)]
    [else (or (in8? s) (shifted-in8? s))]))

(define (wide-imm-violations c)
  (define es (element-sizes c))
  (if (and (sve-wide-imm-kind c) (eqv? (wide-imm-shift c) 8) (pair? es) (= (apply min es) 8))
      (list "8 位元素的立即数不能写 lsl #8")
      '()))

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
  (define members
    (for*/list ([b (in-list (ctx-binds c))]
                [s (in-value (hash-ref seqs (binding-display b) #f))]
                #:when (and s (pair? (binding-numbers b)) (exact-integer? (car (binding-numbers b)))))
      (list (caddr s) (car s) (cadr s) (car (binding-numbers b)) b)))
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
              [nums (in-value (binding-numbers b))]
              #:when (and (= (length nums) 1) (real? (car nums)))
              [v (in-value (car nums))]
              [rule (in-value (value-rule c b fields))]
              #:unless (eq? rule 'skip)
              [msg (in-value
                    (cond
                      [(fp-imm8-display? c b) (fp-imm8-violation b v)]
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
                          (and (> w 0) (not (<= lo v hi)) (range-message b lo hi)))]))]
              #:when msg)
    msg))

;; ------------------------------------------------------------
;; 3a. 8 位浮点立即数 (FMOV 标量/向量、SVE FDUP/FCPY/FMOV)
;; ------------------------------------------------------------
;; ARM ARM VFPExpandImm: imm8 = a:b:c:d:efgh 表示 (-1)^a * (1 + efgh/16) * 2^r, r 为
;; b=0 时 cd+1、b=1 时 cd-3, 即 ±n/16 * 2^r (n 为 16-31, r 为 -3..4); 0 不能表示。
;; 写法 (clang): 实数与十进制整数是数值 (#1.0、#3), 十六进制是 imm8 原始编码
;; (#0x70 即 1.0); MRS 只记 imm8 字段。十六进制由 names.rkt 换成它表示的实数
(define (fp-imm8-encoding? group fixed)
  (or (equal? group "simd_dp/floatimm")
      (and (equal? group "simd_dp/asimdimm") (equal? (hash-ref fixed "cmode" #f) "1111"))
      (regexp-match? #rx"/sve_int_dup_fpimm(_pred)?$" group)))

(define (fp-imm8-display? c b)
  (and (member (binding-display b) '("<imm>" "<const>"))
       (fp-imm8-encoding? (ctx-group c) (ctx-fixed c))))

;; imm8 -> 所表示的值 (精确)
(define (fp-imm8-value n)
  (define b (bitwise-bit-field n 6 7))
  (define cd (bitwise-bit-field n 4 6))
  (* (if (bitwise-bit-set? n 7) -1 1)
     (+ 1 (/ (bitwise-bit-field n 0 4) 16))
     (expt 2 (if (= b 0) (add1 cd) (- cd 3)))))

(define (fp-imm8-violation b v)
  (cond
    [(regexp-match? #rx"^#?-?0[xX]" (binding-text b))
     (and (not (and (exact-integer? v) (<= 0 v 255)))
          (format "十六进制的浮点立即数是 8 位编码, 须在 [0x0, 0xff], 实际 ~a" (binding-text b)))]
    [(for/or ([n (in-range 256)]) (= (fp-imm8-value n) (inexact->exact v))) #f]
    [else (format "~a 不能用 8 位浮点立即数表示 (±n/16·2^r, n 为 16-31, r 为 -3..4)" (binding-text b))]))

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
;; 5. 省略扩展方式
;; ------------------------------------------------------------
(define (implied-extend-violations c encoded-in)
  (define binds (ctx-binds c))
  (cond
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
