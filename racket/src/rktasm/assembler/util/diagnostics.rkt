#lang racket/base

;; assembler/util/diagnostics.rkt - 汇编器的诊断与调试输出文本 (纯; 打印由
;; assembler/component/assemble.rkt 做)
;;
;; - 错误与警告: 校验、标签引用、符号名、fall-through、写 sp、函数外指令、阶段错误汇总、
;;   内部错误
;; - IPA 调用约定报告行
;; --dump 与 --stop-after 的输出边算边打印 (冲突图转储中途出错时已打印的行留在输出里),
;; 在组件里。

(require "../../parser/util/frontend.rkt"
         "../../parser/util/ast.rkt"
         "../../syntax/util/validator.rkt"
         "../../semantic/util/control-flow.rkt"
         "../../semantic/util/ipa-callconv.rkt"
         (only-in "../../pipeline/util/regalloc/return-address.rkt"
                  lost-return-exit lost-return-how lost-return-call lost-return-certain?)
         (only-in "../../semantic/util/branch-info.rkt" extract-branch-target tail-call-target target-info)
         (only-in "../../semantic/util/tail-call-outs.rkt"
                  discarded-out-exit discarded-out-def discarded-out-formal)
         racket/match
         racket/string
         racket/pvector)

(provide format-validation-error
         format-label-ref-error
         format-symbol-name-error
         format-linear-fallthrough-warning
         format-end-fallthrough-error
         format-lost-return
         format-lost-callee-saved
         format-hand-restored-promise
         format-field-name-shadow
         format-frame-pointer-field
         format-tail-call-missing-out
         format-discarded-out
         format-sp-write-error
         format-frame-problem
         format-outside-function-error
         format-errors
         format-ipa-callconv-report-line
         format-internal-error)

;; ============================================================
;; 错误与警告
;; ============================================================

;; item: parse-result; show-hints?: 附上校验器的提示
(define (format-validation-error item show-hints?)
  (define ins (parse-result-instruction item))
  (define loc (parse-result-srcloc item))
  (define validation (parse-result-validation item))
  (define err (parse-result-parse-error item))

  (cond
    [(and err (eq? (parse-error-kind err) 'read))
     (format "~a: 读取错误: ~a"
             (format-srcloc loc)
             (parse-error-message err))]

    ;; 语法错误 (解析时抛出异常)
    [(and err (eq? (parse-error-kind err) 'syntax))
     (format "~a: 语法错误: ~a"
             (format-srcloc loc)
             (parse-error-message err))]

    [(and ins validation)
     (define mnem (validation-result-mnemonic validation))
     (define layer (validation-result-error-layer validation))
     (define msg (validation-result-error-message validation))
     (define hints (validation-result-hints validation))

     (define base-msg
       (format "~a: ~a: ~a"
               (format-srcloc loc)
               (ast->string ins)
               (or msg (format "~a 层验证失败" layer))))

     (if (and show-hints? (pair? hints))
         (string-append base-msg "\n"
                        (string-join
                         (for/list ([h (in-list hints)])
                           (format "  提示: ~a" (format-hint h)))
                         "\n"))
         base-msg)]

    ;; 前端在校验之前报的 (寄存器位置上的符号、标号位置上的寄存器名; 没有校验结果。原先落到
    ;; 下面, 只显示 "未知错误"; 评审 2 V-5)
    [err
     (if ins
         (format "~a: ~a: ~a" (format-srcloc loc) (ast->string ins) (parse-error-message err))
         (format "~a: ~a" (format-srcloc loc) (parse-error-message err)))]

    [else
     (format "~a: 未知错误" (format-srcloc loc))]))

;; 标签引用错误
(define (format-label-ref-error err show-hints?)
  (define label (label-ref-error-label err))
  (define ins (label-ref-error-instruction err))
  (define loc (label-ref-error-srcloc err))
  (define fn-name (label-ref-error-function-name err))
  (define defined (label-ref-error-defined-labels err))

  (define base-msg
    (format "~a: ~a: 未定义的标签 '~a'"
            (format-srcloc loc)
            (ast->string ins)
            label))

  (if (and show-hints? (pair? defined))
      (string-append base-msg "\n"
                     (format "  提示: 函数 ~a 中已定义的标签: ~a"
                             fn-name
                             (string-join (map symbol->string defined) ", ")))
      base-msg))

;; 符号名错误
(define (format-symbol-name-error err show-hints?)
  (define sym (symbol-name-error-symbol err))
  (define kind (symbol-name-error-kind err))
  (define fn-name (symbol-name-error-function-name err))
  (define reason (symbol-name-error-reason err))

  (define kind-str (case kind [(function) "函数"] [(label) "标签"]))
  (define sanitized (sanitize-symbol sym))

  (define base-msg
    (format "~a '~a': 符号名不合法" kind-str sym))

  (if show-hints?
      (string-append base-msg "\n"
                     (format "  提示: ~a" reason) "\n"
                     (format "  建议: 改为 '~a'" sanitized))
      base-msg))

;; 线性 fallthrough 警告
(define (format-linear-fallthrough-warning w)
  (define fn-name (linear-fallthrough-warning-function-name w))
  (define count (linear-fallthrough-warning-instruction-count w))
  (define last-ins (linear-fallthrough-warning-last-instruction w))
  (define loc (linear-fallthrough-warning-srcloc w))

  (define loc-str (if loc (format-srcloc loc) "<unknown>"))
  (define ins-str (if last-ins (ast->string last-ins) "<none>"))

  (format "~a: ~a: [pedantic] 函数 '~a' 可能 fall-through (~a 条指令，末尾无终止指令)"
          loc-str ins-str fn-name count))

;; 函数末尾落到函数之外 (control-flow.rkt function-end-fallthrough 的结果 e)
(define (format-end-fallthrough-error fn-name e)
  (define kind (car e))
  (define what (cadr e))
  (define loc (caddr e))
  (define loc-str (if loc (format-srcloc loc) "<unknown>"))
  (define detail
    (case kind
      [(empty) "函数体没有指令"]
      [(instruction) (format "最后一条指令 '~a' 之后控制继续往下" (ast->string what))]
      [(label) (format "有分支到末尾的标号 '~a', 它之后没有指令 (函数以 .inline 结尾时, 标号是展开体的出口)" what)]
      [else "最后一项是展开成指令的指示, 其后没有指令"]))
  (format "~a: 函数 '~a' 的末尾会落到函数之外: ~a。函数须以 ret、无条件跳转 (b、br) 或 brk/udf 结束; 最后一项确实不返回时 (调用不返回的函数) 给函数加 noreturn 属性, 被调用的是外部函数时也可以给它写 .asmp.extern 名字 noreturn"
          loc-str fn-name detail))

;; 没有 .save 的函数改写了 callee-saved 寄存器 (pipeline/util/regalloc/contract-check.rkt lost-callee-saved)
(define (format-lost-callee-saved fn names)
  (define loc (fn-get-info fn 'function-loc #f))
  (format "~a函数 '~a' 改写了 callee-saved 寄存器 ~a (手写的指令, 或它调用的函数按契约可以改写), 没有 .save, 也没有读过它们的原值: 返回后调用方的值变了。写 .save / .restore; 有意交给调用方时用 .context 字段, 或写 abi=naked"
          (if (and loc (srcloc-line loc)) (format "~a: " (format-srcloc loc)) "")
          (asm-function-name fn) names))

;; abi= 比平台多承诺的寄存器被改写, 又从帧里装载回来 (contract-check.rkt extra-promise-hand-restored)
(define (format-hand-restored-promise fn names)
  (define loc (fn-get-info fn 'function-loc #f))
  (format "~a函数 '~a' 的契约 (abi=~a) 要保住 ~a, 函数体改写了它们, 之后从自己的帧里装载回来, 汇编器认不出装载的是不是入口的值。要汇编器保存就写 .save / .restore"
          (if (and loc (srcloc-line loc)) (format "~a: " (format-srcloc loc)) "")
          (asm-function-name fn) (fn-get-info fn 'abi #f) names))

;; 与上下文字段同名、寄存器类别不同的虚拟寄存器 (stages.rkt)
(define (format-field-name-shadow fn id kind)
  (define loc (fn-get-info fn 'function-loc #f))
  (format "~a函数 '~a' 用了 ~a.~a, 而 '~a' 是它 import 的上下文的字段 (通用寄存器): ~a.~a 是本函数自己的虚拟寄存器, 与字段无关。给它换个名字"
          (if (and loc (srcloc-line loc)) (format "~a: " (format-srcloc loc)) "")
          (asm-function-name fn) kind id id kind id))

;; 上下文字段绑在 x29 (stages.rkt)
(define (format-frame-pointer-field fn field)
  (define loc (fn-get-info fn 'function-loc #f))
  (format "~a函数 '~a' import 的上下文字段 '~a' 绑在 x29 (帧指针): .frame、.save 与手写的帧记录改写或恢复它, 函数之间字段值的检查不查 x29, Apple 平台的 ABI 还要求 x29 总指向有效的帧记录。确实要这样用时保证字段的读写之间没有建帧的函数, 否则把字段绑到别的寄存器"
          (if (and loc (srcloc-line loc)) (format "~a: " (format-srcloc loc)) "")
          (asm-function-name fn) field))

;; 返回时 x30 已被调用改写 (pipeline/util/regalloc/return-address.rkt)
(define (format-lost-return fn-name p)
  (define exit (lost-return-exit p))
  (define certain? (lost-return-certain? p))
  (define (loc-of stmt) (let ([loc (ast-srcloc stmt)]) (if loc (format-srcloc loc) "<unknown>")))
  (define-values (what result advice)
    (case (lost-return-how p)
      [(return)
       (values (if certain? "从这里返回不到调用方" "从这里可能返回不到调用方")
               "控制会回到那次调用之后"
               (if certain? "" "; 经 br 走不到这条返回时没有问题"))]
      [(tail-call)
       (values "从这里尾调用时没有带着返回地址"
               "目标返回时控制会回到那次调用之后"
               (cond
                 [certain? "; 目标不返回时给它的 .function 加 noreturn 属性"]
                 [(tail-call-target exit (lambda (l) #f))
                  => (lambda (name) (format "; 目标不返回时写 .asmp.extern ~a noreturn" name))]
                 [else "; 目标不返回时改用 blr, 其后写 brk"]))]
      [else
       (values "从这里落入下一个函数时没有带着返回地址"
               "下一个函数不恢复 x30 就返回时, 控制会回到那次调用之后"
               "")]))
  (format "~a: ~a函数 '~a' ~a: x30 已被 ~a 处的调用 (~a) 改写, ~a。调用之前用 .save all 或 .save fp, lr 保存, 离开之前 .restore~a"
          (loc-of exit) (if (ast-ins? exit) (format "~a: " (ast->string exit)) "") fn-name what
          (loc-of (lost-return-call p)) (ast->string (lost-return-call p))
          result advice))

;; 尾调用与出参 (semantic/util/tail-call-outs.rkt)
(define (format-tail-call-missing-out fn-name ins target regs)
  (format "~a: ~a: 函数 '~a' 尾调用 '~a', 它的调用方从 ~a 读出参, 而 '~a' 不在那里返回值 (不是它的出参, 也不是它写的上下文字段)。改用 .call ~a (…), 把出参写好再 ret; 或给 '~a' 声明同样位置的出参"
          (format-srcloc (ast-srcloc ins)) (ast->string ins) fn-name target
          (string-join (for/list ([r (in-list regs)]) (format "~a~a" (car r) (cdr r))) ", ")
          target target target))
(define (format-discarded-out fn-name d)
  (define exit (discarded-out-exit d))
  (define target (tail-call-target exit (lambda (l) #f)))
  (define formal (ast->string (discarded-out-formal d)))
  (define return?   ; br x30
    (match (extract-branch-target exit)
      [(target-info 'register (? ast-reg? r)) (eqv? (ast-reg-id r) 30)]
      [_ #f]))
  (format "~a: ~a: 函数 '~a' 从这里~a, ~a 处写的出参 ~a 没有用: 不经 ret 离开时出参不搬进返回槽, ~a"
          (format-srcloc (ast-srcloc exit)) (ast->string exit) fn-name
          (if return? "返回" "尾调用")
          (format-srcloc (ast-srcloc (discarded-out-def d))) formal
          (if return?
              "改用 ret"
              (format "调用方读到的是~a返回的值。要返回 ~a, 改用调用再 ret"
                      (if target (format " '~a' " target) "目标") formal))))

;; 源码层 SP 写入诊断
(define (format-sp-write-error err)
  (define fn-name (sp-write-error-function-name err))
  (define ins (sp-write-error-instruction err))
  (define loc (sp-write-error-srcloc err))
  (define reason (sp-write-error-reason err))

  (define loc-str (if loc (format-srcloc loc) "<unknown>"))
  (format "~a: ~a: 函数 '~a' 直接写入 sp (~a)。请使用 .asmp.save/.asmp.restore 等栈管理指令"
          loc-str
          (ast->string ins)
          fn-name
          reason))

;; 栈帧分析认不出的 sp、x29 写法 (pipeline/util/regalloc/frame-lift.rkt; docs/frame-ir-design.md 4.11)
;; st: 语句; mode: 'auto | 'strict
(define (format-frame-problem fn-name mode st reason)
  (define loc (ast-srcloc st))
  (format "~a: ~a: 函数 '~a' (frame=~a) 的栈帧分析认不出这条: ~a。~a"
          (if loc (format-srcloc loc) "<unknown>")
          (ast->string st)
          fn-name mode reason
          (if (eq? mode 'strict)
              "改用 .save/.restore、.frame、.alloca, 或给函数标 frame=auto / frame=raw (没有属性行的函数用 --frame)"
              "改用 .save/.restore、.frame、.alloca, 或给函数标 frame=raw (不分析, 这个函数不能溢出到栈; 没有属性行的函数用 --frame raw)")))

;; 函数定义外的指令
;; switched-out: 前面换代码段时结束的函数 (名字 . 段项) | #f (stages.rkt; 评审 3 F-14)
(define (format-outside-function-error item [switched-out #f])
  (format "~a: ~a: 指令在函数定义外~a"
          (format-srcloc (ast-srcloc item)) (ast->string item)
          (if switched-out
              (format " (函数 ~a 在第 ~a 行换到代码段 ~a 时结束: 函数的代码不能分在两个代码段)"
                      (car switched-out) (srcloc-line (ast-srcloc (cdr switched-out)))
                      (ast-directive-name (cdr switched-out)))
              "")))

;; 一个阶段的错误汇总 (errors: pvector of string)
(define (format-errors errors stage)
  (if (pvector-empty? errors)
      ""
      (string-append
       (format "\n=== ~a 阶段错误 ===\n" stage)
       (string-join (pvector->list errors) "\n")
       "\n")))

(define (format-ipa-callconv-report-line report)
  (format "~a -> ~a: ~a cost ~a -> ~a cost ~a (save ~a move~a)"
          (callconv-selection-report-caller report)
          (callconv-selection-report-callee report)
          (callconv-selection-report-baseline-abi report)
          (callconv-selection-report-baseline-cost report)
          (callconv-selection-report-selected-abi report)
          (callconv-selection-report-selected-cost report)
          (callconv-selection-report-savings report)
          (if (= (callconv-selection-report-savings report) 1) "" "s")))

;; 内部错误 (未处理的异常) 的消息: 合约违规换成提示, 其余原样
(define (format-internal-error msg)
  (cond
    [(regexp-match #rx"^([^:]+): contract violation" msg)
     => (lambda (m)
          (format "内部错误: ~a 参数无效\n建议: 检查输入文件是否完整 (如缺少 end-function)" (cadr m)))]
    [else msg]))
