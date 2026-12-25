#lang racket/base

;; assembler/component/assemble.rkt - 汇编器: 读入源文件、按 verbose 打印诊断、写出汇编 /
;; public ABI manifest / C header; 各阶段的计算在 assembler/util/stages.rkt
;;
;; 入口:
;;   assemble        库入口 (构建工具、测试): 关键字参数 -> 退出码, 异常照常抛出
;;   run-assembler   文件表 + as-options -> 退出码 (0 成功, 1 有错误), 异常照常抛出
;;   run-assembler/cli  命令行 (driver/as.rkt): 同上, 未处理的异常打印为「编译器错误」返回 1
;; 别的模块经已有参数读取的设置 (abi-config-path、default-abi-name、current-source-comments)
;; 在这里按 as-options parameterize 装上。组件 (调度模型等) 来自当前系统 (docs/system-design.md)。

(require (only-in "../../parser/util/local-refs.rkt" current-synthetic-scope))
(require "../util/options.rkt"
         "../util/diagnostics.rkt"
         "../util/stages.rkt"
         "../../parser/util/frontend.rkt"
         "../../parser/util/ast.rkt"
         "../../parser/util/comments.rkt"
         "../../semantic/util/control-flow.rkt"
         (only-in "../../semantic/util/frame-locals.rkt" resolve-frame-locals)
         "../../semantic/util/public-abi.rkt"
         "../../pipeline/util/pipeline.rkt"
         "../../pipeline/util/regalloc/types.rkt"
         "../../pipeline/util/regalloc/liveness.rkt"
         "../../pipeline/util/regalloc/interference.rkt"
         "../../pipeline/util/regalloc/allocator.rkt"
         "../../pipeline/util/regalloc/abi-config.rkt"
         "../../pipeline/util/analysis/perf-report.rkt"
         racket/pvector)

(provide assemble
         run-assembler
         run-assembler/cli
         ;; 分阶段执行 (测试)
         run-parse-stage
         run-parse-stage/files
         run-cfg-stage
         run-regalloc-stage
         run-emit-stage
         ;; public ABI 文件
         write-public-abi-manifest
         write-public-c-header
         (all-from-out "../util/options.rkt")
         (struct-out parse-stage-result)
         (struct-out cfg-stage-result)
         (struct-out regalloc-stage-result)
         (struct-out emit-stage-result))

;; ============================================================
;; 入口
;; ============================================================

;; assemble : (or/c path-string (listof path-string)) 关键字… -> 退出码 (0=成功)
;; #:options: 其余字段的基础 as-options (默认 default-as-options; 测试给 -g、--sched、
;; --unknown-instructions 一类没有单独关键字的设置), 下面的关键字在它之上覆盖
(define (assemble input
                  #:options         [base default-as-options]
                  #:output          [output #f]
                  #:input-syntax    [in-syn 'auto]   ; .s/.asm 为 gnu, 其余为 sexp (评审 2 V-4)
                  #:asm-syntax      [asm-syn 'gnu]
                  #:elim?           [elim? #f]
                  #:cfi?            [cfi? #f]
                  #:public-c-header [pch #f]
                  #:abi-config      [abi-cfg #f]
                  #:default-abi     [def-abi #f])
  (run-assembler (if (list? input) input (list input))
                 (struct-copy as-options base
                              [output-file output]
                              [input-syntax in-syn]
                              [asm-syntax asm-syn]
                              [skip-redundant-mov? elim?]
                              [emit-cfi? cfi?]
                              [public-c-header-file pch]
                              [abi-config abi-cfg]
                              [default-abi def-abi])))

(define (run-assembler input-files opts)
  (parameterize ([abi-config-path (or (as-options-abi-config opts) (abi-config-path))]
                 [default-abi-name (or (as-options-default-abi opts) (default-abi-name))]
                 [current-source-comments (if (as-options-keep-comments? opts)
                                              (make-hash)
                                              (current-source-comments))])
    (run-stages input-files opts)))

;; 未处理的异常: 打印清理后的消息 (-vv 加调用栈), 返回 1
(define (run-assembler/cli input-files opts)
  (with-handlers
    ([exn:fail?
      (lambda (e)
        (eprintf "\n=== 编译器错误 ===\n~a\n" (format-internal-error (exn-message e)))
        (when (>= (as-options-verbose-level opts) 2)
          (eprintf "\n=== 详细堆栈 ===\n")
          (for ([ctx (in-list (continuation-mark-set->context
                               (exn-continuation-marks e)))])
            (when (car ctx)
              (eprintf "  ~a\n" (car ctx)))))
        1)])
    (run-assembler input-files opts)))

;; ============================================================
;; 主流程
;; ============================================================

(define (run-stages input-files opts)
  (let/ec return
    (define all-errors (pvector-empty))
    ;; 记下一个阶段的错误; 有错且没有 --continue-on-error 时打印汇总并返回 1
    (define (stage-errors! errors stage)
      (set! all-errors (pvector-append all-errors errors))
      (when (and (not (pvector-empty? errors))
                 (not (as-options-continue-on-error? opts)))
        (display (format-errors errors stage))
        (return 1)))

    ;; 阶段 1: 解析
    (define parse-result (run-parse-stage/files input-files opts))
    (stage-errors! (parse-stage-result-errors parse-result) "解析")

    ;; 阶段 1.5: .context
    (define-values (context-items context-errors)
      (apply-context-stage (parse-stage-result-items parse-result)))
    (stage-errors! context-errors "上下文")

    (unless (should-run-stage? opts 'cfg)
      (case (as-options-format-mode opts)
        [(sexp)
         (for ([item (in-list context-items)])
           (writeln item))]
        [else
         (for ([item (in-list context-items)])
           (displayln (ast->string item)))])
      (return 0))

    ;; 阶段 2: CFG
    (define cfg-source
      (if (and (pair? input-files) (null? (cdr input-files)))
          (car input-files)
          'multi-module))
    (define cfg-result (run-cfg-stage context-items cfg-source opts))
    (stage-errors! (cfg-stage-result-errors cfg-result) "CFG")
    (define cfg (cfg-stage-result-cfg cfg-result))

    (when (as-options-public-abi-manifest-file opts)
      (write-public-abi-manifest (public-abi-manifest cfg)
                                 (as-options-public-abi-manifest-file opts))
      (verbose opts "Public ABI manifest 写入: ~a\n"
               (as-options-public-abi-manifest-file opts)))

    (when (as-options-public-c-header-file opts)
      (write-public-c-header (public-abi-manifest cfg)
                             (as-options-public-c-header-file opts))
      (verbose opts "Public C header 写入: ~a\n"
               (as-options-public-c-header-file opts)))

    (unless (should-run-stage? opts 'regalloc)
      (case (as-options-format-mode opts)
        [(dot) (displayln (format-cfg-dot cfg))]
        [else (displayln (format-cfg cfg))])
      (return 0))

    ;; 阶段 3: 寄存器分配
    (define regalloc-result
      (run-regalloc-stage cfg (cfg-stage-result-functions cfg-result) opts))
    (stage-errors! (regalloc-stage-result-errors regalloc-result) "寄存器分配")

    (unless (should-run-stage? opts 'emit)
      ;; 输出分配后的函数 (调试用)
      (for ([r (in-list (regalloc-stage-result-results regalloc-result))])
        (printf ";; Function: ~a (frame: ~a bytes)\n"
                (asm-function-name (pipeline-result-function r))
                (pipeline-result-frame-size r)))
      (return 0))

    ;; 性能报告（在代码生成之前输出, 代替汇编输出）
    (when (as-options-perf-report? opts)
      (displayln
       (generate-perf-report
        (regalloc-stage-result-results regalloc-result)
        (regalloc-stage-result-functions regalloc-result)
        (regalloc-stage-result-abi-info-map regalloc-result)))
      (displayln ""))

    ;; 阶段 4: 代码生成
    (define emit-result
      (run-emit-stage (regalloc-stage-result-results regalloc-result)
                      (regalloc-stage-result-module-items regalloc-result)
                      opts))

    ;; 发射阶段的错误 (参考汇编器都不认识的指令, --unknown-instructions) 打到 stderr, 有错时不写输出
    (for ([e (in-list (emit-stage-result-errors emit-result))])
      (eprintf "~a\n" e))

    (unless (or (as-options-perf-report? opts) (pair? (emit-stage-result-errors emit-result)))
      (write-output (emit-stage-result-assembly emit-result) opts))

    (if (and (pvector-empty? all-errors) (null? (emit-stage-result-errors emit-result))) 0 1)))

;; -v 及以上时打印到 stderr
(define (verbose opts fmt . args)
  (when (>= (as-options-verbose-level opts) 1)
    (apply eprintf fmt args)))

;; ============================================================
;; 阶段 (计算在 util/stages.rkt; 这里读文件、打印诊断与 --dump)
;; ============================================================

(define (run-parse-stage input-file opts)
  (define syntax-mode (resolve-input-syntax opts input-file))
  (verbose opts "阶段 1: 解析 ~a (~a 输入)\n" input-file syntax-mode)

  (unless (file-exists? input-file)
    (error 'as "文件不存在: ~a" input-file))

  (define result
    (parse-stage-of (parse-file input-file
                                #:validate? (not (as-options-skip-validation? opts))
                                #:syntax syntax-mode)
                    input-file
                    opts))

  (when (should-dump? opts 'ast)
    (dump-ast (parse-stage-result-items result) opts))

  (verbose opts "  解析: ~a 条指令, ~a 个错误\n"
           (length (parse-stage-result-items result))
           (pvector-length (parse-stage-result-errors result)))
  result)

(define (run-parse-stage/files input-files opts)
  (cond
    [(null? input-files) no-input-parse-stage-result]
    [(null? (cdr input-files)) (run-parse-stage (car input-files) opts)]
    [else
     ;; 第二个起的文件的合成标号加后缀 (parser/util/local-refs.rkt; 评审 3 F-9)
     (merge-parse-stage-results
      (for/list ([input-file (in-list input-files)] [i (in-naturals)])
        (parameterize ([current-synthetic-scope (if (zero? i) "" (format "_s~a" i))])
          (run-parse-stage input-file opts))))]))

(define (run-cfg-stage items input-file opts)
  (verbose opts "阶段 2: 构建 CFG\n")

  ;; .local 的排槽与 local 引用的解析 (semantic/util/frame-locals.rkt)
  (define-values (items* local-errors) (resolve-frame-locals items))
  (define cfg (build-cfg items* input-file))
  (define functions (cfg-functions cfg))

  (when (should-dump? opts 'cfg)
    (case (as-options-format-mode opts)
      [(dot)
       (displayln (format-cfg-dot cfg))]
      [else
       (displayln ";; === CFG Dump ===")
       (displayln (format-cfg cfg))
       (displayln ";; === End CFG ===\n")]))

  (define-values (errors warnings) (check-cfg cfg functions opts))
  (for ([msg (in-list warnings)])
    (eprintf "警告: ~a\n" msg))

  (verbose opts "  CFG: ~a 个函数\n" (cfg-function-count cfg))
  (cfg-stage-result cfg functions (pvector-append (for/pvector ([e (in-list local-errors)]) e) errors)))

(define (run-regalloc-stage cfg functions opts)
  (verbose opts "阶段 3: 寄存器分配\n")

  (define-values (cfg/ipa ipa-report) (plan-ipa-callconv cfg opts))
  (for ([line (in-list ipa-report)])
    (eprintf "~a\n" line))

  (define plan (prepare-allocation cfg/ipa functions opts))
  (when (>= (as-options-verbose-level opts) 1)
    (for ([err (in-list (allocation-plan-abi-errors plan))])
      (eprintf "警告: ~a\n" err)))

  (for ([msg (in-list (allocation-plan-warnings plan))])
    (eprintf "警告: ~a\n" msg))

  (define results (allocate-functions plan opts))

  (when (should-dump? opts 'liveness)
    (dump-liveness results))
  (when (should-dump? opts 'interference)
    (dump-interference results))
  (when (should-dump? opts 'allocation)
    (dump-allocation results opts))

  (for ([r (in-list results)])
    (verbose opts "  函数 ~a: ~a 次迭代, 栈帧 ~a 字节\n"
             (asm-function-name (pipeline-result-function r))
             (pipeline-result-iterations r)
             (pipeline-result-frame-size r)))

  (define result (regalloc-stage-of plan results opts))
  (for ([msg (in-list (regalloc-stage-result-warnings result))])
    (eprintf "警告: ~a\n" msg))
  result)

(define (run-emit-stage results module-items opts)
  (verbose opts "阶段 4: 代码生成\n")
  (define-values (assembly errors) (emit-text results module-items opts))
  (verbose opts "  生成: ~a 字节汇编\n" (string-length assembly))
  (emit-stage-result assembly errors))

;; ============================================================
;; --dump (边算边打印)
;; ============================================================

(define (dump-ast items opts)
  (displayln ";; === AST Dump ===")
  (for ([item (in-list items)]
        [i (in-naturals)])
    (printf ";; [~a] ~a\n" i (ast->string item))
    (when (>= (as-options-verbose-level opts) 2)
      (printf ";;     ~a\n" item)))
  (displayln ";; === End AST ===\n"))

(define (dump-liveness results)
  (displayln ";; === Liveness Dump ===")
  (for ([r (in-list results)])
    (define liveness (pipeline-result-liveness r))
    (define fn (pipeline-result-function r))
    (printf ";; Function: ~a\n" (asm-function-name fn))
    (printf ";;   变量数: ~a\n" (fn-liveness-num-vars liveness)))
  (displayln ";; === End Liveness ===\n"))

;; 各类干涉图 (顶点数、边数、每个顶点的度数与邻居、move 边), 每行加 ";;   " 前缀
(define (dump-interference results)
  (displayln ";; === Interference Graph Dump ===")
  (for ([r (in-list results)])
    (printf ";; Function: ~a\n" (asm-function-name (pipeline-result-function r)))
    (for ([line (in-list (regexp-split #rx"\n" (format-multi-class-ig
                                                  (pipeline-result-interference r))))])
      (printf ";;   ~a\n" line)))
  (displayln ";; === End Interference ===\n"))

(define (dump-allocation results opts)
  (displayln ";; === Allocation Dump ===")
  (for ([r (in-list results)])
    (define alloc (pipeline-result-allocation r))
    (define fn (pipeline-result-function r))
    (printf ";; Function: ~a\n" (asm-function-name fn))
    (printf ";;   分配数: ~a\n"
            (reg-om-count (alloc-result-assignment alloc)))
    (printf ";;   合并数: ~a\n"
            (reg-om-count (alloc-result-coalesced alloc)))
    (printf ";;   溢出数: ~a\n"
            (pvector-length (alloc-result-spilled alloc)))
    ;; 详细分配
    (when (>= (as-options-verbose-level opts) 2)
      (printf ";;   分配详情:\n")
      (for ([kv (in-reg-om (alloc-result-assignment alloc))])
        (printf ";;     ~a → ~a\n" (car kv) (cdr kv)))))
  (displayln ";; === End Allocation ===\n"))

;; ============================================================
;; 输出
;; ============================================================

(define (write-output content opts)
  (cond
    [(as-options-output-stdout? opts)
     (display content)]
    [(as-options-output-file opts)
     => (lambda (path)
          (call-with-output-file path
            (lambda (out) (display content out))
            #:exists 'truncate/replace)
          (verbose opts "输出写入: ~a\n" path))]
    [else
     (display content)]))

(define (write-public-abi-manifest manifest path)
  (call-with-output-file path
    (lambda (out)
      (write manifest out)
      (newline out))
    #:exists 'truncate/replace))

(define (write-public-c-header manifest path
                               #:guard [guard "ASMP_PUBLIC_ABI_H"]
                               #:body-prefix [body-prefix ""])
  (call-with-output-file path
    (lambda (out)
      (display (public-c-header manifest
                                #:guard guard
                                #:body-prefix body-prefix)
               out))
    #:exists 'truncate/replace))
