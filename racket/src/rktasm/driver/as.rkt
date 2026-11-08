#!/usr/bin/env racket
#lang racket/base
(require "wiring.rkt")   ; 装配组件的接口 (docs/design-structure.md §5)

;; ============================================================
;; driver/as.rkt - 汇编器命令行 (cli/as.rkt 转发到这里)
;; ============================================================
;;
;; 用法: racket cli/as.rkt [options] <input-file> ...
;;
;; 本文件只把命令行与环境变量读成系统配置 (system/util/config.rkt, 组件的配置) 与
;; as-options (assembler/util/options.rkt, 一次汇编的选项), 在由配置组装的系统里
;; (driver/wiring.rkt 的 make-system, call-with-system) 调用 run-assembler/cli
;; (assembler/component/assemble.rkt), 以其返回值退出。
;; 阶段: parse → validate → cfg → regalloc → emit
;;
;; 示例:
;;   racket cli/as.rkt input.lisp                    # 完整编译
;;   racket cli/as.rkt -o output.s input.lisp        # 指定输出文件
;;   racket cli/as.rkt --stop-after=cfg input.lisp   # 只到 CFG 阶段
;;   racket cli/as.rkt --apple input.lisp            # Apple 汇编语法
;;   racket cli/as.rkt --dump=liveness input.lisp    # 调试: 输出活跃信息

(require "../assembler/component/assemble.rkt"
         (only-in "../pipeline/component/sched-model.rkt" load-sched-model)
         "../system/util/system.rkt"
         "../system/util/config.rkt"
         racket/cmdline
         racket/set
         racket/string)

;; ============================================================
;; 旗标的值
;; ============================================================

(define (parse-stop-after str)
  (define sym (string->symbol str))
  (unless (member sym stages)
    (error 'as "无效的阶段: ~a (可选: ~a)" str stages))
  sym)

(define (parse-input-syntax str)
  (case (string->symbol (string-downcase str))
    [(sexp s-expression lisp) 'sexp]
    [(gnu gas) 'gnu]
    [(auto) 'auto]
    [else
     (error 'as "无效的输入语法: ~a (可选: sexp, gnu, auto)" str)]))

(define (parse-dump-flags str)
  (map string->symbol (string-split str ",")))

(define (parse-comma-symbols text)
  (filter values
          (for/list ([part (in-list (string-split text ","))])
            (define trimmed (string-trim part))
            (and (not (string=? trimmed ""))
                 (string->symbol trimmed)))))

;; ============================================================
;; 命令行
;; ============================================================

(module+ main
  ;; 环境变量 (driver/wiring.rkt; ASMP_SCHED_MODEL 选调度模型, --sched-model 旗标在其后
  ;; 解析, 优先生效), 再按旗标逐个 struct-copy 进 config 与 opts
  (define config (config-from-environment default-config))
  (define opts (options-from-environment default-as-options))
  (define-syntax-rule (set-option! field value)
    (set! opts (struct-copy as-options opts [field value])))
  (define (set-sched-model! model)
    (define section (system-config-pipeline-schedule config))
    (set! config (struct-copy system-config config
                              [pipeline-schedule (struct-copy pipeline-schedule-config section
                                                              [model model])])))
  (define input-files
    (command-line
     #:program "as"
     #:usage-help
     "asmp 汇编器 - 从 Lisp S-expr / GNU as 编译到 ARM64 汇编\n\n阶段: parse → validate → cfg → regalloc → emit"

     ;; 输出选项
     #:once-each
     [("-o" "--output") file
      "输出文件 (默认: stdout)"
      (set-option! output-file file)]

     [("--stdout")
      "强制输出到 stdout"
      (set-option! output-stdout? #t)]

     [("--public-abi-manifest") file
      "写出 public ABI manifest (rktd)"
      (set-option! public-abi-manifest-file file)]

     [("--public-c-header") file
      "写出 public C header"
      (set-option! public-c-header-file file)]

     ;; 阶段控制
     [("-S" "--stop-after") stage
      "在指定阶段后停止 (parse|validate|cfg|regalloc|emit)"
      (set-option! stop-after (parse-stop-after stage))]

     ;; 调试
     [("-d" "--dump") flags
      "输出调试信息 (ast,cfg,liveness,interference,allocation)"
      (set-option! dump-flags (parse-dump-flags flags))]

     [("--regalloc-debug") level
      "寄存器分配调试级别 (0-3)"
      (set-option! regalloc-debug (string->number level))]

     [("-g" "--debug-lines")
      "生成 .file/.loc 行号调试信息，供 GDB/LLDB 源码级单步使用"
      (set-option! emit-debug-lines? #t)]

     [("--debug-reg-map")
      "在输出汇编中以注释形式生成虚拟寄存器到物理寄存器的映射"
      (set-option! emit-debug-reg-map? #t)]
     [("--keep-comments")
      "把源文件的尾注释透传到输出指令上 (GNU 前端)"
      (set-option! keep-comments? #t)]
     [("--sched")
      "启用操作级列表调度器，调度全部函数 (等价 ASMP_SCHED=1)"
      (set-option! scheduler-all? #t)]
     [("--sched-only")
      fns
      "只调度指定函数，逗号分隔 (等价 ASMP_SCHED_ONLY=fn1,fn2)"
      (set-option! scheduler-only
                   (set-union (as-options-scheduler-only opts)
                              (list->set (map string->symbol
                                              (string-split fns ",")))))]
     [("--sched-model")
      model
      "调度器微架构模型：data/<name>.rktd 的名字或文件路径 (默认 apple-m)"
      (set-sched-model! (load-sched-model model sched-model-dir))]

     #:multi
     [("-v" "--verbose")
      "增加详细程度 (可多次使用: -v -v)"
      (set-option! verbose-level (add1 (as-options-verbose-level opts)))]

     #:once-each

     ;; 汇编语法
     [("--input-syntax") syntax
      "输入语法 (sexp|gnu|auto，默认: sexp)"
      (set-option! input-syntax (parse-input-syntax syntax))]

     [("--gnu-input")
      "GNU as / 传统汇编输入语法"
      (set-option! input-syntax 'gnu)]

     [("--sexp-input")
      "S-expression 输入语法"
      (set-option! input-syntax 'sexp)]

     [("--gnu")
      "GNU as 语法 (默认)"
      (set-option! asm-syntax 'gnu)]

     [("--apple")
      "Apple as 语法 (添加 _ 前缀)"
      (set-option! asm-syntax 'apple)]

     [("--cfi")
      "生成 CFI 指令"
      (set-option! emit-cfi? #t)]

     [("--elim")
      "消除冗余 mov 指令 (如 mov x0, x0)"
      (set-option! skip-redundant-mov? #t)]

     [("--merge-labels")
      "合并同位置标签 (入口块标签合并到函数名)"
      (set-option! merge-colocated-labels? #t)]

     ;; 寄存器分配
     [("--no-spill")
      "禁止寄存器溢出 (分配失败则报错)"
      (set-option! allow-spill? #f)]

     [("--max-iters") n
      "最大寄存器分配迭代次数"
      (set-option! max-regalloc-iters (string->number n))]

     [("--ipa-callconv-candidates") names
      "启用 IPA callconv clone planner，逗号分隔候选 ABI"
      (set-option! ipa-callconv-candidate-abis (parse-comma-symbols names))]

     [("--ipa-callconv-min-savings") n
      "IPA callconv planner 的最小 move 节省"
      (set-option! ipa-callconv-min-savings (string->number n))]

     [("--ipa-callconv-report")
      "输出 IPA callconv clone planner 报告"
      (set-option! ipa-callconv-report? #t)]

     ;; 格式
     [("-f" "--format") fmt
      "输出格式 (text|json|dot|sexp)"
      (set-option! format-mode (string->symbol fmt))]

     ;; 错误处理
     [("--continue-on-error")
      "遇到错误继续处理"
      (set-option! continue-on-error? #t)]

     [("--no-hints")
      "不显示错误提示"
      (set-option! show-hints? #f)]

     ;; 功能开关
     [("--skip-validation")
      "跳过语法验证 (Layer1/2/3)"
      (set-option! skip-validation? #t)]

     [("--no-verify-save-load")
      "不验证 save!/load! 配对"
      (set-option! verify-save-load? #f)]

     [("--allow-outside-function")
      "允许函数定义外的指令"
      (set-option! check-outside-function? #f)]

     [("--no-verify-label-refs")
      "不验证标签引用"
      (set-option! verify-label-refs? #f)]

     [("--no-verify-symbol-names")
      "不验证符号名合法性"
      (set-option! verify-symbol-names? #f)]

     [("--allow-sp-writes")
      "允许源码中直接写 sp (兼容旧式手写栈代码)"
      (set-option! sp-write-policy 'allow)]

     [("--warn-sp-writes")
      "源码中直接写 sp 时发出警告 (默认)"
      (set-option! sp-write-policy 'warn)]

     [("--forbid-sp-writes")
      "禁止源码中直接写 sp (作为 CFG 错误)"
      (set-option! sp-write-policy 'error)]

     [("--pedantic")
      "启用严格检查 (警告可疑的代码模式)"
      (set-option! pedantic? #t)]

     [("--perf-report")
      "输出性能分析报告 (溢出、load-use 依赖链、ABI 建议)"
      (set-option! perf-report? #t)]

     ;; ABI 配置
     [("--default-abi") name
      "默认 ABI (如 aapcs64, leaf, naked)"
      (set-option! default-abi (string->symbol name))]

     [("--abi-config") path
      "ABI 配置文件路径"
      (set-option! abi-config path)]

     #:args input-files
     input-files))

  (exit (call-with-system (make-system config)
                          (lambda () (run-assembler/cli input-files opts)))))
