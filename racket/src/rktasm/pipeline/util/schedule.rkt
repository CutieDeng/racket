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
         (only-in "../../semantic/util/branch-info.rkt"
                  call-instruction? branch-instruction?
                  extract-branch-target return-instruction? target-info-kind target-info-value)
         "../../semantic/util/prefix.rkt"
         "../../system/util/config.rkt"
         racket/pvector
         racket/intmap)

(provide NZCV
         FFR
         ZA-STATE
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
         countable?
         argmin-node)


;; NZCV 伪寄存器 (条件标志)，作依赖建模用的唯一标记
(define NZCV (reg-id 'nzcv 0 'nzcv #f))

;; SVE 首错寄存器 FFR 伪寄存器: 读写者按编码 (effects-ffr-read? / effects-ffr-write?)
(define FFR (reg-id 'ffr 0 'ffr #f))

;; SME 的 ZA 阵列与 ZT0 表: 操作数写到它们 (za、za0h.s[w12, 0]、{ zt0 } ...) 的指令按
;; 读且写排序 (不区分瓦片与切片, 保守)
(define ZA-STATE (reg-id 'za 0 'za #f))

(define (za-operand? op)
  (define rx #px"(?i:(?<![a-z0-9_])(za[0-9]*[hv]?|zt0)(?![a-z0-9_]))")
  (match op
    [(ast-name n _) (regexp-match? rx (format "~a" n))]
    [(ast-form pieces _) (for/or ([p (in-list pieces)]) (and (string? p) (regexp-match? rx p)))]
    [_ #f]))

;; 没有编码匹配时 FFR 的读写按助记符 (评审 1 R2-6): SETFFR/WRFFR 写, LDFF1*/LDNF1* 读且写,
;; RDFFR/RDFFRS 读。有编码时按 effects-ffr-read?/effects-ffr-write? (两者对 MRS 全部编码一致)
;; 助记符 -> (cons 读? 写?) 或 #f
(define (ffr-effect m)
  (define s (symbol->string m))
  (cond
    [(memq m '(setffr wrffr)) (cons #f #t)]
    [(regexp-match? #rx"^ld(ff|nf)1" s) (cons #t #t)]
    [(memq m '(rdffr rdffrs)) (cons #t #f)]
    [else #f]))

;; 有获取/释放语义或独占监视的访存 (评审 1 R2-4), 没有编码匹配时用; 有编码时按 effects-order /
;; effects-exclusive? (两者对 MRS 全部编码一致, 423 个)。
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
   stmt       ; ast-ins | ast-directive('call) | 须紧邻的一组语句 (list, 见 region-nodes)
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
              ;; 局部槽引用 (local.名字): 此刻的立即数只是槽内偏移, 换成 x29 的偏移在分配之后
              ;; (frame-lower.rkt); 两个槽、或槽与普通的 [x29, #n] 看上去不相交而实际同址 → 未知
              (not (local-ref? base))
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
;; 标量与 q 的字节数取 parser/util/ast.rkt 的 register-kind-bytes (单一来源; z/p/pn 为 #f,
;; 不认识的种类报错); v 按元素与下标
(define (reg-bytes r)
  (define kind (ast-reg-kind r))
  (case kind
    [(v)
     (define e (ast-reg-element r))
     (cond [(ast-reg-index r)
            (and e (element-bytes (regexp-replace #px"^[0-9]+" (format "~a" e) "")))]
           [e (or (element-bytes e) 16)]
           [else 16])]
    [(x w b h s d q z p pn) (register-kind-bytes kind)]
    [else (raise-argument-error 'reg-bytes "寄存器种类" kind)]))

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
  (or (not a1) (not a2)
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

;; .call 之后可能降成 bl (被调方按它的 ABI 破坏寄存器) 或内联: 对调用方的物理寄存器按全写
;; (评审 2 U-11: 原先只有输出绑定, .call 之后的 mov x3, #42 提到 .call 之前, 被调方破坏)。
;; 调度在构造被调方契约之前, 按全写对任何 ABI 都成立; 虚拟寄存器不受影响
(define CALL-CLOBBERED-PHYSICAL
  (for*/list ([kn (in-list '((x . 31) (v . 32) (p . 16)))]
              [i (in-range (cdr kn))])
    (ast-reg->reg-id (ast-reg (car kn) i #f #f #f #f no-srcloc))))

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
;; mem-disambiguation?: #f 时全部访存保守别名 (调试; 调度组件按节配置传, ASMP_SCHED_NOMEMDIS)
(define (build-region-dag nodes #:mem-disambiguation? [mem-disambiguation? #t])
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
  ;; 内存定序（带别名消歧）：任意两个"可能别名"的访存保持原序 ——
  ;;   load 依赖此前每个可能别名的 store (可能别名不传递: 最近的别名 store 之前
  ;;     还可能有与它不别名、却与本 load 别名的 store);
  ;;   load 也依赖此前每个可能别名的 load (读-读一致性: 同一地址的两个读换序后可能
  ;;     先读到新值再读到旧值, C/C++ relaxed 原子读依赖它; 普通 ldr 看不出是不是原子);
  ;;   store 依赖此前所有可能别名的访存。
  ;; 同基址且区间不相交 (如不同栈帧槽) 互不别名 → 可自由重排；异基址/未知 → 保守别名。
  (define mem-history '())        ; (cons idx addr) 逆序 (最近在前)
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
    ;; 内存边 (别名消歧; 一组语句的节点地址未知, 与全部访存别名)
    (define c (sched-node-mem nd))
    (when (or (mem-reads? c) (mem-writes? c))
      (define addr (stmt-mem-addr (sched-node-stmt nd)))
      (for ([e (in-list mem-history)])
        (when (or (not mem-disambiguation?) (mem-may-alias? addr (cdr e)))
          (add-edge/dedup! (car e) j)))
      (set! mem-history (cons (cons j addr) mem-history))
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
;; 接口 (docs/system-design.md §2): pipeline/component/schedule.rkt 实现, driver/wiring.rkt 装进系统
;; ------------------------------------------------------------
(require "../../system/util/interface.rkt")
(provide (struct-out pipeline-schedule-impl)
         schedule-function
         compute-criticality-map)
(define-interface pipeline-schedule
  (schedule-function fn callee-params #:pure-callees #:identity?)
  (compute-criticality-map . args))

;; ------------------------------------------------------------
;; 以下由 pipeline/component/schedule.rkt 移来的纯定义 (评审 3 S-5 规则; 合并 v9.3-dev 时)
(provide ins-effects
         ins-memory-class
         ins-memory-order
         stmt-mem-order
         stmt-mem-class
         barrier?
         writes-special-reg?
         stmt-use-def
         split-regions
         region-nodes
         adjacent-groups
         prefix-stmt?
         merge-kinds
         node-stmts
         compute-pure-callees
         leaves-function?
         compute-criticality-map*)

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


;; 指令的访存定序 (sched-node-order): 编码的 (effects), 独占访存记为 'exclusive
;; (双向, 涵盖其 acquire/release); 没有编码匹配时按助记符表
(define (ins-memory-order ins)
  (define m (ast-ins-mnemonic ins))
  (define eff (ins-effects ins))
  (cond [eff (if (effects-exclusive? eff) 'exclusive (effects-order eff))]
        [(memq m '(ldxr ldaxr stxr stlxr)) 'exclusive]
        [(eq? m 'ldar) 'acquire]
        [(eq? m 'stlr) 'release]
        ;; 其余有获取/释放语义或独占的助记符 (schedule.rkt ordered-memory-mnemonic?): 双向
        [(ordered-memory-mnemonic? m) 'exclusive]
        [else 'none]))


;; 语句的访存定序。.call 不带定序 (不纯的 .call 按 'both 别名, 已与全部访存定序)。
(define (stmt-mem-order stmt)
  (if (ast-ins? stmt) (ins-memory-order stmt) 'none))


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
;; 计算一条语句的 (uses . defs)，reg-id 列表 (含 NZCV、FFR、ZA)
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
     (define uses1 (if za? (cons ZA-STATE uses0) uses0))
     (define defs1 (if za? (cons ZA-STATE defs0) defs0))
     ;; FFR 按编码; 没有编码匹配时按助记符 (schedule.rkt ffr-effect)
     (define ffr (and (not eff) (ffr-effect m)))
     (define uses (if (if eff (effects-ffr-read? eff) (and ffr (car ffr))) (cons FFR uses1) uses1))
     (define defs (if (if eff (effects-ffr-write? eff) (and ffr (cdr ffr))) (cons FFR defs1) defs1))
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
  (for ([s (in-pvector instrs)])
    (if (barrier? s)
        (begin (flush!) (set! regions (cons (cons 'barrier s) regions)))
        (set! cur (cons s cur))))
  (flush!)
  (reverse regions))


;; ------------------------------------------------------------
;; 区段语句 → 调度节点。前缀指令 (effects-prefix?: movprfx; MOPS 的序言、主体) 与其后
;; 一条语句合成一个节点, 组内不会插进别的指令: stmt 为语句列表, uses/defs 取并集,
;; 延迟相加, 内存类别与定序取能涵盖全部成员的 ('both、'exclusive)。
(define (region-nodes stmts callee-params pure-callees)
  (for/vector ([g (in-list (adjacent-groups stmts))] [i (in-naturals)])
    (define (node s)
      (define ud (stmt-use-def s callee-params))
      (sched-node i s (car ud) (cdr ud) (stmt-latency s)
                  (stmt-mem-class s pure-callees) (stmt-mem-order s)))
    (define ns (map node g))
    (if (null? (cdr ns))
        (car ns)
        (sched-node i g
                    (remove-duplicates (append-map sched-node-uses ns))
                    (remove-duplicates (append-map sched-node-defs ns))
                    (apply + (map sched-node-latency ns))
                    (merge-kinds (map sched-node-mem ns) 'both)
                    (merge-kinds (map sched-node-order ns) 'exclusive)))))


;; 语句向量 → 组的列表 (保持原序); 前缀指令把下一条语句并进自己的组
(define (adjacent-groups stmts)
  (for/fold ([groups '()] #:result (reverse (map reverse groups)))
            ([s (in-vector stmts)])
    (if (and (pair? groups) (prefix-stmt? (car (car groups))))
        (cons (cons s (car groups)) (cdr groups))
        (cons (list s) groups))))


(define (prefix-stmt? s)
  (define eff (and (ast-ins? s) (ins-effects s)))
  (and eff (effects-prefix? eff)))


;; 都是 'none 为 'none; 只有一种取它; 否则取 top
(define (merge-kinds ks top)
  (match (remove-duplicates (remq* '(none) ks))
    ['() 'none]
    [(list k) k]
    [_ top]))


;; 节点的语句 (合成的节点按原序)
(define (node-stmts nd)
  (define s (sched-node-stmt nd))
  (if (pair? s) s (list s)))


;; ============================================================
;; 主入口
;; ============================================================
;; 计算各函数是否"内存纯": 本体无 load/store、无裸 bl/blr、无跳出本函数的分支
;; (尾跳转: 目标不是本函数标号的 b/b.cond/cbz/tbz, 以及 br 等寄存器目标), 没有
;; 不认识的 directive, 且 .call 与 .inline 的目标全纯 (.inline 的函数体展开在调度之后,
;; 此时还是一条 directive)。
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
            [(and (ast-directive? s) (memq (ast-directive-kind s) '(call inline)))
             (set! calls (cons (ast-directive-name s) calls))]
            [(ast-ins? s)
             (define m (ast-ins-mnemonic s))
             (define eff (ins-effects s))
             (when (or (not (eq? (ins-memory-class s) 'none))
                       (call-instruction? s)        ; bl/blr 与 blraa 一类 (评审 1 A 组)
                       (and (branch-instruction? s) (leaves-function? fn s))
                       ;; 系统指令、屏障、提示 (函数内的分支与返回不改变访存纯度;
                       ;; 分支按分支表认, 含 bc.cond、CB<cc>, 评审 3 N-3)
                       (and eff (effects-barrier? eff) (not (branch-instruction? s))))
               (set! local-pure #f))]
            ;; 只动被调方自己的栈帧或寄存器: 保存/恢复、帧、栈分配、寄存器传送、对齐
            [(and (ast-directive? s)
                  (memq (ast-directive-kind s) '(save! load! frame alloca weak-mov reg-interfere align)))
             (void)]
            [else (set! local-pure #f)]))))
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


;; 分支离开函数 fn? 返回不算; 目标是 fn 的标号的不算; 寄存器目标 (br) 与别处的标号算
(define (leaves-function? fn ins)
  (define t (extract-branch-target ins))
  (not (or (return-instruction? ins)
           (and t (eq? (target-info-kind t) 'label) (fn-get-id fn (target-info-value t))))))


;; 关键路径感知溢出：对每个虚拟 gpr 算"临界度"= 使用它的节点的最大关键路径高度
;; (下游延迟加权链长)。临界度高 = 溢出它会给关键路径加 reload 延迟 → 应尽量不溢出。
;; 利用 asmp 的动态依赖分析 (人手工凭直觉做的事)。返回 hash[reg-id -> number]。
(define (compute-criticality-map* cfg fn callee-params [pure-callees (hash)])
  (define crit (make-hash))
  (fn-for-each-block fn
    (lambda (block)
      (for ([r (in-list (split-regions (basic-block-instructions block)))]
            #:when (eq? (car r) 'sched))
        (define stmts (cdr r))
        (when (> (vector-length stmts) 1)
          (define nodes (region-nodes stmts callee-params pure-callees))
          (define-values (succs preds)
            (build-region-dag nodes #:mem-disambiguation? (pipeline-schedule-config-mem-disambiguation? cfg)))
          (define cp (critical-path-heights nodes succs))
          (for ([i (in-range (vector-length nodes))])
            (for ([u (in-list (sched-node-uses (vector-ref nodes i)))])
              (when (and (reg-id-virtual? u) (eq? (reg-id-class u) 'gpr))
                (hash-update! crit u (lambda (m) (max m (vector-ref cp i))) 0))))))))
  crit)
