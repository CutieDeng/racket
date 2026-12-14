#lang racket/base

;; system/util/config.rkt - 系统配置 (docs/system-design.md §2.1)
;;
;; system-config 按组件分节, 每节一个不可变结构: 组件读哪份数据、行为开关、模型。
;; 组件的构造函数 make-<名>-implementation 只收自己那一节。这里不给默认值: 默认值
;; 只在 driver/wiring.rkt 的 default-config, 环境变量只在那里的 config-from-environment
;; 读 (变量名写在各字段后)。没有配置的组件 (构造函数不带参数) 没有节。
;;
;; 配置错误 (docs/system-design.md §6): 建配置时 (config-from-environment、
;; options-from-environment、make-system、driver/as.rkt 的旗标) 查出的全部问题一次抛出,
;; 异常 exn:fail:rktasm:config 的 problems 字段是 config-problem 的表。

(require racket/string)

(provide (struct-out exn:fail:rktasm:config)
         (struct-out config-problem)
         config-problem->string
         raise-config-error
         (struct-out system-config)
         (struct-out grammar-store-config)
         (struct-out grammar-reference-config)
         (struct-out syntax-spec-config)
         (struct-out syntax-sysreg-config)
         (struct-out syntax-validator-config)
         (struct-out semantic-branch-info-config)
         (struct-out semantic-use-def-config)
         (struct-out pipeline-pipeline-config)
         (struct-out pipeline-abi-config-config)
         (struct-out pipeline-allocator-config)
         (struct-out pipeline-schedule-config)
         (struct-out x86-spec-config)
         (struct-out x86-decode-config))

(struct system-config
  (grammar-store
   grammar-reference
   syntax-spec
   syntax-sysreg
   syntax-validator
   semantic-branch-info
   semantic-use-def
   pipeline-pipeline
   pipeline-abi-config
   pipeline-allocator
   pipeline-schedule)
  #:transparent)

;; grammar/component/store.rkt
(struct grammar-store-config
  (grammar-file)                 ; assembly-grammar.rktd
  #:transparent)

;; grammar/component/reference.rkt (两个参考汇编器都不认识的指令写成 .inst; 评审 2 V-11)
(struct grammar-reference-config
  (table-file                    ; reference-unknown.rktd (判定表)
   layout-file)                  ; generated/encoding-layout.rktd (MRS 编码的 32 位布局)
  #:transparent)

;; syntax/component/spec.rkt
(struct syntax-spec-config
  (data-dir)                     ; 含 generated/instruction-spec.rktd 与 cached/index-*.rktd
  #:transparent)

;; syntax/component/sysreg.rkt
(struct syntax-sysreg-config
  (table-file)                   ; sysreg-table.rktd
  #:transparent)

;; syntax/component/validator.rkt
(struct syntax-validator-config
  (mode                          ; 'mrs | 'legacy | 'compare (docs/mrs-grammar-validator.md); RKTASM_VALIDATOR
   alias-transform-file          ; cached/index-alias-transform.rktd
   instruction-spec-file)        ; generated/instruction-spec.rktd (谓词限定)
  #:transparent)

;; semantic/component/branch-info.rkt
(struct semantic-branch-info-config
  (patterns-file)                ; branch-patterns.rktd
  #:transparent)

;; semantic/component/use-def.rkt
(struct semantic-use-def-config
  (mode                          ; 'mrs | 'legacy | 'compare; RKTASM_USEDEF
   patterns-file)                ; use-def-patterns.rktd
  #:transparent)

;; pipeline/component/pipeline.rkt
(struct pipeline-pipeline-config
  (remat-split?                  ; 分配前拆分可重算的装载; ASMP_NO_REMAT 关
   semantic-checks)              ; 分配前的语义检查项 (semantic/util/validate.rkt)
  #:transparent)

;; pipeline/component/regalloc/abi-config.rkt
(struct pipeline-abi-config-config
  (file)                         ; 默认的 ABI 配置文件 (config/abi.rktd); 一次汇编可另给
                                 ; (as-options-abi-config: --abi-config、assemble #:abi-config)
  #:transparent)

;; pipeline/component/regalloc/allocator.rkt
(struct pipeline-allocator-config
  (trace?                        ; 打印各阶段耗时
   clobber-union?                ; 用调用点 clobber 并集定颜色; ASMP_NO_CLOB 关
   bias?                         ; 着色偏好 (move 相关); ASMP_NO_BIAS 关
   criticality-weight)           ; 关键路径临界度在溢出代价里的权重; ASMP_CRIT_WEIGHT
  #:transparent)

;; pipeline/component/schedule.rkt
(struct pipeline-schedule-config
  (model                         ; 微架构模型 (pipeline/util/sched-model.rkt); --sched-model, ASMP_SCHED_MODEL
   identity?                     ; 不重排 (调试); ASMP_SCHED_IDENTITY
   issue-width                   ; #f: 取调度模型的; ASMP_SCHED_ISSUE
   ports?                        ; 端口模型; ASMP_SCHED_PORTS=0 关
   max-distance                  ; #f | 离原序的最大距离; ASMP_SCHED_MAXDIST
   priority                      ; 'cp | 'pmin | 'blend; ASMP_SCHED_PRIO
   pressure-limit                ; 压力阈值 (gpr 虚拟寄存器数); ASMP_SCHED_PLIMIT
   mem-disambiguation?           ; 访存别名消歧; ASMP_SCHED_NOMEMDIS 关
   debug?                        ; 打印各区段的最大活跃数; ASMP_SCHED_DEBUG
   pressure-report?)             ; 打印跨调用活跃数; ASMP_SCHED_PRESSURE
  #:transparent)

;; x86/component/spec.rkt (只由 driver/wiring-x86.rkt 组装, 不在 system-config 里)
(struct x86-spec-config
  (data-dir                      ; 含 XED 表
   config-dir)                   ; 含 x86-assembler-names.rktd 与 x86-isa-levels.rktd
  #:transparent)

;; x86/component/decode.rkt (只由 driver/wiring-x86.rkt 组装): 解码表 xed-decode.rktd 所在目录
;; (driver/x86-xed-decode-gen.rkt 生成, 不入库) 与解码控制字段 (#f = x86/util/decode.rkt 的
;; default-controls; 否则 hasheq 字段 -> 值, 见那里的说明)
(struct x86-decode-config
  (data-dir
   controls)
  #:transparent)

;; ============================================================
;; 配置错误
;; ============================================================

;; 一条问题: setting 是环境变量名 ("ASMP_SCHED_ISSUE")、旗标 ("--sched-model") 或配置字段
;; ("<节>.<字段>", 如 "pipeline-schedule.model"); value 是给出的值 (字符串或路径);
;; reason 说明错在哪里
(struct config-problem (setting value reason) #:transparent)

(struct exn:fail:rktasm:config exn:fail (problems))

;; "<setting>=<value>: <reason>"
(define (config-problem->string p)
  (format "~a=~a: ~a" (config-problem-setting p) (config-problem-value p) (config-problem-reason p)))

;; problems 非空; 消息每条问题一行: "配置错误: <setting>=<value>: <reason>"
(define (raise-config-error problems)
  (raise (exn:fail:rktasm:config
          (string-join (for/list ([p (in-list problems)])
                         (string-append "配置错误: " (config-problem->string p)))
                       "\n")
          (current-continuation-marks)
          problems)))
