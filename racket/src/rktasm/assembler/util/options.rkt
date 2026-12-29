#lang racket/base

;; assembler/util/options.rkt - 汇编器的设置与阶段
;;
;; as-options 是不可变结构: 命令行 (driver/as.rkt) 从 default-as-options 起逐个旗标
;; struct-copy, 库入口 assemble (assembler/component/assemble.rkt) 由关键字参数构造。
;; 别的模块经已有参数读取的设置 (abi-config-path、default-abi-name、current-source-comments)
;; 由组件按本结构 parameterize 装上; 字段为 #f 时沿用调用方当前的参数值。组件的配置
;; (调度模型等) 不在这里, 在系统配置 (system/util/config.rkt, docs/system-design.md §2.4)。

(require racket/list
         racket/set
         racket/string)

(provide (struct-out as-options)
         default-as-options
         stages
         stage->index
         should-run-stage?
         should-dump?
         resolve-input-syntax)

(struct as-options
  (;; 输出
   output-file                ; #f (stdout) | 路径: -o
   output-stdout?             ; --stdout: 即使给了 -o 也写 stdout
   public-abi-manifest-file   ; #f | 路径
   public-c-header-file       ; #f | 路径
   ;; 阶段控制
   stop-after                 ; 'parse | 'validate | 'cfg | 'regalloc | 'emit
   ;; 调试输出
   dump-flags                 ; (listof symbol): ast cfg liveness interference allocation
   verbose-level              ; 0 安静, 1 摘要, 2 详细
   emit-debug-lines?          ; -g: .file/.loc 行号与 DWARF
   emit-debug-reg-map?        ; --debug-reg-map: 虚拟寄存器映射注释
   keep-comments?             ; --keep-comments: 源尾注释透传 (装一张新的 current-source-comments)
   ;; 调度
   scheduler-all?             ; --sched: 调度全部函数
   scheduler-only             ; (setof symbol): --sched-only
   ;; 语法
   input-syntax               ; 'sexp | 'gnu | 'auto
   asm-syntax                 ; 'gnu | 'apple
   emit-cfi?                  ; --cfi
   skip-redundant-mov?        ; --elim
   merge-colocated-labels?    ; --merge-labels
   ;; 寄存器分配
   allow-spill?               ; --no-spill 关
   max-regalloc-iters         ; --max-iters
   regalloc-debug             ; --regalloc-debug 0-3
   ;; ABI
   default-abi                ; #f (沿用 default-abi-name) | symbol: --default-abi
   abi-config                 ; #f (沿用 abi-config-path) | 路径: --abi-config
   ;; IPA 调用约定克隆
   ipa-callconv-candidate-abis ; (listof symbol)
   ipa-callconv-min-savings
   ipa-callconv-report?
   ;; 格式
   format-mode                ; 'text | 'json | 'dot | 'sexp
   ;; 错误处理
   continue-on-error?
   show-hints?
   ;; 性能报告 (代替汇编输出)
   perf-report?
   ;; 检查开关
   skip-validation?           ; 跳过 Layer1/2/3 语法验证
   verify-save-load?          ; save!/load! 配对
   check-outside-function?    ; 函数外的指令
   verify-label-refs?         ; 标签引用
   verify-symbol-names?       ; 符号名合法性
   pedantic?                  ; 严格检查 (线性 fall-through)
   sp-write-policy            ; 源码直接写 sp: 'allow | 'warn | 'error
   ;; 两个参考汇编器都不认识的指令 (syntax/data/reference-unknown.rktd; 评审 2 V-11)
   unknown-instructions       ; 'inst (写成 .inst) | 'text (原样) | 'error (报错)
   ;; 栈帧分析的默认方式 (docs/frame-ir-design.md 4.11); 函数的 frame= 属性覆盖它
   frame-mode)                ; 'auto | 'strict | 'raw: --frame
  #:transparent)

(define default-as-options
  (as-options #f                   ; output-file
              #f                   ; output-stdout?
              #f                   ; public-abi-manifest-file
              #f                   ; public-c-header-file
              'emit                ; stop-after
              '()                  ; dump-flags
              0                    ; verbose-level
              #f                   ; emit-debug-lines?
              #f                   ; emit-debug-reg-map?
              #f                   ; keep-comments?
              #f                   ; scheduler-all?
              (set)                ; scheduler-only
              'auto                ; input-syntax (.s/.asm 为 gnu, 其余为 sexp; 评审 2 V-4)
              'gnu                 ; asm-syntax
              #f                   ; emit-cfi?
              #f                   ; skip-redundant-mov? (默认保留所有指令)
              #f                   ; merge-colocated-labels?
              #t                   ; allow-spill?
              10                   ; max-regalloc-iters
              0                    ; regalloc-debug
              #f                   ; default-abi
              #f                   ; abi-config
              '()                  ; ipa-callconv-candidate-abis
              1                    ; ipa-callconv-min-savings
              #f                   ; ipa-callconv-report?
              'text                ; format-mode
              #f                   ; continue-on-error?
              #t                   ; show-hints?
              #f                   ; perf-report?
              #f                   ; skip-validation?
              #t                   ; verify-save-load?
              #t                   ; check-outside-function?
              #t                   ; verify-label-refs?
              #t                   ; verify-symbol-names?
              #f                   ; pedantic? (默认关闭)
              'warn                ; sp-write-policy
              'inst                ; unknown-instructions
              'auto))              ; frame-mode

;; ============================================================
;; 阶段
;; ============================================================

(define stages '(parse validate cfg regalloc emit))

(define (stage->index stage)
  (define idx (index-of stages stage))
  (or idx (error 'stage->index "未知阶段: ~a" stage)))

(define (should-run-stage? opts stage)
  (<= (stage->index stage) (stage->index (as-options-stop-after opts))))

(define (should-dump? opts what)
  (member what (as-options-dump-flags opts)))

;; 'auto: .s/.asm 按 GNU 语法读, 其余按 S 表达式
(define (resolve-input-syntax opts input-file)
  (case (as-options-input-syntax opts)
    [(auto)
     (define path-str (string-downcase (format "~a" input-file)))
     (if (or (string-suffix? path-str ".s")
             (string-suffix? path-str ".asm"))
         'gnu
         'sexp)]
    [else (as-options-input-syntax opts)]))
