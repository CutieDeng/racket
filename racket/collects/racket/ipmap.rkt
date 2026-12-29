#lang racket/base

;; racket/ipmap — 大端 Patricia trie 整数→值 映射, hash-consing, 节点即 ipmap (无 wrapper)
;;
;; racket/intset 的映射版 (键 exact-nonnegative-integer, 值任意)。与 racket/intmap
;; (BST) 共存: 提供 O(n+m) 结构化合并 + hash-consing 跨树去重。
;;
;; 值内插与值的身份 (叶节点怎样共用只由键与值决定, 与表中还有哪些节点无关):
;; - 小的纯数据按内容共用叶节点: 数、字符、驻留符号等, 以及由它们经不可变的字符串、
;;   字节串、pair、向量、box 组成的值, 总量不超过 CONTENT-LIMIT。两个内容相同的这种值
;;   只有用 eq? 才能区分, 取回的可能是另一处存入的那一份。
;; - 其他值 (含 chaperone/impersonator、可变对象、结构体实例、过程、大的数据等) 只按
;;   身份 (eqv?) 共用, ipmap-ref 取回的就是存入的那个对象, 绝不换成另一个
;;   equal-always? 的对象。
;; - 因此值都是小的纯数据的相同映射是同一 eq? 节点 (跨树去重)。这种共用是优化而不是
;;   相等性的依据。键相同且值 eqv? 的叶节点总是同一个。
;; - 相等性与哈希 (二元 prop:equal+hash 新协议):
;;   * equal-always? 模式: eq? 命中为真, 缓存的 alw-hash 不同为假; 否则按结构比较。
;;   * equal? 模式: eq? 命中为真, 两侧均为纯不可变子树且缓存的 eq-hash 不同为假; 否则
;;     按结构比较 (主/副哈希均保持严格一致)。
;; - 并发与内存管理: 原子区外执行 hash 回调 (重入 ipmap 不死锁),
;;   弱内插表的每次读写在一个工作量有界的原子区内完成; 扩容、缩容与清扫为渐进式
;;   迁移 (见 private/weak-intern-table.rkt), 由 GC 哨兵、幸存样本与摊还计数触发。

(require "private/patricia-bits.rkt"
         racket/intset
         (submod racket/intset intern-id)
         (only-in '#%kernel symbol->immutable-string keyword->immutable-string)
         "private/weak-intern-table.rkt")

(provide ipmap ipmap? ipmap-empty ipmap-empty?
         ipmap-ref ipmap-has-key?
         ipmap-set ipmap-set/absent ipmap-remove ipmap-update
         ipmap-count
         ipmap-union ipmap-union-with ipmap-union*
         ipmap-intersect ipmap-intersect-with
         ipmap-difference
         ipmap-map-values ipmap-filter
         ipmap-min-entry ipmap-max-entry
         ipmap-keys ipmap-values ipmap->list list->ipmap
         in-ipmap in-ipmap-keys in-ipmap-values
         for/ipmap for*/ipmap
         ipmap-foldr ipmap-intern-count)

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

(define (tip-hash k vh)
  (mix (mix (mix 17 1) (int-hash k)) vh))

(define (bin-hash p m lh rh)
  (mix (mix (mix (mix (mix 17 2) (int-hash p))
                 (fold30 (integer-length m)))
            lh)
       rh))

;; ---- 节点 = 公开 ipmap 类型 ----
(define H1-TRUE (equal-hash-code #t))
(define H1-ZERO (equal-hash-code 0))

(define (node-write m port _mode)
  (fprintf port "#<ipmap:~a>" (tree->list m)))

(define (ipmap-equal-proc a b recur equal-mode?)
  (cond
    [(eq? a b) #t]
    [(not (if equal-mode?
              (let ([ah (node-eq-hash a)]
                    [bh (node-eq-hash b)])
                (or (not ah) (not bh) (eqv? ah bh)))
              (eqv? (node-alw-hash a) (node-alw-hash b))))
     #f]
    [(and (mt-tip? a) (mt-tip? b))
     (and (= (mt-tip-key a) (mt-tip-key b))
          (recur (mt-tip-val a) (mt-tip-val b)))]
    [(and (mt-bin? a) (mt-bin? b))
     (and (= (mt-bin-prefix a) (mt-bin-prefix b))
          (= (mt-bin-mask a) (mt-bin-mask b))
          (ipmap-equal-proc (mt-bin-left a) (mt-bin-left b) recur equal-mode?)
          (ipmap-equal-proc (mt-bin-right a) (mt-bin-right b) recur equal-mode?))]
    [else #f]))

(define (dynamic-equal-hash t recur primary?)
  (cond
    [(mt-bin? t)
     (define l (mt-bin-left t))
     (define r (mt-bin-right t))
     (bin-hash (mt-bin-prefix t)
               (mt-bin-mask t)
               (or (and primary? (node-eq-hash l))
                   (dynamic-equal-hash l recur primary?))
               (or (and primary? (node-eq-hash r))
                   (dynamic-equal-hash r recur primary?)))]
    [(mt-tip? t)
     (tip-hash (mt-tip-key t) (fold30 (recur (mt-tip-val t))))]
    [else 0]))

(define (ipmap-hash-proc t recur equal-mode?)
  (cond
    [(not equal-mode?) (node-alw-hash t)]
    [else
     (define primary?
       (and (= (recur #t) H1-TRUE)
            (= (recur 0) H1-ZERO)))
     (or (and primary? (node-eq-hash t))
         (dynamic-equal-hash t recur primary?))]))

(define ipmap-equal+hash
  (list ipmap-equal-proc ipmap-hash-proc))

(struct mt-nil ()
  #:authentic
  #:property prop:equal+hash ipmap-equal+hash
  #:property prop:custom-write node-write)

;; 小的纯数据之外的值, 键与 alw-hash 相同的叶节点超出 CROWD-LIMIT 个后的登记处 (见
;; mk-identity-tip)。ids: 值 -> 编号, 弱引用值。
(struct mt-crowd (key alw-hash ids codes)
  #:authentic)

;; codes 的低 30 位是创建时的编号, 供父节点求桶 hash; 以上各位是节点自己的桶 hash。
(struct mt-tip (key val alw-hash eq-hash codes)
  #:authentic
  #:property prop:equal+hash ipmap-equal+hash
  #:property prop:custom-write node-write)

;; 由 crowd 登记的叶节点; 表只弱引用 crowd, 这里的引用使它与这些节点同寿命。
(struct mt-tip/crowd mt-tip (crowd)
  #:authentic)

(struct mt-bin (prefix mask left right alw-hash eq-hash codes)
  #:authentic
  #:property prop:equal+hash ipmap-equal+hash
  #:property prop:custom-write node-write)

(define the-nil (mt-nil))
(define ipmap-empty the-nil)

(define (ipmap? x)
  (or (mt-nil? x) (mt-tip? x) (mt-bin? x)))

(define (node-alw-hash t)
  (cond
    [(mt-bin? t) (mt-bin-alw-hash t)]
    [(mt-tip? t) (mt-tip-alw-hash t)]
    [else 0]))

(define (node-eq-hash t)
  (cond
    [(mt-bin? t) (mt-bin-eq-hash t)]
    [(mt-tip? t) (mt-tip-eq-hash t)]
    [else 0]))

(define (node-codes t)
  (cond
    [(mt-bin? t) (mt-bin-codes t)]
    [(mt-tip? t) (mt-tip-codes t)]
    [(mt-crowd? t) (mt-crowd-codes t)]
    [else 0]))

(define-syntax-rule (codes-id c) (bitwise-and c HMASK))
(define-syntax-rule (codes-intern-hash c) (arithmetic-shift c -30))
(define-syntax-rule (make-codes intern-hash id)
  (bitwise-ior (arithmetic-shift intern-hash 30) id))

;; 有界深度判定值是否不含任何可变单元或代理, 供 equal? / equal-hash-code O(1) 快路径使用。
(define (deeply-immutable? v fuel)
  (cond
    [(or (number? v) (symbol? v) (boolean? v) (char? v)
         (null? v) (keyword? v) (void? v) (eof-object? v)
         (intset? v))
     #t]
    [(or (and (string? v) (immutable? v))
         (and (bytes? v) (immutable? v)))
     #t]
    [(ipmap? v) (and (node-eq-hash v) #t)]
    [(<= fuel 0) #f]
    [(pair? v)
     (define f* (sub1 fuel))
     (and (deeply-immutable? (car v) f*)
          (deeply-immutable? (cdr v) f*))]
    [(and (vector? v) (immutable? v) (not (impersonator? v)))
     (define len (vector-length v))
     (and (<= len fuel)
          (let loop ([i 0] [f (- fuel len)])
            (or (= i len)
                (and (deeply-immutable? (vector-ref v i) f)
                     (loop (add1 i) f)))))]
    [(and (box? v) (immutable? v) (not (impersonator? v)))
     (deeply-immutable? (unbox v) (sub1 fuel))]
    [else #f]))

;; ---- 弱内插表 (private/weak-intern-table.rkt) ----
;; 渐进式重散列: 每次表操作在一个原子区内完成, 顺带迁移固定数目的旧桶; 线程在
;; 任何时刻被 kill、suspend 或 break 都不会让表停在需要它本人完成的状态。
;; 原子区内只比较整数、eqv? 与总量有界的纯数据; hash 回调在原子区外执行。
;;
;; 桶 hash: 内部节点由两个子节点的编号算出 (前缀与分支位由子节点决定)。叶节点的值是小的
;; 纯数据时由键与值的全部内容算出, 否则由键与 alw-hash 算出; 后一种情形中 alw-hash 相同
;; 的值可以有任意多个, 由 mt-crowd 分散 (见 mk-identity-tip)。
(define the-table
  (make-weak-intern-table
   (lambda (n) (codes-intern-hash (node-codes n)))))

;; 按内容共用的值的总量上限: 每个部分 (数、pair、向量、box 等) 计 1, 字符串、字节串与
;; 符号名按长度、大整数按 29 位段数另计。
(define CONTENT-LIMIT 256)

;; 键 (以 kr 代表) 与 v 的内容的桶 hash; v 不是小的纯数据 (见文件开头) 时为 #f。
;; 输入依次是各部分的类别号、长度与内容, 所以内容不同的值输入不同。不调用用户代码。
(define (content-hash kr v)
  (define acc (intern-hash-step 1 kr))
  (define left CONTENT-LIMIT)
  (define-syntax-rule (add! x) (set! acc (intern-hash-step acc x)))
  (define (spend! n)
    (set! left (- left n))
    (>= left 0))
  (define (add-chars! tag str)
    (define len (string-length str))
    (and (spend! (add1 len))
         (begin
           (add! tag)
           (add! len)
           (for ([c (in-string str)]) (add! (char->integer c)))
           #t)))
  (and (let walk ([v v])
         (cond
           [(number? v)
            (and (spend! (number-size v))
                 (begin
                   (set! acc (number-hash acc v))
                   #t))]
           [(pair? v)
            (and (spend! 1)
                 (begin
                   (add! 8)
                   (walk (car v)))
                 (walk (cdr v)))]
           [(symbol? v)
            ;; 未驻留的符号可以同名, 名字不代表身份
            (and (symbol-interned? v)
                 (add-chars! 9 (symbol->immutable-string v)))]
           [(string? v)
            (and (immutable? v) (add-chars! 10 v))]
           [(keyword? v) (add-chars! 11 (keyword->immutable-string v))]
           [(bytes? v)
            (define len (bytes-length v))
            (and (immutable? v)
                 (spend! (add1 len))
                 (begin
                   (add! 12)
                   (add! len)
                   (for ([b (in-bytes v)]) (add! b))
                   #t))]
           [(vector? v)
            (define len (vector-length v))
            (and (immutable? v)
                 (not (impersonator? v))
                 (spend! 1)
                 (<= len left)
                 (begin
                   (add! 13)
                   (add! len)
                   (for/and ([e (in-vector v)]) (walk e))))]
           [(box? v)
            (and (immutable? v)
                 (not (impersonator? v))
                 (spend! 1)
                 (begin
                   (add! 14)
                   (walk (unbox v))))]
           [else
            (define-values (tag n)
              (cond
                [(null? v) (values 15 0)]
                [(boolean? v) (values 16 (if v 1 0))]
                [(char? v) (values 17 (char->integer v))]
                [(void? v) (values 18 0)]
                [(eof-object? v) (values 19 0)]
                ;; 集合相同即节点相同
                [(intset? v) (values 20 (intset-intern-id v))]
                ;; 只与同一节点相同; 两个节点相同与否由它们各自的值决定
                [(ipmap? v) (values 21 (codes-id (node-codes v)))]
                [else (values #f #f)]))
            (and tag
                 (spend! 1)
                 (begin
                   (add! tag)
                   (add! n)
                   #t))]))
       (intern-hash-finish acc)))

(define (number-size x)
  (cond
    [(fixnum? x) 1]
    [(not (real? x)) (+ 1 (number-size (real-part x)) (number-size (imag-part x)))]
    [(integer? x) (if (exact? x) (quotient (integer-length x) 29) 1)]
    [(exact? x) (+ 1 (number-size (numerator x)) (number-size (denominator x)))]
    [else 1]))

;; eqv? 的数得到相同的结果。
(define (number-hash acc x)
  (define-syntax-rule (add tag n)
    (intern-hash-step (intern-hash-step acc tag) (nat-residue n)))
  (cond
    [(not (real? x))
     (number-hash (number-hash (intern-hash-step acc 7) (real-part x)) (imag-part x))]
    [(exact? x)
     (define n (numerator x))
     (define d (denominator x))
     (cond
       [(not (eqv? d 1)) (number-hash (intern-hash-step (intern-hash-step acc 2) (nat-residue d)) n)]
       [(negative? n) (add 1 (- n))]
       [else (add 0 n)])]
    ;; NaN: 符号位与尾数不同的 NaN 也互相 eqv?
    [(not (= x x)) (add 5 0)]
    [else (add (if (single-flonum? x) 4 3)
               (integer-bytes->integer (real->floating-point-bytes x 8) #f #f))]))

;; v 是小的纯数据时, a 与 v 是否内容相同。工作量由 v 的总量限定, 不调用用户代码。
(define (same-content? a v)
  (let same? ([a a] [v v])
    (cond
      [(eqv? a v) #t]
      [(pair? v) (and (pair? a) (same? (car a) (car v)) (same? (cdr a) (cdr v)))]
      [(string? v) (and (string? a) (immutable? a) (string=? a v))]
      [(bytes? v) (and (bytes? a) (immutable? a) (bytes=? a v))]
      [(vector? v)
       (and (vector? a) (immutable? a) (not (impersonator? a))
            (= (vector-length a) (vector-length v))
            (for/and ([ae (in-vector a)] [ve (in-vector v)]) (same? ae ve)))]
      [(box? v)
       (and (box? a) (immutable? a) (not (impersonator? a))
            (same? (unbox a) (unbox v)))]
      [else #f])))

;; 叶节点内插: equal-always-hash-code 在原子区外执行, 避免用户 prop:equal+hash 回调重入
;; ipmap 或在原子区内运行。
(define (mk-tip k v)
  (define ah (tip-hash k (fold30 (equal-always-hash-code v))))
  (define eh (and (deeply-immutable? v 16)
                  (tip-hash k (fold30 (equal-hash-code v)))))
  (define kr (nat-residue k))
  (define h (content-hash kr v))
  (if h
      (intern-fast the-table h (n)
                   (and (mt-tip? n)
                        (= (mt-tip-key n) k)
                        (same-content? (mt-tip-val n) v))
                   (mt-tip k v ah eh (make-codes h (intern-next-id! the-table))))
      (mk-identity-tip k v ah eh kr)))

;; 值不是小的纯数据: 只有值 eqv? 的节点相同。
;; 键与 alw-hash 相同的节点先放在同一个桶 (主桶), 至多 CROWD-LIMIT 个。多出的节点按值的
;; 身份分到其他桶: 主桶中另有一个 mt-crowd 给这些值编号, 桶由键与编号算出。mt-crowd 与它
;; 登记的节点同寿命, 所以主桶中没有它时, 不在主桶中的节点就不存在; 它的开销只涉及这个键
;; 与这个 alw-hash。大的数不编号而用其内容 (弱 eqv? 表对数的 hash 可以构造碰撞), 这个
;; hash 与数的长度有关, 需要时才在原子区外计算。
(define CROWD-LIMIT 16)

(define (mk-identity-tip k v ah eh kr)
  (define h (intern-hash-pair kr ah))
  (define (same-class? n)
    (and (mt-tip? n)
         (= (mt-tip-key n) k)
         (eqv? (mt-tip-alw-hash n) ah)))
  (define (same-tip? n)
    (and (same-class? n) (eqv? (mt-tip-val n) v)))
  ;; nh: 数 v 的内容 hash, 尚未计算时为 #f
  (let retry ([nh #f])
    (define result
      (with-intern-atomic the-table
        (define found #f)
        (define crowd #f)
        (define similar 0)
        (intern-for-each-live
         the-table h
         (lambda (n)
           (cond
             [(same-class? n)
              (set! similar (add1 similar))
              (when (eqv? (mt-tip-val n) v) (set! found n))]
             [(and (mt-crowd? n)
                   (= (mt-crowd-key n) k)
                   (eqv? (mt-crowd-alw-hash n) ah))
              (set! crowd n)])))
        (cond
          [found found]
          [(and (number? v)
                (not nh)
                (or crowd (>= similar CROWD-LIMIT)))
           #f]
          [(and crowd
                (let ([ih (or nh
                              (let ([id (hash-ref (mt-crowd-ids crowd) v #f)])
                                (and id (intern-hash-pair kr id))))])
                  (and ih (intern-find the-table ih same-tip?))))
           => values]
          [(< similar CROWD-LIMIT)
           (intern-add! the-table h
                        (mt-tip k v ah eh (make-codes h (intern-next-id! the-table))))]
          [else
           (define c
             (or crowd
                 (intern-add! the-table h
                              (mt-crowd k ah (make-weak-hasheqv)
                                        (make-codes h (intern-next-id! the-table))))))
           (define id (intern-next-id! the-table))
           (unless nh (hash-set! (mt-crowd-ids c) v id))
           (define ih (or nh (intern-hash-pair kr id)))
           (intern-add! the-table ih (mt-tip/crowd k v ah eh (make-codes ih id) c))])))
    (or result
        (retry (intern-hash-finish (number-hash (intern-hash-step 1 kr) v))))))

;; 内部节点内插: 子节点已内插, 仅比较整数与 eq? 指针。
(define (mk-bin p m l r)
  (define h (intern-hash-pair (codes-id (node-codes l)) (codes-id (node-codes r))))
  (intern-fast the-table h (n)
               (and (mt-bin? n)
                    (= (mt-bin-prefix n) p)
                    (= (mt-bin-mask n) m)
                    (eq? (mt-bin-left n) l)
                    (eq? (mt-bin-right n) r))
               (let ([leh (node-eq-hash l)]
                     [reh (node-eq-hash r)])
                 (mt-bin p m l r
                         (bin-hash p m (node-alw-hash l) (node-alw-hash r))
                         (and leh reh (bin-hash p m leh reh))
                         (make-codes h (intern-next-id! the-table))))))

;; 完成一次完整迁移 (清除已死节点) 并返回存活节点数 (每个 mt-crowd 也计 1)。
(define (ipmap-intern-count)
  (intern-live-count the-table))

;; ---- 参数校验 ----
(define (check-ipmap who m)
  (unless (ipmap? m)
    (raise-argument-error who "ipmap?" m)))

(define (check-key who k)
  (unless (exact-nonnegative-integer? k)
    (raise-argument-error who "exact-nonnegative-integer?" k)))

(define (check-proc1 who f)
  (unless (and (procedure? f) (procedure-arity-includes? f 1))
    (raise-argument-error who "(procedure-arity-includes/c 1)" f)))

(define (check-proc2 who f)
  (unless (and (procedure? f) (procedure-arity-includes? f 2))
    (raise-argument-error who "(procedure-arity-includes/c 2)" f)))

(define (check-proc3 who f)
  (unless (and (procedure? f) (procedure-arity-includes? f 3))
    (raise-argument-error who "(procedure-arity-includes/c 3)" f)))

;; ---- 树级内部运算 (入口已校验参数) ----
(define none (gensym 'none))

(define (join p1 t1 p2 t2)
  (define m (branch-mask p1 p2))
  (if (zero-bit? p1 m)
      (mk-bin (mask-of p1 m) m t1 t2)
      (mk-bin (mask-of p1 m) m t2 t1)))

(define (bin* p m l r)
  (cond
    [(mt-nil? l) r]
    [(mt-nil? r) l]
    [else (mk-bin p m l r)]))

(define (tree-ref t k default)
  (let loop ([t t])
    (cond
      [(mt-bin? t)
       (if (match-prefix? k (mt-bin-prefix t) (mt-bin-mask t))
           (loop (if (zero-bit? k (mt-bin-mask t))
                     (mt-bin-left t)
                     (mt-bin-right t)))
           default)]
      [(mt-tip? t)
       (if (= (mt-tip-key t) k) (mt-tip-val t) default)]
      [else default])))

(define (tree-insert-with combine t k v)
  (let ins ([t t])
    (cond
      [(mt-bin? t)
       (define p (mt-bin-prefix t))
       (define m (mt-bin-mask t))
       (cond
         [(not (match-prefix? k p m))
          (join k (mk-tip k v) p t)]
         [(zero-bit? k m)
          (define l (mt-bin-left t))
          (define l* (ins l))
          (if (eq? l l*) t (mk-bin p m l* (mt-bin-right t)))]
         [else
          (define r (mt-bin-right t))
          (define r* (ins r))
          (if (eq? r r*) t (mk-bin p m (mt-bin-left t) r*))])]
      [(mt-tip? t)
       (define tk (mt-tip-key t))
       (cond
         [(not (= tk k))
          (join k (mk-tip k v) tk t)]
         [combine
          (define nv (combine v (mt-tip-val t)))
          (if (eqv? nv (mt-tip-val t)) t (mk-tip k nv))]
         [(eqv? v (mt-tip-val t)) t]
         [else (mk-tip k v)])]
      [else (mk-tip k v)])))

(define (tree-remove t k)
  (let del ([t t])
    (cond
      [(mt-bin? t)
       (define p (mt-bin-prefix t))
       (define m (mt-bin-mask t))
       (cond
         [(not (match-prefix? k p m)) t]
         [(zero-bit? k m)
          (define l (mt-bin-left t))
          (define l* (del l))
          (if (eq? l l*) t (bin* p m l* (mt-bin-right t)))]
         [else
          (define r (mt-bin-right t))
          (define r* (del r))
          (if (eq? r r*) t (bin* p m (mt-bin-left t) r*))])]
      [(mt-tip? t)
       (if (= (mt-tip-key t) k) the-nil t)]
      [else t])))

(define (tree-union s t)
  (cond
    [(eq? s t) s]
    [(mt-nil? s) t]
    [(mt-nil? t) s]
    [(mt-tip? s)
     (tree-insert-with (lambda (nv _ov) nv) t (mt-tip-key s) (mt-tip-val s))]
    [(mt-tip? t)
     (tree-insert-with (lambda (_nv ov) ov) s (mt-tip-key t) (mt-tip-val t))]
    [else (bin-merge tree-union s t)]))

(define (tree-union-with f s t)
  (cond
    [(mt-nil? s) t]
    [(mt-nil? t) s]
    [(mt-tip? s)
     (tree-insert-with (lambda (nv ov) (f nv ov)) t (mt-tip-key s) (mt-tip-val s))]
    [(mt-tip? t)
     (tree-insert-with (lambda (nv ov) (f ov nv)) s (mt-tip-key t) (mt-tip-val t))]
    [else (bin-merge (lambda (a b) (tree-union-with f a b)) s t)]))

(define (bin-merge rec s t)
  (define p1 (mt-bin-prefix s))
  (define m1 (mt-bin-mask s))
  (define l1 (mt-bin-left s))
  (define r1 (mt-bin-right s))
  (define p2 (mt-bin-prefix t))
  (define m2 (mt-bin-mask t))
  (define l2 (mt-bin-left t))
  (define r2 (mt-bin-right t))
  (cond
    [(and (= m1 m2) (= p1 p2))
     (mk-bin p1 m1 (rec l1 l2) (rec r1 r2))]
    [(and (shorter? m1 m2) (match-prefix? p2 p1 m1))
     (if (zero-bit? p2 m1)
         (mk-bin p1 m1 (rec l1 t) r1)
         (mk-bin p1 m1 l1 (rec r1 t)))]
    [(and (shorter? m2 m1) (match-prefix? p1 p2 m2))
     (if (zero-bit? p1 m2)
         (mk-bin p2 m2 (rec s l2) r2)
         (mk-bin p2 m2 l2 (rec s r2)))]
    [else (join p1 s p2 t)]))

(define (tree-intersect-with f s t)
  (cond
    [(or (mt-nil? s) (mt-nil? t)) the-nil]
    [(mt-tip? s)
     (define v (tree-ref t (mt-tip-key s) none))
     (if (eq? v none)
         the-nil
         (mk-tip (mt-tip-key s) (f (mt-tip-val s) v)))]
    [(mt-tip? t)
     (define v (tree-ref s (mt-tip-key t) none))
     (if (eq? v none)
         the-nil
         (mk-tip (mt-tip-key t) (f v (mt-tip-val t))))]
    [else
     (define p1 (mt-bin-prefix s))
     (define m1 (mt-bin-mask s))
     (define l1 (mt-bin-left s))
     (define r1 (mt-bin-right s))
     (define p2 (mt-bin-prefix t))
     (define m2 (mt-bin-mask t))
     (define l2 (mt-bin-left t))
     (define r2 (mt-bin-right t))
     (cond
       [(and (= m1 m2) (= p1 p2))
        (bin* p1 m1 (tree-intersect-with f l1 l2) (tree-intersect-with f r1 r2))]
       [(and (shorter? m1 m2) (match-prefix? p2 p1 m1))
        (tree-intersect-with f (if (zero-bit? p2 m1) l1 r1) t)]
       [(and (shorter? m2 m1) (match-prefix? p1 p2 m2))
        (tree-intersect-with f s (if (zero-bit? p1 m2) l2 r2))]
       [else the-nil])]))

(define (tree-intersect s t)
  (cond
    [(eq? s t) s]
    [(or (mt-nil? s) (mt-nil? t)) the-nil]
    [else (tree-intersect-with (lambda (a _b) a) s t)]))

(define (tree-difference s t)
  (cond
    [(eq? s t) the-nil]
    [(mt-nil? s) the-nil]
    [(mt-nil? t) s]
    [(mt-tip? s)
     (if (eq? (tree-ref t (mt-tip-key s) none) none) s the-nil)]
    [(mt-tip? t)
     (tree-remove s (mt-tip-key t))]
    [else
     (define p1 (mt-bin-prefix s))
     (define m1 (mt-bin-mask s))
     (define l1 (mt-bin-left s))
     (define r1 (mt-bin-right s))
     (define p2 (mt-bin-prefix t))
     (define m2 (mt-bin-mask t))
     (define l2 (mt-bin-left t))
     (define r2 (mt-bin-right t))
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

(define (tree-map-values f t)
  (let loop ([t t])
    (cond
      [(mt-bin? t)
       (define l (mt-bin-left t))
       (define r (mt-bin-right t))
       (define l* (loop l))
       (define r* (loop r))
       (if (and (eq? l l*) (eq? r r*))
           t
           (mk-bin (mt-bin-prefix t) (mt-bin-mask t) l* r*))]
      [(mt-tip? t)
       (define k (mt-tip-key t))
       (define ov (mt-tip-val t))
       (define nv (f k ov))
       (if (eqv? nv ov) t (mk-tip k nv))]
      [else t])))

(define (tree-filter pred t)
  (let loop ([t t])
    (cond
      [(mt-bin? t)
       (define l (mt-bin-left t))
       (define r (mt-bin-right t))
       (define l* (loop l))
       (define r* (loop r))
       (if (and (eq? l l*) (eq? r r*))
           t
           (bin* (mt-bin-prefix t) (mt-bin-mask t) l* r*))]
      [(mt-tip? t)
       (if (pred (mt-tip-key t) (mt-tip-val t)) t the-nil)]
      [else t])))

(define (tree-foldr s f init)
  (let loop ([t s] [acc init])
    (cond
      [(mt-bin? t) (loop (mt-bin-left t) (loop (mt-bin-right t) acc))]
      [(mt-tip? t) (f (mt-tip-key t) (mt-tip-val t) acc)]
      [else acc])))

(define (tree->list m)
  (tree-foldr m (lambda (k v acc) (cons (cons k v) acc)) '()))

;; ---- 公开 API ----
(define (ipmap-empty? m)
  (check-ipmap 'ipmap-empty? m)
  (mt-nil? m))

(define (ipmap-count m)
  (check-ipmap 'ipmap-count m)
  (let loop ([t m] [acc 0])
    (cond
      [(mt-bin? t) (loop (mt-bin-left t) (loop (mt-bin-right t) acc))]
      [(mt-tip? t) (add1 acc)]
      [else acc])))

(define (ipmap-foldr m f init)
  (check-ipmap 'ipmap-foldr m)
  (check-proc3 'ipmap-foldr f)
  (tree-foldr m f init))

(define (ipmap-min-entry m)
  (check-ipmap 'ipmap-min-entry m)
  (let loop ([t m])
    (cond
      [(mt-bin? t) (loop (mt-bin-left t))]
      [(mt-tip? t) (cons (mt-tip-key t) (mt-tip-val t))]
      [else #f])))

(define (ipmap-max-entry m)
  (check-ipmap 'ipmap-max-entry m)
  (let loop ([t m])
    (cond
      [(mt-bin? t) (loop (mt-bin-right t))]
      [(mt-tip? t) (cons (mt-tip-key t) (mt-tip-val t))]
      [else #f])))

(define (ipmap-ref m k [default (lambda () (error 'ipmap-ref "key not found: ~a" k))])
  (check-ipmap 'ipmap-ref m)
  (check-key 'ipmap-ref k)
  (define v (tree-ref m k none))
  (if (eq? v none)
      (if (procedure? default) (default) default)
      v))

(define (ipmap-has-key? m k)
  (check-ipmap 'ipmap-has-key? m)
  (check-key 'ipmap-has-key? k)
  (not (eq? (tree-ref m k none) none)))

(define (ipmap-set m k v)
  (check-ipmap 'ipmap-set m)
  (check-key 'ipmap-set k)
  (tree-insert-with #f m k v))

(define (ipmap-set/absent m k v)
  (check-ipmap 'ipmap-set/absent m)
  (check-key 'ipmap-set/absent k)
  (if (eq? (tree-ref m k none) none)
      (tree-insert-with #f m k v)
      m))

(define (ipmap-remove m k)
  (check-ipmap 'ipmap-remove m)
  (check-key 'ipmap-remove k)
  (tree-remove m k))

(define (ipmap-update m k f [default (lambda () (error 'ipmap-update "key not found: ~a" k))])
  (check-ipmap 'ipmap-update m)
  (check-key 'ipmap-update k)
  (check-proc1 'ipmap-update f)
  (define cur (tree-ref m k none))
  (define base
    (if (eq? cur none)
        (if (procedure? default) (default) default)
        cur))
  (tree-insert-with #f m k (f base)))

(define (ipmap-union a b)
  (check-ipmap 'ipmap-union a)
  (check-ipmap 'ipmap-union b)
  (tree-union a b))

(define (ipmap-union-with f a b)
  (check-proc2 'ipmap-union-with f)
  (check-ipmap 'ipmap-union-with a)
  (check-ipmap 'ipmap-union-with b)
  (tree-union-with f a b))

(define (ipmap-intersect a b)
  (check-ipmap 'ipmap-intersect a)
  (check-ipmap 'ipmap-intersect b)
  (tree-intersect a b))

(define (ipmap-intersect-with f a b)
  (check-proc2 'ipmap-intersect-with f)
  (check-ipmap 'ipmap-intersect-with a)
  (check-ipmap 'ipmap-intersect-with b)
  (tree-intersect-with f a b))

(define (ipmap-difference a b)
  (check-ipmap 'ipmap-difference a)
  (check-ipmap 'ipmap-difference b)
  (tree-difference a b))

(define (ipmap-map-values f m)
  (check-proc2 'ipmap-map-values f)
  (check-ipmap 'ipmap-map-values m)
  (tree-map-values f m))

(define (ipmap-filter pred m)
  (check-proc2 'ipmap-filter pred)
  (check-ipmap 'ipmap-filter m)
  (tree-filter pred m))

(define (ipmap-keys m)
  (check-ipmap 'ipmap-keys m)
  (tree-foldr m (lambda (k _v acc) (cons k acc)) '()))

(define (ipmap-values m)
  (check-ipmap 'ipmap-values m)
  (tree-foldr m (lambda (_k v acc) (cons v acc)) '()))

(define (ipmap->list m)
  (check-ipmap 'ipmap->list m)
  (tree->list m))

(define (in-ipmap m)
  (check-ipmap 'in-ipmap m)
  (make-do-sequence
   (lambda ()
     (values (lambda (p) (values (caar p) (cdar p)))
             cdr
             (tree->list m)
             pair?
             #f
             #f))))

(define (in-ipmap-keys m)
  (check-ipmap 'in-ipmap-keys m)
  (make-do-sequence
   (lambda ()
     (values car cdr (ipmap-keys m) pair? #f #f))))

(define (in-ipmap-values m)
  (check-ipmap 'in-ipmap-values m)
  (make-do-sequence
   (lambda ()
     (values car cdr (ipmap-values m) pair? #f #f))))

;; ---- 构造糖 / 推导式 ----
(define (ipmap . init-kvs)
  (let loop ([kvs init-kvs] [m ipmap-empty])
    (cond
      [(null? kvs) m]
      [(null? (cdr kvs))
       (raise-arguments-error 'ipmap "expected an even number of arguments"
                              "arguments" init-kvs)]
      [else
       (define k (car kvs))
       (check-key 'ipmap k)
       (loop (cddr kvs) (tree-insert-with #f m k (cadr kvs)))])))

(define (list->ipmap pairs)
  (unless (list? pairs)
    (raise-argument-error 'list->ipmap "(listof pair?)" pairs))
  (for/fold ([m ipmap-empty]) ([p (in-list pairs)])
    (unless (pair? p)
      (raise-argument-error 'list->ipmap "(listof pair?)" pairs))
    (check-key 'list->ipmap (car p))
    (tree-insert-with #f m (car p) (cdr p))))

(define (ipmap-union* . ms)
  (for ([m (in-list ms)])
    (check-ipmap 'ipmap-union* m))
  (foldr tree-union ipmap-empty ms))

(define-syntax-rule (for/ipmap (clause ...) body ...)
  (for/fold ([m ipmap-empty]) (clause ...)
    (define-values (k v) (let () body ...))
    (ipmap-set m k v)))

(define-syntax-rule (for*/ipmap (clause ...) body ...)
  (for*/fold ([m ipmap-empty]) (clause ...)
    (define-values (k v) (let () body ...))
    (ipmap-set m k v)))
