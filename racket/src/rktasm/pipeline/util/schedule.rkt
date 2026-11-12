#lang racket

;; 由 pipeline/component/schedule.rkt 拆出的纯定义 (docs/design-structure.md P2b);
;; 组件 require 本文件并再导出

(require "../../parser/util/ast.rkt"
         "../../semantic/util/control-flow.rkt"
         "../../semantic/util/use-def.rkt"
         "regalloc/types.rkt"
         "sched-model.rkt"
         "../../grammar/util/effects.rkt"
         (only-in "../../grammar/util/use-def.rkt" instruction-effects/cached)
         racket/pvector
         racket/intmap)

(provide *enable-scheduler*
         NZCV
         ZA-STATE
         FFR
         ffr-effect
         ordered-memory-mnemonic?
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
         argmin-node
         barrier-reads-flags?)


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

;; SVE 的首错寄存器 FFR (评审 1 R2-6): SETFFR/WRFFR 写, LDFF1*/LDNF1* 读且写,
;; RDFFR/RDFFRS 读
(define FFR (reg-id 'ffr 0 'ffr #f))

;; 助记符 -> (cons 读? 写?) 或 #f
(define (ffr-effect m)
  (define s (symbol->string m))
  (cond
    [(memq m '(setffr wrffr)) (cons #f #t)]
    [(regexp-match? #rx"^ld(ff|nf)1" s) (cons #t #t)]
    [(memq m '(rdffr rdffrs)) (cons #t #f)]
    [else #f]))

;; 有获取/释放语义或独占监视的访存: 不与前后的访存换序 (评审 1 R2-4)。
;;   获取/释放: LDAR/LDAPR/LDAPUR/LDLAR、STLR/STLUR/STLLR/STLP/STILP/LDIAPP/LDAPP、LDAP (成对)、
;;     LDAP1/STL1
;;   独占 (含非特权 T、成对 P、B/H): LDXR/LDAXR/STXR/STLXR、LDTXR/LDATXR/STTXR/STLTXR
;;   原子的 A/L/AL 形式: LD<op>/ST<op> (含非特权 LDT<op>/STT<op>, 浮点 LDF<op>/LDBF<op>/
;;     STF<op>/STBF<op>, LSFE)、SWP/SWPT、CAS/CAST (casalt)、RCW*
;; 评审 2 U-13: 原先漏 LDAP 成对、LSUI 的非特权独占与原子、LSFE 的浮点原子
(define (ordered-memory-mnemonic? m)
  (regexp-match?
   #px"^(ldar|ldlar|ldapr|ldapur|stlr|stlur|stllr|stlp|stilp|ldiapp|ldapp|ldap|ldap1|stl1)(s?[bhw])?$|^(ld|st)(a|l)?t?x[rp][bh]?$|^(ld|st)t?(b?f)?(add|clr|eor|set|smax|smin|umax|umin|max|min|maxnm|minnm)p?(a|l|al)[bh]?$|^swpt?p?(a|l|al)t?[bh]?$|^casp?(a|l|al)t?[bh]?$|^rcws?(cas|clr|set|swp)p?(a|l|al)$"
   (symbol->string m)))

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
   mem)       ; 'none | 'load | 'store | 'both  (内存副作用类别)
  #:transparent)

(define LOAD-MNEMONICS
  '(ldr ldp ldur ldrb ldrh ldrsw ldrsb ldrsh ldar ldxr ldaxr ldnp ld1 ld2 ld3 ld4))
(define STORE-MNEMONICS
  '(str stp stur strb strh stlr stxr stlxr stnp st1 st2 st3 st4))

(define (mem-reads? c) (memq c '(load both)))
(define (mem-writes? c) (memq c '(store both)))

;; 内存地址 (list base offset size)，用于别名消歧。offset 或 size 为 #f 表示未知（保守）。
;; 仅识别 [base, #imm] 直接寻址（无回写/无变址寄存器/无 MUL VL）；否则返回 #f (未知)。
;; size: 传送的字节数, 由内存操作数之前的寄存器 (或寄存器列表) 求 (评审 1 R2-3:
;; 原先按 ≤16 字节算, stp q0, q1 的 32 字节漏了后一半)
(define (stmt-mem-addr stmt)
  (and (ast-ins? stmt)
       (let loop ([ops (ast-ins-operands stmt)] [before '()])
         (cond
           [(null? ops) #f]
           [(ast-mem? (car ops))
            (define mem (car ops))
            (define base (ast-mem-base mem))
            (define off (ast-mem-offset mem))
            (if (and (ast-reg? base)
                     (eq? (ast-mem-index-mode mem) 'offset)
                     (not (ast-mem-index-mode-writeback? mem))
                     (not (ast-mem-shift mem)))
                (list (ast-reg-id base)
                      (and (ast-imm? off) (exact-integer? (ast-imm-value off)) (ast-imm-value off))
                      (or (fixed-access-size (ast-ins-mnemonic stmt))
                          (transfer-size (reverse before))))
                #f)]                        ; 变址/回写/MUL VL → 未知
           [else (loop (cdr ops) (cons (car ops) before))]))))

;; 访问的字节数与寄存器操作数无关的 (评审 2 U-15: 原先按寄存器算, STZ2G 当 8 字节, 同基址
;; +16 的加载提到它之前): 标签存储按颗粒 (STG/STZG 16、ST2G/STZ2G 32); LD64B/ST64B/ST64BV/
;; ST64BV0 为 64 (Xt..Xt+7)
(define (fixed-access-size m)
  (case m
    [(stg stzg ldg) 16]
    [(st2g stz2g) 32]
    [(ld64b st64b st64bv st64bv0) 64]
    [else #f]))

;; 寄存器操作数传送的字节数; 不认识的 (z、p、未知排列) 为 #f
(define (transfer-size ops)
  (define (reg-size r)
    (define el (and (ast-reg-element r) (string-downcase (format "~a" (ast-reg-element r)))))
    (cond
      [(and (ast-reg-index r) el) (element-bytes (regexp-replace #rx"^[0-9]+" el ""))]
      [el (match (regexp-match #rx"^([0-9]+)([bhsdq])$" el)
            [(list _ n e) (and (element-bytes e) (* (string->number n) (element-bytes e)))]
            [_ #f])]
      [else (register-kind-bytes (ast-reg-kind r))]))
  (define sizes
    (for*/list ([op (in-list ops)]
                [r (in-list (cond [(ast-reg? op) (list op)]
                                  [(ast-reglist? op) (ast-reglist-regs op)]
                                  [else '()]))])
      (reg-size r)))
  (and (pair? sizes) (andmap values sizes) (apply + sizes)))

(define (element-bytes e)
  (case e [("b") 1] [("h") 2] [("s") 4] [("d") 8] [("q") 16] [else #f]))

(define (ast-mem-index-mode-writeback? mem)
  (memq (ast-mem-index-mode mem) '(pre post)))

;; 两个内存地址可能别名？未知/异基址 → 保守别名；同基址时偏移相距 < 16 (原规则) 或
;; [偏移, 偏移+字节数) 相交 → 别名。只比原规则多认别名, 不少认: 少认 (相距 8 的两个
;; 8 字节存储可换序) 会放开调度, 压力控制跟不上 (位域别名 native 测试 73 个溢出)
(define (mem-may-alias? a1 a2)
  (or (getenv "ASMP_SCHED_NOMEMDIS")           ; 关消歧 → 全部保守别名 (调试)
      (not a1) (not a2)
      (not (cadr a1)) (not (cadr a2))        ; 未知偏移
      (not (caddr a1)) (not (caddr a2))      ; 未知字节数
      (not (equal? (car a1) (car a2)))       ; 异基址 → 保守别名
      (< (abs (- (cadr a1) (cadr a2))) 16)
      (and (< (cadr a1) (+ (cadr a2) (caddr a2)))
           (< (cadr a2) (+ (cadr a1) (caddr a1))))))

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

;; .call 之后可能降成 bl (被调方按它的 ABI 破坏寄存器) 或内联: 对调用方的物理寄存器按全写
;; (评审 2 U-11: 原先只有输出绑定, .call 之后的 mov x3, #42 提到 .call 之前, 被调方破坏)。
;; 调度在构造被调方契约之前, 按全写对任何 ABI 都成立; 虚拟寄存器不受影响
(define CALL-CLOBBERED-PHYSICAL
  (for*/list ([kn (in-list '((x . 31) (v . 32) (p . 16)))]
              [i (in-range (cdr kn))])
    (ast-reg->reg-id (ast-reg (car kn) i #f #f #f #f no-srcloc))))

;; .call: 输入绑定 actual = use；输出绑定 actual = def。
;; 不建模 NZCV：托管 .call 到纯域子例程，调用方不跨调用依赖标志 (ABI 标准——
;; 调用会 clobber 标志，故良构代码从不跨调用读旧标志)。若把 .call 也算 NZCV-def，
;; 会把所有域乘串进进位链的总序 → 完全无法重排。正确性由差分 KAT 兜底。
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
  (cons uses (remove-duplicates (append defs CALL-CLOBBERED-PHYSICAL))))

;; ast-reg -> reg-id (虚拟或物理); sp/zr 不算
(define (areg->reg-id r)
  (and (ast-reg? r)
       (not (memq (ast-reg-id r) '(sp zr)))
       (ast-reg->reg-id r)))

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
;; nzcv-live-out?：本区段末尾 NZCV 是否活跃 (后随条件分支读标志)。若是，原序中
;; 最后一个 NZCV 写者/clobber 必须仍是调度中最后一个 NZCV 写 (否则条件分支读到错误标志)。
(define (build-region-dag nodes #:nzcv-live-out? [nzcv-live-out? #f])
  (define n (vector-length nodes))
  (define succs (make-vector n '()))
  (define preds (make-vector n '()))
  (define nzcv-write-idxs '())     ; 所有 NZCV 写者/clobber 的 idx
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
  ;; NZCV 单独处理 (含 clobber 语义)：last-writer=(cons idx clobber?) 或 #f
  (define nzcv-writer #f)
  (define nzcv-readers '())       ; 自上个 writer 以来的读者 idx
  (define nzcv-real-writer #f)    ; 上一个真写者 idx
  (define nzcv-clobbers '())      ; 自上一个真写者以来的 .call clobber idx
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
    ;; NZCV：读=RAW(依赖 last-writer)；真写=WAR+WAW；.call=clobber(dead write)=WAR(不能
    ;; 进位链内插), 两个 clobber 之间没有边 → 域乘可重叠。真写者的 WAW 来自上一个真写者与
    ;; 其间全部 clobber (评审 2 U-10: 原先跳过 clobber 前驱, .call 之后的 adds 提到 .call 之前,
    ;; 读它的 adc 读到 .call 破坏后的标志; 也不连上一个真写者, 标志已死的写者可插到后面的写者
    ;; 与其读者之间)。于是真写者保持源序, 区段内最后一个真写者仍在最后, 出口活跃的标志不依
    ;; 赖紧随的屏障是否读标志
    (define nzcv-read? (and (member NZCV (sched-node-uses nd)) #t))
    (define nzcv-write? (and (member NZCV (sched-node-defs nd)) #t))
    (define nzcv-clobber? (call-directive? (sched-node-stmt nd)))
    (when (and nzcv-read? nzcv-writer) (add-edge/dedup! (car nzcv-writer) j)) ; RAW
    (when (or nzcv-write? nzcv-clobber?)
      (for ([r (in-list nzcv-readers)]) (add-edge/dedup! r j))               ; WAR
      (when nzcv-write?
        (when nzcv-real-writer (add-edge/dedup! nzcv-real-writer j))          ; WAW
        (for ([c (in-list nzcv-clobbers)]) (add-edge/dedup! c j))             ; clobber 之后
        (set! nzcv-real-writer j)
        (set! nzcv-clobbers '()))
      (when (and nzcv-clobber? (not nzcv-write?))
        (set! nzcv-clobbers (cons j nzcv-clobbers)))
      (set! nzcv-writer (cons j nzcv-clobber?))
      (set! nzcv-readers '())
      (set! nzcv-write-idxs (cons j nzcv-write-idxs)))
    (when (and nzcv-read? (not nzcv-write?) (not nzcv-clobber?))
      (set! nzcv-readers (cons j nzcv-readers)))
    ;; 内存边 (别名消歧)
    (define c (sched-node-mem nd))
    (when (or (mem-reads? c) (mem-writes? c))
      (define addr (stmt-mem-addr (sched-node-stmt nd)))
      ;; load-like 依赖此前全部可能别名的 store。别名不传递: S0=[x0,#0] 与 S1=[x0,#16] 之间没有边,
      ;; 只连最近一个 (原先) 时未知地址的装载 [x1] 只依赖 S1, 可以排到 S0 之前 (评审 3 U-4: x1==x0
      ;; 时 ASMP_SCHED=1 得 1, 应 625)
      (when (mem-reads? c)
        (for ([e (in-list mem-history)])
          (when (and (caddr e) (mem-may-alias? addr (cadr e)))
            (add-edge/dedup! (car e) j))))
      ;; store-like 依赖此前所有可能别名的内存 op
      (when (mem-writes? c)
        (for ([e (in-list mem-history)])
          (when (mem-may-alias? addr (cadr e))
            (add-edge/dedup! (car e) j))))
      (set! mem-history (cons (list j addr (mem-writes? c)) mem-history))))
  ;; NZCV live-out：原序最后一个 NZCV 写者 (max idx) 须仍是最后一个 → 其余写者/clobber
  ;; 都排在它之前 (否则会 clobber 掉传给后随条件分支的标志)。
  (when (and nzcv-live-out? (pair? nzcv-write-idxs))
    (define last-w (apply max nzcv-write-idxs))
    (for ([w (in-list nzcv-write-idxs)] #:unless (= w last-w))
      (add-edge/dedup! w last-w)))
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

;; 后随屏障是否读 NZCV (条件分支 b.<cond>、bc.<cond>, 以及按编码读标志的屏障) →
;; 本区段 NZCV 活跃出口
(define (barrier-reads-flags? s)
  (and (ast-ins? s)
       (or (and (memq (ast-ins-mnemonic s) '(b bc)) (ast-ins-suffix s) #t)
           (let ([eff (instruction-effects/cached s)]) (and eff (effects-nzcv-read? eff))))))

;; ------------------------------------------------------------
;; 以下由 pipeline/component/schedule.rkt 移来的纯定义 (评审 2 S-5)
(require (only-in "../../semantic/util/branch-info.rkt" call-instruction? branch-instruction?)
         "../../semantic/util/prefix.rkt")
(provide ins-effects
         ins-memory-class
         stmt-mem-class
         barrier?
         writes-special-reg?
         stmt-use-def
         split-regions
         compute-pure-callees
         compute-criticality-map)

;; 指令的访存、屏障与 NZCV: 按 MRS 匹配到的编码 (grammar/util/effects.rkt);
;; 没有编码匹配 (custom-aliases 等汇编器扩展写法) 时用下面按助记符的表
(define (ins-effects ins) (instruction-effects/cached ins))

;; 指令的内存类别: 编码的 (effects), 没有编码匹配时按助记符表
(define (ins-memory-class ins)
  (define m (ast-ins-mnemonic ins))
  (define eff (ins-effects ins))
  (cond [eff (effects-memory eff)]
        [(memq m LOAD-MNEMONICS) 'load]
        [(memq m STORE-MNEMONICS) 'store]
        ;; 没有编码匹配、有内存操作数的按读写 (同 memory-effects.rkt 的 "无编码按会写"; 评审 3 U-5:
        ;; 原先落成 'none, st1b … [x0, x1, lsl #0] 与之后的 ldrb 换了序)
        [(ormap ast-mem? (ast-ins-operands ins)) 'both]
        [else 'none]))

;; 语句的内存类别。纯 .call (被调方无访存) → 'none；否则 (impure/未知) → 'both。
(define (stmt-mem-class stmt pure-callees)
  (cond
    [(call-directive? stmt)
     (if (hash-ref pure-callees (ast-directive-name stmt) #f) 'none 'both)]
    [(ast-ins? stmt) (ins-memory-class stmt)]
    [else 'none]))

;; ------------------------------------------------------------
;; 硬屏障判定：其两侧不跨越重排
(define (barrier? stmt)
  (cond
    [(call-directive? stmt) #f]           ; .call 可调度
    [(ast-directive? stmt) #t]            ; 其它 directive (.save/.restore/label...) 屏障
    [(ast-label? stmt) #t]
    [(ast-ins? stmt)
     (define m (ast-ins-mnemonic stmt))
     (define eff (ins-effects stmt))
     (or (memq m BRANCH-MNEMONICS)
         (memq m '(bl))                   ; 裸 bl (未知目标) 保守作屏障
         (memq m STREAMING-MODE-MNEMONICS)
         (ordered-memory-mnemonic? m)     ; 获取/释放/独占访存 (评审 1 R2-4)
         (prefix-instruction? stmt)       ; 与其后一条须相邻 (split-regions; R2-7)
         (and eff (effects-barrier? eff)) ; 系统指令、提示、屏障、异常 (control/*)
         (writes-special-reg? stmt))]
    [else #t]))

;; 写 sp/fp/lr → 屏障 (栈/帧/返回地址)。xzr/wzr 的 reg-id 也是 31 (types.rkt), 写它不算
;; (评审 2 U-17: 原先 adds xzr、ldadd x1, xzr 当写 SP 的屏障)
(define (writes-special-reg? ins)
  (define ud (extract-use-def ins))
  (for/or ([ref (in-list (use-def-flat-defs ud))]
           #:unless (eq? (reg-ref-id ref) 'zr))
    (define rid (reg-ref->reg-id ref))
    (and (not (reg-id-virtual? rid))
         (eq? (reg-id-class rid) 'gpr)         ; v29-v31 不是 (评审 1 R5-7 同类)
         (memv (reg-id-id rid) '(sp 29 30 31 fp lr)))))

;; ------------------------------------------------------------
;; 计算一条语句的 (uses . defs)，reg-id 列表 (含 NZCV)
(define (stmt-use-def stmt callee-params)
  (cond
    [(call-directive? stmt)
     ;; 被调方可能用 ZA/ZT0 与 FFR: 保守按读且写 (评审 1 R2-8)
     (define ud (call-use-def stmt callee-params))
     (cons (list* ZA-STATE FFR (car ud)) (list* ZA-STATE FFR (cdr ud)))]
    [(ast-ins? stmt)
     (define ud (extract-use-def stmt))
     (define m (ast-ins-mnemonic stmt))
     (define base-uses (map reg-ref->reg-id (use-def-flat-uses ud)))
     (define base-defs (map reg-ref->reg-id (use-def-flat-defs ud)))
     (define eff (ins-effects stmt))
     (define reads-nzcv? (if eff (effects-nzcv-read? eff) (memq m FLAG-READERS)))
     (define writes-nzcv? (if eff (effects-nzcv-write? eff) (memq m FLAG-SETTERS)))
     (define uses0 (if reads-nzcv? (cons NZCV base-uses) base-uses))
     (define defs0 (if writes-nzcv? (cons NZCV base-defs) base-defs))
     (define za? (ormap za-operand? (ast-ins-operands stmt)))
     (define ffr (ffr-effect m))
     (define uses1 (if za? (cons ZA-STATE uses0) uses0))
     (define defs1 (if za? (cons ZA-STATE defs0) defs0))
     (define uses (if (and ffr (car ffr)) (cons FFR uses1) uses1))
     (define defs (if (and ffr (cdr ffr)) (cons FFR defs1) defs1))
     (cons uses defs)]
    [else (cons '() '())]))

;; ============================================================
;; 区段切分 (基本块 → 屏障分隔的可调度区段)
;; ============================================================
;; 返回 (listof (cons 'sched (vectorof stmt)) | (cons 'barrier stmt))，保持原序
(define (split-regions instrs)
  (define regions '())
  (define cur '())
  (define (flush!)
    (unless (null? cur)
      (set! regions (cons (cons 'sched (list->vector (reverse cur))) regions))
      (set! cur '())))
  ;; movprfx 后面那条也当屏障: 两条原样相邻 (评审 1 R2-7)
  (for/fold ([after-movprfx? #f]) ([s (in-pvector instrs)])
    (if (or after-movprfx? (barrier? s))
        (begin (flush!) (set! regions (cons (cons 'barrier s) regions)))
        (set! cur (cons s cur)))
    (prefix-instruction? s))
  (flush!)
  (reverse regions))

;; ============================================================
;; 主入口
;; ============================================================
;; 计算各函数是否"内存纯"(无 load/store、无裸 bl/blr、所调用者全纯)。
;; 纯函数的 .call 不引内存定序边 → 域乘可自由重排。
(define (compute-pure-callees functions-omap)
  (define pure (make-hash))
  ;; 初值：本体无访存 & 无裸调用
  (define callees-of (make-hash))
  (for ([kv (in-intmap-pairs functions-omap)])
    (define fn (cdr kv))
    (define name (asm-function-name fn))
    (define calls '())
    (define local-pure #t)
    (fn-for-each-block fn
      (lambda (block)
        (for ([s (in-pvector (basic-block-instructions block))])
          (cond
            [(call-directive? s) (set! calls (cons (ast-directive-name s) calls))]
            [(ast-ins? s)
             (define m (ast-ins-mnemonic s))
             (define eff (ins-effects s))
             (when (or (not (eq? (ins-memory-class s) 'none))
                       (call-instruction? s)
                       ;; 系统指令、屏障、提示 (分支与返回不改变访存纯度)
                       (and eff (effects-barrier? eff) (not (branch-instruction? s))))
               (set! local-pure #f))]
            [else (void)]))))
    (hash-set! pure name local-pure)
    (hash-set! callees-of name calls))
  ;; 不动点：若调用了不纯者 → 不纯
  (let loop ()
    (define changed #f)
    (for ([(name calls) (in-hash callees-of)])
      (when (hash-ref pure name #f)
        (for ([c (in-list calls)])
          (unless (hash-ref pure c #f)     ; 未知目标视为不纯
            (when (hash-ref pure name #f)
              (hash-set! pure name #f) (set! changed #t))))))
    (when changed (loop)))
  pure)

;; 关键路径感知溢出：对每个虚拟 gpr 算"临界度"= 使用它的节点的最大关键路径高度
;; (下游延迟加权链长)。临界度高 = 溢出它会给关键路径加 reload 延迟 → 应尽量不溢出。
;; 利用 asmp 的动态依赖分析 (人手工凭直觉做的事)。返回 hash[reg-id -> number]。
(define (compute-criticality-map fn callee-params [pure-callees (hash)])
  (define crit (make-hash))
  (fn-for-each-block fn
    (lambda (block)
      (for ([r (in-list (split-regions (basic-block-instructions block)))]
            #:when (eq? (car r) 'sched))
        (define stmts (cdr r))
        (when (> (vector-length stmts) 1)
          (define nodes
            (for/vector ([s (in-vector stmts)] [i (in-naturals)])
              (define ud (stmt-use-def s callee-params))
              (sched-node i s (car ud) (cdr ud) (stmt-latency s)
                          (stmt-mem-class s pure-callees))))
          (define-values (succs preds) (build-region-dag nodes))
          (define cp (critical-path-heights nodes succs))
          (for ([i (in-range (vector-length nodes))])
            (for ([u (in-list (sched-node-uses (vector-ref nodes i)))])
              (when (and (reg-id-virtual? u) (eq? (reg-id-class u) 'gpr))
                (hash-update! crit u (lambda (m) (max m (vector-ref cp i))) 0))))))))
  crit)
