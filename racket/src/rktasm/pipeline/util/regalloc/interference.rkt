#lang racket

;; ============================================================
;; pipeline/util/regalloc/interference.rkt - 干涉图（按寄存器类分离）
;; ============================================================
;;
;; 分离为 3 张独立干涉图:
;;   - GPR (x/w)
;;   - FPR (v/z/d/s/h/b/q)
;;   - Predicate (p)

(require "../../../semantic/util/control-flow.rkt"
         "../../../semantic/util/use-def.rkt"
         (only-in "../../../semantic/util/branch-info.rkt" call-instruction?)
         (only-in "../../../grammar/util/use-def.rkt" register-constraints/cached)
         "../../../parser/util/ast.rkt"
         "liveness.rkt"
         "types.rkt"
         "abi.rkt"
         "abi-infer.rkt"
         "call-clobbers.rkt"
         "value-width.rkt"
         "value-copy.rkt"
         (only-in "../../../semantic/util/frame-pointer.rkt" fn-frame-pointer-reserved?)
         racket/pvector
         racket/intmap
         racket/intbits
         racket/graph)

(provide
  ;; 数据结构
  (struct-out class-ig)
  (struct-out multi-class-ig)
  (struct-out move-edge)

  ;; 构建
  build-interference-graphs
  abi-ban-fpr-regs
  abi-ban-gpr-regs
  abi-ban-pred-regs

  ;; 跨调用 clobber 并集 (clobber-aware 分配用)
  compute-clobber-union-map

  ;; 函数是否建立帧指针 (x29 不参与分配; 溢出改写据此用栈槽)

  ;; 查询 (class-ig)
  ig-neighbors
  ig-neighbors/intbits  ; 新增：直接返回 intbits
  ig-degree
  ig-interferes?
  ig-is-precolored?
  ig-get-color
  ig-move-related?
  ig-get-move-edges
  ig-num-colors
  ig-get-groups
  ig-live-across-call?
  ig-get-live-across-call
  ig-class
  ig-reg-index
  ig-index-reg

  ;; 查询 (multi-class-ig)
  mig-get-class-ig
  mig-gpr
  mig-fpr
  mig-pred

  ;; 工具
  ast-reg->reg-id
  format-class-ig
  format-multi-class-ig)

;; ============================================================
;; 数据结构
;; ============================================================

(struct move-edge (src dst) #:transparent)

;; 单类干涉图
(struct class-ig
  (class           ; 'gpr | 'fpr | 'predicate
   graph           ; ugraph (pvector[intbits])
   reg-index       ; reg-om[reg-id -> integer] (类内索引)
   index-reg       ; pvector[reg-id] (类内)
   precolored      ; intbits - 物理寄存器
   colors          ; intmap[class-idx -> integer]
   move-edges      ; pvector[move-edge]
   groups          ; pvector[reg-group]
   live-across-call ; intbits - 跨调用活跃
   num-colors)     ; integer - 可用颜色数
  #:transparent)

;; 多类干涉图容器
(struct multi-class-ig
  (gpr             ; class-ig | #f
   fpr             ; class-ig | #f
   pred            ; class-ig | #f
   effective-abi)  ; abi-config - 实际使用的 ABI (可能是 scratch-only)
  #:transparent)

;; ============================================================
;; 构建干涉图
;; ============================================================

(define (reg-class-ban-reg cfg reg-num)
  (struct-copy reg-class-config cfg
               [banned (intbits-set (reg-class-config-banned cfg) reg-num)]
               [preserved (intbits-clear (reg-class-config-preserved cfg) reg-num)]))

(define (reg-class-unpreserve-reg cfg reg-num)
  (struct-copy reg-class-config cfg
               [preserved (intbits-clear (reg-class-config-preserved cfg) reg-num)]))

(define (abi-ban-gpr-reg abi reg-num)
  (abi-config (reg-class-ban-reg (abi-config-gpr abi) reg-num)
              (abi-config-fpr abi)
              (abi-config-pred abi)))

;; 禁用一组 GPR (溢出临时寄存器 x16/x17: 有的 ABI 不禁用它们, 评审 1 R5-4)
(define (abi-ban-gpr-regs abi reg-nums)
  (for/fold ([a abi]) ([r (in-list reg-nums)]) (abi-ban-gpr-reg a r)))

;; 禁用一组谓词寄存器 (可伸缩溢出的临时寄存器)
(define (abi-ban-pred-regs abi reg-nums)
  (if (null? reg-nums)
      abi
      (abi-config (abi-config-gpr abi)
                  (abi-config-fpr abi)
                  (for/fold ([cfg (abi-config-pred abi)]) ([r (in-list reg-nums)])
                    (reg-class-ban-reg cfg r)))))

;; 禁用一组 FPR (溢出临时寄存器, rewriter.rkt fpr-spill-temps-needed)
(define (abi-ban-fpr-regs abi reg-nums)
  (if (null? reg-nums)
      abi
      (abi-config (abi-config-gpr abi)
                  (for/fold ([cfg (abi-config-fpr abi)]) ([r (in-list reg-nums)])
                    (reg-class-ban-reg cfg r))
                  (abi-config-pred abi))))

(define (abi-unpreserve-gpr-reg abi reg-num)
  (abi-config (reg-class-unpreserve-reg (abi-config-gpr abi) reg-num)
              (abi-config-fpr abi)
              (abi-config-pred abi)))

(define (build-interference-graphs fn liveness #:abi [abi arm64-abi])
  ;; 按 class 分组所有寄存器
  (define reg-index (fn-liveness-reg-index liveness))
  (define index-reg (fn-liveness-index-reg liveness))
  (define num-vars (fn-liveness-num-vars liveness))

  ;; 收集显式干涉约束（全局，稍后按类过滤）。约束里可能只出现
  ;; 物理寄存器；这些寄存器也必须成为图顶点，否则 virtual-vs-physical
  ;; 约束不会排除对应颜色。
  ;; 编码对虚拟寄存器编号的约束 (成对、对齐、字段窄于寄存器堆) 也化成寄存器组与
  ;; 干涉约束 (collect-encoding-constraints)
  (define-values (encoding-groups encoding-pairs) (collect-encoding-constraints fn))
  (define all-interference-constraints
    (append (collect-interference-constraints fn) encoding-pairs))

  ;; 分类寄存器
  (define-values (gpr-regs fpr-regs pred-regs)
    (for/fold ([gprs '()] [fprs '()] [preds '()])
              ([i (in-range num-vars)])
      (define reg (pvector-ref index-reg i))
      (case (reg-id-class reg)
        [(gpr) (values (cons (cons i reg) gprs) fprs preds)]
        [(fpr) (values gprs (cons (cons i reg) fprs) preds)]
        [(predicate) (values gprs fprs (cons (cons i reg) preds))]
        [else (values gprs fprs preds)])))

  (define live-reg-map
    (for/fold ([m reg-om-empty])
              ([i (in-range num-vars)])
      (reg-om-set m (pvector-ref index-reg i) #t)))

  (define constraint-reg-map
    (for*/fold ([m live-reg-map])
               ([constraint (in-list all-interference-constraints)]
                [reg (in-list (list (car constraint) (cdr constraint)))])
      (if (reg-om-ref m reg #f)
          m
          (reg-om-set m reg 'constraint-only))))

  (define-values (gpr-regs* fpr-regs* pred-regs*)
    (for/fold ([gprs gpr-regs]
               [fprs fpr-regs]
               [preds pred-regs]
               [next-idx num-vars]
               #:result (values gprs fprs preds))
              ([kv (in-reg-om constraint-reg-map)])
      (define reg (car kv))
      (define origin (cdr kv))
      (cond
        [(not (eq? origin 'constraint-only))
         (values gprs fprs preds next-idx)]
        [else
         (define pair (cons next-idx reg))
         (case (reg-id-class reg)
           [(gpr) (values (cons pair gprs) fprs preds (add1 next-idx))]
           [(fpr) (values gprs (cons pair fprs) preds (add1 next-idx))]
           [(predicate) (values gprs fprs (cons pair preds) (add1 next-idx))]
           [else (values gprs fprs preds next-idx)])])))

  ;; 收集 move 边（全局，稍后按类过滤）
  (define all-move-edges (collect-move-edges fn reg-index))

  ;; 收集寄存器组（全局）
  (define all-groups (collect-reg-groups fn reg-index encoding-groups))

  ;; 收集跨调用活跃信息
  (define live-across-call (collect-live-across-call fn liveness index-reg))

  ;; 检查是否有 save! 声明，决定可用寄存器范围
  ;; 没有 save! 时只能使用 scratch-reg，不能使用 callee-saved
  (define has-save? (fn-has-save-directive? fn))
  (define effective-abi/base (if has-save? abi (abi-scratch-only abi)))
  ;; x30 is the architectural link register. If a function saves LR, x30 may be
  ;; used as a short-lived caller-saved temporary, but it must not be treated as
  ;; callee-saved: `bl` overwrites LR before the callee runs. If LR is not saved
  ;; at all, ban x30 entirely so a virtual register cannot clobber the return
  ;; address.
  (define effective-abi/no-lr
    (if has-save?
        (abi-unpreserve-gpr-reg effective-abi/base 30)
        (abi-ban-gpr-reg effective-abi/base 30)))
  (define effective-abi/fp
    (if (fn-frame-pointer-reserved? fn)
        (abi-ban-gpr-reg effective-abi/no-lr 29)
        effective-abi/no-lr))
  ;; import 了上下文的函数: 字段占用的寄存器不分给虚拟寄存器 ('context-regs, apply-contexts.rkt)。
  ;; 字段是函数族共用的寄存器, 它的读者可以在别的函数里 (调用方、被调方、另一个源文件),
  ;; 逐个位置加隐式读补不全 (复审 r13、r14 各查出 4 种漏掉的路径), 所以不看活跃, 一律不分
  (define effective-abi
    (for/fold ([a effective-abi/fp]) ([n (in-list (fn-field-regs fn))])
      (abi-ban-gpr-reg a n)))

  (define gpr-num-colors (reg-num-allocatable (abi-config-gpr effective-abi)))
  (define fpr-num-colors (reg-num-allocatable (abi-config-fpr effective-abi)))
  (define pred-num-colors (reg-num-allocatable (abi-config-pred effective-abi)))

  ;; 构建各类干涉图
  (define gpr-ig
    (if (null? gpr-regs*) #f
        (build-class-ig 'gpr (reverse gpr-regs*) fn liveness
                        all-move-edges all-interference-constraints
                        all-groups live-across-call
                        gpr-num-colors effective-abi)))

  (define fpr-ig
    (if (null? fpr-regs*) #f
        (build-class-ig 'fpr (reverse fpr-regs*) fn liveness
                        all-move-edges all-interference-constraints
                        all-groups live-across-call
                        fpr-num-colors effective-abi)))

  (define pred-ig
    (if (null? pred-regs*) #f
        (build-class-ig 'predicate (reverse pred-regs*) fn liveness
                        all-move-edges all-interference-constraints
                        all-groups live-across-call
                        pred-num-colors effective-abi)))

  (multi-class-ig gpr-ig fpr-ig pred-ig effective-abi))

;; 构建单类干涉图
(define (build-class-ig class reg-pairs fn liveness
                         all-move-edges all-interference-constraints
                         all-groups live-across-call
                         num-colors abi)
  ;; 创建类内索引
  (define-values (class-reg-index class-index-reg)
    (for/fold ([r->i reg-om-empty]
               [i->r (pvector-empty)])
              ([pair (in-list reg-pairs)]
               [idx (in-naturals)])
      (values (reg-om-set r->i (cdr pair) idx)
              (pvector-cons-right i->r (cdr pair)))))

  ;; 全局索引到类内索引的映射 (使用 pvector，因为 global-idx 是连续整数)
  ;; 构建一个足够大的 pvector，用 global-idx 直接索引
  (define max-global-idx
    (if (null? reg-pairs) 0 (add1 (apply max (map car reg-pairs)))))
  (define global->class
    (for/fold ([v (make-vector max-global-idx #f)])
              ([pair (in-list reg-pairs)]
               [idx (in-naturals)])
      (vector-set! v (car pair) idx)
      v))

  ;; 创建空图 (n 个顶点)
  (define n (length reg-pairs))
  (define g (make-ugraph n))

  ;; 预着色
  (define-values (precolored colors)
    (for/fold ([pre intbits-empty]
               [col intmap-empty])
              ([pair (in-list reg-pairs)]
               [idx (in-naturals)])
      (define reg (cdr pair))
      (if (reg-id-physical? reg)
          (let ([color (abi-reg->color abi (reg-id-class reg) (reg-id-id reg))])
            (values (intbits-set pre idx)
                    (if color
                        (intmap-set col idx color)
                        col)))
          (values pre col))))

  ;; 过滤本类的 move 边
  (define class-move-edges
    (for/fold ([edges (pvector-empty)])
              ([edge (in-pvector all-move-edges)])
      (if (and (eq? (reg-id-class (move-edge-src edge)) class)
               (eq? (reg-id-class (move-edge-dst edge)) class))
          (pvector-cons-right edges edge)
          edges)))

  ;; 过滤本类的寄存器组
  (define class-groups
    (for/fold ([groups (pvector-empty)])
              ([group (in-pvector all-groups)])
      (if (eq? (reg-group-class group) class)
          (pvector-cons-right groups group)
          groups)))

  ;; 类内跨调用活跃 intbits
  (define class-live-across-call
    (for/fold ([bs intbits-empty])
              ([pair (in-list reg-pairs)]
               [idx (in-naturals)])
      (define global-idx (car pair))
      (if (intbits-ref live-across-call global-idx)
          (intbits-set bs idx)
          bs)))

  ;; 添加干涉边
  (define g-with-edges
    (add-class-interference-edges g fn liveness class-reg-index
                                  global->class class))

  ;; 添加组内干涉边
  (define g-with-group-edges
    (add-group-interference-edges g-with-edges class-groups class-reg-index))

  ;; 添加显式干涉约束边
  (define g-with-constraint-edges
    (add-explicit-interference-edges g-with-group-edges
                                     all-interference-constraints
                                     class-reg-index
                                     class))

  (class-ig class g-with-constraint-edges
            class-reg-index class-index-reg
            precolored colors class-move-edges class-groups
            class-live-across-call num-colors))

;; 添加类内干涉边
(define (add-class-interference-edges g fn liveness class-reg-index
                                       global->class class)
  (define index-reg (fn-liveness-index-reg liveness))
  (define copy-info (fn-copy-info fn))

  (for/fold ([current-g g])
            ([kv (in-intmap-pairs (asm-function-blocks fn))])
    (define block (cdr kv))
    (define bb-id (basic-block-id block))
    (define instructions (basic-block-instructions block))
    (define n-instructions (pvector-length instructions))
    (define live (get-live-out liveness bb-id))

    (define-values (block-g _)
      (for/fold ([g current-g] [live live])
                ([i (in-range (sub1 n-instructions) -1 -1)])
        (define ins (pvector-ref instructions i))
        (define use-def (regalloc-stmt-use-def ins liveness))
        (if use-def
            (let* ([defs (use-def-flat-defs use-def)]
                   [uses (use-def-flat-uses use-def)]
                   ;; 值复制 d <- s: d 的定义不与 s 连边 (value-copy.rkt)
                   [copy-src-idx
                    (and (value-copy? copy-info ins)
                         (= (length defs) 1) (= (length uses) 1)
                         (coalescable-move-edge? (reg-ref->reg-id (car uses))
                                                 (reg-ref->reg-id (car defs)))
                         (reg-om-ref (fn-liveness-reg-index liveness)
                                     (reg-ref->reg-id (car uses)) #f))])

              ;; 添加 def 和 live 变量之间的干涉（仅限本类）。调用写 x30 已由 lr-clobber
              ;; 按禁用颜色建模 (compute-clobber-union-map), 不再连边: 边只抬高度数,
              ;; 改变溢出的选择, 不多约束什么。
              ;; 同一条指令定义的寄存器两两干涉, 之后不用的也算 (评审 2 U-6: 原先两个都
              ;; 不再用时分到同一个, ldp x1, x1, [x1]; LDP/LDXP 的 Rt = Rt2 是 ARM ARM 的
              ;; CONSTRAINED UNPREDICTABLE, 可取 UNDEFINED)
              (define live+defs
                (for/fold ([l live]) ([def-ref (in-list defs)])
                  (define idx (reg-om-ref (fn-liveness-reg-index liveness) (reg-ref->reg-id def-ref) #f))
                  (if idx (intbits-set l idx) l)))
              (define g-with-def-interference
                (for/fold ([g g])
                          ([def-ref (in-list (if (is-call-instruction? ins)
                                                 (filter (lambda (r) (not (lr-reg-ref? r))) defs)
                                                 defs))])
                  (define def-id (reg-ref->reg-id def-ref))
                  (if (not (eq? (reg-id-class def-id) class))  ; 跳过非本类
                      g
                      (let ([def-idx (reg-om-ref class-reg-index def-id #f)])
                        (if (not def-idx)
                            g
                            (for/fold ([g g])
                                      ([live-idx (in-intbits live+defs)])
                              (define live-reg (pvector-ref index-reg live-idx))
                              (if (not (eq? (reg-id-class live-reg) class))
                                  g
                                  (let ([live-class-idx (and (< live-idx (vector-length global->class))
                                                            (vector-ref global->class live-idx))])
                                    (if (or (not live-class-idx)
                                            (= def-idx live-class-idx)
                                            (eqv? live-idx copy-src-idx))
                                        g
                                        (add-undirected-edge g def-idx live-class-idx))))))))))

              ;; 同一条指令的两个写不同号, def 与 live-out 的边管不到: 之后不再用的写
              ;; 不在 live-out 里。ARM ARM 定为不可预测的其余重合 (独占存储的状态寄存器
              ;; 与读、回写的基址与数据、MOPS) 是编码的 'distinct 约束 (collect-encoding-
              ;; constraints, 规则在 grammar/util/reg-relations.rkt, 与校验同一来源)
              (define g-with-same-ins-interference
                (add-same-instruction-edges g-with-def-interference defs class-reg-index class))

              ;; 更新活跃集
              (define live-after-def
                (for/fold ([l live])
                          ([def-ref (in-list defs)])
                  (define def-id (reg-ref->reg-id def-ref))
                  (define idx (reg-om-ref (fn-liveness-reg-index liveness) def-id #f))
                  (if idx (intbits-clear l idx) l)))

              (define live-after-use
                (for/fold ([l live-after-def])
                          ([use-ref (in-list uses)])
                  (define use-id (reg-ref->reg-id use-ref))
                  (define idx (reg-om-ref (fn-liveness-reg-index liveness) use-id #f))
                  (if idx (intbits-set l idx) l)))

              (values g-with-same-ins-interference live-after-use))
            (values g live))))

    block-g))

;; 同一条指令的 defs 两两加边。只连本类、不同节点, 两端都是物理寄存器的不连 (预着色,
;; 本来就不同号)
(define (add-same-instruction-edges g defs class-reg-index class)
  (define (index-of ref)
    (define id (reg-ref->reg-id ref))
    (and (eq? (reg-id-class id) class)
         (let ([idx (reg-om-ref class-reg-index id #f)])
           (and idx (cons idx (reg-id-physical? id))))))
  (define def-ids (filter values (map index-of defs)))
  (define pairs
    (for*/list ([a (in-list def-ids)] [b (in-list def-ids)] #:when (< (car a) (car b))) (cons a b)))
  (for/fold ([g g]) ([p (in-list pairs)])
    (define a (car p))
    (define b (cdr p))
    (if (or (= (car a) (car b)) (and (cdr a) (cdr b)))
        g
        (add-undirected-edge g (car a) (car b)))))

;; ============================================================
;; 辅助函数
;; ============================================================

;; 收集跨调用活跃信息（返回全局 intbits）
(define (collect-live-across-call fn liveness index-reg)
  (define result (box intbits-empty))

  (fn-for-each-block fn
    (lambda (block)
      (define bb-id (basic-block-id block))
      (define instructions (basic-block-instructions block))
      (define n-instructions (pvector-length instructions))
      (define live (get-live-out liveness bb-id))

      (for/fold ([live live])
                ([i (in-range (sub1 n-instructions) -1 -1)])
        (define ins (pvector-ref instructions i))
        (define use-def (regalloc-stmt-use-def ins liveness))
        (if use-def
            (let* ([defs (use-def-flat-defs use-def)]
                   [uses (use-def-flat-uses use-def)]
                   [is-call? (is-call-instruction? ins)])

              (when is-call?
                (for ([live-idx (in-intbits live)])
                  (define live-reg (pvector-ref index-reg live-idx))
                  (when (reg-id-virtual? live-reg)
                    (set-box! result (intbits-set (unbox result) live-idx)))))

              (define live-after-def
                (for/fold ([l live])
                          ([def-ref (in-list defs)])
                  (define def-id (reg-ref->reg-id def-ref))
                  (define idx (reg-om-ref (fn-liveness-reg-index liveness) def-id #f))
                  (if idx (intbits-clear l idx) l)))

              (for/fold ([l live-after-def])
                        ([use-ref (in-list uses)])
                (define use-id (reg-ref->reg-id use-ref))
                (define idx (reg-om-ref (fn-liveness-reg-index liveness) use-id #f))
                (if idx (intbits-set l idx) l)))
            live))))

  (unbox result))

;; 收集寄存器组
;; encoding-groups: ((成员 reg-id ...) . 对齐) 表, 来自编码的约束; 寄存器列表按它取对齐,
;; 不是寄存器列表的 (CASP 的 <Xs>, <X(s+1)>) 另成组
;; 同一个虚拟寄存器在几个组里时 (st1 {v.a, v.b}; st1 {v.b, v.c}) 按相对位置并成一组
;; (merge-overlapping-groups; 评审 2 R-17: 原先各成一组, 后着色的覆盖先着色的颜色, 输出
;; st1 { v1.16b, v3.16b })
(define (collect-reg-groups fn reg-index [encoding-groups '()])
  (define alignment-of (for/hash ([g (in-list encoding-groups)]) (values (car g) (cdr g))))
  (define raw
    (for*/fold ([acc '()] #:result (reverse acc))
               ([kv (in-intmap-pairs (asm-function-blocks fn))]
                [ins (in-pvector (basic-block-instructions (cdr kv)))]
                #:when (ast-ins? ins)
                [grp (in-list (use-def-groups (extract-use-def ins)))]
                #:when (> (length (cadr grp)) 1))
      (define members (for/list ([ref (in-list (cadr grp))]) (reg-ref->reg-id ref)))
      (if (and (for/or ([m (in-list members)]) (reg-id-virtual? m))
               (not (assoc members acc)))
          (cons (cons members (hash-ref alignment-of members 1)) acc)
          acc)))
  (define all-raw
    (append raw (for/list ([g (in-list encoding-groups)] #:unless (assoc (car g) raw)) g)))
  (for/fold ([groups (pvector-empty)])
            ([g (in-list (merge-overlapping-groups (asm-function-name fn) all-raw))])
    (pvector-cons-right groups (make-reg-group (car g) #:alignment (cdr g)))))

;; raw: ((成员 ...) . 对齐) 表 -> 合并后的同形表。共享成员的组按成员在各组里的位置对齐
;; 拼成一组; 同一位置落了两个不同的寄存器、某个寄存器落在两个位置、对齐要求在合并后的
;; 起点上合不起来时报错 (同一个寄存器不能同时满足)
(define (merge-overlapping-groups fn-name raw)
  (define (fail fmt . args)
    (apply error 'regalloc (string-append "函数 ~a: " fmt) fn-name args))
  ;; 合并中的组: (vector 成员->位置 hash, ((位置 . 对齐) ...))
  (define merged
    (for/fold ([ms '()]) ([g (in-list raw)])
      (define members (car g))
      (define-values (hits rest) (partition (lambda (m) (for/or ([r (in-list members)]) (hash-ref (car m) r #f))) ms))
      ;; 新组放在 0 起, 再把每个相交的组按共享成员的位置差平移进来
      (define base (cons (for/hash ([r (in-list members)] [i (in-naturals)]) (values r i))
                         (list (cons 0 (cdr g)))))
      (define combined
        (for/fold ([acc base]) ([m (in-list hits)])
          (define shared (for/first ([(r i) (in-hash (car m))] #:when (hash-ref (car acc) r #f)) r))
          (define d (- (hash-ref (car acc) shared) (hash-ref (car m) shared)))
          (define pos
            (for/fold ([h (car acc)]) ([(r i) (in-hash (car m))])
              (define p (+ i d))
              (define old (hash-ref h r #f))
              (when (and old (not (= old p)))
                (fail "寄存器 ~a 在几个寄存器列表里的相对位置矛盾" (reg-id-id r)))
              (hash-set h r p)))
          (cons pos (append (cdr acc) (for/list ([c (in-list (cdr m))]) (cons (+ (car c) d) (cdr c)))))))
      (cons combined rest)))
  (for/list ([m (in-list (reverse merged))])
    (define lo (apply min (hash-values (car m))))
    (define by-pos (for/hash ([(r i) (in-hash (car m))]) (values (- i lo) r)))
    (unless (= (hash-count by-pos) (hash-count (car m)))
      (fail "寄存器列表 ~a 合并后同一位置有两个寄存器" (map reg-id-id (hash-keys (car m)))))
    (define members (for/list ([i (in-range (hash-count by-pos))]) (hash-ref by-pos i)))
    (define alignment (apply max 1 (map cdr (cdr m))))
    (for ([c (in-list (cdr m))])
      (unless (zero? (remainder (- (car c) lo) (cdr c)))
        (fail "寄存器列表 ~a 的对齐要求合不起来" (map reg-id-id members))))
    (cons members alignment)))

;; 编码对虚拟寄存器编号的约束 (grammar/util/reg-constraints.rkt, 评审 1 R1-11)。
;; 返回 (values 寄存器组表 干涉约束表): 组为 ((成员 reg-id ...) . 对齐); 不可取的编号
;; 化成该虚拟寄存器 (组为首个成员) 与对应物理寄存器的干涉; 须为不同寄存器的两个操作数
;; (STXR 的状态与源、写回的基址与传送, 评审 2 U-6) 化成两者的干涉。
;; LD64B/ST64B/ST64BV/ST64BV0 的 Xt 是 Xt..Xt+7 八个寄存器, 一个虚拟寄存器表示不了
;; (评审 2 V-3: 原先分到 x0, 活在 x1 的值被 ld64b 改写), 报错
(define (collect-encoding-constraints fn)
  (for* ([kv (in-intmap-pairs (asm-function-blocks fn))]
         [ins (in-pvector (basic-block-instructions (cdr kv)))]
         #:when (ast-ins? ins))
    (define pos (register-tuple-operand (ast-ins-mnemonic ins)))
    (define op (and pos (< pos (length (ast-ins-operands ins))) (list-ref (ast-ins-operands ins) pos)))
    (when (and op (ast-reg? op) (symbol? (ast-reg-id op)))
      (error 'regalloc "函数 ~a: ~a 的 Xt 指 Xt..Xt+7 八个寄存器, 须写物理寄存器 (x0-x22 的偶数), 不能是虚拟寄存器"
             (asm-function-name fn) (ast->string ins))))
  (define (excluded rid allowed)
    (if (reg-id-virtual? rid)
        (for/list ([n (in-range (register-file-count (reg-id-class rid)))] #:unless (memv n allowed))
          (cons rid (reg-id (reg-id-class rid) (canonical-width (reg-id-class rid)) n #f)))
        '()))
  (define (alignment starts)
    (cond [(and (pair? starts) (andmap (lambda (n) (zero? (remainder n 4))) starts)) 4]
          [(and (pair? starts) (andmap even? starts)) 2]
          [else 1]))
  (for*/fold ([groups '()] [pairs '()] #:result (values (reverse groups) pairs))
             ([kv (in-intmap-pairs (asm-function-blocks fn))]
              [ins (in-pvector (basic-block-instructions (cdr kv)))]
              #:when (ast-ins? ins)
              [c (in-list (register-constraints/cached ins))])
    (match c
      [(list 'range r allowed)
       (values groups (append (excluded (ast-reg->reg-id r) allowed) pairs))]
      [(list 'group regs starts)
       ;; 组只交对齐; 起点的其他限制 (少见) 由重写后的检查报出 (rewriter.rkt
       ;; check-register-numbers)。给首个成员连不可取起点的边不行: 着色按组内全部
       ;; 成员的邻居取已用颜色, 奇数号全被占, 偶数起的一对也放不下
       (define rids (map ast-reg->reg-id regs))
       (values (cons (cons rids (alignment starts)) groups) pairs)]
      [(list 'distinct a b)
       (values groups (cons (cons (ast-reg->reg-id a) (ast-reg->reg-id b)) pairs))])))

;; 收集 move 边
(define (collect-move-edges fn reg-index)
  (define edges (pvector-empty))
  (fn-for-each-block fn
    (lambda (block)
      (for ([ins (in-pvector (basic-block-instructions block))])
        (cond
          [(ast-ins? ins)
           (define mnem (ast-ins-mnemonic ins))
           (when (memq mnem '(mov fmov))
             (define use-def (extract-use-def ins))
             (define defs (use-def-flat-defs use-def))
             (define uses (use-def-flat-uses use-def))
             (when (and (= (length defs) 1)
                        (= (length uses) 1)
                        (eq? (reg-ref-position (car defs)) 'direct)
                        (eq? (reg-ref-position (car uses)) 'direct))
               (define src-id (reg-ref->reg-id (car uses)))
               (define dst-id (reg-ref->reg-id (car defs)))
               (when (coalescable-move-edge? src-id dst-id)
                 (set! edges (pvector-cons-right edges (move-edge src-id dst-id))))))]
          [(and (ast-directive? ins)
                (eq? (ast-directive-kind ins) 'weak-mov))
           (define args (ast-directive-args ins))
           (define dst-reg (first args))
           (define src-reg (second args))
           (define dst-id (ast-reg->reg-id dst-reg))
           (define src-id (ast-reg->reg-id src-reg))
              (when (coalescable-move-edge? src-id dst-id)
                (set! edges (pvector-cons-right edges (move-edge src-id dst-id))))]))))
  edges)

(define (collect-interference-constraints fn)
  (define constraints '())
  (fn-for-each-block fn
    (lambda (block)
      (for ([ins (in-pvector (basic-block-instructions block))])
        (when (and (ast-directive? ins)
                   (eq? (ast-directive-kind ins) 'reg-interfere))
          (match (ast-directive-args ins)
            [(list (? ast-reg? left) (? ast-reg? right))
             (set! constraints
                   (cons (cons (ast-reg->reg-id left)
                               (ast-reg->reg-id right))
                         constraints))]
            [_ (void)])))))
  (reverse constraints))

;; 为组内寄存器添加干涉边
(define (add-group-interference-edges g groups class-reg-index)
  (for/fold ([current-g g])
            ([group (in-pvector groups)])
    (define members (reg-group-members group))
    (for*/fold ([g current-g])
               ([i (in-range (length members))]
                [j (in-range (add1 i) (length members))])
      (define reg-i (list-ref members i))
      (define reg-j (list-ref members j))
      (define idx-i (reg-om-ref class-reg-index reg-i #f))
      (define idx-j (reg-om-ref class-reg-index reg-j #f))
      (if (and idx-i idx-j)
          (add-undirected-edge g idx-i idx-j)
          g))))

(define (add-explicit-interference-edges g constraints class-reg-index class)
  (for/fold ([current-g g])
            ([constraint (in-list constraints)])
    (define left (car constraint))
    (define right (cdr constraint))
    (if (and (eq? (reg-id-class left) class)
             (eq? (reg-id-class right) class))
        (let ([left-idx (reg-om-ref class-reg-index left #f)]
              [right-idx (reg-om-ref class-reg-index right #f)])
          (if (and left-idx right-idx (not (= left-idx right-idx)))
              (add-undirected-edge current-g left-idx right-idx)
              current-g))
        current-g)))

;; 调用: BL、BLR 与带指针认证的 BLRAA/BLRAAZ/BLRAB/BLRABZ (都写 x30、转到被调方)
(define (is-call-instruction? ins)
  (and (ast-ins? ins) (call-instruction? ins)))

;; ============================================================
;; 跨调用 clobber 并集 (clobber-aware 分配)
;; ============================================================
;;
;; 对每个跨调用存活的虚拟寄存器 (GPR、FPR、谓词)，计算它跨越的所有调用改写的寄存器的
;; 并集 (call-clobbers.rkt: 被调方契约不保住的全部, FPR 按值宽度)。
;; 分配器据此只把这些寄存器排除在外，而非保守地排除全部 caller-saved —— 跨越
;; 保存更多寄存器的被调方的值可留在本函数的 caller-saved 寄存器里。
;;
;; 返回 reg-om[reg-id -> phys-gpr-intbits]。

;; lr(x30)：bl/blr 一定会写 lr (返回地址)，故 lr 恒在 clobber 集里，
;; 否则跨调用值可能被分配到 x30 而被调用指令本身破坏。
(define lr-clobber (intbits-set intbits-empty 30))

(define (lr-reg-ref? r)
  (and (gpr-kind? (reg-ref-kind r)) (eqv? (reg-ref-id r) 30)))

(define (compute-clobber-union-map fn liveness contracts)
  (define index-reg (fn-liveness-index-reg liveness))
  (define reg-index (fn-liveness-reg-index liveness))
  ;; FPR 值的宽度: 宽于被调方 saved-width 的值连 preserved 也不能放 (评审 2 R-3)
  (define widths (fn-fpr-value-widths fn))
  (define result (box reg-om-empty))
  (fn-for-each-block fn
    (lambda (block)
      (define instrs (basic-block-instructions block))
      (define n (pvector-length instrs))
      (define live0 (get-live-out liveness (basic-block-id block)))
      (for/fold ([live live0])
                ([i (in-range (sub1 n) -1 -1)])
        (define ins (pvector-ref instrs i))
        (define ud (regalloc-stmt-use-def ins liveness))
        (cond
          [ud
           ;; 三类寄存器都按被调方契约 (评审 2 R-4: 原先只有 GPR, FPR/谓词跨调用只用
           ;; 本函数的 callee-saved, 不看被调方声明的 ABI)
           (when (is-call-instruction? ins)
             (for ([idx (in-intbits live)])
               (define r (pvector-ref index-reg idx))
               (when (reg-id-virtual? r)
                 (define class (reg-id-class r))
                 (define clob
                   (case class
                     ;; 被调方写的上下文字段也算改写, 字段落在 callee-saved 时契约 ABI 的改写集里
                     ;; 没有它 (复审 r13 F4: 跨 bl 的值分到被调方写的字段 x19)
                     [(gpr) (for/fold ([bs (intbits-union lr-clobber (call-clobbers ins contracts 'gpr))])
                                      ([p (in-list (call-contracts-context-writes
                                                    contracts (direct-call-target ins)))])
                              (intbits-set bs (cdr p)))]
                     [(fpr) (call-clobbers ins contracts 'fpr
                                           #:width (hash-ref widths (reg-id-id r) #f))]
                     ;; 谓词不按 saved-width 查: 契约 preserved 的谓词被调方整存整取 (save-load 的
                     ;; .save all 存整个 p)。评审 3 R-13: 原先按 'vl 查默认 64 的 saved-width, 被调方
                     ;; 保住的 p4-p15 在调用方一侧也当被改写, 跨调用的谓词值一律溢出
                     [(predicate) (call-clobbers ins contracts 'predicate)]
                     [else intbits-empty]))
                 (set-box! result
                           (reg-om-set (unbox result) r
                                       (intbits-union (reg-om-ref (unbox result) r intbits-empty) clob))))))
           (define live1
             (for/fold ([l live]) ([d (in-list (use-def-flat-defs ud))])
               (define idx (reg-om-ref reg-index (reg-ref->reg-id d) #f))
               (if idx (intbits-clear l idx) l)))
           (for/fold ([l live1]) ([u (in-list (use-def-flat-uses ud))])
             (define idx (reg-om-ref reg-index (reg-ref->reg-id u) #f))
             (if idx (intbits-set l idx) l))]
          [else live]))))
  (unbox result))

(define (internal-snapshot-reg-id? rid)
  (and (reg-id-virtual? rid)
       (symbol? (reg-id-id rid))
       (synthetic-name? (reg-id-id rid))
       (regexp-match? #rx"[$]" (symbol->string (reg-id-id rid)))))

(define (coalescable-move-edge? src-id dst-id)
  (and (eq? (reg-id-class src-id) (reg-id-class dst-id))
       (not (internal-snapshot-reg-id? src-id))
       (not (internal-snapshot-reg-id? dst-id))))

(define (add-undirected-edge g v1 v2)
  (if (ugraph-has-edge? g v1 v2)
      g
      (ugraph-add-edge g v1 v2)))

;; ============================================================
;; 查询函数 (class-ig)
;; ============================================================

(define (ig-class ig)
  (class-ig-class ig))

(define (ig-reg-index ig)
  (class-ig-reg-index ig))

(define (ig-index-reg ig)
  (class-ig-index-reg ig))

;; 返回邻居列表 (兼容旧 API)
(define (ig-neighbors ig reg)
  (define idx (reg-om-ref (class-ig-reg-index ig) reg #f))
  (if idx
      (for/list ([neighbor-idx (in-ugraph-neighbors (class-ig-graph ig) idx)])
        (pvector-ref (class-ig-index-reg ig) neighbor-idx))
      '()))

;; 新增：直接返回邻居 intbits (高效)
(define (ig-neighbors/intbits ig reg)
  (define idx (reg-om-ref (class-ig-reg-index ig) reg #f))
  (if idx
      (ugraph-neighbors (class-ig-graph ig) idx)
      intbits-empty))

(define (ig-degree ig reg)
  (define idx (reg-om-ref (class-ig-reg-index ig) reg #f))
  (if idx (ugraph-degree (class-ig-graph ig) idx) 0))

(define (ig-interferes? ig reg1 reg2)
  (define idx1 (reg-om-ref (class-ig-reg-index ig) reg1 #f))
  (define idx2 (reg-om-ref (class-ig-reg-index ig) reg2 #f))
  (and idx1 idx2 (ugraph-has-edge? (class-ig-graph ig) idx1 idx2)))

(define (ig-is-precolored? ig reg)
  (reg-id-physical? reg))

(define (ig-get-color ig reg)
  (define idx (reg-om-ref (class-ig-reg-index ig) reg #f))
  (and idx (intmap-ref (class-ig-colors ig) idx #f)))

(define (ig-move-related? ig reg)
  (for/or ([edge (in-pvector (class-ig-move-edges ig))])
    (or (equal? (move-edge-src edge) reg)
        (equal? (move-edge-dst edge) reg))))

(define (ig-get-move-edges ig reg)
  (for/list ([edge (in-pvector (class-ig-move-edges ig))]
             #:when (or (equal? (move-edge-src edge) reg)
                        (equal? (move-edge-dst edge) reg)))
    edge))

(define (ig-num-colors ig)
  (class-ig-num-colors ig))

(define (ig-get-groups ig)
  (class-ig-groups ig))

(define (ig-live-across-call? ig reg-idx)
  (intbits-ref (class-ig-live-across-call ig) reg-idx))

(define (ig-get-live-across-call ig)
  (class-ig-live-across-call ig))

;; ============================================================
;; 查询函数 (multi-class-ig)
;; ============================================================

(define (mig-gpr mig) (multi-class-ig-gpr mig))
(define (mig-fpr mig) (multi-class-ig-fpr mig))
(define (mig-pred mig) (multi-class-ig-pred mig))

(define (mig-get-class-ig mig class)
  (case class
    [(gpr) (multi-class-ig-gpr mig)]
    [(fpr) (multi-class-ig-fpr mig)]
    [(predicate) (multi-class-ig-pred mig)]
    [else #f]))

;; ============================================================
;; 格式化
;; ============================================================

(define (format-class-ig ig)
  (define lines '())
  (define (add-line! s) (set! lines (cons s lines)))

  (add-line! (format "=== ~a 干涉图 ===" (class-ig-class ig)))
  (add-line! (format "顶点数: ~a" (ugraph-vertex-count (class-ig-graph ig))))
  (add-line! (format "边数: ~a" (ugraph-edge-count (class-ig-graph ig))))
  (add-line! (format "Move 边数: ~a" (pvector-length (class-ig-move-edges ig))))
  (add-line! (format "寄存器组数: ~a" (pvector-length (class-ig-groups ig))))
  (add-line! (format "可用颜色: ~a" (class-ig-num-colors ig)))
  (add-line! "")
  (add-line! "顶点:")

  (for ([kv (in-reg-om (class-ig-reg-index ig))])
    (define reg (car kv))
    (define neighbors (ig-neighbors ig reg))
    (define precolored? (reg-id-physical? reg))
    (define color (ig-get-color ig reg))
    (add-line! (format "  ~a~a: [度数=~a]~a -> { ~a }"
                       (format-reg-id reg)
                       (if precolored? "*" "")
                       (ig-degree ig reg)
                       (if color (format " 颜色=~a" color) "")
                       (string-join (map format-reg-id neighbors) ", "))))

  (when (> (pvector-length (class-ig-move-edges ig)) 0)
    (add-line! "")
    (add-line! "Move 边:")
    (for ([edge (in-pvector (class-ig-move-edges ig))])
      (add-line! (format "  ~a <- ~a"
                         (format-reg-id (move-edge-dst edge))
                         (format-reg-id (move-edge-src edge))))))

  (string-join (reverse lines) "\n"))

(define (format-multi-class-ig mig)
  (string-join
   (filter values
           (list (and (mig-gpr mig) (format-class-ig (mig-gpr mig)))
                 (and (mig-fpr mig) (format-class-ig (mig-fpr mig)))
                 (and (mig-pred mig) (format-class-ig (mig-pred mig)))))
   "\n\n"))

