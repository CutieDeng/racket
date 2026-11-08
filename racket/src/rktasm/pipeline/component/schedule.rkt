#lang racket

(require "../util/schedule.rkt")   ; 纯定义 (P2b)

;; ============================================================
;; pipeline/schedule.rkt - 操作级压力感知列表调度器
;; ============================================================
;;
;; 规格见 docs/operation-scheduler-spec.md。
;;
;; 在 inline 展开(.call 降级)之前，对每个基本块的可调度区段做依赖保持的
;; 列表调度，把长延迟域乘 (.call 节点) 重排以最大化乱序核上的重叠 (ILP)，
;; 同时用压力感知选择把寄存器压力约束住 (避免过量溢出)。
;;
;; .call 被当作单个高延迟节点：其 uses = 输入绑定的 actual，defs = 输出绑定
;; 的 actual (据 callee 签名的 in/out mode)。域运算 .call 对调用方内存无副作用
;; (寄存器传参、纯函数)，故不引内存定序边 —— 由差分 KAT 兜底验证。

(require "../../parser/util/ast.rkt"
         "../../semantic/util/control-flow.rkt"
         "../../semantic/util/use-def.rkt"
         (only-in "../../semantic/util/branch-info.rkt"
                  extract-branch-target return-instruction? target-info-kind target-info-value)
         "../util/regalloc/types.rkt"
         "../util/sched-model.rkt"
         "../../grammar/util/use-def.rkt"
         "../../grammar/util/effects.rkt"
         "../../system/util/config.rkt"
         racket/pvector
         racket/intmap)

;; schedule-function、compute-criticality-map 是接口的转发函数 (经当前系统)
(provide make-pipeline-schedule-implementation
         schedule-function
         compute-pure-callees
         compute-criticality-map
         ;; 供测试
         build-region-dag
         (struct-out sched-node)
         split-regions
         list-schedule-region
         stmt-latency
         stmt-port
         port-capacity
         stmt-use-def
         barrier?
         ins-memory-class
         ins-memory-order
         stmt-mem-class
         region-nodes)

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

;; 写 sp/fp/lr → 屏障 (栈/帧/返回地址)
(define (writes-special-reg? ins)
  (define ud (extract-use-def ins))
  (for/or ([ref (in-list (use-def-flat-defs ud))])
    (define rid (reg-ref->reg-id ref))
    (and (not (reg-id-virtual? rid))
         (memv (reg-id-id rid) '(sp 29 30 31 fp lr)))))

;; ------------------------------------------------------------
;; 计算一条语句的 (uses . defs)，reg-id 列表 (含 NZCV、FFR、ZA)
(define (stmt-use-def stmt callee-params)
  (cond
    [(call-directive? stmt)
     (call-use-def stmt callee-params)]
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
     ;; FFR 只按编码 (没有编码匹配的扩展写法里没有 FFR 指令)
     (define uses (if (and eff (effects-ffr-read? eff)) (cons FFR uses1) uses1))
     (define defs (if (and eff (effects-ffr-write? eff)) (cons FFR defs1) defs1))
     (cons uses defs)]
    [else (cons '() '())]))

;; cfg: 节配置 (pipeline-schedule-config); max-live: 调试统计的最大活跃数 (box, 实例一份)
(define (list-schedule-region nodes cfg
                              #:live-in [live-in #f]
                              #:pressure-limit [plimit (pipeline-schedule-config-pressure-limit cfg)]
                              #:identity? [identity? #f]
                              #:max-live [max-live (box 0)])
  (define n (vector-length nodes))
  (cond
    [(<= n 1) (for/list ([i (in-range n)]) i)]
    [(or identity? (pipeline-schedule-config-identity? cfg)) (for/list ([i (in-range n)]) i)]
    [else
     (define-values (succs preds)
       (build-region-dag nodes #:mem-disambiguation? (pipeline-schedule-config-mem-disambiguation? cfg)))
     (define cp (critical-path-heights nodes succs))
     (define pred-count (make-vector n 0))
     (for ([i (in-range n)]) (vector-set! pred-count i (length (vector-ref preds i))))
     (define scheduled (make-vector n #f))
     ;; live 计数估计 (仅 gpr 虚拟寄存器)
     (define live (make-hash))
     (when live-in (for ([(k v) (in-hash live-in)]) (hash-set! live k #t)))
     ;; 剩余 use 计数：每个 vreg 还有多少未调度的使用 (用于判断 def 后何时死)
     (define remaining-uses (make-hash))
     (for ([i (in-range n)])
       (for ([u (in-list (sched-node-uses (vector-ref nodes i)))])
         (when (countable? u) (hash-update! remaining-uses u add1 0))))
     (define (live-count) (hash-count live))
     ;; 某节点调度后的净 live 变化估计
     (define (delta-live nd)
       (define d 0)
       ;; 新 def 加入 (若之后还有 use)
       (for ([w (in-list (sched-node-defs nd))])
         (when (and (countable? w) (not (hash-ref live w #f))
                    (> (hash-ref remaining-uses w 0) 0))
           (set! d (add1 d))))
       ;; use 若是该 vreg 最后一次使用 → 该 vreg 死
       (for ([u (in-list (sched-node-uses nd))])
         (when (and (countable? u) (= (hash-ref remaining-uses u 0) 1)
                    (hash-ref live u #f))
           (set! d (sub1 d))))
       d)
     ;; 周期感知列表调度：节点只有当其所有前驱的延迟都已流逝 (finish<=cycle)
     ;; 时才 data-ready。发射一个长延迟域乘后，其依赖后继要等 latency 个周期，
     ;; 期间独立域乘被发射 → 填满延迟阴影 → 独立乘在输出中相邻 → 乱序核重叠。
     (define finish (make-vector n 0))       ; 各节点完成周期
     (define issue-width                      ; 每周期最多发射数 (宽乱序核)
       (or (pipeline-schedule-config-issue-width cfg)
           (sched-model-issue-width (current-sched-model))))
     ;; 端口感知：本周期各执行端口已发射数，推进周期时清零。
     (define ports-off? (not (pipeline-schedule-config-ports? cfg)))
     (define port-used (make-hash))
     (define (node-port i) (stmt-port (sched-node-stmt (vector-ref nodes i))))
     (define (port-avail? i)
       (or ports-off?
           (let ([p (node-port i)]) (< (hash-ref port-used p 0) (port-capacity p)))))
     (define result '())
     (define (schedule-node! pick cycle)
       (set! result (cons pick result))
       (vector-set! scheduled pick #t)
       (vector-set! finish pick (+ cycle (sched-node-latency (vector-ref nodes pick))))
       (define nd (vector-ref nodes pick))
       (for ([u (in-list (sched-node-uses nd))])
         (when (countable? u)
           (hash-update! remaining-uses u sub1 0)
           (when (= (hash-ref remaining-uses u 0) 0) (hash-remove! live u))))
       (for ([w (in-list (sched-node-defs nd))])
         (when (and (countable? w) (> (hash-ref remaining-uses w 0) 0))
           (hash-set! live w #t)))
       (for ([s (in-list (vector-ref succs pick))])
         (vector-set! pred-count s (sub1 (vector-ref pred-count s)))))
     (define (all-preds-scheduled? i)
       (= (vector-ref pred-count i) 0))
     (define (data-ready-cycle i)             ; 最早可发射周期 = max 前驱 finish
       (for/fold ([c 0]) ([p (in-list (vector-ref preds i))])
         (max c (vector-ref finish p))))
     (let loop ([cycle 0] [issued-this-cycle 0])
       (define pending
         (for/list ([i (in-range n)]
                    #:when (and (not (vector-ref scheduled i)) (all-preds-scheduled? i)))
           i))
       (cond
         [(null? pending) (void)]             ; 全部调度完
         [else
          (define maxdist (pipeline-schedule-config-max-distance cfg))
          (define outpos (length result))
          (define data-ready
            (for/list ([i (in-list pending)] #:when (<= (data-ready-cycle i) cycle)) i))
          (define ready-now
            (cond
              [(not maxdist) data-ready]
              [else
               (define f (filter (lambda (i) (<= (- (sched-node-index (vector-ref nodes i)) outpos)
                                                 maxdist))
                                 data-ready))
               ;; 若限距把候选清空但仍有 data-ready，放行原序最小者 (防死锁)
               (if (null? f)
                   (if (null? data-ready) '()
                       (list (argmin (lambda (i) (sched-node-index (vector-ref nodes i))) data-ready)))
                   f)]))
          ;; 端口过滤：本周期该端口未满的候选。若数据就绪但全被端口挡住，则
          ;; 推进周期 (下个周期端口清零) —— 不会死锁。
          (define ready-port (filter port-avail? ready-now))
          (cond
            [(or (null? ready-port) (>= issued-this-cycle issue-width))
             ;; 本周期无可发射 (或已满/端口满) → 推进周期
             (define next
               (for/fold ([m #f]) ([i (in-list pending)])
                 (define d (max cycle (data-ready-cycle i)))
                 (if (or (not m) (< d m)) d m)))
             (hash-clear! port-used)
             (loop (max (add1 cycle) (or next (add1 cycle))) 0)]
            [else
             ;; 优先级模式:
             ;;  cp    (默认历史): 纯关键路径 (- cp); 仅 live>plimit 时退化到压力
             ;;  pmin  : 压力优先 (delta-live, -cp) —— 最小化跨调用活跃度
             ;;  blend : 关键路径, 但 live 逼近寄存器上限时按压力挑
             (define prio-mode (pipeline-schedule-config-priority cfg))
             (define hi-pressure? (> (live-count) plimit))
             (define pick
               (cond
                 [(eq? prio-mode 'pmin)
                  (argmin-node ready-port nodes
                               (lambda (i) (list (delta-live (vector-ref nodes i))
                                                 (- (vector-ref cp i)) i)))]
                 [(eq? prio-mode 'blend)
                  ;; live 在寄存器预算内 → 关键路径; 超预算 → 压力优先
                  (if hi-pressure?
                      (argmin-node ready-port nodes
                                   (lambda (i) (list (delta-live (vector-ref nodes i))
                                                     (- (vector-ref cp i)) i)))
                      (argmin-node ready-port nodes
                                   (lambda (i) (list (- (vector-ref cp i)) i))))]
                 [hi-pressure?
                  (argmin-node ready-port nodes
                               (lambda (i) (list (delta-live (vector-ref nodes i))
                                                 (- (vector-ref cp i)) i)))]
                 [else
                  (argmin-node ready-port nodes
                               (lambda (i) (list (- (vector-ref cp i)) i)))]))
             (when (pipeline-schedule-config-debug? cfg)
               (when (> (live-count) (unbox max-live)) (set-box! max-live (live-count))))
             (unless ports-off? (hash-update! port-used (node-port pick) add1 0))
             (schedule-node! pick cycle)
             (loop cycle (add1 issued-this-cycle))])]))
     (when (and (pipeline-schedule-config-debug? cfg) (> n 20))
       (eprintf "[sched] region n=~a max-live=~a plimit=~a\n" n (unbox max-live) plimit))
     (define final (reverse result))
     (when (and (pipeline-schedule-config-pressure-report? cfg) (> n 6))
       (report-cross-call-pressure nodes final))
     final]))

;; 分析最终调度序: 每个 .call 处跨调用存活的 vreg 数 (= 竞争 callee-saved/溢出的值)。
;; 这是溢出的真实约束 (满 clobber 域乘处), 不同于总 live-count。
(define (report-cross-call-pressure nodes schedule)
  (define pos (make-hash))                 ; node-index -> 调度位置
  (for ([nd (in-list schedule)] [p (in-naturals)]) (hash-set! pos nd p))
  (define def-pos (make-hash))             ; vreg -> 最早 def 位置
  (define use-pos (make-hash))             ; vreg -> 最晚 use 位置
  (for ([ni (in-list schedule)] [p (in-naturals)])
    (define nd (vector-ref nodes ni))
    (for ([w (in-list (sched-node-defs nd))] #:when (countable? w))
      (hash-update! def-pos w (lambda (o) (min o p)) p))
    (for ([u (in-list (sched-node-uses nd))] #:when (countable? u))
      (hash-update! use-pos u (lambda (o) (max o p)) p)))
  (define call-positions
    (for/list ([ni (in-list schedule)] [p (in-naturals)]
               #:when (call-directive? (sched-node-stmt (vector-ref nodes ni)))) p))
  (define per-call
    (for/list ([cp (in-list call-positions)])
      (for/sum ([(v dp) (in-hash def-pos)])
        (define up (hash-ref use-pos v -1))
        (if (and (< dp cp) (> up cp)) 1 0))))
  (eprintf "[pressure] ~a calls, cross-call live per call: ~a  (max=~a)\n"
           (length call-positions) per-call
           (if (null? per-call) 0 (apply max per-call))))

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
                       (memq m '(bl blr))
                       (and (branch-mnemonic? m) (leaves-function? fn s))
                       ;; 系统指令、屏障、提示 (函数内的分支与返回不改变访存纯度)
                       (and eff (effects-barrier? eff) (not (branch-mnemonic? m))))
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

;; cfg、max-live 同 list-schedule-region
(define (schedule-function* cfg max-live fn callee-params
                            #:pure-callees [pure-callees (hash)]
                            #:identity? [identity? #f])
  (define new-blocks
    (for/fold ([blocks (asm-function-blocks fn)])
              ([kv (in-intmap-pairs (asm-function-blocks fn))])
      (define bb-key (car kv))
      (define block (cdr kv))
      (intmap-set blocks bb-key
                  (schedule-block cfg max-live block callee-params pure-callees identity?))))
  (struct-copy asm-function fn [blocks new-blocks]))

(define (schedule-block cfg max-live block callee-params pure-callees identity?)
  (define instrs (basic-block-instructions block))
  (define regions (list->vector (split-regions instrs)))
  (define nr (vector-length regions))
  (define new-instrs
    (for/fold ([acc (pvector-empty)]) ([ri (in-range nr)])
      (define r (vector-ref regions ri))
      (case (car r)
        [(barrier) (pvector-cons-right acc (cdr r))]
        [(sched)
         (define nodes (region-nodes (cdr r) callee-params pure-callees))
         (define order (list-schedule-region nodes cfg #:identity? identity? #:max-live max-live))
         (for*/fold ([a acc]) ([idx (in-list order)]
                               [s (in-list (node-stmts (vector-ref nodes idx)))])
           (pvector-cons-right a s))])))
  (struct-copy basic-block block [instructions new-instrs]))

;; 接口的实现 (docs/system-design.md §2.2; driver/wiring.rkt 组装): 调试统计 max-live
;; 每个实例一份; 延迟与端口表 (stmt-latency 等读 current-sched-model) 取节配置的模型
(define (make-pipeline-schedule-implementation cfg)
  (define model (pipeline-schedule-config-model cfg))
  (define max-live (box 0))
  (pipeline-schedule-impl
   (lambda (fn callee-params #:pure-callees [pure-callees (hash)] #:identity? [identity? #f])
     (parameterize ([current-sched-model model])
       (schedule-function* cfg max-live fn callee-params
                           #:pure-callees pure-callees #:identity? identity?)))
   compute-pure-callees
   (lambda args
     (parameterize ([current-sched-model model])
       (apply compute-criticality-map* cfg args)))))
