#lang racket

;; ============================================================
;; pipeline/util/regalloc/remat-split.rkt - 重物化·重载拆分 (预分配 pass)
;; ============================================================
;;
;; 把"在顶部一次性从不变地址装载、随后跨多个调用保持存活"的值
;; (这会强制它进 callee-saved 或溢出) 拆分成"每个使用点各自重载"：
;;   - 该值不再跨调用存活 => 不占 callee-saved、不溢出；
;;   - 基址指针因在各重载点被使用而自然保持存活 (分配器放进 callee-saved)。
;;
;; 这就是编译器的 rematerialization，匹配 clang 从输入结构体按需重读的
;; 策略。对 P-256 point-double：X,Y,Z 从 [in_ptr] 重读，取代跨 7 个域乘
;; 调用的寄存器驻留 (后者只会导致 spill store + reload)。
;;
;; 安全条件：
;;   - 候选 v 恰好一个 def，且 def 是 `ldr v,[base,#imm]` (无回写)；
;;   - base 在整个函数中从不被定义 (函数输入指针，值不变)；
;;   - 装载之后、每个使用之前的任何路径上都不写内存 (memory-stable?; 评审 2 U-9/R-13:
;;     原先不查, ldr x.v, [x.p]; str x.z, [x.p]; bl g; str x.v, ... 重载读到新值)。写内存
;;     的判定见 semantic/util/memory-effects.rkt: store、.save、系统调用, 调用按被调方摘要
;;     (call-contracts 的 memory-writes; 外部与间接调用算写);
;;   - v 跨至少一个调用存活 (否则拆分只是徒增指令)。

(require "../../../parser/util/ast.rkt"
         "../../../semantic/util/control-flow.rkt"
         "../../../semantic/util/prefix.rkt"
         "../../../semantic/util/use-def.rkt"
         (only-in "../../../semantic/util/branch-info.rkt" call-instruction?)
         (only-in "../../../semantic/util/memory-effects.rkt" statement-may-write-memory?)
         (only-in "call-clobbers.rkt" call-contracts-callee-writes?)
         "types.rkt"
         "liveness.rkt"
         racket/pvector
         racket/intmap
         racket/intbits)

(provide split-remat-loads)

;; ast-reg -> 虚拟 reg-id；非虚拟/非寄存器/sp/zr 返回 #f
(define (areg->reg-id r)
  (and (ast-reg? r)
       (let ([rid (ast-reg->reg-id r)])
         (and (reg-id-virtual? rid) rid))))

;; 跨调用存活的虚拟寄存器集合 (reg-om[reg-id -> #t])
(define (regs-live-across-call fn liveness)
  (define index-reg (fn-liveness-index-reg liveness))
  (define reg-index (fn-liveness-reg-index liveness))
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
           (when (call-instruction? ins)
             (for ([idx (in-intbits live)])
               (define r (pvector-ref index-reg idx))
               (when (reg-id-virtual? r)
                 (set-box! result (reg-om-set (unbox result) r #t)))))
           (define live1
             (for/fold ([l live]) ([d (in-list (use-def-flat-defs ud))])
               (define idx (reg-om-ref reg-index (reg-ref->reg-id d) #f))
               (if idx (intbits-clear l idx) l)))
           (for/fold ([l live1]) ([u (in-list (use-def-flat-uses ud))])
             (define idx (reg-om-ref reg-index (reg-ref->reg-id u) #f))
             (if idx (intbits-set l idx) l))]
          [else live]))))
  (unbox result))

;; 主入口
(define (split-remat-loads fn)
  (if (getenv "ASMP_NO_REMAT") fn (split-remat-loads* fn)))

(define (split-remat-loads* fn)
  (define liveness (analyze-liveness fn))
  (define across (regs-live-across-call fn liveness))
  ;; def 统计
  (define def-count (make-hash))    ; reg-id -> 定义次数
  (define def-ins-of (make-hash))   ; reg-id -> 定义指令
  (define defined-set (make-hash))  ; reg-id -> #t (曾被定义)
  (fn-for-each-block fn
    (lambda (block)
      (for ([ins (in-pvector (basic-block-instructions block))])
        (when (ast-ins? ins)
          (for ([d (in-list (use-def-flat-defs (extract-use-def ins)))])
            (define r (reg-ref->reg-id d))
            (hash-set! defined-set r #t)
            (hash-update! def-count r add1 0)
            (hash-set! def-ins-of r ins))))))
  ;; 不变装载配方：返回 (cons dst-kind mem) 或 #f
  (define (invariant-load-recipe v)
    (define di (hash-ref def-ins-of v #f))
    (and di (= 1 (hash-ref def-count v 0))
         (match di
           [(ast-ins 'ldr _ (list dst (and mem (ast-mem base offset idx-mode _ _ _))) _)
            (and (ast-reg? dst)
                 (equal? (areg->reg-id dst) v)
                 (eq? idx-mode 'offset)
                 (ast-reg? base)
                 (let ([bid (areg->reg-id base)])
                   ;; base 值不变：至多一个 def (0=函数输入寄存器；
                   ;; 1=参数装载 mov base,argreg，位于入口、支配所有重载点)。
                   ;; def-count<=1 保证全函数无重定义。
                   (and bid (<= (hash-ref def-count bid 0) 1)))
                 (or (not offset) (ast-imm? offset))
                 (cons (ast-reg-kind dst) mem))]
           [_ #f])))
  ;; 候选来源：跨调用存活的虚拟 gpr
  (define contracts (fn-get-info fn 'call-contracts #f))
  (define (callee-writes? name) (call-contracts-callee-writes? contracts name))
  (define recipe (make-hash))       ; v -> (cons kind mem)
  (define remove-def (make-hasheq)) ; def 指令 -> #t
  (for ([kv (in-reg-om across)])
    (define v (car kv))
    (when (and (reg-id-virtual? v) (eq? (reg-id-class v) 'gpr))
      (define r (invariant-load-recipe v))
      (when (and r (memory-stable? fn (hash-ref def-ins-of v) v callee-writes?))
        (hash-set! recipe v r)
        (hash-set! remove-def (hash-ref def-ins-of v) #t))))
  (if (zero? (hash-count recipe))
      fn
      (transform-fn fn recipe remove-def)))

;; 装载 def-ins (定义 v) 之后、v 的每个使用之前, 任何路径上都不写内存。前向数据流, 每块
;; 入口状态: 'out (还没经过装载)、'clean、'dirty (经过装载之后写过内存); 汇合取最坏。
;; 循环里重新经过装载回到 'clean (原程序在那里重新装载)
(define (memory-stable? fn def-ins v callee-writes?)
  (define (join a b)
    (cond [(or (eq? a 'dirty) (eq? b 'dirty)) 'dirty]
          [(or (eq? a 'clean) (eq? b 'clean)) 'clean]
          [else 'out]))
  (define (step state st)
    (cond
      [(eq? st def-ins) 'clean]
      [(and (not (eq? state 'out)) (statement-may-write-memory? st callee-writes?)) 'dirty]
      [else state]))
  (define (block-out in block)
    (for/fold ([s in]) ([st (in-pvector (basic-block-instructions block))]) (step s st)))
  (define blocks (for/list ([kv (in-intmap-pairs (asm-function-blocks fn))]) (cdr kv)))
  (define in-states
    (let loop ([ins (for/hash ([b (in-list blocks)]) (values (bb-id-val (basic-block-id b)) 'out))])
      (define outs (for/hash ([b (in-list blocks)])
                     (values (bb-id-val (basic-block-id b)) (block-out (hash-ref ins (bb-id-val (basic-block-id b))) b))))
      (define next
        (for/hash ([b (in-list blocks)])
          (define preds (fn-predecessors fn (basic-block-id b)))
          (values (bb-id-val (basic-block-id b))
                  (for/fold ([s 'out]) ([p (in-list preds)] #:when p)
                    (join s (hash-ref outs (if (bb-id? p) (bb-id-val p) p) 'out))))))
      (if (equal? next ins) ins (loop next))))
  (define (uses-v? st)
    (and (ast-ins? st)
         (for/or ([u (in-list (use-def-flat-uses (extract-use-def st)))])
           (equal? (reg-ref->reg-id u) v))))
  (for/and ([b (in-list blocks)])
    (let loop ([s (hash-ref in-states (bb-id-val (basic-block-id b)))]
               [sts (pvector->list (basic-block-instructions b))])
      (cond
        [(null? sts) #t]
        [(and (eq? s 'dirty) (uses-v? (car sts))) #f]
        [else (loop (step s (car sts)) (cdr sts))]))))

(define (transform-fn fn recipe remove-def)
  (define counter (box 0))
  (define (fresh-sym v)
    (define k (unbox counter))
    (set-box! counter (add1 k))
    (string->symbol (format "~a$rs~a" (reg-id-id v) k)))
  (define new-blocks
    (for/fold ([blocks (asm-function-blocks fn)])
              ([kv (in-intmap-pairs (asm-function-blocks fn))])
      (define bb-key (car kv))
      (define block (cdr kv))
      (intmap-set blocks bb-key
                       (transform-block block recipe remove-def fresh-sym))))
  (struct-copy asm-function fn [blocks new-blocks]))

;; 前缀 (movprfx、MOPS 序言/主体) 与下一条之间不插重载 (评审 2 U-7、U-14): 前缀先留着 (held,
;; 逆序; MOPS 三条连成链), 下一条的重载插在它们前面
(define (transform-block block recipe remove-def fresh-sym)
  (define-values (new-instrs held)
    (for/fold ([acc (pvector-empty)] [held '()])
              ([ins (in-pvector (basic-block-instructions block))])
      (define (emit a x) (pvector-cons-right a x))
      (define (flush a) (for/fold ([a a]) ([h (in-list (reverse held))]) (emit a h)))
      (cond
        [(hash-ref remove-def ins #f) (values acc held)]   ; 删除原始一次性装载
        [(prefix-instruction? ins) (values acc (cons ins held))]
        [(ast-ins? ins)
         (define ud (extract-use-def ins))
         (define used-cands
           (remove-duplicates
            (for/list ([u (in-list (use-def-flat-uses ud))]
                       #:when (hash-ref recipe (reg-ref->reg-id u) #f))
              (reg-ref->reg-id u))))
         (cond
           [(null? used-cands) (values (emit (flush acc) ins) '())]
           [else
            (define sym-map (make-hash))  ; 旧符号 -> 新符号
            (define acc1
              (for/fold ([a acc]) ([v (in-list used-cands)])
                (define kind+mem (hash-ref recipe v))
                (define kind (car kind+mem))
                (define mem (cdr kind+mem))
                (define nsym (fresh-sym v))
                (hash-set! sym-map (reg-id-id v) nsym)
                (pvector-cons-right a
                  (ast-ins 'ldr #f
                           (list (ast-reg kind nsym #f #f #f #f (ast-srcloc ins))
                                 mem)
                           (ast-srcloc ins)))))
            (values (emit (flush acc1) (subst-ins-ids ins sym-map)) '())])]
        [else (values (emit (flush acc) ins) '())])))
  (struct-copy basic-block block
               [instructions (for/fold ([a new-instrs]) ([h (in-list (reverse held))]) (pvector-cons-right a h))]))

;; 把指令中 id 属于 sym-map 的 ast-reg 替换为新符号 (仅使用位置；
;; 候选的唯一 def 已删除，故其余出现都是使用)
(define (subst-ins-ids ins sym-map)
  (match ins
    [(ast-ins mnem suffix operands loc)
     (ast-ins mnem suffix (map (lambda (op) (subst-op-ids op sym-map)) operands) loc)]
    [_ ins]))

(define (subst-op-ids op sym-map)
  (match op
    [(ast-reg kind id gs idx el pm loc)
     (define n (and (symbol? id) (hash-ref sym-map id #f)))
     (if n (ast-reg kind n gs idx el pm loc) op)]
    [(ast-mem base offset im sh ex loc)
     (ast-mem (subst-op-ids base sym-map)
              (and offset (subst-op-ids offset sym-map))
              im sh ex loc)]
    [(ast-reglist regs loc)
     (ast-reglist (map (lambda (r) (subst-op-ids r sym-map)) regs) loc)]
    [_ op]))
