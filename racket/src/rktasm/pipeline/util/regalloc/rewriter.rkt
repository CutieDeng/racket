#lang racket

;; ============================================================
;; pipeline/regalloc/rewriter.rkt - 指令重写
;; ============================================================

(require "../../../semantic/util/control-flow.rkt"
         "../../../semantic/util/use-def.rkt"
         (only-in "../../../semantic/util/branch-info.rkt" call-instruction?)
         (only-in "../../../grammar/util/use-def.rkt" register-constraints/cached instruction-match)
         (only-in "../../../grammar/util/store.rkt" current-grammar)
         "../../../parser/util/ast.rkt"
         "types.rkt"
         "allocator.rkt"
         "abi.rkt"
         "abi-infer.rkt"
         "liveness.rkt"
         "sve-spill.rkt"
         racket/pvector
         racket/intmap
         racket/intbits)

(provide
  rewrite-function
  fpr-spill-temps-needed
  fpr-spill-temp-pool
  pred-spill-temps-needed
  pred-spill-temp-pool
  compute-frame-size
  compute-spill-slots
  format-spill-slots
  detect-frame-pointer)

;; ============================================================
;; 栈帧布局
;; ============================================================

;; 检测函数是否建立了 frame pointer
;; 方式 1: (: save! ...) + (mov x29 sp) / (mov fp sp)
;; 方式 2: (stp x29 x30 (sp -16 !)) + (mov x29 sp) / (mov fp sp)
;; 返回 'fp-established 如果检测到
;; 返回 #f 否则 - 此时禁用基于栈的 spilling
(define (detect-frame-pointer fn)
  (define entry-bb (fn-entry-block fn))
  (and entry-bb
       (let ([instructions (basic-block-instructions entry-bb)])
         ;; 检查是否有 (: save ...) 指令
         (define has-save!?
           (for/or ([i (in-range (min 5 (pvector-length instructions)))])
             (define ins (pvector-ref instructions i))
             (and (ast-directive? ins)
                  (eq? (ast-directive-kind ins) 'save!))))

         ;; 检查是否有手动的 stp x29 x30 [sp, #-16]! 序言
         (define has-manual-prologue?
           (for/or ([i (in-range (min 5 (pvector-length instructions)))])
             (define ins (pvector-ref instructions i))
             (and (ast-ins? ins)
                  (eq? (ast-ins-mnemonic ins) 'stp)
                  (let ([ops (ast-ins-operands ins)])
                    (and (>= (length ops) 3)
                         (ast-reg? (car ops))
                         (ast-reg? (cadr ops))
                         (ast-mem? (caddr ops))
                         (let ([r1 (car ops)]
                               [r2 (cadr ops)]
                               [mem (caddr ops)])
                           ;; 检查是 x29 x30 或 fp lr
                           (and (or (and (eq? (ast-reg-kind r1) 'x)
                                         (or (eq? (ast-reg-id r1) 29)
                                             (eq? (ast-reg-id r1) 'fp)))
                                    (eq? (ast-reg-id r1) 'fp))
                                (or (and (eq? (ast-reg-kind r2) 'x)
                                         (or (eq? (ast-reg-id r2) 30)
                                             (eq? (ast-reg-id r2) 'lr)))
                                    (eq? (ast-reg-id r2) 'lr))
                                ;; 检查内存操作数是 pre-index 到 sp
                                (eq? (ast-mem-index-mode mem) 'pre)
                                (ast-reg? (ast-mem-base mem))
                                (eq? (ast-reg-id (ast-mem-base mem)) 'sp))))))))

         ;; 只有在有 save! 或手动序言的情况下才检查 mov fp sp
         (and (or has-save!? has-manual-prologue?)
              (for/or ([i (in-range (min 10 (pvector-length instructions)))])
                (define ins (pvector-ref instructions i))
                (and (ast-ins? ins)
                     (eq? (ast-ins-mnemonic ins) 'mov)
                     (let ([ops (ast-ins-operands ins)])
                       (and (= (length ops) 2)
                            (ast-reg? (car ops))
                            (ast-reg? (cadr ops))
                            (let ([dst (car ops)]
                                  [src (cadr ops)])
                              (and (or (and (eq? (ast-reg-kind dst) 'x)
                                            (eq? (ast-reg-id dst) 29))
                                       (eq? (ast-reg-id dst) 'fp))
                                   (eq? (ast-reg-id src) 'sp)
                                   'fp-established))))))))))

;; base: 槽位起始偏移 (前几轮已预留的溢出区字节数, 见 rewrite-function)
(define (compute-spill-slots spilled-regs #:base [base 0])
  (define current-offset base)
  (for/fold ([slots (pvector-empty)])
            ([reg (in-pvector spilled-regs)])
    (define size (case (reg-id-width reg)
                   [(8) 1] [(16) 2] [(32) 4] [(64) 8] [(128) 16] [else 8]))
    (define aligned-offset (* (quotient (+ current-offset (sub1 size)) size) size))
    (set! current-offset (+ aligned-offset size))
    (pvector-cons-right slots (spill-slot aligned-offset size reg))))

(define (compute-frame-size spill-slots #:extra-size [extra 0])
  (define spill-size
    (if (pvector-empty? spill-slots) 0
        (let ([last-slot (pvector-ref spill-slots (sub1 (pvector-length spill-slots)))])
          (+ (spill-slot-offset last-slot) (spill-slot-size last-slot)))))
  (* (quotient (+ spill-size extra 15) 16) 16))

(define (sp-reg)
  (ast-reg 'x 'sp #f #f #f #f no-srcloc))

(define (make-sp-adjust-instruction mnemonic amount [loc no-srcloc])
  (ast-ins mnemonic #f
           (list (sp-reg)
                 (sp-reg)
                 (ast-imm amount no-srcloc))
           loc))

;; ============================================================
;; 重物化 (rematerialization)
;; ============================================================
;;
;; 一个被溢出的虚拟寄存器，若其值可由"无寄存器输入的立即数指令链"
;; (movz/movn 起头 + 可选 movk) 重建，则不必分配栈槽 spill/reload，
;; 而是在每个使用点重新执行该指令链 (重物化)。这消除了 spill store、
;; 栈槽，并把每次 4-cyc 的 reload 换成 1-3 条无访存的 mov。
;;
;; 安全条件 (总是正确)：
;;   - 该虚拟寄存器被溢出且属 gpr；
;;   - 其所有 def 都是 movz/movn/movk 且除目的寄存器外无寄存器操作数；
;;   - 这些 def 是同一基本块里的一条链: 恰好一条 movz/movn 起头, 其后只有 movk
;;     (两条路径各自 movz 时, 值取决于走了哪条路, 重放不出来; 评审 1 R5-3)；
;;   - 其所有 def 位置 < 其所有 use 位置 (整条链先构建后使用，
;;     故重建完整链在任意使用点都等于原值)。

;; 判断指令是否是"仅立即数输入"的 mov (movz/movn/movk)
(define (immediate-mov-ins? ins)
  (match ins
    [(ast-ins mnem _ operands _)
     (and (memq mnem '(movz movn movk))
          ;; 恰好一个寄存器操作数 (目的寄存器)
          (= 1 (for/sum ([op (in-list operands)]) (if (ast-reg? op) 1 0))))]
    [_ #f]))

;; 分析函数，返回 (values remat-map remat-def-set)
;;   remat-map    : reg-om[reg-id -> (listof ast-ins)]  重建配方 (按序)
;;   remat-def-set: hasheq[ast-ins -> #t]  构成配方的 def 指令 (重写时删除)
(define (analyze-remat fn spilled)
  (define spilled-set
    (for/fold ([m reg-om-empty])
              ([r (in-pvector spilled)])
      (reg-om-set m r #t)))
  (define def-info (make-hash))      ; reg-id -> (listof (cons pos ins))
  (define use-min (make-hash))       ; reg-id -> 最早 use 位置
  (define all-immediate (make-hash)) ; reg-id -> 是否所有 def 都是 immediate-mov
  (define def-block (make-hash))     ; reg-id -> def 所在块 (多个块时为 'many)
  (define pos (box 0))
  (fn-for-each-block fn
    (lambda (block)
      (define bb (basic-block-id block))
      (for ([ins (in-pvector (basic-block-instructions block))])
        (when (ast-ins? ins)
          (define p (unbox pos))
          (define ud (extract-use-def ins))
          (define imm? (immediate-mov-ins? ins))
          (define def-ids
            (for/list ([dref (in-list (use-def-flat-defs ud))])
              (reg-ref->reg-id dref)))
          (for ([rid (in-list def-ids)])
            (when (reg-id-virtual? rid)
              (hash-update! def-info rid (lambda (l) (cons (cons p ins) l)) '())
              (hash-update! def-block rid (lambda (b) (if (equal? b bb) b 'many)) bb)
              (hash-update! all-immediate rid (lambda (b) (and b imm?)) #t)))
          (for ([uref (in-list (use-def-flat-uses ud))])
            (define rid (reg-ref->reg-id uref))
            (when (reg-id-virtual? rid)
              ;; movk 会读取自身目的寄存器，属链内自用，不计为 use
              (unless (and imm? (member rid def-ids))
                (hash-update! use-min rid (lambda (mn) (min mn p)) p)))))
        (set-box! pos (add1 (unbox pos))))))
  (define remat-def-set (make-hasheq))
  (define remat-map
    (for/fold ([m reg-om-empty])
              ([(rid defs) (in-hash def-info)])
      (cond
        [(and (reg-om-ref spilled-set rid #f)
              (hash-ref all-immediate rid #f)
              (eq? (reg-id-class rid) 'gpr))
         (define sorted (sort defs < #:key car))
         (define max-def-pos (car (last sorted)))
         (define min-use (hash-ref use-min rid #f))
         (define chain? (and (not (eq? (hash-ref def-block rid) 'many))
                             (memq (ast-ins-mnemonic (cdar sorted)) '(movz movn))
                             (for/and ([pi (in-list (cdr sorted))])
                               (eq? (ast-ins-mnemonic (cdr pi)) 'movk))))
         (cond
           [(and chain? min-use (< max-def-pos min-use))
            (for ([pi (in-list sorted)]) (hash-set! remat-def-set (cdr pi) #t))
            (reg-om-set m rid (map cdr sorted))]
           [else m])]
        [else m])))
  (values remat-map remat-def-set))

;; 把配方按序重建到物理临时寄存器 temp-num (把配方里目的虚拟寄存器替换为 temp)
(define (rewrite-remat-recipe recipe orig-reg temp-num loc)
  (define vid (reg-id-id orig-reg))
  (for/list ([rins (in-list recipe)])
    (match rins
      [(ast-ins mnem suffix operands _)
       (ast-ins mnem suffix
                (map (lambda (op)
                       (match op
                         [(ast-reg kind id gs idx el pm l)
                          (if (equal? id vid)
                              (ast-reg kind temp-num gs idx el pm l)
                              op)]
                         [_ op]))
                     operands)
                loc)]
      [_ rins])))

;; ============================================================
;; 指令重写
;; ============================================================

;; 溢出重写的上下文: FPR/谓词溢出临时寄存器 (分配时已禁用, 见 fpr-spill-temps-needed),
;; 可伸缩溢出区的基址偏移 S (Xb = fp - S) 与 z 槽个数 (sve-spill.rkt)
(struct spill-ctx (fpr-temps pred-temps sve-base sve-nz))

;; fpr-temps / pred-temps: FPR、谓词溢出临时寄存器 (分配时已禁用)
(define (rewrite-function fn alloc-result #:abi [abi arm64-abi] #:abi-info-map [abi-info-map #f]
                          #:fpr-temps [fpr-temp-pool '(16 17 18 19 20 21 22 23)]
                          #:pred-temps [pred-temp-pool '(7 6 5 4)])
  (define assignment (alloc-result-assignment alloc-result))
  (define spilled-all (alloc-result-spilled alloc-result))
  (define coalesced (alloc-result-coalesced alloc-result))
  ;; 重物化分析：把可由立即数链重建的溢出寄存器从"栈槽 spill"中剔除，
  ;; 改为使用点重建 (见 analyze-remat)。
  (define-values (remat-map remat-def-set) (analyze-remat fn spilled-all))
  (define spilled-stack
    (for/fold ([acc (pvector-empty)])
              ([r (in-pvector spilled-all)])
      (if (reg-om-ref remat-map r #f) acc (pvector-cons-right acc r))))
  ;; 可伸缩值 (SVE z、谓词) 进按 VL 计的溢出区 (sve-spill.rkt), 其余进定长溢出区
  (define-values (sve-map sve-nz sve-np)
    (sve-slot-assignment (for/list ([r (in-pvector spilled-stack)]) r)
                         (scalable-vreg-ids (fn-instruction-list fn))
                         (lambda (r)
                           (cons (reg-id-id r)
                                 (for/list ([kv (in-reg-om coalesced)] #:when (equal? (cdr kv) r))
                                   (reg-id-id (car kv)))))))
  (define sve-k (sve-units sve-nz sve-np))
  (define spilled
    (for/fold ([acc (pvector-empty)])
              ([r (in-pvector spilled-stack)])
      (if (reg-om-ref sve-map r #f) acc (pvector-cons-right acc r))))
  ;; 分配循环每轮溢出都调用一次本函数, 每轮在 `mov fp, sp` 后插入自己的
  ;; `sub sp`。本轮槽位须排在前几轮已预留的区域之下, 否则 FP 相对偏移重叠,
  ;; 两个同时存活的值共用一个槽。已预留字节数记在函数 info 'fp-spill-reserved。
  ;; 第一轮: 槽位排在用户 FP 相对局部量 ([x29, #-k] 的最深处) 之下 (评审 1 R5-6),
  ;; 这段一并由插入的 `sub sp` 预留
  (define reserved (fn-get-info fn 'fp-spill-reserved #f))
  (define spill-base (or reserved (user-fp-local-depth fn)))
  (define spill-slots (compute-spill-slots spilled #:base spill-base))
  (define spill-stack-size
    (if (pvector-empty? spill-slots)
        0
        (- (compute-frame-size spill-slots) (or reserved 0))))

  ;; 溢出临时寄存器须避开指令前后活着的物理寄存器 (x16/x17 可能是用户直接写的
  ;; 寄存器, 如域乘 ABI 的输出; 评审 1 R5-4)。有溢出或重物化时才算活跃
  (define liveness
    (and (or (positive? (pvector-length spilled)) (not (reg-om-empty? remat-map)))
         (analyze-liveness fn)))

  ;; 检测是否建立了 frame pointer
  (define use-fp? (detect-frame-pointer fn))

  ;; 检测函数中的 SP 修改量（用于调整 FP-based spill 偏移）
  (define sp-adjustment (detect-sp-adjustment fn))

  ;; 收集函数中使用的 NEON 寄存器（本函数直接使用的）
  (define used-neon-regs (collect-used-neon-regs fn))

  ;; 收集所有被调函数 clobber 的 FPR 寄存器（invoke-abi 视图）
  (define call-clobbered-fpr (collect-call-clobbered-fpr fn abi-info-map))

  ;; NEON scratch 寄存器 (v16-v31): 溢出的 GPR 整个函数都住在这里
  ;; 排除：本函数直接写出的 + 被调函数会 clobber 的 + 分给 FPR 虚拟寄存器的
  ;; (替换之后才出现, 评审 1 R5-2) + FPR 溢出临时寄存器
  (define unavailable-neon
    (intbits-union used-neon-regs call-clobbered-fpr
                   (assigned-fpr-regs assignment abi)
                   (for/fold ([bs intbits-empty]) ([r (in-list fpr-temp-pool)]) (intbits-set bs r))))

  (define available-neon-spill-regs
    (for/list ([i (in-range 16 32)]  ; v16-v31
               #:unless (intbits-ref unavailable-neon i))
      i))

  ;; 统计 GPR spills
  (define num-gpr-spills (count-gpr-spills spilled))

  ;; 决定 spill 策略
  ;; 1. 优先使用 FP-based 栈 spilling（当 FP 建立且有 SP 调整信息时）
  ;; 2. 其次使用安全的 NEON 寄存器（不被调用 clobber 的）
  (define spill-strategy
    (cond
      ;; 有 FP 建立，优先使用 FP-based 栈 spilling
      [use-fp?
       'fp-stack]
      ;; 有足够的安全 NEON 寄存器可用
      [(<= num-gpr-spills (length available-neon-spill-regs))
       'neon-regs]
      ;; 无法 spill - 输出详细调试信息
      [else
       (define callee-info
         (if abi-info-map
             (format "\n调用的函数 clobber 的 FPR: ~a" (intbits->list call-clobbered-fpr))
             "\n(无 ABI 信息，假设所有 caller-saved FPR 被 clobber)"))
       (error 'rewrite-function
              "函数 ~a 需要 spill ~a 个 GPR 寄存器:\n  - 没有建立栈帧 (需要 stp x29 x30 + mov x29 sp)\n  - 本函数使用的 FPR: ~a\n  - 可用 NEON scratch 寄存器: ~a~a\n建议: 添加 (stp x29 x30 [sp, #-16]!) 和 (mov x29 sp) 建立栈帧。"
              (asm-function-name fn) num-gpr-spills
              (intbits->list used-neon-regs)
              (length available-neon-spill-regs)
              callee-info)]))

  (define spill-map
    (for/fold ([m sve-map])
              ([slot (in-pvector spill-slots)])
      (reg-om-set m (spill-slot-reg slot) slot)))

  (when (> sve-k 0)
    (unless (eq? spill-strategy 'fp-stack)
      (error 'rewrite-function "函数 ~a 的 SVE z/谓词值需要溢出, 须先建立帧 (mov fp, sp)"
             (asm-function-name fn)))
    (when reserved
      (error 'rewrite-function "函数 ~a: 第二轮溢出出现 SVE z/谓词值 (不支持)"
             (asm-function-name fn))))
  (define frame-reserve? (or (> spill-stack-size 0) (> sve-k 0)))
  (define ctx (spill-ctx fpr-temp-pool pred-temp-pool spill-stack-size sve-nz))

  ;; 插入的 `sub sp` 在哪里还回: load! 之前; 手写序言 (stp x29, x30, [sp, #-16]!)
  ;; 而没有 load! 时, 在弹出帧记录 (ldp x29, x30, [sp], #n) 之前 (评审 1 R5-5);
  ;; 用户自己 `mov sp, fp` 的块不还。都没有时报错, 不生成 sp 失衡的代码
  (define has-load!? (fn-has-stmt? fn load-directive?))
  (define release-at-frame-pop? (not has-load!?))
  (when (and (eq? spill-strategy 'fp-stack) frame-reserve?
             (not has-load!?)
             (not (fn-has-stmt? fn frame-record-pop?))
             (not (fn-has-stmt? fn restore-sp-from-fp-ins?)))
    (error 'rewrite-function
           "函数 ~a 需要 ~a 字节溢出区, 但找不到还回 sp 的位置 (.restore、ldp x29, x30, [sp], #n 或 mov sp, fp)"
           (asm-function-name fn) spill-stack-size))

  ;; 为 NEON spill 分配寄存器
  (define neon-spill-map
    (if (eq? spill-strategy 'neon-regs)
        (assign-neon-spill-regs spilled available-neon-spill-regs)
        reg-om-empty))

  (define new-blocks
    (for/fold ([blocks (asm-function-blocks fn)])
              ([kv (in-intmap-pairs (asm-function-blocks fn))])
      (define bb-key (car kv))
      (define block (cdr kv))
      (define entry-block (fn-entry-block fn))
      (define insert-fp-spill-prologue?
        (and (eq? spill-strategy 'fp-stack)
             frame-reserve?
             entry-block
             (equal? bb-key (bb-id-val (basic-block-id entry-block)))))
      (define new-block (rewrite-block block assignment coalesced spill-map abi
                                        release-at-frame-pop?
                                        spill-strategy neon-spill-map sp-adjustment
                                        remat-map remat-def-set ctx
                                        (and liveness (block-busy-gpr block liveness))
                                        #:insert-fp-spill-prologue? insert-fp-spill-prologue?
                                        #:fp-spill-stack-size spill-stack-size
                                        #:sve-units sve-k))
      (intmap-set blocks bb-key new-block)))

  (define rewritten (struct-copy asm-function fn [blocks new-blocks]))
  (if (and (eq? spill-strategy 'fp-stack) (> spill-stack-size 0))
      (fn-set-info rewritten 'fp-spill-reserved (+ (or reserved 0) spill-stack-size))
      rewritten))

;; 函数全部语句 (按块序)
(define (fn-instruction-list fn)
  (for*/list ([kv (in-intmap-pairs (asm-function-blocks fn))]
              [s (in-pvector (basic-block-instructions (cdr kv)))])
    s))

;; 用户代码里 FP 相对负偏移访存的最深处 (按 16 对齐), 即用户把 [fp-k, fp) 当局部量用
(define (user-fp-local-depth fn)
  (define deepest
    (for*/fold ([m 0])
               ([kv (in-intmap-pairs (asm-function-blocks fn))]
                [ins (in-pvector (basic-block-instructions (cdr kv)))]
                #:when (ast-ins? ins)
                [op (in-list (ast-ins-operands ins))]
                #:when (ast-mem? op))
      (define base (ast-mem-base op))
      (define off (ast-mem-offset op))
      (if (and (ast-reg? base)
               (or (and (eq? (ast-reg-kind base) 'x) (eqv? (ast-reg-id base) 29))
                   (eq? (ast-reg-id base) 'fp))
               (ast-imm? off)
               (exact-integer? (ast-imm-value off))
               (negative? (ast-imm-value off)))
          (max m (- (ast-imm-value off)))
          m)))
  (* 16 (quotient (+ deepest 15) 16)))

;; 收集所有被调函数 clobber 的 FPR 寄存器
(define (collect-call-clobbered-fpr fn abi-info-map)
  (define clobbered intbits-empty)
  (fn-for-each-block fn
    (lambda (block)
      (for ([ins (in-pvector (basic-block-instructions block))])
        (when (ast-ins? ins)
          (when (call-instruction? ins)
            (define target (get-call-target-name ins))
            (define callee-abi (get-callee-fpr-def target abi-info-map))
            (set! clobbered (intbits-union clobbered callee-abi)))))))
  clobbered)

;; 获取调用目标函数名
(define (get-call-target-name ins)
  (define ops (ast-ins-operands ins))
  (and (pair? ops)
       (ast-label? (car ops))
       (ast-label-name (car ops))))

;; 获取被调函数的 FPR def 集合
(define (get-callee-fpr-def target abi-info-map)
  (cond
    ;; 有 ABI 信息，使用实际推断的 fpr-def
    [(and target abi-info-map (hash-ref abi-info-map target #f))
     => (lambda (info)
          (inferred-abi-fpr-def (function-abi-info-inferred-abi info)))]
    ;; 无 ABI 信息，保守假设所有 caller-saved FPR 被 clobber (v0-v31)
    ;; 但 v8-v15 是 callee-saved 的低 64 位，不会被 clobber
    ;; 保守起见，假设 v0-v7 和 v16-v31 被 clobber
    [else
     (intbits-union
       (for/intbits ([i (in-range 0 8)]) i)    ; v0-v7
       (for/intbits ([i (in-range 16 32)]) i))])) ; v16-v31

;; intbits 转 list（用于调试输出）
(define (intbits->list bs)
  (for/list ([i (in-intbits bs)]) i))

;; 检测函数中的 SP 调整量
;; 返回最大的 sub sp sp N 值
(define (detect-sp-adjustment fn)
  (define max-adj 0)
  (fn-for-each-block fn
    (lambda (block)
      (for ([ins (in-pvector (basic-block-instructions block))])
        (when (ast-ins? ins)
          (define mnem (ast-ins-mnemonic ins))
          (define ops (ast-ins-operands ins))
          ;; 检测 sub sp sp N
          (when (and (eq? mnem 'sub)
                     (= (length ops) 3)
                     (ast-reg? (car ops))
                     (ast-reg? (cadr ops))
                     (ast-imm? (caddr ops))
                     (eq? (ast-reg-id (car ops)) 'sp)
                     (eq? (ast-reg-id (cadr ops)) 'sp))
            (define adj (ast-imm-value (caddr ops)))
            (when (> adj max-adj)
              (set! max-adj adj)))))))
  max-adj)

;; 收集函数中使用的 NEON 寄存器
(define (collect-used-neon-regs fn)
  (define used intbits-empty)
  (fn-for-each-block fn
    (lambda (block)
      (for ([ins (in-pvector (basic-block-instructions block))])
        (when (ast-ins? ins)
          (for ([op (in-list (ast-ins-operands ins))])
            (when (ast-reg? op)
              (define kind (ast-reg-kind op))
              (define id (ast-reg-id op))
              (when (and (memq kind '(v q d s h b))
                         (number? id))
                (set! used (intbits-set used id)))))))))
  used)

;; 分给虚拟寄存器的 FPR 物理编号
(define (assigned-fpr-regs assignment abi)
  (for/fold ([bs intbits-empty])
            ([kv (in-reg-om assignment)]
             #:when (eq? (reg-id-class (car kv)) 'fpr))
    (define c (cdr kv))
    (define n (if (reg-id? c) (reg-id-id c) (abi-color->reg abi 'fpr c)))
    (if (exact-nonnegative-integer? n) (intbits-set bs n) bs)))

;; ============================================================
;; FPR 溢出临时寄存器 (评审 1 R5-1)
;; ============================================================
;; 溢出的 FPR 值在用到它的指令前装进临时寄存器、指令后从临时寄存器存回。临时寄存器
;; 若也分给了别的虚拟寄存器, 装载就覆盖了仍活着的值。GPR 的 x16/x17 一直禁用;
;; FPR 不常溢出, 一直禁用 8 个代价太大: 分配出现 FPR 溢出时, 按需要的个数从
;; fpr-spill-temp-pool 取寄存器禁用, 重新着色 (pipeline.rkt), 重写时只用这几个。

;; 一条指令同时用到的溢出 FPR 值的最多个数 (同一值读写共用一个临时寄存器)
(define (fpr-spill-temps-needed fn alloc-result)
  (spill-temps-needed fn alloc-result 'fpr))

;; 同上, 谓词 (可伸缩溢出, sve-spill.rkt)
(define (pred-spill-temps-needed fn alloc-result)
  (spill-temps-needed fn alloc-result 'predicate))

;; 谓词临时寄存器候选: p7 到 p0 中本函数没有直接写出的 (取低号: 作控制谓词的
;; 字段多为 3 位)
(define (pred-spill-temp-pool fn)
  (define used
    (remove-duplicates
     (for*/list ([kv (in-intmap-pairs (asm-function-blocks fn))]
                 [ins (in-pvector (basic-block-instructions (cdr kv)))]
                 #:when (ast-ins? ins)
                 [n (in-list (physical-pred-numbers ins))])
       n)))
  (for/list ([i (in-range 7 -1 -1)] #:unless (memv i used)) i))

(define (spill-temps-needed fn alloc-result class)
  (define coalesced (alloc-result-coalesced alloc-result))
  (define spilled
    (for/fold ([m reg-om-empty])
              ([r (in-pvector (alloc-result-spilled alloc-result))]
               #:when (eq? (reg-id-class r) class))
      (reg-om-set m r #t)))
  (if (reg-om-empty? spilled)
      0
      (for*/fold ([k 0])
                 ([kv (in-intmap-pairs (asm-function-blocks fn))]
                  [ins (in-pvector (basic-block-instructions (cdr kv)))]
                  #:when (ast-ins? ins))
        (define ud (extract-use-def ins))
        (define ids
          (for*/list ([ref (in-list (append (use-def-flat-uses ud) (use-def-flat-defs ud)))]
                      [rid (in-value (let ([r (reg-ref->reg-id ref)]) (reg-om-ref coalesced r r)))]
                      #:when (reg-om-ref spilled rid #f))
            rid))
        (max k (length (remove-duplicates ids))))))

;; 候选: v16-v31 (调用者保存, 不必入栈) 中本函数没有直接写出的
(define (fpr-spill-temp-pool fn)
  (define used (collect-used-neon-regs fn))
  (for/list ([i (in-range 16 32)] #:unless (intbits-ref used i)) i))

;; 统计 GPR spills
(define (count-gpr-spills spilled)
  (for/sum ([reg (in-pvector spilled)])
    (if (eq? (reg-id-class reg) 'gpr) 1 0)))

;; 为 GPR spills 分配 NEON 寄存器
(define (assign-neon-spill-regs spilled available-neon-regs)
  (define neon-idx 0)
  (for/fold ([m reg-om-empty])
            ([reg (in-pvector spilled)]
             #:when (eq? (reg-id-class reg) 'gpr))
    (when (>= neon-idx (length available-neon-regs))
      (error 'assign-neon-spill-regs "NEON 寄存器不足"))
    (define neon-reg (list-ref available-neon-regs neon-idx))
    (set! neon-idx (add1 neon-idx))
    (reg-om-set m reg neon-reg)))

(define (frame-pointer-setup-ins? ins)
  (and (ast-ins? ins)
       (eq? (ast-ins-mnemonic ins) 'mov)
       (let ([ops (ast-ins-operands ins)])
         (and (= (length ops) 2)
              (ast-reg? (car ops))
              (ast-reg? (cadr ops))
              (or (and (eq? (ast-reg-kind (car ops)) 'x)
                       (equal? (ast-reg-id (car ops)) 29))
                  (equal? (ast-reg-id (car ops)) 'fp))
              (equal? (ast-reg-id (cadr ops)) 'sp)))))

(define (load-directive? ins)
  (and (ast-directive? ins)
       (eq? (ast-directive-kind ins) 'load!)))

;; 弹出帧记录: ldp x29, x30, [sp], #n (或 ldr x29, [sp], #n)
(define (frame-record-pop? ins)
  (and (ast-ins? ins)
       (memq (ast-ins-mnemonic ins) '(ldp ldr))
       (let ([ops (ast-ins-operands ins)])
         (and (pair? ops)
              (ast-reg? (car ops))
              (or (and (eq? (ast-reg-kind (car ops)) 'x) (eqv? (ast-reg-id (car ops)) 29))
                  (eq? (ast-reg-id (car ops)) 'fp))
              (let ([mem (last ops)])
                (and (ast-mem? mem)
                     (eq? (ast-mem-index-mode mem) 'post)
                     (ast-reg? (ast-mem-base mem))
                     (eq? (ast-reg-id (ast-mem-base mem)) 'sp)))))))

(define (fn-has-stmt? fn pred)
  (for*/or ([kv (in-intmap-pairs (asm-function-blocks fn))]
            [s (in-pvector (basic-block-instructions (cdr kv)))])
    (pred s)))

;; `mov sp, fp` —— 手动栈帧拆除 (用户函数自己恢复 sp)。存在时 rewriter 不应再插
;; `add sp,#spillsize` 反预留 (会把 sp 抬过头)。
(define (restore-sp-from-fp-ins? ins)
  (and (ast-ins? ins)
       (eq? (ast-ins-mnemonic ins) 'mov)
       (let ([ops (ast-ins-operands ins)])
         (and (= (length ops) 2)
              (ast-reg? (car ops)) (ast-reg? (cadr ops))
              (equal? (ast-reg-id (car ops)) 'sp)
              (or (equal? (ast-reg-id (cadr ops)) 29)
                  (equal? (ast-reg-id (cadr ops)) 'fp))))))

;; 每条指令前后 (活跃入 ∪ 活跃出) 的物理 GPR 编号
(define (block-busy-gpr block liveness)
  (define instrs (basic-block-instructions block))
  (define n (pvector-length instrs))
  (define reg-index (fn-liveness-reg-index liveness))
  (define index-reg (fn-liveness-index-reg liveness))
  (define busy (make-vector n '()))
  (define (phys-gprs bs)
    (for*/list ([i (in-intbits bs)]
                [r (in-value (pvector-ref index-reg i))]
                #:when (and (reg-id-physical? r) (eq? (reg-id-class r) 'gpr)
                            (exact-integer? (reg-id-id r))))
      (reg-id-id r)))
  (for/fold ([live (get-live-out liveness (basic-block-id block))])
            ([i (in-range (sub1 n) -1 -1)])
    (define ud (regalloc-stmt-use-def (pvector-ref instrs i) liveness))
    (define live-in
      (if ud
          (let ([l1 (for/fold ([l live]) ([d (in-list (use-def-flat-defs ud))])
                      (define idx (reg-om-ref reg-index (reg-ref->reg-id d) #f))
                      (if idx (intbits-clear l idx) l))])
            (for/fold ([l l1]) ([u (in-list (use-def-flat-uses ud))])
              (define idx (reg-om-ref reg-index (reg-ref->reg-id u) #f))
              (if idx (intbits-set l idx) l)))
          live))
    (vector-set! busy i (remove-duplicates (append (phys-gprs live) (phys-gprs live-in))))
    live-in)
  busy)

(define (rewrite-block block assignment coalesced spill-map abi release-at-frame-pop?
                        spill-strategy neon-spill-map sp-adjustment
                        remat-map remat-def-set ctx busy
                        #:insert-fp-spill-prologue? [insert-fp-spill-prologue? #f]
                        #:fp-spill-stack-size [fp-spill-stack-size 0]
                        #:sve-units [sve-units 0])
  ;; 预留: sub sp, sp, #S 之后 addvl sp, sp, #-K; 还回反序
  (define reserve? (or (> fp-spill-stack-size 0) (> sve-units 0)))
  (define (reserve-instructions loc)
    (append (if (> fp-spill-stack-size 0) (list (make-sp-adjust-instruction 'sub fp-spill-stack-size loc)) '())
            (if (> sve-units 0) (list (sve-adjust-instruction (- sve-units) loc)) '())))
  (define (release-instructions loc)
    (append (if (> sve-units 0) (list (sve-adjust-instruction sve-units loc)) '())
            (if (> fp-spill-stack-size 0) (list (make-sp-adjust-instruction 'add fp-spill-stack-size loc)) '())))
  (define (append-all r l) (for/fold ([r r]) ([i (in-list l)]) (pvector-cons-right r i)))
  (define instructions (basic-block-instructions block))
  ;; 用户函数若自行 `mov sp, fp` 拆帧, 跳过 rewriter 的反预留 add。
  (define manual-sp-teardown?
    (for/or ([ins (in-pvector instructions)]) (restore-sp-from-fp-ins? ins)))
  (define-values (rewritten-instructions _)
    (for/fold ([result (pvector-empty)]
               [inserted-prologue? #f])
              ([ins (in-pvector instructions)]
               [k (in-naturals)])
      (cond
        ;; 重物化：删除构成配方的立即数 def 指令 (值将在使用点重建)
        [(hash-ref remat-def-set ins #f)
         (values result inserted-prologue?)]
        [(ast-ins? ins)
         ;; 手写序言、没有 load! 时, 弹出帧记录前还回溢出区
         (define result0
           (if (and release-at-frame-pop?
                    (frame-record-pop? ins)
                    (eq? spill-strategy 'fp-stack)
                    reserve?
                    (not manual-sp-teardown?))
               (append-all result (release-instructions (ast-srcloc ins)))
               result))
         (define result*
           (rewrite-instruction ins result0 assignment coalesced spill-map abi
                                spill-strategy neon-spill-map sp-adjustment
                                remat-map ctx
                                (if busy (vector-ref busy k) '())))
         (if (and insert-fp-spill-prologue?
                  (not inserted-prologue?)
                  reserve?
                  (frame-pointer-setup-ins? ins))
             (values (append-all result* (reserve-instructions (ast-srcloc ins)))
                     #t)
             (values result* inserted-prologue?))]
        [(and (load-directive? ins)
              (eq? spill-strategy 'fp-stack)
              reserve?
              (not manual-sp-teardown?))
         (values (pvector-cons-right (append-all result (release-instructions (ast-srcloc ins))) ins)
                 inserted-prologue?)]
        [else
         (values (pvector-cons-right result ins)
                 inserted-prologue?)])))
  (struct-copy basic-block block [instructions rewritten-instructions]))

(define (rewrite-instruction ins result assignment coalesced spill-map abi
                             spill-strategy neon-spill-map sp-adjustment
                             remat-map ctx busy-gpr)
  (define use-def (extract-use-def ins))
  (define uses (use-def-flat-uses use-def))
  (define defs (use-def-flat-defs use-def))

  ;; 先按合并表解析到代表寄存器: 合并 (coalesce) 后溢出的节点, 其别名的出现
  ;; 也要从代表的槽装载/存回。只按原始 id 判断时, 别名在本指令里会被替换成
  ;; 代表的临时寄存器却没有装载 (mov x.c, x.a → mov x16, x16)
  (define (spilled-ids refs table)
    (remove-duplicates
     (for*/list ([ref (in-list refs)]
                 [rid (in-value (reg-om-ref coalesced (reg-ref->reg-id ref) (reg-ref->reg-id ref)))]
                 #:when (reg-om-ref table rid #f))
       rid)))

  (define loads-needed (spilled-ids uses spill-map))

  ;; 重物化的使用：不从栈槽 reload，而在此处重建
  (define remat-loads (spilled-ids uses remat-map))

  (define stores-needed (spilled-ids defs spill-map))

  (cond
    [(or (not (null? loads-needed)) (not (null? stores-needed)) (not (null? remat-loads)))
     (rewrite-with-spill ins result assignment coalesced spill-map loads-needed stores-needed abi
                         spill-strategy neon-spill-map sp-adjustment
                         remat-loads remat-map ctx busy-gpr)]
    [else
     (define new-ins (substitute-registers ins assignment coalesced abi))
     (check-register-numbers ins new-ins)
     (pvector-cons-right result new-ins)]))

;; 编码对寄存器编号有约束的指令 (grammar/util/reg-constraints.rkt), 替换后再按 MRS 查一次:
;; 约束已交给分配器 (interference.rkt collect-encoding-constraints), 溢出临时寄存器
;; (v16 起、x16/x17) 仍可能不合; 不合时报错, 不输出汇编器不收的指令
(define (check-register-numbers ins new-ins)
  (when (pair? (register-constraints/cached ins))
    (define-values (e binds spans) (instruction-match (current-grammar) new-ins))
    (unless e
      (error 'rewrite-function "指令 ~a 分配后为 ~a, 寄存器编号不合编码的约束"
             (ast->string ins) (ast->string new-ins)))))

(define (rewrite-with-spill ins result assignment coalesced spill-map loads-needed stores-needed abi
                            spill-strategy neon-spill-map sp-adjustment
                            remat-loads remat-map ctx busy-gpr)
  (define source-loc (ast-srcloc ins))
  ;; 临时寄存器池
  ;; GPR: x16, x17 (IP registers, 分配时禁用)
  ;; FPR: (spill-ctx-fpr-temps ctx), 谓词: (spill-ctx-pred-temps ctx) (分配时禁用, 见
  ;; fpr-spill-temps-needed)
  ;; 前几轮溢出重写已把本指令的部分操作数换成池中寄存器, 本轮须避开。
  ;; GPR 池用尽时 (如 madd 三个源都溢出) 借用本指令未出现的寄存器: 指令前
  ;; 压栈保存、存回之后弹栈恢复; FPR 池用尽时报错。
  (define-values (used-gpr used-fpr) (physical-reg-numbers ins))
  (define-values (assigned-gpr _assigned-fpr)
    (physical-reg-numbers (substitute-registers ins assignment coalesced abi)))
  ;; x16/x17 在本指令前后活着 (用户直接写的物理寄存器) 时不能作临时寄存器
  (define gpr-temps (remove* (append used-gpr busy-gpr) '(16 17)))
  (define fpr-temps (remove* used-fpr (spill-ctx-fpr-temps ctx)))
  (define pred-temps (remove* (physical-pred-numbers ins) (spill-ctx-pred-temps ctx)))
  (define borrow-candidates
    (remove* (append used-gpr assigned-gpr '(16 17))
             (append (range 0 16) (range 19 29))))
  (define borrowed '())   ; 按借用顺序

  (define (borrow-gpr!)
    (unless (and (pair? borrow-candidates) (borrowable-ins? ins))
      (error 'rewrite-function
             "指令 ~a 的溢出操作数超过 x16/x17, 且无法借用寄存器 (指令读写 sp 或是分支)"
             (ast->string ins)))
    (define r (car borrow-candidates))
    (set! borrow-candidates (cdr borrow-candidates))
    (set! borrowed (append borrowed (list r)))
    r)

  (define (allocate-temp class)
    (cond
      [(eq? class 'gpr)
       (cond
         [(null? gpr-temps) (borrow-gpr!)]
         [else (begin0 (car gpr-temps) (set! gpr-temps (cdr gpr-temps)))])]
      [(eq? class 'predicate)
       (when (null? pred-temps)
         (error 'rewrite-function "指令 ~a 的溢出谓词超过可用的谓词临时寄存器 (~a)"
                (ast->string ins)
                (string-join (map (lambda (r) (format "p~a" r)) (spill-ctx-pred-temps ctx)) ", ")))
       (begin0 (car pred-temps) (set! pred-temps (cdr pred-temps)))]
      [(null? fpr-temps)
       (error 'rewrite-function
              "指令 ~a 的溢出操作数超过可用的 FPR 临时寄存器 (~a)"
              (ast->string ins)
              (string-join (map (lambda (r) (format "v~a" r)) (spill-ctx-fpr-temps ctx)) ", "))]
      [else (begin0 (car fpr-temps) (set! fpr-temps (cdr fpr-temps)))]))

  (define load-temps
    (for/fold ([m reg-om-empty])
              ([reg (in-list loads-needed)])
      (reg-om-set m reg (allocate-temp (reg-id-class reg)))))

  ;; 重物化的使用也需要一个临时寄存器 (承载重建结果)
  (define remat-temps
    (for/fold ([m reg-om-empty])
              ([reg (in-list remat-loads)])
      (reg-om-set m reg (allocate-temp (reg-id-class reg)))))

  (define store-temps
    (for/fold ([m reg-om-empty])
              ([reg (in-list stores-needed)])
      (define existing (reg-om-ref load-temps reg #f))
      (if existing
          (reg-om-set m reg existing)
          (reg-om-set m reg (allocate-temp (reg-id-class reg))))))

  (define temp-map
    (let* ([m1 (for/fold ([m load-temps])
                         ([kv (in-reg-om remat-temps)])
                 (reg-om-set m (car kv) (cdr kv)))])
      (for/fold ([m m1])
                ([kv (in-reg-om store-temps)])
        (reg-om-set m (car kv) (cdr kv)))))

  ;; 借用寄存器先压栈
  (define result-with-saves
    (for/fold ([r result]) ([b (in-list borrowed)])
      (pvector-cons-right r (make-push-instruction b source-loc))))

  ;; 先发射重物化配方 (把值重建进临时寄存器)
  (define result-with-remat
    (for/fold ([r result-with-saves])
              ([reg (in-list remat-loads)])
      (define recipe (reg-om-ref remat-map reg))
      (define temp (reg-om-ref temp-map reg))
      (for/fold ([r2 r])
                ([rins (in-list (rewrite-remat-recipe recipe reg temp source-loc))])
        (pvector-cons-right r2 rins))))

  ;; 装载前要一个地址 GPR: x16/x17 中空闲的, 没有就借一个 (压栈、弹栈只包住这次装载)
  (define (with-load-addr-gpr what make-body)
    (define taken (for/list ([kv (in-reg-om temp-map)] #:when (eq? (reg-id-class (car kv)) 'gpr))
                    (cdr kv)))
    (define free (for/first ([t (in-list '(16 17))]
                             #:unless (memv t used-gpr)
                             #:unless (memv t busy-gpr)
                             #:unless (memv t assigned-gpr)
                             #:unless (memv t taken))
                   t))
    (define borrow
      (and (not free)
           (for/first ([c (in-list (append (range 0 16) (range 19 29)))]
                       #:unless (memv c used-gpr)
                       #:unless (memv c assigned-gpr)
                       #:unless (memv c taken)
                       #:unless (memv c '(16 17)))
             c)))
    (unless (or free (and borrow (borrowable-ins? ins)))
      (error 'rewrite-function "指令 ~a: ~a, 且没有可用的地址寄存器" (ast->string ins) what))
    (define body (make-body (or free borrow)))
    (if borrow
        (append (list (make-push-instruction borrow source-loc))
                body
                (list (make-pop-instruction borrow source-loc)))
        body))

  ;; 可伸缩溢出区基址 Xb = fp - S (S = 0 时就是 fp)
  (define sve-base (spill-ctx-sve-base ctx))
  (define (sve-instructions op slot temp addr)
    (if (zero? sve-base)
        (list (sve-access-instruction op slot temp (spill-ctx-sve-nz ctx) 29 source-loc))
        (append (make-addr-materialize addr 29 (- sve-base) source-loc)
                (list (sve-access-instruction op slot temp (spill-ctx-sve-nz ctx) addr source-loc)))))

  (define result-with-loads
    (for/fold ([r result-with-remat])
              ([reg (in-list loads-needed)])
      (define slot (reg-om-ref spill-map reg))
      (define temp (reg-om-ref temp-map reg))
      (define load-ins-list
        (cond
          [(sve-slot? slot)
           (if (zero? sve-base)
               (sve-instructions 'ldr slot temp #f)
               (with-load-addr-gpr "可伸缩溢出区基址"
                 (lambda (a) (sve-instructions 'ldr slot temp a))))]
          [else
           (case spill-strategy
             [(neon-regs)
              (define neon-reg (reg-om-ref neon-spill-map reg))
              (list (make-neon-load-instruction temp neon-reg reg source-loc))]
             [(fp-stack)
              ;; FPR 槽偏移越界 (评审 1 R5-9): 地址物化进一个空闲 GPR, 没有就借一个
              (define off (spill-slot-offset* slot #t sp-adjustment))
              (if (or (eq? (reg-id-class reg) 'gpr) (spill-off-in-range? off))
                  (make-load-instruction temp slot reg #t sp-adjustment source-loc)
                  (with-load-addr-gpr (format "FPR 溢出槽偏移 ~a 越界" off)
                    (lambda (a)
                      (make-load-instruction temp slot reg #t sp-adjustment source-loc
                                             #:addr-tmp a))))]
             [else
              (make-load-instruction temp slot reg #f 0 source-loc)])]))
      (for/fold ([r r]) ([i (in-list load-ins-list)]) (pvector-cons-right r i))))

  (define extended-assignment
    (for/fold ([m assignment])
              ([kv (in-reg-om temp-map)])
      (define reg (car kv))
      (define temp-reg-num (cdr kv))
      (reg-om-set m
                       reg
                       (reg-id (reg-id-class reg)
                               (canonical-width (reg-id-class reg))
                               temp-reg-num
                               #f))))

  (define new-ins (substitute-registers ins extended-assignment coalesced abi))
  (check-register-numbers ins new-ins)
  (define result-with-ins (pvector-cons-right result-with-loads new-ins))

  ;; 存回: 偏移越界时地址要物化进一个 GPR, 不能是仍有值待存回的临时寄存器;
  ;; 都占用时再借一个 (只包住这一条存回)
  (define store-gpr-temps
    (for/list ([reg (in-list stores-needed)]
               #:when (eq? (reg-id-class reg) 'gpr))
      (reg-om-ref temp-map reg)))
  (define all-gpr-temps
    (remove-duplicates
     (append (for/list ([kv (in-reg-om temp-map)] #:when (eq? (reg-id-class (car kv)) 'gpr))
               (cdr kv))
             '(16 17))))
  (define-values (result-with-stores _pending)
    (for/fold ([r result-with-ins]
               [pending store-gpr-temps])
              ([reg (in-list stores-needed)])
      (define slot (reg-om-ref spill-map reg))
      (define temp (reg-om-ref temp-map reg))
      (define use-fp? (eq? spill-strategy 'fp-stack))
      (define out-of-range?
        (if (sve-slot? slot)
            (positive? sve-base)
            (and (not (eq? spill-strategy 'neon-regs))
                 (not (spill-off-in-range? (spill-slot-offset* slot use-fp? sp-adjustment))))))
      (define free-addr
        (and out-of-range?
             (for/first ([t (in-list all-gpr-temps)]
                         #:unless (memv t pending)
                         #:unless (memv t used-gpr)
                         #:unless (memv t busy-gpr)
                         #:unless (memv t assigned-gpr))
               t)))
      (define addr-borrow
        (and out-of-range? (not free-addr)
             (for/first ([c (in-list (append (range 0 16) (range 19 29)))]
                         #:unless (memv c pending)
                         #:unless (memv c used-gpr)
                         #:unless (memv c assigned-gpr)
                         #:unless (memv c all-gpr-temps))
               c)))
      (define store-ins-list
        (case (if (sve-slot? slot) 'sve spill-strategy)
          [(neon-regs)
           (define neon-reg (reg-om-ref neon-spill-map reg))
           (list (make-neon-store-instruction temp neon-reg reg source-loc))]
          [else
           (define base
             (if (sve-slot? slot)
                 (sve-instructions 'str slot temp (or free-addr addr-borrow))
                 (make-store-instruction temp slot reg use-fp?
                                         (if use-fp? sp-adjustment 0) source-loc
                                         #:addr-tmp (or free-addr addr-borrow))))
           (if addr-borrow
               (append (list (make-push-instruction addr-borrow source-loc))
                       base
                       (list (make-pop-instruction addr-borrow source-loc)))
               base)]))
      (values (for/fold ([r r]) ([i (in-list store-ins-list)]) (pvector-cons-right r i))
              (remv temp pending))))

  ;; 借用寄存器逆序弹栈
  (for/fold ([r result-with-stores]) ([b (in-list (reverse borrowed))])
    (pvector-cons-right r (make-pop-instruction b source-loc))))

;; 能否在指令前后压栈/弹栈借用寄存器: 不能是分支 (弹栈执行不到), 不能读写 sp
(define (borrowable-ins? ins)
  (and (not (branch-mnemonic? (ast-ins-mnemonic ins)))
       (not (memq (ast-ins-mnemonic ins) '(ret retaa retab eret)))
       (not (for/or ([op (in-list (ast-ins-operands ins))])
              (mentions-sp? op)))))

(define (mentions-sp? op)
  (match op
    [(ast-reg _ 'sp _ _ _ _ _) #t]
    [(? ast-mem?) (or (mentions-sp? (ast-mem-base op))
                      (and (ast-mem-offset op) (mentions-sp? (ast-mem-offset op))))]
    [(ast-form pieces _) (ormap mentions-sp? (filter ast-reg? pieces))]
    [_ #f]))

;; 借用寄存器的保存/恢复: str xN, [sp, #-16]! / ldr xN, [sp], #16
(define (make-push-instruction n [loc no-srcloc])
  (ast-ins 'str #f
           (list (ast-reg 'x n #f #f #f #f no-srcloc)
                 (ast-mem (sp-reg) (ast-imm -16 no-srcloc) 'pre #f #f no-srcloc))
           loc))

(define (make-pop-instruction n [loc no-srcloc])
  (ast-ins 'ldr #f
           (list (ast-reg 'x n #f #f #f #f no-srcloc)
                 (ast-mem (sp-reg) (ast-imm 16 no-srcloc) 'post #f #f no-srcloc))
           loc))

;; 指令中出现的物理寄存器编号: (values GPR 编号列表 FPR 编号列表)
(define (physical-reg-numbers ins)
  (define gpr '())
  (define fpr '())
  (define (visit op)
    (match op
      [(ast-reg kind (? exact-nonnegative-integer? n) _ _ _ _ _)
       (cond
         [(memq kind '(x w)) (set! gpr (cons n gpr))]
         [(memq kind '(v q d s h b z)) (set! fpr (cons n fpr))]
         [else (void)])]
      [(? ast-mem?)
       (visit (ast-mem-base op))
       (visit (ast-mem-offset op))]
      [(ast-reglist regs _) (for-each visit regs)]
      [(ast-form pieces _) (for-each visit (filter ast-reg? pieces))]
      [_ (void)]))
  (for-each visit (ast-ins-operands ins))
  (values gpr fpr))

;; 指令中出现的谓词寄存器编号 (pn8 即 p8)
(define (physical-pred-numbers ins)
  (define (visit op)
    (match op
      [(ast-reg (or 'p 'pn) (? exact-nonnegative-integer? n) _ _ _ _ _) (list n)]
      [(? ast-mem?) (append (visit (ast-mem-base op)) (visit (ast-mem-offset op)))]
      [(ast-reglist regs _) (append-map visit regs)]
      [(ast-form pieces _) (append-map visit (filter ast-reg? pieces))]
      [_ '()]))
  (append-map visit (ast-ins-operands ins)))

;; ldr/str 立即数偏移可编码范围: scaled (0..32760, 正) 或 unscaled ldur/stur (-256..255)。
;; 大用户栈帧 + FP 相对负偏移 spill 会超出 -256 → 需先把地址算进临时寄存器。
(define (spill-off-in-range? off) (and (>= off -256) (<= off 32760)))

;; 计算 spill slot 相对 base 的偏移量 (FP 负 / SP 正)。
;; FP 相对: spill 区由插入的 `sub sp,#spillsize` (在 `mov fp,sp` 之后, 用户 `sub sp`
;; 之前) 预留, 位于 [fp-spillsize, fp] —— 在用户栈帧之上。故偏移 = -(slot+size),
;; 不含 sp-adjustment (用户帧大小); 否则会与用户帧区间重叠 (SIGBUS)。
;; 无用户帧时 sp-adjustment=0, 与旧式一致 (行为不变)。
(define (spill-slot-offset* slot use-fp? sp-adjustment)
  (if use-fp?
      (- (+ (spill-slot-offset slot) (spill-slot-size slot)))
      (spill-slot-offset slot)))

(define (spill-reg-kind orig-reg)
  (define width (reg-id-width orig-reg))
  (case (reg-id-class orig-reg)
    [(gpr) (if (= width 32) 'w 'x)]
    [(fpr) (case width [(32) 's] [(64) 'd] [else 'q])]
    [else 'x]))

;; 为超范围偏移在 addr-tmp (GPR 编号) 内构造有效地址 base±|off|。
;; off 为编译期常量; |off|<=4095 用单条 sub/add 立即数; 否则 movz(+movk)+寄存器加减。
(define (make-addr-materialize addr-tmp base-reg off loc)
  (define mag (abs off))
  (define op (if (negative? off) 'sub 'add))
  (define addr (ast-reg 'x addr-tmp #f #f #f #f no-srcloc))
  (define base (ast-reg 'x base-reg #f #f #f #f no-srcloc))
  (if (<= mag 4095)
      (list (ast-ins op #f (list addr base (ast-imm mag no-srcloc)) loc))
      (let ([lo (bitwise-and mag #xffff)] [hi (arithmetic-shift mag -16)])
        (append
         (list (ast-ins 'movz #f (list addr (ast-imm lo no-srcloc)) loc))
         (if (> hi 0)
             (list (ast-ins 'movk #f (list addr (ast-imm hi no-srcloc)
                                           (ast-shift 'lsl 16 no-srcloc)) loc))
             '())
         (list (ast-ins op #f (list addr base addr) loc))))))

;; 返回指令列表 (通常 1 条; 超范围时先物化地址)。
(define (make-load-instruction temp-reg-num slot orig-reg use-fp? sp-adjustment [loc no-srcloc]
                               #:addr-tmp [addr-tmp #f])
  (define reg-kind (spill-reg-kind orig-reg))
  (define base-reg (if use-fp? 29 'sp))
  (define offset (spill-slot-offset* slot use-fp? sp-adjustment))
  (define val (ast-reg reg-kind temp-reg-num #f #f #f #f no-srcloc))
  (cond
    [(spill-off-in-range? offset)
     (list (ast-ins 'ldr #f
             (list val (ast-mem (ast-reg 'x base-reg #f #f #f #f no-srcloc)
                                (ast-imm offset no-srcloc) 'offset #f #f no-srcloc))
             loc))]
    [(or (eq? (reg-id-class orig-reg) 'gpr) addr-tmp)
     ;; 地址物化进 GPR: GPR 值用 temp 本身 (先地址后值), FPR 值用调用方给的 addr-tmp
     (define a (if (eq? (reg-id-class orig-reg) 'gpr) temp-reg-num addr-tmp))
     (append (make-addr-materialize a base-reg offset loc)
             (list (ast-ins 'ldr #f
                     (list val (ast-mem (ast-reg 'x a #f #f #f #f no-srcloc)
                                        (ast-imm 0 no-srcloc) 'offset #f #f no-srcloc))
                     loc)))]
    [else (error 'make-load-instruction "spill offset ~a out of range for non-GPR" offset)]))

(define (make-store-instruction temp-reg-num slot orig-reg use-fp? sp-adjustment [loc no-srcloc]
                                #:addr-tmp [addr-tmp-arg #f])
  (define reg-kind (spill-reg-kind orig-reg))
  (define base-reg (if use-fp? 29 'sp))
  (define offset (spill-slot-offset* slot use-fp? sp-adjustment))
  (define val (ast-reg reg-kind temp-reg-num #f #f #f #f no-srcloc))
  (cond
    [(spill-off-in-range? offset)
     (list (ast-ins 'str #f
             (list val (ast-mem (ast-reg 'x base-reg #f #f #f #f no-srcloc)
                                (ast-imm offset no-srcloc) 'offset #f #f no-srcloc))
             loc))]
    [(or (eq? (reg-id-class orig-reg) 'gpr) addr-tmp-arg)
     ;; 值在 temp 中; 地址物化进调用方给的空闲 GPR (缺省为另一个 IP 寄存器)
     (define addr-tmp (or addr-tmp-arg (if (= temp-reg-num 16) 17 16)))
     (append (make-addr-materialize addr-tmp base-reg offset loc)
             (list (ast-ins 'str #f
                     (list val (ast-mem (ast-reg 'x addr-tmp #f #f #f #f no-srcloc)
                                        (ast-imm 0 no-srcloc) 'offset #f #f no-srcloc))
                     loc)))]
    [else (error 'make-store-instruction "spill offset ~a out of range for non-GPR" offset)]))

;; NEON spill: GPR -> NEON (fmov d, x)
(define (make-neon-store-instruction temp-reg-num neon-reg-num orig-reg [loc no-srcloc])
  (define width (reg-id-width orig-reg))
  (define src-kind (if (= width 32) 'w 'x))
  (define dst-kind (if (= width 32) 's 'd))
  (ast-ins 'fmov #f
           (list (ast-reg dst-kind neon-reg-num #f #f #f #f no-srcloc)
                 (ast-reg src-kind temp-reg-num #f #f #f #f no-srcloc))
           loc))

;; NEON restore: NEON -> GPR (fmov x, d)
(define (make-neon-load-instruction temp-reg-num neon-reg-num orig-reg [loc no-srcloc])
  (define width (reg-id-width orig-reg))
  (define dst-kind (if (= width 32) 'w 'x))
  (define src-kind (if (= width 32) 's 'd))
  (ast-ins 'fmov #f
           (list (ast-reg dst-kind temp-reg-num #f #f #f #f no-srcloc)
                 (ast-reg src-kind neon-reg-num #f #f #f #f no-srcloc))
           loc))

;; ============================================================
;; 寄存器替换
;; ============================================================

(define (substitute-registers ins assignment coalesced abi)
  (match ins
    [(ast-ins mnem suffix operands loc)
     (ast-ins mnem suffix
              (map (lambda (op) (substitute-operand op assignment coalesced abi)) operands)
              loc)]
    [_ ins]))

(define (substitute-operand op assignment coalesced abi)
  (match op
    [(ast-reg kind id group-size index element pred-mode loc)
     (define width (case kind [(x) 64] [(w) 32] [(z v q) 128] [(d) 64] [(s) 32] [(h) 16] [(b) 8] [else 64]))
     (define class (case kind [(x w) 'gpr] [(z v d s h b q) 'fpr] [(p pn) 'predicate] [else 'gpr]))
     (define virtual? (symbol? id))

     (if virtual?
         (let* ([rid (reg-id class (canonical-width class) id #t)]
                [direct-color-or-phys (reg-om-ref assignment rid #f)]
                [resolved-rid (reg-om-ref coalesced rid rid)]
                [color-or-phys (or direct-color-or-phys
                                   (reg-om-ref assignment resolved-rid #f))])
           (cond
             ;; Found a mapping - either an allocator color, or an explicit
             ;; physical reg-id used by rewrite-time spill temporaries.
             [color-or-phys
              (cond
                [(reg-id? color-or-phys)
                 (ast-reg kind (reg-id-id color-or-phys) group-size index element pred-mode loc)]
                [else
                 (let ([phys-num (abi-color->reg abi class color-or-phys)])
                   (if phys-num
                       (ast-reg kind phys-num group-size index element pred-mode loc)
                       op))])]
             ;; Check if resolved to a physical reg-id
             [(and (reg-id? resolved-rid) (reg-id-physical? resolved-rid))
              (ast-reg kind (reg-id-id resolved-rid) group-size index element pred-mode loc)]
             ;; No mapping found - keep original
             [else op]))
         op)]

    [(ast-mem base offset index-mode shift extend loc)
     (ast-mem (substitute-operand base assignment coalesced abi)
              (if offset (substitute-operand offset assignment coalesced abi) #f)
              index-mode shift extend loc)]

    [(ast-reglist regs loc)
     (ast-reglist (map (lambda (r) (substitute-operand r assignment coalesced abi)) regs) loc)]

    [_ op]))

;; ============================================================
;; 格式化
;; ============================================================

(define (format-spill-slots slots)
  (define lines '())
  (define (add-line! s) (set! lines (cons s lines)))

  (add-line! "=== 溢出槽 ===")
  (add-line! (format "数量: ~a" (pvector-length slots)))

  (when (> (pvector-length slots) 0)
    (add-line! "")
    (for ([slot (in-pvector slots)] [i (in-naturals)])
      (add-line! (format "  [~a] offset=~a size=~a reg=~a"
                         i (spill-slot-offset slot) (spill-slot-size slot)
                         (format-reg-id (spill-slot-reg slot))))))

  (add-line! "")
  (add-line! (format "栈帧大小: ~a 字节" (compute-frame-size slots)))
  (string-join (reverse lines) "\n"))

(define (format-reg-id r)
  (define prefix (case (reg-id-class r) [(gpr) "x"] [(fpr) "v"] [else "?"]))
  (if (reg-id-virtual? r)
      (format "~a.~a" prefix (reg-id-id r))
      (format "~a~a" prefix (reg-id-id r))))
