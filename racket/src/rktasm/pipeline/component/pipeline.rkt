#lang racket

(require "../util/pipeline.rkt")   ; 纯定义 (P2b)

;; ============================================================
;; pipeline/pipeline.rkt - 代码变换流水线
;; ============================================================

(require "../util/regalloc/types.rkt"
         "../util/regalloc/liveness.rkt"
         "../util/regalloc/interference.rkt"
         "../util/regalloc/allocator.rkt"
         "../util/regalloc/rewriter.rkt"
         "../util/regalloc/abi.rkt"
         "../util/regalloc/spill-config.rkt"
         "../util/regalloc/save-load.rkt"
         "../util/regalloc/loop-analysis.rkt"
         "../util/regalloc/remat-split.rkt"
         "../../system/util/config.rkt"
         "../../semantic/util/control-flow.rkt"
         "../../semantic/util/use-def.rkt"
         "../../semantic/util/validate.rkt"
         "../../parser/util/ast.rkt"
         racket/pvector
         racket/intmap)

(provide
  ;; 主流水线
  run-pipeline
  make-pipeline-pipeline-implementation

  ;; 健全性关卡（post-inline 调用；param-syms 由 cfg 阶段捕获）
  check-no-undefined-gpr-virtuals
  declared-param-reg-symbols

  ;; 流水线配置
  (struct-out pipeline-config)
  default-pipeline-config
  make-pipeline-config

  ;; 流水线结果
  (struct-out pipeline-result)

  ;; 重导出语义验证
  (all-from-out "../../semantic/util/validate.rkt")

  ;; 重导出寄存器分配相关
  (all-from-out "../util/regalloc/types.rkt")
  (all-from-out "../util/regalloc/liveness.rkt")
  (all-from-out "../util/regalloc/interference.rkt")
  (all-from-out "../util/regalloc/allocator.rkt")
  (all-from-out "../util/regalloc/rewriter.rkt")
  (all-from-out "../util/regalloc/abi.rkt")
  (all-from-out "../util/regalloc/spill-config.rkt")
  (all-from-out "../util/regalloc/save-load.rkt")
  (all-from-out "../util/regalloc/loop-analysis.rkt"))

;; ============================================================
;; 主流水线
;; ============================================================

;; 经当前系统的实现 (run-pipeline-with-abi-info 是接口的转发函数, 测试与基准用)
(define (run-pipeline fn [config default-pipeline-config])
  (run-pipeline-with-abi-info fn config #f))

(define (collect-debug-reg-views fn)
  (define seen (make-hash))
  (define views '())
  (fn-for-each-block
   fn
   (lambda (block)
     (for ([ins (in-pvector (basic-block-instructions block))])
       (when (ast-ins? ins)
         (define use-def (extract-use-def ins))
         (for ([ref (in-list (append (use-def-flat-defs use-def)
                                     (use-def-flat-uses use-def)))])
           (define rid (reg-ref->reg-id ref))
           (when (reg-id-virtual? rid)
             (define name (debug-ref-name ref))
             (define key (list rid name))
             (unless (hash-ref seen key #f)
               (hash-set! seen key #t)
               (set! views
                     (cons (hash 'reg rid
                                 'name name
                                 'byte-size (debug-ref-byte-size ref))
                           views)))))))))
  (reverse views))

(define (attach-debug-reg-map fn alloc-result effective-abi iter)
  (define records (fn-get-info fn 'debug-reg-maps '()))
  (fn-set-info
   fn
   'debug-reg-maps
   (append records
           (list (hash 'iteration iter
                       'allocation alloc-result
                       'effective-abi effective-abi
                       'views (collect-debug-reg-views fn))))))

;; section: 节配置 (pipeline-pipeline-config); abi-info-map: 假溢出分析用的 ABI 信息
(define (run-regalloc-pipeline fn config section
                                #:abi-info-map [abi-info-map #f])
  ;; 0. 前端语义验证
  (validate-function fn (pipeline-pipeline-config-semantic-checks section))

  ;; 0.5 重物化·重载拆分 (预分配)：把跨调用存活的不变装载拆成使用点重载，
  ;; 消除溢出、让基址指针自然驻留 callee-saved。无候选时原样返回。
  (when (pipeline-pipeline-config-remat-split? section)
    (set! fn (split-remat-loads fn)))

  (define abi (pipeline-config-abi config))
  (define spill-cfg (pipeline-config-spill config))
  (define max-iters (pipeline-config-max-iters config))
  (define debug-level (pipeline-config-debug-level config))
  (define debug? (> debug-level 0))
  ;; 溢出的去处 (栈槽 / FPR 家) 按原函数定一次 (rewriter.rkt)
  (define home (spill-home fn))
  ;; 分配前 LDXR..STXR 独占窗口里的访存条数 (用户自己写的); 分配后不得增加
  (define window-accesses (window-memory-accesses fn))

  (let loop ([current-fn fn] [iter 0])
    (when debug?
      (printf "=== 寄存器分配迭代 ~a ===\n" iter))

    (when (>= iter max-iters)
      (error 'run-regalloc-pipeline
             "溢出迭代次数超过限制 (~a)" max-iters))

    ;; 1. 活跃变量分析
    (define liveness (analyze-liveness current-fn))
    (when (>= debug-level 2)
      (printf "变量数: ~a\n" (fn-liveness-num-vars liveness)))

    ;; 2. 构建干涉图（3 张分离的图）
    (define mig (build-interference-graphs current-fn liveness #:abi abi))
    (when (>= debug-level 2)
      (printf "干涉图:\n")
      (when (mig-gpr mig)
        (printf "  GPR 顶点: ~a\n" (ugraph-vertex-count (class-ig-graph (mig-gpr mig)))))
      (when (mig-fpr mig)
        (printf "  FPR 顶点: ~a\n" (ugraph-vertex-count (class-ig-graph (mig-fpr mig)))))
      (when (mig-pred mig)
        (printf "  Predicate 顶点: ~a\n" (ugraph-vertex-count (class-ig-graph (mig-pred mig))))))

    ;; 3. 图着色分配（各类独立分配）
    ;; 使用 effective-abi（考虑 save! 声明）
    (define effective-abi (multi-class-ig-effective-abi mig))
    ;; 计算循环感知溢出代价; 不能溢出的 (溢出临时、独占窗口里引用的、帧外引用的)
    ;; 代价无穷
    (define unspillable (unspillable-registers current-fn home))
    (define cost-map (compute-spill-cost-map current-fn unspillable))
    ;; clobber-aware：跨调用值的实际 clobber 并集 (来自 abi-info-map)
    (define clobber-union-map
      (compute-clobber-union-map current-fn liveness effective-abi abi-info-map))
    (define multi-result
      (parameterize ([*spill-cost-map* cost-map]
                     [*clobber-union-map* clobber-union-map])
        (allocate-all-registers mig #:abi effective-abi)))
    (define alloc-result (merge-alloc-results multi-result))
    (define spilled (alloc-result-spilled alloc-result))
    (define current-fn/debug
      (attach-debug-reg-map current-fn alloc-result effective-abi iter))

    (when debug?
      (printf "溢出寄存器: ~a\n" (pvector-length spilled)))

    (cond
      ;; 有溢出
      [(> (pvector-length spilled) 0)
       (cond
         ;; 不允许溢出 - 返回错误
         [(not (spill-allowed? spill-cfg))
          (pipeline-result current-fn/debug liveness mig alloc-result multi-result
                           (pvector-empty) 0 iter
                           (list (format "分配失败：需要溢出 ~a 个寄存器，但溢出被禁止"
                                         (pvector-length spilled))))]
         ;; 允许溢出 - 被溢出者改写成溢出临时, 丢弃本轮着色, 重新分配
         [else
          (loop (spill-registers current-fn/debug alloc-result home #:unspillable unspillable)
                (add1 iter))])]

      ;; 无溢出 - 完成
      [else
       ;; 4. save!/load! 的帧布局 (溢出区在帧顶, 其基址取决于着色用到的 callee-saved);
       ;;    替换前分析: 指令下标与替换后一一对应
       (define sl-context (analyze-save-load current-fn/debug alloc-result
                                              #:abi effective-abi
                                              #:spill-size (spill-area-size current-fn)))

       ;; 5. 重写虚拟寄存器为物理寄存器, 栈槽访问补上溢出区基址
       (define rewritten-fn
         (assign-registers current-fn/debug alloc-result
                           #:abi effective-abi
                           #:spill-base (save-load-context-spill-base sl-context)))

       ;; 检查是否有 save!/load!
       (define has-save-load?
         (> (save-load-context-total-stack-size sl-context) 0))

       (define final-fn
         (if has-save-load?
             (expand-save-load rewritten-fn sl-context)
             rewritten-fn))

       (when (and debug? has-save-load?)
         (printf "save!/load! 栈空间: ~a 字节\n"
                 (save-load-context-total-stack-size sl-context))
         (when (> (save-load-context-sve-stack-slots sl-context) 0)
           (printf "save!/load! SVE 栈空间: ~a VL 单位\n"
                   (save-load-context-sve-stack-slots sl-context))))

       ;; 输出栈平衡警告 (到 stderr)
       (define sl-warnings (save-load-context-errors sl-context))
       (for ([w (in-list sl-warnings)])
         (eprintf "~a\n" w))

       ;; 各轮分出的溢出槽; 栈帧 = save!/load! 区 (含溢出区)
       (define spill-slots (spill-slots-of current-fn))
       (define frame-size (save-load-context-total-stack-size sl-context))

       ;; 独占窗口里不得多出访存 (溢出代码、save!/load! 展开)
       (define window-accesses* (window-memory-accesses final-fn))
       (when (> window-accesses* window-accesses)
         (error 'regalloc "函数 ~a: 寄存器分配往 LDXR..STXR 独占窗口里加了 ~a 条访存"
                (asm-function-name fn) (- window-accesses* window-accesses)))

       ;; 收集错误
       (define all-errors (save-load-context-errors sl-context))

       (pipeline-result final-fn liveness mig alloc-result multi-result
                        spill-slots frame-size iter
                        all-errors)])))

;; ============================================================
;; 循环感知溢出代价计算
;; ============================================================

;; 计算每个寄存器变量的溢出代价
;; cost(v) = Σ (每个 use/def 点所在 block 的 10^loop_depth); 溢出临时 (再溢出它不
;; 减少任何活跃区间, 只会让分配循环不收敛) 与 unspillable 里的为 +inf.0
;; 返回 reg-om[reg-id -> number]
(define (compute-spill-cost-map fn unspillable)
  (define depths (compute-loop-depths fn))
  (define cost-map (make-hash))

  (for ([kv (in-intmap-pairs (asm-function-blocks fn))])
    (define bb-id-val (car kv))
    (define block (cdr kv))
    (define depth (get-loop-depth depths bb-id-val))
    (define weight (expt 10 depth))

    (for ([ins (in-pvector (basic-block-instructions block))])
      (when (ast-ins? ins)
        (define use-def (extract-use-def ins))
        ;; 为每个 def 和 use 的寄存器累加代价
        (for ([ref (in-list (append (use-def-flat-defs use-def)
                                    (use-def-flat-uses use-def)))])
          (define rid (reg-ref->reg-id ref))
          (when (reg-id-virtual? rid)
            (hash-set! cost-map rid
                       (+ (hash-ref cost-map rid 0) weight)))))))

  ;; 转换为 reg-om
  (for/fold ([m reg-om-empty])
            ([(rid cost) (in-hash cost-map)])
    (reg-om-set m rid (if (or (spill-temp? rid) (reg-om-ref unspillable rid #f)) +inf.0 cost))))

;; 从 ugraph 模块获取顶点数
(require racket/graph)

;; 接口的实现 (docs/system-design.md §2.2; driver/wiring.rkt 组装)
(define (make-pipeline-pipeline-implementation section)
  (pipeline-pipeline-impl
   (lambda (fn config abi-info-map)
     (run-regalloc-pipeline fn config section #:abi-info-map abi-info-map))))
