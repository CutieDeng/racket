#lang racket/base

;; driver/wiring.rkt - 组装层 (docs/system-design.md §2.3): 组件之间、util -> 组件的调用
;; 经接口 (system/util/interface.rkt) 的转发函数, 从当前系统取实现。
;;
;;   default-config           唯一的默认配置; 数据文件路径 (含 ABI 配置文件) 在这里用
;;                            define-runtime-path 给出, 是绝对路径, 与 cwd 无关
;;   config-from-environment  读环境变量 (ASMP_*、RKTASM_*), 覆盖到配置上; 环境变量只在这里读
;;                            (ASMP_SCHED_MODEL 在这里装载模型文件)
;;   options-from-environment 一次汇编的选项里与旗标等价的环境变量 (ASMP_SCHED、ASMP_SCHED_ONLY)
;;   make-system              配置 -> 系统: 逐个调用组件的构造函数; 先查构造时装载的数据
;; 这三个把查出的全部问题一次报告为 exn:fail:rktasm:config (system/util/config.rkt)。
;;
;; 本模块实例化时把 (make-system default-config) 设为 current-system 的值: 这是进程的默认
;; 系统 (在任何工作线程创建之前), 不读环境变量, 所以 require 本模块不因环境变量失败; 要按
;; 环境变量配置的入口 (driver/as.rkt) 自己调用 config-from-environment。任何作用域可以用
;; call-with-system 换成别的系统。入口 (driver/*)、用到组件的测试与基准 require 本模块。

(require racket/runtime-path
         racket/set
         racket/string
         (only-in "../assembler/util/options.rkt" as-options as-options-scheduler-all? as-options-scheduler-only)
         (only-in "../pipeline/util/sched-model.rkt" builtin-apple-m sched-model?)
         (only-in "../pipeline/component/sched-model.rkt" load-sched-model)
         (only-in "../pipeline/util/regalloc/abi-config.rkt" load-abi-config)
         "../system/util/system.rkt"
         "../system/util/config.rkt"
         (only-in "../codegen/component/emit.rkt" make-codegen-emit-implementation)
         (only-in "../grammar/component/store.rkt" make-grammar-store-implementation)
         (only-in "../grammar/component/use-def.rkt" make-grammar-use-def-implementation)
         (only-in "../parser/component/frontend.rkt" make-parser-frontend-implementation)
         (only-in "../parser/component/gnu-parser.rkt" make-parser-gnu-parser-implementation)
         (only-in "../parser/component/parser.rkt" make-parser-parser-implementation)
         (only-in "../pipeline/component/pipeline.rkt" make-pipeline-pipeline-implementation)
         (only-in "../pipeline/component/regalloc/abi-config.rkt" make-pipeline-abi-config-implementation)
         (only-in "../pipeline/component/regalloc/abi-infer.rkt" make-pipeline-abi-infer-implementation)
         (only-in "../pipeline/component/regalloc/abi.rkt" make-pipeline-abi-implementation)
         (only-in "../pipeline/component/regalloc/allocator.rkt" make-pipeline-allocator-implementation)
         (only-in "../pipeline/component/regalloc/types.rkt" make-pipeline-types-implementation)
         (only-in "../pipeline/component/schedule.rkt" make-pipeline-schedule-implementation)
         (only-in "../semantic/component/branch-info.rkt" make-semantic-branch-info-implementation)
         (only-in "../semantic/component/save-verify.rkt" make-semantic-save-verify-implementation)
         (only-in "../semantic/component/use-def.rkt" make-semantic-use-def-implementation)
         (only-in "../syntax/component/extract/loader.rkt" make-syntax-loader-implementation)
         (only-in "../syntax/component/spec.rkt" make-syntax-spec-implementation)
         (only-in "../syntax/component/sysreg.rkt" make-syntax-sysreg-implementation)
         (only-in "../syntax/component/validator.rkt" make-syntax-validator-implementation)
         (only-in "../x86/component/spec.rkt" make-x86-spec-implementation))

(provide default-config
         config-from-environment
         options-from-environment
         make-system
         syntax-data-dir
         sched-model-dir)

;; ============================================================
;; 数据文件
;; ============================================================

(define-runtime-path syntax-data-dir "../syntax/data")
(define-runtime-path semantic-data-dir "../semantic/data")
(define-runtime-path x86-data-dir "../x86/data")
(define-runtime-path rktasm-dir "..")
(define-runtime-path abi-config-file "../config/abi.rktd")
;; 调度模型的名字解析为 <sched-model-dir>/<name>.rktd (pipeline/component/sched-model.rkt);
;; 路径的写法与 9a48587076 相同 (找不到模型时的报错文本含这个路径)
(define sched-model-dir
  (build-path (simplify-path rktasm-dir #f) "pipeline" "component" 'up 'up "data"))

;; ============================================================
;; 默认配置
;; ============================================================

(define default-config
  (system-config
   (grammar-store-config (build-path syntax-data-dir "generated" "assembly-grammar.rktd"))
   (syntax-spec-config syntax-data-dir)
   (syntax-sysreg-config (build-path syntax-data-dir "generated" "sysreg-table.rktd"))
   (syntax-validator-config 'mrs
                            (build-path syntax-data-dir "cached" "index-alias-transform.rktd")
                            (build-path syntax-data-dir "generated" "instruction-spec.rktd")
                            (build-path syntax-data-dir "custom-aliases.rktd"))
   (semantic-branch-info-config (build-path semantic-data-dir "branch-patterns.rktd"))
   (semantic-use-def-config 'mrs (build-path semantic-data-dir "use-def-patterns.rktd"))
   (pipeline-pipeline-config #t '(virtual-name-format cross-class-naming memory-base-width))
   (pipeline-abi-config-config abi-config-file)
   (pipeline-allocator-config #f #t #t 1.0)
   (pipeline-schedule-config builtin-apple-m
                             #f      ; identity?
                             #f      ; issue-width: 取调度模型的
                             #t      ; ports?
                             #f      ; max-distance
                             'cp     ; priority
                             24      ; pressure-limit
                             #t      ; mem-disambiguation?
                             #f      ; debug?
                             #f)     ; pressure-report?
   (x86-spec-config x86-data-dir)))

;; ============================================================
;; 环境变量 (名字与含义同 9a48587076 时组件里的 getenv)
;; ============================================================
;;
;; 两个函数都先查完全部变量, 有不合法的值时抛 exn:fail:rktasm:config (system/util/config.rkt),
;; 列出每一条; 不退回默认值。取值:
;;   开关 (ASMP_NO_*、ASMP_SCHED_IDENTITY、_DEBUG、_PRESSURE、_NOMEMDIS、ASMP_SCHED)  1; 不设即关
;;   ASMP_SCHED_PORTS                    0 | 1
;;   RKTASM_VALIDATOR、RKTASM_USEDEF      mrs | legacy | compare
;;   ASMP_SCHED_PRIO                     cp | pmin | blend
;;   ASMP_CRIT_WEIGHT                    实数
;;   ASMP_SCHED_ISSUE                    正整数
;;   ASMP_SCHED_MAXDIST、ASMP_SCHED_PLIMIT 非负整数
;;   ASMP_SCHED_MODEL                    模型名或路径 (装载成功)
;;   ASMP_SCHED_ONLY                     逗号分隔的函数名, 不含空名

;; 读变量的小工具: 未设时取 default; 值不合法时记一条问题 (problem!) 并取 default
(define (make-env-reader problem!)
  ;; choices: (("值" . 结果) ...)
  (define (choice name choices default
                  [reason (format "可选: ~a" (string-join (map car choices) ", "))])
    (define text (getenv name))
    (cond
      [(not text) default]
      [(assoc text choices) => cdr]
      [else (problem! name text reason) default]))
  ;; ok?: 数的条件, expected: 说明
  (define (number name ok? expected default)
    (define text (getenv name))
    (define n (and text (string->number text 10)))
    (cond
      [(not text) default]
      [(and n (ok? n)) n]
      [else (problem! name text (format "应为~a" expected)) default]))
  (values choice number))

(define switch-reason "开关只取 1 (不设即关)")

(define (collect-problems proc)
  (define problems '())
  (define (problem! name text reason)
    (set! problems (cons (config-problem name text reason) problems)))
  (define result (proc problem!))
  (unless (null? problems)
    (raise-config-error (reverse problems)))
  result)

(define (config-from-environment cfg)
  (collect-problems
   (lambda (problem!)
     (define-values (choice number) (make-env-reader problem!))
     (define (mode name default) (choice name '(("mrs" . mrs) ("legacy" . legacy) ("compare" . compare)) default))
     ;; 开关: 设为 1 时取 on, 不设取 default
     (define (switch name on default) (choice name `(("1" . ,on)) default switch-reason))
     (define validator (system-config-syntax-validator cfg))
     (define use-def (system-config-semantic-use-def cfg))
     (define pipeline (system-config-pipeline-pipeline cfg))
     (define allocator (system-config-pipeline-allocator cfg))
     (define schedule (system-config-pipeline-schedule cfg))
     (define model
       (let ([text (getenv "ASMP_SCHED_MODEL")]
             [default (pipeline-schedule-config-model schedule)])
         (if text
             (with-handlers ([exn:fail? (lambda (e) (problem! "ASMP_SCHED_MODEL" text (exn-message e)) default)])
               (load-sched-model text sched-model-dir))
             default)))
     (struct-copy
      system-config cfg
      [syntax-validator
       (struct-copy syntax-validator-config validator
                    [mode (mode "RKTASM_VALIDATOR" (syntax-validator-config-mode validator))])]
      [semantic-use-def
       (struct-copy semantic-use-def-config use-def
                    [mode (mode "RKTASM_USEDEF" (semantic-use-def-config-mode use-def))])]
      [pipeline-pipeline
       (struct-copy pipeline-pipeline-config pipeline
                    [remat-split? (switch "ASMP_NO_REMAT" #f (pipeline-pipeline-config-remat-split? pipeline))])]
      [pipeline-allocator
       (struct-copy pipeline-allocator-config allocator
                    [clobber-union? (switch "ASMP_NO_CLOB" #f (pipeline-allocator-config-clobber-union? allocator))]
                    [bias? (switch "ASMP_NO_BIAS" #f (pipeline-allocator-config-bias? allocator))]
                    [criticality-weight
                     (number "ASMP_CRIT_WEIGHT" rational? "实数"
                             (pipeline-allocator-config-criticality-weight allocator))])]
      [pipeline-schedule
       (struct-copy pipeline-schedule-config schedule
                    [model model]
                    [identity? (switch "ASMP_SCHED_IDENTITY" #t (pipeline-schedule-config-identity? schedule))]
                    [issue-width (number "ASMP_SCHED_ISSUE" exact-positive-integer? "正整数"
                                         (pipeline-schedule-config-issue-width schedule))]
                    [ports? (choice "ASMP_SCHED_PORTS" '(("0" . #f) ("1" . #t))
                                    (pipeline-schedule-config-ports? schedule))]
                    [max-distance (number "ASMP_SCHED_MAXDIST" exact-nonnegative-integer? "非负整数"
                                          (pipeline-schedule-config-max-distance schedule))]
                    [priority (choice "ASMP_SCHED_PRIO" '(("cp" . cp) ("pmin" . pmin) ("blend" . blend))
                                      (pipeline-schedule-config-priority schedule))]
                    [pressure-limit (number "ASMP_SCHED_PLIMIT" exact-nonnegative-integer? "非负整数"
                                            (pipeline-schedule-config-pressure-limit schedule))]
                    [mem-disambiguation? (switch "ASMP_SCHED_NOMEMDIS" #f
                                                 (pipeline-schedule-config-mem-disambiguation? schedule))]
                    [debug? (switch "ASMP_SCHED_DEBUG" #t (pipeline-schedule-config-debug? schedule))]
                    [pressure-report? (switch "ASMP_SCHED_PRESSURE" #t
                                              (pipeline-schedule-config-pressure-report? schedule))])]))))

;; --sched 与 ASMP_SCHED=1 等价, --sched-only 与 ASMP_SCHED_ONLY=fn1,fn2 等价 (取并集)
(define (options-from-environment opts)
  (collect-problems
   (lambda (problem!)
     (define-values (choice _number) (make-env-reader problem!))
     (define only
       (let ([text (getenv "ASMP_SCHED_ONLY")])
         (cond
           [(not text) '()]
           [(member "" (string-split text "," #:trim? #f))
            (problem! "ASMP_SCHED_ONLY" text "应为逗号分隔的函数名, 不含空名")
            '()]
           [else (map string->symbol (string-split text ","))])))
     (struct-copy as-options opts
                  [scheduler-all? (choice "ASMP_SCHED" '(("1" . #t)) (as-options-scheduler-all? opts) switch-reason)]
                  [scheduler-only (set-union (as-options-scheduler-only opts) (list->set only))]))))

;; ============================================================
;; 系统
;; ============================================================

;; 组成系统后先装载默认 ABI 配置文件 (在新系统里: 解析要用 pipeline-abi 等接口), 并查调度
;; 模型是装载好的模型 (config-from-environment 与 --sched-model 装载); 文件不存在、读不了、
;; 定义非法或模型不对时抛 exn:fail:rktasm:config, setting 是配置字段 (<节>.<字段>)
(define (make-system cfg)
  (define sys
    (system
     (hasheq
      'codegen-emit         (make-codegen-emit-implementation)
      'grammar-store        (make-grammar-store-implementation (system-config-grammar-store cfg))
      'grammar-use-def      (make-grammar-use-def-implementation)
      'parser-frontend      (make-parser-frontend-implementation)
      'parser-gnu-parser    (make-parser-gnu-parser-implementation)
      'parser-parser        (make-parser-parser-implementation)
      'pipeline-pipeline    (make-pipeline-pipeline-implementation (system-config-pipeline-pipeline cfg))
      'pipeline-abi-config  (make-pipeline-abi-config-implementation (system-config-pipeline-abi-config cfg))
      'pipeline-abi-infer   (make-pipeline-abi-infer-implementation)
      'pipeline-abi         (make-pipeline-abi-implementation)
      'pipeline-allocator   (make-pipeline-allocator-implementation (system-config-pipeline-allocator cfg))
      'pipeline-types       (make-pipeline-types-implementation)
      'pipeline-schedule    (make-pipeline-schedule-implementation (system-config-pipeline-schedule cfg))
      'semantic-branch-info (make-semantic-branch-info-implementation (system-config-semantic-branch-info cfg))
      'semantic-save-verify (make-semantic-save-verify-implementation)
      'semantic-use-def     (make-semantic-use-def-implementation (system-config-semantic-use-def cfg))
      'syntax-loader        (make-syntax-loader-implementation)
      'syntax-spec          (make-syntax-spec-implementation (system-config-syntax-spec cfg))
      'syntax-sysreg        (make-syntax-sysreg-implementation (system-config-syntax-sysreg cfg))
      'syntax-validator     (make-syntax-validator-implementation (system-config-syntax-validator cfg))
      'x86-spec             (make-x86-spec-implementation (system-config-x86-spec cfg)))))
  (define abi-file (pipeline-abi-config-config-file (system-config-pipeline-abi-config cfg)))
  (define model (pipeline-schedule-config-model (system-config-pipeline-schedule cfg)))
  (define problems
    (append
     (cond
       [(not (file-exists? abi-file))
        (list (config-problem "pipeline-abi-config.file" abi-file "文件不存在"))]
       [else
        (with-handlers ([exn:fail? (lambda (e) (list (config-problem "pipeline-abi-config.file" abi-file
                                                                     (exn-message e))))])
          (call-with-system sys (lambda () (load-abi-config abi-file)))
          '())])
     (if (sched-model? model)
         '()
         (list (config-problem "pipeline-schedule.model" model
                               "不是调度模型 (pipeline/util/sched-model.rkt 的 sched-model)")))))
  (unless (null? problems)
    (raise-config-error problems))
  sys)

;; 进程的默认系统: 只用 default-config, 不读环境变量 (读环境变量的入口自己调用
;; config-from-environment, 错误在那次调用里抛出, 不在 require 本模块时)
(current-system (make-system default-config))
