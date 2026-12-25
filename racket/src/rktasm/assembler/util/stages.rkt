#lang racket/base

;; assembler/util/stages.rkt - 汇编各阶段的计算 (纯: 返回结果与错误, 不打印、不退出、
;; 不读写文件; 读入、打印与写出在 assembler/component/assemble.rkt)
;;
;;   解析结果 → 校验错误、函数外指令 (parse-stage-of)
;;   .context 替换 (apply-context-stage)
;;   CFG 与检查: save!/load!、标签引用、符号名、写 sp、public ABI、pedantic (check-cfg)
;;   IPA 调用约定克隆 (plan-ipa-callconv) → 调度选择、inline 展开、无定义虚拟寄存器关卡、
;;   ABI 推断 (prepare-allocation) → 逐函数分配 (allocate-functions)
;;   汇编文本 (emit-text)
;;
;; 别的组件 (校验、调度、ABI 推断、分配流水线、输出) 经接口调用, 实现来自当前系统
;; (docs/system-design.md);
;; ABI 配置文件由 abi-config 组件经其接口装载 (load-abi-config、get-abi-by-name), 本文件自身
;; 不碰文件。

(require "options.rkt"
         "diagnostics.rkt"
         "../../parser/util/frontend.rkt"
         "../../parser/util/ast.rkt"
         "../../semantic/util/control-flow.rkt"
         "../../semantic/util/inline.rkt"
         "../../semantic/util/apply-contexts.rkt"
         "../../semantic/util/ipa-callconv.rkt"
         "../../semantic/util/public-abi.rkt"
         (only-in "../../semantic/util/memory-effects.rkt" memory-write-summaries)
         (only-in "../../parser/util/sections.rkt" text-section-name?)
         (only-in "../../parser/util/gnu-writer.rkt" ins->text)
         (only-in "../../grammar/util/reference.rkt" reference-inst-word reference-candidate-mnemonic?)
         (only-in "../../semantic/util/symbol-refs.rkt" function-symbol-refs statement-symbol-refs
                  function-address-refs statement-address-refs)
         (only-in "../../semantic/util/unreachable-blocks.rkt" cfg-drop-unreachable-blocks fn-entry-reachable-keys
                  fn-address-taken-reachable-keys)
         (only-in "../../pipeline/util/regalloc/liveness.rkt" analyze-liveness fn-liveness-index-reg get-live-in)
         (only-in "../../pipeline/util/regalloc/types.rkt" reg-id-virtual? reg-id-id)
         (only-in racket/intbits in-intbits)
         (only-in "../../pipeline/util/regalloc/call-clobbers.rkt"
                  make-call-contracts abi-arg-pairs abi-return-pairs direct-call-target call-contracts-context-writes
                  contract-of)
         (only-in "../../pipeline/util/regalloc/context-flow.rkt" context-flow-findings)
         (only-in "../../semantic/util/use-def.rkt"
                  extract-use-def use-def-flat-defs use-def-flat-uses reg-ref-id reg-ref-kind)
         (only-in "../../pipeline/util/regalloc/contract-check.rkt"
                  tail-call-violations extra-promise-violations extra-promise-hand-restored
                  fixed-register-violations lost-callee-saved)
         (only-in "../../semantic/util/branch-info.rkt" call-instruction?)
         (only-in "../../pipeline/util/regalloc/return-address.rkt" lost-returns lost-return-certain?)
         (only-in "../../semantic/util/tail-call-outs.rkt" discarded-outs missing-tail-call-outs)
         "../../semantic/util/save-verify.rkt"
         "../../pipeline/util/pipeline.rkt"
         "../../pipeline/util/schedule.rkt"
         "../../pipeline/util/regalloc/abi.rkt"
         "../../pipeline/util/regalloc/abi-config.rkt"
         "../../pipeline/util/regalloc/abi-infer.rkt"
         "../../pipeline/util/regalloc/allocator.rkt"
         "../../pipeline/util/regalloc/spill-config.rkt"
         (only-in "../../pipeline/util/regalloc/frame-lift.rkt" frame-annotate frame-problem-statement frame-problem-reason)
         (only-in "../../pipeline/util/regalloc/frame-lower.rkt" function-local-refs?)
         "../../codegen/util/emit.rkt"
         "../../codegen/util/debug-reg-map.rkt"
         racket/match
         (only-in racket/list partition remove-duplicates)
         racket/set
         racket/string
         racket/pvector
         racket/intmap)

(provide (struct-out parse-stage-result)
         (struct-out cfg-stage-result)
         (struct-out allocation-plan)
         (struct-out regalloc-stage-result)
         (struct-out emit-stage-result)
         parse-stage-of
         merge-parse-stage-results
         no-input-parse-stage-result
         check-instructions-outside-function
         apply-context-stage
         cfg-functions
         check-cfg
         resolve-function-abi
         plan-ipa-callconv
         schedule-cfg
         prepare-allocation
         allocate-functions
         regalloc-stage-of
         emit-text)

;; ============================================================
;; 阶段 1: 解析
;; ============================================================

(struct parse-stage-result
  (items          ; (listof ast-node) - 成功解析的指令/directive
   errors         ; pvector of string - 错误消息
   raw-results)   ; parse-results (单文件) | (listof parse-stage-result) (多文件)
  #:transparent)

;; results: parse-file 的 parse-results
(define (parse-stage-of results input-file opts)
  (define items
    (for/list ([r (in-list (parse-results-items results))]
               #:when (parse-result-instruction r))
      (parse-result-instruction r)))

  (define validation-errors
    (for/fold ([errs (pvector-empty)])
              ([r (in-list (parse-results-items results))]
               #:when (not (parse-result-ok? r)))
      (pvector-cons-right errs (format-validation-error r (as-options-show-hints? opts)))))

  ;; 检查函数外指令
  (define outside-function-errors
    (if (as-options-check-outside-function? opts)
        (check-instructions-outside-function items input-file)
        (pvector-empty)))

  (parse-stage-result items
                      (pvector-append validation-errors outside-function-errors)
                      results))

(define (merge-parse-stage-results results)
  (parse-stage-result
   (apply append (map parse-stage-result-items results))
   (for/fold ([errs (pvector-empty)])
             ([r (in-list results)])
     (pvector-append errs (parse-stage-result-errors r)))
   results))

(define no-input-parse-stage-result
  (parse-stage-result '()
                      (pvector-cons-right (pvector-empty) "未提供输入文件")
                      '()))

;; 函数外的指令 -> pvector of 错误消息
;; 标号开始的函数换到另一个代码段时结束 (gnu-parser switch-to-text-section; 评审 3 F-14), 其后
;; 函数外的指令多半是同一函数拆到两个代码段 (GCC 的 .cold 一类), 报错时说明。
;; switched-out: 换代码段时结束的函数 (名字 . 段项) | #f; prev: 上一项
(define (check-instructions-outside-function items source)
  (for/fold ([errors (pvector-empty)]
             [in-function? #f]
             [current-name #f]
             [switched-out #f]
             [prev #f]
             #:result errors)
            ([item (in-list items)])
    (cond
      ;; 函数开始
      [(and (ast-directive? item)
            (eq? (ast-directive-kind item) 'function))
       (values errors #t (ast-directive-name item) #f item)]
      ;; 函数结束
      [(and (ast-directive? item)
            (eq? (ast-directive-kind item) 'end-function))
       (values errors #f current-name switched-out item)]
      ;; 紧跟函数结束、同一行的代码段项: 函数在换段时结束
      [(and (ast-directive? item) (eq? (ast-directive-kind item) 'section)
            (ast-directive? prev) (eq? (ast-directive-kind prev) 'end-function)
            (equal? (srcloc-line (ast-srcloc prev)) (srcloc-line (ast-srcloc item)))
            (text-section-name? (ast-directive-name item)))
       (values errors in-function? current-name (cons current-name item) item)]
      ;; 非函数内的指令
      [(and (ast-ins? item) (not in-function?))
       (values (pvector-cons-right errors (format-outside-function-error item switched-out))
               in-function? current-name switched-out item)]
      [else (values errors in-function? current-name switched-out item)])))

;; 阶段 1.5: .context —— 命名上下文虚拟寄存器 → 物理寄存器替换。在 CFG/regalloc 之前,
;; 剥离 .context 声明并对 import 上下文的函数完成替换。-> (values items 错误 pvector)
(define (apply-context-stage items)
  (define-values (context-items context-error-list)
    (apply-contexts items))
  (values context-items
          (for/fold ([pv (pvector-empty)]) ([e (in-list context-error-list)])
            (pvector-cons-right pv e))))

;; ============================================================
;; 阶段 2: CFG
;; ============================================================

(struct cfg-stage-result
  (cfg            ; control-flow-graph
   functions      ; (listof asm-function)
   errors)        ; pvector of string
  #:transparent)

(define (cfg-functions cfg)
  (for/list ([i (in-range (cfg-function-count cfg))])
    (cfg-get-function cfg i)))

;; CFG 上的检查 -> (values 错误 pvector, 警告 (listof string))
;; 警告是 --warn-sp-writes (默认) 下的写 sp 诊断; --forbid-sp-writes 下它们是错误
(define (check-cfg cfg functions opts)
  (define show-hints? (as-options-show-hints? opts))
  (define sp-write-policy (as-options-sp-write-policy opts))

  ;; 可选: 验证 save!/load!
  (define sv-errors
    (if (as-options-verify-save-load? opts)
        (for/fold ([errs (pvector-empty)])
                  ([fn (in-list functions)])
          (define info (verify-save-load fn))
          (for/fold ([e errs])
                    ([err (in-list (save-load-errors info))])
            (pvector-cons-right e err)))
        (pvector-empty)))

  ;; 可选: 验证标签引用
  (define lr-errors
    (if (as-options-verify-label-refs? opts)
        (for/fold ([errs (pvector-empty)])
                  ([fn (in-list functions)])
          (pvector-append errs (verify-label-references fn cfg)))
        (pvector-empty)))

  ;; 可选: 验证符号名合法性
  (define sn-errors
    (if (as-options-verify-symbol-names? opts)
        (for/fold ([errs (pvector-empty)])
                  ([fn (in-list functions)])
          (pvector-append errs (verify-symbol-names fn)))
        (pvector-empty)))

  ;; 默认警告源码层直接写 sp；严格模式下作为 CFG 错误。
  (define sp-write-findings
    (case sp-write-policy
      [(allow) (pvector-empty)]
      [else
       (for/fold ([errs (pvector-empty)])
                 ([fn (in-list functions)])
         (pvector-append errs (verify-sp-write-discipline fn)))]))

  (define label-ref-error-msgs
    (for/fold ([msgs (pvector-empty)])
              ([err (in-pvector lr-errors)])
      (pvector-cons-right msgs (format-label-ref-error err show-hints?))))

  (define symbol-name-error-msgs
    (for/fold ([msgs (pvector-empty)])
              ([err (in-pvector sn-errors)])
      (pvector-cons-right msgs (format-symbol-name-error err show-hints?))))

  (define sp-write-msgs
    (for/fold ([msgs (pvector-empty)])
              ([err (in-pvector sp-write-findings)])
      (pvector-cons-right msgs (format-sp-write-error err))))

  ;; Public ABI profile checks
  (define public-abi-msgs
    (for/fold ([msgs (pvector-empty)])
              ([err (in-list (check-public-abi-profiles cfg))])
      (pvector-cons-right msgs (format-public-abi-error err))))

  ;; Pedantic: 检查线性 fallthrough
  (define pedantic-warnings
    (if (as-options-pedantic? opts)
        (for/fold ([warns (pvector-empty)])
                  ([fn (in-list functions)])
          (define w (check-linear-fallthrough fn))
          (if w
              (pvector-cons-right warns (format-linear-fallthrough-warning w))
              warns))
        (pvector-empty)))

  (define errors (pvector-append sv-errors
                                 (pvector-append label-ref-error-msgs
                                                 (pvector-append symbol-name-error-msgs
                                                                 (pvector-append (if (eq? sp-write-policy 'error)
                                                                                     sp-write-msgs
                                                                                     (pvector-empty))
                                                                                 (pvector-append public-abi-msgs
                                                                                                 pedantic-warnings))))))
  (values errors
          (if (eq? sp-write-policy 'warn)
              (pvector->list sp-write-msgs)
              '())))

;; ============================================================
;; 阶段 3: 寄存器分配
;; ============================================================

;; 解析函数的 ABI 名称 → abi-config
;; 优先使用函数属性 (abi <name>)，其次 --default-abi (参数 default-abi-name)
;; 当 --default-abi 为 auto 时，根据 abi-info-map 自动推断：
;;   无调用 → leaf，有调用 → aapcs64
(define (resolve-function-abi fn [abi-info-map #f])
  (define fn-name (asm-function-name fn))
  (define explicit-abi (fn-get-info fn 'abi #f))
  (define abi-name
    (cond
      ;; 函数显式声明了 ABI → 直接使用
      [explicit-abi explicit-abi]
      ;; --default-abi auto → 自动推断
      [(eq? (default-abi-name) 'auto)
       (if (function-is-leaf? fn)
           'leaf      ; 无 bl/blr → leaf ABI
           'aapcs64)] ; 有调用 → aapcs64
      ;; 其他 --default-abi 值
      [else (default-abi-name)]))
  (cond
    [(not abi-name) #f]
    [else
     (load-abi-config)
     (define abi (get-abi-by-name abi-name))
     (unless abi
       (error 'regalloc
              "函数 '~a' 的 ABI '~a' 未在配置文件中定义" fn-name abi-name))
     abi]))

(define (inline-only-function? fn)
  (fn-get-info fn 'inline-only #f))

(define (function-inline-targets fn)
  (for*/fold ([targets (set)])
             ([kv (in-intmap-pairs (asm-function-blocks fn))]
              [ins (in-pvector (basic-block-instructions (cdr kv)))])
    (match ins
      [(ast-directive 'inline target _ _)
       (if (symbol? target) (set-add targets target) targets)]
      [_ targets])))

(define (cfg-inline-targets cfg)
  (for/fold ([targets (set)])
            ([i (in-range (cfg-function-count cfg))])
    (define fn (cfg-get-function cfg i))
    (if fn
        (set-union targets (function-inline-targets fn))
        targets)))

;; 按符号引用的名字: 只内联的函数之外的函数体与模块级指令里的 (symbol-refs.rkt; 评审 2 F-20:
;; 原先只看 bl, adrp/adr/b/.quad 引用的被内联函数也被省略, 成了未定义符号)
(define (cfg-symbol-refs cfg skip?)
  (for/fold ([refs (for*/set ([st (in-list (cfg-get-info cfg 'module-items '()))]
                              [name (in-list (statement-symbol-refs st))])
                     name)])
            ([i (in-range (cfg-function-count cfg))])
    (define fn (cfg-get-function cfg i))
    (if (and fn (not (skip? fn)))
        (set-union refs (list->set (function-symbol-refs fn)))
        refs)))

(define (omit-inline-selected-function? fn inline-targets referenced)
  (define name (asm-function-name fn))
  (and (set-member? inline-targets name)
       (not (fn-get-info fn 'export #f))
       (not (set-member? referenced name))))

;; 平台契约: 外部符号、间接调用按它
(define (platform-abi-config) (or (get-abi-by-name 'aapcs64) arm64-abi))

;; 取了地址的函数: 函数体或模块级指令里不作直接分支目标的引用 (adr/adrp、.quad 一类)。间接的
;; blr、br 可以到它们 (call-clobbers.rkt call-contracts-indirect-targets)
(define (cfg-address-taken-functions cfg)
  (define fns (cfg-functions cfg))
  (define names (for/seteq ([fn (in-list fns)]) (asm-function-name fn)))
  (define refs
    (for/fold ([refs (for*/seteq ([st (in-list (cfg-get-info cfg 'module-items '()))]
                                  [name (in-list (statement-address-refs st))])
                       name)])
              ([fn (in-list fns)])
      (for/fold ([refs refs]) ([name (in-list (function-address-refs fn))]) (set-add refs name))))
  (sort (for/list ([n (in-set refs)] #:when (set-member? names n)) n) symbol<?))

;; 名字 -> 契约: 构建里的函数取它编译时用的 ABI, .asmp.extern abi= 声明的外部符号取声明的
(define (cfg-abis-by-name cfg)
  (for/fold ([h (for/hasheq ([fn (in-list (cfg-functions cfg))])
                  (values (asm-function-name fn) (or (resolve-function-abi fn) (platform-abi-config))))])
            ([(name abi-name) (in-hash (cfg-get-info cfg 'extern-abi-names (hash)))])
    (define abi (get-abi-by-name abi-name))
    (unless abi
      (error 'regalloc "外部函数 '~a' 指定的 ABI '~a' 未定义" name abi-name))
    (hash-set h name abi)))

;; 不返回的函数: 构建里带 noreturn 属性的, 与 .asmp.extern 声明而构建里没有的
(define (cfg-noreturn-names cfg)
  (define fns (cfg-functions cfg))
  (append (for/list ([fn (in-list fns)] #:when (function-noreturn? fn)) (asm-function-name fn))
          (for/list ([name (in-set (cfg-get-info cfg 'extern-noreturn (set)))]
                     #:unless (cfg-get-function-by-name cfg name))
            name)))

;; --ipa-callconv-candidates 规划的副本里函数体兑现不了新契约的: ((被调函数 . abi) ...)。
;; 在展开之后的副本上查 (contract-check.rkt), 与分配时报错用的是同一组检查。cfg: 做完副本的;
;; planned: 规划的选择。源码的 abi= 提示不在内: 那里是作者要求的, 兑现不了报错
(define (unkept-callconv-plans cfg planned)
  (load-abi-config)
  (define expanded (expand-inline-cfg cfg))
  (define contracts
    (make-call-contracts (cfg-abis-by-name expanded) (platform-abi-config)
                         #:noreturn (cfg-noreturn-names expanded)
                         #:address-taken (cfg-address-taken-functions expanded)))
  (define pairs
    (for/set ([s (in-list planned)]) (cons (callconv-selection-callee s) (callconv-selection-abi-name s))))
  (for/list ([fn (in-list (cfg-functions expanded))]
             #:when (fn-get-info fn 'ipa-callconv-clone? #f)
             [pair (in-value (cons (fn-get-info fn 'ipa-callconv-origin #f) (fn-get-info fn 'abi #f)))]
             #:when (set-member? pairs pair)
             #:unless (let ([abi (contract-of contracts (asm-function-name fn))])
                        (and (null? (tail-call-violations fn abi contracts))
                             (null? (fixed-register-violations fn abi contracts))
                             (null? (extra-promise-violations fn abi (contract-of contracts (car pair)) contracts)))))
    pair))

;; IPA 调用约定克隆: 源码提示 (.callconv) 加上 --ipa-callconv-candidates 的规划
;; -> (values cfg 报告行): 有选择且 (--ipa-callconv-report 或 -v) 时报告行非空
(define (plan-ipa-callconv cfg opts)
  (define candidates (as-options-ipa-callconv-candidate-abis opts))
  (define hinted-selections (collect-callconv-hint-selections cfg))
  (define hinted-edges
    (for/set ([selection (in-list hinted-selections)])
      (cons (callconv-selection-caller selection)
            (callconv-selection-callee selection))))
  (define (unhinted selections)
    (filter (lambda (selection)
              (not (set-member?
                    hinted-edges
                    (cons (callconv-selection-caller selection)
                          (callconv-selection-callee selection)))))
            selections))
  ;; 被调函数的函数体兑现不了的契约 (手写指令、调用、尾调用改写它要保住的寄存器) 去掉再规划
  (define-values (planned-selections* reports)
    (if (null? candidates)
        (values '() '())
        (let loop ([excluded '()])
          (define-values (selections reports)
            (plan-callconv-selections
             cfg
             #:candidate-abis candidates
             #:min-move-savings (as-options-ipa-callconv-min-savings opts)
             #:excluded excluded))
          (define planned (unhinted selections))
          (define unkept
            (if (null? planned)
                '()
                (let-values ([(cfg* _s) (apply-callconv-selections cfg (append hinted-selections planned))])
                  (unkept-callconv-plans cfg* planned))))
          (if (null? unkept)
              (values planned reports)
              (loop (append unkept excluded))))))
  (define reports*
    (filter (lambda (report)
              (not (set-member?
                    hinted-edges
                    (cons (callconv-selection-report-caller report)
                          (callconv-selection-report-callee report)))))
            reports))
  (define selections (append hinted-selections planned-selections*))
  (cond
    [(null? selections) (values cfg '())]
    [else
     (define-values (cfg* _summaries)
       (apply-callconv-selections cfg selections))
     (define report-lines
       (if (or (as-options-ipa-callconv-report? opts)
               (>= (as-options-verbose-level opts) 1))
           (append
            (if (pair? hinted-selections)
                (list (format "  IPA callconv: ~a source hint~a"
                              (length hinted-selections)
                              (if (= (length hinted-selections) 1) "" "s")))
                '())
            (cond
              [(and (null? hinted-selections)
                    (null? reports*)
                    (null? planned-selections*))
               (list "  IPA callconv: no profitable managed .call clones")]
              [else
               (append
                (if (pair? reports*)
                    (list (format "  IPA callconv: ~a planned clone selection~a"
                                  (length reports*)
                                  (if (= (length reports*) 1) "" "s")))
                    '())
                (for/list ([report (in-list reports*)])
                  (format "    ~a" (format-ipa-callconv-report-line report))))]))
           '()))
     (values cfg* report-lines)]))

;; 操作级列表调度：在 .call 降级前，对 cfg 中被"允许"的函数做压力感知列表调度。
;; **默认关闭**（调度器对含复杂控制流/内存的代码仍有依赖建模盲点，见
;; docs/operation-scheduler-spec.md §10 已知问题）。opt-in：
;;   --sched         / ASMP_SCHED=1            → 调度所有函数
;;   --sched-only=…  / ASMP_SCHED_ONLY=fn1,fn2 → 只调度指定函数
;;                                               （推荐：仅经 KAT 验证的内核）
;; (环境变量由 driver/wiring.rkt 的 options-from-environment 读进 as-options)
;; -> (values cfg 临界度 hash[函数名 -> 临界度表])
(define (schedule-cfg cfg opts)
  (define all? (as-options-scheduler-all? opts))
  (define only (as-options-scheduler-only opts))
  (define (scheduled? name) (or all? (set-member? only name)))
  (if (not (or all? (positive? (set-count only))))
      (values cfg (hash))
      (let* ([items (cfg->items cfg)]
             [attrs (collect-function-attrs items)]
             [callee-params
              (for/hash ([(name a) (in-hash attrs)]
                         #:when (and (hash? a) (hash-ref a 'function-params #f)))
                (values name (hash-ref a 'function-params)))]
             [pure-callees (compute-pure-callees (control-flow-graph-functions cfg))])
        (for/fold ([m (control-flow-graph-functions cfg)]
                   [crit-by-name (hash)]
                   #:result (values (struct-copy control-flow-graph cfg [functions m])
                                    crit-by-name))
                  ([kv (in-intmap-pairs (control-flow-graph-functions cfg))])
          (define fn (cdr kv))
          (define name (asm-function-name fn))
          (cond
            [(scheduled? name)
             (define sfn (schedule-function fn callee-params
                                            #:pure-callees pure-callees))
             ;; 关键路径临界度 (供 critical-path-aware 溢出)
             (values (intmap-set m (car kv) sfn)
                     (hash-set crit-by-name name
                               (compute-criticality-map sfn callee-params pure-callees)))]
            [else (values (intmap-set m (car kv) fn) crit-by-name)])))))

;; 分配前的准备
(struct allocation-plan
  (cfg              ; inline 展开后的 cfg
   functions        ; (listof asm-function) - 要分配并输出的函数
   crit-by-name     ; hash[函数名 -> 临界度表]
   abi-info-map     ; hash[fn-name -> function-abi-info]
   abi-errors       ; (listof string) - ABI 推断/验证的警告
   frame-errors     ; (listof string) - 栈帧分析认不出的写法、frame=/spill= 的取值错误
   frame-rejected   ; (setof symbol) - 有上述错误的函数; 不分配、不输出
   call-contracts   ; 被调方契约 (pipeline/util/regalloc/call-clobbers.rkt)
   warnings)        ; (listof string) - 可疑而不是错误的写法
  #:transparent)

;; 本文件里对 fn 的 bl 在链接之后是不是直接到达 fn (不经链接器的 stub; contract-check.rkt 的
;; x16/x17 字段检查用)。导出的弱定义 (export + binding=weak; 输出 Mach-O 的 .weak_definition、
;; ELF 的 .weak, codegen/util/emit.rkt) 不是: 它可以被别的定义取代, 链接成动态库后 bl 经 stub
;; (复审 r17 F8: x16 上的字段被改, top(1) 得 4332979048, 应为 1001)。不导出或 visibility=local
;; 的函数不输出绑定属性, 符号不出目标文件, 直接。
;; 没有算进来的一种: ELF 上导出、默认可见性 (visibility 不是 hidden) 的非弱符号, 在共享库里
;; 不带 -Bsymbolic 链接时同样可以被抢占, bl 经 PLT。按它报错会拒绝 crypto/asm/p256_hand.asm
;; 的 ELF 体 (mixed_add_hw 里 bl jac_double_hw, 两者都导出; 那里字段在调用之后其实不再读,
;; 是活跃分析的保守取法), 所以没有采用; 见 docs/abi-contract.md 第 6 节 "没有覆盖"
(define (direct-bound-function? fn)
  (not (and (fn-get-info fn 'export #f)
            (not (eq? (fn-get-info fn 'visibility #f) 'local))
            (eq? (fn-get-info fn 'binding #f) 'weak))))

;; 经取地址的标号进入的块里活着进入的虚拟寄存器 (复审 r19 G6, r21 H1-H3)。
;; 查的块: 从入口沿控制流图到不了 (图里本函数的 br 已经以取地址的块为后继, 所以本函数的 br
;; 跳得到的块不在其中), 而从某个取地址的标号沿控制流到得了的 (标号的块、紧接其后的表项、
;; 它们的后继; control-flow.rkt fn-address-taken-entry-keys)。这些块只经算出的地址进入
;; (adr + blr 进本函数的表、别的函数里的 br 经数据里的指针跳进来), 控制流图里没有进入它们的
;; 边, 分配器不知道进入时哪个值在哪个寄存器里: 入口上活着的虚拟寄存器没有可靠的值。
;; 不查的: 不是从取地址的标号到得了的死代码 (ret、无条件跳转之后的代码, 内联模板 .return
;; 之后的代码), 函数里有没有 blr 不影响。
;; -> (取地址的标号 虚拟寄存器名 ...) | '()
(define (address-entered-virtual-live-ins fn)
  (define taken (fn-get-info fn 'address-taken-labels '()))
  (cond
    [(null? taken) '()]
    [else
     (define from-entry (fn-entry-reachable-keys fn))
     (define from-taken (fn-address-taken-reachable-keys fn))
     (define keys
       (for/list ([kv (in-intmap-pairs (asm-function-blocks fn))]
                  #:when (and (hash-ref from-taken (car kv) #f) (not (hash-ref from-entry (car kv) #f))))
         (car kv)))
     (cond
       [(null? keys) '()]
       [else
        (define liveness (analyze-liveness fn))
        (define index-reg (fn-liveness-index-reg liveness))
        (define regs
          (remove-duplicates
           (for*/list ([k (in-list keys)]
                       [idx (in-intbits (get-live-in liveness (basic-block-id (fn-get-block fn k))))]
                       [r (in-value (pvector-ref index-reg idx))]
                       #:when (and (reg-id-virtual? r) (symbol? (reg-id-id r))))
             (reg-id-id r))))
        (if (null? regs) '() (cons (car taken) regs))])]))

;; cfg: IPA 之后; functions: cfg 阶段的函数 (形参表还在)
(define (prepare-allocation cfg functions opts)
  ;; 操作级列表调度 (在 .call 降级前，把域乘等 .call 作节点重排以最大化 ILP)
  ;; 并算出各函数的关键路径临界度 (供 critical-path-aware 溢出)
  (define-values (cfg/sched crit-by-name) (schedule-cfg cfg opts))
  ;; 在 CFG 构建后展开 inline 指令，确保 CFG 阶段可见原始 inline
  (define inline-targets (cfg-inline-targets cfg/sched))
  (define cfg/expanded (expand-inline-cfg cfg/sched))
  ;; 从入口到不了、也没有被引用的块在分配之前删掉 (unreachable-blocks.rkt; 独立复审 r11 F2:
  ;; 这些块里用到被溢出的值时报 "溢出的值在帧之外用到", 整个文件不出产物)。输出阶段本来
  ;; 就不输出它们。哪些函数要输出仍按删之前的引用算 (下面的 referenced)
  (define cfg* (cfg-drop-unreachable-blocks cfg/expanded))
  ;; 只内联的函数 (带签名的 .function): 内联展开之后属性不在了, 从展开之前取
  (define inline-only-names
    (for*/set ([i (in-range (cfg-function-count cfg/sched))]
               [f (in-value (cfg-get-function cfg/sched i))]
               #:when (and f (inline-only-function? f)))
      (asm-function-name f)))
  (define functions* (cfg-functions cfg*))
  (define referenced
    (cfg-symbol-refs cfg/expanded (lambda (fn) (set-member? inline-only-names (asm-function-name fn)))))
  ;; 只内联的函数没有调用约定、没有入口与返回的搬移, 没有可调用的实体
  (for ([name (in-set inline-only-names)] #:when (set-member? referenced name))
    (error 'as "~a 是只用于内联的函数 (.inline-function), 没有可调用的入口, 不能按符号引用 (b、bl、adr、adrp、.quad); 要被引用的写成 .function 或 .asmp.function"
           name))
  (define output-functions
    (filter (lambda (fn)
              (and (not (inline-only-function? fn))
                   (not (set-member? inline-only-names (asm-function-name fn)))
                   (not (omit-inline-selected-function? fn inline-targets referenced))))
            functions*))

  ;; 函数末尾落到函数之外: 错误 (control-flow.rkt function-end-fallthrough, docs/abi-contract.md
  ;; "函数的末尾")。在这里查: 内联展开之后末尾的 .inline/.call 已是指令; 只查要输出的函数,
  ;; 只被 .inline 展开的模板 (不输出函数体, 体的末尾就是展开处的出口) 不查。由标号起头的
  ;; 普通函数不查 (多入口的写法靠落入下一个全局标号); noreturn 属性免查; 最后一条是对不返回的
  ;; 函数的调用时不算落出。
  ;; 函数返不返回: 构建里的看它的 noreturn 属性, 构建之外的看 .asmp.extern 的声明
  (define extern-noreturn (cfg-get-info cfg* 'extern-noreturn (set)))
  (define (returns? name)
    (define f (and name (cfg-get-function-by-name cfg* name)))
    (cond [f (if (function-noreturn? f) 'no 'yes)]
          [(set-member? extern-noreturn name) 'no]
          [else 'unknown]))
  (define extern-warnings
    (for/list ([name (in-list (sort (set->list extern-noreturn) symbol<?))]
               #:when (eq? (returns? name) 'yes))
      (format ".asmp.extern ~a noreturn 没有作用: '~a' 定义在本次构建里, 没有 noreturn 属性, 按会返回处理 (给它的 .function / .asmp.function 写 noreturn)" name name)))
  (define (ends-in-noreturn-call? fn e)
    (define target (and (eq? (car e) 'instruction)
                        (call-instruction? (cadr e))
                        (direct-call-target (cadr e))))
    (and target (not (fn-get-id fn target)) (eq? (returns? target) 'no)))
  ;; 报错退出时警告不会打印: 声明不起作用的说明附在错误后面
  (define (fail msgs)
    (error 'as "~a" (string-join (append msgs extern-warnings) "\n")))
  (let ([msgs (for*/list ([fn (in-list output-functions)]
                          [e (in-value (function-end-fallthrough fn))]
                          #:when (and e
                                      (not (fn-get-info fn 'label-function #f))
                                      (not (function-noreturn? fn))
                                      (not (ends-in-noreturn-call? fn e))))
                (format-end-fallthrough-error
                 (asm-function-name fn)
                 (if (caddr e) e (list (car e) (cadr e) (fn-get-info fn 'function-loc #f)))))])
    (unless (null? msgs) (fail msgs)))

  ;; 有 .call (含内联进来的) 的函数返回时 x30 须是调用方的返回地址 (return-address.rkt)。只有手写
  ;; bl 的函数不查: 那里 x30 由写的人自己管
  (define return-address-warnings
    (let*-values ([(found) (for*/list ([fn (in-list output-functions)]
                                       #:when (fn-get-info fn 'managed-call #f)
                                       [p (in-list (lost-returns fn returns?))])
                             (cons (asm-function-name fn) p))]
                  [(errors warnings) (partition (lambda (x) (lost-return-certain? (cdr x))) found)])
      (define (texts xs) (for/list ([x (in-list xs)]) (format-lost-return (car x) (cdr x))))
      (unless (null? errors)
        (fail (texts errors)))
      (texts warnings)))

  ;; 健全性关卡（通用）：拒绝“被用却通篇无定义、又非声明形参”的 GPR 虚拟寄存器
  ;; （无值来源 → 分配器静默错分配 → 运行时段错误）。在此点执行的两个理由：
  ;; ① post-inline —— `.inline`/`.call` 已展开成真指令，被内联体提供的定义此刻全部
  ;;    可见（如 deflate 的 best_len），故对所有函数精确、无需按 .context 收窄作用域；
  ;; ② 声明形参 —— 用 cfg 阶段捕获的 `functions`（function-params 未被 callconv 消费）
  ;;    建 {函数名→形参符号} 侧表，post-inline 函数按名查表排除(如 c-public out: 形参)。
  (define param-syms-by-name
    (for/hash ([fn (in-list functions)])
      (values (asm-function-name fn) (declared-param-reg-symbols fn))))
  (for ([fn (in-list output-functions)])
    (check-no-undefined-gpr-virtuals
     fn (hash-ref param-syms-by-name (asm-function-name fn) (set))))

  ;; 经取地址的标号进入的块的入口上不能有活着的虚拟寄存器 (复审 r19 G6, r21 H1-H3)
  (for ([fn (in-list output-functions)])
    (define bad (address-entered-virtual-live-ins fn))
    (unless (null? bad)
      (error 'as "函数 ~a 里有只经取了地址的标号进入的代码 (标号 ~a 一类被 adr 或数据引用; 进入的方式是算出地址的调用, 或从别处的跳转), 这段代码的入口上虚拟寄存器 ~a 是活的: 控制流图里没有进入它的边, 分配器不知道那里哪个值在哪个寄存器里。这种代码里用物理寄存器或上下文字段, 不要用在别处定义的虚拟寄存器"
             (asm-function-name fn) (car bad)
             (string-join (map symbol->string (cdr bad)) ", "))))

  ;; 预加载 ABI 配置
  (load-abi-config)

  ;; 推断所有函数的 ABI（用于假溢出分析和 ABI 验证）
  (define abi-info-map (infer-all-abis cfg*))

  ;; ABI 推断/验证错误
  (define abi-errors
    (for/fold ([errs '()])
              ([(fn-name info) (in-hash abi-info-map)])
      (append errs (function-abi-info-errors info))))

  ;; 被调方契约 (pipeline/util/regalloc/call-clobbers.rkt, docs/abi-contract.md): 构建里的
  ;; 函数取它编译时用的 ABI; .asmp.extern abi= 声明的外部符号取声明的; 其余平台 AAPCS64
  ;; (评审 2 R-14: 原先未声明的按调用方自己的 ABI 算)
  (define platform-abi (platform-abi-config))
  ;; 有签名 (.function ... (in: ... out: ...)) 的函数: 调用读 in 槽, 返回读 out 槽 (ABI 隐式读,
  ;; 评审 2 U-2/U-5); 没有签名的按契约 ABI 的 args/return (call-clobbers.rkt)
  ;; 签名取自内联展开之前的函数 (展开时降低成入参/出参 move, 函数信息里不再带 'function-params)
  (define pre-inline-fns
    (for/hasheq ([i (in-range (cfg-function-count cfg/sched))])
      (define f (cfg-get-function cfg/sched i))
      (values (asm-function-name f) f)))
  (define (param-slot-pairs fn sel)
    (define f (hash-ref pre-inline-fns (asm-function-name fn) fn))
    (define params (fn-get-info f 'function-params #f))
    (and params
         (for*/list ([slot (in-list (function-param-slots params (fn-get-info f 'function-loc #f)
                                                          (asm-function-info f)))]
                     [r (in-value (sel slot))]
                     #:when (and (ast-reg? r) (exact-integer? (ast-reg-id r))))
           (cons (ast-reg-kind r) (ast-reg-id r)))))
  ;; 上下文字段 (.context 的字段, 绑定到物理 GPR) 是函数族之间传值的寄存器, 签名里不写。
  ;; 原先调用与返回都不读它们: 字段写好之后没有读者, 它与 bl / ret 之间定义的虚拟寄存器可以
  ;; 分到同一个寄存器 (复审 r12 3-B: 字段 hi=x1 写好高半之后被 add x1, x13, #9 覆盖)。
  ;; 这里算每个函数读过、写过的字段 (call-contracts 的 context-reads / context-writes; 用法见
  ;; call-clobbers.rkt): 自己的 = 它 import 的上下文的字段里, 函数体按物理名字读 / 写过的;
  ;; 再沿 bl 与尾调用并上目标函数的 (目标读的字段, 调用本函数时也得已经就位; 目标写的字段,
  ;; 本函数返回时也带着)。没有 import 上下文的函数 (含没有签名的) 不知道它属于哪个族, 按文件里
  ;; 全部上下文的字段算 ('file-context-regs, apply-contexts.rkt): 族内的 .asmp.function 按物理
  ;; 名字写字段寄存器 (复审 r14 R9: 原先这种函数自己的为空, ret 不读它写的 x9, 之后定义的虚拟
  ;; 寄存器分到 x9)。读写按函数体整体算, 不分先后, 是保守取法。
  (define-values (context-field-reads context-field-writes)
    (let ()
      (define names (map asm-function-name functions*))
      (define info
        (for/hasheq ([fn (in-list functions*)])
          (define name (asm-function-name fn))
          (define-values (uses defs targets) (physical-gpr-uses/defs/callees fn))
          (define pre (hash-ref pre-inline-fns name fn))
          ;; 内联进来的函数的字段 (inline.rkt 'inlined-context-regs, 只在展开后的 fn 上) 也算:
          ;; 展开体按物理名字读写它们, 而没有 bl 把被内联者的集合并进来 (评审 m12 第 3 轮)
          (define own-fields (fn-get-info pre 'context-regs '()))
          (values name
                  (vector uses defs targets
                          (if (null? own-fields)
                              (fn-get-info pre 'file-context-regs '())
                              (remove-duplicates
                               (append own-fields
                                       (fn-get-info fn 'inlined-context-regs '()))))))))
      (define (own name sel)
        (define v (hash-ref info name))
        (for/set ([n (in-list (vector-ref v 3))] #:when (set-member? (vector-ref v sel) n)) n))
      (define (closure sel)
        (let loop ([table (for/hasheq ([name (in-list names)]) (values name (own name sel)))])
          (define next
            (for/hasheq ([name (in-list names)])
              (values name
                      (for/fold ([s (hash-ref table name)])
                                ([target (in-list (vector-ref (hash-ref info name) 2))]
                                 #:when (hash-has-key? table target))
                        (set-union s (hash-ref table target))))))
          (if (equal? next table) table (loop next))))
      (define (pairs-table table)
        (for/hasheq ([(name fields) (in-hash table)] #:unless (set-empty? fields))
          (values name (for/list ([n (in-list (sort (set->list fields) <))]) (cons 'x n)))))
      (values (pairs-table (closure 0)) (pairs-table (closure 1)))))
  (define contracts
    (make-call-contracts
     (cfg-abis-by-name cfg*)
     platform-abi
     #:noreturn (cfg-noreturn-names cfg*)
     #:address-taken (cfg-address-taken-functions cfg*)
     #:arg-reads (for*/hasheq ([fn (in-list functions*)]
                               [pairs (in-value (param-slot-pairs fn param-slot-input))]
                               #:when pairs)
                   (values (asm-function-name fn) pairs))
     ;; 没有签名的函数: ABI 的 return 之外, 再加 AAPCS64 可能用来返回值的 x1、v1-v3 中
     ;; (a) 它按物理名字直接写过的 (pipeline.rkt explicit-return-register-defs; 独立复审 r11 F7),
     ;; (b) 是它的 ABI 的参数寄存器的: 入口的值可以原样作为返回值的一部分 (x0:x1 返回的
     ;;     16 字节聚合, 高半是入参 x1), 函数体不写它时 ret 仍读它, 否则虚拟寄存器可以分到它
     #:return-reads (for*/hasheq ([fn (in-list functions*)]
                                  [pairs (in-value
                                          (or (param-slot-pairs fn param-slot-output)
                                              (let* ([abi (or (resolve-function-abi fn abi-info-map) platform-abi)]
                                                     [args (abi-arg-pairs abi)]
                                                     [extra (append (explicit-return-register-defs fn)
                                                                    (for/list ([p (in-list '((x . 1) (v . 1) (v . 2) (v . 3)))]
                                                                               #:when (member p args))
                                                                      p))])
                                                (and (pair? extra)
                                                     (remove-duplicates
                                                      (append (abi-return-pairs abi) extra))))))]
                                  #:when pairs)
                      (values (asm-function-name fn) pairs))
     ;; 被调方会不会写内存 (重物化的依赖检查用; 评审 2 U-9)
     #:memory-writes (memory-write-summaries functions*)
     #:context-reads context-field-reads
     #:context-writes context-field-writes
     #:local-functions (for/list ([fn (in-list functions*)]
                                  #:when (direct-bound-function? fn))
                         (asm-function-name fn))))

  ;; 有出参的函数的尾调用 (semantic/util/tail-call-outs.rkt): 目标不在出参的返回槽返回值是
  ;; 错误; 写了出参而那个值只流到尾调用是警告
  (define tail-call-warnings
    (let ()
      (define (out-pairs name)
        (define f (hash-ref pre-inline-fns name #f))
        (and f (param-slot-pairs f param-slot-output)))
      ;; 目标返回时槽里有没有给调用方的值: 签名的出参, 或它 import 的上下文里它 (含它调用的) 写过
      ;; 的字段。没有 import 上下文的目标写到别的族的字段寄存器不算。契约保住的寄存器也不算: 尾调用
      ;; 不读本函数的返回槽, 先写进去的值可以被分配给虚拟寄存器盖掉。没有签名的目标不知道
      (define (gives? target slot)
        (define given (out-pairs target))
        (define f (hash-ref pre-inline-fns target #f))
        (define own-fields (if f (fn-get-info f 'context-regs '()) '()))
        (define file (register-kind-file (car slot)))
        (or (not given)
            (for/or ([p (in-list given)])
              (and (eq? (register-kind-file (car p)) file) (eqv? (cdr p) (cdr slot))))
            (and (eq? file 'gpr)
                 (memv (cdr slot) own-fields)
                 (assoc-field (cdr slot) (call-contracts-context-writes contracts target)))))
      (define (assoc-field n fields) (for/or ([p (in-list fields)]) (eqv? (cdr p) n)))
      (define errors
        (for*/list ([fn (in-list output-functions)]
                    [outs (in-value (out-pairs (asm-function-name fn)))]
                    #:when (pair? outs)
                    [m (in-list (missing-tail-call-outs fn outs gives? returns?))])
          (format-tail-call-missing-out (asm-function-name fn) (car m) (cadr m) (caddr m))))
      (unless (null? errors) (fail errors))
      (for*/list ([fn (in-list output-functions)]
                  [f (in-value (hash-ref pre-inline-fns (asm-function-name fn) fn))]
                  [formals (in-value (for/list ([p (in-list (or (fn-get-info f 'function-params #f) '()))]
                                                #:when (memq (car p) '(out inout)))
                                       (cadr p)))]
                  #:when (pair? formals)
                  [d (in-list (discarded-outs fn formals returns? (fn-get-info f 'function-loc #f)))])
        (format-discarded-out (asm-function-name fn) d))))

  ;; import 了上下文的函数里与字段同名、类别不同的虚拟寄存器 (字段 f=x9, 函数体写 d.f): 不是字段
  (define field-name-warnings
    (for*/list ([(_name f) (in-hash pre-inline-fns)]
                [fields (in-value (map cdr (fn-get-info f 'context-fields '())))]
                #:when (pair? fields)
                [r (in-list (remove-duplicates
                             (for*/list ([kv (in-intmap-pairs (asm-function-blocks f))]
                                         [st (in-pvector (basic-block-instructions (cdr kv)))]
                                         #:when (ast-ins? st)
                                         [ref (in-list (let ([ud (extract-use-def st)])
                                                         (append (use-def-flat-defs ud) (use-def-flat-uses ud))))]
                                         [id (in-value (reg-ref-id ref))]
                                         #:when (memq id fields))
                               (cons id (reg-ref-kind ref)))))])
      (format-field-name-shadow f (car r) (cdr r))))

  ;; 绑在 x29 的字段: 可疑而不一定错 (context-flow.rkt 不查 x29)
  (define frame-pointer-field-warnings
    (for*/list ([(_name f) (in-hash pre-inline-fns)]
                [p (in-list (fn-get-info f 'context-fields '()))]
                #:when (eqv? (car p) 29))
      (format-frame-pointer-field f (cdr p))))

  ;; 没有 .save 的函数改写了 callee-saved 寄存器而没有读过它: 手工保存也不可能 (contract-check.rkt)
  (define callee-saved-warnings
    (for*/list ([fn (in-list output-functions)]
                [names (in-value (lost-callee-saved fn (contract-of contracts (asm-function-name fn)) contracts))]
                #:when names)
      (format-lost-callee-saved fn names)))
  ;; abi= 比平台多承诺的寄存器, 改写之后从自己的帧里装载回来: 认不出装载的是入口的值 (contract-check.rkt)
  (define hand-restore-warnings
    (for*/list ([fn (in-list output-functions)]
                [names (in-value (extra-promise-hand-restored fn (contract-of contracts (asm-function-name fn))
                                                              (contract-of contracts #f) contracts))]
                #:when names)
      (format-hand-restored-promise fn names)))

  ;; 标号起头的函数在末尾落入源码里的下一个函数, 与尾调用一样由它返回到调用方 (contract-check.rkt)
  (define output-functions/falls-into
    (for/list ([fn (in-list output-functions)]
               [next (in-list (append (if (null? output-functions) '() (cdr output-functions)) '(#f)))])
      (if (and next (fn-get-info fn 'label-function #f) (function-end-fallthrough fn))
          (fn-set-info fn 'falls-into (asm-function-name next))
          fn)))

  ;; 栈帧注记 (docs/frame-ir-design.md 4.3a、4.11): 内联展开之后、分配之前。函数的 frame= 属性
  ;; 覆盖 --frame; auto、strict 下认不出的 sp、x29 写法是错误 (不论这个函数溢出与否), raw 不分析。
  ;; 解析出的方式写回函数信息 ('frame), 分配器据此拒绝 raw 函数溢出到栈
  ;; 属性的取值: 符号或字符串, 不分大小写
  (define (attr-value v)
    (cond [(symbol? v) (string->symbol (string-downcase (symbol->string v)))]
          [(string? v) (string->symbol (string-downcase v))]
          [else v]))
  (define-values (annotated-functions frame-errors frame-rejected)
    (for/fold ([fns '()] [errs '()] [rejected (set)] #:result (values (reverse fns) (reverse errs) rejected))
              ([fn (in-list output-functions/falls-into)])
      (define name (asm-function-name fn))
      (define mode (attr-value (fn-get-info fn 'frame (as-options-frame-mode opts))))
      (define spill (attr-value (fn-get-info fn 'spill 'auto)))
      (define where
        (let ([loc (fn-get-info fn 'function-loc #f)])
          (if (and loc (srcloc-line loc)) (format "~a: " (format-srcloc loc)) "")))
      (define attr-errs
        (append
         (if (memq mode '(auto strict raw))
             '()
             (list (format "~a函数 '~a' 的 frame=~s 不认识; 可选: auto, strict, raw" where name mode)))
         (case spill
           [(auto none) '()]
           [(stack neon) (list (format "~a函数 '~a' 的 spill=~a 尚未实现; 现在可选: auto, none" where name spill))]
           [else (list (format "~a函数 '~a' 的 spill=~s 不认识; 可选: auto, stack, neon, none" where name spill))])))
      (cond
        [(pair? attr-errs) (values (cons fn fns) (append (reverse attr-errs) errs) (set-add rejected name))]
        [(and (eq? mode 'raw) (function-local-refs? fn))
         (values (cons fn fns)
                 (cons (format "~a函数 '~a' 按 frame=raw 处理 (不分析栈帧), 不能用局部槽 (local、local.名字)" where name) errs)
                 (set-add rejected name))]
        [(eq? mode 'raw)
         (values (cons (fn-set-info (fn-set-info (fn-set-info fn 'frame 'raw) 'spill spill) 'frame-analysed #t) fns) errs rejected)]
        [else
         (define-values (fn* problems _count) (frame-annotate fn #:mode mode))
         (values (cons (fn-set-info (fn-set-info (fn-set-info fn* 'frame mode) 'spill spill) 'frame-analysed #t) fns)
                 (for/fold ([errs errs]) ([p (in-list problems)])
                   (cons (format-frame-problem name mode (frame-problem-statement p) (frame-problem-reason p))
                         errs))
                 (if (pair? problems) (set-add rejected name) rejected))])))

  (allocation-plan cfg* annotated-functions crit-by-name abi-info-map abi-errors frame-errors frame-rejected contracts
                   (append extern-warnings return-address-warnings tail-call-warnings
                           callee-saved-warnings hand-restore-warnings field-name-warnings
                           frame-pointer-field-warnings)))

;; 逐函数分配 -> (listof pipeline-result)
(define (allocate-functions plan opts)
  (define abi-info-map (allocation-plan-abi-info-map plan))
  (define crit-by-name (allocation-plan-crit-by-name plan))
  ;; 栈帧分析有错的函数不分配 (错误由 regalloc-stage-of 带出)
  (for/list ([fn (in-list (allocation-plan-functions plan))]
             #:unless (set-member? (allocation-plan-frame-rejected plan) (asm-function-name fn)))
    (define abi (or (resolve-function-abi fn abi-info-map) arm64-abi))
    (define config
      (make-pipeline-config
       #:call-contracts (allocation-plan-call-contracts plan)
       #:abi abi
       ;; --no-spill 或函数的 spill=none
       #:spill (if (and (as-options-allow-spill? opts) (not (eq? (fn-get-info fn 'spill 'auto) 'none)))
                   default-spill-config
                   no-spill-config)
       #:max-iters (as-options-max-regalloc-iters opts)
       #:debug-level (as-options-regalloc-debug opts)))
    ;; 运行 pipeline 并传入 abi-info-map 用于假溢出分析；
    ;; critical-path-aware 溢出用本函数的临界度 (调度阶段算出)
    (parameterize ([*criticality-map* (hash-ref crit-by-name (asm-function-name fn) #f)])
      (run-pipeline-with-abi-info fn config abi-info-map))))

(struct regalloc-stage-result
  (results        ; (listof pipeline-result)
   warnings       ; (listof string) - 分配之后才看得出的可疑写法
   errors         ; pvector of string
   functions      ; (listof asm-function) — inline 展开后的函数
   abi-info-map   ; hash[fn-name -> function-abi-info]
   module-items)  ; (listof ast-directive) - 函数外模块级指令/数据
  #:transparent)

(define (regalloc-stage-of plan results opts)
  (define errors
    (for/fold ([errs (for/pvector ([e (in-list (allocation-plan-frame-errors plan))]) e)])
              ([r (in-list results)])
      (for/fold ([e errs])
                ([err (in-list (pipeline-result-errors r))])
        (pvector-cons-right e err))))
  ;; 上下文字段在函数之间的流动 (context-flow.rkt): 要全部函数的分配结果
  (define-values (field-errors field-warnings)
    (if (pvector-empty? errors)
        (context-flow-findings
         (for*/list ([r (in-list results)]
                     [after (in-value (fn-get-info (pipeline-result-function r) 'allocated-function #f))]
                     #:when after
                     [name (in-value (asm-function-name after))]
                     [before (in-value (for/first ([f (in-list (allocation-plan-functions plan))]
                                                   #:when (eq? (asm-function-name f) name))
                                         f))]
                     #:when before)
           (cons before after))
         (allocation-plan-call-contracts plan)
         (if (eq? (as-options-asm-syntax opts) 'apple)
             '()
             (for/list ([fn (in-list (allocation-plan-functions plan))]
                        #:when (and (fn-get-info fn 'export #f)
                                    (not (memq (fn-get-info fn 'visibility #f) '(hidden local)))))
               (asm-function-name fn))))
        (values '() '())))
  (regalloc-stage-result
   results
   field-warnings
   (for/fold ([errs errors]) ([e (in-list field-errors)]) (pvector-cons-right errs e))
   (allocation-plan-functions plan)
   (allocation-plan-abi-info-map plan)
   (cfg-get-info (allocation-plan-cfg plan) 'module-items '())))

;; ============================================================
;; 阶段 4: 代码生成
;; ============================================================

(struct emit-stage-result
  (assembly       ; string - 汇编输出
   errors)        ; (listof string)
  #:transparent)

;; results: (listof pipeline-result); module-items: 函数外的模块级指令/数据
;; -> (values 汇编文本 错误表); 错误是两个参考汇编器都不认识的指令 (--unknown-instructions)
(define (emit-text results0 module-items opts)
  (define asm-syntax (as-options-asm-syntax opts))
  (define base-config
    (case asm-syntax
      [(apple) apple-emit-config]
      [else default-emit-config]))

  (define config
    (struct-copy emit-config base-config
                 [emit-debug-info? (as-options-emit-debug-lines? opts)]
                 [emit-cfi? (as-options-emit-cfi? opts)]
                 [skip-redundant-mov? (as-options-skip-redundant-mov? opts)]
                 [merge-colocated-labels? (as-options-merge-colocated-labels? opts)]))
  (define comment-prefix
    (case asm-syntax
      [(gnu) "//"]
      [else (string (emit-config-comment-char config))]))

  (define-values (results inst-errors)
    (lower-reference-unknown results0 comment-prefix (as-options-unknown-instructions opts)))

  (define assembly
   (parameterize ([current-emit-config config])
    (call-with-fresh-debug-file-state
     (lambda ()
       (define function-sections
         (for/list ([r (in-list results)])
           (define function-asm (emit-function/result r))
           (if (as-options-emit-debug-reg-map? opts)
               (string-append (format-debug-reg-map/result r comment-prefix)
                              "\n"
                              function-asm)
               function-asm)))
       ;; 数据里引用的函数局部标号写成函数里的输出名 (评审 3 F-10)
       (define module-section
         (parameterize ([current-data-label-owners
                         (data-label-owners (map pipeline-result-function results) module-items)])
           (format-module-items module-items)))
       ;; string-join 只在元素之间放分隔符, 末元素 (.subsections_via_symbols 等)
       ;; 无尾随换行 -> 拼进 C 的 #if/#endif 时会粘成 ".subsections_via_symbols#endif"
       ;; 令汇编器/编译器报 "unterminated conditional directive"。补一个尾随换行,
       ;; 使输出始终以 \n 结束 (POSIX 文本文件惯例)。
       (string-append
        (string-join
         (filter (lambda (section) (not (string=? section "")))
                 (append
                  (list (format "~a Generated by asmp\n~a Syntax: ~a\n\n.text\n"
                                comment-prefix
                                comment-prefix
                                asm-syntax)
                        (emit-debug-text-begin))
                  function-sections
                  (list (emit-debug-text-end)
                        module-section
                        (emit-debug-dwarf-footer)
                        (if (eq? asm-syntax 'apple)
                            ".subsections_via_symbols"
                            ""))))
         "\n\n")
        "\n")))))
  (values assembly inst-errors))

;; 参考汇编器都不认识的指令 (评审 2 V-11; mode 是 --unknown-instructions): 'inst 时换成
;; .inst 0x<指令字> (注释里留原指令), 'error 时报错, 'text 原样; 带标号的写不成 .inst, 也报错。
;; 只看判定表里编码的助记符 (其余指令不再匹配一次)
(define (lower-reference-unknown results comment-prefix mode)
  (define (lower-one st)
    (cond
      [(or (eq? mode 'text)
           (not (ast-ins? st))
           (not (reference-candidate-mnemonic? (ast-ins-mnemonic st))))
       (values st #f)]
      [else
       (define text (with-handlers ([exn:fail? (lambda (e) #f)]) (string-trim (ins->text st ""))))
       (define r (and text (reference-inst-word text)))
       (define (where) (format "~a: ~a" (format-srcloc (ast-srcloc st)) text))
       (match r
         [#f (values st #f)]
         [(cons 'ok w)
          (if (eq? mode 'error)
              (values st (format "~a: 两个参考汇编器 (clang 21、GNU as 2.42) 都不认识 (--unknown-instructions error)" (where)))
              (values (ast-directive 'raw #f
                                     (list (format "    .inst 0x~a ~a ~a"
                                                   (string-pad-hex w) comment-prefix text))
                                     (ast-srcloc st))
                      #f))]
         [(cons 'error msg) (values st (format "~a: ~a" (where) msg))])]))
  (for/fold ([rs '()] [errs '()] #:result (values (reverse rs) (reverse errs)))
            ([r (in-list results)])
    (define fn (pipeline-result-function r))
    (define-values (blocks errs*)
      (for/fold ([blocks (asm-function-blocks fn)] [errs errs])
                ([kv (in-intmap-pairs (asm-function-blocks fn))])
        (define-values (instrs errs2)
          (for/fold ([acc '()] [errs errs] #:result (values (reverse acc) errs))
                    ([st (in-pvector (basic-block-instructions (cdr kv)))])
            (define-values (st* err) (lower-one st))
            (values (cons st* acc) (if err (cons err errs) errs))))
        (values (intmap-set blocks (car kv)
                            (struct-copy basic-block (cdr kv) [instructions (list->pvector instrs)]))
                errs2)))
    (values (cons (struct-copy pipeline-result r [function (struct-copy asm-function fn [blocks blocks])]) rs)
            errs*)))

(define (string-pad-hex w)
  (define h (number->string w 16))
  (string-append (make-string (max 0 (- 8 (string-length h))) #\0) h))

(define (format-module-items module-items)
  (string-join
   (filter (lambda (s) (not (string=? s "")))
           (for/list ([item (in-list module-items)])
             (emit-directive item)))
   "\n"))
