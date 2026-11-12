#lang racket

;; 由 pipeline/component/regalloc/abi.rkt 拆出的纯定义 (docs/design-structure.md P2b);
;; 组件 require 本文件并再导出

(require racket/intbits
         "../../../parser/util/ast.rkt")

(provide (struct-out reg-class-config)
         make-reg-class-config
         reg-allocatable
         reg-caller-saved
         reg-unpreserved
         reg-callee-saved
         reg-allocatable?
         saved-width-covers?
         reg-banned?
         reg-preserved?
         reg-num-allocatable
         reg-num-scratch
         reg-class-invariant-errors
         reg-class-well-formed?
         abi-invariant-errors
         abi-well-formed?
         (struct-out abi-effect)
         compute-abi-effect
         abi-effect<=?
         abi-effect-meet
         abi-effect-join
         reg-arg-regs
         reg-return-regs
         reg-is-arg-reg?
         reg-is-return-reg?
         (struct-out abi-config)
         abi-scratch-only
         (struct-out color-maps)
         build-color-maps
         abi-get-class-config
         arm64-gpr-config
         arm64-fpr-config
         arm64-pred-config
         arm64-abi
         abi-get-arg-regs
         abi-get-return-regs
         abi-is-arg-reg?
         abi-is-return-reg?)


;; ============================================================
;; 寄存器类配置
;; ============================================================

;; 调用契约 (评审 2, 用户定 "三类": docs/abi-contract.md): 每个寄存器属于且只属于
;;   caller-saved  被调方可写, 返回后未定义 (num-regs 之内去掉 preserved、fixed)
;;   preserved     callee-saved: 被调方可写, 返回前恢复; 只保住 saved-width 位
;;   fixed         never-change: 被调方全程不写, 调用方的值在被调方里读得到 (上下文透传);
;;                 本函数自己也不分配、不写
;; banned 只约束本函数自己的分配 (x16/x17 溢出临时、x18 平台), 不对调用方承诺什么, 在
;; 契约里按 caller-saved 算。saved-width: preserved 保住的位数, 64、128 或 'vl (整个 z);
;; AAPCS64 的 v8-v15 只要求低 64 位 (d8-d15)
(struct reg-class-config
  (num-regs     ; integer - 参与分配的寄存器数量上限
   banned       ; intbits - 禁止分配
   preserved    ; intbits - callee-saved
   arg-regs     ; (listof integer) - 参数寄存器 [新增]
   return-regs  ; (listof integer) - 返回值寄存器 [新增]
   fixed        ; intbits - never-change
   saved-width) ; 64 | 128 | 'vl - preserved 保住的位数
  #:transparent)

(define (make-reg-class-config #:num-regs num
                                #:banned [banned intbits-empty]
                                #:preserved [preserved intbits-empty]
                                #:arg-regs [arg-regs '()]
                                #:return-regs [return-regs '()]
                                #:fixed [fixed intbits-empty]
                                #:saved-width [saved-width 64])
  (reg-class-config num banned preserved arg-regs return-regs fixed saved-width))

;; 宽度 w (64、128、'vl 或 #f=不超过 64) 的值放在 preserved 里, 调用之后还完整吗
(define (saved-width-covers? cfg w)
  (define sw (reg-class-config-saved-width cfg))
  (cond
    [(or (not w) (eqv? w 64) (< (if (eq? w 'vl) 1000 w) 64)) #t]
    [(eq? sw 'vl) #t]
    [(eq? w 'vl) #f]
    [else (<= w sw)]))

;; ============================================================
;; 派生查询
;; ============================================================

;; 辅助：构造范围 intbits
(define (bits-range lo hi)
  (for/intbits ([i (in-range lo hi)]) i))

(define (reg-allocatable cfg)
  (intbits-subtract (bits-range 0 (reg-class-config-num-regs cfg))
                   (intbits-union (reg-class-config-banned cfg)
                                  (reg-class-config-fixed cfg))))

(define (reg-caller-saved cfg)
  (intbits-subtract (reg-allocatable cfg)
                   (reg-class-config-preserved cfg)))

;; 契约的调用改写集: num-regs 之内去掉 preserved 与 fixed (banned 不算保住: 只约束本函数自己的
;; 分配, 不对调用方承诺; docs/abi-contract.md §1)。extends 的格约束与调用改写 (call-clobbers.rkt
;; abi-unpreserved) 共用 (评审 3 S-6: 格约束原先用 "可分配 − preserved", banned 当不改写,
;; (nox9 (extends aapcs64) (gpr (banned #x70200) ...)) 报 "缺失 scratch: gpr=(9)")
(define (reg-unpreserved cfg)
  (intbits-subtract (bits-range 0 (reg-class-config-num-regs cfg))
                    (intbits-union (reg-class-config-preserved cfg)
                                   (reg-class-config-fixed cfg))))

(define (reg-callee-saved cfg)
  (intbits-intersect (reg-allocatable cfg)
                       (reg-class-config-preserved cfg)))

(define (reg-allocatable? cfg reg-num)
  (intbits-ref (reg-allocatable cfg) reg-num))

(define (reg-banned? cfg reg-num)
  (intbits-ref (reg-class-config-banned cfg) reg-num))

(define (reg-preserved? cfg reg-num)
  (intbits-ref (reg-class-config-preserved cfg) reg-num))

(define (reg-num-allocatable cfg)
  (intbits-count (reg-allocatable cfg)))

;; scratch-reg 数量 (可自由使用，不需要保存)
(define (reg-num-scratch cfg)
  (intbits-count (reg-caller-saved cfg)))

;; ============================================================
;; 不变量校验（数学定义的可执行化）
;; ============================================================

(define (duplicate-elements xs)
  (define seen (make-hash))
  (define dups '())
  (for ([x (in-list xs)])
    (if (hash-ref seen x #f)
        (unless (member x dups)
          (set! dups (cons x dups)))
        (hash-set! seen x #t)))
  (reverse dups))

(define (reg-class-invariant-errors class-name cfg)
  (define errs '())
  (define (add! fmt . args)
    (set! errs (cons (apply format fmt args) errs)))

  (define num-regs (reg-class-config-num-regs cfg))
  (define num-regs-ok?
    (and (exact-nonnegative-integer? num-regs) (<= num-regs 4096)))
  (unless num-regs-ok?
    (add! "~a: num-regs 必须是非负整数，实际为 ~a" class-name num-regs))

  (define upper (if num-regs-ok? num-regs 0))
  (define banned (reg-class-config-banned cfg))
  (define preserved (reg-class-config-preserved cfg))
  (define arg-regs (reg-class-config-arg-regs cfg))
  (define return-regs (reg-class-config-return-regs cfg))

  (define banned-oob
    (for/list ([r (in-intbits banned)] #:when (>= r upper)) r))
  (unless (null? banned-oob)
    (add! "~a: banned 包含越界寄存器: ~a (num-regs=~a)"
          class-name banned-oob num-regs))

  (define preserved-oob
    (for/list ([r (in-intbits preserved)] #:when (>= r upper)) r))
  (unless (null? preserved-oob)
    (add! "~a: preserved 包含越界寄存器: ~a (num-regs=~a)"
          class-name preserved-oob num-regs))

  ;; preserved 与 banned 可以交叉: preserved 是对调用方的承诺 (返回后不变), banned 是本函数
  ;; 自己的分配限制; 自己不用、返回后不变的寄存器两者都在 (wideargs 的 x19-x30、omul 的 v8-v15)

  (define fixed (reg-class-config-fixed cfg))
  (define fixed-oob (for/list ([r (in-intbits fixed)] #:when (>= r upper)) r))
  (unless (null? fixed-oob)
    (add! "~a: fixed 包含越界寄存器: ~a (num-regs=~a)" class-name fixed-oob num-regs))
  (define fixed+preserved (intbits-intersect fixed preserved))
  (unless (intbits-empty? fixed+preserved)
    (add! "~a: fixed 与 preserved 交叉（一个寄存器只属于一类契约）: ~a"
          class-name (for/list ([r (in-intbits fixed+preserved)]) r)))
  (define ret-fixed (for/list ([r (in-list (reg-class-config-return-regs cfg))] #:when (intbits-ref fixed r)) r))
  (unless (null? ret-fixed)
    (add! "~a: return 包含 fixed (never-change) 寄存器: ~a" class-name ret-fixed))
  (unless (memv (reg-class-config-saved-width cfg) '(64 128 vl))
    (add! "~a: saved-width 须为 64、128 或 vl, 实际为 ~a" class-name (reg-class-config-saved-width cfg)))

  (define arg-oob
    (for/list ([r (in-list arg-regs)]
               #:unless (and (exact-nonnegative-integer? r) (< r upper)))
      r))
  (unless (null? arg-oob)
    (add! "~a: args 包含越界或非法寄存器: ~a (num-regs=~a)"
          class-name arg-oob num-regs))

  (define ret-oob
    (for/list ([r (in-list return-regs)]
               #:unless (and (exact-nonnegative-integer? r) (< r upper)))
      r))
  (unless (null? ret-oob)
    (add! "~a: return 包含越界或非法寄存器: ~a (num-regs=~a)"
          class-name ret-oob num-regs))

  (define arg-dups (duplicate-elements arg-regs))
  (unless (null? arg-dups)
    (add! "~a: args 包含重复寄存器: ~a" class-name arg-dups))

  (define ret-dups (duplicate-elements return-regs))
  (unless (null? ret-dups)
    (add! "~a: return 包含重复寄存器: ~a" class-name ret-dups))

  (define arg-banned
    (for/list ([r (in-list arg-regs)] #:when (intbits-ref banned r)) r))
  (unless (null? arg-banned)
    (add! "~a: args 包含 banned 寄存器: ~a" class-name arg-banned))

  (define ret-banned
    (for/list ([r (in-list return-regs)] #:when (intbits-ref banned r)) r))
  (unless (null? ret-banned)
    (add! "~a: return 包含 banned 寄存器: ~a" class-name ret-banned))

  (reverse errs))

(define (reg-class-well-formed? class-name cfg)
  (null? (reg-class-invariant-errors class-name cfg)))

(define (abi-invariant-errors abi)
  (append (reg-class-invariant-errors 'gpr (abi-config-gpr abi))
          (reg-class-invariant-errors 'fpr (abi-config-fpr abi))
          (reg-class-invariant-errors 'pred (abi-config-pred abi))))

(define (abi-well-formed? abi)
  (null? (abi-invariant-errors abi)))

;; ============================================================
;; ABI 格（基于 scratch-effect）
;; ============================================================
;;
;; 定义:
;;   effect(abi) = 每类寄存器的 scratch 集（调用改写的物理寄存器: reg-unpreserved, num − preserved − fixed）
;;   a ⊑ b  <=>  effect(a) ⊆ effect(b)  (b 的 clobber 至少和 a 一样宽)
;;
;; 该偏序是分量逐位集合偏序，天然构成格:
;;   meet = ∩ (更强保证，clobber 更少)
;;   join = ∪ (更弱保证，clobber 更多)

(struct abi-effect
  (gpr-scratch    ; intbits
   fpr-scratch    ; intbits
   pred-scratch)  ; intbits
  #:transparent)

(define (compute-abi-effect abi)
  (abi-effect (reg-unpreserved (abi-config-gpr abi))
              (reg-unpreserved (abi-config-fpr abi))
              (reg-unpreserved (abi-config-pred abi))))

(define (abi-effect<=? a b)
  (and (intbits-subset? (abi-effect-gpr-scratch a) (abi-effect-gpr-scratch b))
       (intbits-subset? (abi-effect-fpr-scratch a) (abi-effect-fpr-scratch b))
       (intbits-subset? (abi-effect-pred-scratch a) (abi-effect-pred-scratch b))))

(define (abi-effect-meet a b)
  (abi-effect (intbits-intersect (abi-effect-gpr-scratch a)
                                   (abi-effect-gpr-scratch b))
              (intbits-intersect (abi-effect-fpr-scratch a)
                                   (abi-effect-fpr-scratch b))
              (intbits-intersect (abi-effect-pred-scratch a)
                                   (abi-effect-pred-scratch b))))

(define (abi-effect-join a b)
  (abi-effect (intbits-union (abi-effect-gpr-scratch a)
                            (abi-effect-gpr-scratch b))
              (intbits-union (abi-effect-fpr-scratch a)
                            (abi-effect-fpr-scratch b))
              (intbits-union (abi-effect-pred-scratch a)
                            (abi-effect-pred-scratch b))))

;; ============================================================
;; 参数/返回寄存器查询 [新增]
;; ============================================================

;; 获取参数寄存器列表
(define (reg-arg-regs cfg)
  (reg-class-config-arg-regs cfg))

;; 获取返回寄存器列表
(define (reg-return-regs cfg)
  (reg-class-config-return-regs cfg))

;; 检查是否是参数寄存器
(define (reg-is-arg-reg? cfg reg-num)
  (and (member reg-num (reg-class-config-arg-regs cfg)) #t))

;; 检查是否是返回寄存器
(define (reg-is-return-reg? cfg reg-num)
  (and (member reg-num (reg-class-config-return-regs cfg)) #t))

;; ============================================================
;; ABI 配置
;; ============================================================

(struct abi-config
  (gpr              ; reg-class-config
   fpr              ; reg-class-config
   pred)            ; reg-class-config (predicate registers)
  #:transparent)

;; 创建只允许 scratch-reg 的 ABI (把 callee-saved 加入 banned)
(define (abi-scratch-only abi)
  (define gpr-cfg (abi-config-gpr abi))
  (define fpr-cfg (abi-config-fpr abi))
  (define pred-cfg (abi-config-pred abi))

  ;; 把 preserved (callee-saved) 加入 banned
  (define (scratch-only cfg)
    (struct-copy reg-class-config cfg
                 [banned (intbits-union (reg-class-config-banned cfg) (reg-class-config-preserved cfg))]
                 [preserved intbits-empty]
                 [arg-regs '()]
                 [return-regs '()]))
  (define new-gpr-cfg (scratch-only gpr-cfg))
  (define new-fpr-cfg (scratch-only fpr-cfg))
  (define new-pred-cfg (scratch-only pred-cfg))

  (abi-config new-gpr-cfg new-fpr-cfg new-pred-cfg))

;; ============================================================
;; 颜色映射
;; ============================================================

;; 颜色是连续的 0..n-1，需要映射到实际可分配的寄存器号
;; 缓存映射表，避免热路径重复构建：
;;   color -> reg-num
;;   reg-num -> color

(struct color-maps
  (color->reg   ; vector[color -> reg-num]
   reg->color)  ; vector[reg-num -> color|#f]
  #:transparent)

(define (build-color-maps cfg)
  (define alloc (reg-allocatable cfg))
  (define color->reg
    (for/vector ([reg (in-intbits alloc)])
      reg))
  (define num-regs (reg-class-config-num-regs cfg))
  (define reg->color (make-vector num-regs #f))
  (for ([c (in-range (vector-length color->reg))])
    (define reg (vector-ref color->reg c))
    (when (and (exact-nonnegative-integer? reg) (< reg num-regs))
      (vector-set! reg->color reg c)))
  (color-maps color->reg reg->color))

(define (abi-get-class-config abi class)
  (case class
    [(gpr) (abi-config-gpr abi)]
    [(fpr) (abi-config-fpr abi)]
    [(predicate) (abi-config-pred abi)]
    [else #f]))

;; ============================================================
;; ARM64 ABI
;; ============================================================

(define arm64-gpr-config
  (make-reg-class-config
    #:num-regs (register-file-count 'gpr)   ; x0-x30，x31(sp/zr) 不参与
    #:banned (intbits 16 17 18)  ; x16/x17 reserved for rewrite temps; x18 平台保留
    #:preserved (bits-range 19 31)  ; x19-x30 callee-saved
    #:arg-regs '(0 1 2 3 4 5 6 7)      ; x0-x7 参数寄存器
    #:return-regs '(0)))               ; x0 返回值

(define arm64-fpr-config
  (make-reg-class-config
    #:num-regs (register-file-count 'fpr)   ; v0-v31
    #:banned intbits-empty       ; 无禁用
    #:preserved (bits-range 8 16)   ; v8-v15 callee-saved
    #:arg-regs '(0 1 2 3 4 5 6 7)      ; v0-v7 参数寄存器
    #:return-regs '(0 1)))            ; v0-v1 返回值

;; SVE Predicate 寄存器配置
;; p0-p15: 16 个 predicate 寄存器
;; AAPCS64: 全部 caller-saved (无 preserved)
(define arm64-pred-config
  (make-reg-class-config
    #:num-regs (register-file-count 'predicate)   ; p0-p15
    #:banned intbits-empty       ; 无禁用
    #:preserved intbits-empty    ; 全部 caller-saved
    #:arg-regs '(0 1 2 3)       ; p0-p3 SVE predicate 参数/结果
    #:return-regs '(0 1 2 3)))  ; p0-p3 SVE predicate 参数/结果

(define arm64-abi
  (abi-config arm64-gpr-config arm64-fpr-config arm64-pred-config))

;; ============================================================
;; ABI 级别参数/返回寄存器查询 [新增]
;; ============================================================

;; 获取指定类的参数寄存器列表
(define (abi-get-arg-regs abi class)
  (define cfg (abi-get-class-config abi class))
  (and cfg (reg-arg-regs cfg)))

;; 获取指定类的返回寄存器列表
(define (abi-get-return-regs abi class)
  (define cfg (abi-get-class-config abi class))
  (and cfg (reg-return-regs cfg)))

;; 检查指定寄存器是否是参数寄存器
(define (abi-is-arg-reg? abi class reg-num)
  (define cfg (abi-get-class-config abi class))
  (and cfg (reg-is-arg-reg? cfg reg-num)))

;; 检查指定寄存器是否是返回寄存器
(define (abi-is-return-reg? abi class reg-num)
  (define cfg (abi-get-class-config abi class))
  (and cfg (reg-is-return-reg? cfg reg-num)))

;; ------------------------------------------------------------
;; 接口 (docs/design-structure.md §5): pipeline/component/regalloc/abi.rkt 的实现由 driver/wiring.rkt 装上
;; ------------------------------------------------------------
(provide (struct-out pipeline-abi-impl)
         current-pipeline-abi-impl
         abi->effect
         abi-color->reg
         abi-reg->color
         abi<=?)
(struct pipeline-abi-impl (abi->effect abi-color->reg abi-reg->color abi<=?))
(define current-pipeline-abi-impl (make-parameter #f))
(define (pipeline-abi-impl-of who)
  (or (current-pipeline-abi-impl)
      (error who "no implementation installed for ~a (require driver/wiring.rkt)"
             "pipeline/component/regalloc/abi.rkt")))
(define (abi->effect a0) ((pipeline-abi-impl-abi->effect (pipeline-abi-impl-of 'abi->effect)) a0))
(define (abi-color->reg a0 a1 a2)
  ((pipeline-abi-impl-abi-color->reg
    (pipeline-abi-impl-of 'abi-color->reg))
   a0 a1 a2))
(define (abi-reg->color a0 a1 a2)
  ((pipeline-abi-impl-abi-reg->color
    (pipeline-abi-impl-of 'abi-reg->color))
   a0 a1 a2))
(define (abi<=? a0 a1) ((pipeline-abi-impl-abi<=? (pipeline-abi-impl-of 'abi<=?)) a0 a1))
