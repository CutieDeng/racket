#lang racket/base

;; ============================================================
;; pipeline/util/regalloc/frame-lift.rkt - 给读写 sp、x29 的操作数加帧注记 (纯)
;; ============================================================
;;
;; 设计见 docs/frame-ir-design.md (4.3a、4.4)。一遍前向数据流, 算出每条语句执行前 sp 相对函数
;; 入口的深度与 x29 是否已是本帧的帧指针; 认得的读写 sp、x29 的指令, 把 sp/x29 这个操作数的
;; 源位置换成带注记的 (frame-note), 指令本身不变 (解析之后仍有几处按 MRS 语法匹配指令);
;; 认不出的记成问题。寄存器替换 (rewriter.rkt substitute-operand) 原样保留操作数的源位置,
;; 注记随之保留到分配之后。
;;
;; 判定是白名单: 一条指令只要提到帧寄存器 (sp、wsp; x29 是或可能是帧指针时的 x29、w29),
;; 就必须落在下面列出的形式之一, 否则记成问题。
;;
;; 深度 (相对入口 sp, 往下为正): (cons saved? n)
;;   saved?  首个 .save 分配的区域 (保存区加 .frame N 的局部区, 大小要到分配之后才知道) 在不在其上
;;   n       其余由立即数的 sub/add sp、压栈弹栈分出的字节数 (不为负); 带随向量长度变的部分
;;           (addvl/addpl sp) 时是 (sv 字节 pl), pl 以谓词长度 PL 为单位 (1 VL = 8 PL)
;; sp 的状态: 深度 | (dyn r) (动态区: .alloca、sub sp, sp, xN 之后; r ≤ 0 为相对动态区底的偏移) |
;;   'lost (认不出的写法之后, 各前驱不一致, 或动态区里往上超过区底)
;; x29 的状态: 建帧时的深度 | #f (不是本帧的帧指针: 没建帧或已恢复, 此时 x29 是普通寄存器) |
;;   'mixed (各前驱不一致: 此时提到 x29 的指令都是问题)
;;
;; (frame-annotate fn #:mode) -> (values fn* 问题 注记数)
;;   mode  'auto    标准指示、手写帧记录、直接调整 sp 都认
;;         'strict  只认标准指示与 mov x29, sp; 手写帧记录、直接写 sp 的指令记成问题
;;   问题  (listof frame-problem): 认不出的语句与原因
;; 注记: sp 操作数 -> (frame-note … 'sp 深度) 或 (frame-note … 'dyn r);
;;       作基址或取地址、比较的源的 x29 (已建帧时) -> (frame-note … 'fp 建帧时的深度)。
;;       被读回或当数据存进内存的 x29 不注记。局部槽引用 (frame-note 'local, 寄存器是 x29) 的注记
;;       保持原样, 只检查它所在的位置已建帧且帧在首个 .save 的区域之下

(require racket/match
         racket/list
         racket/pvector
         racket/intmap
         "../../../parser/util/ast.rkt"
         "../../../semantic/util/control-flow.rkt"
         (only-in "../../../semantic/util/frame-pointer.rkt"
                  frame-pointer-mov? frame-directive? save-directive?)
         (only-in "save-points.rkt" epilogue-load-locs))

(provide (struct-out frame-note)
         (struct-out frame-problem)
         (struct-out dyn)
         (struct-out sv)
         frame-annotate
         frame-transitions
         frame-live-points
         frame-unbalanced-exit)

;; frame-note (带帧注记的源位置) 定义在 parser/util/ast.rkt
(struct frame-problem (statement reason) #:transparent)
(struct dyn (r) #:transparent)
(struct sv (bytes pl) #:transparent)
;; sp: 深度 | dyn | 'lost; fp: 建帧时的深度 | #f | 'mixed;
;; base: 首个 .save 之前的 n (结尾 .restore 之后回到 #f; #f 为还没有 .save)
(struct fst (sp fp base) #:transparent)

(define compare-mnemonics '(cmp cmn tst ccmp ccmn cbz cbnz tbz tbnz))
(define add-sub-mnemonics '(add sub adds subs))
;; 数据操作数可以是 x29 的访存: 存 (x29 当数据)、读回 (此后 x29 不再是帧指针)
(define plain-store-mnemonics '(str stp stur))
(define plain-load-mnemonics '(ldr ldp ldur))

;; #n、#n, lsl #0、#n, lsl #12
(define (imm-amount ops)
  (define (scaled n s) (case s [(0) n] [(12) (* n 4096)] [else #f]))
  (match ops
    [(list (? ast-imm? n)) (ast-imm-value n)]
    [(list (? ast-imm? n) (ast-shift 'lsl #f _) (? ast-imm? s)) (scaled (ast-imm-value n) (ast-imm-value s))]
    [(list (? ast-imm? n) (ast-shift 'lsl (? exact-integer? s) _)) (scaled (ast-imm-value n) s)]
    [_ #f]))

;; 寄存器编号为符号的是虚拟寄存器或 sp; 别名 fp 由解析器换成 x29
(define (sp-any? r) (and (ast-reg? r) (eq? (ast-reg-id r) 'sp)))                    ; sp、wsp
(define (sp64? r) (and (sp-any? r) (eq? (ast-reg-kind r) 'x)))
(define (r29? r) (and (ast-reg? r) (memq (ast-reg-kind r) '(x w)) (eqv? (ast-reg-id r) 29) #t))
(define (x29? r) (and (r29? r) (eq? (ast-reg-kind r) 'x)))
(define (static? sp) (pair? sp))
(define (mul-vl-mem? m)
  (define sh (ast-mem-shift m))
  (and (ast-shift? sh) (eq? (ast-shift-kind sh) '|mul vl|)))

;; .restore 的列表里有没有 x29
(define (restores-fp? st)
  (define args (ast-directive-args st))
  (and (pair? args)
       (or (eq? (car args) 'all)
           (and (list? (car args))
                (for/or ([r (in-list (car args))])
                  (r29? r))))))        ; 别名 fp 已由解析器换成 x29; 编号为 'fp 的是名叫 fp 的虚拟寄存器

(define (state-join a b)
  (cond [(not a) b]
        [(not b) a]
        [(equal? a b) a]
        [else (fst (if (equal? (fst-sp a) (fst-sp b)) (fst-sp a) 'lost)
                   (if (equal? (fst-fp a) (fst-fp b)) (fst-fp a) 'mixed)
                   (and (equal? (fst-base a) (fst-base b)) (fst-base a)))]))

;; 深度的数值部分加 bytes 字节与 pl 个 PL; 没有 PL 部分时是整数
(define (amt+ n bytes [pl 0])
  (define b (+ (if (sv? n) (sv-bytes n) n) bytes))
  (define q (+ (if (sv? n) (sv-pl n) 0) pl))
  (if (zero? q) b (sv b q)))

(define (amt-negative? n)
  (if (sv? n) (or (negative? (sv-bytes n)) (negative? (sv-pl n))) (negative? n)))

;; sp 加 d 字节与 dpl 个 PL (分配为负)。动态区里往上超过区底、或按 PL 调整: 'lost;
;; 静态深度成负 (高过入口 sp, 或进入首个 .save 的区域): 'above
(define (sp-move sp d [dpl 0])
  (cond [(static? sp)
         (define n (amt+ (cdr sp) (- d) (- dpl)))
         (if (amt-negative? n) 'above (cons (car sp) n))]
        [(dyn? sp) (let ([r (+ (dyn-r sp) d)]) (if (and (<= r 0) (zero? dpl)) (dyn r) 'lost))]
        [else sp]))

;; addvl/addpl 的立即数换成 PL 数
(define (pl-amount m ops)
  (match ops
    [(list (? ast-imm? n)) (* (ast-imm-value n) (if (eq? m 'addvl) 8 1))]
    [_ #f]))

;; 操作数里出现的寄存器 (访存的基址与变址、寄存器表的成员在内)
(define (operand-regs op)
  (cond [(ast-reg? op) (list op)]
        [(ast-mem? op) (append (operand-regs (ast-mem-base op)) (operand-regs (ast-mem-offset op)))]
        [(ast-reglist? op) (append-map operand-regs (ast-reglist-regs op))]
        [else '()]))

;; 语句提不提到 sp、wsp、x29、w29 (入口到不了的块的检查用; 帧指示一律算)
(define (frame-statement? st)
  (cond [(ast-directive? st) (and (memq (ast-directive-kind st) '(save! load! frame alloca)) #t)]
        [(ast-ins? st)
         (for*/or ([op (in-list (ast-ins-operands st))] [r (in-list (operand-regs op))])
           (or (sp-any? r) (r29? r)))]
        [else #f]))

(define above-why "sp 调到入口 sp 之上或首个 .save 的区域里")
(define restore-why "由 x29 复原 sp (strict: 由结尾的 .restore 复原)")

;; -> (values 新状态 新语句 问题或 #f 注记数)
;; alloca?: 函数里有 .alloca (结尾 .restore 之前由 x29 复原 sp; save-load.rkt)
(define (step st s mode epilogue-load? alloca?)
  (define sp (fst-sp s))
  (define fp (let ([f (fst-fp s)]) (and (pair? f) f)))        ; 建帧时的深度 | #f
  (define mixed? (eq? (fst-fp s) 'mixed))
  (define base (fst-base s))
  (define (problem why) (frame-problem st why))
  (cond
    ;; ---- 指示 ----
    [(save-directive? st)
     (cond [base                                                     ; 中途的: 不动 sp, 按 x29 或 sp 寻址
            (if (or fp (static? sp))
                (values s st #f 0)
                (values s st (problem "中途的 .save 处没有帧指针, sp 也不在静态深度") 0))]
           [(not (static? sp)) (values s st (problem "sp 不在静态深度时的 .save") 0)]
           [else (values (fst (cons #t (cdr sp)) (fst-fp s) (cdr sp)) st #f 0)])]
    [(and (ast-directive? st) (eq? (ast-directive-kind st) 'load!))
     (define fp* (if (restores-fp? st) #f (fst-fp s)))
     (cond [(epilogue-load? st)                                      ; 结尾的: 释放, sp 回到 .save 之前
            ;; 展开按 sp 寻址保存区; 有 .alloca 的函数先由 x29 复原 sp
            (define ok? (or (and alloca? fp) (and base (equal? sp (cons #t base)))))
            (values (fst (cons #f (or base 0)) fp* #f) st
                    (and (not ok?)
                         (problem "结尾的 .restore 处 sp 不在 .save 之后的深度 (各路径对 sp 的调整没有配平, 或没有对应的 .save)"))
                    0)]
           [(or fp (static? sp)) (values (fst sp fp* base) st #f 0)]
           [else (values (fst sp fp* base) st (problem "中途的 .restore 处没有帧指针, sp 也不在静态深度") 0)])]
    [(frame-directive? st)
     (if (static? sp)
         (values (fst sp sp base) st #f 0)
         (values s st (problem "sp 不在静态深度时建帧") 0))]
    [(and (ast-directive? st) (eq? (ast-directive-kind st) 'alloca))
     (if fp
         (values (fst (if (eq? sp 'lost) 'lost (dyn 0)) (fst-fp s) base) st #f 0)
         (values s st (problem ".alloca 之前没有建帧") 0))]
    [(not (ast-ins? st)) (values s st #f 0)]
    [else
     (define m (ast-ins-mnemonic st))
     (define ops (ast-ins-operands st))
     ;; 帧寄存器: sp、wsp 总是; x29、w29 在它是或可能是帧指针时
     (define (frame-reg? r)
       (and (ast-reg? r) (or (sp-any? r) (local-ref? r) (and (or fp mixed?) (r29? r)))))
     (define mentions (for*/list ([op (in-list ops)] [r (in-list (operand-regs op))] #:when (frame-reg? r)) r))
     (define mem (for/first ([op (in-list ops)] #:when (ast-mem? op)) op))
     (define data-ops (filter (lambda (op) (not (ast-mem? op))) ops))    ; 访存之外的操作数
     (define mem-mode (and mem (ast-mem-index-mode mem)))
     (define mem-off (and mem (ast-mem-offset mem)))
     (define mem-base (and mem (ast-mem-base mem)))
     (define writeback? (and (memq mem-mode '(pre post)) #t))
     (define count 0)
     ;; plain-fp?: 不在访存里的 x29 要不要注记 (取地址、比较、复原 sp 的源: 要; 数据: 不要)
     (define (annotated plain-fp?)
       (define (make r anchor depth)
         (define l (ast-reg-loc r))
         (set! count (add1 count))
         (struct-copy ast-reg r
                      [loc (if (srcloc? l)
                               (frame-note (srcloc-source l) (srcloc-line l) (srcloc-column l)
                                           (srcloc-position l) (srcloc-span l) anchor depth)
                               (frame-note #f #f #f #f #f anchor depth))]))
       (define (note r)
         (cond [(sp64? r) (cond [(static? sp) (make r 'sp sp)]
                                [(dyn? sp) (make r 'dyn (dyn-r sp))]
                                [else r])]
               ;; 局部槽引用: 槽偏移之外记下这里的帧指针在保存区底之下多少字节, 降低时与
               ;; 它用的建帧点核对 (frame-lower.rkt)
               [(local-ref? r)
                (set! count (add1 count))
                (make-local-ref (cons (local-ref-offset r) (- (cdr fp) base)) (ast-reg-loc r))]
               ;; 溢出重写生成的溢出槽访问 (x29 带 'spill、'spill-fixed、'spill-vl 注记; rewriter.rkt):
               ;; 注记留着, 对已经溢出重写过的函数再分析一次时不能盖掉
               [(let ([l (ast-reg-loc r)])
                  (and (frame-note? l) (memq (frame-note-anchor l) '(spill spill-fixed spill-vl))))
                r]
               [(and fp (x29? r)) (make r 'fp fp)]
               [else r]))
       (ast-ins m (ast-ins-suffix st)
                (for/list ([op (in-list ops)])
                  (cond [(sp64? op) (note op)]
                        [(and plain-fp? (x29? op)) (note op)]
                        [(and (ast-mem? op) (ast-reg? (ast-mem-base op)))
                         (struct-copy ast-mem op [base (note (ast-mem-base op))])]
                        [else op]))
                (ast-ins-loc st)))
     (define (ok s* #:fp [plain-fp? #f]) (let ([st* (annotated plain-fp?)]) (values s* st* #f count)))
     (define (bad s* why) (values s* st (problem why) 0))
     (define (with-sp sp* [fp* (fst-fp s)]) (fst sp* fp* base))
     (define lost? (eq? sp 'lost))
     (define dest (and (pair? ops) (car ops)))
     ;; 调整 sp 之后 (strict-why: strict 下静态调整的问题文本)
     (define (moved sp* strict-why)
       (cond [(eq? sp* 'above) (bad (with-sp 'lost) above-why)]
             ;; 动态区里往上超过区底: 已建帧时认 (.save/.restore 之间的静态平衡检查要求写这条,
             ;; sp 由其后的 mov sp, x29 或结尾 .restore 的复原覆盖), 此后到复原之前不能读 sp
             [(eq? sp* 'lost) (if fp (ok (with-sp 'lost)) (bad (with-sp 'lost) "动态区里往上超过区底"))]
             [(and (eq? mode 'strict) (static? sp)) (bad (with-sp sp*) strict-why)]
             [else (ok (with-sp sp*))]))
     ;; 由 x29 算出 sp 之后
     (define (restored sp*)
       (cond [(not sp*) (bad (with-sp 'lost) "按 x29 写 sp 的写法认不出, 或 x29 不是本帧的帧指针")]
             [(eq? sp* 'above) (bad (with-sp 'lost) above-why)]
             [(eq? mode 'strict) (bad (with-sp sp*) restore-why)]
             [else (ok (with-sp sp*) #:fp #t)]))
     (cond
       ;; ---- 返回: sp 回到入口 ----
       [(eq? m 'ret)
        (cond [(pair? mentions) (bad s "认不出的 sp 或 x29 用法")]
              [(equal? sp (cons #f 0)) (values s st #f 0)]
              [else (bad s "ret 处 sp 不在入口的深度 (各路径对 sp 的调整没有配平)")])]
       [(null? mentions) (values s st #f 0)]
       ;; ---- 32 位的 wsp、w29: 一律不认 ----
       [(for/or ([r (in-list mentions)]) (not (eq? (ast-reg-kind r) 'x)))
        (bad (fst (if (sp-any? dest) 'lost sp) (if (r29? dest) #f (fst-fp s)) base)
             "wsp 或帧有效期间的 w29")]
       ;; ---- x29 的状态各前驱不一致 ----
       [(and mixed? (not (frame-pointer-mov? st)) (for/or ([r (in-list mentions)]) (r29? r)))
        (bad s "x29 在各前驱上的状态不一致 (有的建了帧有的没有, 或建帧的深度不同)")]
       ;; ---- 局部槽引用: 要已建帧, 且帧指针在首个 .save 的区域之下 (局部区随 .save 分配) ----
       [(and (ormap local-ref? mentions)
             (not (and fp (car fp) base (exact-integer? (cdr fp)) (exact-integer? base))))
        (bad s "local 引用处没有建帧, 或帧不是在 .save 之后建的 (写 .save 之后紧跟 .frame)")]
       ;; 只许作访存的基址 (不带写回), 或 add xN, local.名字, #k 的源
       [(and (ormap local-ref? mentions)
             (not (match ops
                    [(list (? ast-reg? data) ... (? ast-mem? mm))
                     (and (local-ref? (ast-mem-base mm)) (not writeback?) (not (ormap frame-reg? data)))]
                    [(list (? ast-reg? d) (? local-ref?) (? ast-imm?))
                     (and (eq? m 'add) (not (frame-reg? d)))]
                    [_ #f])))
        (bad s "local 引用只能作访存的基址 (不带写回), 或 add xN, local.名字, #k 的源")]
       ;; ---- sp、x29 作变址寄存器 ----
       [(and mem (ast-reg? mem-off) (frame-reg? mem-off)) (bad s "sp 或 x29 作变址寄存器")]
       ;; ---- 建帧: mov x29, sp ----
       [(frame-pointer-mov? st)
        (if (static? sp) (ok (fst sp sp base)) (bad s "sp 不在静态深度时建帧"))]
       ;; ---- 写 sp (目的操作数是 sp) ----
       [(and (sp64? dest) (not mem) (not (memq m compare-mnemonics)))
        (match (cons m ops)
          [(list 'mov _ (? x29?)) (restored fp)]
          [(list (and op (or 'add 'sub)) _ (? x29?) rest ...)
           (define n (imm-amount rest))
           (restored (and fp n (sp-move fp (if (eq? op 'sub) (- n) n))))]
          [(list (and op (or 'addvl 'addpl)) _ (? x29?) rest ...)
           (define q (pl-amount op rest))
           (restored (and fp q (sp-move fp 0 q)))]
          [(list (and op (or 'add 'sub)) _ (? sp64?) rest ...)
           (define n (imm-amount rest))
           (cond [lost? (bad s "sp 的深度不知道时调整 sp")]
                 [n (moved (sp-move sp (if (eq? op 'sub) (- n) n)) "直接调整 sp (strict: 用 .frame/.local)")]
                 ;; 动态分配: sub sp, sp, xN [, lsl #k]; xN 不是帧寄存器
                 [(and (eq? op 'sub)
                       (match rest
                         [(list (? ast-reg? r)) (not (frame-reg? r))]
                         [(list (? ast-reg? r) (ast-shift 'lsl _ _)) (not (frame-reg? r))]
                         [(list (? ast-reg? r) (ast-shift 'lsl _ _) (? ast-imm?)) (not (frame-reg? r))]
                         [_ #f]))
                  (if (and fp (eq? mode 'auto))
                      (ok (with-sp (dyn 0)))
                      (bad (with-sp (if fp (dyn 0) 'lost)) "动态分配要用 .alloca, 且先建帧"))]
                 [else (bad (with-sp 'lost) "认不出的写 sp")])]
          ;; 随向量长度变的调整: addvl/addpl sp, sp, #k
          [(list (and op (or 'addvl 'addpl)) _ (? sp64?) rest ...)
           (define q (pl-amount op rest))
           (cond [lost? (bad s "sp 的深度不知道时调整 sp")]
                 [(not q) (bad (with-sp 'lost) "认不出的写 sp")]
                 [(not (static? sp)) (bad (with-sp 'lost) "动态区里按向量长度调整 sp")]
                 [else (moved (sp-move sp 0 q) "直接调整 sp (strict: 用 .frame/.local)")])]
          [_ (bad (with-sp 'lost) "认不出的写 sp")])]
       ;; ---- 访存 ----
       [mem
        (define sp-base? (sp64? mem-base))
        (define fp-base? (and fp (x29? mem-base)))
        (define imm-off? (and (not (ast-mem-extend mem)) (or (not mem-off) (ast-imm? mem-off))))
        (define plain-imm? (and imm-off? (not (mul-vl-mem? mem))))
        ;; 数据操作数里的帧寄存器: 只许 x29, 且只在普通的存 (当数据)、读回 (此后不是帧指针) 里
        (define data-frame (filter frame-reg? data-ops))
        (define load? (and (memq m plain-load-mnemonics) #t))
        (define store? (and (memq m plain-store-mnemonics) #t))
        (define fp* (if (and load? (pair? data-frame)) #f (fst-fp s)))
        (cond
          [(and (pair? data-frame)
                (not (and (or load? store?) (andmap x29? data-frame) (andmap ast-reg? data-ops))))
           (bad (with-sp sp (if (ormap r29? data-frame) #f (fst-fp s))) "认不出的 sp 或 x29 用法")]
          ;; 压栈弹栈: [sp, #n]! / [sp], #n
          [(and sp-base? writeback?)
           (cond [lost? (bad s "sp 的深度不知道时压栈弹栈")]
                 [(not (and plain-imm? (ast-imm? mem-off)))
                  (bad (with-sp 'lost fp*) "带写回的 sp 访存而偏移不是立即数")]
                 [else
                  (define sp* (sp-move sp (ast-imm-value mem-off)))
                  (cond [(eq? sp* 'above) (bad (with-sp 'lost fp*) above-why)]
                        [(eq? sp* 'lost) (bad (with-sp 'lost fp*) "动态区里往上超过区底")]
                        [(eq? mode 'strict) (bad (with-sp sp* fp*) "带写回的 sp 访存 (strict: 用 .save/.frame)")]
                        [else (ok (with-sp sp* fp*))])])]
          [(and fp-base? writeback?) (bad (with-sp sp #f) "带写回的 x29 访存 (改写 x29)")]
          [sp-base?
           (cond [lost? (bad (with-sp sp fp*) "sp 的深度不知道时读 sp")]
                 [(or plain-imm? (dyn? sp) (and imm-off? (ast-imm? mem-off))) (ok (with-sp sp fp*))]
                 [else (bad (with-sp sp fp*) "按 sp 访存而偏移不是立即数")])]
          [fp-base?
           (cond [(or plain-imm? (and imm-off? (ast-imm? mem-off) (negative? (ast-imm-value mem-off))))
                  (ok (with-sp sp fp*))]
                 [else (bad (with-sp sp fp*) "按 x29 访存而偏移不是立即数")])]
          ;; 基址不是帧寄存器: x29 当数据存进内存, 或从内存读回 x29
          [else (ok (with-sp sp fp*))])]
       ;; ---- 不在访存里的 sp、x29 ----
       [else
        (match (cons m ops)
          [(cons (? (lambda (x) (memq x compare-mnemonics))) _)
           (if (and lost? (ormap sp-any? mentions)) (bad s "sp 的深度不知道时读 sp") (ok s #:fp #t))]
          [_ #:when (frame-reg? dest)                     ; 目的是 x29 (目的是 sp 的在上面)
             (bad (with-sp sp #f) "帧有效期间改写 x29")]
          ;; 没建帧时由 sp 算 x29: 建帧只认 mov x29, sp 与 .frame
          [_ #:when (r29? dest)
             (bad s "由 sp 算 x29 的建帧写法认不出 (只认 mov x29, sp 与 .frame)")]
          [_ #:when (and lost? (ormap sp-any? mentions)) (bad s "sp 的深度不知道时读 sp")]
          [(list 'mov (? ast-reg?) (? frame-reg?)) (ok s #:fp #t)]
          [(list (? (lambda (x) (memq x add-sub-mnemonics))) (? ast-reg?) (? frame-reg? src) rest ...)
           (cond [(imm-amount rest) (ok s #:fp #t)]
                 ;; 动态区里 add xN, sp, xM
                 [(and (dyn? sp) (sp64? src)
                       (match rest [(list (? ast-reg? r)) (not (frame-reg? r))] [_ #f]))
                  (ok s)]
                 [else (bad s "由 sp 或 x29 取地址而偏移不是立即数")])]
          [(list (or 'addvl 'addpl) (? ast-reg?) (? frame-reg?) (? ast-imm?)) (ok s #:fp #t)]
          [_ (bad s "认不出的 sp 或 x29 用法")])])]))

(define (frame-annotate fn #:mode [mode 'auto])
  (define entry (fn-entry-block fn))
  (define blocks (asm-function-blocks fn))
  (cond
    [(not entry) (values fn '() 0)]
    [else
     (define ek (bb-id-val (basic-block-id entry)))
     (define epilogue (epilogue-load-locs fn))
     (define alloca?
       (for*/or ([(k b) (in-intmap blocks)] [st (in-pvector (basic-block-instructions b))])
         (and (ast-directive? st) (eq? (ast-directive-kind st) 'alloca))))
     (define (run-block k state visit)
       (for/fold ([s state]) ([st (in-pvector (basic-block-instructions (intmap-ref blocks k)))] [i (in-naturals)])
         (define-values (s* st* problem count)
           (step st s mode (lambda (_) (hash-ref epilogue (cons k i) #f)) alloca?))
         (visit i st* problem count s*)
         s*))
     (define in (make-hash))
     (hash-set! in ek (fst (cons #f 0) #f #f))
     (let loop ([work (list ek)])
       (unless (null? work)
         (define k (car work))
         (define out (run-block k (hash-ref in k) (lambda (i st* problem count s*) (void))))
         (loop
          (for/fold ([acc (cdr work)]) ([succ (in-list (fn-successors fn (bb-id k)))])
            (define sk (bb-id-val succ))
            (define old (hash-ref in sk #f))
            (define new (state-join old out))
            (cond [(and old (equal? old new)) acc]
                  [else (hash-set! in sk new) (if (member sk acc) acc (append acc (list sk)))])))))
     (define problems '())
     (define total 0)
     (define fp-depths '())       ; 出现过的建帧深度
     (define new-blocks
       (for/fold ([m blocks]) ([k (in-list (sort (hash-keys in) <))])
         (define state (hash-ref in k))
         (define b (intmap-ref blocks k))
         (define out (make-vector (pvector-length (basic-block-instructions b)) #f))
         (run-block k state
                    (lambda (i st* problem count s*)
                      (when (pair? (fst-fp s*)) (set! fp-depths (if (member (fst-fp s*) fp-depths) fp-depths (cons (fst-fp s*) fp-depths))))
                      (vector-set! out i st*)
                      (set! total (+ total count))
                      (when problem (set! problems (cons problem problems)))))
         (intmap-set m k (struct-copy basic-block b
                                      [instructions (for/pvector ([x (in-vector out)]) x)]))))
     ;; 入口到不了的块: 没有状态可言, 里面提到 sp、x29 的语句与帧指示都是问题
     (for* ([(k b) (in-intmap blocks)] #:unless (hash-has-key? in k)
            [st (in-pvector (basic-block-instructions b))] #:when (frame-statement? st))
       (set! problems (cons (frame-problem st "入口到不了的块里用到 sp、x29 或帧指示") problems)))
     ;; 全函数只有一个建帧深度时记进函数信息 ('frame-fp-depth): 入口预留的溢出区按它换算
     ;; x29 到入口 sp 的距离 (rewriter.rkt entry-layout-ok?、frame-lower.rkt)
     (define fn* (struct-copy asm-function fn [blocks new-blocks]))
     (values (if (and (pair? fp-depths) (null? (cdr fp-depths)))
                 (fn-set-info fn* 'frame-fp-depth (car fp-depths))
                 fn*)
             (reverse problems) total)]))

;; 逐语句的状态 (与 frame-annotate 同一个数据流; 认不出的语句在这里不报, frame-annotate 已报过):
;; 对入口到得了的每条语句调用 (visit 块号 下标 语句 执行前的状态 执行后的状态)
(define (frame-flow fn visit)
  (define entry (fn-entry-block fn))
  (define blocks (asm-function-blocks fn))
  (when entry
    (define ek (bb-id-val (basic-block-id entry)))
    (define epilogue (epilogue-load-locs fn))
    (define alloca?
      (for*/or ([(k b) (in-intmap blocks)] [st (in-pvector (basic-block-instructions b))])
        (and (ast-directive? st) (eq? (ast-directive-kind st) 'alloca))))
    (define (run-block k state visit)
      (for/fold ([s state]) ([st (in-pvector (basic-block-instructions (intmap-ref blocks k)))] [i (in-naturals)])
        (define-values (s* st* problem count)
          (step st s 'auto (lambda (_) (hash-ref epilogue (cons k i) #f)) alloca?))
        (visit k i st s s*)
        s*))
    (define in (make-hash))
    (hash-set! in ek (fst at-entry #f #f))
    (let loop ([work (list ek)])
      (unless (null? work)
        (define k (car work))
        (define out (run-block k (hash-ref in k) void))
        (loop
         (for/fold ([acc (cdr work)]) ([succ (in-list (fn-successors fn (bb-id k)))])
           (define sk (bb-id-val succ))
           (define old (hash-ref in sk #f))
           (define new (state-join old out))
           (cond [(and old (equal? old new)) acc]
                 [else (hash-set! in sk new) (if (member sk acc) acc (append acc (list sk)))])))))
    (for ([(k state) (in-hash in)])
      (run-block k state visit))))

(define at-entry (cons #f 0))

;; sp 离开、回到入口深度的语句 (溢出区随之预留、还回; rewriter.rkt):
;;   (frame-transitions fn) -> hash (cons 块号 下标) -> 'enter | 'leave
;;   'enter  执行前 sp 在入口深度, 执行后不在 (压栈、首个 .save、sub sp)
;;   'leave  执行前不在, 执行后回到入口深度 (弹栈、结尾的 .restore、add sp)
(define (frame-transitions fn)
  (define h (make-hash))
  (frame-flow fn
              (lambda (k i st s s*)
                (define before? (equal? (fst-sp s) at-entry))
                (define after? (equal? (fst-sp s*) at-entry))
                (cond [(and before? (not after?)) (hash-set! h (cons k i) 'enter)]
                      [(and (not before?) after?) (hash-set! h (cons k i) 'leave)])))
  h)

;; 能放溢出访问的语句: 执行前 x29 是本帧的帧指针, 且 sp 不在入口深度 (溢出区已预留)
;;   (frame-live-points fn) -> hash (cons 块号 下标) -> #t
(define (frame-live-points fn)
  (define h (make-hash))
  (frame-flow fn
              (lambda (k i st s s*)
                (when (and (pair? (fst-fp s)) (not (equal? (fst-sp s) at-entry)))
                  (hash-set! h (cons k i) #t))))
  h)

;; sp 不在入口深度时离开函数的语句 (由别处的代码替它拆帧): 入口布局的溢出区在这条路上还不回。
;; 离开 = 在函数里没有后继的块的最后一条 (ret 由 frame-annotate 查过; brk/udf 不返回), 或目标
;; 不是本函数标号的分支。
;;   (frame-unbalanced-exit fn) -> 语句 | #f
(define (frame-unbalanced-exit fn)
  (define labels (asm-function-label->id fn))
  (define data-label-mnemonics '(bl adr adrp add adds ldr ldrsw mov movz movk movn))
  (define found #f)
  (frame-flow fn
              (lambda (k i st s s*)
                (when (and (not found) (ast-ins? st) (not (equal? (fst-sp s) at-entry)))
                  (define m (ast-ins-mnemonic st))
                  (define target
                    (for/first ([op (in-list (ast-ins-operands st))] #:when (ast-label? op)) (ast-label-name op)))
                  (define last?
                    (= i (sub1 (pvector-length (basic-block-instructions (intmap-ref (asm-function-blocks fn) k))))))
                  (when (or (and target (not (hash-ref labels target #f)) (not (memq m data-label-mnemonics)))
                            (and last? (null? (fn-successors fn (bb-id k)))
                                 (not (memq m '(ret brk udf)))))
                    (set! found st)))))
  found)
