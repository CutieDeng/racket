#lang racket

;; 由 pipeline/component/pipeline.rkt 拆出的纯定义 (docs/design-structure.md P2b);
;; 组件 require 本文件并再导出

(require (only-in "../../semantic/util/branch-info.rkt" call-instruction? tail-call-target)
         (only-in "regalloc/call-clobbers.rkt" direct-call-target)
         "regalloc/types.rkt"
         "regalloc/liveness.rkt"
         "regalloc/interference.rkt"
         "regalloc/allocator.rkt"
         "regalloc/rewriter.rkt"
         "regalloc/abi.rkt"
         "regalloc/spill-config.rkt"
         "regalloc/save-load.rkt"
         "regalloc/loop-analysis.rkt"
         "regalloc/remat-split.rkt"
         "../../semantic/util/control-flow.rkt"
         "../../semantic/util/use-def.rkt"
         "../../semantic/util/validate.rkt"
         "../../parser/util/ast.rkt"
         racket/pvector
         racket/intmap
         racket/graph)

(provide (struct-out pipeline-config)
         make-pipeline-config
         default-pipeline-config
         (struct-out pipeline-result)
         debug-ref-byte-size
         debug-ref-name
         declared-param-reg-symbols
         check-no-undefined-gpr-virtuals)


;; ============================================================
;; 配置
;; ============================================================

(struct pipeline-config
  (abi              ; abi-config - ABI 配置
   spill            ; spill-config - 溢出策略
   max-iters        ; integer - 最大迭代次数
   debug-level      ; 0=none, 1=summary, 2=detail, 3=trace
   call-contracts)  ; call-contracts | #f - 被调方契约 (regalloc/call-clobbers.rkt)
  #:transparent)

(define (make-pipeline-config
          #:abi [abi arm64-abi]
          #:spill [spill default-spill-config]
          #:max-iters [max-iters 10]
          #:debug-level [debug-level 0]
          #:call-contracts [call-contracts #f])
  (pipeline-config abi spill max-iters debug-level call-contracts))

(define default-pipeline-config
  (make-pipeline-config))

;; ============================================================
;; 结果
;; ============================================================

(struct pipeline-result
  (function          ; 变换后的 asm-function
   liveness          ; fn-liveness
   interference      ; multi-class-ig (3 张干涉图)
   allocation        ; alloc-result (合并后的分配结果)
   multi-allocation  ; multi-alloc-result (分类的分配结果)
   spill-slots       ; pvector[spill-slot]
   frame-size        ; 栈帧大小
   iterations        ; 溢出迭代次数
   errors)           ; (listof error) - 分配失败信息
  #:transparent)

;; 调试信息只用它选 u32/u64 类型; 随向量长度变的 (z、p、pn) 记 8 (z 原先记 16、p 落进
;; else 8, 类型相同)
(define (debug-ref-byte-size ref)
  (or (register-kind-bytes (reg-ref-kind ref)) 8))

(define (debug-ref-name ref)
  (format "~a.~a" (reg-ref-kind ref) (reg-ref-id ref)))

;; 健全性关卡：GPR 虚拟寄存器被“使用”却在整个函数体内“从未被定义”，且不是声明
;; 形参（in:/out:）——这样的寄存器没有任何值来源。它多半是忘了在 `.context` 里
;; pin 到物理寄存器、或忘了 `in:` 声明的入参（典型：某个入参指针）。旧行为是把它
;; 静默着色到任意物理寄存器、产出读错寄存器的代码（如从错误地址加载 → 运行时
;; 段错误）；这里改为汇编期 fail-fast，带清晰指引。
;;
;; 只查“通篇无定义”（而非 liveness 的 live-in）：liveness 是保守上近似，会把大量
;; 已定义、只是某路径上先用后定义的正常临时算作入口 live-in（deflate 库里有几十
;; 个这样的临时，差分已验证正确）——用“无定义”做信号才能零误报地区分真 bug。
;; 只查 GPR：整数/指针入参是危险类；向量的 SHA3 指令(eor3/rax1)use-def 建模不全，
;; 不纳入以免误报。声明形参（in:/out:）合法地“无定义”（值由 ABI 传入），须排除。
(define (declared-param-reg-symbols fn)
  (define params (fn-get-info fn 'function-params #f))
  (if params
      (for/fold ([s (set)]) ([param (in-list params)])
        (match param
          [(list _mode (? ast-reg? formal)) (set-add s (ast-reg-id formal))]
          [_ s]))
      (set)))

;; ------------------------------------------------------------
;; 以下由 pipeline/component/pipeline.rkt 移来的纯定义 (评审 2 S-5)
(require (only-in "regalloc/call-clobbers.rkt" make-call-contracts)
         "regalloc/contract-check.rkt"
         (only-in racket/string string-join)
         (only-in "regalloc/abi-infer.rkt" function-abi-info-declared-abi)
         "regalloc/frame-split.rkt"
         "regalloc/virtual-saves.rkt")
(provide collect-debug-reg-views
         attach-debug-reg-map
         check-no-undefined-gpr-virtuals
         explicit-return-register-defs
         physical-gpr-uses/defs/callees
         compute-spill-cost-map)

(define (collect-debug-reg-views fn)
  (define seen (make-hash))
  (define views '())
  (fn-for-each-block
   fn
   (lambda (block)
     (for ([ins (in-pvector (basic-block-instructions block))])
       (when (ast-ins? ins)
         (define use-def (extract-use-def ins))
         (for ([ref (in-list (append (use-def-flat-defs use-def)
                                     (use-def-flat-uses use-def)))])
           (define rid (reg-ref->reg-id ref))
           (when (reg-id-virtual? rid)
             (define name (debug-ref-name ref))
             (define key (list rid name))
             (unless (hash-ref seen key #f)
               (hash-set! seen key #t)
               (set! views
                     (cons (hash 'reg rid
                                 'name name
                                 'byte-size (debug-ref-byte-size ref))
                           views)))))))))
  (reverse views))

(define (attach-debug-reg-map fn alloc-result effective-abi iter)
  (define records (fn-get-info fn 'debug-reg-maps '()))
  (fn-set-info
   fn
   'debug-reg-maps
   (append records
           (list (hash 'iteration iter
                       'allocation alloc-result
                       'effective-abi effective-abi
                       'views (collect-debug-reg-views fn))))))

;; `param-syms`：该函数声明形参(in:/out:)的寄存器符号集，由调用方在 function-params
;; 尚存时(cfg 阶段捕获的函数)算好传入——因为到 post-inline 时 callconv 已消费它。
;; 调用点必须是 **post-inline**(assembler/util/stages.rkt 的 prepare-allocation, expand-inline-cfg 之后)：
;; 那时 `.inline`/`.call` 已展开成真指令，被内联体提供的定义(如 deflate 的 best_len)
;; 全部可见，故对**所有**函数精确、无需按 `.context` 收窄作用域。
;; 没有签名的函数里按物理名字直接写过的、AAPCS64 可能用来返回值的寄存器: x1 (x0:x1 返回
;; __int128 与 16 字节以内的聚合)、v1 v2 v3 (v0-v3 返回 HFA/HVA)。返回 ((kind . 编号) ...),
;; kind 同 register-file-kind。函数的 ret 把它们当作被读 (assembler/util/stages.rkt), 否则写好
;; 的 x1 之后没有读者, 它与 ret 之间定义的虚拟寄存器可以分到 x1 (独立复审 r11 F7)。
;; 这里只取 "写过" 的; 函数体不写、而它是函数的 ABI 的参数寄存器时 (入口的值原样返回),
;; 由调用方另加 (assembler/util/stages.rkt 的 return-reads)。
;; 调用 (bl、blr ...) 也算写: 被调方可以用 x0:x1 或 v0-v3 返回, 本函数不再写就原样返回
;; (复审 r12 3-A)
(define (explicit-return-register-defs fn)
  (define found (mutable-set))
  (fn-for-each-block fn
    (lambda (block)
      (for ([ins (in-pvector (basic-block-instructions block))]
            #:when (ast-ins? ins))
        (when (call-instruction? ins)
          (set-add! found (cons 'x 1))
          (for ([n (in-list '(1 2 3))]) (set-add! found (cons 'v n))))
        (for ([d (in-list (use-def-flat-defs (extract-use-def ins)))])
          (define r (reg-ref->reg-id d))
          (unless (reg-id-virtual? r)
            (define n (reg-id-id r))
            (case (reg-id-class r)
              [(gpr) (when (eqv? n 1) (set-add! found (cons 'x 1)))]
              [(fpr) (when (memv n '(1 2 3)) (set-add! found (cons 'v n)))]
              [else (void)]))))))
  (sort (set->list found)
        (lambda (a b) (or (and (eq? (car a) 'x) (eq? (car b) 'v))
                          (and (eq? (car a) (car b)) (< (cdr a) (cdr b)))))))

;; 函数体里按物理名字读过、写过的 GPR 编号, 与控制直接交给的函数的名字: bl <名字> 的被调方
;; 和尾调用 (b、条件分支到别的函数; branch-info.rkt tail-call-target) 的目标。
;; -> (values 读的编号集 写的编号集 名字的列表)
;; 上下文字段的读写集用 (assembler/util/stages.rkt; 复审 r12 3-B、r13 F1)
(define (physical-gpr-uses/defs/callees fn)
  (define (local-label? l) (and (fn-get-id fn l) #t))
  (define uses (mutable-set))
  (define defs (mutable-set))
  (define callees (mutable-set))
  (define (note! refs into)
    (for ([ref (in-list refs)])
      (define r (reg-ref->reg-id ref))
      (when (and (not (reg-id-virtual? r)) (eq? (reg-id-class r) 'gpr))
        (set-add! into (reg-id-id r)))))
  (fn-for-each-block fn
    (lambda (block)
      (for ([ins (in-pvector (basic-block-instructions block))]
            #:when (ast-ins? ins))
        (define ud (extract-use-def ins))
        (note! (use-def-flat-uses ud) uses)
        (note! (use-def-flat-defs ud) defs)
        (define target
          (if (call-instruction? ins)
              (direct-call-target ins)
              (tail-call-target ins local-label?)))
        (when target (set-add! callees target)))))
  (values (for/set ([n (in-mutable-set uses)]) n)
          (for/set ([n (in-mutable-set defs)]) n)
          (set->list callees)))

(define (check-no-undefined-gpr-virtuals fn param-syms)
  ;; 按“符号名”归一化，忽略 w/x 视图：AArch64 上 w 写清零 x 的高 32 位，故
  ;; `mov w.foo, …` 定义了完整的 x.foo；否则 w-定义/x-使用会被误判为无定义。
  (define defined (mutable-set))
  (define used (mutable-set))
  (fn-for-each-block fn
    (lambda (block)
      (for ([ins (in-pvector (basic-block-instructions block))]
            #:when (ast-ins? ins))
        (define ud (extract-use-def ins))
        (for ([d (in-list (use-def-flat-defs ud))])
          (define r (reg-ref->reg-id d))
          (when (and (reg-id-virtual? r) (eq? (reg-id-class r) 'gpr))
            (set-add! defined (reg-id-id r))))
        (for ([u (in-list (use-def-flat-uses ud))])
          (define r (reg-ref->reg-id u))
          (when (and (reg-id-virtual? r) (eq? (reg-id-class r) 'gpr))
            (set-add! used (reg-id-id r)))))))
  (define bad
    (for/list ([sym (in-set used)]
               #:unless (set-member? defined sym)
               #:unless (set-member? param-syms sym))
      sym))
  (unless (null? bad)
    (error 'check-undefined-virtuals
           (string-append
            "函数 '~a'：GPR 虚拟寄存器被使用却通篇无定义（无值来源）：~a\n"
            "  这些寄存器既未被写入、也不是声明形参。若它们是入参或上下文寄存器，\n"
            "  须在 `.context` 里 pin 到具体物理寄存器（如 AAPCS64 入参 x0-x7）或用\n"
            "  `in:` 声明，否则分配器会把它们静默放到任意寄存器、产出读错寄存器的代码。")
           (asm-function-name fn)
           (string-join
            (sort (map (lambda (sym) (format "x.~a" sym)) bad) string<?)
            ", "))))

;; ------------------------------------------------------------
;; 接口 (docs/system-design.md §2): pipeline/component/pipeline.rkt 实现, driver/wiring.rkt 装进系统
;; ------------------------------------------------------------
(require "../../system/util/interface.rkt")
(provide (struct-out pipeline-pipeline-impl)
         run-pipeline-with-abi-info)
(define-interface pipeline-pipeline
  (run-pipeline-with-abi-info fn config abi-info-map))

;; 计算每个寄存器变量的溢出代价
;; cost(v) = Σ (每个 use/def 点所在 block 的 10^loop_depth)
;; 返回 reg-om[reg-id -> number]
(define (compute-spill-cost-map fn)
  (define depths (compute-loop-depths fn))
  (define cost-map (make-hash))

  (for ([kv (in-intmap-pairs (asm-function-blocks fn))])
    (define bb-id-val (car kv))
    (define block (cdr kv))
    (define depth (get-loop-depth depths bb-id-val))
    (define weight (expt 10 depth))

    (for ([ins (in-pvector (basic-block-instructions block))])
      (when (ast-ins? ins)
        (define use-def (extract-use-def ins))
        ;; 为每个 def 和 use 的寄存器累加代价
        (for ([ref (in-list (append (use-def-flat-defs use-def)
                                    (use-def-flat-uses use-def)))])
          (define rid (reg-ref->reg-id ref))
          (when (reg-id-virtual? rid)
            (hash-set! cost-map rid
                       (+ (hash-ref cost-map rid 0) weight)))))))

  ;; 转换为 reg-om
  (for/fold ([m reg-om-empty])
            ([(rid cost) (in-hash cost-map)])
    (reg-om-set m rid cost)))

;; ------------------------------------------------------------
;; 以下由 pipeline/component/pipeline.rkt 移来的纯定义 (评审 3 S-5 规则; 合并 v9.3-dev 时)
(provide run-pipeline)

;; 经当前系统的实现 (run-pipeline-with-abi-info 是接口的转发函数, 测试与基准用)
(define (run-pipeline fn [config default-pipeline-config])
  (run-pipeline-with-abi-info fn config #f))
