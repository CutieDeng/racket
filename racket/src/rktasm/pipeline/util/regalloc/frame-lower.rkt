#lang racket/base

;; ============================================================
;; pipeline/util/regalloc/frame-lower.rkt - 局部槽引用换成 x29 的立即数偏移 (纯)
;; ============================================================
;;
;; 设计见 docs/frame-ir-design.md 4.7。在保存区的大小确定之后 (analyze-save-load)、
;; .save/.restore 展开之前调用。局部区在保存区之上:
;;
;;   高地址  ── 局部区 (.frame 的参数那么多字节, 对齐到 16)
;;           ── 保存区 (cs 字节)
;;   保存区底 ── 首个 .save 之后的 sp
;;   x29     ── 建帧时的 sp = 保存区底 + f (f ≤ 0: .save 与建帧点之间的 sub sp)
;;
;; 槽偏移 off、指令里的立即数 k (槽内偏移) -> x29 + (-f) + cs + off + k。
;;
;; 认的指令形式是白名单: 基址为局部槽的立即数访存 (ldr/str 一类与 ldp/stp), 与
;; add xN, local.名字, #k 取地址。换算后的立即数编码不了、访问越出局部区, 都报错。
;;
;; (lower-frame-locals fn context) -> fn*    出错时 raise (error 'frame-lower …)

(require racket/match
         racket/list
         racket/pvector
         racket/intmap
         "../../../parser/util/ast.rkt"
         "../../../semantic/util/control-flow.rkt"
         "save-load.rkt"
         (only-in "save-points.rkt" frame-setup-info-sp-offset)
         (only-in "frame-lift.rkt" frame-live-points sv? sv-bytes sv-pl)
         (only-in "../../../semantic/util/unreachable-blocks.rkt" fn-entry-reachable-keys))

(provide lower-frame-locals
         function-local-refs?)

(define (align-up n a) (* a (quotient (+ n a -1) a)))

(define (operand-refs op)
  (cond [(local-ref? op) (list op)]
        [(ast-mem? op) (append (operand-refs (ast-mem-base op)) (operand-refs (ast-mem-offset op)))]
        [(ast-reglist? op) (append-map operand-refs (ast-reglist-regs op))]
        [else '()]))

(define (statement-refs st)
  (if (ast-ins? st) (append-map operand-refs (ast-ins-operands st)) '()))

(define (function-local-refs? fn)
  (for*/or ([(k b) (in-intmap (asm-function-blocks fn))]
            [st (in-pvector (basic-block-instructions b))])
    (pair? (statement-refs st))))

;; 单寄存器的立即数访存: 助记符 -> 访问的字节数 (#f: 取数据寄存器的宽度)
(define single-access
  (hasheq 'ldr #f 'str #f 'ldur #f 'stur #f
          'ldrb 1 'strb 1 'ldrsb 1 'ldrh 2 'strh 2 'ldrsh 2 'ldrsw 4))
(define unscaled-mnemonics '(ldur stur))

(define (plain-loc l)
  (srcloc (srcloc-source l) (srcloc-line l) (srcloc-column l) (srcloc-position l) (srcloc-span l)))

(define (where st)
  (define l (ast-ins-loc st))
  (if (and (srcloc? l) (srcloc-line l))
      (format "~a:~a: ~a" (or (srcloc-source l) "<unknown>") (srcloc-line l) (ast->string st))
      (ast->string st)))

(define (lower-frame-locals fn context)
  (cond
    [(not (function-local-refs? fn)) fn]
    [else
     (define name (asm-function-name fn))
     (define (fail st fmt . args)
       (error 'frame-lower "~a: 函数 ~a 的局部槽引用: ~a" (where st) name (apply format fmt args)))
     (define first-st
       (for*/first ([(k b) (in-intmap (asm-function-blocks fn))]
                    [st (in-pvector (basic-block-instructions b))]
                    #:when (pair? (statement-refs st)))
         st))
     ;; 局部区的字节数: .frame 的参数 (frame-locals.rkt 已改成总数)
     (define local-bytes
       (for*/fold ([n 0]) ([(k b) (in-intmap (asm-function-blocks fn))]
                           [st (in-pvector (basic-block-instructions b))]
                           #:when (and (ast-directive? st) (eq? (ast-directive-kind st) 'frame)))
         (match (ast-directive-args st) [(list (? exact-integer? v)) (max n v)] [_ n])))
     (define total (save-load-context-total-stack-size context))
     (define setup (save-load-context-frame-setup context))
     (define f (and setup (frame-setup-info-sp-offset setup)))
     (unless f
       (fail first-st "建帧点不在首个 .save 之后的同一块里, 或其间对 sp 的调整算不出; 写成 .save 之后紧跟 .frame"))
     (define cs (- total (align-up local-bytes 16)))
     ;; 引用处的帧指针 (栈帧分析记下的) 要是这里用的建帧点建的: 函数里再建一次帧时两者不同
     (define (delta st r)
       (define slot (frame-note-depth (ast-reg-loc r)))
       (when (and (pair? slot) (not (= (cdr slot) (- f))))
         (fail st "这里的帧指针不是首个 .save 之后的那个建帧点建的 (函数里又建了一次帧); 带局部槽的函数只建一次帧"))
       (+ (- f) cs (local-ref-offset r)))
     (define (plain r) (struct-copy ast-reg r [loc (plain-loc (ast-reg-loc r))]))
     ;; 槽偏移 off 处起 width 字节在不在局部区里
     (define (check-range st r k width)
       (define off (local-ref-offset r))
       (unless (exact-integer? off)
         (fail st "槽还没有排布 (内部错误: 没有经过 resolve-frame-locals)"))
       (unless (and (>= k 0) (<= (+ off k width) local-bytes))
         (fail st "访问 [~a, ~a) 越出局部区 (~a 字节)" (+ off k) (+ off k width) local-bytes)))
     (define (lower st)
       (define m (ast-ins-mnemonic st))
       (define ops (ast-ins-operands st))
       (define (rebuild ops*) (ast-ins m (ast-ins-suffix st) ops* (ast-ins-loc st)))
       (match ops
         ;; add xN, local, #k
         [(list (? ast-reg? d) (? local-ref? r) (? ast-imm? imm))
          #:when (and (eq? m 'add) (not (local-ref? d)))
          (define k (ast-imm-value imm))
          (check-range st r k 0)          ; 取地址: 可以是局部区末尾之后的那个地址
          (define v (+ k (delta st r)))
          (unless (<= 0 v 4095)
            (fail st "换算后的立即数 ~a 超出 add 的范围 [0, 4095]" v))
          (rebuild (list d (plain r) (ast-imm v (ast-imm-loc imm))))]
         ;; 访存: 数据寄存器在前, 最后一个操作数是基址为局部槽的访存
         [(list (? ast-reg? data) ... (? ast-mem? mem))
          #:when (and (local-ref? (ast-mem-base mem))
                      (not (ormap local-ref? data))
                      (not (memq (ast-mem-index-mode mem) '(pre post))) (not (ast-mem-shift mem)) (not (ast-mem-extend mem))
                      (or (not (ast-mem-offset mem)) (ast-imm? (ast-mem-offset mem))))
          (define r (ast-mem-base mem))
          (define k (if (ast-mem-offset mem) (ast-imm-value (ast-mem-offset mem)) 0))
          (define v (+ k (delta st r)))
          ;; z、p 的大小随向量长度变 (register-kind-bytes 为 #f): 不认
          (define (unit reg)
            (or (register-kind-bytes (ast-reg-kind reg))
                (fail st "不认识的访存形式 (z、p 寄存器的访存不支持局部槽)")))
          (cond
            [(and (memq m '(ldp stp)) (= (length data) 2) (= (unit (car data)) (unit (cadr data))))
             (define u (unit (car data)))
             (check-range st r k (* 2 u))
             (unless (and (zero? (remainder v u)) (<= -64 (quotient v u) 63))
               (fail st "换算后的偏移 ~a 编码不了 (~a 的偏移须是 ~a 的倍数, 在 [~a, ~a] 里); 把槽往前排或改用单条访存"
                     v m u (* -64 u) (* 63 u)))]
            [(and (hash-has-key? single-access m) (= (length data) 1))
             (define u (or (hash-ref single-access m) (unit (car data))))
             (check-range st r k u)
             (unless (if (memq m unscaled-mnemonics)
                         (<= -256 v 255)
                         (or (and (>= v 0) (zero? (remainder v u)) (<= (quotient v u) 4095))
                             (<= -256 v 255)))
               (fail st "换算后的偏移 ~a 编码不了" v))]
            [else (fail st "不认识的访存形式; 认 ldr/str/ldur/stur/ldrb/strb/ldrh/strh/ldrsb/ldrsh/ldrsw 与 ldp/stp")])
          (rebuild (append data
                           (list (struct-copy ast-mem mem
                                              [base (plain r)]
                                              [offset (ast-imm v (if (ast-mem-offset mem)
                                                                     (ast-imm-loc (ast-mem-offset mem))
                                                                     (ast-mem-loc mem)))]))))]
         [_ (fail st "不认识的形式; 认基址为 local 的立即数访存与 add xN, local.名字, #k")]))
     (define new-blocks
       (for/fold ([m (asm-function-blocks fn)]) ([(k b) (in-intmap (asm-function-blocks fn))])
         (intmap-set m k
                     (struct-copy basic-block b
                                  [instructions
                                   (for/pvector ([st (in-pvector (basic-block-instructions b))])
                                     (if (pair? (statement-refs st)) (lower st) st))]))))
     (struct-copy asm-function fn [blocks new-blocks])]))

;; ============================================================
;; 入口预留的溢出区 (docs/frame-ir-design.md 4.2、4.6; rewriter.rkt 的 'entry 布局)
;; ============================================================
;;
;;   高地址   调用方的区域 (栈传参数)
;;   E        调用方的 sp (函数入口时)
;;            溢出区 S 字节 (入口第一条之前 sub sp, sp, #S)
;;   E' = E − S   用户代码看到的「入口 sp」; 栈帧分析的深度相对它
;;            …用户的帧 (保存区、局部区、sub sp 分出的区)…
;;   x29 = E' − D   D = 建帧深度 (函数信息 'frame-fp-depth) 换成的字节数
;;
;; 换算:
;;   - 溢出槽 [x29('spill), #off]        ->  [x29, #D + off]
;;   - 用户按 sp、x29 的引用 (栈帧分析加了注记的), 地址在 E' 或之上的指向调用方的区域, 实际在
;;     E 或之上: 立即数加 S。地址在 E' 之下的是自己的帧, 随帧下移, 不变。
;;     取地址而恰在 E' 上的分不出是帧顶的尾后地址还是第一个栈传参数的地址: 报错
;;   - 动态区里按 sp 的引用、帧地址的拷贝 (mov xN, sp)、比较: 不变 (假定它们指向自己的帧)
;;
;; (lower-frame-spills fn context) -> fn*    出错时 raise (error 'frame-lower …)

(provide lower-frame-spills)

(define (spill-ref? r)
  (and (ast-reg? r)
       (let ([l (ast-reg-loc r)]) (and (frame-note? l) (eq? (frame-note-anchor l) 'spill)))))

;; 立即数访存编码得了吗: m 助记符, data 数据寄存器, v 偏移 -> #t | 说明
(define (mem-offset-problem m data v)
  (define (unit reg) (register-kind-bytes (ast-reg-kind reg)))
  (cond
    [(and (memq m '(ldp stp ldpsw)) (= (length data) 2) (unit (car data)))
     (define u (if (eq? m 'ldpsw) 4 (unit (car data))))
     (if (and (zero? (remainder v u)) (<= -64 (quotient v u) 63))
         #f
         (format "~a 的偏移须是 ~a 的倍数, 在 [~a, ~a] 里" m u (* -64 u) (* 63 u)))]
    [(and (hash-has-key? single-access m) (= (length data) 1)
          (or (hash-ref single-access m) (unit (car data))))
     (define u (or (hash-ref single-access m) (unit (car data))))
     (if (if (memq m unscaled-mnemonics)
             (<= -256 v 255)
             (or (and (>= v 0) (zero? (remainder v u)) (<= (quotient v u) 4095))
                 (<= -256 v 255)))
         #f
         (format "~a 的偏移超出范围" m))]
    [else "不认识的访存形式"]))

;; #n、#n, lsl #0、#n, lsl #12 -> 字节数; 别的 #f
(define (imm-amount ops)
  (define (scaled n sh) (case sh [(0) n] [(12) (* n 4096)] [else #f]))
  (match ops
    [(list (? ast-imm? n)) (ast-imm-value n)]
    [(list (? ast-imm? n) (ast-shift 'lsl #f _) (? ast-imm? sh)) (scaled (ast-imm-value n) (ast-imm-value sh))]
    [(list (? ast-imm? n) (ast-shift 'lsl (? exact-integer? sh) _)) (scaled (ast-imm-value n) sh)]
    [_ #f]))

;; 认得的立即数访存访问多少字节; 认不出为 #f
(define (mem-access-bytes m data)
  (define (unit reg) (and (ast-reg? reg) (register-kind-bytes (ast-reg-kind reg))))
  (cond
    [(and (memq m '(ldp stp)) (= (length data) 2) (unit (car data))) (* 2 (unit (car data)))]
    [(and (eq? m 'ldpsw) (= (length data) 2)) 8]
    [(and (hash-has-key? single-access m) (= (length data) 1))
     (or (hash-ref single-access m) (unit (car data)))]
    [else #f]))

;; 认不出形式的访存按这么多字节算 (ld1/st1 四个 q 寄存器是 64 字节)
(define unknown-access-bytes 64)

(define compare-mnemonics '(cmp cmn tst ccmp ccmn cbz cbnz tbz tbnz))

(define (lower-frame-spills fn context)
  (define layout (fn-get-info fn 'fp-spill-layout #f))
  (define S (fn-get-info fn 'fp-spill-reserved 0))
  ;; 可伸缩溢出区 (z、谓词的槽) 的 VL 个数; 它在定长溢出区之下, 紧贴 E'
  (define K (fn-get-info fn 'fp-spill-sve-units 0))
  (cond
    [(not (and (pair? layout) (eq? (car layout) 'entry) (or (positive? S) (positive? K)))) fn]
    [else
     (define name (asm-function-name fn))
     (define (fail st fmt . args)
       (error 'frame-lower "~a: 函数 ~a (溢出区 ~a 字节, 在入口预留): ~a" (where st) name S (apply format fmt args)))
     (define total (save-load-context-total-stack-size context))
     ;; 深度的数值部分: 整数, 或带向量长度部分的 (sv 字节 pl)
     (define (depth-bytes n) (if (sv? n) (sv-bytes n) n))
     (define (depth-pl n) (if (sv? n) (sv-pl n) 0))
     ;; x29 到 E' 之间随向量长度变的部分 (VL 个数): 保存区里 z、谓词的那一段 (建帧点在 .save 的区域
     ;; 之下时)。有它或有可伸缩溢出区时, 定长槽、可伸缩槽的地址都是「字节数 + n·VL」, 一条访存写不出:
     ;; 溢出重写已把地址算进临时寄存器 (add xT, x29, #…; rewriter.rkt 'entry-vl), 这里补 addvl
     ;; 以 PL (VL/8) 计: 保存区里的 VL 个数 × 8, 加上建帧深度自己的向量长度部分 (用户在建帧之前
     ;; addvl/addpl sp 分出的)
     (define fp-depth (fn-get-info fn 'frame-fp-depth #f))
     (define Dpl (+ (if (and (pair? fp-depth) (car fp-depth)) (* 8 (save-load-context-sve-stack-slots context)) 0)
                    (if (pair? fp-depth) (depth-pl (cdr fp-depth)) 0)))
     (define scalable? (positive? (+ Dpl (* 8 K))))
     (define no-vl "这个函数的帧里有随向量长度变的保存区或溢出区, 访问入口 sp 或之上 (调用方的区域) 的偏移不是立即数: 不支持")
     ;; xT 加 pl 个 PL: addvl xT, xT, #n (整 VL 的部分), 余下的 addpl; 每条的立即数在 [-32, 31]
     (define (addvl-instructions reg pl loc)
       (define (chunks m n)
         (let loop ([n n] [acc '()])
           (if (zero? n)
               (reverse acc)
               (let ([c (min 31 n)])
                 (loop (- n c) (cons (ast-ins m #f (list reg reg (ast-imm c no-srcloc)) loc) acc))))))
       (append (chunks 'addvl (quotient pl 8)) (chunks 'addpl (remainder pl 8))))
     (define (anchored? r anchor)
       (and (ast-reg? r)
            (let ([l (ast-reg-loc r)]) (and (frame-note? l) (eq? (frame-note-anchor l) anchor)))))
     ;; 深度 (saved? . n) -> 该点的 sp 或 x29 在 E' 之下多少字节。n 带向量长度部分 (sv 字节 pl) 时
     ;; 只算字节部分: 是真实距离的下界 (判「够不着入口 sp」时偏保守)
     (define (below-entry depth)
       (and (pair? depth)
            (+ (if (car depth) total 0) (depth-bytes (cdr depth)))))
     (define D (below-entry (fn-get-info fn 'frame-fp-depth #f)))
     (unless D
       (error 'frame-lower "函数 ~a: 没有建帧深度 (内部错误: 入口预留的溢出区要栈帧分析的结果)" name))
     ;; 带静态深度注记的 sp、x29: 到 E' 的距离; 不是这类操作数为 #f。
     ;; 深度为 (#f . 0) 的 (sp 还在入口深度: 压栈之前、弹栈之后) 不算: 溢出区在 sp 离开入口深度时才
     ;; 预留, 此时 sp 就是调用方的 sp, 引用不用动
     (define (frame-distance r)
       (define l (and (ast-reg? r) (ast-reg-loc r)))
       (and (frame-note? l) (memq (frame-note-anchor l) '(sp fp))
            (not (equal? (frame-note-depth l) '(#f . 0)))
            (below-entry (frame-note-depth l))))
     ;; 这条引用到入口 sp 之间有没有随向量长度变的部分 (函数级的, 或它自己的深度带的)
     (define (ref-scalable? r)
       (define l (and (ast-reg? r) (ast-reg-loc r)))
       (or scalable?
           (and (frame-note? l) (pair? (frame-note-depth l)) (sv? (cdr (frame-note-depth l))))))
     ;; 带注记、深度为 (#f . 0) 的 sp (压栈之前、弹栈之后: 此刻 sp 就是调用方的 sp, 溢出区没有预留)
     (define (entry-depth-sp? r)
       (define l (and (ast-reg? r) (ast-reg-loc r)))
       (and (frame-note? l) (eq? (frame-note-anchor l) 'sp) (equal? (frame-note-depth l) '(#f . 0))))
     ;; 这时 sp 之上是调用方的区域, 引用不变; sp 之下是自己的帧将要占的地方, 帧整体下移 S,
     ;; 引用跟着减 S
     (define (lower-at-entry-depth st)
       (define m (ast-ins-mnemonic st))
       (define ops (ast-ins-operands st))
       (define mem (for/first ([op (in-list ops)] #:when (ast-mem? op)) op))
       (define data (filter (lambda (op) (not (ast-mem? op))) ops))
       (cond
         [(and mem (entry-depth-sp? (ast-mem-base mem)))
          (define imm? (and (not (ast-mem-shift mem)) (not (ast-mem-extend mem))
                            (or (not (ast-mem-offset mem)) (ast-imm? (ast-mem-offset mem)))))
          (define k (and imm? (if (ast-mem-offset mem) (ast-imm-value (ast-mem-offset mem)) 0)))
          (define known (and (andmap ast-reg? data) (mem-access-bytes m data)))
          (cond
            [(memq (ast-mem-index-mode mem) '(pre post)) st]          ; 压栈弹栈: 相对量
            [(not imm?) (fail st "sp 在入口深度时按 sp 访存而偏移不是立即数")]
            [(>= k 0) st]                                               ; 调用方的区域
            [(positive? K) (fail st "sp 在入口深度时访问 sp 之下, 而帧顶有随向量长度变的溢出区: 不支持")]
            [(not known) (fail st "sp 在入口深度时访问 sp 之下, 而访存形式认不出")]
            [(> (+ k known) 0) (fail st "访问跨过入口 sp")]
            [else
             (define v (- k S))
             (define why (mem-offset-problem m data v))
             (when why (fail st "sp 在入口深度时访问 sp 之下 (自己的帧), 偏移减去溢出区之后是 ~a, 编码不了 (~a)" v why))
             (ast-ins m (ast-ins-suffix st)
                      (append data
                              (list (struct-copy ast-mem mem [offset (ast-imm v (ast-imm-loc (ast-mem-offset mem)))])))
                      (ast-ins-loc st))])]
         ;; sub xN, sp, #n: sp 之下的地址
         [(and (memq m '(sub subs)) (pair? ops) (ast-reg? (car ops)) (not (eq? (ast-reg-id (car ops)) 'sp))
               (pair? (cdr ops)) (entry-depth-sp? (cadr ops)))
          (define n (imm-amount (cddr ops)))
          (cond [(not n) (fail st "认不出的 sp 用法")]
                [(zero? n) st]
                [(positive? K) (fail st "sp 在入口深度时取 sp 之下的地址, 而帧顶有随向量长度变的溢出区: 不支持")]
                [(and (eq? m 'sub) (= (length (cddr ops)) 1) (<= (+ n S) 4095))
                 (ast-ins m (ast-ins-suffix st)
                          (list (car ops) (cadr ops) (ast-imm (+ n S) (ast-imm-loc (caddr ops))))
                          (ast-ins-loc st))]
                [else (fail st "sp 在入口深度时取 sp 之下的地址, 立即数加上溢出区之后超出范围")])]
         [else st]))
     (define ambiguous
       "地址恰在入口 sp 上: 分不出是自己的帧顶的尾后地址 (不随溢出区移动) 还是第一个栈传参数的地址 (要加溢出区的大小); 帧顶用 local.名字 加偏移写")
     (define (lower st)
       (define m (ast-ins-mnemonic st))
       (define ops (ast-ins-operands st))
       (define (rebuild ops*) (ast-ins m (ast-ins-suffix st) ops* (ast-ins-loc st)))
       (define mem (for/first ([op (in-list ops)] #:when (ast-mem? op)) op))
       (define data (filter (lambda (op) (not (ast-mem? op))) ops))
       (define base (and mem (ast-mem-base mem)))
       (define (with-offset mm v)
         (struct-copy ast-mem mm
                      [offset (ast-imm v (if (ast-mem-offset mm) (ast-imm-loc (ast-mem-offset mm)) (ast-mem-loc mm)))]))
       (define noted-plain (filter frame-distance data))
       (cond
         ;; ---- 溢出槽 ----
         [(and mem (spill-ref? base))
          (define k (if (ast-mem-offset mem) (ast-imm-value (ast-mem-offset mem)) 0))
          (when scalable?
            (fail st "保存区或溢出区里有随向量长度变的部分, 而这个函数的溢出槽按一条访存生成 (内部错误)"))
          (define v (+ D k))
          (define why (mem-offset-problem m data v))
          (when why (fail st "溢出槽的偏移 ~a 编码不了 (~a); 帧太大" v why))
          (rebuild (append data
                           (list (with-offset (struct-copy ast-mem mem [base (struct-copy ast-reg base [loc no-srcloc])])
                                              v))))]
         ;; ---- 溢出槽的地址 (函数里有 z、谓词时): add xT, x29, #槽偏移 ----
         [(and (eq? m 'add) (= (length ops) 3) (ast-imm? (caddr ops))
               (or (anchored? (cadr ops) 'spill-fixed) (anchored? (cadr ops) 'spill-vl)))
          (define fixed? (anchored? (cadr ops) 'spill-fixed))
          ;; 定长槽在可伸缩溢出区之上: E' + K·VL + 槽偏移; 可伸缩溢出区的底就是 E'
          (define v (+ D (if fixed? (ast-imm-value (caddr ops)) 0)))
          (unless (<= 0 v 4095) (fail st "溢出槽的地址偏移 ~a 超出 add 的范围; 帧太大" v))
          (define a (car ops))
          (cons (rebuild (list a (struct-copy ast-reg (cadr ops) [loc no-srcloc]) (ast-imm v (ast-imm-loc (caddr ops)))))
                (addvl-instructions a (+ Dpl (if fixed? (* 8 K) 0)) (ast-ins-loc st)))]
         ;; ---- 按 sp、x29 访存 (栈帧分析加了静态深度的注记) ----
         [(and mem (frame-distance base))
          (define dist (frame-distance base))
          (define mode (ast-mem-index-mode mem))
          (define imm? (and (not (ast-mem-shift mem)) (not (ast-mem-extend mem))
                            (or (not (ast-mem-offset mem)) (ast-imm? (ast-mem-offset mem)))))
          (define k (and imm? (if (ast-mem-offset mem) (ast-imm-value (ast-mem-offset mem)) 0)))
          (define known (and (andmap ast-reg? data) (mem-access-bytes m data)))
          (define width (or known unknown-access-bytes))
          ;; 这条引用自己的深度里随向量长度变的部分 (PL 个数); 最小的向量长度下一个 PL 是 2 字节,
          ;; 所以按字节的访问至少还有 2q 字节的余量
          (define q (let ([d (frame-note-depth (ast-reg-loc base))]) (if (pair? d) (depth-pl (cdr d)) 0)))
          (define near (+ dist (* 2 q)))
          ;; 数据是 z ('z) 或谓词 ('p) 寄存器 (含寄存器表里的)
          (define scalable-data?
            (for/or ([d (in-list data)])
              (define r (cond [(ast-reg? d) d] [(and (ast-reglist? d) (pair? (ast-reglist-regs d))) (car (ast-reglist-regs d))] [else #f]))
              (and r (or (and (eq? (ast-reg-kind r) 'z) 'z)
                         (and (memq (ast-reg-kind r) '(p pn)) 'p)))))
          (cond
            [(pair? noted-plain) (fail st "认不出的形式 (数据操作数里有 sp 或 x29)")]
            ;; z、谓词寄存器的访存 ([base]、[base, #n, mul vl]): 偏移按向量长度缩放, 访问多少字节也随
            ;; 向量长度变 (多寄存器的 st2d–st4d 是几个向量长度, ld1rd 一类只读几个字节), 汇编时定不下
            ;; 它的终点。这里只判起点: 起点在自己的帧里 (入口 sp 之下) 的是对自己帧的访问, 不变; 它
            ;; 写不写得出自己的帧, 与有没有溢出区无关, 是源码自己的事。起点 = n 个单位 (z 为 8 个 PL,
            ;; 谓词为 1 个 PL); base 到入口 sp 是 dist 字节加 q 个 PL (这条引用自己的深度里 addvl/addpl
            ;; sp 分出的部分)。起点在入口 sp 之下 ⇔ (起点 − q) 个 PL < dist 字节, 要对 PL 的 2–32 字节
            ;; 都成立: 起点 < q 恒成立; 相等时要 dist > 0; 超出时按 PL = 32 字节算
            [(and scalable-data? (not (ast-mem-extend mem)) (not (memq mode '(pre post)))
                  (or (not (ast-mem-shift mem)) (eq? (ast-shift-kind (ast-mem-shift mem)) '|mul vl|))
                  (or (not (ast-mem-offset mem)) (ast-imm? (ast-mem-offset mem)))
                  (or (ast-mem-shift mem) (not (ast-mem-offset mem))))
             (define n (if (ast-mem-offset mem) (ast-imm-value (ast-mem-offset mem)) 0))
             (define start (* n (if (eq? scalable-data? 'p) 1 8)))             ; 以 PL 计
             (if (or (negative? n)
                     (< start q)
                     (< (* (- start q) 32) dist))
                 st
                 (fail st "按向量长度缩放的访存的起点可能在入口 sp 或之上 (调用方的区域): 不支持"))]
            [(not imm?) (fail st "按 sp 或 x29 访存而偏移不是立即数: 分不出访问的是自己的帧还是调用方的区域")]
            ;; 带写回: 前变址访问 base + k, 后变址访问 base; 都只能在自己的帧里
            [(memq mode '(pre post))
             (define at (if (eq? mode 'pre) k 0))
             (if (<= (+ at width) near)
                 st
                 (fail st "带写回的访存碰到入口 sp 或之上 (调用方的区域): 改成不带写回的 [sp, #k]"))]
            [(<= (+ k width) near) st]                       ; 自己的帧: 不变
            [(not known)
             (fail st "认不出的访存形式碰到入口 sp 或之上 (调用方的区域); 认 ldr/str 一类与 ldp/stp")]
            [(< k dist) (fail st "访问跨过入口 sp (一部分在自己的帧里, 一部分在调用方的区域)")]
            [(ref-scalable? base) (fail st no-vl)]
            [else                                            ; 调用方的区域: 加 S
             (define v (+ k S))
             (define why (mem-offset-problem m data v))
             (when why (fail st "访问入口 sp 之上 (栈传参数), 偏移加上溢出区之后是 ~a, 编码不了 (~a)" v why))
             (rebuild (append data (list (with-offset mem v))))])]
         [(null? noted-plain) (lower-at-entry-depth st)]
         ;; ---- 写 sp (调整、复原): 相对量, 不变 ----
         [(and (pair? ops) (ast-reg? (car ops)) (eq? (ast-reg-id (car ops)) 'sp)
               (not (memq m compare-mnemonics)))
          st]
         ;; ---- 比较 ----
         [(memq m compare-mnemonics) st]
         [else
          (match ops
            ;; 取地址: add/adds/sub/subs xN, sp|x29, #k [, lsl #12]
            [(list (? ast-reg? d) (? frame-distance src) rest ...)
             #:when (and (memq m '(add adds sub subs)) (imm-amount rest) (not (frame-distance d)))
             (define n (imm-amount rest))
             (define k (if (memq m '(sub subs)) (- n) n))
             (define dist (frame-distance src))
             (cond
               [(< k dist) st]
               [(ref-scalable? src) (fail st no-vl)]
               [(= k dist) (fail st ambiguous)]
               [(and (eq? m 'add) (= (length rest) 1) (<= 0 (+ n S) 4095))
                (rebuild (list d src (ast-imm (+ n S) (ast-imm-loc (car rest)))))]
               [else (fail st "取入口 sp 之上的地址 (栈传参数) 而写法不是 add xN, sp|x29, #k, 或加上溢出区之后立即数超出范围")])]
            ;; 拷贝: mov xN, sp|x29
            [(list (? ast-reg? d) (? frame-distance src))
             #:when (and (eq? m 'mov) (not (frame-distance d)))
             (if (zero? (frame-distance src)) (fail st ambiguous) st)]
            [_ (fail st "认不出的 sp 或 x29 用法")])]))
     ;; 溢出访问只能在 x29 是本帧的帧指针、溢出区已预留的地方 (frame-lift.rkt)
     (define live (frame-live-points fn))
     (define entry-reachable (fn-entry-reachable-keys fn))
     (define (spill-access? st)
       (and (ast-ins? st)
            (for/or ([op (in-list (ast-ins-operands st))])
              (or (and (ast-mem? op) (spill-ref? (ast-mem-base op)))
                  (anchored? op 'spill-fixed) (anchored? op 'spill-vl)))))
     (define new-blocks
       (for/fold ([bm (asm-function-blocks fn)]) ([(k b) (in-intmap (asm-function-blocks fn))])
         (intmap-set bm k
                     (struct-copy basic-block b
                                  [instructions
                                   (for/fold ([out (pvector-empty)])
                                             ([st (in-pvector (basic-block-instructions b))] [i (in-naturals)])
                                     (when (and (spill-access? st) (not (hash-ref live (cons k i) #f)))
                                       ;; 从入口沿控制流到不了的块 (只经 bl 到本函数的标号、取地址的标号到达;
                                       ;; 没有被引用的在分配之前已删掉, unreachable-blocks.rkt): 栈帧的数据流
                                       ;; 走不到这里, 不知道帧的状态 (独立复审 r11 F2: 原先与下一条同一个文本)
                                       (if (hash-ref entry-reachable k #f)
                                           (fail st "溢出的值在帧之外用到 (这里 x29 不是本帧的帧指针, 或 sp 在入口深度): 把用到它的代码放在建帧之后、拆帧之前")
                                           (fail st "溢出的值在从函数入口沿控制流到不了的代码里用到 (这段代码只经 bl 到本函数的标号或取地址的标号到达, 不知道这里的帧指针与 sp 的状态, 按 x29 寻址的溢出槽不能用): 减少这段代码里同时活着的虚拟寄存器, 或把它写成单独的函数")))
                                     ;; 一条可以降低成几条 (地址加上 addvl)
                                     (define r (if (ast-ins? st) (lower st) st))
                                     (if (list? r)
                                         (for/fold ([out out]) ([x (in-list r)]) (pvector-cons-right out x))
                                         (pvector-cons-right out r)))]))))
     (struct-copy asm-function fn [blocks new-blocks])]))
