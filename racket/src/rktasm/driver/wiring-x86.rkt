#lang racket/base

;; driver/wiring-x86.rkt - x86 入口的装配 (docs/system-design.md §2.3): 实例化时把只含 x86-spec、
;; x86-decode 与 x86-schedule 三个接口的系统设为 current-system 的值 (解码表与 x86-spec 的表同在 x86/data)。
;; x86 入口 (driver/x86-as.rkt、driver/x86-disasm.rkt) 与 x86 的测试 require 本模块; AArch64 的组件由 driver/wiring.rkt 装, 两者互不装载 (评审 1 R4-2: 原先同一个装配
;; 让 x86 入口装载全部 AArch64 组件与系统寄存器表, x86-as 装载的 rktasm 模块 67 个, 拆开后 10 个)。
;; 本模块只 require x86/ 与 system/ 的模块 (test/structure-test.rkt 查): 调度模型的文件由
;; x86/component/schedule.rkt 自己读, 目录由这里经配置节给它 (与 x86-spec 读 x86/data 同形),
;; 模型文件的格式是两条管线共用的 pipeline/util/sched-model.rkt。

(require racket/runtime-path racket/string racket/list
         "../x86/component/spec.rkt"
         "../x86/component/decode.rkt"
         "../x86/component/schedule.rkt"
         "../system/util/system.rkt"
         "../system/util/config.rkt")

(provide x86-sched-model-dir
         default-x86-schedule
         x86-schedule-from-environment
         x86-schedule-selection-from-environment
         x86-schedule-names
         make-x86-system
         install-x86-system!)

(define-runtime-path default-x86-data-dir "../x86/data")
(define-runtime-path default-x86-config-dir "../config")

;; 环境变量 (与 wiring.rkt 的 ASMP_* 同地位, 在装配层读, §2.3):
;;   ASMP_X86_DATA     生成表 (xed-x86.rktd、xed-decode.rktd) 所在目录; 默认 x86/data
;;   ASMP_X86_CONFIG   配置数据 (x86-isa-levels.rktd、x86-abi.rktd 等) 所在目录; 默认 config
;; 两者都不存在时不在这里报错: 表缺失由组件按 x86/util/data-file.rkt 报 (指出再生成命令),
;; 配置缺失由读它的组件报。给的是空串时按未设处理。
(define (dir-from-env name default)
  (define text (getenv name))
  (if (and text (not (string=? text ""))) (string->path text) default))
(define x86-data-dir (dir-from-env "ASMP_X86_DATA" default-x86-data-dir))
(define x86-config-dir (dir-from-env "ASMP_X86_CONFIG" default-x86-config-dir))
;; 驱动也从这里取目录: 配置数据不只组件读 (驱动读 x86-abi.rktd、x86-object-formats.rktd、
;; x86-diagnostics.rktd), 两边必须是同一个目录, 否则 ASMP_X86_CONFIG 只搬走一半。
(provide x86-data-dir x86-config-dir)

;; 调度模型的目录: 名字解析为 <x86-sched-model-dir>/<名字>.rktd (sched-model-path, 规则在
;; pipeline/util/sched-model.rkt); 与 AArch64 侧同一个目录 (driver/wiring.rkt 的 sched-model-dir),
;; 同一个文件格式
(define-runtime-path rktasm-dir "..")
(define x86-sched-model-dir (build-path (simplify-path rktasm-dir #f) "data"))

;; x86 的默认调度模型: lan-11 (Ryzen 9 9950X, Zen 5) 实测的 data/latency-znver5.rktd。
;; AArch64 侧的默认 (内置 apple-m) 不受影响。名字是文件名去掉后缀 (模型自己的名字是 znver5,
;; 见文件里的 (name . znver5))。
(define default-x86-sched-model-name "latency-znver5")
;; 默认模型名的 setting 一栏: 诊断里写成 <节>.<字段> (docs/system-design.md §6)
(define default-x86-sched-model-setting "x86-schedule.model")

;; 默认的调度节配置 (system/util/config.rkt 的 x86-schedule-config)。
;; pressure-limits: 分配器不切分活跃区间, 池是 GPR 15、向量 16 (.simd avx512 时 32)、掩码 7;
;; 上限取比池小两个, 超过就按"净释放寄存器最多"挑, 以免调度把值挤进帧槽。
;; load-latency-mnemonic: 读内存的指令在本目标上是一条宏操作 (load-op 融合, 本轮实测),
;; 其延迟 = 助记符的延迟 + 模型里 `*load*` 一项的延迟。
;; 模型文件在这里不读: 组件在真要调度时才读一次 (不调度的运行不读文件)。
(define default-gpr-pressure-limit 13)
(define default-pressure-limits
  `((gpr . ,default-gpr-pressure-limit) (vec . 14) (k . 5)))
(define (default-x86-schedule [model #f] [setting #f])
  (x86-schedule-config (or model default-x86-sched-model-name)
                       x86-sched-model-dir
                       (or setting default-x86-sched-model-setting)
                       #f          ; identity?
                       #f          ; issue-width: 取模型的
                       #t          ; ports?
                       #f          ; max-distance
                       'cp         ; priority
                       default-pressure-limits
                       #t          ; mem-disambiguation?
                       '*load*     ; load-latency-mnemonic
                       'ld         ; load-port
                       'st         ; store-port
                       #f))        ; debug?

;; 环境变量 (名字与含义同 AArch64 侧, driver/wiring.rkt 的 config-from-environment):
;;   ASMP_SCHED_MODEL   模型名或路径。设了它 (或给了 --sched-model) 的运行在读完旗标之后立刻读这个
;;                      文件, 哪怕这次一个函数也不调度: 名字是这次运行自己给的, 解析不了是这次调用的
;;                      错 (driver/x86-as.rkt 那一处 unless; AArch64 侧的同名变量在配置期装载, 同样如此)。
;;                      默认的那个模型相反, 只在真要调度时读。
;;   ASMP_SCHED_IDENTITY、ASMP_SCHED_DEBUG、ASMP_SCHED_NOMEMDIS   开关, 只取 1
;;   ASMP_SCHED_PORTS   0 | 1
;;   ASMP_SCHED_PRIO    cp | pmin | blend
;;   ASMP_SCHED_ISSUE   正整数
;;   ASMP_SCHED_MAXDIST 非负整数
;;   ASMP_SCHED_PLIMIT  非负整数; 给的是 GPR 的上限, 向量与掩码按默认值的差额跟着动
;; 先查完全部变量, 有不合法的值时一次抛出, 不退回默认值。
(define (x86-schedule-from-environment cfg)
  (collect-problems
   (lambda (problem!)
     (define-values (choice number) (make-env-reader problem! getenv))
     (define (switch name on default) (choice name `(("1" . ,on)) default switch-reason))
     (define model (getenv "ASMP_SCHED_MODEL"))
     (define limits (x86-schedule-config-pressure-limits cfg))
     (define gpr-limit (cond [(assq 'gpr limits) => cdr] [else default-gpr-pressure-limit]))
     (define new-gpr (number "ASMP_SCHED_PLIMIT" exact-nonnegative-integer? "非负整数" gpr-limit))
     (struct-copy
      x86-schedule-config cfg
      [model (or model (x86-schedule-config-model cfg))]
      [model-setting (if model "ASMP_SCHED_MODEL" (x86-schedule-config-model-setting cfg))]
      [identity? (switch "ASMP_SCHED_IDENTITY" #t (x86-schedule-config-identity? cfg))]
      [issue-width (number "ASMP_SCHED_ISSUE" exact-positive-integer? "正整数"
                           (x86-schedule-config-issue-width cfg))]
      [ports? (choice "ASMP_SCHED_PORTS" '(("0" . #f) ("1" . #t)) (x86-schedule-config-ports? cfg))]
      [max-distance (number "ASMP_SCHED_MAXDIST" exact-nonnegative-integer? "非负整数"
                            (x86-schedule-config-max-distance cfg))]
      [priority (choice "ASMP_SCHED_PRIO" '(("cp" . cp) ("pmin" . pmin) ("blend" . blend))
                        (x86-schedule-config-priority cfg))]
      [pressure-limits (for/list ([l limits])
                         (cons (car l) (max 0 (+ (cdr l) (- new-gpr gpr-limit)))))]
      [mem-disambiguation? (switch "ASMP_SCHED_NOMEMDIS" #f (x86-schedule-config-mem-disambiguation? cfg))]
      [debug? (switch "ASMP_SCHED_DEBUG" #t (x86-schedule-config-debug? cfg))]))))

;; "fn1,fn2" -> (listof 函数名); 空名是配置错误。--sched-only 与 ASMP_SCHED_ONLY 的值走同一条
;; 校验 (评审: 旗标原先不查空名, 诊断里的函数名是空的)
(define (x86-schedule-names text setting problem!)
  (cond
    [(not text) '()]
    [(member "" (string-split text "," #:trim? #f))
     (problem! setting text "应为逗号分隔的函数名, 不含空名")
     '()]
    [else (map string->symbol (string-split text ","))]))

;; 哪些函数调度: ASMP_SCHED=1 全调度, ASMP_SCHED_ONLY=fn1,fn2 只调度这些 (与旗标取并集,
;; driver/x86-as.rkt 把 --sched-only 的原文按 flag-names 传进来)。-> (cons all? (listof 函数名))
(define (x86-schedule-selection-from-environment all? flag-names)
  (collect-problems
   (lambda (problem!)
     (define-values (choice _number) (make-env-reader problem! getenv))
     (define from-flags
       (append* (for/list ([t flag-names]) (x86-schedule-names t "--sched-only" problem!))))
     (define from-env (x86-schedule-names (getenv "ASMP_SCHED_ONLY") "ASMP_SCHED_ONLY" problem!))
     (cons (choice "ASMP_SCHED" '(("1" . #t)) all? switch-reason)
           (append from-flags from-env)))))

;; 系统: 调度节可由调用方给 (driver/x86-as.rkt 按旗标与环境变量定), 不给时用默认节。
(define (make-x86-system [schedule (default-x86-schedule)])
  (system (hasheq 'x86-spec (make-x86-spec-implementation (x86-spec-config x86-data-dir x86-config-dir))
                  'x86-decode (make-x86-decode-implementation (x86-decode-config x86-data-dir #f))
                  'x86-schedule (make-x86-schedule-implementation schedule))))

;; current-system 只在装配处设 (docs/system-design.md §3 规则 3): 入口读完旗标后调这个,
;; 不自己设参数。
(define (install-x86-system! [schedule (default-x86-schedule)])
  (current-system (make-x86-system schedule)))

;; 模块实例化即装好默认系统 (入口与测试 require 本模块就能用; x86-as 在读完旗标后再装一次)
(install-x86-system!)
