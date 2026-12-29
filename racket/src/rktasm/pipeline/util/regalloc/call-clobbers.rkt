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
         call-contracts-callee-writes?
         call-contracts-context-reads
         call-contracts-context-writes
         call-contracts-local-function?
         call-contracts-returns?
         call-contracts-indirect-targets
         direct-call-target)

;; by-name: hasheq 函数名 -> abi-config; platform: 外部与间接调用的 abi-config;
;; arg-reads / return-reads: hasheq 函数名 -> ((kind . 编号) ...), 有签名的函数按 in/out 槽
;; (abi-reads.rkt 用; 没有的按契约 ABI 的 args/return, 表里没有名字时的回退; 没有签名的函数
;; 的 return-reads 由 assembler/util/stages.rkt 另加 x1、v1-v3 后填进表);
;; memory-writes: hasheq 函数名 -> 'none | 'any, 被调方会不会写内存 (memory-effects.rkt 的
;; 摘要; 没有的按 'any, 用户定 IPA 提供之前按 "可写任意内存")
;; context-reads / context-writes: hasheq 函数名 -> ((x . 编号) ...), 函数 (含它直接调用、尾调用
;; 的函数) 读过、写过的上下文字段 (.context 的字段, 绑定到物理 GPR)。字段是函数族之间传值的
;; 寄存器, 不在签名与 ABI 的 args/return 里, 所以单列: 调用它的 bl 与到它的尾调用读它读过的,
;; 它的 ret 与它发出的尾调用读它写过的 (abi-reads.rkt), 调用它的 bl 改写它写过的
;; (interference.rkt)。表在驱动里建 (assembler/util/stages.rkt; 复审 r12 3-B、r13)
;; local-functions: 函数名的表 | #f, 本次构建 (这个源文件) 里定义、对它的 bl 在链接时一定
;; 直接绑定的函数 (不含导出的弱定义; 驱动里定); by-name 里另有
;; .asmp.extern abi= 声明的外部符号, 两者要分开时用 (上下文字段在 x16/x17 时跨外部调用的
;; 检查, contract-check.rkt)。#f: 没有给, 按 by-name 里有的算
;; noreturn: 不返回的函数名的表 (构建里带 noreturn 属性的、.asmp.extern noreturn 声明的)
;; address-taken: 构建里取了地址的函数名的表 (指令或数据按符号引用、不是直接分支的目标):
;; 间接的 blr、br 可以到它们
(struct call-contracts (by-name platform arg-reads-table return-reads-table memory-writes-table
                                context-reads-table context-writes-table local-functions noreturn
                                address-taken))

(define (make-call-contracts by-name platform #:arg-reads [arg-reads (hasheq)] #:return-reads [return-reads (hasheq)]
                             #:memory-writes [memory-writes (hasheq)]
                             #:context-reads [context-reads (hasheq)]
                             #:context-writes [context-writes (hasheq)]
                             #:local-functions [local-functions #f]
                             #:noreturn [noreturn '()]
                             #:address-taken [address-taken '()])
  (call-contracts by-name platform arg-reads return-reads memory-writes context-reads context-writes
                  local-functions noreturn address-taken))

;; 间接转移可以到的构建里的函数 (取了地址的)
(define (call-contracts-indirect-targets c)
  (if c (call-contracts-address-taken c) '()))

;; 名字为 name 的函数会不会返回 (#f: 间接调用, 不知道, 按会)
(define (call-contracts-returns? c name)
  (not (and c name (memq name (call-contracts-noreturn c)) #t)))

;; name 是不是本次构建里定义的函数 (#f: 间接调用, 不是)
(define (call-contracts-local-function? c name)
  (and c name
       (let ([local (call-contracts-local-functions c)])
         (if local
             (and (memq name local) #t)
             (and (hash-ref (call-contracts-by-name c) name #f) #t)))))

;; 函数 name (#f: 间接调用, 不知道被调方) 读过、写过的上下文字段
(define (call-contracts-context-reads c name)
  (if (and c name) (hash-ref (call-contracts-context-reads-table c) name '()) '()))
(define (call-contracts-context-writes c name)
  (if (and c name) (hash-ref (call-contracts-context-writes-table c) name '()) '()))

;; 直接调用 / 跳转的目标名字: 单个标号操作数、加数为 0; 否则 #f (按间接处理)。隐式读
;; (abi-reads.rkt) 与上下文字段的传递 (pipeline.rkt) 共用一个判定 (复审 r13 F11)
(define (direct-call-target ins)
  (define ops (ast-ins-operands ins))
  (and (= 1 (length ops)) (ast-label? (car ops)) (zero? (ast-label-addend (car ops)))
       (ast-label-name (car ops))))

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
     (cond
       [(saved-width-covers? cfg width) (reg-unpreserved cfg)]
       [else
        (define all (for/fold ([bs intbits-empty]) ([i (in-range (reg-class-config-num-regs cfg))])
                      (intbits-set bs i)))
        (intbits-subtract all (reg-class-config-fixed cfg))])]))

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
