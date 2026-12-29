#lang racket/base

;; ============================================================
;; grammar/util/encode.rkt - 按 MRS 编码求 32 位指令字 (纯)
;; ============================================================
;;
;; 两个参考汇编器 (clang 21、GNU as 2.42) 都不认识的指令输出 .inst (评审 2 V-11, 用户定)。
;; MRS 开源版没有 "操作数 -> 字段值" 的公式, 这里按字段一类一类给出, 每一类都与
;; llvm-mc -show-encoding 逐条对拍过才用 (test/encode-oracle-test.rkt); 求不出的报错, 不猜。
;;
;; encode-instruction: layouts × grammar × 编码 × 绑定 -> (cons 'ok 指令字) | (cons 'error 消息)
;;   layouts: hash 编码名 -> layout (layout.rkt); 别名按父编码的布局, 再代入别名的固定字段
;;   每个绑定按它的 display 落在 encoded_in 的字段 (多个字段按序拼接, 高位在前):
;;     选项 (排列、条件 ...)  候选规则名里的位串 (bits.rkt); 推出的元素序号伪字段 ("=rank:f")
;;                            按元素大小取 log2(esize/8) (B 0、H 1、S 2、D 3, 与选项里有几种无关)
;;     寄存器                 编号 (PN 3 位字段为 PN8-PN15 减 8, 2 位 <Wv> 为 W12/W8 起的序号)
;;     连号序列               只由第 1 个成员定字段值 ({Zn1, Zn2} 同在 Zn), 换算同 check.rkt 的
;;                            序列规则: SME2 多向量 (字段窄于寄存器堆) 为 (v1 - 基) / n, 跨步
;;                            列表 (高位 + 低位两个字段) 为 v1 本身拆开
;;     移位量 (immh:immb, tsz:imm) 左移 esize + 量, 右移 2·esize - 量; esize 为文本里最小的元素
;;                            (窄化取目的), 四寄存器窄化 (_mz4_) 取最大的 (源); 分类同 check.rkt;
;;                            tsz 写死在编码里的 (只有 imm 字段) 放低位
;;     访存偏移 (<pimm>/<simm>/<imm>, 不带 MUL VL) 除以访问大小 (memory-spec.rkt access-scale,
;;                            与 check.rkt 同)
;;     整数                   原值, 字段宽度内的补码
;;   没有绑定的:
;;     省略的访存偏移         0
;;     省略的可选寄存器       31 (PLBI/TLBI/SYS 的 <Xt> 为 XZR); RET 一类的 <Xn> 为 30
;;     MOPS 的 sz             00 (ARM ARM 的 CPY*/SET* 译码要求 sz = 00; MRS 只给 xx)
;;     SYS 别名的 Rt          31 (GSB SYS 一类不带寄存器)
;;     可选关键字 (NB)        字段里的 x 位: 写了为 1, 没写为 0
;;   预取操作 <prfop> 的名字: 类型 (PLD 00、PLI 01、PST 10) · 目标 (L1 00、L2 01、L3 10、SLC 11)
;;   · 策略 (KEEP 0、STRM 1), IR 为 11000 (ARM ARM PRFM)
;;   最后每个可变位都要有值。

(require racket/list
         racket/match
         racket/string
         "grammar.rkt"
         "match.rkt"
         "bits.rkt"
         "check.rkt"
         "normalize.rkt"
         "layout.rkt"
         (only-in "../../syntax/util/memory-spec.rkt" access-scale))

(provide encode-instruction
         encode-text)

(define register-display-rx #px"^<(?:(?:[WXBHSDQVZRP]|PN)[a-z0-9]|[WX]\\()")

(define (encode-instruction layouts g e binds [text ""])
  (let/ec return
    (define (fail fmt . args) (return (cons 'error (apply format fmt args))))
    (define name (or (encoding-parent e) (encoding-id e)))
    (define lay (hash-ref layouts name #f))
    (unless lay (fail "编码 ~a 没有布局" name))
    (define positions
      (for/hash ([f (in-list (layout-fields lay))]) (values (car f) (cdr f))))
    (define widths (make-immutable-hash (encoding-widths e)))
    ;; 已定的位: 位号 -> 0/1
    (define bits (make-hasheqv))
    (for ([i (in-range 32)] #:when (bitwise-bit-set? (layout-mask lay) i))
      (hash-set! bits i (if (bitwise-bit-set? (layout-value lay) i) 1 0)))
    ;; 字段 f 置位串 s (高位在前); 与已定的位冲突时报错
    (define (set-field! f s who)
      (define pos (hash-ref positions f #f))
      (unless pos (fail "~a: 字段 ~a 不在 ~a 的布局里" who f name))
      (match-define (list start width) pos)
      (unless (= (string-length s) width) (fail "~a: 字段 ~a 宽 ~a, 值 ~a" who f width s))
      (for ([c (in-string s)] [k (in-naturals)] #:unless (char=? c #\x))
        (define bit (+ start (- width 1 k)))
        (define v (if (char=? c #\1) 1 0))
        (define old (hash-ref bits bit #f))
        (when (and old (not (= old v))) (fail "~a: 字段 ~a 与固定位冲突" who f))
        (hash-set! bits bit v)))
    ;; 几个字段拼成的整数 v (宽度内补码) 分给各字段
    (define (set-fields-value! fields v who)
      (define total (for/sum ([f (in-list fields)]) (cadr (hash-ref positions f (lambda () (fail "~a: 字段 ~a 不在布局里" who f))))))
      (define u (if (negative? v) (+ v (arithmetic-shift 1 total)) v))
      (unless (< -1 u (arithmetic-shift 1 total)) (fail "~a: 值 ~a 放不进 ~a 位" who v total))
      (for/fold ([rest total]) ([f (in-list fields)])
        (define w (cadr (hash-ref positions f)))
        (define part (bitwise-and (arithmetic-shift u (- (- rest w))) (- (arithmetic-shift 1 w) 1)))
        (set-field! f (number->bits part w) who)
        (- rest w))
      (void))
    ;; 别名与本层的固定字段
    (for ([fx (in-list (encoding-fixed e))])
      (when (hash-ref positions (car fx) #f)
        (set-field! (car fx) (cdr fx) "固定字段")))
    ;; 绑定
    (define rules (grammar-rules g))
    (define seqs (sequence-displays (encoding-encoded-in e)))
    ;; 元素序号推出的位: 几个 display 共用一个字段时取最宽的元素 (sabal z0.h, z0.b, z0.b 的
    ;; size 按 .h; fcvtzsn z0.b, {z2.h, z3.h} 按源 .h); 字段已由别的位串定了时不用
    (define deferred '())
    (for ([b (in-list binds)])
      (define d (binding-display b))
      (define fields (cond [(assoc d (encoding-encoded-in e)) => cdr] [else '()]))
      (define seq (hash-ref seqs d #f))   ; (序号 个数 字段)
      (unless (or (null? fields) (and seq (> (car seq) 1)))
        (define rule (hash-ref rules (binding-rule b) #f))
        (cond
          ;; 连号序列的第 1 个成员
          [(and seq (regexp-match? register-display-rx d))
           (define n (register-number b))
           (unless n (fail "~a: 寄存器 ~a 没有编号" d (binding-text b)))
           (define W (for/sum ([f (in-list fields)]) (cadr (hash-ref positions f (lambda () (fail "~a: 字段 ~a 不在布局里" d f))))))
           (define R (if (regexp-match? #rx"^(pn|p)[0-9]" (binding-text b)) 16 32))
           (define k (cadr seq))
           (define base (if (and (regexp-match? #rx"mop4" (encoding-id e)) (regexp-match? #rx"^<Zm" d)) 16 0))
           (set-fields-value! fields
                              (cond
                                [(regexp-match? #rx"^[xw]" (binding-text b)) n]
                                ;; 跨步列表 (1 位高位 + 低位 L 位): 高位 v1/16, 低位 v1 mod 2^L
                                [(= (length fields) 2)
                                 (define L (cadr (hash-ref positions (cadr fields))))
                                 (+ (arithmetic-shift (quotient n 16) L) (modulo n (arithmetic-shift 1 L)))]
                                [(>= (expt 2 W) R) n]
                                [else (quotient (- n base) k)])
                              d)]
          ;; 寄存器 (常是 "X n 或 XZR" 的选项规则, 先于选项)
          [(regexp-match? register-display-rx d)
           (define n (register-number b))
           (unless n (fail "~a: 寄存器 ~a 没有编号" d (binding-text b)))
           (set-fields-value! fields (register-field-value b n fields widths) d)]
          ;; 预取操作名
          [(and (equal? d "<prfop>") (prfop-value (binding-text b)))
           => (lambda (v) (set-fields-value! fields v d))]
          ;; 可选关键字 (TENTER/TEXIT 的 NB): 字段里唯一的 x 置 1
          [(and rule (eq? (car rule) 'rule) (null? (binding-numbers b)) (= 1 (length fields))
                (let ([pat (cond [(assoc (car fields) (encoding-fixed e)) => cdr] [else #f])])
                  (and pat (= 1 (for/sum ([c (in-string pat)]) (if (char=? c #\x) 1 0))))))
           (define pat (cdr (assoc (car fields) (encoding-fixed e))))
           (set-field! (car fields) (list->string (for/list ([c (in-string pat)]) (if (char=? c #\x) #\1 c))) d)]
          ;; 选项: 候选规则名里的位串
          [(and rule (eq? (car rule) 'choice) (binding-alternative b))
           (define alts (choice-alternative-bits rules (binding-rule b) fields widths
                                                 (regexp-match? #rx"^<T" d)))
           (define chosen (list-ref alts (binding-alternative b)))
           (define lit (list-ref (choice-alternative-literals rules (binding-rule b)) (binding-alternative b)))
           ;; 候选规则名的位串比字段短、正好等于字段固定模式里 x 的个数时, 按 x 的位置填
           ;; (BTI targets_01_c 填进 op2 的 xx0)
           (define short
             (and (= 1 (length fields))
                  (let* ([f (car fields)]
                         [pat (cond [(assoc f (encoding-fixed e)) => cdr] [else #f])]
                         [alt (list-ref (cadr (cdr rule)) (binding-alternative b))]
                         [rb (and (pair? alt) (symbol? (car alt)) (rule-name-bits (car alt) 1))])
                    (define nx (and pat (for/sum ([c (in-string pat)]) (if (char=? c #\x) 1 0))))
                    (and pat rb (positive? nx) (>= (string-length (car rb)) nx)
                         (cons f (let loop ([cs (string->list pat)]
                                            [bs (string->list (substring (car rb) (- (string-length (car rb)) nx)))]
                                            [acc '()])
                                   (cond [(null? cs) (list->string (reverse acc))]
                                         [(char=? (car cs) #\x) (loop (cdr cs) (cdr bs) (cons (car bs) acc))]
                                         [else (loop (cdr cs) bs (cons (car cs) acc))])))))))
           (define real
             (for/list ([p (in-list (if short (list short) chosen))]
                        #:unless (and (string-prefix? (car p) "=") (not (string-prefix? (car p) "=rank:"))))
               (cond
                 [(string-prefix? (car p) "=rank:")
                  (define f (substring (car p) 6))
                  (define-values (_n esize) (if lit (element-literal-size lit) (values #f #f)))
                  (unless esize (fail "~a: 选项 ~a 没有元素大小" d (binding-text b)))
                  (cons f (number->bits (- (integer-length esize) 4) (hash-ref widths f 0)))]
                 [else p])))
           (unless (= (length real) (length fields))
             (fail "~a: 选项 ~a 的字段取值不全 (~a)" d (binding-text b) chosen))
           (for ([p (in-list real)] [q (in-list (if short (list short) chosen))])
             (if (string-prefix? (car q) "=rank:")
                 (set! deferred (cons (list (car p) (cdr p) d) deferred))
                 (set-field! (car p) (cdr p) d)))]
          ;; 移位量 (尺寸固定的窄化右移只有 imm 字段, 由助记符认: sqrshrn z0.b, {z0.h, z1.h}, #1)
          [(and (shift-immediate? (encoding-mnemonic-sym text) d fields)
                (pair? (binding-numbers b))
                (exact-integer? (car (binding-numbers b))))
           (define es (filter values (text-element-sizes text)))
           (when (null? es) (fail "~a: 文本里没有元素大小" d))
           (define esize (if (regexp-match? #rx"_mz4_$" (encoding-id e)) (apply max es) (apply min es)))
           (define v (car (binding-numbers b)))
           (define enc (if (memq (string->symbol (car (regexp-match #px"^[^\\s]*" text))) left-shift-mnemonics)
                           (+ esize v)
                           (- (* 2 esize) v)))
           ;; tsz 写死在编码里时 (sqrshrn_z_mz2_b 只有 imm3) 字段放低位
           (define W (for/sum ([f (in-list fields)]) (cadr (hash-ref positions f))))
           (set-fields-value! fields
                              (if (shift-immediate-fields? fields) enc (modulo enc (arithmetic-shift 1 W)))
                              d)]
          ;; 访存偏移
          [(and (member d '("<pimm>" "<simm>" "<imm>"))
                (not (regexp-match? #px",\\s*mul\\s+vl" text))
                (pair? (binding-numbers b)) (exact-integer? (car (binding-numbers b)))
                (access-scale (encoding-mnemonic-sym text) fields (make-immutable-hash (encoding-fixed e))))
           => (lambda (scale)
                (define v (car (binding-numbers b)))
                (unless (zero? (remainder v scale)) (fail "~a: ~a 不是 ~a 的倍数" d v scale))
                (set-fields-value! fields (quotient v scale) d))]
          ;; 整数
          [(and (pair? (binding-numbers b)) (exact-integer? (car (binding-numbers b)))
                (= 1 (length (binding-numbers b))))
           (set-fields-value! fields (car (binding-numbers b)) d)]
          [else (fail "~a: ~a 不会编码" d (binding-text b))])))
;; 省略的可选寄存器 (encoded_in 里有、没有绑定)
    (for ([p (in-list (encoding-encoded-in e))]
          #:unless (for/or ([b (in-list binds)]) (equal? (binding-display b) (car p)))
          #:when (regexp-match? register-display-rx (car p))
          #:when (andmap (lambda (f) (hash-ref positions f #f)) (cdr p))
          #:unless (for*/or ([f (in-list (cdr p))]
                             [pos (in-value (hash-ref positions f))]
                             [k (in-range (cadr pos))])
                     (hash-ref bits (+ (car pos) k) #f)))
      (set-fields-value! (cdr p) (if (regexp-match? #rx"^RET" (encoding-id e)) 30 31) (car p)))
    ;; 省略的访存偏移
    (for ([p (in-list (encoding-encoded-in e))]
          #:when (member (car p) '("<pimm>" "<simm>"))
          #:unless (for/or ([b (in-list binds)]) (equal? (binding-display b) (car p)))
          #:when (andmap (lambda (f) (hash-ref positions f #f)) (cdr p)))
      (set-fields-value! (cdr p) 0 (car p)))
    ;; SYS 别名的 Rt
    (when (and (equal? (encoding-parent e) "SYS_CR_systeminstrs") (hash-ref positions "Rt" #f)
               (not (assoc "Rt" (map (lambda (p) (cons (cadr p) #t)) (encoding-encoded-in e)))))
      (match-define (list start width) (hash-ref positions "Rt"))
      (unless (for/or ([k (in-range width)]) (hash-ref bits (+ start k) #f))
        (set-field! "Rt" "11111" "Rt")))
    ;; 可选关键字没写: 字段里剩下的单个 x 置 0
    (for ([p (in-list (encoding-encoded-in e))]
          #:unless (for/or ([b (in-list binds)]) (equal? (binding-display b) (car p)))
          #:when (= 1 (length (cdr p)))
          #:when (equal? (car p) "<nb>"))
      (define pat (cond [(assoc (cadr p) (encoding-fixed e)) => cdr] [else #f]))
      (when pat
        (set-field! (cadr p) (list->string (for/list ([c (in-string pat)]) (if (char=? c #\x) #\0 c))) (car p))))
    ;; MOPS 的 sz
    (when (and (regexp-match? #rx"_mem(cms|set|cpy|set_go|_go)" (encoding-id e)) (hash-ref positions "sz" #f))
      (match-define (list start width) (hash-ref positions "sz"))
      (unless (for/or ([k (in-range width)]) (hash-ref bits (+ start k) #f))
        (set-field! "sz" (make-string width #\0) "sz")))
    (for ([grp (in-list (group-by car (reverse deferred)))])
      (match-define (list f s who) (argmax (lambda (x) (string->number (cadr x) 2)) grp))
      (match-define (list start width) (hash-ref positions f))
      (unless (for/or ([k (in-range width)]) (hash-ref bits (+ start k) #f))
        (set-field! f s who)))
    (for ([i (in-range 32)] #:unless (hash-ref bits i #f))
      (fail "第 ~a 位没有取值" i))
    (cons 'ok (for/sum ([i (in-range 32)]) (* (hash-ref bits i) (arithmetic-shift 1 i))))))

(define (number->bits v w)
  (list->string (for/list ([k (in-range (- w 1) -1 -1)]) (if (bitwise-bit-set? v k) #\1 #\0))))

;; 寄存器的编号: 数值记号, 或原文里的数字 (xzr/wzr 为 31)
(define (register-number b)
  (define t (binding-text b))
  (cond
    [(member t '("xzr" "wzr" "sp" "wsp")) 31]
    [(and (pair? (binding-numbers b)) (exact-integer? (car (binding-numbers b)))) (car (binding-numbers b))]
    [(regexp-match #px"([0-9]+)" t) => (lambda (m) (string->number (cadr m)))]
    [else #f]))

;; 编号 -> 字段值 (check.rkt value-rule 里 "寄存器号与字段值不等的" 那几类)
(define (register-field-value b n fields widths)
  (define width (for/sum ([f (in-list fields)]) (hash-ref widths f 0)))
  (define d (binding-display b))
  (cond
    [(and (regexp-match? #rx"^pn" (binding-text b)) (= width 3)) (- n 8)]
    [(and (member d '("<Wv>" "<Ws>")) (= width 2)) (- n (if (>= n 12) 12 8))]
    [else n]))

;; GNU 指令文本 (normalize.rkt 规整过的) -> (cons 'ok 指令字) | (cons 'error 消息)。
;; 候选编码与绑定的枚举同 validate.rkt validate-spelling; 过了 check 的都编码, 结果不止一个
;; 指令字时报错 (写法有歧义, 不选)
(define (encode-text layouts g text)
  (or (for/first ([t (in-list (cons text (register-list-respellings text)))]
                  #:when (eq? (car (encode-text* layouts g t)) 'ok))
        (encode-text* layouts g t))
      (encode-text* layouts g text)))

(define (encode-text* layouts g text)
  (define mnemonic (string->symbol (car (regexp-match #px"^[^\\s]*" text))))
  (define results
    (for*/list ([e (in-list (candidate-encodings g text))]
                [binds (in-list (match-text (grammar-rules g) (grammar-tokens g) (encoding-symbols e) text))]
                #:when (null? (check-bindings (grammar-rules g) (encoding-id e) (encoding-parent e)
                                              (encoding-encoded-in e) (encoding-widths e) (encoding-fixed e) (encoding-group e)
                                              mnemonic binds text #:excluded (encoding-excluded e))))
      (cons e (encode-instruction layouts g e binds text))))
  (define words (remove-duplicates (for/list ([r (in-list results)] #:when (eq? (cadr r) 'ok)) (cddr r))))
  (cond
    [(null? results) (cons 'error "没有编码匹配")]
    [(= 1 (length words)) (cons 'ok (car words))]
    [(pair? words) (cons 'error (format "几个编码给出不同的指令字: ~a"
                                        (for/list ([r (in-list results)] #:when (eq? (cadr r) 'ok))
                                          (format "~a=~x" (encoding-id (car r)) (cddr r)))))]
    [else (cons 'error (format "~a: ~a" (encoding-id (car (car results))) (cddr (car results))))]))

(define (encoding-mnemonic-sym text)
  (string->symbol (car (regexp-match #px"^[^\\s]*" text))))

(define (prfop-value name)
  (define n (string-downcase name))
  (cond
    [(equal? n "ir") 24]
    [(regexp-match #px"^(pld|pli|pst)(l1|l2|l3|slc)(keep|strm)$" n)
     => (lambda (m)
          (+ (* 8 (case (cadr m) [("pld") 0] [("pli") 1] [("pst") 2]))
             (* 2 (case (caddr m) [("l1") 0] [("l2") 1] [("l3") 2] [("slc") 3]))
             (if (equal? (cadddr m) "strm") 1 0)))]
    [else #f]))
