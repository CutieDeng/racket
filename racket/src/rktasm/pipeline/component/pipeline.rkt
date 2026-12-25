#lang racket

;; ============================================================
;; pipeline/component/pipeline.rkt - 代码变换流水线
;; ============================================================

(require "../util/pipeline.rkt")   ; 纯定义 (P2b)
(require "../util/regalloc/types.rkt"
         "../util/regalloc/spill-registers.rkt"
         "../util/regalloc/liveness.rkt"
         "../util/regalloc/interference.rkt"
         "../util/regalloc/allocator.rkt"
         "../util/regalloc/zero-ext.rkt"
         "../util/regalloc/rewriter.rkt"
         "../util/regalloc/abi.rkt"
         "../util/regalloc/spill-config.rkt"
         "../util/regalloc/save-load.rkt"
         (only-in "../util/regalloc/frame-lower.rkt" lower-frame-locals lower-frame-spills)
         (only-in "../util/regalloc/frame-lift.rkt" frame-annotate)
         (only-in "../util/regalloc/call-clobbers.rkt" make-call-contracts contract-of)
         (only-in "../util/regalloc/callee-saved.rkt" spill-temp-clobbers)
         "../util/regalloc/contract-check.rkt"
         (only-in racket/string string-join)
         (only-in "../util/regalloc/abi-infer.rkt" function-abi-info-declared-abi)
         "../util/regalloc/loop-analysis.rkt"
         "../util/regalloc/remat-split.rkt"
         "../util/regalloc/frame-split.rkt"
         "../util/regalloc/virtual-saves.rkt"
         (only-in "../util/regalloc/exclusive-window.rkt" window-unspillable window-memory-accesses)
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

;; section: 节配置 (pipeline-pipeline-config); abi-info-map: 假溢出分析用的 ABI 信息
(define (run-regalloc-pipeline fn0 config section
                                #:abi-info-map [abi-info-map #f])
  ;; 栈帧分析 (frame-lift.rkt): 汇编器主流程在内联展开之后做过 (函数信息 'frame 记着方式), 认不出的
  ;; sp、x29 写法在那里是错误。直接调分配管线的 (benchmark/gen-asm.rkt、单元测试) 没做过, 在这里
  ;; 补做: 认得出就用它的结果; 认不出不在这里报 (这些调用方原先就不检查), 函数照旧分配, 只是
  ;; 要溢出到栈时溢出重写会因为没有建帧深度而报错
  ;; 「做过」记在 'frame-analysed (不看 'frame: 它也是源码里 frame= 属性的值)
  (define fn
    (let* ([attr (fn-get-info fn0 'frame #f)]
           [mode (cond [(symbol? attr) (string->symbol (string-downcase (symbol->string attr)))]
                       [(string? attr) (string->symbol (string-downcase attr))]
                       [else 'auto])])
      (cond
        [(fn-get-info fn0 'frame-analysed #f) fn0]
        ;; 已经溢出重写过的 (直接调 rewrite-function 再交给管线的调用方): 它溢出到栈时用的就是
        ;; 栈帧分析的结果, 不能再分析一次 —— 预留溢出区的 sub sp 已在代码里, 重算的建帧深度会
        ;; 多出溢出区的大小, 槽偏移跟着多加一份
        [(or (fn-get-info fn0 'fp-spill-layout #f) (fn-get-info fn0 'fp-spill-reserved #f)) fn0]
        [(eq? mode 'raw) (fn-set-info (fn-set-info fn0 'frame 'raw) 'frame-analysed #t)]
        [else
         (define-values (fn* problems _n) (frame-annotate fn0 #:mode (if (eq? mode 'strict) 'strict 'auto)))
         (if (null? problems)
             (fn-set-info (fn-set-info fn* 'frame mode) 'frame-analysed #t)
             fn0)])))
  ;; 0. 前端语义验证
  (validate-function fn (pipeline-pipeline-config-semantic-checks section))
  ;; 分配前 LDXR..STXR 独占窗口里的访存条数 (用户自己写的); 分配后不得增加 (含重物化拆分
  ;; 插的重载; v9.3-dev 39ef196204, 基线在拆分之前取)
  (define window-accesses (window-memory-accesses fn))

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
  (when (pipeline-pipeline-config-remat-split? section)
    (set! fn (split-remat-loads fn)))

  ;; 0.6 溢出槽按 x29 寻址, 只在建帧点与拆帧点之间成立: 跨过边界的值复制一份, 建帧之前、
  ;; 拆帧之后用到的不能溢出 (frame-split.rkt; 评审 2 R-11、U-3/R-10)
  (set! fn (split-across-teardown (split-across-setup fn)))
  (define no-spill-head (setup-head-vregs fn))
  (define no-spill-tail (teardown-tail-vregs fn))
  (define no-spill (append no-spill-head no-spill-tail))
  ;; LDXR..STXR 独占窗口里引用的不能溢出 (装载/存回会落进窗口; ARM ARM B2.9.5, v9.3-dev
  ;; 39ef196204): 寄存器 -> 原因
  (define no-spill-window (window-unspillable fn))

  ;; 本函数一侧的契约: 手写指令不写 fixed 寄存器, 被调方也不改它们 (contract-check.rkt)
  (let ([bad (fixed-register-violations fn abi contracts)])
    (unless (null? bad)
      (error 'run-regalloc-pipeline "~a" (string-join bad "\n"))))
  ;; 尾调用的被调方保住本函数要保住的; 比平台多承诺的寄存器有 .save (contract-check.rkt)。
  ;; 调用约定副本的函数体是按原函数的契约写的, 多承诺的按原函数的算
  (let ([bad (append (tail-call-violations fn abi contracts #:falls-into (fn-get-info fn 'falls-into #f))
                     (indirect-call-violations fn contracts)
                     (extra-promise-violations fn abi
                                               (contract-of contracts (fn-get-info fn 'ipa-callconv-origin #f))
                                               contracts))])
    (unless (null? bad)
      (error 'run-regalloc-pipeline "~a" (string-join bad "\n"))))
  ;; 上下文字段绑在 x16/x17、跨过到本文件之外的调用 (contract-check.rkt; 复审 r16 C3)
  (let ([bad (veneer-field-violations fn contracts)])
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
                        (abi-ban-fpr-regs (if gpr-temps? (abi-ban-gpr-regs abi gpr-spill-temps) abi)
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
      (for/fold ([m (for/fold ([m (compute-spill-cost-map current-fn)]) ([r (in-list no-spill)])
                      (reg-om-set m r +inf.0))])
                ([kv (in-reg-om no-spill-window)])
        (reg-om-set m (car kv) +inf.0)))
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
    (for ([r (in-pvector spilled)])
      (define why (reg-om-ref no-spill-window r #f))
      (when why
        (error 'run-regalloc-pipeline "函数 ~a: 寄存器不够, ~a 要溢出, 但~a"
               (asm-function-name fn) (reg-id-id r) why)))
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
           (for/or ([n (in-list gpr-spill-temps)])
             (reg-allocatable? (abi-config-gpr effective-abi) n))))

    (cond
      [(and gpr-temps-needed? (spill-allowed? spill-cfg))
       (loop current-fn (add1 iter) fpr-temps #t pred-temps)]
      [(and (> pred-temps-needed (length pred-temps)) (spill-allowed? spill-cfg))
       (define pool (pred-spill-temp-pool current-fn abi))
       (when (< (length pool) pred-temps-needed)
         (error 'run-regalloc-pipeline
                "函数 ~a 的谓词溢出要 ~a 个临时寄存器, p0-p7 里本函数没直接写出的只有 ~a 个 (没有 .save all 时契约要保住的不算)"
                (asm-function-name current-fn) pred-temps-needed (length pool)))
       (loop current-fn (add1 iter) fpr-temps gpr-temps? (take pool pred-temps-needed))]
      [(and (> fpr-temps-needed (length fpr-temps)) (spill-allowed? spill-cfg))
       (define pool (fpr-spill-temp-pool current-fn abi))
       (when (< (length pool) fpr-temps-needed)
         (error 'run-regalloc-pipeline
                "函数 ~a 的 FPR 溢出要 ~a 个临时寄存器, v16-v31 里本函数没直接写出的只有 ~a 个 (没有 .save all 时契约要保住的不算)"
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
                                                  #:contract-abi abi
                                                  #:fpr-temps fpr-temps
                                                  #:pred-temps pred-temps))
          (loop rewritten-fn (add1 iter) fpr-temps gpr-temps? pred-temps)])]

      ;; 无溢出 - 完成
      [else
       ;; 4. 重写虚拟寄存器为物理寄存器; 删高 32 位已为零的 mov wN, wN (zero-ext.rkt)
       (define rewritten-fn
         (eliminate-redundant-zero-extensions
          (rewrite-function current-fn/debug alloc-result
                            #:abi effective-abi
                            #:call-contracts contracts
                            #:contract-abi abi
                            #:fpr-temps fpr-temps
                            #:pred-temps pred-temps)))

       ;; 4.5 溢出代码写的 x16/x17 契约要保住时须由 .save 存 (callee-saved.rkt; 评审 3 R-8)
       (let ([bad (spill-temp-clobbers fn rewritten-fn abi)])
         (unless (null? bad)
           (error 'run-regalloc-pipeline
                  "函数 ~a: 溢出代码用 ~a 作临时寄存器, 契约要保住它们; 写 .save all 或在 .save 列表里列出"
                  (asm-function-name fn) (string-join bad ", "))))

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

       ;; 局部槽引用 (local.名字) 换成 x29 的偏移: 要保存区的大小, 在展开之前 (.frame 指示还在)
       ;; 入口预留的溢出区: 槽与指向调用方区域的引用换成最终的偏移 (同样要保存区的大小)
       (define lowered-fn (lower-frame-spills (lower-frame-locals rewritten-fn sl-context) sl-context))

       ;; 有上下文字段的文件: 留下分配之后、展开 .save/.restore 之前的函数, 全部函数分配完之后按它
       ;; 查字段的值 (用它的流动分析已去掉, 见 docs/abi-contract.md 第 9 节)
       (define (with-allocated-function f)
         (if (or (pair? (fn-get-info fn 'file-context-regs '())) (pair? (fn-get-info fn 'context-regs '())))
             (fn-set-info f 'allocated-function rewritten-fn)
             f))

       (define final-fn
         (with-allocated-function
          (if has-save-load?
             ;; 降低可以把一条指令变成几条 (函数里有 z、谓词时溢出槽的地址多出 addvl), 语句的下标随之
             ;; 变了; 展开按下标查每个 .save/.restore 的寄存器表, 所以对降低后的函数重新分析一次
             ;; (大小不变, 只是位置)
             (expand-save-load lowered-fn
                               (if (eq? lowered-fn rewritten-fn)
                                   sl-context
                                   (analyze-save-load lowered-fn alloc-result
                                                      #:abi effective-abi
                                                      #:contract-abi abi
                                                      #:call-contracts contracts)))
             lowered-fn)))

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
       ;; 报告的定长栈帧 = 保存区 + 各轮预留的溢出区 (rewriter.rkt 记在 'fp-spill-reserved)。
       ;; 评审 2 S-7: 原先只取最后一轮的溢出槽, 分配成功时它为空, 报出的只有保存区
       (define spill-reserved (or (fn-get-info rewritten-fn 'fp-spill-reserved #f) 0))
       (define frame-size (+ (compute-frame-size spill-slots) spill-reserved save-load-size))

       ;; 独占窗口里不得多出访存 (溢出代码、借寄存器的 push/pop、save!/load! 展开)
       (define window-accesses* (window-memory-accesses final-fn))
       (when (> window-accesses* window-accesses)
         (error 'run-regalloc-pipeline "函数 ~a: 寄存器分配往 LDXR..STXR 独占窗口里加了 ~a 条访存"
                (asm-function-name fn) (- window-accesses* window-accesses)))

       ;; 收集错误
       (define all-errors (save-load-context-errors sl-context))

       (pipeline-result final-fn liveness mig alloc-result multi-result
                        spill-slots frame-size iter
                        all-errors)])))

;; ============================================================
;; 循环感知溢出代价计算
;; ============================================================

;; 从 ugraph 模块获取顶点数
(require racket/graph)

;; 接口的实现 (docs/system-design.md §2.2; driver/wiring.rkt 组装)
(define (make-pipeline-pipeline-implementation section)
  (pipeline-pipeline-impl
   (lambda (fn config abi-info-map)
     (run-regalloc-pipeline fn config section #:abi-info-map abi-info-map))))
