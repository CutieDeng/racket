#lang racket/base

;; racket/intset — 大端 Patricia trie 整数集合, hash-consing, 节点即 intset (无 wrapper)
;;
;; 每节点缓存 Merkle 结构 hash 与内插表用的编号; 所有节点经线程安全、可缩容弱内插表构造 (mk-tip/mk-bin),
;; 结构相等的节点复用同一对象。Patricia canonical (同集合同树形) + 内插 (同树形同对象) ⟹
;; **同一集合恒为同一节点对象** ⟹ Patricia 节点自身就是公开的 intset (无外层
;; wrapper): eq? ⟺ 相同集合 (零额外表), equal? = eq?, hasheq 亦 O(1) 可作 memo 键。
;; 任何子树都是合法 intset (它确实表示一个集合)。
;;
;; 选型边界 (2026-08-08 实测, bit-exact 对拍): intset 适合 *稀疏 / 大* id 空间 +
;; *以集合为 memo 键*。稠密小 id (寄存器/vreg) 用 racket/intbits (位集), 别用 intset:
;;   - 稠密 liveness 不动点: intbits 快 intset 24~55x (位运算 vs trie+内插);
;;   - 稀疏大 id 不动点: intset 快 intbits ~7x (intbits 退化为巨 bignum);
;;   - 集合作 hasheq memo 键 (GVN/状态去重/分析缓存): intset 快 intbits 22~38x
;;     (hash-cons ⟹ eq? O(1) vs equal-hash O(bits))——此为 intset 的杀手锏场景。

(require "private/patricia-bits.rkt"
         "private/weak-intern-table.rkt")

(provide intset intset? intset-empty intset-empty?
         intset-member? intset-add intset-remove
         intset-union intset-intersect intset-difference intset-union*
         intset-subset? intset-count intset-min intset-max
         intset->list list->intset in-intset intset-foldr intset-foldl
         for/intset for*/intset
         intset-intern-count)

;; ---- Merkle hash (折叠全位宽, 避免 30 位截断碰撞) ----
(define HMASK #x3FFFFFFF)

(define (fold30 h)
  (let* ([h (bitwise-xor h (arithmetic-shift h -30))]
         [h (bitwise-xor h (arithmetic-shift h -15))])
    (bitwise-and h HMASK)))

(define (int-hash x)
  (if (fixnum? x)
      (fold30 x)
      (fold30 (equal-hash-code x))))

(define (mix h x)
  (bitwise-and (+ (* h 31) x) HMASK))

(define (tip-hash k)
  (mix (mix 17 1) (int-hash k)))

(define (bin-hash p m lh rh)
  (mix (mix (mix (mix (mix 17 2) (int-hash p))
                 (fold30 (integer-length m)))
            lh)
       rh))

;; ---- 节点 = 公开 intset 类型 (property 挂节点本身, #:authentic 防代理破坏 eq?) ----
(define (node-write s port _mode)
  (fprintf port "#<intset:~a>" (tree->list s)))

(define (node-hash1 s _rec)
  (node-alw-hash s))

(define node-equal+hash
  (list (lambda (a b _rec) (eq? a b))
        node-hash1
        node-hash1))

(define (node-seq s)
  (in-intset s))

(struct pt-nil ()
  #:authentic
  #:property prop:equal+hash node-equal+hash
  #:property prop:custom-write node-write
  #:property prop:sequence node-seq)

;; codes 的低 30 位是结构 hash (equal-hash-code 的结果, 只取决于集合内容), 以上各位是
;; 节点编号 (不对外可见): 叶节点为键的桶 hash, 内部节点为创建时的序号。合在一个字段里,
;; 节点不变大。
(struct pt-tip (key codes)
  #:authentic
  #:property prop:equal+hash node-equal+hash
  #:property prop:custom-write node-write
  #:property prop:sequence node-seq)

(struct pt-bin (prefix mask left right codes)
  #:authentic
  #:property prop:equal+hash node-equal+hash
  #:property prop:custom-write node-write
  #:property prop:sequence node-seq)

(define the-nil (pt-nil))
(define intset-empty the-nil)

(define (intset? x)
  (or (pt-nil? x) (pt-tip? x) (pt-bin? x)))

(define (node-codes t)
  (cond
    [(pt-bin? t) (pt-bin-codes t)]
    [(pt-tip? t) (pt-tip-codes t)]
    [else 0]))

(define-syntax-rule (codes-hash c) (bitwise-and c HMASK))
(define-syntax-rule (codes-id c) (arithmetic-shift c -30))
(define-syntax-rule (make-codes hash id)
  (bitwise-ior hash (arithmetic-shift id 30)))

(define (node-alw-hash t) (codes-hash (node-codes t)))

;; 供 racket/ipmap 计算以 intset 为值的节点的桶 hash: 不同的集合几乎总是得到不同的编号,
;; 并且不能事先构造相同的。
(module* intern-id #f
  (provide intset-intern-id)
  (define (intset-intern-id s) (codes-id (node-codes s))))

;; ---- 弱内插表 (private/weak-intern-table.rkt) ----
;; 渐进式重散列: 每次内插在一个原子区内完成, 顺带迁移固定数目的旧桶; 线程在任何
;; 时刻被 kill、suspend 或 break 都不会让表停在需要它本人完成的状态。
;; 桶 hash 由键 (叶) 或两个子节点的编号 (内部节点; 前缀与分支位由子节点决定) 算出,
;; 不用公开的结构 hash: 后者相同的键可以成批构造。
(define-syntax-rule (children-intern-hash lc rc)
  (intern-hash-pair (codes-id lc) (codes-id rc)))

(define (node-intern-hash t)
  (if (pt-bin? t)
      (children-intern-hash (node-codes (pt-bin-left t)) (node-codes (pt-bin-right t)))
      (codes-id (pt-tip-codes t))))

(define the-table (make-weak-intern-table node-intern-hash))

(define (mk-tip k)
  (define h (intern-hash-key k))
  (intern-fast the-table h (n)
               (and (pt-tip? n) (= (pt-tip-key n) k))
               (pt-tip k (make-codes (tip-hash k) h))))

(define (mk-bin p m l r)
  (define lc (node-codes l))
  (define rc (node-codes r))
  (define h (children-intern-hash lc rc))
  (intern-fast the-table h (n)
               (and (pt-bin? n)
                    (= (pt-bin-prefix n) p)
                    (= (pt-bin-mask n) m)
                    (eq? (pt-bin-left n) l)
                    (eq? (pt-bin-right n) r))
               (pt-bin p m l r
                       (make-codes (bin-hash p m (codes-hash lc) (codes-hash rc))
                                   (intern-next-id! the-table)))))

;; 完成一次完整迁移 (清除已死节点) 并返回存活节点数; 耗时 O(表大小), 但每个
;; 原子区只做固定量的工作。
(define (intset-intern-count)
  (intern-live-count the-table))

;; ---- 参数校验 ----
(define (check-intset who s)
  (unless (intset? s)
    (raise-argument-error who "intset?" s)))

(define (check-key who k)
  (unless (exact-nonnegative-integer? k)
    (raise-argument-error who "exact-nonnegative-integer?" k)))

(define (check-proc2 who f)
  (unless (and (procedure? f) (procedure-arity-includes? f 2))
    (raise-argument-error who "(procedure-arity-includes/c 2)" f)))

;; ---- 内部树运算 (入口已校验容器与键) ----
(define (join p1 t1 p2 t2)
  (define m (branch-mask p1 p2))
  (if (zero-bit? p1 m)
      (mk-bin (mask-of p1 m) m t1 t2)
      (mk-bin (mask-of p1 m) m t2 t1)))

(define (bin* p m l r)
  (cond
    [(pt-nil? l) r]
    [(pt-nil? r) l]
    [else (mk-bin p m l r)]))

(define (tree-member? s k)
  (let loop ([t s])
    (cond
      [(pt-bin? t)
       (and (match-prefix? k (pt-bin-prefix t) (pt-bin-mask t))
            (loop (if (zero-bit? k (pt-bin-mask t))
                      (pt-bin-left t)
                      (pt-bin-right t))))]
      [(pt-tip? t) (= (pt-tip-key t) k)]
      [else #f])))

(define (tree-add s k)
  (let ins ([t s])
    (cond
      [(pt-bin? t)
       (define p (pt-bin-prefix t))
       (define m (pt-bin-mask t))
       (cond
         [(not (match-prefix? k p m))
          (join k (mk-tip k) p t)]
         [(zero-bit? k m)
          (define l (pt-bin-left t))
          (define l* (ins l))
          (if (eq? l l*) t (mk-bin p m l* (pt-bin-right t)))]
         [else
          (define r (pt-bin-right t))
          (define r* (ins r))
          (if (eq? r r*) t (mk-bin p m (pt-bin-left t) r*))])]
      [(pt-tip? t)
       (define tk (pt-tip-key t))
       (if (= tk k) t (join k (mk-tip k) tk t))]
      [else (mk-tip k)])))

(define (tree-remove s k)
  (let del ([t s])
    (cond
      [(pt-bin? t)
       (define p (pt-bin-prefix t))
       (define m (pt-bin-mask t))
       (cond
         [(not (match-prefix? k p m)) t]
         [(zero-bit? k m)
          (define l (pt-bin-left t))
          (define l* (del l))
          (if (eq? l l*) t (bin* p m l* (pt-bin-right t)))]
         [else
          (define r (pt-bin-right t))
          (define r* (del r))
          (if (eq? r r*) t (bin* p m (pt-bin-left t) r*))])]
      [(pt-tip? t)
       (if (= (pt-tip-key t) k) the-nil t)]
      [else t])))

(define (tree-union s t)
  (cond
    [(eq? s t) s]
    [(pt-nil? s) t]
    [(pt-nil? t) s]
    [(pt-tip? s) (tree-add t (pt-tip-key s))]
    [(pt-tip? t) (tree-add s (pt-tip-key t))]
    [else
     (define p1 (pt-bin-prefix s))
     (define m1 (pt-bin-mask s))
     (define l1 (pt-bin-left s))
     (define r1 (pt-bin-right s))
     (define p2 (pt-bin-prefix t))
     (define m2 (pt-bin-mask t))
     (define l2 (pt-bin-left t))
     (define r2 (pt-bin-right t))
     (cond
       [(and (= m1 m2) (= p1 p2))
        (mk-bin p1 m1 (tree-union l1 l2) (tree-union r1 r2))]
       [(and (shorter? m1 m2) (match-prefix? p2 p1 m1))
        (if (zero-bit? p2 m1)
            (mk-bin p1 m1 (tree-union l1 t) r1)
            (mk-bin p1 m1 l1 (tree-union r1 t)))]
       [(and (shorter? m2 m1) (match-prefix? p1 p2 m2))
        (if (zero-bit? p1 m2)
            (mk-bin p2 m2 (tree-union s l2) r2)
            (mk-bin p2 m2 l2 (tree-union s r2)))]
       [else (join p1 s p2 t)])]))

(define (tree-intersect s t)
  (cond
    [(eq? s t) s]
    [(or (pt-nil? s) (pt-nil? t)) the-nil]
    [(pt-tip? s) (if (tree-member? t (pt-tip-key s)) s the-nil)]
    [(pt-tip? t) (if (tree-member? s (pt-tip-key t)) t the-nil)]
    [else
     (define p1 (pt-bin-prefix s))
     (define m1 (pt-bin-mask s))
     (define l1 (pt-bin-left s))
     (define r1 (pt-bin-right s))
     (define p2 (pt-bin-prefix t))
     (define m2 (pt-bin-mask t))
     (define l2 (pt-bin-left t))
     (define r2 (pt-bin-right t))
     (cond
       [(and (= m1 m2) (= p1 p2))
        (bin* p1 m1 (tree-intersect l1 l2) (tree-intersect r1 r2))]
       [(and (shorter? m1 m2) (match-prefix? p2 p1 m1))
        (tree-intersect (if (zero-bit? p2 m1) l1 r1) t)]
       [(and (shorter? m2 m1) (match-prefix? p1 p2 m2))
        (tree-intersect s (if (zero-bit? p1 m2) l2 r2))]
       [else the-nil])]))

(define (tree-difference s t)
  (cond
    [(eq? s t) the-nil]
    [(pt-nil? s) the-nil]
    [(pt-nil? t) s]
    [(pt-tip? s) (if (tree-member? t (pt-tip-key s)) the-nil s)]
    [(pt-tip? t) (tree-remove s (pt-tip-key t))]
    [else
     (define p1 (pt-bin-prefix s))
     (define m1 (pt-bin-mask s))
     (define l1 (pt-bin-left s))
     (define r1 (pt-bin-right s))
     (define p2 (pt-bin-prefix t))
     (define m2 (pt-bin-mask t))
     (define l2 (pt-bin-left t))
     (define r2 (pt-bin-right t))
     (cond
       [(and (= m1 m2) (= p1 p2))
        (bin* p1 m1 (tree-difference l1 l2) (tree-difference r1 r2))]
       [(and (shorter? m1 m2) (match-prefix? p2 p1 m1))
        (if (zero-bit? p2 m1)
            (bin* p1 m1 (tree-difference l1 t) r1)
            (bin* p1 m1 l1 (tree-difference r1 t)))]
       [(and (shorter? m2 m1) (match-prefix? p1 p2 m2))
        (tree-difference s (if (zero-bit? p1 m2) l2 r2))]
       [else s])]))

(define (tree-subset? s t)
  (cond
    [(eq? s t) #t]
    [(pt-nil? s) #t]
    [(pt-nil? t) #f]
    [(pt-tip? s) (tree-member? t (pt-tip-key s))]
    [(pt-tip? t) #f]
    [else
     (define p1 (pt-bin-prefix s))
     (define m1 (pt-bin-mask s))
     (define l1 (pt-bin-left s))
     (define r1 (pt-bin-right s))
     (define p2 (pt-bin-prefix t))
     (define m2 (pt-bin-mask t))
     (define l2 (pt-bin-left t))
     (define r2 (pt-bin-right t))
     (cond
       [(and (= m1 m2) (= p1 p2))
        (and (tree-subset? l1 l2) (tree-subset? r1 r2))]
       [(and (shorter? m2 m1) (match-prefix? p1 p2 m2))
        (if (zero-bit? p1 m2)
            (tree-subset? s l2)
            (tree-subset? s r2))]
       [else #f])]))

(define (tree-foldr s f init)
  (let loop ([t s] [acc init])
    (cond
      [(pt-bin? t) (loop (pt-bin-left t) (loop (pt-bin-right t) acc))]
      [(pt-tip? t) (f (pt-tip-key t) acc)]
      [else acc])))

(define (tree-foldl s f init)
  (let loop ([t s] [acc init])
    (cond
      [(pt-bin? t) (loop (pt-bin-right t) (loop (pt-bin-left t) acc))]
      [(pt-tip? t) (f (pt-tip-key t) acc)]
      [else acc])))

(define (tree->list s)
  (tree-foldr s cons '()))

;; ---- 公开 API ----
(define (intset-member? s k)
  (check-intset 'intset-member? s)
  (check-key 'intset-member? k)
  (tree-member? s k))

(define (intset-add s k)
  (check-intset 'intset-add s)
  (check-key 'intset-add k)
  (tree-add s k))

(define (intset-remove s k)
  (check-intset 'intset-remove s)
  (check-key 'intset-remove k)
  (tree-remove s k))

(define (intset-union s t)
  (check-intset 'intset-union s)
  (check-intset 'intset-union t)
  (tree-union s t))

(define (intset-intersect s t)
  (check-intset 'intset-intersect s)
  (check-intset 'intset-intersect t)
  (tree-intersect s t))

(define (intset-difference s t)
  (check-intset 'intset-difference s)
  (check-intset 'intset-difference t)
  (tree-difference s t))

(define (intset-subset? s t)
  (check-intset 'intset-subset? s)
  (check-intset 'intset-subset? t)
  (tree-subset? s t))

(define (intset-empty? s)
  (check-intset 'intset-empty? s)
  (pt-nil? s))

(define (intset-count s)
  (check-intset 'intset-count s)
  (let loop ([t s] [acc 0])
    (cond
      [(pt-bin? t) (loop (pt-bin-left t) (loop (pt-bin-right t) acc))]
      [(pt-tip? t) (add1 acc)]
      [else acc])))

(define (intset-foldr s f init)
  (check-intset 'intset-foldr s)
  (check-proc2 'intset-foldr f)
  (tree-foldr s f init))

(define (intset-foldl s f init)
  (check-intset 'intset-foldl s)
  (check-proc2 'intset-foldl f)
  (tree-foldl s f init))

(define (intset-min s)
  (check-intset 'intset-min s)
  (let loop ([t s])
    (cond
      [(pt-bin? t) (loop (pt-bin-left t))]
      [(pt-tip? t) (pt-tip-key t)]
      [else #f])))

(define (intset-max s)
  (check-intset 'intset-max s)
  (let loop ([t s])
    (cond
      [(pt-bin? t) (loop (pt-bin-right t))]
      [(pt-tip? t) (pt-tip-key t)]
      [else #f])))

(define (intset->list s)
  (check-intset 'intset->list s)
  (tree->list s))

(define (in-intset s)
  (check-intset 'in-intset s)
  (make-do-sequence
   (lambda ()
     (values car cdr (tree->list s) pair? #f #f))))

;; ---- 构造糖 / 推导式 ----
(define (list->intset ks)
  (unless (list? ks)
    (raise-argument-error 'list->intset "list?" ks))
  (for/fold ([s intset-empty]) ([k (in-list ks)])
    (check-key 'list->intset k)
    (tree-add s k)))

(define (intset . ks)
  (for/fold ([s intset-empty]) ([k (in-list ks)])
    (check-key 'intset k)
    (tree-add s k)))

(define (intset-union* . sets)
  (for ([s (in-list sets)])
    (check-intset 'intset-union* s))
  (foldl tree-union intset-empty sets))

(define-syntax-rule (for/intset (clause ...) body ...)
  (for/fold ([s intset-empty]) (clause ...)
    (intset-add s (let () body ...))))

(define-syntax-rule (for*/intset (clause ...) body ...)
  (for*/fold ([s intset-empty]) (clause ...)
    (intset-add s (let () body ...))))
