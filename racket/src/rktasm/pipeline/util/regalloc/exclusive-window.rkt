#lang racket

;; ============================================================
;; pipeline/regalloc/exclusive-window.rkt - LDXR..STXR 独占窗口 (纯)
;; ============================================================
;;
;; ARM ARM B2.9.5: 独占加载与配对的独占存储之间有显式访存时, 不保证 LL/SC 循环能
;; 前进 (访存可能清掉独占监视器, 如溢出槽与独占地址同在一个保留粒度里)。寄存器
;; 分配不得往窗口里放溢出的装载/存回。
;;
;; 窗口按指令之间的位置 (gap) 算: 基本块的 n 条指令有 n+1 个位置, 位置 i 在指令 i
;; 之前。位置 p 在窗口内, 当且仅当
;;   F(p): 某条路径从独占加载到 p, 中间没有独占存储与 CLREX;
;;   B(p): 某条路径从 p 到独占存储, 中间没有独占加载与 CLREX。
;; 两者都是 CFG 上的单调数据流 (F 前向、B 后向), 不动点求解。独占加载/存储按编码
;; 的效果 (effects-exclusive?, 与调度器相同); 没有编码匹配时按助记符。

(require "../../../semantic/util/control-flow.rkt"
         "../../../semantic/util/use-def.rkt"
         "../../../parser/util/ast.rkt"
         (only-in "../../../grammar/util/use-def.rkt" instruction-effects/cached)
         (only-in "../../../grammar/util/effects.rkt" effects-exclusive? effects-memory)
         "types.rkt"
         racket/pvector
         racket/intmap)

(provide exclusive-access
         window-unspillable
         window-memory-accesses)

;; 'load | 'store (独占加载/存储) | #f
;; 不是指令 (save!/load! 一类指示、.call) 时 #f: 干涉图对每条语句都问 (interference.rkt)
(define (exclusive-access ins)
  (define eff (and (ast-ins? ins) (instruction-effects/cached ins)))
  (cond
    [(not (ast-ins? ins)) #f]
    [eff (and (effects-exclusive? eff)
              (memq (effects-memory eff) '(load store))
              (effects-memory eff))]
    [(memq (ast-ins-mnemonic ins) '(ldxr ldaxr ldxrb ldxrh ldaxrb ldaxrh ldxp ldaxp)) 'load]
    [(memq (ast-ins-mnemonic ins) '(stxr stlxr stxrb stxrh stlxrb stlxrh stxp stlxp)) 'store]
    [else #f]))

(define (window-kind ins)
  (cond
    [(not (ast-ins? ins)) #f]
    [(eq? (ast-ins-mnemonic ins) 'clrex) 'clear]
    [else (exclusive-access ins)]))

;; hash[块键 -> (vectorof boolean)]: 各位置是否在窗口内; 没有独占加载时为空表
(define (window-gaps fn)
  (define kinds
    (for/hash ([kv (in-intmap-pairs (asm-function-blocks fn))])
      (values (car kv)
              (for/vector ([ins (in-pvector (basic-block-instructions (cdr kv)))])
                (window-kind ins)))))
  (cond
    [(not (for*/or ([ks (in-hash-values kinds)] [k (in-vector ks)]) (eq? k 'load)))
     (hash)]
    [else
     (define (forward f ks)
       (for/fold ([gaps (list f)] #:result (list->vector (reverse gaps)))
                 ([k (in-vector ks)])
         (cons (case k [(load) #t] [(store clear) #f] [else (car gaps)]) gaps)))
     (define (backward b ks)
       (for/fold ([gaps (list b)] #:result (list->vector gaps))
                 ([k (in-list (reverse (vector->list ks)))])
         (cons (case k [(store) #t] [(load clear) #f] [else (car gaps)]) gaps)))
     (define (key b) (if (bb-id? b) (bb-id-val b) b))
     ;; F 在块入口、B 在块出口的值, 迭代到不动点
     (define-values (f-in b-out)
       (let loop ([f-in (hash)] [b-out (hash)])
         (define f-in*
           (for/hash ([k (in-hash-keys kinds)])
             (values k (for/or ([p (in-list (fn-predecessors fn k))])
                         (define pk (key p))
                         (define v (forward (hash-ref f-in pk #f) (hash-ref kinds pk)))
                         (vector-ref v (sub1 (vector-length v)))))))
         (define b-out*
           (for/hash ([k (in-hash-keys kinds)])
             (values k (for/or ([s (in-list (fn-successors fn k))])
                         (define sk (key s))
                         (vector-ref (backward (hash-ref b-out sk #f) (hash-ref kinds sk)) 0)))))
         (if (and (equal? f-in f-in*) (equal? b-out b-out*))
             (values f-in b-out)
             (loop f-in* b-out*))))
     (for/hash ([(k ks) (in-hash kinds)])
       (define fv (forward (hash-ref f-in k #f) ks))
       (define bv (backward (hash-ref b-out k #f) ks))
       (values k (for/vector ([f (in-vector fv)] [b (in-vector bv)]) (and f b))))]))

;; 溢出会把访存放进窗口的虚拟寄存器: 在窗口内的位置之前被读 (装载放在那里) 或
;; 之后被写 (存回放在那里)。只跨过窗口、窗口里不出现的不在其中 (它的溢出代码都在
;; 窗口外)。返回 reg-om[reg-id -> 原因]
(define (window-unspillable fn)
  (define gaps (window-gaps fn))
  (for*/fold ([m reg-om-empty])
             ([(k gv) (in-hash gaps)]
              [(ins i) (in-indexed (basic-block-instructions (fn-get-block fn k)))]
              #:when (ast-ins? ins))
    (define ud (extract-use-def ins))
    (define (mark m refs)
      (for/fold ([m m]) ([ref (in-list refs)])
        (define r (reg-ref->reg-id ref))
        (if (reg-id-virtual? r)
            (reg-om-set m r (format "它在独占窗口内被引用 (~a), 溢出会把访存放进 LDXR..STXR 之间"
                                    (ast->string ins)))
            m)))
    (let* ([m (if (vector-ref gv i) (mark m (use-def-flat-uses ud)) m)]
           [m (if (vector-ref gv (add1 i)) (mark m (use-def-flat-defs ud)) m)])
      m)))

;; 窗口内 (前后位置都在窗口内) 的显式访存条数, 独占加载/存储本身不计
(define (window-memory-accesses fn)
  (define gaps (window-gaps fn))
  (for*/sum ([(k gv) (in-hash gaps)]
             [(ins i) (in-indexed (basic-block-instructions (fn-get-block fn k)))]
             #:when (and (ast-ins? ins)
                         (vector-ref gv i)
                         (vector-ref gv (add1 i))
                         (not (exclusive-access ins))
                         (memory-access? ins)))
    1))

(define (memory-access? ins)
  (define eff (instruction-effects/cached ins))
  (if eff
      (not (eq? (effects-memory eff) 'none))
      (use-def-has-memory? (extract-use-def ins))))
