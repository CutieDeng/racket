#lang racket

;; ============================================================
;; pipeline/util/regalloc/rewriter.rkt - 指令重写
;; ============================================================

(require "../../../semantic/util/control-flow.rkt"
         (only-in "frame-lift.rkt" frame-transitions frame-unbalanced-exit)
         "spill-registers.rkt"
         "../../../semantic/util/use-def.rkt"
         "../../../semantic/util/prefix.rkt"
         (only-in "../../../semantic/util/branch-info.rkt" call-instruction? branch-instruction?)
         (only-in "../../../grammar/util/use-def.rkt" register-constraints/cached instruction-match)
         (only-in "../../../grammar/util/store.rkt" current-grammar)
         "../../../parser/util/ast.rkt"
         "types.rkt"
         "allocator.rkt"
         "abi.rkt"
         "abi-infer.rkt"
         "call-clobbers.rkt"
         (only-in "callee-saved.rkt" temp-excluded-preserved)
         "liveness.rkt"
         "sve-spill.rkt"
         (only-in "save-points.rkt" epilogue-load-locs)
         "spill-layout.rkt"
         "physical-regs.rkt"
         (only-in "../../../semantic/util/frame-pointer.rkt"
                  fn-entry-frame-pointer? entry-frame-setup-index frame-directive? fp-reg? sp-reg?
                  frame-record-pop? save-directive?)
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
  format-spill-slots)

;; ============================================================
;; 栈帧布局
;; ============================================================

;; base: 槽位起始偏移 (前几轮已预留的溢出区字节数, 见 rewrite-function)
(define (compute-spill-slots spilled-regs #:base [base 0])
  (define current-offset base)
  (for/fold ([slots (pvector-empty)])
            ([reg (in-pvector spilled-regs)])
    ;; 宽度为规范宽度 (types.rkt canonical-width: gpr 64、fpr 128、谓词 16); 其他宽度不是定长槽
    ;; (原先 else 8 兜底, 评审 2 S-7)
    (define size (case (reg-id-width reg)
                   [(8 16 32 64 128) (quotient (reg-id-width reg) 8)]
                   [else (error 'compute-spill-slots "~a 的宽度 ~a 不能放进定长溢出槽"
                                reg (reg-id-width reg))]))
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
;;     故重建完整链在任意使用点都等于原值)；
;;   - 没有别名合并进它 (合并类只有它自己): 别名的定义写的是同一个寄存器, 不在链里
;;     (rewrite-function 传入时剔除; 合并 v9.3-dev 时移植)。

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
;; 可伸缩溢出区的基址偏移 S (Xb = fp - S) 与 z 槽个数 (sve-spill.rkt); fp-above: 定长溢出区
;; 在帧记录之上时槽的起点 D (槽在 [x29, #D + off]), 在 x29 之下时 #f (spill-layout.rkt)
(struct spill-ctx (fpr-temps pred-temps sve-base sve-np sve-skip fp-above))

;; fpr-temps / pred-temps: FPR、谓词溢出临时寄存器 (分配时已禁用)
;; contract-abi: 函数声明的契约 (abi 是分配用的有效 ABI, 没有 .save 时 preserved 已移进 banned);
;; NEON 落脚不用契约要保住的 FPR
(define (rewrite-function fn alloc-result #:abi [abi arm64-abi] #:call-contracts [contracts #f]
                          #:contract-abi [contract-abi abi]
                          #:fpr-temps [fpr-temp-pool default-fpr-temps]
                          #:pred-temps [pred-temp-pool '(7 6 5 4)])
  (define assignment (alloc-result-assignment alloc-result))
  (define spilled-all (alloc-result-spilled alloc-result))
  (define coalesced (alloc-result-coalesced alloc-result))
  ;; 重物化分析：把可由立即数链重建的溢出寄存器从"栈槽 spill"中剔除，
  ;; 改为使用点重建 (见 analyze-remat)。有别名合并进来的代表不在其中
  (define merged-reps
    (for/fold ([m reg-om-empty]) ([kv (in-reg-om coalesced)]) (reg-om-set m (cdr kv) #t)))
  (define-values (remat-map remat-def-set)
    (analyze-remat fn (for/pvector ([r (in-pvector spilled-all)] #:unless (reg-om-ref merged-reps r #f)) r)))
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
  ;; 定长溢出区的位置 (spill-layout.rkt): 首轮定, 记在函数 info 'fp-spill-layout, 后续轮沿用
  ;; (后续轮时前几轮的预留已在 P 与建帧点之间, 再算 D 会把它算进去)。'above 时槽从 0 排起:
  ;; 用户在 x29 之下的局部量与它不重叠
  ;; 'entry (docs/frame-ir-design.md 4.2): 溢出区在帧的最上面。sp 离开入口深度的那条语句 (压栈、
  ;; 首个 .save、sub sp) 之前多减 S, 回到入口深度的那条 (弹栈、结尾的 .restore、add sp) 之后加回
  ;; (frame-lift.rkt frame-transitions)。整个帧随之下移, 按 sp、x29 的引用都不变; 槽按 x29 寻址的
  ;; 偏移要保存区的大小, 留到 frame-lower.rkt 算。条件见 entry-layout-ok?; 不满足的走原来的两种
  (define layout
    (or (fn-get-info fn 'fp-spill-layout #f)
        (cond
          [(not (and (fn-entry-frame-pointer? fn)
                     (or (positive? (pvector-length spilled)) (> sve-k 0))))
           '(below . #f)]
          ;; (entry . vl?): vl? 为函数里有 z、谓词寄存器 (x29 到帧顶之间可能夹着随向量长度变的
          ;; 保存区、溢出区, 槽的地址先算进临时寄存器)
          [(entry-layout-ok? fn) (cons 'entry (function-has-scalable? fn))]
          [else (let-values ([(kind d) (spill-layout fn (> sve-k 0))]) (cons kind d))])))
  (define entry? (eq? (car layout) 'entry))
  (define entry-vl? (and entry? (cdr layout) #t))
  ;; 可伸缩溢出区只在一轮里排 (它排在定长溢出区之下, 紧贴帧顶 E'; 再来一轮就夹进定长区之间)
  (when (and entry? (> sve-k 0) (or (fn-get-info fn 'fp-spill-sve-units #f) (fn-get-info fn 'fp-spill-reserved #f)))
    (error 'rewrite-function "函数 ~a: 后续轮溢出出现 SVE z/谓词值 (不支持)" (asm-function-name fn)))
  (define above-d (and (eq? (car layout) 'above) (cdr layout)))
  (define user-fixed (user-fp-local-depth fn))
  (define user-vl (user-fp-scalable-depth fn))
  (define spill-base (or reserved (if (or above-d entry?) 0 user-fixed)))
  (define spill-slots (compute-spill-slots spilled #:base spill-base))
  ;; 只有 z/谓词溢出时, 定长区也要盖住用户的定长局部量: 可伸缩槽从 B = fp - S 往下排
  (define spill-stack-size
    (cond
      [(not (pvector-empty? spill-slots)) (- (compute-frame-size spill-slots) (or reserved 0))]
      [(and (> sve-k 0) (not reserved)) spill-base]
      [else 0]))
  ;; 用户在 x29 之下的可伸缩局部量 (u 个 VL) 排在可伸缩槽之上; 定长槽 (按字节寻址) 排不到
  ;; 它之下, 与之并存时报错
  (when (and (not above-d) (not entry?) (> user-vl 0) (or (not (pvector-empty? spill-slots)) (and (> sve-k 0) (> user-fixed 0))))
    (error 'rewrite-function
           "函数 ~a: 用户按 [x29, #-k, mul vl] 用了 x29 之下 ~a 个 VL 的局部量, 与~a并存时溢出槽排不开"
           (asm-function-name fn) user-vl
           (if (pvector-empty? spill-slots) "用户 x29 之下的定长局部量" "定长溢出槽")))
  (define sve-units* (cond [(zero? sve-k) 0] [entry? sve-k] [else (+ sve-k user-vl)]))

  ;; 溢出临时寄存器须避开指令前后活着的物理寄存器 (x16/x17 可能是用户直接写的
  ;; 寄存器, 如域乘 ABI 的输出; 评审 1 R5-4)。有溢出或重物化时才算活跃
  (define liveness
    (and (or (positive? (pvector-length spilled)) (not (reg-om-empty? remat-map)))
         (analyze-liveness fn)))

  ;; 检测是否建立了 frame pointer
  (define use-fp? (fn-entry-frame-pointer? fn))

  ;; 检测函数中的 SP 修改量（用于调整 FP-based spill 偏移）
  (define sp-adjustment (detect-sp-adjustment fn))

  ;; 收集函数中使用的 NEON 寄存器（本函数直接使用的）
  (define used-neon-regs (collect-used-neon-regs fn))

  ;; 本函数里的调用改写的 FPR (call-clobbers.rkt; 原先取被调方推断的 FPR 写集, 推断在
  ;; 被调方分配之前, 漏了它的虚拟寄存器分到的 v16-v31)。落脚的是 64 位的 GPR 值 (d 视图)
  (define call-clobbered-fpr (fn-call-clobbers fn contracts 'fpr #:width 64))

  ;; NEON scratch 寄存器 (v16-v31): 溢出的 GPR 整个函数都住在这里
  ;; 排除：本函数直接写出的 + 被调函数会 clobber 的 + 分给 FPR 虚拟寄存器的
  ;; (替换之后才出现, 评审 1 R5-2) + FPR 溢出临时寄存器 + 契约要保住而不由 .save all 存的
  (define unavailable-neon
    (intbits-union used-neon-regs call-clobbered-fpr
                   (assigned-fpr-regs assignment abi)
                   (for/fold ([bs intbits-empty]) ([r (in-list fpr-temp-pool)]) (intbits-set bs r))
                   (temp-excluded-preserved fn contract-abi 'fpr)))

  (define available-neon-spill-regs
    (for/list ([i (in-list high-fprs)]
               #:unless (intbits-ref unavailable-neon i))
      i))

  ;; 统计 GPR spills
  (define num-gpr-spills (count-gpr-spills spilled))
  ;; FPR 值没有落脚的寄存器 (NEON 落脚只给 GPR), 只能溢出到按 x29 寻址的槽 (评审 2 R-18:
  ;; 原先选了 NEON 策略, 重写时查不到落脚寄存器, 内部错误 match*)
  (define num-fpr-spills (- (pvector-length spilled) num-gpr-spills))
  (when (and (not use-fp?) (positive? num-fpr-spills))
    (error 'rewrite-function "函数 ~a 的 ~a 个 FPR 值需要溢出, 须先建立帧 (.save 之后 mov fp, sp 或 .frame)"
           (asm-function-name fn) num-fpr-spills))

  ;; 决定 spill 策略
  ;; 1. 优先使用 FP-based 栈 spilling（当 FP 建立且有 SP 调整信息时）
  ;; 2. 其次使用安全的 NEON 寄存器（不被调用 clobber 的）
  (define spill-strategy
    (cond
      ;; frame=raw 的函数不分析 sp、x29 的用法, 栈上的溢出区无从布局 (docs/frame-ir-design.md 4.11)
      ;; (spilled 里不含可伸缩的 z/谓词值, 它们单算 sve-k)。借用临时寄存器时的 str xN, [sp, #-16]! /
      ;; ldr xN, [sp], #16 不算: 它只要求 sp 是可用的栈指针, 不依赖帧的布局
      [(and use-fp? (eq? (fn-get-info fn 'frame #f) 'raw)
            (or (positive? (pvector-length spilled)) (> sve-k 0)))
       (error 'rewrite-function "函数 ~a 按 frame=raw 处理 (不分析栈帧; 函数的 frame= 属性或 --frame), 不能溢出到栈; 需要溢出 ~a 个值与 ~a 个向量长度单位的可伸缩值。改成 frame=auto 并按标准写法建帧, 或减少同时活跃的值"
              (asm-function-name fn) (pvector-length spilled) sve-k)]
      ;; 有 FP 建立，优先使用 FP-based 栈 spilling
      [use-fp?
       'fp-stack]
      ;; 有足够的安全 NEON 寄存器可用
      [(<= num-gpr-spills (length available-neon-spill-regs))
       'neon-regs]
      ;; 无法 spill - 输出详细调试信息
      [else
       (define callee-info
         (if contracts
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
  (define ctx (spill-ctx fpr-temp-pool pred-temp-pool spill-stack-size sve-np (if entry? 0 user-vl)
                         (cond [entry-vl? 'entry-vl] [entry? 'entry] [else above-d])))
  ;; 'above 的预留点 (spill-layout.rkt): 帧记录压栈之前时插在前几轮的预留之前 (本轮的区在
  ;; 它们之上, 前几轮的槽偏移不变), 还回在帧记录弹出之后; .save 之后时插在 .save 的下一条
  ;; 之前 (同样在前几轮之前), 还回在结尾 load! 之前
  (define point (and above-d (spill-reserve-point fn)))
  (define prev-reserve-count (fn-get-info fn 'fp-spill-reserve-count 0))
  (define reserve-index
    (and point
         (if (eq? (car point) 'before-push)
             (let ([k (- (cdr point) prev-reserve-count)]
                   [instrs (basic-block-instructions (fn-entry-block fn))])
               ;; 压栈之前的 prev-reserve-count 条应是前几轮的 sub sp
               (for ([i (in-range k (cdr point))])
                 (define st (pvector-ref instrs i))
                 (unless (and (ast-ins? st) (eq? (ast-ins-mnemonic st) 'sub)
                              (sp-reg? (car (ast-ins-operands st))))
                   (error 'rewrite-function "函数 ~a: 帧记录压栈之前不是前几轮预留的 sub sp: ~a"
                          (asm-function-name fn) (ast->string st))))
               k)
             (cdr point))))
  (define release-after-push-pop? (and point (eq? (car point) 'before-push)))

  ;; 以下是溢出区在 x29 之下时 (spill-layout.rkt 'below); 在帧记录之上时见上面的预留点。
  ;; 插入的 `sub sp` 在哪里还回: load! 之前; 手写序言 (stp x29, x30, [sp, #-16]!)
  ;; 而没有 load! 时, 在弹出帧记录 (ldp x29, x30, [sp], #n) 之前 (评审 1 R5-5);
  ;; 用户自己 `mov sp, fp` 的块不还。都没有时报错, 不生成 sp 失衡的代码
  (define has-load!? (fn-has-stmt? fn load-directive?))
  ;; 还回只在结尾 load! 之前 (save-points.rkt, 与 save-load 释放保存区共用; 评审 2 R-9: 原先每个
  ;; load! 前都还, 中途的 .restore 也还, sp 多还一次)
  (define epilogue-locs (epilogue-load-locs fn))
  (define release-at-frame-pop? (not has-load!?))
  ;; 溢出区预留在建帧点之后。首个 .save 在建帧点之前 (.save all; mov fp, sp) 时保存区在溢出区之上,
  ;; 先还溢出区再恢复; 建帧点在首个 .save 之前 (手写帧记录 stp x29, x30 ...; mov x29, sp 之后
  ;; .save) 时溢出区在保存区之上, 恢复完再还 (评审 3 R-3: 原先一律先还, .restore 的 [sp, #off]
  ;; 错位, 读回的 x19-x28 是溢出槽里的值)
  (define release-after-load?
    (let* ([entry (fn-entry-block fn)]
           [setup-k (entry-frame-setup-index fn)]
           [first-save (and entry (for/first ([ins (in-pvector (basic-block-instructions entry))] [k (in-naturals)]
                                              #:when (save-directive? ins))
                                    k))])
      (and setup-k (or (not first-save) (> first-save setup-k)))))
  (when (and (eq? spill-strategy 'fp-stack) frame-reserve? (not entry?)
             (if release-after-push-pop?
                 (not (fn-has-stmt? fn frame-record-pop?))
                 (and (not has-load!?)
                      (not (fn-has-stmt? fn frame-record-pop?))
                      (not (fn-has-stmt? fn restore-sp-from-fp-ins?)))))
    (error 'rewrite-function
           "函数 ~a 需要 ~a 字节溢出区, 但找不到还回 sp 的位置 (.restore、ldp x29, x30, [sp], #n 或 mov sp, fp)"
           (asm-function-name fn) spill-stack-size))

  ;; 为 NEON spill 分配寄存器
  (define neon-spill-map
    (if (eq? spill-strategy 'neon-regs)
        (assign-neon-spill-regs spilled available-neon-spill-regs)
        reg-om-empty))

  (define transitions (if entry? (frame-transitions fn) (hash)))
  (when (and entry? (eq? spill-strategy 'fp-stack) frame-reserve?)
    (define st (frame-unbalanced-exit fn))
    (when st
      (error 'rewrite-function
             "函数 ~a 要溢出到栈, 而这条在 sp 还没回到入口深度时离开函数 (由别处的代码拆帧), 溢出区还不回: ~a"
             (asm-function-name fn) (ast->string st))))
  (when (and entry? (eq? spill-strategy 'fp-stack) frame-reserve?
             (not (for/or ([(k v) (in-hash transitions)]) (eq? v 'enter))))
    (error 'rewrite-function "函数 ~a 要溢出到栈, 但找不到 sp 离开入口深度的语句 (内部错误)" (asm-function-name fn)))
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
                                        #:frame-setup-index (and insert-fp-spill-prologue? (not above-d) (not entry?)
                                                                 (entry-frame-setup-index fn))
                                        #:reserve-index (and insert-fp-spill-prologue? (not entry?) reserve-index)
                                        #:release-after-push-pop? release-after-push-pop?
                                        #:above? (or entry? (and above-d #t))
                                        ;; 'entry: 预留、还回跟着 sp 离开、回到入口深度的语句
                                        #:transition (and entry? (eq? spill-strategy 'fp-stack)
                                                          (lambda (k) (hash-ref transitions (cons bb-key k) #f)))
                                        #:fp-spill-stack-size spill-stack-size
                                        #:sve-units sve-units*
                                        #:epilogue-load? (lambda (k) (hash-ref epilogue-locs (cons bb-key k) #f))
                                        #:release-after-load? release-after-load?))
      (intmap-set blocks bb-key new-block)))

  (define rewritten (struct-copy asm-function fn [blocks new-blocks]))
  (define reserving? (and (eq? spill-strategy 'fp-stack) (> spill-stack-size 0)))
  (let* ([r (if reserving?
                (fn-set-info rewritten 'fp-spill-reserved (+ (or reserved 0) spill-stack-size))
                rewritten)]
         [r (if (eq? spill-strategy 'fp-stack) (fn-set-info r 'fp-spill-layout layout) r)]
         [r (if (and entry? (> sve-k 0)) (fn-set-info r 'fp-spill-sve-units sve-k) r)])
    (if (and reserving? reserve-index)
        (fn-set-info r 'fp-spill-reserve-count
                     (+ prev-reserve-count (length (sp-adjust-instructions 'sub spill-stack-size no-srcloc))))
        r)))

;; 溢出区能不能随 sp 离开入口深度时预留 (docs/frame-ir-design.md 4.2; frame-lower.rkt 把槽偏移
;; 换成 x29 的偏移): 经过栈帧分析 (frame-lift.rkt), 全函数的建帧点都在同一个深度, 深度没有随向量
;; 长度变的部分, 且建帧点在入口 sp 之下 (建帧时 sp 还在入口深度的函数没有地方预留)
(define (entry-layout-ok? fn)
  (define depth (fn-get-info fn 'frame-fp-depth #f))
  (and (pair? depth) (exact-integer? (cdr depth))
       (or (car depth) (positive? (cdr depth)))))

;; 函数里有没有 z、谓词寄存器 (指令的操作数与指示的参数里)
(define (function-has-scalable? fn)
  (for/or ([st (in-list (fn-instruction-list fn))])
    (define (scalable? x)
      (cond [(ast-reg? x) (and (memq (ast-reg-kind x) '(z p pn)) #t)]
            [(ast-mem? x) (or (scalable? (ast-mem-base x)) (scalable? (ast-mem-offset x)))]
            [(ast-reglist? x) (ormap scalable? (ast-reglist-regs x))]
            [(pair? x) (or (scalable? (car x)) (scalable? (cdr x)))]
            [else #f]))
    (cond [(ast-ins? st) (ormap scalable? (ast-ins-operands st))]
          [(ast-directive? st) (scalable? (ast-directive-args st))]
          [else #f])))

;; 函数全部语句 (按块序)
(define (fn-instruction-list fn)
  (for*/list ([kv (in-intmap-pairs (asm-function-blocks fn))]
              [s (in-pvector (basic-block-instructions (cdr kv)))])
    s))

;; 用户在 x29 之下用的定长局部量的深度 (按 16 对齐): [x29, #-k] 访存的最深处, 与用户自己
;; sub sp, sp, #N 的最大 N 取大 (评审 2 R-12: 原先只看 [x29, #-k], sub x.b, x29, #32 这样
;; 算出的指针访问的局部量不计, 与溢出槽重叠)。sub sp 在建帧之前时多留 N 字节, 不影响正确性
(define (user-fp-local-depth fn)
  (define deepest
    (for*/fold ([m 0])
               ([kv (in-intmap-pairs (asm-function-blocks fn))]
                [ins (in-pvector (basic-block-instructions (cdr kv)))]
                #:when (ast-ins? ins)
                [op (in-list (ast-ins-operands ins))]
                #:when (ast-mem? op))
      (define off (ast-mem-offset op))
      (if (and (fp-base? op) (not (mul-vl? op))
               (ast-imm? off)
               (exact-integer? (ast-imm-value off))
               (negative? (ast-imm-value off)))
          (max m (- (ast-imm-value off)))
          m)))
  (define d (max deepest (detect-sp-adjustment fn)))
  (* 16 (quotient (+ d 15) 16)))

;; 用户在 x29 之下用的可伸缩局部量的 VL 个数: [x29, #-k, mul vl] 的最大 k, 与用户自己
;; addvl sp, sp, #-K 的最大 K 取大 (评审 2 R-12)
(define (user-fp-scalable-depth fn)
  (for*/fold ([m 0])
             ([kv (in-intmap-pairs (asm-function-blocks fn))]
              [ins (in-pvector (basic-block-instructions (cdr kv)))]
              #:when (ast-ins? ins))
    (define ops (ast-ins-operands ins))
    (define from-addvl
      (match (cons (ast-ins-mnemonic ins) ops)
        [(list 'addvl (? sp-reg?) (? sp-reg?) (? ast-imm? k))
         (if (negative? (ast-imm-value k)) (- (ast-imm-value k)) 0)]
        [_ 0]))
    (define from-mem
      (for/fold ([m 0]) ([op (in-list ops)] #:when (and (ast-mem? op) (fp-base? op) (mul-vl? op)))
        (define off (ast-mem-offset op))
        (if (and (ast-imm? off) (exact-integer? (ast-imm-value off)) (negative? (ast-imm-value off)))
            (max m (- (ast-imm-value off)))
            m)))
    (max m from-addvl from-mem)))

(define (fp-base? mem)
  (fp-reg? (ast-mem-base mem)))

(define (mul-vl? mem)
  (define sh (ast-mem-shift mem))
  (and (ast-shift? sh) (eq? (ast-shift-kind sh) '|mul vl|)))


;; 收集所有被调函数 clobber 的 FPR 寄存器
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
  ;; 进寄存器列表、内存操作数, 认 z (physical-regs.rkt; 评审 2 U-8/R-1: 原先只看顶层
  ;; ast-reg 且种类写死 v q d s h b, ld1 {v16.4s, v17.4s} 之后 v16 被选作溢出临时)
  (define used intbits-empty)
  (fn-for-each-block fn
    (lambda (block)
      (for ([ins (in-pvector (basic-block-instructions block))])
        (define-values (_gpr fpr) (physical-reg-numbers ins))
        (for ([n (in-list fpr)])
          (set! used (intbits-set used n))))))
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

;; 一条指令同时用到的溢出 FPR 值的最多个数 (同一值读写共用一个临时寄存器); movprfx 与
;; 下一条一起重写 (rewrite-block), 合起来算
(define (fpr-spill-temps-needed fn alloc-result)
  (spill-temps-needed fn alloc-result 'fpr))

;; 同上, 谓词 (可伸缩溢出, sve-spill.rkt)
(define (pred-spill-temps-needed fn alloc-result)
  (spill-temps-needed fn alloc-result 'predicate))

;; 谓词临时寄存器候选: p7 到 p0 中本函数没有直接写出的 (取低号: 作控制谓词的字段多为 3 位);
;; 没有 .save all 时去掉契约要保住的 (callee-saved.rkt temp-excluded-preserved)
(define (pred-spill-temp-pool fn contract-abi)
  (define used
    (remove-duplicates
     (for*/list ([kv (in-intmap-pairs (asm-function-blocks fn))]
                 [ins (in-pvector (basic-block-instructions (cdr kv)))]
                 #:when (ast-ins? ins)
                 [n (in-list (physical-pred-numbers ins))])
       n)))
  (define kept (temp-excluded-preserved fn contract-abi 'predicate))
  (for/list ([i (in-range 7 -1 -1)] #:unless (memv i used) #:unless (intbits-ref kept i)) i))

(define (spill-temps-needed fn alloc-result class)
  (define coalesced (alloc-result-coalesced alloc-result))
  (define spilled
    (for/fold ([m reg-om-empty])
              ([r (in-pvector (alloc-result-spilled alloc-result))]
               #:when (eq? (reg-id-class r) class))
      (reg-om-set m r #t)))
  (if (reg-om-empty? spilled)
      0
      (for*/fold ([k 0] [held '()] #:result k)
                 ([kv (in-intmap-pairs (asm-function-blocks fn))]
                  [ins (in-pvector (basic-block-instructions (cdr kv)))]
                  #:when (ast-ins? ins))
        (define ud (extract-use-def ins))
        (define ids
          (remove-duplicates
           (append held
                   (for*/list ([ref (in-list (append (use-def-flat-uses ud) (use-def-flat-defs ud)))]
                               [rid (in-value (let ([r (reg-ref->reg-id ref)]) (reg-om-ref coalesced r r)))]
                               #:when (reg-om-ref spilled rid #f))
                     rid))))
        ;; 前缀可连成链 (MOPS 三条): 链上的一并计
        (values (max k (length ids))
                (if (prefix-instruction? ins) ids '())))))

;; 候选: v16-v31 中本函数没有直接写出的 (AAPCS64 下 v16-v31 都是调用者保存, 不必入栈);
;; 没有 .save all 时去掉契约要保住的。评审 2 S-7: 临时寄存器、NEON 落脚原先不看契约, 契约
;; 保住 v16 以上 (或 p0-p7) 而函数没有 .save 时直接改写调用方的值。评审 3 R-14: 之后一律去掉
;; 契约要保住的, 有 .save all (它存溢出代码写的契约寄存器) 时也去掉, keephi 一类保住
;; v16-v31 的契约下 .save all 加 FPR 溢出被拒
(define (fpr-spill-temp-pool fn contract-abi)
  (define used (collect-used-neon-regs fn))
  (define kept (temp-excluded-preserved fn contract-abi 'fpr))
  (for/list ([i (in-list high-fprs)] #:unless (intbits-ref used i) #:unless (intbits-ref kept i)) i))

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

(define (load-directive? ins)
  (and (ast-directive? ins)
       (eq? (ast-directive-kind ins) 'load!)))

;; 弹出帧记录: ldp x29, x30, [sp], #n (或 ldr x29, [sp], #n)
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
              (sp-reg? (car ops))
              (fp-reg? (cadr ops))))))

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
                        ;; 入口块里建帧点的下标 (frame-pointer.rkt entry-frame-setup-index): 溢出区
                        ;; 预留在它之后; 不预留时 #f
                        #:frame-setup-index [setup-k #f]
                        #:fp-spill-stack-size [fp-spill-stack-size 0]
                        #:sve-units [sve-units 0]
                        #:epilogue-load? [epilogue-load? (lambda (k) #t)]
                        #:release-after-load? [release-after-load? #f]
                        ;; 定长溢出区在帧记录之上 (spill-layout.rkt): 预留插在入口块第 reserve-index
                        ;; 条之前; 帧记录压栈之前预留的, 在帧记录弹出之后还回
                        #:reserve-index [reserve-k #f]
                        #:release-after-push-pop? [release-after-push-pop? #f]
                        #:above? [above? #f]
                        ;; 'entry 布局: 下标 -> 'enter (之前预留) | 'leave (之后还回) | #f
                        #:transition [transition #f])
  ;; 预留: sub sp, sp, #S 之后 addvl sp, sp, #-K; 还回反序
  (define reserve? (or (> fp-spill-stack-size 0) (> sve-units 0)))
  (define (reserve-instructions loc)
    (append (sp-adjust-instructions 'sub fp-spill-stack-size loc)
            (sve-adjust-instructions (- sve-units) loc)))
  (define (release-instructions loc)
    (append (sve-adjust-instructions sve-units loc)
            (sp-adjust-instructions 'add fp-spill-stack-size loc)))
  (define (append-all r l) (for/fold ([r r]) ([i (in-list l)]) (pvector-cons-right r i)))
  (define instructions (basic-block-instructions block))
  ;; 用户函数若自行 `mov sp, fp` 拆帧, 跳过 rewriter 的反预留 add。
  ;; 帧记录之上的溢出区不受 mov sp, fp 影响, 照常还回
  (define manual-sp-teardown?
    (and (not above?)
         (for/or ([ins (in-pvector instructions)]) (restore-sp-from-fp-ins? ins))))
  (define n-instructions (pvector-length instructions))
  (define-values (rewritten-instructions _held)
    (for/fold ([acc (pvector-empty)]
               [held '()])  ; 前缀 (movprfx、MOPS 序言/主体) 的下标, 逆序: 与下一条一起重写
                            ; (评审 2 U-7、U-14)
              ([ins (in-pvector instructions)]
               [k (in-naturals)])
      ;; 帧记录之上的溢出区: 预留点之前预留
      (define result
        (cond
          [(and reserve? (or (eqv? k reserve-k) (and transition (eq? (transition k) 'enter))))
           (unless (null? held)
             (error 'rewrite-block "溢出区预留点在前缀指令与下一条之间: ~a" (ast->string ins)))
           (append-all acc (reserve-instructions (ast-srcloc ins)))]
          [else acc]))
      (define-values (out held*)
       (cond
        ;; 重物化：删除构成配方的立即数 def 指令 (值将在使用点重建)
        [(hash-ref remat-def-set ins #f)
         (values result held)]
        ;; 前缀与下一条之间不能插装载/存回: 先留着, 与下一条一起重写
        [(and (prefix-instruction? ins) (< (add1 k) n-instructions)
              (let ([next (pvector-ref instructions (add1 k))])
                (and (ast-ins? next) (not (hash-ref remat-def-set next #f)))))
         (values result (cons k held))]
        [(ast-ins? ins)
         ;; 手写序言、没有 load! 时, 弹出帧记录前还回溢出区 (溢出区在 x29 之下时)
         (define result0
           (if (and release-at-frame-pop?
                    (not above?)
                    (frame-record-pop? ins)
                    (eq? spill-strategy 'fp-stack)
                    reserve?
                    (not manual-sp-teardown?))
               (append-all result (release-instructions (ast-srcloc ins)))
               result))
         (define bundle (append (for/list ([h (in-list (reverse held))]) (pvector-ref instructions h))
                                (list ins)))
         (define result*
           (rewrite-instruction bundle result0 assignment coalesced spill-map abi
                                spill-strategy neon-spill-map sp-adjustment
                                remat-map ctx
                                (if busy
                                    (remove-duplicates
                                     (append (vector-ref busy k)
                                             (append* (for/list ([h (in-list held)]) (vector-ref busy h)))))
                                    '())))
         (cond
           ;; mov fp, sp 之后预留溢出区
           [(and reserve? (eqv? k setup-k))
            (values (append-all result* (reserve-instructions (ast-srcloc ins))) '())]
           ;; 帧记录压栈之前预留的, 弹出帧记录之后还回
           [(and reserve? release-after-push-pop? (frame-record-pop? ins))
            (values (append-all result* (release-instructions (ast-srcloc ins))) '())]
           [else (values result* '())])]
        ;; .frame 之后预留溢出区 (同 mov fp, sp 之后)
        [(and reserve? (eqv? k setup-k) (frame-directive? ins))
         (values (append-all (pvector-cons-right result ins) (reserve-instructions (ast-srcloc ins)))
                 '())]
        [(and (load-directive? ins)
              (epilogue-load? k)
              (eq? spill-strategy 'fp-stack)
              reserve?
              (not release-after-push-pop?)
              (not transition)
              (not manual-sp-teardown?))
         (values (if release-after-load?
                     (append-all (pvector-cons-right result ins) (release-instructions (ast-srcloc ins)))
                     (pvector-cons-right (append-all result (release-instructions (ast-srcloc ins))) ins))
                 '())]
        [else
         (values (pvector-cons-right result ins) '())]))
      ;; 'entry 布局: sp 回到入口深度的语句之后还回
      (if (and reserve? transition (eq? (transition k) 'leave))
          (begin
            (unless (null? held*)
              (error 'rewrite-block "溢出区还回点在前缀指令与下一条之间: ~a" (ast->string ins)))
            (values (append-all out (release-instructions (ast-srcloc ins))) held*))
          (values out held*))))
  (struct-copy basic-block block [instructions rewritten-instructions]))

;; bundle: 一条指令, 或 movprfx 与其后一条 (评审 2 U-7: 原先溢出的装载插在两条之间,
;; clang 拒)。一对时装载都在 movprfx 之前、存回都在后一条之后, 临时寄存器共用: movprfx
;; 写、后一条读的目的经同一个临时寄存器传递, 不装载
(define (rewrite-instruction bundle result assignment coalesced spill-map abi
                             spill-strategy neon-spill-map sp-adjustment
                             remat-map ctx busy-gpr)
  (define uds (map extract-use-def bundle))

  ;; 先按合并表解析到代表寄存器: 合并 (coalesce) 后溢出的节点, 其别名的出现
  ;; 也要从代表的槽装载/存回。只按原始 id 判断时, 别名在本指令里会被替换成
  ;; 代表的临时寄存器却没有装载 (mov x.c, x.a → mov x16, x16)
  (define (spilled-ids refs table)
    (remove-duplicates
     (for*/list ([ref (in-list refs)]
                 [rid (in-value (reg-om-ref coalesced (reg-ref->reg-id ref) (reg-ref->reg-id ref)))]
                 #:when (reg-om-ref table rid #f))
       rid)))

  ;; 前面的指令已写的 (存回在整组之后) 不再装载
  (define-values (loads-needed stores-needed)
    (for/fold ([loads '()] [stores '()]) ([ud (in-list uds)])
      (values (remove-duplicates (append loads (remove* stores (spilled-ids (use-def-flat-uses ud) spill-map))))
              (remove-duplicates (append stores (spilled-ids (use-def-flat-defs ud) spill-map))))))

  ;; 重物化的使用：不从栈槽 reload，而在此处重建
  (define remat-loads
    (remove-duplicates (append-map (lambda (ud) (spilled-ids (use-def-flat-uses ud) remat-map)) uds)))

  (cond
    [(or (not (null? loads-needed)) (not (null? stores-needed)) (not (null? remat-loads)))
     (rewrite-with-spill bundle result assignment coalesced spill-map loads-needed stores-needed abi
                         spill-strategy neon-spill-map sp-adjustment
                         remat-loads remat-map ctx busy-gpr)]
    [else
     (for/fold ([r result]) ([ins (in-list bundle)])
       (define new-ins (substitute-registers ins assignment coalesced abi))
       (check-register-numbers ins new-ins)
       (pvector-cons-right r new-ins))]))

;; 编码对寄存器编号有约束的指令 (grammar/util/reg-constraints.rkt) 与含虚拟寄存器的寄存器
;; 列表 (须连续; 评审 2 R-17: 原先不在复查之列), 替换后再按 MRS 查一次: 约束已交给分配器
;; (interference.rkt collect-encoding-constraints、collect-reg-groups), 溢出临时寄存器
;; (v16 起、x16/x17) 仍可能不合; 不合时报错, 不输出汇编器不收的指令
(define (check-register-numbers ins new-ins)
  (when (or (pair? (register-constraints/cached ins))
            (for/or ([op (in-list (ast-ins-operands ins))])
              (and (ast-reglist? op) (for/or ([r (in-list (ast-reglist-regs op))]) (symbol? (ast-reg-id r))))))
    (define-values (e binds spans) (instruction-match (current-grammar) new-ins))
    (unless e
      (error 'rewrite-function "指令 ~a 分配后为 ~a, 寄存器编号不合编码的约束"
             (ast->string ins) (ast->string new-ins)))))

(define (rewrite-with-spill bundle result assignment coalesced spill-map loads-needed stores-needed abi
                            spill-strategy neon-spill-map sp-adjustment
                            remat-loads remat-map ctx busy-gpr)
  (define ins (car bundle))   ; 报错与源位置
  (define source-loc (ast-srcloc ins))
  ;; 临时寄存器池
  ;; GPR: x16, x17 (IP registers, 分配时禁用)
  ;; FPR: (spill-ctx-fpr-temps ctx), 谓词: (spill-ctx-pred-temps ctx) (分配时禁用, 见
  ;; fpr-spill-temps-needed)
  ;; 前几轮溢出重写已把本指令的部分操作数换成池中寄存器, 本轮须避开。
  ;; GPR 池用尽时 (如 madd 三个源都溢出) 借用本指令未出现的寄存器: 指令前
  ;; 压栈保存、存回之后弹栈恢复; FPR 池用尽时报错。
  (define-values (used-gpr used-fpr) (bundle-physical-reg-numbers bundle))
  (define-values (assigned-gpr _assigned-fpr)
    (bundle-physical-reg-numbers
     (for/list ([i (in-list bundle)]) (substitute-registers i assignment coalesced abi))))
  ;; x16/x17 在本指令前后活着 (用户直接写的物理寄存器) 时不能作临时寄存器
  (define gpr-temps (remove* (append used-gpr busy-gpr) gpr-spill-temps))
  (define fpr-temps (remove* used-fpr (spill-ctx-fpr-temps ctx)))
  (define pred-temps (remove* (append-map physical-pred-numbers bundle) (spill-ctx-pred-temps ctx)))
  (define borrow-candidates
    (remove* (append used-gpr assigned-gpr gpr-spill-temps)
             (append (range 0 16) (range 19 29))))
  (define borrowed '())   ; 按借用顺序

  (define (borrow-gpr!)
    (unless (and (pair? borrow-candidates) (andmap borrowable-ins? bundle))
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
    (define free (for/first ([t (in-list gpr-spill-temps)]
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
                       #:unless (memv c gpr-spill-temps))
             c)))
    (unless (or free (and borrow (andmap borrowable-ins? bundle)))
      (error 'rewrite-function "指令 ~a: ~a, 且没有可用的地址寄存器" (ast->string ins) what))
    (define body (make-body (or free borrow)))
    (if borrow
        (append (list (make-push-instruction borrow source-loc))
                body
                (list (make-pop-instruction borrow source-loc)))
        body))

  ;; 可伸缩溢出区基址 Xb = fp - S (S = 0 时就是 fp)
  (define sve-base (spill-ctx-sve-base ctx))
  ;; 定长槽按 x29 寻址的方式 (spill-slot-offset*): 在帧记录之上时为起点 D, 否则 #t
  (define fp-mode (or (spill-ctx-fp-above ctx) #t))
  ;; 帧顶布局且函数里有 z、谓词 ('entry-vl): 槽的地址一律先算进一个 GPR (frame-lower.rkt 定值)
  (define vl? (eq? fp-mode 'entry-vl))
  (define (sve-instructions op slot temp addr)
    (cond
      [vl? (list (entry-address-instruction addr 'spill-vl 0 source-loc)
                 (entry-sve-access-instruction op slot temp (spill-ctx-sve-np ctx) addr source-loc))]
      [(zero? sve-base)
       (list (sve-access-instruction op slot temp (spill-ctx-sve-np ctx) 29 source-loc
                                     #:skip (spill-ctx-sve-skip ctx)))]
      [else
       (append (make-addr-materialize addr 29 (- sve-base) source-loc)
               (list (sve-access-instruction op slot temp (spill-ctx-sve-np ctx) addr source-loc
                                             #:skip (spill-ctx-sve-skip ctx))))]))

  (define result-with-loads
    (for/fold ([r result-with-remat])
              ([reg (in-list loads-needed)])
      (define slot (reg-om-ref spill-map reg))
      (define temp (reg-om-ref temp-map reg))
      (define load-ins-list
        (cond
          [(sve-slot? slot)
           (if (and (zero? sve-base) (not vl?))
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
              (define off (spill-slot-offset* slot fp-mode sp-adjustment))
              (if (or (eq? (reg-id-class reg) 'gpr) (and (not vl?) (spill-off-in-range? off)))
                  (make-load-instruction temp slot reg fp-mode sp-adjustment source-loc)
                  (with-load-addr-gpr (format "FPR 溢出槽偏移 ~a 越界" off)
                    (lambda (a)
                      (make-load-instruction temp slot reg fp-mode sp-adjustment source-loc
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

  (define result-with-ins
    (for/fold ([r result-with-loads]) ([i (in-list bundle)])
      (define new-ins (substitute-registers i extended-assignment coalesced abi))
      (check-register-numbers i new-ins)
      (pvector-cons-right r new-ins)))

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
             gpr-spill-temps)))
  (define-values (result-with-stores _pending)
    (for/fold ([r result-with-ins]
               [pending store-gpr-temps])
              ([reg (in-list stores-needed)])
      (define slot (reg-om-ref spill-map reg))
      (define temp (reg-om-ref temp-map reg))
      (define use-fp? (and (eq? spill-strategy 'fp-stack) fp-mode))
      (define out-of-range?
        (if (sve-slot? slot)
            (or vl? (positive? sve-base))
            (and (not (eq? spill-strategy 'neon-regs))
                 (or vl? (not (spill-off-in-range? (spill-slot-offset* slot use-fp? sp-adjustment)))))))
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

;; 一组指令里直接写出的物理寄存器编号 (GPR FPR)
(define (bundle-physical-reg-numbers bundle)
  (for/fold ([g '()] [f '()]) ([i (in-list bundle)])
    (define-values (g1 f1) (physical-reg-numbers i))
    (values (remove-duplicates (append g g1)) (remove-duplicates (append f f1)))))

;; 能否在指令前后压栈/弹栈借用寄存器: 不能是分支 (弹栈执行不到), 不能读写 sp
(define (borrowable-ins? ins)
  (and (not (branch-instruction? ins))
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

;; physical-reg-numbers / physical-pred-numbers: physical-regs.rkt (单一来源, 评审 2 R-20)

;; ldr/str 立即数偏移可编码范围: scaled (0..32760, 正) 或 unscaled ldur/stur (-256..255)。
;; 大用户栈帧 + FP 相对负偏移 spill 会超出 -256 → 需先把地址算进临时寄存器。
(define (spill-off-in-range? off) (and (>= off -256) (<= off 32760)))

;; 计算 spill slot 相对 base 的偏移量。use-fp?:
;;   #t     FP 相对, 溢出区在 x29 之下: 由插入的 `sub sp,#spillsize` (在 `mov fp,sp` 之后, 用户
;;          `sub sp` 之前) 预留, 位于 [fp-spillsize, fp]。偏移 = -(slot+size), 不含 sp-adjustment
;;          (用户帧大小); 否则会与用户帧区间重叠 (SIGBUS)
;;   整数 D FP 相对, 溢出区在帧记录之上 (spill-layout.rkt), 从 x29 + D 起: 偏移 = D + slot
;;   #f     SP 相对: 偏移 = slot
(define (spill-slot-offset* slot use-fp? sp-adjustment)
  (cond
    ;; 入口预留: 槽在溢出区里的偏移; 加上 x29 到溢出区底的距离在 frame-lower.rkt
    [(memq use-fp? '(entry entry-vl)) (spill-slot-offset slot)]
    [(exact-integer? use-fp?) (+ use-fp? (spill-slot-offset slot))]
    [use-fp? (- (+ (spill-slot-offset slot) (spill-slot-size slot)))]
    [else (spill-slot-offset slot)]))

;; 定长溢出槽里存取用的视图; 谓词 (与 z) 的槽按 VL 计, 走 sve-spill.rkt, 不经这里
;; (原先谓词落 else 'x, 输出 str x16 一类; 评审 1 R5-8)。reg-id 的宽度恒为规范宽度
;; (gpr 64、fpr 128), 存取整个寄存器 (原先按 32/64 选 w/s/d 的分支走不到, 评审 2 S-7)
(define (spill-reg-kind orig-reg)
  (case (reg-id-class orig-reg)
    [(gpr) 'x]
    [(fpr) 'q]
    [else (error 'spill-reg-kind "~a 不经定长溢出槽" orig-reg)]))

;; 溢出槽访存的基址寄存器。入口预留的槽 (use-fp? 为 'entry): x29 带 'spill 注记, 立即数是槽在
;; 溢出区里的偏移, frame-lower.rkt 换成 x29 的偏移
;; 'entry-vl: 把槽的地址算进 addr-tmp。anchor 'spill-fixed (off 为槽在定长溢出区里的偏移) 或
;; 'spill-vl (可伸缩溢出区的底); 立即数与随向量长度变的部分 (addvl) 由 frame-lower.rkt 补
(define (entry-address-instruction addr-tmp anchor off loc)
  (ast-ins 'add #f
           (list (ast-reg 'x addr-tmp #f #f #f #f no-srcloc)
                 (ast-reg 'x 29 #f #f #f #f (frame-note #f #f #f #f #f anchor #f))
                 (ast-imm off no-srcloc))
           loc))

;; 帧顶布局的可伸缩槽: 从可伸缩溢出区的底往上排, 谓词 (以 PL 计) 在前, z 在其上
;;   p 槽 k: [Xa, #k, mul vl]        z 槽 j: [Xa, #(⌈np/8⌉ + j), mul vl]
(define (entry-sve-access-instruction op slot temp np base loc)
  (define imm
    (case (sve-slot-kind slot)
      [(z) (+ (quotient (+ np 7) 8) (sve-slot-index slot))]
      [(p) (sve-slot-index slot)]
      [else (error 'entry-sve-access-instruction "可伸缩槽的种类 ~a 不是 z 或 p" (sve-slot-kind slot))]))
  (unless (<= imm 255)
    (error 'sve-spill "可伸缩溢出槽过多: ~a 槽偏移 ~a 超出 [-256, 255]" (sve-slot-kind slot) imm))
  (ast-ins op #f
           (list (ast-reg (sve-slot-kind slot) temp #f #f #f #f no-srcloc)
                 (ast-mem (ast-reg 'x base #f #f #f #f no-srcloc)
                          (ast-imm imm no-srcloc) 'offset
                          (ast-shift '|mul vl| #f no-srcloc) #f no-srcloc))
           loc))

(define (spill-base-operand use-fp?)
  (cond [(eq? use-fp? 'entry) (ast-reg 'x 29 #f #f #f #f (frame-note #f #f #f #f #f 'spill #f))]
        [use-fp? (ast-reg 'x 29 #f #f #f #f no-srcloc)]
        [else (ast-reg 'x 'sp #f #f #f #f no-srcloc)]))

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
    [(eq? use-fp? 'entry-vl)
     ;; GPR 值: 地址先算进 temp 本身; FPR 值: 调用方给的 addr-tmp
     (define a (if (eq? (reg-id-class orig-reg) 'gpr) temp-reg-num addr-tmp))
     (unless a (error 'make-load-instruction "帧顶布局装载 FPR 溢出槽要一个地址寄存器"))
     (list (entry-address-instruction a 'spill-fixed offset loc)
           (ast-ins 'ldr #f
                    (list val (ast-mem (ast-reg 'x a #f #f #f #f no-srcloc)
                                       (ast-imm 0 no-srcloc) 'offset #f #f no-srcloc))
                    loc))]
    [(spill-off-in-range? offset)
     (list (ast-ins 'ldr #f
             (list val (ast-mem (spill-base-operand use-fp?)
                                (ast-imm offset no-srcloc) 'offset #f #f no-srcloc))
             loc))]
    [(eq? use-fp? 'entry) (error 'rewrite-function "溢出区太大: 槽偏移 ~a 超出一条访存的范围 (入口预留的溢出区不支持)" offset)]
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
    [(eq? use-fp? 'entry-vl)
     (unless addr-tmp-arg (error 'make-store-instruction "帧顶布局存回溢出槽要一个地址寄存器"))
     (list (entry-address-instruction addr-tmp-arg 'spill-fixed offset loc)
           (ast-ins 'str #f
                    (list val (ast-mem (ast-reg 'x addr-tmp-arg #f #f #f #f no-srcloc)
                                       (ast-imm 0 no-srcloc) 'offset #f #f no-srcloc))
                    loc))]
    [(spill-off-in-range? offset)
     (list (ast-ins 'str #f
             (list val (ast-mem (spill-base-operand use-fp?)
                                (ast-imm offset no-srcloc) 'offset #f #f no-srcloc))
             loc))]
    [(eq? use-fp? 'entry) (error 'rewrite-function "溢出区太大: 槽偏移 ~a 超出一条访存的范围 (入口预留的溢出区不支持)" offset)]
    [(or (eq? (reg-id-class orig-reg) 'gpr) addr-tmp-arg)
     ;; 值在 temp 中; 地址物化进调用方给的空闲 GPR (缺省为另一个 IP 寄存器)
     (define addr-tmp (or addr-tmp-arg (if (= temp-reg-num 16) 17 16)))
     (append (make-addr-materialize addr-tmp base-reg offset loc)
             (list (ast-ins 'str #f
                     (list val (ast-mem (ast-reg 'x addr-tmp #f #f #f #f no-srcloc)
                                        (ast-imm 0 no-srcloc) 'offset #f #f no-srcloc))
                     loc)))]
    [else (error 'make-store-instruction "spill offset ~a out of range for non-GPR" offset)]))

;; NEON spill: GPR -> NEON (fmov d, x); GPR 值的 reg-id 宽度恒为 64 (见 spill-reg-kind)
(define (make-neon-store-instruction temp-reg-num neon-reg-num orig-reg [loc no-srcloc])
  (ast-ins 'fmov #f
           (list (ast-reg 'd neon-reg-num #f #f #f #f no-srcloc)
                 (ast-reg 'x temp-reg-num #f #f #f #f no-srcloc))
           loc))

;; NEON restore: NEON -> GPR (fmov x, d)
(define (make-neon-load-instruction temp-reg-num neon-reg-num orig-reg [loc no-srcloc])
  (ast-ins 'fmov #f
           (list (ast-reg 'x temp-reg-num #f #f #f #f no-srcloc)
                 (ast-reg 'd neon-reg-num #f #f #f #f no-srcloc))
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
     (define class (register-kind-file kind))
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

