#lang racket/base

;; racket/ipmap — 大端 Patricia trie 整数→值 映射, hash-consing, 节点即 ipmap (无 wrapper)
;;
;; racket/intset 的映射版 (键 exact-nonnegative-integer, 值任意)。与 racket/intmap
;; (BST) 共存: 提供 O(n+m) 结构化合并 + hash-consing 跨树去重。
;;
;; 值内插与可变性边界:
;; - 节点内插使用 equal-always? / equal-always-hash-code: 不可变值按结构跨树去重
;;   (相同不可变映射恒为同一 eq? 节点, eq?/equal?/equal-always?/hash 皆 O(1));
;;   含可变成分的值按对象身份 (eq?) 区分, 绝不吞掉或偷换调用方传入的可变对象, 且原地修改
;;   可变对象不会破坏节点的缓存哈希与内插表不变量。
;; - 相等性与哈希 (二元 prop:equal+hash 新协议):
;;   * equal-always? 模式: 直接 eq? / alw-hash, O(1)。
;;   * equal? 模式: eq? 命中或两侧均为纯不可变子树时 O(1) 判定并读缓存 eq-hash;
;;     含可变/不透明子树时按结构递归比较与求哈希 (主/副哈希均保持严格一致)。
;; - 并发与内存管理: 锁外执行 equal-always? / hash 回调 (重入 ipmap 不死锁),
;;   锁内屏蔽异步 break 维护弱内插表, 并结合 GC 哨兵、幸存样本采样与摊还阈值自动缩容。

(require "private/patricia-bits.rkt"
         racket/intset
         racket/swisstable)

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
    [(not equal-mode?) #f]
    [(and (node-eq-hash a) (node-eq-hash b)) #f]
    [(and (mt-tip? a) (mt-tip? b))
     (and (= (mt-tip-key a) (mt-tip-key b))
          (recur (mt-tip-val a) (mt-tip-val b)))]
    [(and (mt-bin? a) (mt-bin? b))
     (and (= (mt-bin-prefix a) (mt-bin-prefix b))
          (= (mt-bin-mask a) (mt-bin-mask b))
          (ipmap-equal-proc (mt-bin-left a) (mt-bin-left b) recur #t)
          (ipmap-equal-proc (mt-bin-right a) (mt-bin-right b) recur #t))]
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

(struct mt-tip (key val alw-hash eq-hash)
  #:authentic
  #:property prop:equal+hash ipmap-equal+hash
  #:property prop:custom-write node-write)

(struct mt-bin (prefix mask left right alw-hash eq-hash)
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

;; ---- 线程安全、重入安全、break 安全且可自动缩容的弱内插表 ----
(define use-swisstable? (swisstable-runtime-adapter-core-available?))
(define (make-table)
  (if use-swisstable? (make-swisstable-eqv) (make-hasheqv)))
(define intern-ref       (if use-swisstable? swisstable-ref       hash-ref))
(define intern-set!      (if use-swisstable? swisstable-set!      hash-set!))
(define intern-count-raw (if use-swisstable? swisstable-count     hash-count))
(define intern-for-each  (if use-swisstable? swisstable-for-each  hash-for-each))

(define MIN-SWEEP-THRESHOLD 4096)
(define intern-lock (make-semaphore 1))
(define intern-table (make-table))
(define sweep-threshold MIN-SWEEP-THRESHOLD)
(define ops-since-sweep 0)
(define survivor-samples '())
(define sample-triggered? #f)
(define gc-canary (make-weak-box (box #t)))

(define-syntax-rule (with-intern-lock body ...)
  (parameterize-break #f
    (call-with-semaphore intern-lock (lambda () body ...))))

(define (compact-intern-table-locked!)
  (define old-sz (intern-count-raw intern-table))
  (define sample-stride (max 1 (quotient (max 1 old-sz) 8)))
  (define fresh (make-table))
  (define live 0)
  (define idx 0)
  (define samples '())
  (define nsamples 0)
  (define (record-sample! wb)
    (when (and (< nsamples 8) (zero? (remainder idx sample-stride)))
      (set! samples (cons wb samples))
      (set! nsamples (add1 nsamples)))
    (set! idx (add1 idx)))
  (intern-for-each
   intern-table
   (lambda (h entry)
     (cond
       [(weak-box? entry)
        (when (weak-box-value entry)
          (intern-set! fresh h entry)
          (set! live (add1 live))
          (record-sample! entry))]
       [else
        (let loop ([bs entry] [acc '()] [cnt 0])
          (cond
            [(null? bs)
             (cond
               [(= cnt 1)
                (define wb (car acc))
                (intern-set! fresh h wb)
                (set! live (add1 live))
                (record-sample! wb)]
               [(> cnt 1)
                (intern-set! fresh h acc)
                (set! live (+ live cnt))
                (record-sample! (car acc))])]
            [(weak-box-value (car bs))
             (loop (cdr bs) (cons (car bs) acc) (add1 cnt))]
            [else
             (loop (cdr bs) acc cnt)]))])))
  (set! intern-table fresh)
  (set! sweep-threshold (max MIN-SWEEP-THRESHOLD (* 2 (intern-count-raw fresh))))
  (set! ops-since-sweep 0)
  (set! survivor-samples (if (> (intern-count-raw fresh) MIN-SWEEP-THRESHOLD) samples '()))
  (set! sample-triggered? #f)
  (set! gc-canary (make-weak-box (box #t)))
  live)

(define (samples-mostly-dead?)
  (and (pair? survivor-samples)
       (let loop ([s survivor-samples] [dead 0] [tot 0])
         (cond
           [(null? s) (>= (* 2 dead) tot)]
           [(weak-box-value (car s)) (loop (cdr s) dead (add1 tot))]
           [else (loop (cdr s) (add1 dead) (add1 tot))]))))

(define (maybe-sweep-locked!)
  (set! ops-since-sweep (add1 ops-since-sweep))
  (when (not (weak-box-value gc-canary))
    (define sz (intern-count-raw intern-table))
    (cond
      [(or (>= sz sweep-threshold)
           (and (> sz MIN-SWEEP-THRESHOLD)
                (>= ops-since-sweep sz)))
       (compact-intern-table-locked!)]
      [(and (> sz MIN-SWEEP-THRESHOLD)
            (not sample-triggered?)
            (samples-mostly-dead?))
       (define live (compact-intern-table-locked!))
       (when (> (* 2 live) sz)
         (set! sample-triggered? #t))]
      [else
       (set! gc-canary (make-weak-box (box #t)))])))

;; 叶节点内插: equal-always-hash-code 与 equal-always? 均在锁外执行, 避免用户
;; prop:equal+hash 回调重入 ipmap 时死锁, 并以乐观重检消除并发重复插入。
(define (mk-tip k v)
  (define ah (tip-hash k (fold30 (equal-always-hash-code v))))
  (define eh (and (deeply-immutable? v 16)
                  (tip-hash k (fold30 (equal-hash-code v)))))
  (let retry ([checked '()])
    (define step
      (with-intern-lock
        (maybe-sweep-locked!)
        (define entry (intern-ref intern-table ah #f))
        (cond
          [(not entry)
           (define node (mt-tip k v ah eh))
           (intern-set! intern-table ah (make-weak-box node))
           node]
          [(weak-box? entry)
           (define n (weak-box-value entry))
           (cond
             [(not n)
              (define node (mt-tip k v ah eh))
              (intern-set! intern-table ah (make-weak-box node))
              node]
             [(and (mt-tip? n) (= (mt-tip-key n) k))
              (cond
                [(eqv? (mt-tip-val n) v) n]
                [(memq n checked)
                 (define node (mt-tip k v ah eh))
                 (intern-set! intern-table ah (list (make-weak-box node) entry))
                 node]
                [else (vector n)])]
             [else
              (define node (mt-tip k v ah eh))
              (intern-set! intern-table ah (list (make-weak-box node) entry))
              node])]
          [else
           (let scan ([bs entry] [live-wbs '()] [cands '()])
             (cond
               [(null? bs)
                (if (null? cands)
                    (let ([node (mt-tip k v ah eh)]
                          [wb #f])
                      (set! wb (make-weak-box node))
                      (intern-set! intern-table ah
                                   (if (null? live-wbs)
                                       wb
                                       (cons wb live-wbs)))
                      node)
                    (vector cands))]
               [else
                (define wb (car bs))
                (define n (weak-box-value wb))
                (cond
                  [(not n) (scan (cdr bs) live-wbs cands)]
                  [(and (mt-tip? n) (= (mt-tip-key n) k) (eqv? (mt-tip-val n) v))
                   n]
                  [(and (mt-tip? n) (= (mt-tip-key n) k) (not (memq n checked)))
                   (scan (cdr bs) (cons wb live-wbs) (cons n cands))]
                  [else
                   (scan (cdr bs) (cons wb live-wbs) cands)])]))])))
    (cond
      [(mt-tip? step) step]
      [else
       (define raw (vector-ref step 0))
       (define cands (if (list? raw) raw (list raw)))
       (let check-loop ([cs cands] [seen checked])
         (cond
           [(null? cs) (retry seen)]
           [(equal-always? (mt-tip-val (car cs)) v) (car cs)]
           [else (check-loop (cdr cs) (cons (car cs) seen))]))])))

;; 内部节点内插: 子节点已内插, 仅比较整数与 eq? 指针, 无需锁外回调。
(define (mk-bin p m l r)
  (define ah (bin-hash p m (node-alw-hash l) (node-alw-hash r)))
  (define leh (node-eq-hash l))
  (define reh (node-eq-hash r))
  (define eh (and leh reh (bin-hash p m leh reh)))
  (with-intern-lock
    (maybe-sweep-locked!)
    (define entry (intern-ref intern-table ah #f))
    (define (match-bin? n)
      (and (mt-bin? n)
           (= (mt-bin-prefix n) p)
           (= (mt-bin-mask n) m)
           (eq? (mt-bin-left n) l)
           (eq? (mt-bin-right n) r)))
    (cond
      [(not entry)
       (define node (mt-bin p m l r ah eh))
       (intern-set! intern-table ah (make-weak-box node))
       node]
      [(weak-box? entry)
       (define n (weak-box-value entry))
       (cond
         [(not n)
          (define node (mt-bin p m l r ah eh))
          (intern-set! intern-table ah (make-weak-box node))
          node]
         [(match-bin? n) n]
         [else
          (define node (mt-bin p m l r ah eh))
          (intern-set! intern-table ah (list (make-weak-box node) entry))
          node])]
      [else
       (let loop ([bs entry] [live-wbs '()])
         (cond
           [(null? bs)
            (define node (mt-bin p m l r ah eh))
            (define wb (make-weak-box node))
            (intern-set! intern-table ah
                         (if (null? live-wbs)
                             wb
                             (cons wb live-wbs)))
            node]
           [else
            (define wb (car bs))
            (define n (weak-box-value wb))
            (cond
              [(not n) (loop (cdr bs) live-wbs)]
              [(match-bin? n) n]
              [else (loop (cdr bs) (cons wb live-wbs))])]))])))

(define (ipmap-intern-count)
  (with-intern-lock
    (compact-intern-table-locked!)))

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
          (if (equal-always? nv (mt-tip-val t)) t (mk-tip k nv))]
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
       (if (equal-always? nv ov) t (mk-tip k nv))]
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
