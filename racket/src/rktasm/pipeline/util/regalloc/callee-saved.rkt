#lang racket/base

;; ============================================================
;; pipeline/util/regalloc/callee-saved.rkt - 本函数要保住哪些寄存器 (纯)
;; ============================================================
;;
;; .save all 存哪些、显式 .save 列表查哪些、活跃分析里 .save/.restore all 读写哪些、溢出临时
;; 寄存器能不能用契约要保住的, 都按函数声明的契约的 preserved 算 (含 banned 的: banned 只是
;; 不分配, 手写指令、被调方、溢出代码照样会写)。分配用的有效 ABI 不行: 它把禁用的寄存器
;; (帧指针 x29、溢出临时 x16/x17、FPR/谓词临时) 移出了 preserved。
;; 评审 3 R-7/R-8/R-14 (R-16(a)): 原先三处三种算法: .save all 按有效 ABI 的可分配 ∩
;; preserved, 显式列表按契约的 preserved, 活跃分析按契约的可分配 ∩ preserved。

(require racket/intbits
         racket/pvector
         racket/intmap
         "../../../parser/util/ast.rkt"
         "../../../semantic/util/control-flow.rkt"
         "../../../semantic/util/use-def.rkt"
         "types.rkt"
         "spill-registers.rkt"
         "abi.rkt")

(provide contract-preserved
         contract-saved-width
         fn-save-lists
         fn-save-all?
         fn-save-listed?
         temp-excluded-preserved
         fn-physical-writes
         spill-temp-clobbers
         fn-own-field-regs)

;; 契约 preserved 的寄存器 (intbits); class: 'gpr | 'fpr | 'predicate
(define (contract-preserved abi class)
  (define cfg (abi-get-class-config abi class))
  (if cfg (reg-class-config-preserved cfg) intbits-empty))

;; 本函数要保住的值宽: FPR 取契约的 saved-width (AAPCS64 64, 128 / vl 的契约更宽), 调用改写集按
;; 它算 (call-clobbers.rkt); 其他类按整个寄存器 (#f)
(define (contract-saved-width abi class)
  (define cfg (abi-get-class-config abi class))
  (and cfg (eq? class 'fpr) (reg-class-config-saved-width cfg)))

;; 函数里各 .save 指示的参数: 寄存器列表或 'all
(define (fn-save-lists fn)
  (for*/list ([kv (in-intmap-pairs (asm-function-blocks fn))]
              [ins (in-pvector (basic-block-instructions (cdr kv)))]
              #:when (and (ast-directive? ins) (eq? (ast-directive-kind ins) 'save!)))
    (define args (ast-directive-args ins))
    (if (pair? args) (car args) '())))

(define (fn-save-all? fn)
  (and (memq 'all (fn-save-lists fn)) #t))

;; 显式 .save 列表里有没有 file 类的 n 号寄存器 (按寄存器堆: x16 与 w16 同一个)
(define (fn-save-listed? fn file n)
  (for*/or ([regs (in-list (fn-save-lists fn))]
            #:when (list? regs)
            [r (in-list regs)])
    (and (ast-reg? r)
         (eq? (register-kind-file (ast-reg-kind r)) file)
         (eqv? (ast-reg-id r) n))))

;; 溢出临时寄存器 (FPR、谓词、NEON 落脚) 要避开的契约寄存器: 有 .save all 时它存本函数写的
;; 契约寄存器 (含溢出代码写的), 不用避开; 否则避开契约要保住的全部
(define (temp-excluded-preserved fn abi class)
  (if (fn-save-all? fn) intbits-empty (contract-preserved abi class)))

;; 本函数写的物理寄存器: hash[(class . n) → #t], class 为 'gpr | 'fpr | 'predicate。
;; 写 = 指令的定义 (含 BL 隐式写的 x30) + .frame 写的 x29; 只读不算 (透传的上下文寄存器)
(define (fn-physical-writes fn)
  (for*/fold ([h (hash)])
             ([kv (in-intmap-pairs (asm-function-blocks fn))]
              [ins (in-pvector (basic-block-instructions (cdr kv)))])
    (cond
      [(and (ast-directive? ins) (eq? (ast-directive-kind ins) 'frame)) (hash-set h (cons 'gpr 29) #t)]
      [(ast-ins? ins)
       (for/fold ([h h]) ([d (in-list (use-def-flat-defs (extract-use-def ins)))])
         (define r (reg-ref->reg-id d))
         (if (and (not (reg-id-virtual? r)) (exact-integer? (reg-id-id r)))
             (hash-set h (cons (reg-id-class r) (reg-id-id r)) #t)
             h))]
      [else h])))

;; 溢出代码 (rewriter.rkt) 用 x16/x17 作临时寄存器、作越界槽与可伸缩区的地址寄存器。契约要
;; 保住它们时由 .save 存: .save all 收本函数写的契约寄存器, 显式列表要列出。返回两者都不存的
;; ("x16" ...): 最终函数 final-fn 写了、用户代码 user-fn (分配之前) 没写、契约要保住、没有
;; .save all、显式列表也没列的。用户代码自己写的由显式列表检查管, 没有 .save 时是用户的事
;; (评审 3 R-8: 原先溢出禁用 x16/x17 并把它们移出有效 ABI 的 preserved, .save all 不存,
;; 溢出代码照写, 调用方的 x16/x17 被改)
(define (spill-temp-clobbers user-fn final-fn abi)
  (cond
    [(fn-save-all? final-fn) '()]
    [else
     (define user (fn-physical-writes user-fn))
     (define final (fn-physical-writes final-fn))
     (define kept (contract-preserved abi 'gpr))
     (for/list ([n (in-list gpr-spill-temps)]
                #:when (intbits-ref kept n)
                #:when (hash-ref final (cons 'gpr n) #f)
                #:unless (hash-ref user (cons 'gpr n) #f)
                #:unless (fn-save-listed? final-fn 'gpr n))
       (format "x~a" n))]))

;; ------------------------------------------------------------
;; 上下文字段与显式 .save 列表 (复审 r14 R4、r17; docs/abi-contract.md 第 6 节)
;; ------------------------------------------------------------
;; import 了上下文的函数的字段寄存器 (GPR 编号; x29、x30 除外)。显式 .save 列表的漏存检查
;; (save-load.rkt explicit-save-missing) 不要求列出它们: 字段是函数族之间传值的寄存器, 写
;; callee-saved 字段交给调用方的族内函数本来就不该恢复它; 原先这种函数写显式列表时报
;; "改写了 callee-saved 寄存器 x19", 写不出来。
;; .save all 不看字段: callee-saved 的字段寄存器与别的 callee-saved 一样存取 (谁拥有字段、
;; 库的边界上由谁恢复调用者的寄存器, 从导出与否判断不出来; 复审 r17 F1-F4、F7)。
(define (fn-own-field-regs fn)
  (for/list ([n (in-list (fn-get-info fn 'context-regs '()))] #:unless (memv n '(29 30))) n))
