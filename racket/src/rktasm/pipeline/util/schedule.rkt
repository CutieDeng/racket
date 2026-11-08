#lang racket

;; 由 pipeline/component/schedule.rkt 拆出的纯定义 (docs/design-structure.md P2b);
;; 组件 require 本文件并再导出

(require "../../parser/util/ast.rkt"
         "../../semantic/util/control-flow.rkt"
         "../../semantic/util/use-def.rkt"
         "regalloc/types.rkt"
         "sched-model.rkt"
         "../../grammar/util/effects.rkt"
         racket/pvector
         racket/intmap)

(provide *enable-scheduler*
         NZCV
         ZA-STATE
         za-operand?
         STREAMING-MODE-MNEMONICS
         FLAG-SETTERS
         FLAG-READERS
         BRANCH-MNEMONICS
         (struct-out sched-node)
         LOAD-MNEMONICS
         STORE-MNEMONICS
         stmt-latency
         stmt-port
         port-capacity
         call-directive?
         call-use-def
         build-region-dag
         critical-path-heights
         env-plimit
         countable?
         argmin-node)


(define *enable-scheduler* (make-parameter #t))

;; NZCV 伪寄存器 (条件标志)，作依赖建模用的唯一标记
(define NZCV (reg-id 'nzcv 0 'nzcv #f))

;; SME 的 ZA 阵列与 ZT0 表: 操作数写到它们 (za、za0h.s[w12, 0]、{ zt0 } ...) 的指令按
;; 读且写排序 (不区分瓦片与切片, 保守)
(define ZA-STATE (reg-id 'za 0 'za #f))

(define (za-operand? op)
  (define rx #px"(?i:(?<![a-z0-9_])(za[0-9]*[hv]?|zt0)(?![a-z0-9_]))")
  (match op
    [(ast-name n _) (regexp-match? rx (format "~a" n))]
    [(ast-form pieces _) (for/or ([p (in-list pieces)]) (and (string? p) (regexp-match? rx p)))]
    [_ #f]))

;; 进出流模式 / 开关 ZA (改变向量长度与 ZA 内容) 的助记符: 硬屏障
(define STREAMING-MODE-MNEMONICS '(smstart smstop))

;; 置标志 (def NZCV) 的助记符 (没有编码匹配时用)
(define FLAG-SETTERS
  '(adds adcs subs sbcs ands bics cmp cmn tst negs ngcs cmp.w))
;; 读标志 (use NZCV) 的助记符 (adcs/sbcs 既读又写)
(define FLAG-READERS
  '(adc sbc adcs sbcs csel cset csetm cinc cinv cneg csinc csinv csneg ccmp ccmn))

;; 分支/返回 (硬屏障)
(define BRANCH-MNEMONICS '(b br blr ret cbz cbnz tbz tbnz))

;; ============================================================
;; 节点：一条指令 / 一个 .call 的调度单元
;; ============================================================
(struct sched-node
  (index      ; 原始序号 (稳定性/平手)
   stmt       ; ast-ins | ast-directive('call)
   uses       ; (listof reg-id)  含 NZCV
   defs       ; (listof reg-id)  含 NZCV
   latency    ; 延迟 (cyc)
   mem        ; 'none | 'load | 'store | 'both  (内存副作用类别)
   order)     ; 'none | 'acquire | 'acquire-pc | 'release | 'acq-rel | 'exclusive (访存定序)
  #:transparent)

(define LOAD-MNEMONICS
  '(ldr ldp ldur ldrb ldrh ldrsw ldrsb ldrsh ldar ldxr ldaxr ldnp ld1 ld2 ld3 ld4))
(define STORE-MNEMONICS
  '(str stp stur strb strh stlr stxr stlxr stnp st1 st2 st3 st4))

(define (mem-reads? c) (memq c '(load both)))
(define (mem-writes? c) (memq c '(store both)))

;; 访存的地址区间 (别名消歧用): 基址寄存器 base 上的 [offset, offset+size), 以 unit 计:
;;   'byte       普通访存, 偏移与大小按字节
;;   (vl . k)    SVE 按向量长度缩放 ([Xn, #imm, mul vl]), 一个单位 = VL·k 字节,
;;               k = 内存元素 / 寄存器元素 (ld1b {z0.h} 为 1/2, ldr z 与 ld1d {z0.d} 为 1)
;;   'pl         ldr/str p (一个单位 = VL/8 字节)
;; 只认 [Xn]、[Xn, #imm]、[Xn, #imm, mul vl] (无回写、无变址寄存器), 且大小可知;
;; 否则 #f (未知)。
(struct mem-range (base offset size unit) #:transparent)

(define (stmt-mem-addr stmt)
  (define mem (and (ast-ins? stmt) (findf ast-mem? (ast-ins-operands stmt))))
  (and mem
       (let* ([base (ast-mem-base mem)]
              [off (ast-mem-offset mem)]
              [shift (ast-mem-shift mem)]
              [mul-vl? (and shift (eq? (ast-shift-kind shift) '|mul vl|))]
              [offset (cond [(not off) 0] [(ast-imm? off) (ast-imm-value off)] [else #f])]
              [size (access-size stmt mem)])
         (and (ast-reg? base) (eq? (ast-reg-kind base) 'x)
              (eq? (ast-mem-index-mode mem) 'offset)
              (exact-integer? offset)
              (or (not shift) mul-vl?)
              size
              ;; mul vl 的偏移只与按向量长度缩放的大小同单位; 偏移 0 任何单位都一样
              (if (eq? (cdr size) 'byte) (not mul-vl?) (or mul-vl? (zero? offset)))
              (mem-range (ast-reg-id base) offset (car size) (cdr size))))))

;; 访存大小 (cons 大小 单位), 不知道为 #f。数据寄存器 = 内存操作数以外的寄存器 (含列表
;; 里的); 独占存储的状态寄存器、原子的源寄存器也算进去, 只会多算 (多算只多别名边)。
(define (access-size ins mem)
  (define m (symbol->string (ast-ins-mnemonic ins)))
  (define ops (remq mem (ast-ins-operands ins)))
  (define regs (append* (for/list ([op (in-list ops)])
                          (cond [(ast-reg? op) (list op)]
                                [(ast-reglist? op) (ast-reglist-regs op)]
                                [else '()]))))
  (define zs (filter (lambda (r) (eq? (ast-reg-kind r) 'z)) regs))
  (define ps (filter (lambda (r) (memq (ast-reg-kind r) '(p pn))) regs))
  (cond
    [(ormap (lambda (op) (or (ast-form? op) (ast-name? op) (ast-label? op))) ops) #f] ; ZA、ZT0 ...
    [(regexp-match? #rx"^(ld|st)64b" m) (cons 64 'byte)]          ; Xt..Xt+7
    ;; MTE 标签访存 (标签存储另有其地址空间与粒度)、带指针认证的基址: 不判
    [(regexp-match? #rx"^(ldg|ldgm|stz?2?g|stgp|stz?gm|ldra[ab])$" m) #f]
    [(pair? zs)                                  ; 谓词是控制谓词, 不是数据
     (define k (vl-ratio m (car zs)))
     (and k (cons (length zs) (cons 'vl k)))]
    [(pair? ps) (cons (length ps) 'pl)]
    [(null? regs) #f]
    [else
     (define bytes (map reg-bytes regs))
     (and (andmap values bytes) (cons (apply + bytes) 'byte))]))

;; 元素的字节数: 'b 'h 's 'd 'q (或排列 '16b '4s ... 的元素部分)
(define (element-bytes e)
  (match (and e (regexp-match #px"^([0-9]*)([bhsdq])$" (string-downcase (format "~a" e))))
    [(list _ n c) (* (if (string=? n "") 1 (string->number n))
                     (case c [("b") 1] [("h") 2] [("s") 4] [("d") 8] [("q") 16]))]
    [_ #f]))

;; 一个 GPR / FP / AdvSIMD 寄存器传送的字节数: 带下标的是一个元素, 否则整个排列,
;; 没有排列的 V 按 16 (多算)
(define (reg-bytes r)
  (case (ast-reg-kind r)
    [(x d) 8] [(w s) 4] [(h) 2] [(b) 1] [(q) 16]
    [(v) (define e (ast-reg-element r))
         (cond [(ast-reg-index r)
                (and e (element-bytes (regexp-replace #px"^[0-9]+" (format "~a" e) "")))]
               [e (or (element-bytes e) 16)]
               [else 16])]
    [else #f]))

;; SVE 连续访存一个单位的倍数 k (VL·k 字节): ldr/str z 为 1; 其余按助记符的内存元素
;; (ld1b/st1h/ldnt1w/ldff1sb ... 的 b/h/w/d/q) 除以寄存器元素
(define (vl-ratio m z)
  (define msize
    (match (regexp-match #px"^(?:ld|st)(?:nt|ff|nf)?[1-4]r?s?([bhwdq])$" m)
      [(list _ c) (case c [("b") 1] [("h") 2] [("w") 4] [("d") 8] [("q") 16])]
      [_ #f]))
  (define esize (element-bytes (ast-reg-element z)))
  (cond [(member m '("ldr" "str")) 1]
        [(and msize esize) (/ msize esize)]
        [else #f]))

;; 两次访存可能别名? 任一方未知、基址不同、单位不同 → 保守别名; 否则看区间是否相交。
(define (mem-may-alias? a1 a2)
  (or (getenv "ASMP_SCHED_NOMEMDIS")           ; 关消歧 → 全部保守别名 (调试)
      (not a1) (not a2)
      (not (equal? (mem-range-base a1) (mem-range-base a2)))
      (not (equal? (mem-range-unit a1) (mem-range-unit a2)))
      (and (< (mem-range-offset a1) (+ (mem-range-offset a2) (mem-range-size a2)))
           (< (mem-range-offset a2) (+ (mem-range-offset a1) (mem-range-size a1))))))

;; ------------------------------------------------------------
;; 助记符 → 延迟 / 执行端口。表由微架构模型提供（pipeline/sched-model.rkt，
;; 数据文件 data/<name>.rktd，--sched-model / ASMP_SCHED_MODEL 选择；
;; 默认 apple-m，与历史硬编码表逐值一致）。
(define (stmt-latency stmt)
  (define m (current-sched-model))
  (cond
    [(call-directive? stmt) (sched-model-call-latency m)]
    [(ast-ins? stmt) (model-latency m (ast-ins-mnemonic stmt))]
    [else 1]))

;; 宽乱序核对每类端口每周期有独立的发射上限；不同类可并行，同类竞争。
;; Apple M 上 AES 与 PMULL 共享 crypto 管线 (实测二者几乎不重叠)，模型将其
;; 归入同一 'crypto 端口，调度器据此不会徒劳地试图让它们并行。
(define (stmt-port stmt)
  (define m (current-sched-model))
  (cond
    [(call-directive? stmt) 'int]
    [(ast-ins? stmt) (model-port m (ast-ins-mnemonic stmt))]
    [else 'int]))

;; 可用 ASMP_SCHED_PORTS=0 关闭端口模型 (退回纯 issue-width)。
(define (port-capacity port)
  (model-port-capacity (current-sched-model) port))

(define (call-directive? s)
  (and (ast-directive? s) (eq? (ast-directive-kind s) 'call)))

;; .call: 输入绑定 actual = use；输出绑定 actual = def。
;; NZCV 不在这里: .call 在 build-region-dag 里按 clobber 处理 (不是普通的 def,
;; 否则所有域乘都串进进位链的总序 → 完全无法重排)。
(define (call-use-def stmt callee-params)
  (define target (ast-directive-name stmt))
  (define bindings (call-directive-bindings* (ast-directive-args stmt)))
  (define params (hash-ref callee-params target #f))
  (define mode-of                ; formal-key -> mode
    (if params
        (for/hash ([p (in-list params)])
          (values (formal-key* (second p)) (first p)))
        (hash)))
  (define uses '())
  (define defs '())
  (for ([b (in-list bindings)])
    (define formal (first b))
    (define actual (second b))
    (define rid (areg->reg-id actual))
    (when rid
      (define mode (hash-ref mode-of (formal-key* formal) 'inout)) ; 未知 → 保守 inout
      (when (memq mode '(in inout)) (set! uses (cons rid uses)))
      (when (memq mode '(out inout)) (set! defs (cons rid defs)))))
  (cons uses defs))

;; ast-reg -> 虚拟 reg-id (与 areg 一致处理)
(define (areg->reg-id r)
  (and (ast-reg? r)
       (let* ([kind (ast-reg-kind r)] [id (ast-reg-id r)]
              [class (case kind [(x w) 'gpr] [(z v d s h b q) 'fpr] [(p pn) 'predicate] [else 'gpr])])
         (cond
           [(and (symbol? id) (not (memq id '(sp zr xzr wzr))))
            (reg-id class (canonical-width class) id #t)]
           [(number? id) (reg-id class (canonical-width class) id #f)]
           [else #f]))))

;; 绑定/formal 辅助 (与 inline.rkt 同义，独立实现避免耦合)
(define (call-directive-bindings* args)
  (cond [(hash? args) (hash-ref args 'bindings '())]
        [(list? args) args]
        [else '()]))
(define (formal-key* f)
  (and (ast-reg? f) (ast-reg-id f)))

;; ============================================================
;; DAG 构建 (一个区段 = 无屏障的指令向量)
;; ============================================================
;; 返回 (values succs preds) : vector[idx -> (listof idx)]
(define (build-region-dag nodes)
  (define n (vector-length nodes))
  (define succs (make-vector n '()))
  (define preds (make-vector n '()))
  (define (add-edge! i j)          ; i 在 j 前
    (unless (= i j)
      (vector-set! succs i (cons j (vector-ref succs i)))
      (vector-set! preds j (cons i (vector-ref preds j)))))
  ;; 记录每个 reg 最近的 def 位置、以及自上个 def 以来的 use 位置
  (define last-def (make-hash))    ; reg-id -> idx
  (define uses-since-def (make-hash)) ; reg-id -> (listof idx)
  (define edge-seen (make-hash))   ; (cons i j) -> #t 去重
  (define (add-edge/dedup! i j)
    (define k (cons i j))
    (unless (or (= i j) (hash-ref edge-seen k #f))
      (hash-set! edge-seen k #t)
      (add-edge! i j)))
  ;; 内存定序（带别名消歧）：
  ;;   load-like 依赖最近的"可能别名"store-like；
  ;;   store-like 依赖此前所有"可能别名"的内存 op。
  ;; 同基址不同偏移 (如不同栈帧槽) 互不别名 → 可自由重排；异基址/未知 → 保守别名。
  (define mem-history '())        ; (list idx addr is-store?) 逆序 (最近在前)
  ;; 访存定序 (其它核可见的顺序, 与别名无关; ARM ARM B2.3)：
  ;;   acquire (含 -pc、acq-rel)：其后的访存不得提前到它之前；
  ;;   release (含 acq-rel)：其前的访存不得推后到它之后；
  ;;   RCsc：在前的 release 不得推后到 acquire 之后 (acquire-pc 即 LDAPR 一族无此约束)；
  ;;   独占访存 (LDXR/STXR 一族)：访存不得移进或移出 LL/SC 窗口 → 双向。
  ;; 只约束访存节点；非访存指令可跨越 (地址/数据依赖已由寄存器边保持)。
  (define mem-seen '())           ; 此前全部访存节点
  (define acquires-seen '())      ; 此前的 acquire / acquire-pc / acq-rel / exclusive
  (define releases-seen '())      ; 此前的 release / acq-rel
  ;; NZCV 单独处理。.call 是 clobber: 被调方可能写标志 (值无定义), 也可能不写。
  (define nzcv-writer #f)         ; 上个真写者 idx
  (define nzcv-clobbers '())      ; 上个真写者以来的 clobber
  (define nzcv-readers '())       ; 上个真写者以来的只读者 (含 clobber 之后的)
  (define nzcv-earlier '())       ; 更早的读者都排在其中某个之前 (或就是它)
  (for ([j (in-range n)])
    (define nd (vector-ref nodes j))
    ;; 一般寄存器 RAW/WAR/WAW (排除 NZCV，NZCV 单独处理)
    (for ([u (in-list (sched-node-uses nd))] #:unless (equal? u NZCV))
      (define d (hash-ref last-def u #f))
      (when d (add-edge/dedup! d j))
      (hash-update! uses-since-def u (lambda (l) (cons j l)) '()))
    (for ([w (in-list (sched-node-defs nd))] #:unless (equal? w NZCV))
      (for ([u (in-list (hash-ref uses-since-def w '()))])
        (add-edge/dedup! u j))
      (define d (hash-ref last-def w #f))
      (when d (add-edge/dedup! d j))
      (hash-set! last-def w j)
      (hash-set! uses-since-def w '()))
    ;; NZCV:
    ;;   读者: RAW 依赖上个真写者与其后的每个 clobber (读到的是其中之一);
    ;;   真写者: WAR (只读者)、WAW (上个真写者)、clobber→写者 (clobber 推后到写者
    ;;     之后会覆盖写者给读者的标志: `.call; cmp; cset` 不得成 `cmp; .call; cset`);
    ;;   clobber: 排在此前全部读者之后 (不插进写者与其读者之间, 读者含 adcs 这种
    ;;     又读又写的), 与此前的真写者、别的 clobber 无边 → 域乘可重叠。
    ;; 真写者之间有 WAW 链, 其前的 clobber 都排在它之前, 故区段末尾的标志仍是原序
    ;; 最后一个真写者 (或其后 clobber) 的, 后随屏障读不读标志都不必另管。
    (define nzcv-read? (and (member NZCV (sched-node-uses nd)) #t))
    (define nzcv-write? (and (member NZCV (sched-node-defs nd)) #t))
    (define nzcv-clobber? (call-directive? (sched-node-stmt nd)))
    (when nzcv-read?                                                         ; RAW
      (when nzcv-writer (add-edge/dedup! nzcv-writer j))
      (for ([c (in-list nzcv-clobbers)]) (add-edge/dedup! c j)))
    (cond
      [nzcv-write?
       (for ([r (in-list nzcv-readers)]) (add-edge/dedup! r j))              ; WAR
       (for ([c (in-list nzcv-clobbers)]) (add-edge/dedup! c j))             ; clobber→写者
       (when nzcv-writer (add-edge/dedup! nzcv-writer j))                     ; WAW
       ;; 此前的读者都排在 j 之前 (j 也读时), 或都排在只读者之前 (只读者非空时)
       (set! nzcv-earlier (cond [nzcv-read? (list j)]
                                [(pair? nzcv-readers) nzcv-readers]
                                [else nzcv-earlier]))
       (set! nzcv-writer j)
       (set! nzcv-clobbers '())
       (set! nzcv-readers '())]
      [nzcv-clobber?
       (for ([r (in-list nzcv-readers)]) (add-edge/dedup! r j))              ; WAR
       (for ([r (in-list nzcv-earlier)]) (add-edge/dedup! r j))
       (set! nzcv-clobbers (cons j nzcv-clobbers))]
      [nzcv-read? (set! nzcv-readers (cons j nzcv-readers))])
    ;; 内存边 (别名消歧)
    (define c (sched-node-mem nd))
    (when (or (mem-reads? c) (mem-writes? c))
      (define addr (stmt-mem-addr (sched-node-stmt nd)))
      ;; load-like 依赖最近的可能别名 store
      (when (mem-reads? c)
        (let find ([h mem-history])
          (cond
            [(null? h) (void)]
            [(and (caddr (car h)) (mem-may-alias? addr (cadr (car h))))
             (add-edge/dedup! (car (car h)) j)]   ; 最近别名 store，止
            [else (find (cdr h))])))
      ;; store-like 依赖此前所有可能别名的内存 op
      (when (mem-writes? c)
        (for ([e (in-list mem-history)])
          (when (mem-may-alias? addr (cadr e))
            (add-edge/dedup! (car e) j))))
      (set! mem-history (cons (list j addr (mem-writes? c)) mem-history))
      ;; 定序边
      (define o (sched-node-order nd))
      (for ([i (in-list acquires-seen)]) (add-edge/dedup! i j))
      (when (memq o '(release acq-rel exclusive))
        (for ([i (in-list mem-seen)]) (add-edge/dedup! i j)))
      (when (eq? o 'acquire)
        (for ([i (in-list releases-seen)]) (add-edge/dedup! i j)))
      (when (memq o '(acquire acquire-pc acq-rel exclusive))
        (set! acquires-seen (cons j acquires-seen)))
      (when (memq o '(release acq-rel))
        (set! releases-seen (cons j releases-seen)))
      (set! mem-seen (cons j mem-seen))))
  (values succs preds))

;; ============================================================
;; 关键路径高度 cp[n] = latency + max(cp[succ])
;; ============================================================
(define (critical-path-heights nodes succs)
  (define n (vector-length nodes))
  (define cp (make-vector n #f))
  (define (height i)
    (or (vector-ref cp i)
        (let ([h (+ (sched-node-latency (vector-ref nodes i))
                    (for/fold ([m 0]) ([s (in-list (vector-ref succs i))])
                      (max m (height s))))])
          (vector-set! cp i h)
          h)))
  (for ([i (in-range n)]) (height i))
  cp)

;; ============================================================
;; 列表调度 (压力感知)
;; ============================================================
;; live-in: 区段入口活跃 vreg 集合 (hash reg-id->#t)；#f 表示不估压力
(define (env-plimit)
  (define e (getenv "ASMP_SCHED_PLIMIT"))
  (if e (string->number e) 24))

(define (countable? rid)
  (and (reg-id-virtual? rid) (eq? (reg-id-class rid) 'gpr)))

;; 取 key-list 字典序最小的节点
(define (argmin-node ready nodes key-fn)
  (for/fold ([best #f] [best-key #f] #:result best)
            ([i (in-list ready)])
    (define k (key-fn i))
    (if (or (not best) (list<? k best-key))
        (values i k)
        (values best best-key))))
(define (list<? a b)
  (cond [(null? a) #f] [(null? b) #f]
        [(< (car a) (car b)) #t] [(> (car a) (car b)) #f]
        [else (list<? (cdr a) (cdr b))]))

;; ------------------------------------------------------------
;; 接口 (docs/design-structure.md §5): pipeline/component/schedule.rkt 的实现由 driver/wiring.rkt 装上
;; ------------------------------------------------------------
(provide (struct-out pipeline-schedule-impl)
         current-pipeline-schedule-impl
         schedule-function
         compute-pure-callees
         compute-criticality-map)
(struct pipeline-schedule-impl (schedule-function compute-pure-callees compute-criticality-map))
(define current-pipeline-schedule-impl (make-parameter #f))
(define (pipeline-schedule-impl-of who)
  (or (current-pipeline-schedule-impl)
      (error who "no implementation installed for pipeline/component/schedule.rkt (require driver/wiring.rkt)")))
(define schedule-function
  (make-keyword-procedure
   (lambda (kws kw-args . rest) (keyword-apply (pipeline-schedule-impl-schedule-function (pipeline-schedule-impl-of 'schedule-function)) kws kw-args rest))))
(define (compute-pure-callees a0) ((pipeline-schedule-impl-compute-pure-callees (pipeline-schedule-impl-of 'compute-pure-callees)) a0))
(define (compute-criticality-map . args) (apply (pipeline-schedule-impl-compute-criticality-map (pipeline-schedule-impl-of 'compute-criticality-map)) args))
