#lang racket

(require "../../util/regalloc/abi-infer.rkt")   ; 纯定义 (P2b)
(require (only-in "../../../semantic/util/branch-info.rkt" call-instruction?))

;; ============================================================
;; pipeline/component/regalloc/abi-infer.rkt - ABI 推断与验证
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

(define (abi-config-signature)
  (define p (abi-config-file))
  (define path (if (path? p) p (string->path p)))
  (define path* (path->string (simplify-path (path->complete-path path))))
  (if (file-exists? path*)
      (list path*
            (file-or-directory-modify-seconds path*)
            (file-size path*))
      (list path* 'missing)))

(define (infer-result-signature)
  (list (default-abi-name) (abi-config-signature)))

;; ============================================================
;; 第一遍：收集函数局部 def 和调用关系
;; ============================================================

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

;; 接口的实现 (docs/system-design.md §2.2; driver/wiring.rkt 组装)
(define (make-pipeline-abi-infer-implementation)
  (define caches (make-infer-caches))
  (pipeline-abi-infer-impl (lambda (cfg) (infer-all-abis* caches cfg))
                           (lambda () (clear-abi-infer-cache!* caches))))
