#lang racket

;; ============================================================
;; pipeline/component/pipeline.rkt - 代码变换流水线
;; ============================================================

(require "../util/pipeline.rkt")   ; 纯定义 (P2b)
(require "../util/regalloc/types.rkt"
         "../util/regalloc/liveness.rkt"
         "../util/regalloc/interference.rkt"
         "../util/regalloc/allocator.rkt"
         "../util/regalloc/rewriter.rkt"
         "../util/regalloc/abi.rkt"
         "../util/regalloc/spill-config.rkt"
         "../util/regalloc/save-load.rkt"
         (only-in "../util/regalloc/call-clobbers.rkt" make-call-contracts)
         "../util/regalloc/contract-check.rkt"
         (only-in racket/string string-join)
         (only-in "../util/regalloc/abi-infer.rkt" function-abi-info-declared-abi)
         "../util/regalloc/loop-analysis.rkt"
         "../util/regalloc/remat-split.rkt"
         "../util/regalloc/frame-split.rkt"
         "../util/regalloc/virtual-saves.rkt"
         "../../semantic/util/control-flow.rkt"
         "../../semantic/util/use-def.rkt"
         "../../semantic/util/validate.rkt"
         "../../parser/util/ast.rkt"
         racket/pvector
         racket/intmap)

(provide
  ;; 主流水线
  run-pipeline
  run-regalloc-pipeline
  run-pipeline-with-abi-info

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

(define (run-pipeline fn [config default-pipeline-config])
  (run-regalloc-pipeline fn config))

;; 带 ABI 信息的流水线（用于假溢出分析）
(define (run-pipeline-with-abi-info fn config abi-info-map)
  (run-regalloc-pipeline fn config #:abi-info-map abi-info-map))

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

;; `param-syms`：该函数声明形参(in:/out:)的寄存器符号集，由调用方在 function-params
;; 尚存时(cfg 阶段捕获的函数)算好传入——因为到 post-inline 时 callconv 已消费它。
;; 调用点必须是 **post-inline**(cli/as.rkt run-regalloc-stage, expand-inline-cfg 之后)：
;; 那时 `.inline`/`.call` 已展开成真指令，被内联体提供的定义(如 deflate 的 best_len)
;; 全部可见，故对**所有**函数精确、无需按 `.context` 收窄作用域。
(define (check-no-undefined-gpr-virtuals fn param-syms)
  ;; 按“符号名”归一化，忽略 w/x 视图：AArch64 上 w 写清零 x 的高 32 位，故
  ;; `mov w.foo, …` 定义了完整的 x.foo；否则 w-定义/x-使用会被误判为无定义。
  (define defined (mutable-set))
  (define used (mutable-set))
  (fn-for-each-block fn
    (lambda (block)
      (for ([ins (in-pvector (basic-block-instructions block))]
            #:when (ast-ins? ins))
        (define ud (extract-use-def ins))
        (for ([d (in-list (use-def-flat-defs ud))])
          (define r (reg-ref->reg-id d))
          (when (and (reg-id-virtual? r) (eq? (reg-id-class r) 'gpr))
            (set-add! defined (reg-id-id r))))
        (for ([u (in-list (use-def-flat-uses ud))])
          (define r (reg-ref->reg-id u))
          (when (and (reg-id-virtual? r) (eq? (reg-id-class r) 'gpr))
            (set-add! used (reg-id-id r)))))))
  (define bad
    (for/list ([sym (in-set used)]
               #:unless (set-member? defined sym)
               #:unless (set-member? param-syms sym))
      sym))
  (unless (null? bad)
    (error 'check-undefined-virtuals
           (string-append
            "函数 '~a'：GPR 虚拟寄存器被使用却通篇无定义（无值来源）：~a\n"
            "  这些寄存器既未被写入、也不是声明形参。若它们是入参或上下文寄存器，\n"
            "  须在 `.context` 里 pin 到具体物理寄存器（如 AAPCS64 入参 x0-x7）或用\n"
            "  `in:` 声明，否则分配器会把它们静默放到任意寄存器、产出读错寄存器的代码。")
           (asm-function-name fn)
           (string-join
            (sort (map (lambda (sym) (format "x.~a" sym)) bad) string<?)
            ", "))))

(define (run-regalloc-pipeline fn [config default-pipeline-config]
                                #:abi-info-map [abi-info-map #f])
  ;; 0. 前端语义验证
  (validate-function fn)

  (define abi (pipeline-config-abi config))
  ;; 被调方契约: 驱动给的 (构建里的函数、.asmp.extern abi=、平台 AAPCS64); 没给时按
  ;; abi-info-map 里声明的 ABI, 其余平台 AAPCS64
  (define contracts
    (or (pipeline-config-call-contracts config)
        (make-call-contracts (for*/hasheq ([(name info) (in-hash (or abi-info-map (hasheq)))]
                                           [declared (in-value (function-abi-info-declared-abi info))]
                                           #:when declared)
                               (values name declared))
                             arm64-abi)))
  ;; 活跃分析按它补 ret/bl/svc/尾调用的隐式读写 (liveness.rkt, abi-reads.rkt); 重物化按它查
  ;; 调用会不会写内存 (remat-split.rkt)
  (set! fn (fn-set-info fn 'call-contracts contracts))

  ;; 0.4 .save/.restore 里的虚拟寄存器降成复制 (virtual-saves.rkt; 评审 2 R-19)
  (set! fn (lower-virtual-saves fn))

  ;; 0.5 重物化·重载拆分 (预分配)：把跨调用存活的不变装载拆成使用点重载，
  ;; 消除溢出、让基址指针自然驻留 callee-saved。无候选时原样返回。
  (set! fn (split-remat-loads fn))

  ;; 0.6 溢出槽按 x29 寻址, 只在建帧点与拆帧点之间成立: 跨过边界的值复制一份, 建帧之前、
  ;; 拆帧之后用到的不能溢出 (frame-split.rkt; 评审 2 R-11、U-3/R-10)
  (set! fn (split-across-teardown (split-across-setup fn)))
  (define no-spill-head (setup-head-vregs fn))
  (define no-spill-tail (teardown-tail-vregs fn))
  (define no-spill (append no-spill-head no-spill-tail))

  ;; 本函数一侧的契约: 手写指令不写 fixed 寄存器, 被调方也不改它们 (contract-check.rkt)
  (let ([bad (fixed-register-violations fn abi contracts)])
    (unless (null? bad)
      (error 'run-regalloc-pipeline "~a" (string-join bad "\n"))))
  (define spill-cfg (pipeline-config-spill config))
  (define max-iters (pipeline-config-max-iters config))
  (define debug-level (pipeline-config-debug-level config))
  (define debug? (> debug-level 0))

  ;; fpr-temps: 禁用作 FPR 溢出临时寄存器的 FPR (rewriter.rkt fpr-spill-temps-needed)
  ;; gpr-temps?: 是否已禁用 GPR 溢出临时寄存器 x16/x17 (ABI 本身不禁用时; 评审 1 R5-4)
  ;; pred-temps: 禁用作谓词溢出临时寄存器的谓词寄存器
  (let loop ([current-fn fn] [iter 0] [fpr-temps '()] [gpr-temps? #f] [pred-temps '()])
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
    (define mig (build-interference-graphs
                 current-fn liveness
                 #:abi (abi-ban-pred-regs
                        (abi-ban-fpr-regs (if gpr-temps? (abi-ban-gpr-regs abi '(16 17)) abi)
                                          fpr-temps)
                        pred-temps)))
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
    ;; 计算循环感知溢出代价
    (define cost-map
      (for/fold ([m (compute-spill-cost-map current-fn)]) ([r (in-list no-spill)])
        (reg-om-set m r +inf.0)))
    ;; clobber-aware：跨调用值的实际 clobber 并集 (来自 abi-info-map)
    (define clobber-union-map
      (compute-clobber-union-map current-fn liveness contracts))
    (define multi-result
      (parameterize ([*spill-cost-map* cost-map]
                     [*clobber-union-map* clobber-union-map])
        (allocate-all-registers mig #:abi effective-abi)))
    (define alloc-result (merge-alloc-results multi-result))
    (define spilled (alloc-result-spilled alloc-result))
    (let ([bad (for/list ([r (in-pvector spilled)] #:when (member r no-spill-tail)) (reg-id-id r))])
      (unless (null? bad)
        (error 'run-regalloc-pipeline
               "函数 ~a: 拆帧 (.restore 恢复 x29) 之后寄存器不够, ~a 要溢出, 但帧已拆、没有溢出槽"
               (asm-function-name fn) bad)))
    (let ([bad (for/list ([r (in-pvector spilled)] #:when (member r no-spill-head)) (reg-id-id r))])
      (unless (null? bad)
        (error 'run-regalloc-pipeline
               "函数 ~a: 建帧 (mov fp, sp / .frame) 之前寄存器不够, ~a 要溢出, 但溢出槽按 x29 寻址, 帧还没建"
               (asm-function-name fn) bad)))
    (define current-fn/debug
      (attach-debug-reg-map current-fn alloc-result effective-abi iter))

    (when debug?
      (printf "溢出寄存器: ~a\n" (pvector-length spilled)))

    ;; FPR 溢出要的临时寄存器多于已禁用的: 多禁用几个, 重新着色
    (define fpr-temps-needed
      (if (> (pvector-length spilled) 0) (fpr-spill-temps-needed current-fn alloc-result) 0))
    (define pred-temps-needed
      (if (> (pvector-length spilled) 0) (pred-spill-temps-needed current-fn alloc-result) 0))
    ;; 溢出改写用 x16/x17: GPR 溢出 (含重物化) 经它们装载存回, FPR/z/谓词溢出的越界槽地址
    ;; 与可伸缩区基址也物化在 x16 (rewriter.rkt with-load-addr-gpr; 评审 2 R-6: 原先只看 GPR
    ;; 溢出, omul 一类可分配 x16/x17 的 ABI 只有 FPR 溢出时, 分到 x16 的值被地址覆盖)。
    ;; ABI 允许分配它们时先禁用再着色
    (define gpr-temps-needed?
      (and (not gpr-temps?)
           (> (pvector-length spilled) 0)
           (for/or ([n (in-list '(16 17))])
             (reg-allocatable? (abi-config-gpr effective-abi) n))))

    (cond
      [(and gpr-temps-needed? (spill-allowed? spill-cfg))
       (loop current-fn (add1 iter) fpr-temps #t pred-temps)]
      [(and (> pred-temps-needed (length pred-temps)) (spill-allowed? spill-cfg))
       (define pool (pred-spill-temp-pool current-fn))
       (when (< (length pool) pred-temps-needed)
         (error 'run-regalloc-pipeline
                "函数 ~a 的谓词溢出要 ~a 个临时寄存器, p0-p7 里本函数没直接写出的只有 ~a 个"
                (asm-function-name current-fn) pred-temps-needed (length pool)))
       (loop current-fn (add1 iter) fpr-temps gpr-temps? (take pool pred-temps-needed))]
      [(and (> fpr-temps-needed (length fpr-temps)) (spill-allowed? spill-cfg))
       (define pool (fpr-spill-temp-pool current-fn))
       (when (< (length pool) fpr-temps-needed)
         (error 'run-regalloc-pipeline
                "函数 ~a 的 FPR 溢出要 ~a 个临时寄存器, v16-v31 里本函数没直接写出的只有 ~a 个"
                (asm-function-name current-fn) fpr-temps-needed (length pool)))
       (loop current-fn (add1 iter) (take pool fpr-temps-needed) gpr-temps? pred-temps)]
      ;; 有溢出
      [(> (pvector-length spilled) 0)
       (cond
         ;; 不允许溢出 - 返回错误
         [(not (spill-allowed? spill-cfg))
          (pipeline-result current-fn/debug liveness mig alloc-result multi-result
                           (pvector-empty) 0 iter
                           (list (format "分配失败：需要溢出 ~a 个寄存器，但溢出被禁止"
                                         (pvector-length spilled))))]
         ;; 允许溢出 - 重写并重新分配
         [else
          (define rewritten-fn (rewrite-function current-fn/debug alloc-result
                                                  #:abi effective-abi
                                                  #:call-contracts contracts
                                                  #:fpr-temps fpr-temps
                                                  #:pred-temps pred-temps))
          (loop rewritten-fn (add1 iter) fpr-temps gpr-temps? pred-temps)])]

      ;; 无溢出 - 完成
      [else
       ;; 4. 重写虚拟寄存器为物理寄存器
       (define rewritten-fn (rewrite-function current-fn/debug alloc-result
                                               #:abi effective-abi
                                               #:call-contracts contracts
                                               #:fpr-temps fpr-temps
                                               #:pred-temps pred-temps))

       ;; 5. 处理 save!/load! 指令
       (define sl-context (analyze-save-load rewritten-fn alloc-result
                                              #:abi effective-abi
                                              #:contract-abi abi
                                              #:call-contracts contracts))

       ;; 检查是否有 save!/load! (只存 z/谓词时定长区为 0, 可伸缩区不为 0; 原先只看
       ;; 定长区, .save p8 整个被丢掉)
       (define has-save-load?
         (or (> (save-load-context-total-stack-size sl-context) 0)
             (> (save-load-context-sve-stack-slots sl-context) 0)))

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

       (define spill-slots (compute-spill-slots spilled))
       (define save-load-size (save-load-context-total-stack-size sl-context))
       (define frame-size (+ (compute-frame-size spill-slots) save-load-size))

       ;; 收集错误
       (define all-errors (save-load-context-errors sl-context))

       (pipeline-result final-fn liveness mig alloc-result multi-result
                        spill-slots frame-size iter
                        all-errors)])))

;; ============================================================
;; 循环感知溢出代价计算
;; ============================================================

;; 计算每个寄存器变量的溢出代价
;; cost(v) = Σ (每个 use/def 点所在 block 的 10^loop_depth)
;; 返回 reg-om[reg-id -> number]
(define (compute-spill-cost-map fn)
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
    (reg-om-set m rid cost)))

;; 从 ugraph 模块获取顶点数
(require racket/graph)
