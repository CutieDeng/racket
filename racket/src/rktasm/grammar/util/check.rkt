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
;;
;; 返回违反消息的列表, 空表为通过。

(require racket/list
         racket/match
         racket/string
         "match.rkt"
         "bits.rkt"
         "../../syntax/constraint.rkt"
         "../../syntax/memory-spec.rkt")

(provide check-bindings)

;; enc: 编码名 父编码名 encoded-in 字段宽度 固定位 (见 compile.rkt); text 为指令文本
(define (check-bindings rules enc-id parent encoded-in widths-alist fixed-alist mnemonic binds text)
  (define widths (make-immutable-hash widths-alist))
  (define fixed (make-immutable-hash fixed-alist))
  (define (fields-of d) (cond [(assoc d encoded-in) => cdr] [else '()]))
  (define c (ctx rules enc-id parent mnemonic widths fixed fields-of binds text))
  (append (tied-violations binds)
          (choice-violations c)
          (number-violations c)
          (gpr-width-violations c)
          (implied-extend-violations c encoded-in)
          (memory-index-violations c)
          (assembler-rejected c)))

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
           ;; MOVI Vd.8B/16B, #imm, LSL #0
           (and (equal? (ctx-enc-id c) "MOVI_asimdimm_N_b")
                (regexp-match? #rx"lsl" (ctx-text c))
                "clang 不收 movi ... lsl #0")
           ;; CAS/CASP [Xn, #0]
           (and (regexp-match? #rx"^casp?(a|al|l)?[bh]?$" (symbol->string (ctx-mnemonic c)))
                (regexp-match? #px",\\s*#?0\\s*\\]" (ctx-text c))
                "clang 不收 cas/casp 的 [Xn, #0]"))))

(struct ctx (rules enc-id parent mnemonic widths fixed fields-of binds text))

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
  (cond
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

(define (number-violations c)
  (for*/list ([b (in-list (ctx-binds c))]
              [fields (in-value ((ctx-fields-of c) (binding-display b)))]
              #:when (and (pair? fields) (andmap string? fields))
              [nums (in-value (binding-numbers b))]
              #:when (and (= (length nums) 1) (exact-integer? (car nums)))
              [v (in-value (car nums))]
              [rule (in-value (value-rule c b fields))]
              #:unless (eq? rule 'skip)
              [msg (in-value
                    (if rule
                        (rule b v)
                        ;; 默认: 字段可变位 (选项决定的共用字段不算)
                        (let* ([w (for/sum ([f (in-list fields)]
                                            #:unless (shared-with-choice? c f b))
                                    (free-bits c f))]
                               [signed? (binding-signed? b)]
                               [lo (if signed? (- (expt 2 (max 0 (sub1 w)))) 0)]
                               [hi (if signed? (sub1 (expt 2 (max 0 (sub1 w)))) (sub1 (expt 2 w)))])
                          (and (> w 0) (not (<= lo v hi)) (range-message b lo hi)))))]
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
