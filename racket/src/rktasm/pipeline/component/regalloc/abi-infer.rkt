#lang racket

(require "../../util/regalloc/abi-infer.rkt")   ; 纯定义 (P2b)

;; ============================================================
;; pipeline/regalloc/abi-infer.rkt - ABI 推断与验证
;; ============================================================
;;
;; 功能：
;; 1. 推断函数的实际 def 集合（哪些寄存器被修改）
;; 2. 验证声明的 ABI 是否被遵守
;; 3. 为假溢出分析提供 ABI 信息
;;
;; 算法：
;; - 构建函数调用图
;; - 识别强连通分量 (SCC)
;; - 按拓扑序对每个 SCC 进行不动点迭代

(require "../../util/regalloc/abi.rkt"
         "../../util/regalloc/abi-config.rkt"
         "../../util/regalloc/types.rkt"
         "../../../semantic/util/control-flow.rkt"
         "../../../semantic/util/use-def.rkt"
         "../../../parser/util/ast.rkt"
         racket/intbits
         racket/pvector
         racket/intmap)

(provide
  ;; 推断结果
  (struct-out inferred-abi)
  (struct-out function-abi-info)
  inferred-abi-empty
  inferred-abi-union

  ;; 主函数 (接口的转发函数, 经当前系统)
  infer-all-abis
  clear-abi-infer-cache!
  make-pipeline-abi-infer-implementation

  ;; 验证
  verify-declared-abi

  ;; 查询
  get-function-abi-info
  function-is-leaf?)

;; 推断的缓存, 每个实例一份 (make-pipeline-abi-infer-implementation)
(struct infer-caches
  (prepared             ; key: cfg (eq?), value: infer-prepared
   fn-local-summary     ; key: 函数规范化指令序列（listof string），value: fn-local-summary
   prepared-structure   ; key: 程序结构签名，value: infer-prepared
   result               ; key: infer-prepared(eq?)，value: hash[result-signature -> abi-info-map]
   next-fn-summary-id)) ; box
(define (make-infer-caches)
  (infer-caches (make-weak-hasheq) (make-hash) (make-hash) (make-weak-hasheq) (box 0)))

(define (clear-abi-infer-cache!* caches)
  (hash-clear! (infer-caches-prepared caches))
  (hash-clear! (infer-caches-fn-local-summary caches))
  (hash-clear! (infer-caches-prepared-structure caches))
  (hash-clear! (infer-caches-result caches))
  (set-box! (infer-caches-next-fn-summary-id caches) 0))

(define (abi-config-signature)
  (define p (abi-config-path))
  (define path (if (path? p) p (string->path p)))
  (define path* (path->string (simplify-path (path->complete-path path))))
  (if (file-exists? path*)
      (list path*
            (file-or-directory-modify-seconds path*)
            (file-size path*))
      (list path* 'missing)))

(define (infer-result-signature)
  (list (default-abi-name) (abi-config-signature)))

(define (intern-fn-local-summary caches summary-key fn)
  (define cached (hash-ref (infer-caches-fn-local-summary caches) summary-key #f))
  (if cached
      cached
      (let-values ([(local-def callees) (collect-local-defs fn)])
        (define sid (unbox (infer-caches-next-fn-summary-id caches)))
        (set-box! (infer-caches-next-fn-summary-id caches) (add1 sid))
        (define summary (fn-local-summary sid local-def callees))
        (hash-set! (infer-caches-fn-local-summary caches) summary-key summary)
        summary)))

(define (prepare-infer-context caches cfg)
  (define cached (hash-ref (infer-caches-prepared caches) cfg #f))
  (if cached
      cached
      (let ()
        ;; 1) 收集函数名、声明 ABI 名、局部摘要（可跨 CFG 复用）
        (define n (cfg-function-count cfg))
        (define names-vec (make-vector n #f))
        (define declared-abi-names-vec (make-vector n #f))
        (define summaries-vec (make-vector n #f))
        (define summary-ids-vec (make-vector n -1))
        (for ([i (in-range n)])
          (define fn (cfg-get-function cfg i))
          (define fn-name (asm-function-name fn))
          (vector-set! names-vec i fn-name)
          (vector-set! declared-abi-names-vec i (fn-get-info fn 'abi #f))
          (define summary-key (function-summary-key fn))
          (define summary (intern-fn-local-summary caches summary-key fn))
          (vector-set! summaries-vec i summary)
          (vector-set! summary-ids-vec i (fn-local-summary-id summary)))

        ;; 2) 尝试按“程序结构签名”复用已准备结果
        (define extern-key (extern-abi-key cfg))
        (define structure-key
          (list
           extern-key
           (for/list ([i (in-range n)])
             (list (vector-ref names-vec i)
                   (vector-ref declared-abi-names-vec i)
                   (vector-ref summary-ids-vec i)))))
        (define structure-cached
          (hash-ref (infer-caches-prepared-structure caches) structure-key #f))
        (if structure-cached
            (begin
              (hash-set! (infer-caches-prepared caches) cfg structure-cached)
              structure-cached)
            (let ()
              ;; 3) 结构缓存 miss：构建完整预处理结果
              (define fn->idx (make-hash))
              (for ([i (in-range n)])
                (hash-set! fn->idx (vector-ref names-vec i) i))

              (define local-defs-vec
                (for/vector ([i (in-range n)])
                  (fn-local-summary-local-def (vector-ref summaries-vec i))))
              (define raw-callees-vec
                (for/vector ([i (in-range n)])
                  (fn-local-summary-callees (vector-ref summaries-vec i))))

              ;; 调用目标预解析（内部函数 -> index，外部函数/unknown 保留 symbol）
              (define callee-refs-vec
                (for/vector ([i (in-range n)])
                  (for/list ([callee (in-list (vector-ref raw-callees-vec i))])
                    (define maybe-idx (hash-ref fn->idx callee #f))
                    (if maybe-idx maybe-idx callee))))

              ;; 构建调用图并求 SCC（仅依赖代码结构）
              (define call-graph (build-call-graph callee-refs-vec))
              (define sccs (find-sccs call-graph))

              (define prepared
                (infer-prepared n
                                names-vec
                                local-defs-vec
                                raw-callees-vec
                                callee-refs-vec
                                declared-abi-names-vec
                                sccs))
              (hash-set! (infer-caches-prepared-structure caches) structure-key prepared)
              (hash-set! (infer-caches-prepared caches) cfg prepared)
              prepared)))))

;; ============================================================
;; 第一遍：收集函数局部 def 和调用关系
;; ============================================================

;; 收集函数自身指令的 def（不包括调用传递的 def）
;; fn : asm-function
;; → (values inferred-abi (listof symbol))
;;   第一个返回值: 函数局部 def 的寄存器集合
;;   第二个返回值: 调用目标函数名列表 (去重)
(define (collect-local-defs fn)
  ;; gd : intbits — 被 def 的 GPR 编号
  ;; fd : intbits — 被 def 的 FPR 编号
  ;; pd : intbits — 被 def 的 Predicate 编号
  ;; cs : (listof symbol) — 调用目标 (逆序，已去重)
  (define seen-callees (make-hash))
  (define-values (gd fd pd cs)
    (for*/fold ([gd intbits-empty]
                [fd intbits-empty]
                [pd intbits-empty]
                [cs '()])
               ([kv (in-intmap-pairs (asm-function-blocks fn))]
                [ins (in-pvector (basic-block-instructions (cdr kv)))]
                #:when (ast-ins? ins))
      (define mnem (ast-ins-mnemonic ins))
      (cond
        ;; bl/blr 调用：收集被调用函数名
        [(memq mnem '(bl blr))
         (define target (get-call-target ins))
         (define callee
           (if (and target (symbol? target))
               target
               ;; 动态调用无法静态解析目标，按未知调用处理
               unknown-call-target))
         (if (hash-ref seen-callees callee #f)
             (values gd fd pd cs)
             (begin
               (hash-set! seen-callees callee #t)
               (values gd fd pd (cons callee cs))))]
        ;; 其他指令：收集 def 的物理寄存器
        [else
         (define use-def (extract-use-def ins))
         (define-values (gd2 fd2 pd2)
           (for/fold ([g gd] [f fd] [p pd])
                     ([ref (in-list (use-def-flat-defs use-def))])
             (define-values (class reg-num) (physical-reg-info ref))
             (if reg-num
                 (case class
                   [(gpr) (values (intbits-set g reg-num) f p)]
                   [(fpr) (values g (intbits-set f reg-num) p)]
                   [(predicate) (values g f (intbits-set p reg-num))]
                   [else (values g f p)])
                 (values g f p))))
         (values gd2 fd2 pd2 cs)])))

  (values (inferred-abi gd fd pd) cs))

;; ============================================================
;; 主函数
;; ============================================================

;; 对 CFG 中的所有函数进行 ABI 推断和验证
;; cfg : cfg (程序 CFG)
;; → hash[fn-name → function-abi-info]
(define (infer-all-abis* caches cfg)
  ;; 1. 复用与 ABI 配置无关的预处理结果（可跨多次推断增量复用）
  (define prepared (prepare-infer-context caches cfg))
  ;; 结果级缓存：同一 prepared + 同一 ABI 配置签名，直接复用最终 abi-map
  (define result-sig (infer-result-signature))
  (define prepared-result-bucket (hash-ref (infer-caches-result caches) prepared #f))
  (define cached-result
    (and prepared-result-bucket
         (hash-ref prepared-result-bucket result-sig #f)))
  (if cached-result
      cached-result
      (let ()
  (define n (infer-prepared-n prepared))
  (define names-vec (infer-prepared-names-vec prepared))
  (define local-defs-vec (infer-prepared-local-defs-vec prepared))
  (define raw-callees-vec (infer-prepared-raw-callees-vec prepared))
  (define callee-refs-vec (infer-prepared-callee-refs-vec prepared))
  (define sccs (infer-prepared-sccs prepared))
  (define declared-abi-names-vec (infer-prepared-declared-abi-names-vec prepared))

  ;; 2. 绑定当前 ABI 配置（每次动态读取，确保配置变化后语义正确）
  (define declared-vec (make-vector n #f))
  (define declared-scratch-defs (make-hash))
  ;; 同一 abi-name 常被重复使用，做一次局部缓存减少查询/转换开销
  (define abi-name->cfg (make-hash))
  (define abi-name->scratch (make-hash))

  (define (resolve-abi abi-name)
    (cond
      [(hash-has-key? abi-name->cfg abi-name)
       (hash-ref abi-name->cfg abi-name)]
      [else
       (define abi (get-abi-by-name abi-name))
       (hash-set! abi-name->cfg abi-name abi)
       (when abi
         (hash-set! abi-name->scratch abi-name (abi-to-scratch-def abi)))
       abi]))

  (for ([i (in-range n)])
    (define abi-name (vector-ref declared-abi-names-vec i))
    (when abi-name
      (define abi (resolve-abi abi-name))
      (when abi
        (define fn-name (vector-ref names-vec i))
        (vector-set! declared-vec i abi)
        (hash-set! declared-scratch-defs fn-name
                   (hash-ref abi-name->scratch abi-name inferred-abi-empty)))))

  ;; 外部函数可单独声明 ABI；调用这些符号时按声明 ABI 的 scratch 集处理。
  (for ([(fn-name abi-name) (in-hash (cfg-get-info cfg 'extern-abi-names (hash)))])
    (define abi (resolve-abi abi-name))
    (unless abi
      (error 'infer-all-abis "extern 函数 '~a' 指定的 ABI '~a' 未定义" fn-name abi-name))
    (hash-set! declared-scratch-defs fn-name
               (hash-ref abi-name->scratch abi-name inferred-abi-empty)))

  ;; 预计算默认 ABI 的 scratch-def（未知/动态调用回退）
  (define default-scratch-def
    (let* ([name0 (default-abi-name)]
           [name (if (eq? name0 'auto) 'aapcs64 name0)])
      (cond
        [name
         (define abi (get-abi-by-name name))
         (unless abi
           (error 'infer-all-abis "默认 ABI '~a' 未定义" name))
         (abi-to-scratch-def abi)]
        [else
         (abi-to-scratch-def arm64-abi)])))

  ;; 3. 按拓扑序（逆序 SCC）计算不动点
  ;; result-vec : vector[index → inferred-abi]
  (define result-vec (make-vector n inferred-abi-empty))
  (for ([scc (in-list sccs)])
    (compute-scc-fixpoint scc local-defs-vec callee-refs-vec result-vec
                          declared-scratch-defs
                          default-scratch-def))

  ;; 4. 验证声明的 ABI 并构建最终结果
  ;; final-result : hash[fn-name → function-abi-info]
  (define final-result
    (for/hash ([i (in-range n)])
      (define fn-name (vector-ref names-vec i))
      (define inferred (vector-ref result-vec i))
      (define declared (vector-ref declared-vec i))
      (define raw-callees (vector-ref raw-callees-vec i))
      ;; 对外展示时隐藏内部保留标记
      (define callees
        (for/list ([c (in-list raw-callees)]
                   #:unless (eq? c unknown-call-target))
          c))

      (define errors
        (if declared
            (verify-declared-abi fn-name declared inferred)
            '()))

      (values fn-name
              (function-abi-info fn-name declared inferred callees errors))))

  (unless prepared-result-bucket
    (set! prepared-result-bucket (make-hash))
    (hash-set! (infer-caches-result caches) prepared prepared-result-bucket))
  (hash-set! prepared-result-bucket result-sig final-result)
  final-result)))

;; ============================================================
;; 测试
;; ============================================================

(module+ test
  (displayln "=== ABI 推断测试 ===\n")
  (displayln "（需要完整 CFG 进行测试）"))

;; 接口的实现 (docs/system-design.md §2.2; driver/wiring.rkt 组装)
(define (make-pipeline-abi-infer-implementation)
  (define caches (make-infer-caches))
  (pipeline-abi-infer-impl (lambda (cfg) (infer-all-abis* caches cfg))
                           (lambda () (clear-abi-infer-cache!* caches))))
