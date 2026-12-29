#lang racket

(require "../util/schedule.rkt")   ; 纯定义 (P2b)
(require (only-in "../../semantic/util/branch-info.rkt" call-instruction? branch-instruction?))

;; ============================================================
;; pipeline/component/schedule.rkt - 操作级压力感知列表调度器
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
         "../../semantic/util/prefix.rkt"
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
   (lambda args
     (parameterize ([current-sched-model model])
       (apply compute-criticality-map* cfg args)))))
