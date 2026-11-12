#lang racket/base

;; ============================================================
;; pipeline/util/regalloc/call-clobbers.rkt - 调用会改写的寄存器 (纯)
;; ============================================================
;;
;; 一条调用指令 (BL、BLR、BLRAA ...) 返回后, 类 class ('gpr | 'fpr | 'predicate) 里
;; 哪些寄存器可能已被改写。跨调用活着的值不能放在这些寄存器里 (分配的干涉、NEON 溢出
;; 落脚), 本函数要保存的寄存器里落在这些寄存器上的要由 .save all 保存。
;;
;; 按被调方的契约 (docs/abi-contract.md; 用户定 "三类": caller-saved / preserved /
;; fixed): 改写集 = num-regs 之内去掉 preserved 与 fixed; 值的宽度超过契约的 saved-width
;; 时 preserved 也算改写 (AAPCS64 只保 d8-d15, 评审 2 R-3)。fixed (never-change) 被调方
;; 全程不写, 全宽保住。
;;
;; 被调方契约 (call-contracts): 构建里的函数取它编译时用的 ABI (声明的 abi=, 没有声明的
;; 取默认 ABI); .asmp.extern abi= 声明的外部符号取声明的; 其余 (外部符号、BLR/BR 间接
;; 调用) 取平台 AAPCS64 —— 外部代码只遵守平台约定 (评审 2 R-14: 原先按调用方自己的 ABI
;; 算, omul 一类调用方把跨调用的值放进 C 函数会写的寄存器)。x30 由调用指令本身写, 不在
;; 这里 (见 interference.rkt lr-clobber)。

(require racket/intbits
         racket/intmap
         racket/pvector
         "../../../parser/util/ast.rkt"
         (only-in "../../../semantic/util/branch-info.rkt" call-instruction?)
         (only-in "../../../semantic/util/control-flow.rkt" asm-function-blocks basic-block-instructions)
         "abi.rkt")

(provide (struct-out call-contracts)
         make-call-contracts
         callee-contract
         contract-of
         abi-unpreserved
         call-clobbers
         fn-call-clobbers
         abi-arg-pairs
         abi-return-pairs
         call-contracts-arg-reads
         call-contracts-return-reads
         call-contracts-function?
         call-contracts-callee-writes?)

;; by-name: hasheq 函数名 -> abi-config; platform: 外部与间接调用的 abi-config;
;; arg-reads / return-reads: hasheq 函数名 -> ((kind . 编号) ...), 有签名的函数按 in/out 槽
;; (abi-reads.rkt 用; 没有的按契约 ABI 的 args/return);
;; memory-writes: hasheq 函数名 -> 'none | 'any, 被调方会不会写内存 (memory-effects.rkt 的
;; 摘要; 没有的按 'any, 用户定 IPA 提供之前按 "可写任意内存")
(struct call-contracts (by-name platform arg-reads-table return-reads-table memory-writes-table))

(define (make-call-contracts by-name platform #:arg-reads [arg-reads (hasheq)] #:return-reads [return-reads (hasheq)]
                             #:memory-writes [memory-writes (hasheq)])
  (call-contracts by-name platform arg-reads return-reads memory-writes))

;; 调用 name (间接调用为 #f) 会不会写内存
(define (call-contracts-callee-writes? c name)
  (not (and c name (eq? (hash-ref (call-contracts-memory-writes-table c) name 'any) 'none))))

;; ABI 的参数 / 返回寄存器 -> ((kind . 编号) ...)
(define (class-pairs abi sel)
  (for*/list ([class (in-list '(gpr fpr predicate))]
              [cfg (in-value (abi-get-class-config abi class))]
              #:when cfg
              [n (in-list (sel cfg))])
    (cons (register-file-kind class) n)))
(define (abi-arg-pairs abi) (class-pairs abi reg-class-config-arg-regs))
(define (abi-return-pairs abi) (class-pairs abi reg-class-config-return-regs))

;; 调用 name 时读的寄存器 (name 为 #f: 间接调用); 不认识的按平台 args 加 x8 (间接返回值地址)
(define (call-contracts-arg-reads c name)
  (cond
    [(and name (hash-ref (call-contracts-arg-reads* c) name #f))]
    [(and name (hash-ref (call-contracts-by-name c) name #f)) => abi-arg-pairs]
    [else (cons '(x . 8) (abi-arg-pairs (call-contracts-platform c)))]))
;; 函数 name 返回时读的寄存器
(define (call-contracts-return-reads c name)
  (cond
    [(hash-ref (call-contracts-return-reads* c) name #f)]
    [(hash-ref (call-contracts-by-name c) name #f) => abi-return-pairs]
    [else (abi-return-pairs (call-contracts-platform c))]))
(define (call-contracts-function? c name)
  (and (hash-ref (call-contracts-by-name c) name #f) #t))
(define (call-contracts-arg-reads* c) (call-contracts-arg-reads-table c))
(define (call-contracts-return-reads* c) (call-contracts-return-reads-table c))

;; 调用指令的被调方契约
(define (callee-contract contracts ins)
  (define ops (ast-ins-operands ins))
  (contract-of contracts (and (pair? ops) (ast-label? (car ops)) (ast-label-name (car ops)))))

;; 名字为 name 的被调方的契约 (name 为 #f: 间接调用, 取平台)
(define (contract-of contracts name)
  (cond
    [(not contracts) arm64-abi]
    [(and name (hash-ref (call-contracts-by-name contracts) name #f))]
    [else (call-contracts-platform contracts)]))

;; ABI 在 class 上调用之后不保住的寄存器: num-regs 之内去掉 preserved 与 fixed; 宽度
;; width 的值 (64、128、'vl, #f 为不超过 64) 超出 saved-width 时 preserved 也算
(define (abi-unpreserved abi class #:width [width #f])
  (define cfg (abi-get-class-config abi class))
  (cond
    [(not cfg) intbits-empty]
    [else
     (define all (for/fold ([bs intbits-empty]) ([i (in-range (reg-class-config-num-regs cfg))])
                   (intbits-set bs i)))
     (define kept
       (if (saved-width-covers? cfg width)
           (intbits-union (reg-class-config-preserved cfg) (reg-class-config-fixed cfg))
           (reg-class-config-fixed cfg)))
     (intbits-subtract all kept)]))

;; ins: 调用指令; contracts: call-contracts (#f 时一律按平台 AAPCS64)
(define (call-clobbers ins contracts class #:width [width #f])
  (unless (and (ast-ins? ins) (call-instruction? ins))
    (raise-argument-error 'call-clobbers "调用指令" ins))
  (abi-unpreserved (callee-contract contracts ins) class #:width width))

;; 函数 fn 里各调用改写的寄存器的并。.save all 的收集、显式 .save 列表的检查 (save-load.rkt)
;; 与 GPR 溢出的 NEON 落脚 (rewriter.rkt) 共用; width 是要保住的值宽 (FPR: 本函数契约的
;; saved-width, 或 NEON 落脚的 64)。评审 2 S-7: 原先三处各写一遍循环, 显式列表的检查不带
;; 宽度, 本函数要保住 128 位、被调方只保 64 位时 v8-v15 的高位漏报
(define (fn-call-clobbers fn contracts class #:width [width #f])
  (for*/fold ([bs intbits-empty])
             ([kv (in-intmap-pairs (asm-function-blocks fn))]
              [ins (in-pvector (basic-block-instructions (cdr kv)))]
              #:when (and (ast-ins? ins) (call-instruction? ins)))
    (intbits-union bs (call-clobbers ins contracts class #:width width))))
