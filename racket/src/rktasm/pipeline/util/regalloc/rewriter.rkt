#lang racket

;; ============================================================
;; pipeline/regalloc/rewriter.rkt - 溢出改写与着色替换
;; ============================================================
;;
;; 分配循环 (pipeline.rkt) 按 Chaitin–Briggs:
;;   本轮有溢出 → spill-registers: 被溢出的虚拟寄存器在每个出现点换成一个新的短命
;;     虚拟寄存器 (溢出临时), 用前装载、定义后存回; 本轮着色全部丢弃, 重新分配。
;;     溢出临时的寄存器由下一轮分配给出 (与同一点活跃的值干涉), 没有固定的临时寄存器
;;   本轮无溢出 → assign-registers: 虚拟寄存器换成着色的物理寄存器
;;
;; 溢出的去处 (spill-home):
;;   'frame  入口块 save! 之后紧接着 (中间不碰 sp/x29) `mov x29, sp`: 帧指针即 save!
;;           分出的帧的底。溢出区放在这个帧的顶部 (callee-saved 区与 .frame 本地区之上,
;;           save-load.rkt), 栈槽 [x29, #溢出区基址+槽偏移]; 用户在 FP 之下的本地区
;;           (FP 相对或 SP 相对) 都不受影响。溢出区基址要到末轮才知道 (callee-saved 区
;;           的大小取决于着色), 栈槽访问先记偏移, 末轮 assign-registers 补上基址
;;   'fpr    其余情况 (没有帧指针, 或帧指针不在 save! 的帧底): GPR 溢出到一个新的 FPR
;;           虚拟寄存器 (FPR 家, fmov 来回), 由 FPR 分配给出寄存器 (与本函数的 FPR 值、
;;           跨调用的约束一起); FPR 与谓词寄存器无处溢出, 报错
;; 溢出临时与 FPR 家以 __asmp_ 开头 (调试变量表略去这一前缀的名字)。

(require "../../../semantic/util/control-flow.rkt"
         "../../../semantic/util/use-def.rkt"
         "../../../parser/util/ast.rkt"
         "types.rkt"
         "allocator.rkt"
         "abi.rkt"
         (only-in "interference.rkt" fn-establishes-frame-pointer?)
         "exclusive-window.rkt"
         racket/pvector
         racket/intmap)

(provide
  spill-home
  unspillable-registers
  window-memory-accesses
  spill-registers
  assign-registers
  spill-temp?
  spill-area-size
  spill-slots-of)

;; ============================================================
;; 溢出的去处、临时寄存器、栈槽
;; ============================================================

(define (spill-home fn)
  (if (frame-pointer-setup-index fn) 'frame 'fpr))

;; 入口块里 `mov x29, sp` 的下标: 它之前有 save!, 两者之间不碰 sp/x29 (帧指针 =
;; save! 分出的帧的底), 且 x29 不参与分配; 否则 #f
(define (frame-pointer-setup-index fn)
  (define entry (fn-entry-block fn))
  (and entry
       (fn-establishes-frame-pointer? fn)
       (let ([instructions (basic-block-instructions entry)])
         (let loop ([i 0] [saved? #f])
           (and (< i (pvector-length instructions))
                (let ([ins (pvector-ref instructions i)])
                  (cond
                    [(frame-pointer-setup-ins? ins) (and saved? i)]
                    [(ast-directive? ins)
                     (case (ast-directive-kind ins)
                       [(save!) (loop (add1 i) #t)]
                       [(load! alloca) #f]
                       [else (loop (add1 i) saved?)])]
                    [(and (ast-ins? ins) (mentions-frame-registers? ins)) #f]
                    [else (loop (add1 i) saved?)])))))))

(define (mentions-frame-registers? ins)
  (define (reg? op)
    (match op
      [(ast-reg kind id _ _ _ _ _) (or (memq id '(sp fp)) (and (eq? kind 'x) (eqv? id 29)))]
      [(ast-mem base offset _ _ _ _) (or (reg? base) (and offset (reg? offset)))]
      [_ #f]))
  (ormap reg? (ast-ins-operands ins)))

;; 栈槽只在帧存在时可用: 帧指针建立之前 (入口块 `mov x29, sp` 之前) 与出口块最后
;; 一个 load! (释放帧) 之后引用的虚拟寄存器不能溢出。
;; 返回 reg-om[reg-id -> 原因]
(define (frame-unspillable fn)
  (define setup (frame-pointer-setup-index fn))
  (define entry (fn-entry-block fn))
  (define (refs ins)
    (if (ast-ins? ins)
        (let ([ud (extract-use-def ins)])
          (filter reg-id-virtual?
                  (map reg-ref->reg-id (append (use-def-flat-uses ud) (use-def-flat-defs ud)))))
        '()))
  (define (mark m instructions from to why)
    (for*/fold ([m m]) ([i (in-range from to)] [r (in-list (refs (pvector-ref instructions i)))])
      (reg-om-set m r why)))
  (define before
    (if (and setup entry)
        (mark reg-om-empty (basic-block-instructions entry) 0 setup
              "它在帧指针建立之前被引用, 那里还没有溢出槽")
        reg-om-empty))
  (for/fold ([m before]) ([block (in-list (fn-exit-blocks fn))])
    (define instructions (basic-block-instructions block))
    (define last-load
      (for/last ([ins (in-pvector instructions)] [i (in-naturals)] #:when (load-directive? ins)) i))
    (if last-load
        (mark m instructions (add1 last-load) (pvector-length instructions)
              "它在栈帧释放 (load!) 之后被引用, 那里已没有溢出槽")
        m)))

;; 不能溢出的虚拟寄存器 (溢出代价无穷; 仍被溢出时 spill-registers 报错):
;; reg-om[reg-id -> 原因]。栈槽的装载/存回不得进 LDXR..STXR 独占窗口
;; (exclusive-window.rkt), 也不得在帧之外 (frame-unspillable); FPR 家的 fmov 与
;; 重物化不访存, 不受此限
(define (unspillable-registers fn home)
  (if (eq? home 'frame)
      (for/fold ([m (frame-unspillable fn)]) ([kv (in-reg-om (window-unspillable fn))])
        (reg-om-set m (car kv) (cdr kv)))
      reg-om-empty))

(define spill-temp-rx #rx"^__asmp_spill[0-9]+$")

;; 溢出临时: 活跃区间只有一条指令的前后, 溢出代价无穷 (pipeline.rkt); 再被溢出即报错
(define (spill-temp? r)
  (and (reg-id-virtual? r)
       (symbol? (reg-id-id r))
       (regexp-match? spill-temp-rx (symbol->string (reg-id-id r)))))

;; 溢出区字节数 (16 对齐) 与各轮分出的栈槽, 记在函数 info
(define (spill-area-size fn) (fn-get-info fn 'spill-area-size 0))
(define (spill-slots-of fn) (fn-get-info fn 'spill-slots (pvector-empty)))

;; base: 槽位起始偏移 (前几轮已分出的溢出区字节数)
(define (compute-spill-slots spilled-regs base)
  (for/fold ([slots (pvector-empty)] [offset base] #:result slots)
            ([reg (in-list spilled-regs)])
    (define size (if (eq? (reg-id-class reg) 'gpr) 8 16))
    (define aligned (* (quotient (+ offset (sub1 size)) size) size))
    (values (pvector-cons-right slots (spill-slot aligned size reg))
            (+ aligned size))))

(define (slots-end slots)
  (if (pvector-empty? slots)
      0
      (let ([last-slot (pvector-ref slots (sub1 (pvector-length slots)))])
        (+ (spill-slot-offset last-slot) (spill-slot-size last-slot)))))

(define (align16 n) (* (quotient (+ n 15) 16) 16))

;; ============================================================
;; 重物化 (rematerialization)
;; ============================================================
;;
;; 被溢出的 GPR 若其值由一条 movz/movn 起头、若干 movk 补段的立即数链定义, 则不进
;; 栈槽, 删去这条链, 在每个使用点把链重建进溢出临时。条件 (总是正确):
;;   - 合并类只有它自己 (别的成员的定义不在链里);
;;   - 所有定义都是 movz/movn/movk 且除目的寄存器外无寄存器操作数, 恰好一条
;;     movz/movn, 都在同一基本块 (链在任何路径上都完整);
;;   - 所有定义的位置 < 所有使用的位置 (链先建成后使用)。

(define (immediate-mov-ins? ins)
  (match ins
    [(ast-ins mnem _ operands _)
     (and (memq mnem '(movz movn movk))
          (= 1 (for/sum ([op (in-list operands)]) (if (ast-reg? op) 1 0))))]
    [_ #f]))

;; (values remat-map remat-defs)
;;   remat-map : reg-om[reg-id -> (listof ast-ins)]  重建配方 (按序)
;;   remat-defs: hasheq[ast-ins -> #t]  构成配方的定义 (改写时删除)
(define (analyze-remat fn candidate?)
  (define def-info (make-hash))      ; reg-id -> (listof (list pos block ins))
  (define use-min (make-hash))       ; reg-id -> 最早使用位置
  (define all-immediate (make-hash)) ; reg-id -> 所有定义都是立即数 mov
  (define pos 0)
  (fn-for-each-block fn
    (lambda (block)
      (for ([ins (in-pvector (basic-block-instructions block))])
        (when (ast-ins? ins)
          (define ud (extract-use-def ins))
          (define imm? (immediate-mov-ins? ins))
          (define def-ids
            (for/list ([dref (in-list (use-def-flat-defs ud))])
              (reg-ref->reg-id dref)))
          (for ([rid (in-list def-ids)] #:when (candidate? rid))
            (hash-update! def-info rid (lambda (l) (cons (list pos block ins) l)) '())
            (hash-update! all-immediate rid (lambda (b) (and b imm?)) #t))
          (for ([uref (in-list (use-def-flat-uses ud))])
            (define rid (reg-ref->reg-id uref))
            ;; movk 读自身目的寄存器, 属链内自用, 不计为使用
            (when (and (candidate? rid) (not (and imm? (member rid def-ids))))
              (hash-update! use-min rid (lambda (mn) (min mn pos)) pos))))
        (set! pos (add1 pos)))))
  (define remat-defs (make-hasheq))
  (define remat-map
    (for/fold ([m reg-om-empty])
              ([(rid defs) (in-hash def-info)])
      (define sorted (sort defs < #:key first))
      (define heads
        (for/sum ([d (in-list sorted)])
          (if (memq (ast-ins-mnemonic (third d)) '(movz movn)) 1 0)))
      (define min-use (hash-ref use-min rid #f))
      (cond
        [(and (hash-ref all-immediate rid #f)
              (= heads 1)
              (memq (ast-ins-mnemonic (third (car sorted))) '(movz movn))
              (for/and ([d (in-list sorted)]) (eq? (second d) (second (car sorted))))
              min-use
              (< (first (last sorted)) min-use))
         (for ([d (in-list sorted)]) (hash-set! remat-defs (third d) #t))
         (reg-om-set m rid (map third sorted))]
        [else m])))
  (values remat-map remat-defs))

;; ============================================================
;; 溢出轮
;; ============================================================

;; 被溢出的虚拟寄存器 (含合并进它的别名) 在每条指令换成新的溢出临时:
;;   用 → 指令前装载 (栈槽 / FPR 家 / 重物化配方), 定义 → 指令后存回。
;; unspillable: reg-om[reg-id -> 原因字符串], 这些寄存器不应被溢出 (溢出代价无穷),
;; 仍被溢出时报错。
(define (spill-registers fn alloc-result home #:unspillable [unspillable reg-om-empty])
  (define fname (asm-function-name fn))
  (define coalesced (alloc-result-coalesced alloc-result))
  (define spilled-list (pvector->list (alloc-result-spilled alloc-result)))
  (for ([r (in-list spilled-list)])
    (define why (or (reg-om-ref unspillable r #f)
                    (and (spill-temp? r) (spill-temp-reason fn r))))
    (when why
      (error 'regalloc "函数 ~a: ~a 无法分配寄存器 (溢出代价无穷), ~a"
             fname (format-reg-id r) why)))
  (define spilled-set
    (for/fold ([m reg-om-empty]) ([r (in-list spilled-list)]) (reg-om-set m r #t)))
  (define (spilled-rep rid)
    (and (reg-id-virtual? rid)
         (let ([u (reg-om-ref coalesced rid rid)])
           (and (reg-om-ref spilled-set u #f) u))))
  ;; 有别名合并进来的代表 (这些不重物化)
  (define merged
    (for/fold ([m reg-om-empty]) ([kv (in-reg-om coalesced)]) (reg-om-set m (cdr kv) #t)))
  (define-values (remat-map remat-defs)
    (analyze-remat fn (lambda (rid)
                        (and (eq? (reg-id-class rid) 'gpr)
                             (reg-om-ref spilled-set rid #f)
                             (not (reg-om-ref merged rid #f))))))
  (define stored
    (for/list ([r (in-list spilled-list)] #:unless (reg-om-ref remat-map r #f)) r))
  (check-spill-classes fn home stored)

  (define counter (fn-get-info fn 'spill-temp-count 0))
  (define (fresh-name prefix)
    (begin0 (string->symbol (format "__asmp_~a~a" prefix counter))
            (set! counter (add1 counter))))
  (define (fresh-temp class)
    (reg-id class (canonical-width class) (fresh-name "spill") #t))

  ;; 栈槽 ('frame) 或 FPR 家 ('fpr)
  (define old-slots (spill-slots-of fn))
  (define new-slots
    (if (eq? home 'frame)
        (compute-spill-slots stored (spill-area-size fn))
        (pvector-empty)))
  (define slot-of
    (for/fold ([m reg-om-empty]) ([s (in-pvector new-slots)])
      (reg-om-set m (spill-slot-reg s) s)))
  (define home-of
    (if (eq? home 'fpr)
        (for/fold ([m reg-om-empty]) ([r (in-list stored)])
          (reg-om-set m r (make-virtual-fpr (fresh-name "home"))))
        reg-om-empty))
  (define home-names
    (for/fold ([h (fn-get-info fn 'spill-home-of (hash))]) ([kv (in-reg-om home-of)])
      (hash-set h (reg-id-id (cdr kv)) (car kv))))

  ;; 本轮生成的栈槽访问 (按对象记, 末轮补基址; 用户自己的 [x29, #k] 访问不动)
  (define accesses (fn-get-info fn 'spill-accesses (hasheq)))
  (define (slot-access! mnem temp slot loc)
    (define ins (slot-access mnem temp slot loc))
    (set! accesses (hash-set accesses ins #t))
    (list ins))
  (define (reload u temp loc)
    (cond
      [(reg-om-ref remat-map u #f)
       => (lambda (recipe) (rewrite-remat-recipe recipe u temp loc))]
      [(reg-om-ref slot-of u #f)
       => (lambda (slot) (slot-access! 'ldr temp slot loc))]
      [else (list (home-move temp (reg-om-ref home-of u) #t loc))]))
  (define (store u temp loc)
    (cond
      [(reg-om-ref remat-map u #f) '()]
      [(reg-om-ref slot-of u #f)
       => (lambda (slot) (slot-access! 'str temp slot loc))]
      [else (list (home-move temp (reg-om-ref home-of u) #f loc))]))

  (define (rewrite-ins ins)
    (define ud (extract-use-def ins))
    (define (reps refs)
      (remove-duplicates (filter-map (lambda (ref) (spilled-rep (reg-ref->reg-id ref))) refs)))
    (define use-reps (reps (use-def-flat-uses ud)))
    (define def-reps (reps (use-def-flat-defs ud)))
    (cond
      [(and (null? use-reps) (null? def-reps)) (list ins)]
      [else
       (when (and (pair? def-reps) (control-transfer? ins))
         (error 'regalloc "函数 ~a: 指令 ~a 定义的 ~a 被溢出, 存回放不到转移之后"
                fname (ast->string ins) (format-reg-id (car def-reps))))
       (define loc (ast-srcloc ins))
       (define temp-of
         (for/fold ([m reg-om-empty]) ([u (in-list (remove-duplicates (append use-reps def-reps)))])
           (reg-om-set m u (fresh-temp (reg-id-class u)))))
       (append
        (append-map (lambda (u) (reload u (reg-om-ref temp-of u) loc)) use-reps)
        (list (rename-spilled ins spilled-rep temp-of))
        (append-map (lambda (u) (store u (reg-om-ref temp-of u) loc)) def-reps))]))

  (define new-blocks
    (for/fold ([blocks (asm-function-blocks fn)])
              ([kv (in-intmap-pairs (asm-function-blocks fn))])
      (define block (cdr kv))
      (define new-instructions
        (for/fold ([out (pvector-empty)])
                  ([ins (in-pvector (basic-block-instructions block))])
          (cond
            [(hash-ref remat-defs ins #f) out]
            [(ast-ins? ins)
             (for/fold ([out out]) ([i (in-list (rewrite-ins ins))]) (pvector-cons-right out i))]
            ;; 合并提示里出现被溢出者: 丢掉 (它已不在代码里)
            [(and (ast-directive? ins) (eq? (ast-directive-kind ins) 'weak-mov)
                  (for/or ([r (in-list (ast-directive-args ins))])
                    (and (ast-reg? r) (spilled-rep (ast-reg->reg-id r)))))
             out]
            [else (pvector-cons-right out ins)])))
      (intmap-set blocks (car kv)
                  (struct-copy basic-block block [instructions new-instructions]))))

  (define all-slots (pvector-append old-slots new-slots))
  (let* ([fn (struct-copy asm-function fn [blocks new-blocks])]
         [fn (fn-set-info fn 'spill-temp-count counter)]
         [fn (fn-set-info fn 'spill-home-of home-names)]
         [fn (fn-set-info fn 'spill-accesses accesses)]
         [fn (fn-set-info fn 'spill-slots all-slots)])
    (fn-set-info fn 'spill-area-size (align16 (slots-end all-slots)))))

;; 溢出临时再被溢出: 它所在的指令处同时活跃的值超过了可用寄存器
(define (spill-temp-reason fn r)
  (define text
    (for*/first ([kv (in-intmap-pairs (asm-function-blocks fn))]
                 [ins (in-pvector (basic-block-instructions (cdr kv)))]
                 #:when (and (ast-ins? ins) (mentions-reg? ins r)))
      (ast->string ins)))
  (format "它是指令 ~a 的溢出临时, 该处同时活跃的值超过可用寄存器" (or text "?")))

(define (mentions-reg? ins r)
  (define ud (extract-use-def ins))
  (for/or ([ref (in-list (append (use-def-flat-uses ud) (use-def-flat-defs ud)))])
    (equal? (reg-ref->reg-id ref) r)))

;; 去处对类别的限制: 没有帧指针时只有 GPR 能溢出 (到 FPR 家); 谓词寄存器与 SVE
;; 向量寄存器没有溢出代码
(define (check-spill-classes fn home regs)
  (define fname (asm-function-name fn))
  (define home-of (fn-get-info fn 'spill-home-of (hash)))
  (define z-regs (sve-vector-regs fn))
  (for ([r (in-list regs)])
    (case (reg-id-class r)
      [(gpr) (void)]
      [(fpr)
       (cond
         [(eq? home 'fpr)
          (define orig (hash-ref home-of (reg-id-id r) #f))
          (if orig
              (error 'regalloc "函数 ~a: 没有帧指针, ~a 溢出到 FPR 后 FPR 也无寄存器可用 (跨调用存活或 FPR 压力过大); 需要 .save 后紧接 mov x29, sp 建立栈帧"
                     fname (format-reg-id orig))
              (error 'regalloc "函数 ~a: 没有帧指针, FPR ~a 无处溢出; 需要 .save 后紧接 mov x29, sp 建立栈帧"
                     fname (format-reg-id r)))]
         [(reg-om-ref z-regs r #f)
          (error 'regalloc "函数 ~a: SVE 向量寄存器 ~a 不能溢出" fname (format-reg-id r))]
         [else (void)])]
      [else
       (error 'regalloc "函数 ~a: 谓词寄存器 ~a 不能溢出" fname (format-reg-id r))])))

;; 以 z 视图出现过的 FPR 虚拟寄存器
(define (sve-vector-regs fn)
  (for*/fold ([m reg-om-empty])
             ([kv (in-intmap-pairs (asm-function-blocks fn))]
              [ins (in-pvector (basic-block-instructions (cdr kv)))]
              #:when (ast-ins? ins)
              [ref (let ([ud (extract-use-def ins)])
                     (append (use-def-flat-uses ud) (use-def-flat-defs ud)))]
              #:when (and (eq? (reg-ref-kind ref) 'z) (symbol? (reg-ref-id ref))))
    (reg-om-set m (reg-ref->reg-id ref) #t)))

;; 转移指令 (之后的存回执行不到)
(define (control-transfer? ins)
  (or (branch-mnemonic? (ast-ins-mnemonic ins))
      (memq (ast-ins-mnemonic ins) '(eret eretaa eretab))))

;; 把指令里被溢出的虚拟寄存器换成溢出临时 (保留视图: w/x、d/q/v、排列与下标)
(define (rename-spilled ins spilled-rep temp-of)
  (define (rename op)
    (match op
      [(ast-reg kind (? symbol? id) gs idx el pm loc)
       #:when (not (memq id '(sp zr)))
       (define u (spilled-rep (ast-reg->reg-id op)))
       (define temp (and u (reg-om-ref temp-of u #f)))
       (if temp
           (ast-reg kind (reg-id-id temp) gs idx el pm loc)
           op)]
      [(ast-mem base offset mode shift extend loc)
       (ast-mem (rename base) (and offset (rename offset)) mode shift extend loc)]
      [(ast-reglist regs loc) (ast-reglist (map rename regs) loc)]
      [_ op]))
  (struct-copy ast-ins ins [operands (map rename (ast-ins-operands ins))]))

(define (ast-reg->reg-id op)
  (define class (reg-kind->class (ast-reg-kind op)))
  (reg-id class (canonical-width class) (ast-reg-id op) (symbol? (ast-reg-id op))))

(define (reg-kind->class kind)
  (case kind
    [(x w) 'gpr]
    [(z v d s h b q) 'fpr]
    [(p pn) 'predicate]
    [else 'gpr]))

;; 把配方按序重建进溢出临时 (配方里目的虚拟寄存器换成临时)
(define (rewrite-remat-recipe recipe orig temp loc)
  (define vid (reg-id-id orig))
  (for/list ([rins (in-list recipe)])
    (match rins
      [(ast-ins mnem suffix operands _)
       (ast-ins mnem suffix
                (map (lambda (op)
                       (match op
                         [(ast-reg kind (== vid) gs idx el pm l)
                          (ast-reg kind (reg-id-id temp) gs idx el pm l)]
                         [_ op]))
                     operands)
                loc)])))

;; FPR 家: GPR → 家 fmov d, x; 家 → GPR fmov x, d
(define (home-move temp home-reg to-gpr? loc)
  (define g (ast-reg 'x (reg-id-id temp) #f #f #f #f no-srcloc))
  (define d (ast-reg 'd (reg-id-id home-reg) #f #f #f #f no-srcloc))
  (ast-ins 'fmov #f (if to-gpr? (list g d) (list d g)) loc))

;; 栈槽访问 ldr/str temp, [x29, #槽偏移]; GPR 用 x 视图, FPR 用 q 视图 (整个 128 位)。
;; 偏移相对溢出区, 末轮加上溢出区基址 (assign-registers)
(define (slot-access mnem temp slot loc)
  (define kind (if (eq? (reg-id-class temp) 'gpr) 'x 'q))
  (ast-ins mnem #f
           (list (ast-reg kind (reg-id-id temp) #f #f #f #f no-srcloc)
                 (ast-mem (ast-reg 'x 29 #f #f #f #f no-srcloc)
                          (ast-imm (spill-slot-offset slot) no-srcloc) 'offset #f #f no-srcloc))
           loc))

;; ============================================================
;; 末轮: 着色替换
;; ============================================================

(define (frame-pointer-setup-ins? ins)
  (and (ast-ins? ins)
       (eq? (ast-ins-mnemonic ins) 'mov)
       (match (ast-ins-operands ins)
         [(list (ast-reg kind id _ _ _ _ _) (ast-reg _ 'sp _ _ _ _ _))
          (or (and (eq? kind 'x) (eqv? id 29)) (eq? id 'fp))]
         [_ #f])))

(define (load-directive? ins)
  (and (ast-directive? ins)
       (eq? (ast-directive-kind ins) 'load!)))

;; 虚拟寄存器换成着色的物理寄存器; 栈槽访问的偏移加上溢出区基址 spill-base
;; (save-load.rkt: callee-saved 区 + .frame 本地区之上)
(define (assign-registers fn alloc-result #:abi [abi arm64-abi] #:spill-base [spill-base 0])
  (define assignment (alloc-result-assignment alloc-result))
  (define coalesced (alloc-result-coalesced alloc-result))
  (define accesses (fn-get-info fn 'spill-accesses (hasheq)))
  (define new-blocks
    (for/fold ([blocks (asm-function-blocks fn)])
              ([kv (in-intmap-pairs (asm-function-blocks fn))])
      (define block (cdr kv))
      (define out
        (for/fold ([out (pvector-empty)])
                  ([ins (in-pvector (basic-block-instructions block))])
          (pvector-cons-right
           out
           (cond
             [(not (ast-ins? ins)) ins]
             [(hash-ref accesses ins #f)
              (rebase-spill-access (asm-function-name fn)
                                   (substitute-registers ins assignment coalesced abi)
                                   spill-base)]
             [else (substitute-registers ins assignment coalesced abi)]))))
      (intmap-set blocks (car kv) (struct-copy basic-block block [instructions out]))))
  (struct-copy asm-function fn [blocks new-blocks]))

;; [x29, #off] → [x29, #(base+off)]; 须在 ldr/str 无符号缩放立即数的范围内
;; (x: 8 的倍数, ≤ 32760; q: 16 的倍数, ≤ 65520)
(define (rebase-spill-access fname ins base)
  (match ins
    [(ast-ins mnem suffix (list val (ast-mem b (ast-imm off iloc) mode sh ex mloc)) loc)
     (define size (if (eq? (ast-reg-kind val) 'q) 16 8))
     (define final (+ base off))
     (unless (and (zero? (modulo final size)) (<= 0 final (* 4095 size)))
       (error 'regalloc "函数 ~a: 溢出槽偏移 ~a 超出 ~a 的立即数范围 (帧太大)"
              fname final mnem))
     (ast-ins mnem suffix (list val (ast-mem b (ast-imm final iloc) mode sh ex mloc)) loc)]))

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
     #:when (and (symbol? id) (not (memq id '(sp zr))))
     (define class (reg-kind->class kind))
     (define rid (reg-id class (canonical-width class) id #t))
     (define resolved (reg-om-ref coalesced rid rid))
     (define color (or (reg-om-ref assignment rid #f)
                       (reg-om-ref assignment resolved #f)))
     (define phys
       (cond
         [color (abi-color->reg abi class color)]
         [(reg-id-physical? resolved) (reg-id-id resolved)]
         [else #f]))
     (if phys
         (ast-reg kind phys group-size index element pred-mode loc)
         op)]
    [(ast-mem base offset index-mode shift extend loc)
     (ast-mem (substitute-operand base assignment coalesced abi)
              (and offset (substitute-operand offset assignment coalesced abi))
              index-mode shift extend loc)]
    [(ast-reglist regs loc)
     (ast-reglist (map (lambda (r) (substitute-operand r assignment coalesced abi)) regs) loc)]
    [_ op]))
