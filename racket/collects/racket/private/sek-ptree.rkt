#lang racket/base

;; racket/private/sek-ptree — 计算层: Sek 的持久树 (论文 §3.1–§3.2, §3.4–§3.5)
;;
;; 树 (深度 d) = the-empty | level(weight, front, middle, back)
;;   front/back: 深度 d 的块; middle: 深度 d+1 的树 (条目是深度 d 的块)。
;; 层不变量: (1) middle 非空 ⇒ front、back 非空; (2) middle 条目非空;
;;           (3) middle 相邻两条目的条目数之和 > NODE-CAP/LEAF-CAP (密度)。
;;
;; 所有操作带 owner id: 持久调用方传 #f (永不与任何块的 owner 相等), 短暂序列传自己的 owner,
;; 使路径上被它独占的块原地更新。level 记录本身不可变, 每次操作沿路径重建。
;;
;; 顶层 (d=0) 持久根 root = the-empty | 短向量 (1 ≤ n ≤ SHORT-MAX) | level。
;; 短向量只在顶层出现; 本模块的 root-* 函数负责两种表示之间的转换。

(require racket/fixnum
         racket/unsafe/ops
         (only-in racket/vector vector*-copy vector*-append
         ) ; end only-in
         "sek-chunk.rkt"
         "sek-concurrent.rkt"
) ; end require

(provide the-empty the-empty?
         level level? level-weight level-front level-middle level-back
         tree-weight tree-empty?
         tree-push-front tree-push-back
         tree-pop-front tree-pop-back
         tree-first tree-last
         tree-ref tree-set
         tree-split3 tree-split tree-concat
         populate-front populate-back
         tree-for-each tree-fold tree->list
         tree-check
         ;; 顶层根 (含短向量)
         root-length root-empty?
         root-push-front root-push-back
         root-pop-front root-pop-back
         root-first root-last
         root-ref root-set
         root-split root-concat
         root-for-each root-fold root->list root->vector
         root-sublist
         vector->root list->root
         root->level root-normalize
         root-check
         ;; 分段游标
         root-cursor cursor-next
         ;; 转发 sek-chunk 的块层名字给驱动层 (sek-fallback 的 ref 内联路径), 使驱动层
         ;; 只依赖本模块、不直接依赖 sek-chunk; 访问器是无检查宏, 字段序号只在 sek-chunk 一处
         MAXW-SHIFT chunk-locate chunk-empty? chunk-data chunk-vhead chunk-vsize chunk-weight
) ; end provide

;; ---------------------------------------------------------------------------
;; 表示

(struct empty-tree ()
) ; end struct
(define the-empty (empty-tree
                  ) ; end empty-tree
) ; end define
(define (the-empty? t
        ) ; end the-empty?
  (eq? t the-empty
  ) ; end eq?
) ; end define

;; 字段访问走无检查宏 (理由见 sek-chunk.rkt 的 support 定义处)
(struct level (%weight %front %middle %back
              ) ; end %weight
  #:authentic #:sealed
) ; end struct
(define-syntax-rule (level-weight t
                    ) ; end level-weight
  (unsafe-struct*-ref t 0
  ) ; end unsafe-struct*-ref
) ; end define-syntax-rule
(define-syntax-rule (level-front t
                    ) ; end level-front
  (unsafe-struct*-ref t 1
  ) ; end unsafe-struct*-ref
) ; end define-syntax-rule
(define-syntax-rule (level-middle t
                    ) ; end level-middle
  (unsafe-struct*-ref t 2
  ) ; end unsafe-struct*-ref
) ; end define-syntax-rule
(define-syntax-rule (level-back t
                    ) ; end level-back
  (unsafe-struct*-ref t 3
  ) ; end unsafe-struct*-ref
) ; end define-syntax-rule

(define (tree-weight t
        ) ; end tree-weight
  (if (the-empty? t
      ) ; end the-empty?
      0 (level-weight t
        ) ; end level-weight
  ) ; end if
) ; end define
(define (tree-empty? t
        ) ; end tree-empty?
  (the-empty? t
  ) ; end the-empty?
) ; end define

;; 建层; 全空则为 the-empty
(define (mk-level f m b
        ) ; end mk-level
  (define w (fx+ (chunk-weight f
                 ) ; end chunk-weight
                 (fx+ (tree-weight m
                      ) ; end tree-weight
                      (chunk-weight b
                      ) ; end chunk-weight
                 ) ; end fx+
            ) ; end fx+
  ) ; end define
  (if (fx= w 0
      ) ; end fx=
      the-empty (level w f m b
                ) ; end level
  ) ; end if
) ; end define

;; ---------------------------------------------------------------------------
;; push

(define (tree-push-front id t x w d
        ) ; end tree-push-front
  (cond
    [(the-empty? t
     ) ; end the-empty?
     (level w (chunk-singleton id x w d
              ) ; end chunk-singleton
            the-empty empty-chunk
     ) ; end level
    ] ; end clause
    [else
     (define f (level-front t
               ) ; end level-front
     ) ; end define
     (define m (level-middle t
               ) ; end level-middle
     ) ; end define
     (define b (level-back t
               ) ; end level-back
     ) ; end define
     (define wt (fx+ (level-weight t
                     ) ; end level-weight
                     w
                ) ; end fx+
     ) ; end define
     (cond
       [(not (chunk-full? f d
             ) ; end chunk-full?
        ) ; end not
        (level wt (chunk-push-front id f x w d
                  ) ; end chunk-push-front
               m b
        ) ; end level
       ] ; end clause
       [(chunk-empty? b
        ) ; end chunk-empty?
        ; 则 m 为空
        (level wt (chunk-singleton id x w d
                  ) ; end chunk-singleton
               m f
        ) ; end level
       ] ; end clause
       [else
        (level wt (chunk-singleton id x w d
                  ) ; end chunk-singleton
               (tree-push-front id m f (chunk-weight f
                                       ) ; end chunk-weight
                                (fx+ d 1
                                ) ; end fx+
               ) ; end tree-push-front
               b
        ) ; end level
       ] ; end else
     ) ; end cond
    ] ; end else
  ) ; end cond
) ; end define

(define (tree-push-back id t x w d
        ) ; end tree-push-back
  (cond
    [(the-empty? t
     ) ; end the-empty?
     (level w empty-chunk the-empty (chunk-singleton id x w d
                                    ) ; end chunk-singleton
     ) ; end level
    ] ; end clause
    [else
     (define f (level-front t
               ) ; end level-front
     ) ; end define
     (define m (level-middle t
               ) ; end level-middle
     ) ; end define
     (define b (level-back t
               ) ; end level-back
     ) ; end define
     (define wt (fx+ (level-weight t
                     ) ; end level-weight
                     w
                ) ; end fx+
     ) ; end define
     (cond
       [(not (chunk-full? b d
             ) ; end chunk-full?
        ) ; end not
        (level wt f m (chunk-push-back id b x w d
                      ) ; end chunk-push-back
        ) ; end level
       ] ; end clause
       [(chunk-empty? f
        ) ; end chunk-empty?
        (level wt b m (chunk-singleton id x w d
                      ) ; end chunk-singleton
        ) ; end level
       ] ; end clause
       [else
        (level wt f
               (tree-push-back id m b (chunk-weight b
                                      ) ; end chunk-weight
                               (fx+ d 1
                               ) ; end fx+
               ) ; end tree-push-back
               (chunk-singleton id x w d
               ) ; end chunk-singleton
        ) ; end level
       ] ; end else
     ) ; end cond
    ] ; end else
  ) ; end cond
) ; end define

;; ---------------------------------------------------------------------------
;; pop  → (values x t'); 前提: t 非空

(define (tree-pop-front id t d
        ) ; end tree-pop-front
  (define f (level-front t
            ) ; end level-front
  ) ; end define
  (define m (level-middle t
            ) ; end level-middle
  ) ; end define
  (define b (level-back t
            ) ; end level-back
  ) ; end define
  (define wt (level-weight t
             ) ; end level-weight
  ) ; end define
  (cond
    [(chunk-empty? f
     ) ; end chunk-empty?
     ; 则 m 为空
     (define-values (x b*
                    ) ; end x
       (chunk-pop-front id b d
       ) ; end chunk-pop-front
     ) ; end define-values
     (define w* (unsafe-fx- wt (item-weight x d
                               ) ; end item-weight
                ) ; end unsafe-fx-
     ) ; end define
     (values x (if (unsafe-fx= w* 0
                   ) ; end unsafe-fx=
                   the-empty (level w* f m b*
                             ) ; end level
               ) ; end if
     ) ; end values
    ] ; end clause
    [else
     (define-values (x f*
                    ) ; end x
       (chunk-pop-front id f d
       ) ; end chunk-pop-front
     ) ; end define-values
     (define w* (unsafe-fx- wt (item-weight x d
                               ) ; end item-weight
                ) ; end unsafe-fx-
     ) ; end define
     (cond
       [(unsafe-fx= w* 0
        ) ; end unsafe-fx=
        (values x the-empty
        ) ; end values
       ] ; end clause
       [(and (chunk-empty? f*
             ) ; end chunk-empty?
             (not (the-empty? m
                  ) ; end the-empty?
             ) ; end not
        ) ; end and
        (define-values (f** m*
                       ) ; end f**
          (tree-pop-front id m (unsafe-fx+ d 1
                               ) ; end unsafe-fx+
          ) ; end tree-pop-front
        ) ; end define-values
        (values x (level w* f** m* b
                  ) ; end level
        ) ; end values
       ] ; end clause
       [else
        (values x (level w* f* m b
                  ) ; end level
        ) ; end values
       ] ; end else
     ) ; end cond
    ] ; end else
  ) ; end cond
) ; end define

(define (tree-pop-back id t d
        ) ; end tree-pop-back
  (define f (level-front t
            ) ; end level-front
  ) ; end define
  (define m (level-middle t
            ) ; end level-middle
  ) ; end define
  (define b (level-back t
            ) ; end level-back
  ) ; end define
  (define wt (level-weight t
             ) ; end level-weight
  ) ; end define
  (cond
    [(chunk-empty? b
     ) ; end chunk-empty?
     (define-values (x f*
                    ) ; end x
       (chunk-pop-back id f d
       ) ; end chunk-pop-back
     ) ; end define-values
     (define w* (unsafe-fx- wt (item-weight x d
                               ) ; end item-weight
                ) ; end unsafe-fx-
     ) ; end define
     (values x (if (unsafe-fx= w* 0
                   ) ; end unsafe-fx=
                   the-empty (level w* f* m b
                             ) ; end level
               ) ; end if
     ) ; end values
    ] ; end clause
    [else
     (define-values (x b*
                    ) ; end x
       (chunk-pop-back id b d
       ) ; end chunk-pop-back
     ) ; end define-values
     (define w* (unsafe-fx- wt (item-weight x d
                               ) ; end item-weight
                ) ; end unsafe-fx-
     ) ; end define
     (cond
       [(unsafe-fx= w* 0
        ) ; end unsafe-fx=
        (values x the-empty
        ) ; end values
       ] ; end clause
       [(and (chunk-empty? b*
             ) ; end chunk-empty?
             (not (the-empty? m
                  ) ; end the-empty?
             ) ; end not
        ) ; end and
        (define-values (b** m*
                       ) ; end b**
          (tree-pop-back id m (unsafe-fx+ d 1
                              ) ; end unsafe-fx+
          ) ; end tree-pop-back
        ) ; end define-values
        (values x (level w* f m* b**
                  ) ; end level
        ) ; end values
       ] ; end clause
       [else
        (values x (level w* f m b*
                  ) ; end level
        ) ; end values
       ] ; end else
     ) ; end cond
    ] ; end else
  ) ; end cond
) ; end define

(define (tree-first t
        ) ; end tree-first
  (define f (level-front t
            ) ; end level-front
  ) ; end define
  (if (chunk-empty? f
      ) ; end chunk-empty?
      (chunk-first (level-back t
                   ) ; end level-back
      ) ; end chunk-first
      (chunk-first f
      ) ; end chunk-first
  ) ; end if
) ; end define

(define (tree-last t
        ) ; end tree-last
  (define b (level-back t
            ) ; end level-back
  ) ; end define
  (if (chunk-empty? b
      ) ; end chunk-empty?
      (chunk-last (level-front t
                  ) ; end level-front
      ) ; end chunk-last
      (chunk-last b
      ) ; end chunk-last
  ) ; end if
) ; end define

;; 替换首/末条目 (O(K), 不递归); 条目没变时连层记录也不重建。
;; 判据是"块同一且 weight 没变": 独占块原地替换时 chunk-set 返回同一块,
;; 但其 weight 可能已变 (深度 ≥1 的条目被换成不同 weight 的块), 层 weight 必须跟着重算
(define (update-front id t e d
        ) ; end update-front
  (define f (level-front t
            ) ; end level-front
  ) ; end define
  (define m (level-middle t
            ) ; end level-middle
  ) ; end define
  (define b (level-back t
            ) ; end level-back
  ) ; end define
  (cond
    [(chunk-empty? f
     ) ; end chunk-empty?
     (define w0 (chunk-weight b
                ) ; end chunk-weight
     ) ; end define
     (define b* (chunk-set id b 0 e d
                ) ; end chunk-set
     ) ; end define
     (if (and (eq? b b*
              ) ; end eq?
              (fx= w0 (chunk-weight b*
                      ) ; end chunk-weight
              ) ; end fx=
         ) ; end and
         t (mk-level f m b*
           ) ; end mk-level
     ) ; end if
    ] ; end clause
    [else
     (define w0 (chunk-weight f
                ) ; end chunk-weight
     ) ; end define
     (define f* (chunk-set id f 0 e d
                ) ; end chunk-set
     ) ; end define
     (if (and (eq? f f*
              ) ; end eq?
              (fx= w0 (chunk-weight f*
                      ) ; end chunk-weight
              ) ; end fx=
         ) ; end and
         t (mk-level f* m b
           ) ; end mk-level
     ) ; end if
    ] ; end else
  ) ; end cond
) ; end define

(define (update-back id t e d
        ) ; end update-back
  (define f (level-front t
            ) ; end level-front
  ) ; end define
  (define m (level-middle t
            ) ; end level-middle
  ) ; end define
  (define b (level-back t
            ) ; end level-back
  ) ; end define
  (cond
    [(chunk-empty? b
     ) ; end chunk-empty?
     (define w0 (chunk-weight f
                ) ; end chunk-weight
     ) ; end define
     (define f* (chunk-set id f (fx- (chunk-length f
                                     ) ; end chunk-length
                                     1
                                ) ; end fx-
                           e d
                ) ; end chunk-set
     ) ; end define
     (if (and (eq? f f*
              ) ; end eq?
              (fx= w0 (chunk-weight f*
                      ) ; end chunk-weight
              ) ; end fx=
         ) ; end and
         t (mk-level f* m b
           ) ; end mk-level
     ) ; end if
    ] ; end clause
    [else
     (define w0 (chunk-weight b
                ) ; end chunk-weight
     ) ; end define
     (define b* (chunk-set id b (fx- (chunk-length b
                                     ) ; end chunk-length
                                     1
                                ) ; end fx-
                           e d
                ) ; end chunk-set
     ) ; end define
     (if (and (eq? b b*
              ) ; end eq?
              (fx= w0 (chunk-weight b*
                      ) ; end chunk-weight
              ) ; end fx=
         ) ; end and
         t (mk-level f m b*
           ) ; end mk-level
     ) ; end if
    ] ; end else
  ) ; end cond
) ; end define

;; ---------------------------------------------------------------------------
;; populate: 恢复不变量 (1)

(define (populate-front id t d
        ) ; end populate-front
  (cond
    [(the-empty? t
     ) ; end the-empty?
     t
    ] ; end clause
    [else
     (define f (level-front t
               ) ; end level-front
     ) ; end define
     (define m (level-middle t
               ) ; end level-middle
     ) ; end define
     (cond
       [(and (chunk-empty? f
             ) ; end chunk-empty?
             (not (the-empty? m
                  ) ; end the-empty?
             ) ; end not
        ) ; end and
        (define-values (f* m*
                       ) ; end f*
          (tree-pop-front id m (fx+ d 1
                               ) ; end fx+
          ) ; end tree-pop-front
        ) ; end define-values
        (mk-level f* m* (level-back t
                        ) ; end level-back
        ) ; end mk-level
       ] ; end clause
       [else t
       ] ; end else
     ) ; end cond
    ] ; end else
  ) ; end cond
) ; end define

(define (populate-back id t d
        ) ; end populate-back
  (cond
    [(the-empty? t
     ) ; end the-empty?
     t
    ] ; end clause
    [else
     (define b (level-back t
               ) ; end level-back
     ) ; end define
     (define m (level-middle t
               ) ; end level-middle
     ) ; end define
     (cond
       [(and (chunk-empty? b
             ) ; end chunk-empty?
             (not (the-empty? m
                  ) ; end the-empty?
             ) ; end not
        ) ; end and
        (define-values (b* m*
                       ) ; end b*
          (tree-pop-back id m (fx+ d 1
                              ) ; end fx+
          ) ; end tree-pop-back
        ) ; end define-values
        (mk-level (level-front t
                  ) ; end level-front
                  m* b*
        ) ; end mk-level
       ] ; end clause
       [else t
       ] ; end else
     ) ; end cond
    ] ; end else
  ) ; end cond
) ; end define

;; ---------------------------------------------------------------------------
;; ref / set (原子下标)

(define (tree-ref t i d
        ) ; end tree-ref
  (let loop ([t t
             ] ; end t
             [i i
             ] ; end i
             [d d
             ] ; end d
            ) ; end form
    (define f (level-front t
              ) ; end level-front
    ) ; end define
    (define wf (chunk-weight f
               ) ; end chunk-weight
    ) ; end define
    (cond
      [(unsafe-fx< i wf
       ) ; end unsafe-fx<
       (chunk-descend f i d
       ) ; end chunk-descend
      ] ; end clause
      [else
       (define m (level-middle t
                 ) ; end level-middle
       ) ; end define
       (define i* (unsafe-fx- i wf
                  ) ; end unsafe-fx-
       ) ; end define
       (define wm (tree-weight m
                  ) ; end tree-weight
       ) ; end define
       (if (unsafe-fx< i* wm
           ) ; end unsafe-fx<
           (loop m i* (unsafe-fx+ d 1
                      ) ; end unsafe-fx+
           ) ; end loop
           (chunk-descend (level-back t
                          ) ; end level-back
                          (unsafe-fx- i* wm
                          ) ; end unsafe-fx-
                          d
           ) ; end chunk-descend
       ) ; end if
      ] ; end else
    ) ; end cond
  ) ; end let
) ; end define

(define (tree-set id t i x d
        ) ; end tree-set
  (define f (level-front t
            ) ; end level-front
  ) ; end define
  (define m (level-middle t
            ) ; end level-middle
  ) ; end define
  (define b (level-back t
            ) ; end level-back
  ) ; end define
  (define wf (chunk-weight f
             ) ; end chunk-weight
  ) ; end define
  (cond
    [(fx< i wf
     ) ; end fx<
     (define f* (chunk-descend-set id f i x d
                ) ; end chunk-descend-set
     ) ; end define
     (if (eq? f f*
         ) ; end eq?
         t (level (level-weight t
                  ) ; end level-weight
                  f* m b
           ) ; end level
     ) ; end if
    ] ; end clause
    [else
     (define i* (fx- i wf
                ) ; end fx-
     ) ; end define
     (define wm (tree-weight m
                ) ; end tree-weight
     ) ; end define
     (cond
       [(fx< i* wm
        ) ; end fx<
        (define m* (tree-set id m i* x (fx+ d 1
                                       ) ; end fx+
                   ) ; end tree-set
        ) ; end define
        (if (eq? m m*
            ) ; end eq?
            t (level (level-weight t
                     ) ; end level-weight
                     f m* b
              ) ; end level
        ) ; end if
       ] ; end clause
       [else
        (define b* (chunk-descend-set id b (fx- i* wm
                                           ) ; end fx-
                                      x d
                   ) ; end chunk-descend-set
        ) ; end define
        (if (eq? b b*
            ) ; end eq?
            t (level (level-weight t
                     ) ; end level-weight
                     f m b*
              ) ; end level
        ) ; end if
       ] ; end else
     ) ; end cond
    ] ; end else
  ) ; end cond
) ; end define

;; ---------------------------------------------------------------------------
;; split

;; 三路分裂 (0 ≤ i < weight t): (values t1 e t2), e 为含权重下标 i 的条目
(define (tree-split3 id t i d
        ) ; end tree-split3
  (define f (level-front t
            ) ; end level-front
  ) ; end define
  (define m (level-middle t
            ) ; end level-middle
  ) ; end define
  (define b (level-back t
            ) ; end level-back
  ) ; end define
  (define wf (chunk-weight f
             ) ; end chunk-weight
  ) ; end define
  (define wm (tree-weight m
             ) ; end tree-weight
  ) ; end define
  (cond
    [(fx< i wf
     ) ; end fx<
     (define-values (c1 e c2
                    ) ; end c1
       (chunk-split3 f i d
       ) ; end chunk-split3
     ) ; end define-values
     (values (mk-level c1 the-empty empty-chunk
             ) ; end mk-level
             e
             (populate-front id (mk-level c2 m b
                                ) ; end mk-level
                             d
             ) ; end populate-front
     ) ; end values
    ] ; end clause
    [(fx>= i (fx+ wf wm
             ) ; end fx+
     ) ; end fx>=
     (define-values (c1 e c2
                    ) ; end c1
       (chunk-split3 b (fx- i (fx+ wf wm
                              ) ; end fx+
                       ) ; end fx-
                     d
       ) ; end chunk-split3
     ) ; end define-values
     (values (populate-back id (mk-level f m c1
                               ) ; end mk-level
                            d
             ) ; end populate-back
             e
             (mk-level c2 the-empty empty-chunk
             ) ; end mk-level
     ) ; end values
    ] ; end clause
    [else
     (define-values (m1 c m2
                    ) ; end m1
       (tree-split3 id m (fx- i wf
                         ) ; end fx-
                    (fx+ d 1
                    ) ; end fx+
       ) ; end tree-split3
     ) ; end define-values
     (define-values (c1 e c2
                    ) ; end c1
       (chunk-split3 c (fx- i (fx+ wf (tree-weight m1
                                      ) ; end tree-weight
                              ) ; end fx+
                       ) ; end fx-
                     d
       ) ; end chunk-split3
     ) ; end define-values
     (values (populate-back id (mk-level f m1 c1
                               ) ; end mk-level
                            d
             ) ; end populate-back
             e
             (populate-front id (mk-level c2 m2 b
                                ) ; end mk-level
                             d
             ) ; end populate-front
     ) ; end values
    ] ; end else
  ) ; end cond
) ; end define

;; 二路分裂: t1 权重 i
;; 二路分裂 (顶层, d=0): t1 权重 i。下标所在的叶块直接切成两个 view, 下标处的元素留在
;; 右半 (参考实现的 keep 方式), 不再做"三路 + push-front" —— 那一步要复制一个叶块。
(define (tree-split id t i d
        ) ; end tree-split
  (cond
    [(fx= i 0
     ) ; end fx=
     (values the-empty t
     ) ; end values
    ] ; end clause
    [(fx= i (tree-weight t
            ) ; end tree-weight
     ) ; end fx=
     (values t the-empty
     ) ; end values
    ] ; end clause
    ;; 调用方按另一个线程缩短序列之前读到的长度检查过 i (同时保证不对没有字段的
    ;; 空树做 level 访问)
    [(or (the-empty? t
         ) ; end the-empty?
         (fx< i 0
         ) ; end fx<
         (fx> i (tree-weight t
                ) ; end tree-weight
         ) ; end fx>
     ) ; end or
     (concurrent-modification
     ) ; end concurrent-modification
    ] ; end clause
    [else
     (define f (level-front t
               ) ; end level-front
     ) ; end define
     (define m (level-middle t
               ) ; end level-middle
     ) ; end define
     (define b (level-back t
               ) ; end level-back
     ) ; end define
     (define wf (chunk-weight f
                ) ; end chunk-weight
     ) ; end define
     (define wm (tree-weight m
                ) ; end tree-weight
     ) ; end define
     (cond
       [(fx< i wf
        ) ; end fx<
        (define-values (c1 c2
                       ) ; end c1
          (chunk-split2 f i
          ) ; end chunk-split2
        ) ; end define-values
        (values (mk-level c1 the-empty empty-chunk
                ) ; end mk-level
                (populate-front id (mk-level c2 m b
                                   ) ; end mk-level
                                d
                ) ; end populate-front
        ) ; end values
       ] ; end clause
       [(fx>= i (fx+ wf wm
                ) ; end fx+
        ) ; end fx>=
        (define-values (c1 c2
                       ) ; end c1
          (chunk-split2 b (fx- i (fx+ wf wm
                                 ) ; end fx+
                          ) ; end fx-
          ) ; end chunk-split2
        ) ; end define-values
        (values (populate-back id (mk-level f m c1
                                  ) ; end mk-level
                               d
                ) ; end populate-back
                (mk-level c2 the-empty empty-chunk
                ) ; end mk-level
        ) ; end values
       ] ; end clause
       [else
        (define-values (m1 c m2
                       ) ; end m1
          (tree-split3 id m (fx- i wf
                            ) ; end fx-
                       (fx+ d 1
                       ) ; end fx+
          ) ; end tree-split3
        ) ; end define-values
        (define-values (c1 c2
                       ) ; end c1
          (chunk-split2 c (fx- i (fx+ wf (tree-weight m1
                                         ) ; end tree-weight
                                 ) ; end fx+
                          ) ; end fx-
          ) ; end chunk-split2
        ) ; end define-values
        (values (populate-back id (mk-level f m1 c1
                                  ) ; end mk-level
                               d
                ) ; end populate-back
                (populate-front id (mk-level c2 m2 b
                                   ) ; end mk-level
                                d
                ) ; end populate-front
        ) ; end values
       ] ; end else
     ) ; end cond
    ] ; end else
  ) ; end cond
) ; end define

;; ---------------------------------------------------------------------------
;; concat / merge

(define (nonempty-chunks . cs
        ) ; end nonempty-chunks
  (let loop ([cs cs
             ] ; end cs
            ) ; end form
    (cond
      [(null? cs
       ) ; end null?
       '()
      ] ; end clause
      [(chunk-empty? (car cs
                     ) ; end car
       ) ; end chunk-empty?
       (loop (cdr cs
             ) ; end cdr
       ) ; end loop
      ] ; end clause
      [else (cons (car cs
                  ) ; end car
                  (loop (cdr cs
                        ) ; end cdr
                  ) ; end loop
            ) ; end cons
      ] ; end else
    ) ; end cond
  ) ; end let
) ; end define

(define (tree-concat id t1 t2 d
        ) ; end tree-concat
  (cond
    [(the-empty? t1
     ) ; end the-empty?
     t2
    ] ; end clause
    [(the-empty? t2
     ) ; end the-empty?
     t1
    ] ; end clause
    [else
     (define f1 (level-front t1
                ) ; end level-front
     ) ; end define
     (define b1 (level-back t1
                ) ; end level-back
     ) ; end define
     (define f2 (level-front t2
                ) ; end level-front
     ) ; end define
     (define b2 (level-back t2
                ) ; end level-back
     ) ; end define
     ;; 保证 f1、b2 非空 (交换时对应 middle 必为空)
     (define-values (f1* b1*
                    ) ; end f1*
       (if (chunk-empty? f1
           ) ; end chunk-empty?
           (values b1 f1
           ) ; end values
           (values f1 b1
           ) ; end values
       ) ; end if
     ) ; end define-values
     (define-values (f2* b2*
                    ) ; end f2*
       (if (chunk-empty? b2
           ) ; end chunk-empty?
           (values b2 f2
           ) ; end values
           (values f2 b2
           ) ; end values
       ) ; end if
     ) ; end define-values
     (define m (merge id (level-middle t1
                         ) ; end level-middle
                      (nonempty-chunks b1* f2*
                      ) ; end nonempty-chunks
                      (level-middle t2
                      ) ; end level-middle
                      (fx+ d 1
                      ) ; end fx+
               ) ; end merge
     ) ; end define
     (mk-level f1* m b2*
     ) ; end mk-level
    ] ; end else
  ) ; end cond
) ; end define

;; merge: 深度 d 的树 m1、m2 (条目 = 深度 d-1 的块) 与 ≤4 个非空块的列表 L,
;; 返回表示 m1 ; L ; m2 且满足密度不变量的树
;; merge: 深度 d 的树 m1、m2 (条目 = 深度 d-1 的块) 与 ≤4 个非空块的列表 L,
;; 返回表示 m1 ; L ; m2 且满足密度不变量的树
(define (merge id m1 L m2 d
        ) ; end merge
  (define dd (fx- d 1
             ) ; end fx-
  ) ; end define
  ; L 中块的深度
  (cond
    [(and (the-empty? m1
          ) ; end the-empty?
          (the-empty? m2
          ) ; end the-empty?
     ) ; end and
     (push-all-back id the-empty (chunk-fuse-list id L dd
                                 ) ; end chunk-fuse-list
                    d
     ) ; end push-all-back
    ] ; end clause
    [(the-empty? m1
     ) ; end the-empty?
     (define q (tree-first m2
               ) ; end tree-first
     ) ; end define
     (define L* (chunk-fuse-list id (append L (list q
                                              ) ; end list
                                    ) ; end append
                                 dd
                ) ; end chunk-fuse-list
     ) ; end define
     (define-values (init last
                    ) ; end init
       (split-last L*
       ) ; end split-last
     ) ; end define-values
     (push-all-front id (update-front id m2 last d
                        ) ; end update-front
                     init d
     ) ; end push-all-front
    ] ; end clause
    [(the-empty? m2
     ) ; end the-empty?
     (define p (tree-last m1
               ) ; end tree-last
     ) ; end define
     (define L* (chunk-fuse-list id (cons p L
                                    ) ; end cons
                                 dd
                ) ; end chunk-fuse-list
     ) ; end define
     (push-all-back id (update-back id m1 (car L*
                                          ) ; end car
                                    d
                       ) ; end update-back
                    (cdr L*
                    ) ; end cdr
                    d
     ) ; end push-all-back
    ] ; end clause
    [else
     (define p (tree-last m1
               ) ; end tree-last
     ) ; end define
     (define q (tree-first m2
               ) ; end tree-first
     ) ; end define
     (define cap (depth-cap dd
                 ) ; end depth-cap
     ) ; end define
     (cond
       ;; 常见情形: p、q 与 L 两端都融合不动 (块都接近满), 跳过 fuse/update 直接下沉 L
       [(and (pair? L
             ) ; end pair?
             (fx> (fx+ (chunk-length p
                       ) ; end chunk-length
                       (chunk-length (car L
                                     ) ; end car
                       ) ; end chunk-length
                  ) ; end fx+
                  cap
             ) ; end fx>
             (no-fusion? L cap
             ) ; end no-fusion?
             (fx> (fx+ (chunk-length (last-of L
                                     ) ; end last-of
                       ) ; end chunk-length
                       (chunk-length q
                       ) ; end chunk-length
                  ) ; end fx+
                  cap
             ) ; end fx>
        ) ; end and
        (merge-levels id m1 L m2 d
        ) ; end merge-levels
       ] ; end clause
       [else
        (define R (chunk-fuse-list id (cons p (append L (list q
                                                        ) ; end list
                                              ) ; end append
                                      ) ; end cons
                                   dd
                  ) ; end chunk-fuse-list
        ) ; end define
        (define m1* (update-back id m1 (car R
                                       ) ; end car
                                 d
                    ) ; end update-back
        ) ; end define
        (cond
          [(null? (cdr R
                  ) ; end cdr
           ) ; end null?
           ;; j = 1: q 被吸收进 m1 的末条目
           (define-values (_q m2*
                          ) ; end _q
             (tree-pop-front id m2 d
             ) ; end tree-pop-front
           ) ; end define-values
           (merge-levels id m1* '() m2* d
           ) ; end merge-levels
          ] ; end clause
          [else
           (define-values (mid last
                          ) ; end mid
             (split-last (cdr R
                         ) ; end cdr
             ) ; end split-last
           ) ; end define-values
           (merge-levels id m1* mid (update-front id m2 last d
                                    ) ; end update-front
                         d
           ) ; end merge-levels
          ] ; end else
        ) ; end cond
       ] ; end else
     ) ; end cond
    ] ; end else
  ) ; end cond
) ; end define

;; 相邻两块之和都 > cap (不会被融合)
(define (no-fusion? L cap
        ) ; end no-fusion?
  (let loop ([L L
             ] ; end L
            ) ; end form
    (cond
      [(or (null? L
           ) ; end null?
           (null? (cdr L
                  ) ; end cdr
           ) ; end null?
       ) ; end or
       #t
      ] ; end clause
      [(fx> (fx+ (chunk-length (car L
                               ) ; end car
                 ) ; end chunk-length
                 (chunk-length (cadr L
                               ) ; end cadr
                 ) ; end chunk-length
            ) ; end fx+
            cap
       ) ; end fx>
       (loop (cdr L
             ) ; end cdr
       ) ; end loop
      ] ; end clause
      [else #f
      ] ; end else
    ) ; end cond
  ) ; end let
) ; end define

(define (last-of L
        ) ; end last-of
  (if (null? (cdr L
             ) ; end cdr
      ) ; end null?
      (car L
      ) ; end car
      (last-of (cdr L
               ) ; end cdr
      ) ; end last-of
  ) ; end if
) ; end define

;; m1 非空; L' (≤4 个条目) 要插在 m1 与 m2 之间
(define (merge-levels id m1 L* m2 d
        ) ; end merge-levels
  (cond
    ;; m1 非空, 除非竞争撕裂的块权重之和为 0
    [(the-empty? m1
     ) ; end the-empty?
     (concurrent-modification
     ) ; end concurrent-modification
    ] ; end clause
    [(the-empty? m2
     ) ; end the-empty?
     (push-all-back id m1 L* d
     ) ; end push-all-back
    ] ; end clause
    [else
     (define F1 (level-front m1
                ) ; end level-front
     ) ; end define
     (define B1 (level-back m1
                ) ; end level-back
     ) ; end define
     (define F2 (level-front m2
                ) ; end level-front
     ) ; end define
     (define B2 (level-back m2
                ) ; end level-back
     ) ; end define
     (define-values (F1* B1*
                    ) ; end F1*
       (if (chunk-empty? F1
           ) ; end chunk-empty?
           (values B1 F1
           ) ; end values
           (values F1 B1
           ) ; end values
       ) ; end if
     ) ; end define-values
     (define-values (F2* B2*
                    ) ; end F2*
       (if (chunk-empty? B2
           ) ; end chunk-empty?
           (values B2 F2
           ) ; end values
           (values F2 B2
           ) ; end values
       ) ; end if
     ) ; end define-values
     ;; 把 L* 尽量塞进 B1*、F2*, 余下装新块
     (define-values (B1** rest1
                    ) ; end B1**
       (fill-back id B1* L* d
       ) ; end fill-back
     ) ; end define-values
     (define-values (F2** rest2
                    ) ; end F2**
       (fill-front id F2* (reverse rest1
                          ) ; end reverse
                   d
       ) ; end fill-front
     ) ; end define-values
     (define fresh (pack-fresh id rest2 d
                   ) ; end pack-fresh
     ) ; end define
     (define L** (nonempty-chunks* (append (list B1**
                                           ) ; end list
                                           fresh (list F2**
                                                 ) ; end list
                                   ) ; end append
                 ) ; end nonempty-chunks*
     ) ; end define
     (mk-level F1*
               (merge id (level-middle m1
                         ) ; end level-middle
                      L** (level-middle m2
                          ) ; end level-middle
                      (fx+ d 1
                      ) ; end fx+
               ) ; end merge
               B2*
     ) ; end mk-level
    ] ; end else
  ) ; end cond
) ; end define

(define (nonempty-chunks* cs
        ) ; end nonempty-chunks*
  (apply nonempty-chunks cs
  ) ; end apply
) ; end define

;; 把 items 依次 push-back 到块 c, 满则停; 返回 (values c' 剩余 items)
(define (fill-back id c items d
        ) ; end fill-back
  (let loop ([c c
             ] ; end c
             [items items
             ] ; end items
            ) ; end form
    (cond
      [(or (null? items
           ) ; end null?
           (chunk-full? c d
           ) ; end chunk-full?
       ) ; end or
       (values c items
       ) ; end values
      ] ; end clause
      [else (loop (chunk-push-back id c (car items
                                        ) ; end car
                                   (item-weight (car items
                                                ) ; end car
                                                d
                                   ) ; end item-weight
                                   d
                  ) ; end chunk-push-back
                  (cdr items
                  ) ; end cdr
            ) ; end loop
      ] ; end else
    ) ; end cond
  ) ; end let
) ; end define

;; items 已反序 (最后一个条目在前), 依次 push-front; 返回 (values c' 剩余 items 正序)
(define (fill-front id c rev-items d
        ) ; end fill-front
  (let loop ([c c
             ] ; end c
             [items rev-items
             ] ; end items
            ) ; end form
    (cond
      [(or (null? items
           ) ; end null?
           (chunk-full? c d
           ) ; end chunk-full?
       ) ; end or
       (values c (reverse items
                 ) ; end reverse
       ) ; end values
      ] ; end clause
      [else (loop (chunk-push-front id c (car items
                                         ) ; end car
                                    (item-weight (car items
                                                 ) ; end car
                                                 d
                                    ) ; end item-weight
                                    d
                  ) ; end chunk-push-front
                  (cdr items
                  ) ; end cdr
            ) ; end loop
      ] ; end else
    ) ; end cond
  ) ; end let
) ; end define

;; 把 ≤4 个条目装进新块 (每块 ≤ 容量), 返回块列表
(define (pack-fresh id items d
        ) ; end pack-fresh
  (define cap (depth-cap d
              ) ; end depth-cap
  ) ; end define
  (let loop ([items items
             ] ; end items
            ) ; end form
    (cond
      [(null? items
       ) ; end null?
       '()
      ] ; end clause
      [else
       (define-values (now later
                      ) ; end now
         (take-up-to items cap
         ) ; end take-up-to
       ) ; end define-values
       (cons (chunk-of-list id now (sum-weights now d
                                   ) ; end sum-weights
                            d
             ) ; end chunk-of-list
             (loop later
             ) ; end loop
       ) ; end cons
      ] ; end else
    ) ; end cond
  ) ; end let
) ; end define

(define (take-up-to xs n
        ) ; end take-up-to
  (let loop ([xs xs
             ] ; end xs
             [n n
             ] ; end n
             [acc '()
             ] ; end acc
            ) ; end form
    (if (or (null? xs
            ) ; end null?
            (fx= n 0
            ) ; end fx=
        ) ; end or
        (values (reverse acc
                ) ; end reverse
                xs
        ) ; end values
        (loop (cdr xs
              ) ; end cdr
          (fx- n 1
          ) ; end fx-
          (cons (car xs
                ) ; end car
                acc
          ) ; end cons
        ) ; end loop
    ) ; end if
  ) ; end let
) ; end define

(define (sum-weights items d
        ) ; end sum-weights
  (let loop ([items items
             ] ; end items
             [w 0
             ] ; end w
            ) ; end form
    (if (null? items
        ) ; end null?
        w (loop (cdr items
                ) ; end cdr
            (fx+ w (item-weight (car items
                                ) ; end car
                                d
                   ) ; end item-weight
            ) ; end fx+
          ) ; end loop
    ) ; end if
  ) ; end let
) ; end define

(define (split-last xs
        ) ; end split-last
  (let loop ([xs xs
             ] ; end xs
             [acc '()
             ] ; end acc
            ) ; end form
    (if (null? (cdr xs
               ) ; end cdr
        ) ; end null?
        (values (reverse acc
                ) ; end reverse
                (car xs
                ) ; end car
        ) ; end values
        (loop (cdr xs
              ) ; end cdr
          (cons (car xs
                ) ; end car
                acc
          ) ; end cons
        ) ; end loop
    ) ; end if
  ) ; end let
) ; end define

(define (push-all-back id t items d
        ) ; end push-all-back
  (let loop ([t t
             ] ; end t
             [items items
             ] ; end items
            ) ; end form
    (if (null? items
        ) ; end null?
        t
        (loop (tree-push-back id t (car items
                                   ) ; end car
                              (item-weight (car items
                                           ) ; end car
                                           d
                              ) ; end item-weight
                              d
              ) ; end tree-push-back
              (cdr items
              ) ; end cdr
        ) ; end loop
    ) ; end if
  ) ; end let
) ; end define

;; items 正序, 整体放到 t 前面
(define (push-all-front id t items d
        ) ; end push-all-front
  (let loop ([t t
             ] ; end t
             [items (reverse items
                    ) ; end reverse
             ] ; end items
            ) ; end form
    (if (null? items
        ) ; end null?
        t
        (loop (tree-push-front id t (car items
                                    ) ; end car
                               (item-weight (car items
                                            ) ; end car
                                            d
                               ) ; end item-weight
                               d
              ) ; end tree-push-front
              (cdr items
              ) ; end cdr
        ) ; end loop
    ) ; end if
  ) ; end let
) ; end define

;; ---------------------------------------------------------------------------
;; 遍历 (原子顺序)



;; 遍历 (原子顺序): 走分段游标, 段内是无分配的紧循环, 不为每层造闭包
;; 遍历 (原子顺序): 走分段游标, 段内是无分配的紧循环, 不为每层造闭包
(define (tree-for-each t d proc
        ) ; end tree-for-each
  (let loop ([cur (list (vector 'tree t d
                        ) ; end vector
                  ) ; end list
             ] ; end cur
            ) ; end form
    (define-values (v s e cur*
                   ) ; end v
      (cursor-next cur
      ) ; end cursor-next
    ) ; end define-values
    (when v
      (let seg ([i s
                ] ; end i
               ) ; end form
        (when (unsafe-fx< i e
              ) ; end unsafe-fx<
          (proc (checked-vref v i
                ) ; end checked-vref
          ) ; end proc
          (seg (unsafe-fx+ i 1
               ) ; end unsafe-fx+
          ) ; end seg
        ) ; end when
      ) ; end let
      (loop cur*
      ) ; end loop
    ) ; end when
  ) ; end let
) ; end define



(define (tree-fold t d proc acc
        ) ; end tree-fold
  (let loop ([cur (list (vector 'tree t d
                        ) ; end vector
                  ) ; end list
             ] ; end cur
             [acc acc
             ] ; end acc
            ) ; end form
    (define-values (v s e cur*
                   ) ; end v
      (cursor-next cur
      ) ; end cursor-next
    ) ; end define-values
    (if v
        (loop cur*
              (let seg ([i s
                        ] ; end i
                        [acc acc
                        ] ; end acc
                       ) ; end form
                (if (unsafe-fx< i e
                    ) ; end unsafe-fx<
                    (seg (unsafe-fx+ i 1
                         ) ; end unsafe-fx+
                         (proc (checked-vref v i
                               ) ; end checked-vref
                               acc
                         ) ; end proc
                    ) ; end seg
                    acc
                ) ; end if
              ) ; end let
        ) ; end loop
        acc
    ) ; end if
  ) ; end let
) ; end define

(define (tree->list t
        ) ; end tree->list
  (reverse (tree-fold t 0 cons '()
           ) ; end tree-fold
  ) ; end reverse
) ; end define

;; 按条目 (不下降到原子) 折叠
(define (tree-fold-items t proc acc
        ) ; end tree-fold-items
  (cond
    [(the-empty? t
     ) ; end the-empty?
     acc
    ] ; end clause
    [else
     (define a1 (chunk-fold (level-front t
                            ) ; end level-front
                            proc acc
                ) ; end chunk-fold
     ) ; end define
     (define a2 (tree-fold-items (level-middle t
                                 ) ; end level-middle
                                 (lambda (c acc
                                         ) ; end c
                                   (chunk-fold c proc acc
                                   ) ; end chunk-fold
                                 ) ; end lambda
                                 a1
                ) ; end tree-fold-items
     ) ; end define
     (chunk-fold (level-back t
                 ) ; end level-back
                 proc a2
     ) ; end chunk-fold
    ] ; end else
  ) ; end cond
) ; end define

;; ---------------------------------------------------------------------------
;; 不变量校验

(define (tree-check t d who [id #f
                            ] ; end id
        ) ; end tree-check
  (cond
    [(the-empty? t
     ) ; end the-empty?
     #t
    ] ; end clause
    [else
     (define f (level-front t
               ) ; end level-front
     ) ; end define
     (define m (level-middle t
               ) ; end level-middle
     ) ; end define
     (define b (level-back t
               ) ; end level-back
     ) ; end define
     (unless (fx> (level-weight t
                  ) ; end level-weight
                  0
             ) ; end fx>
       (error who "level with zero weight"
       ) ; end error
     ) ; end unless
     (when (or (chunk-empty? f
               ) ; end chunk-empty?
               (chunk-empty? b
               ) ; end chunk-empty?
           ) ; end or
       (unless (the-empty? m
               ) ; end the-empty?
         (error who "invariant 1 violated at depth ~a" d
         ) ; end error
       ) ; end unless
     ) ; end when
     (chunk-check f d who id
     ) ; end chunk-check
     (chunk-check b d who id
     ) ; end chunk-check
     (unless (fx= (level-weight t
                  ) ; end level-weight
                  (fx+ (chunk-weight f
                       ) ; end chunk-weight
                       (fx+ (tree-weight m
                            ) ; end tree-weight
                            (chunk-weight b
                            ) ; end chunk-weight
                       ) ; end fx+
                  ) ; end fx+
             ) ; end fx=
       (error who "level weight mismatch at depth ~a: level ~a front ~a middle ~a back ~a"
              d (level-weight t
                ) ; end level-weight
              (chunk-weight f
              ) ; end chunk-weight
              (tree-weight m
              ) ; end tree-weight
              (chunk-weight b
              ) ; end chunk-weight
       ) ; end error
     ) ; end unless
     (tree-check m (fx+ d 1
                   ) ; end fx+
                 who id
     ) ; end tree-check
     ;; 中段条目: 非空 + 密度
     (define cap (depth-cap d
                 ) ; end depth-cap
     ) ; end define
     (define prev-len
       (tree-fold-items m
                  (lambda (c prev
                          ) ; end c
                    (when (fx= 0 (chunk-length c
                                 ) ; end chunk-length
                          ) ; end fx=
                      (error who "invariant 2 violated at depth ~a" d
                      ) ; end error
                    ) ; end when
                    (unless (fx> (fx+ prev (chunk-length c
                                           ) ; end chunk-length
                                 ) ; end fx+
                                 cap
                            ) ; end fx>
                      (error who "invariant 3 violated at depth ~a: ~a + ~a"
                             d prev (chunk-length c
                                    ) ; end chunk-length
                      ) ; end error
                    ) ; end unless
                    (chunk-length c
                    ) ; end chunk-length
                  ) ; end lambda
                  cap
       ) ; end tree-fold-items
     ) ; end define
     (void prev-len
     ) ; end void
     #t
    ] ; end else
  ) ; end cond
) ; end define

;; ---------------------------------------------------------------------------
;; 顶层根: the-empty | vector (短) | level

(define (root-length r
        ) ; end root-length
  (cond
    [(the-empty? r
     ) ; end the-empty?
     0
    ] ; end clause
    [(vector? r
     ) ; end vector?
     (vector*-length r
     ) ; end vector*-length
    ] ; end clause
    [else (level-weight r
          ) ; end level-weight
    ] ; end else
  ) ; end cond
) ; end define

(define (root-empty? r
        ) ; end root-empty?
  (the-empty? r
  ) ; end the-empty?
) ; end define

;; 短向量 → 单块层
(define (short->level v
        ) ; end short->level
  (define n (vector*-length v
            ) ; end vector*-length
  ) ; end define
  (level n (chunk-from-vector none v 0 n n 0
           ) ; end chunk-from-vector
         the-empty empty-chunk
  ) ; end level
) ; end define

(define (root->level r
        ) ; end root->level
  (cond
    [(vector? r
     ) ; end vector?
     (short->level r
     ) ; end short->level
    ] ; end clause
    [else r
    ] ; end else
  ) ; end cond
) ; end define

;; 层 → 短向量 (weight ≤ SHORT-MAX)
(define (level->short t
        ) ; end level->short
  (define v (checked-make-vector (level-weight t
                                 ) ; end level-weight
            ) ; end checked-make-vector
  ) ; end define
  (tree-fold t 0 (lambda (x i
                         ) ; end x
                   (checked-vset! v i x
                   ) ; end checked-vset!
                   (fx+ i 1
                   ) ; end fx+
                 ) ; end lambda
             0
  ) ; end tree-fold
  v
) ; end define

;; 持久操作结果归一化: 空 → the-empty; 小 → 短向量
(define (root-normalize t
        ) ; end root-normalize
  (cond
    [(the-empty? t
     ) ; end the-empty?
     t
    ] ; end clause
    [(vector? t
     ) ; end vector?
     (if (fx= 0 (vector*-length t
                ) ; end vector*-length
         ) ; end fx=
         the-empty t
     ) ; end if
    ] ; end clause
    [(fx<= (level-weight t
           ) ; end level-weight
           SHORT-MAX
     ) ; end fx<=
     (level->short t
     ) ; end level->short
    ] ; end clause
    [else t
    ] ; end else
  ) ; end cond
) ; end define





;; 短向量 (≤ SHORT-MAX) 的 push/pop/set 用 vector*-append / vector*-copy / set/copy
;; 这些单原语 (memcpy), 比 make-vector + vector-copy! 快 2-3 倍
(define (root-push-front r x
        ) ; end root-push-front
  (cond
    [(the-empty? r
     ) ; end the-empty?
     (vector x
     ) ; end vector
    ] ; end clause
    [(vector? r
     ) ; end vector?
     (if (fx< (vector*-length r
              ) ; end vector*-length
              SHORT-MAX
         ) ; end fx<
         (vector*-append (vector x
                         ) ; end vector
                         r
         ) ; end vector*-append
         (tree-push-front #f (short->level r
                             ) ; end short->level
                          x 1 0
         ) ; end tree-push-front
     ) ; end if
    ] ; end clause
    [else (tree-push-front #f r x 1 0
          ) ; end tree-push-front
    ] ; end else
  ) ; end cond
) ; end define

(define (root-push-back r x
        ) ; end root-push-back
  (cond
    [(the-empty? r
     ) ; end the-empty?
     (vector x
     ) ; end vector
    ] ; end clause
    [(vector? r
     ) ; end vector?
     (if (fx< (vector*-length r
              ) ; end vector*-length
              SHORT-MAX
         ) ; end fx<
         (vector*-append r (vector x
                           ) ; end vector
         ) ; end vector*-append
         (tree-push-back #f (short->level r
                            ) ; end short->level
                         x 1 0
         ) ; end tree-push-back
     ) ; end if
    ] ; end clause
    [else (tree-push-back #f r x 1 0
          ) ; end tree-push-back
    ] ; end else
  ) ; end cond
) ; end define

;; 前提: 非空
;; 前提: 非空
(define (root-pop-front r
        ) ; end root-pop-front
  (cond
    [(vector? r
     ) ; end vector?
     (define n (vector*-length r
               ) ; end vector*-length
     ) ; end define
     (values (vector*-ref r 0
             ) ; end vector*-ref
             (if (fx= 1 n
                 ) ; end fx=
                 the-empty (vector*-copy r 1 n
                           ) ; end vector*-copy
             ) ; end if
     ) ; end values
    ] ; end clause
    [else
     (define-values (x t
                    ) ; end x
       (tree-pop-front #f r 0
       ) ; end tree-pop-front
     ) ; end define-values
     (values x (root-normalize t
               ) ; end root-normalize
     ) ; end values
    ] ; end else
  ) ; end cond
) ; end define

(define (root-pop-back r
        ) ; end root-pop-back
  (cond
    [(vector? r
     ) ; end vector?
     (define n (vector*-length r
               ) ; end vector*-length
     ) ; end define
     (values (vector*-ref r (fx- n 1
                            ) ; end fx-
             ) ; end vector*-ref
             (if (fx= 1 n
                 ) ; end fx=
                 the-empty (vector*-copy r 0 (fx- n 1
                                             ) ; end fx-
                           ) ; end vector*-copy
             ) ; end if
     ) ; end values
    ] ; end clause
    [else
     (define-values (x t
                    ) ; end x
       (tree-pop-back #f r 0
       ) ; end tree-pop-back
     ) ; end define-values
     (values x (root-normalize t
               ) ; end root-normalize
     ) ; end values
    ] ; end else
  ) ; end cond
) ; end define

(define (root-first r
        ) ; end root-first
  (if (vector? r
      ) ; end vector?
      (vector*-ref r 0
      ) ; end vector*-ref
      (tree-first r
      ) ; end tree-first
  ) ; end if
) ; end define

(define (root-last r
        ) ; end root-last
  (if (vector? r
      ) ; end vector?
      (vector*-ref r (fx- (vector*-length r
                          ) ; end vector*-length
                          1
                     ) ; end fx-
      ) ; end vector*-ref
      (tree-last r
      ) ; end tree-last
  ) ; end if
) ; end define

(define (root-ref r i
        ) ; end root-ref
  (if (vector? r
      ) ; end vector?
      (vector*-ref r i
      ) ; end vector*-ref
      (tree-ref r i 0
      ) ; end tree-ref
  ) ; end if
) ; end define

(define (root-set r i x
        ) ; end root-set
  (cond
    [(vector? r
     ) ; end vector?
     (checked-vset/copy r i x
     ) ; end checked-vset/copy
    ] ; end clause
    [else (tree-set #f r i x 0
          ) ; end tree-set
    ] ; end else
  ) ; end cond
) ; end define

(define (vector-copy v
        ) ; end vector-copy
  (vector*-copy v
  ) ; end vector*-copy
) ; end define

(define (subvector v s e
        ) ; end subvector
  (vector*-copy v s e
  ) ; end vector*-copy
) ; end define

;; → (values 左 右), 左长 i
(define (root-split r i
        ) ; end root-split
  (cond
    [(the-empty? r
     ) ; end the-empty?
     (values r r
     ) ; end values
    ] ; end clause
    [(vector? r
     ) ; end vector?
     (define n (vector*-length r
               ) ; end vector*-length
     ) ; end define
     (values (if (fx= i 0
                 ) ; end fx=
                 the-empty (subvector r 0 i
                           ) ; end subvector
             ) ; end if
             (if (fx= i n
                 ) ; end fx=
                 the-empty (subvector r i n
                           ) ; end subvector
             ) ; end if
     ) ; end values
    ] ; end clause
    [else
     (define-values (t1 t2
                    ) ; end t1
       (tree-split #f r i 0
       ) ; end tree-split
     ) ; end define-values
     (values (root-normalize t1
             ) ; end root-normalize
             (root-normalize t2
             ) ; end root-normalize
     ) ; end values
    ] ; end else
  ) ; end cond
) ; end define

(define (root-concat r1 r2
        ) ; end root-concat
  (cond
    [(the-empty? r1
     ) ; end the-empty?
     r2
    ] ; end clause
    [(the-empty? r2
     ) ; end the-empty?
     r1
    ] ; end clause
    [(and (vector? r1
          ) ; end vector?
          (vector? r2
          ) ; end vector?
          (fx<= (fx+ (vector*-length r1
                     ) ; end vector*-length
                     (vector*-length r2
                     ) ; end vector*-length
                ) ; end fx+
                SHORT-MAX
          ) ; end fx<=
     ) ; end and
     (define n1 (vector*-length r1
                ) ; end vector*-length
     ) ; end define
     (define v (make-vector (fx+ n1 (vector*-length r2
                                    ) ; end vector*-length
                            ) ; end fx+
                            #f
               ) ; end make-vector
     ) ; end define
     (vector-copy! v 0 r1
     ) ; end vector-copy!
     (vector-copy! v n1 r2
     ) ; end vector-copy!
     v
    ] ; end clause
    [else
     (tree-concat #f (root->level r1
                     ) ; end root->level
                  (root->level r2
                  ) ; end root->level
                  0
     ) ; end tree-concat
    ] ; end else
  ) ; end cond
) ; end define

;; [s, e) 子序列
(define (root-sublist r s e
        ) ; end root-sublist
  (define n (root-length r
            ) ; end root-length
  ) ; end define
  (cond
    [(and (fx= s 0
          ) ; end fx=
          (fx= e n
          ) ; end fx=
     ) ; end and
     r
    ] ; end clause
    [(fx= s e
     ) ; end fx=
     the-empty
    ] ; end clause
    [(vector? r
     ) ; end vector?
     (subvector r s e
     ) ; end subvector
    ] ; end clause
    [else
     (define-values (left rest
                    ) ; end left
       (if (fx= s 0
           ) ; end fx=
           (values the-empty r
           ) ; end values
           (tree-split #f r s 0
           ) ; end tree-split
       ) ; end if
     ) ; end define-values
     (define-values (mid right
                    ) ; end mid
       (if (fx= e n
           ) ; end fx=
           (values rest the-empty
           ) ; end values
           (tree-split #f rest (fx- e s
                               ) ; end fx-
                       0
           ) ; end tree-split
       ) ; end if
     ) ; end define-values
     (root-normalize mid
     ) ; end root-normalize
    ] ; end else
  ) ; end cond
) ; end define

(define (root-for-each r proc
        ) ; end root-for-each
  (let loop ([cur (root-cursor r
                  ) ; end root-cursor
             ] ; end cur
            ) ; end form
    (define-values (v s e cur*
                   ) ; end v
      (cursor-next cur
      ) ; end cursor-next
    ) ; end define-values
    (when v
      (let seg ([i s
                ] ; end i
               ) ; end form
        (when (unsafe-fx< i e
              ) ; end unsafe-fx<
          (proc (checked-vref v i
                ) ; end checked-vref
          ) ; end proc
          (seg (unsafe-fx+ i 1
               ) ; end unsafe-fx+
          ) ; end seg
        ) ; end when
      ) ; end let
      (loop cur*
      ) ; end loop
    ) ; end when
  ) ; end let
) ; end define

(define (root-fold r proc acc
        ) ; end root-fold
  (let loop ([cur (root-cursor r
                  ) ; end root-cursor
             ] ; end cur
             [acc acc
             ] ; end acc
            ) ; end form
    (define-values (v s e cur*
                   ) ; end v
      (cursor-next cur
      ) ; end cursor-next
    ) ; end define-values
    (if v
        (loop cur*
              (let seg ([i s
                        ] ; end i
                        [acc acc
                        ] ; end acc
                       ) ; end form
                (if (unsafe-fx< i e
                    ) ; end unsafe-fx<
                    (seg (unsafe-fx+ i 1
                         ) ; end unsafe-fx+
                         (proc (checked-vref v i
                               ) ; end checked-vref
                               acc
                         ) ; end proc
                    ) ; end seg
                    acc
                ) ; end if
              ) ; end let
        ) ; end loop
        acc
    ) ; end if
  ) ; end let
) ; end define

(define (root->list r
        ) ; end root->list
  (reverse (root-fold r cons '()
           ) ; end root-fold
  ) ; end reverse
) ; end define

(define (root->vector r
        ) ; end root->vector
  (cond
    [(vector? r
     ) ; end vector?
     (vector-copy r
     ) ; end vector-copy
    ] ; end clause
    [else
     (define v (checked-make-vector (root-length r
                                    ) ; end root-length
               ) ; end checked-make-vector
     ) ; end define
     (root-fold r (lambda (x i
                          ) ; end x
                    (checked-vset! v i x
                    ) ; end checked-vset!
                    (fx+ i 1
                    ) ; end fx+
                  ) ; end lambda
                0
     ) ; end root-fold
     v
    ] ; end else
  ) ; end cond
) ; end define

;; 批量构建: 满块直接装, O(n)
;; 批量构建, 自底向上: 叶块直接从 v 复制, 再把块逐层 16 个一组装成上层块, 不走 push。
;; 每层: 第一组做 front、最后一组做 back、中间各组 (都是满块, 满足密度不变量) 递归成 middle。
(define (vector->root v [start 0
                        ] ; end start
                      [end (vector*-length v
                           ) ; end vector*-length
                      ] ; end end
        ) ; end vector->root
  (define n (fx- end start
            ) ; end fx-
  ) ; end define
  (cond
    [(fx= n 0
     ) ; end fx=
     the-empty
    ] ; end clause
    [(fx<= n SHORT-MAX
     ) ; end fx<=
     (subvector v start end
     ) ; end subvector
    ] ; end clause
    [else
     (define id (make-owner
                ) ; end make-owner
     ) ; end define
     (define nleaves (fxquotient (fx+ n (fx- LEAF-CAP 1
                                        ) ; end fx-
                                 ) ; end fx+
                                 LEAF-CAP
                     ) ; end fxquotient
     ) ; end define
     (define leaves
       (build-vector nleaves
                     (lambda (k
                             ) ; end k
                       (define s (fx+ start (fx* k LEAF-CAP
                                            ) ; end fx*
                                 ) ; end fx+
                       ) ; end define
                       (chunk-of-items id v s (fxmin end (fx+ s LEAF-CAP
                                                         ) ; end fx+
                                              ) ; end fxmin
                                       0
                       ) ; end chunk-of-items
                     ) ; end lambda
       ) ; end build-vector
     ) ; end define
     (build-level id leaves n 0
     ) ; end build-level
    ] ; end else
  ) ; end cond
) ; end define

;; items: 深度 d 的块向量 (非空), w: 它们的总权重 → 深度 d 的树
(define (build-level id items w d
        ) ; end build-level
  (define k (vector*-length items
            ) ; end vector*-length
  ) ; end define
  (cond
    [(fx= k 1
     ) ; end fx=
     (level w (vector*-ref items 0
              ) ; end vector*-ref
            the-empty empty-chunk
     ) ; end level
    ] ; end clause
    [else
     (define f (vector*-ref items 0
               ) ; end vector*-ref
     ) ; end define
     (define b (vector*-ref items (fx- k 1
                                  ) ; end fx-
               ) ; end vector*-ref
     ) ; end define
     (define inner (fx- k 2
                   ) ; end fx-
     ) ; end define
      ; 中间条目数
     (define m
       (cond
         [(fx= inner 0
          ) ; end fx=
          the-empty
         ] ; end clause
         [else
          (define groups (fxquotient (fx+ inner (fx- NODE-CAP 1
                                                ) ; end fx-
                                     ) ; end fx+
                                     NODE-CAP
                         ) ; end fxquotient
          ) ; end define
          (define nodes
            (build-vector groups
                          (lambda (g
                                  ) ; end g
                            (define s (fx+ 1 (fx* g NODE-CAP
                                             ) ; end fx*
                                      ) ; end fx+
                            ) ; end define
                            (chunk-of-items id items s (fxmin (fx- k 1
                                                              ) ; end fx-
                                                              (fx+ s NODE-CAP
                                                              ) ; end fx+
                                                       ) ; end fxmin
                                            (fx+ d 1
                                            ) ; end fx+
                            ) ; end chunk-of-items
                          ) ; end lambda
            ) ; end build-vector
          ) ; end define
          (build-level id nodes
                       (fx- w (fx+ (chunk-weight f
                                   ) ; end chunk-weight
                                   (chunk-weight b
                                   ) ; end chunk-weight
                              ) ; end fx+
                       ) ; end fx-
                       (fx+ d 1
                       ) ; end fx+
          ) ; end build-level
         ] ; end else
       ) ; end cond
     ) ; end define
     (level w f m b
     ) ; end level
    ] ; end else
  ) ; end cond
) ; end define

;; 直接从列表装叶块 (不经过 list->vector), 再自底向上建树
(define (list->root lst
        ) ; end list->root
  (define n (length lst
            ) ; end length
  ) ; end define
  (cond
    [(fx= n 0
     ) ; end fx=
     the-empty
    ] ; end clause
    [(fx<= n SHORT-MAX
     ) ; end fx<=
     (list->vector lst
     ) ; end list->vector
    ] ; end clause
    [else
     (define id (make-owner
                ) ; end make-owner
     ) ; end define
     (define nleaves (fxquotient (fx+ n (fx- LEAF-CAP 1
                                        ) ; end fx-
                                 ) ; end fx+
                                 LEAF-CAP
                     ) ; end fxquotient
     ) ; end define
     (define leaves (make-vector nleaves #f
                    ) ; end make-vector
     ) ; end define
     (let loop ([lst lst
                ] ; end lst
                [k 0
                ] ; end k
                [left n
                ] ; end left
               ) ; end form
       (when (fx< k nleaves
             ) ; end fx<
         (define m (fxmin left LEAF-CAP
                   ) ; end fxmin
         ) ; end define
         (define data (make-vector LEAF-CAP #f
                      ) ; end make-vector
         ) ; end define
         (define rest
           (let fill ([lst lst
                      ] ; end lst
                      [i 0
                      ] ; end i
                     ) ; end form
             (if (fx< i m
                 ) ; end fx<
                 (begin (vector*-set! data i (car lst
                                             ) ; end car
                        ) ; end vector*-set!
                   (fill (cdr lst
                         ) ; end cdr
                         (fx+ i 1
                         ) ; end fx+
                   ) ; end fill
                 ) ; end begin
                 lst
             ) ; end if
           ) ; end let
         ) ; end define
         (vector*-set! leaves k (make-chunk (support data (pack 0 m
                                                          ) ; end pack
                                            ) ; end support
                                            0 m id m
                                ) ; end make-chunk
         ) ; end vector*-set!
         (loop rest (fx+ k 1
                    ) ; end fx+
           (fx- left m
           ) ; end fx-
         ) ; end loop
       ) ; end when
     ) ; end let
     (build-level id leaves n 0
     ) ; end build-level
    ] ; end else
  ) ; end cond
) ; end define

(define (root-check r who [id #f
                          ] ; end id
        ) ; end root-check
  (cond
    [(vector? r
     ) ; end vector?
     (unless (fx<= 1 (vector*-length r
                     ) ; end vector*-length
                   SHORT-MAX
             ) ; end fx<=
       (error who "short vector of length ~a" (vector*-length r
                                              ) ; end vector*-length
       ) ; end error
     ) ; end unless
     #t
    ] ; end clause
    [else (tree-check r 0 who id
          ) ; end tree-check
    ] ; end else
  ) ; end cond
) ; end define

;; ---------------------------------------------------------------------------
;; 分段游标: 把序列按连续向量段枚举, (values vec start end cursor') 或 #f
;;
;; todo 栈的项:
;;   (vector 'seg v s e)       直接产出的段
;;   (vector 'chunk c i d)     深度 d≥1 的块, 下一个待展开条目下标 i
;;   (vector 'tree t d)        深度 d 的树

(define (root-cursor r
        ) ; end root-cursor
  (cond
    [(the-empty? r
     ) ; end the-empty?
     '()
    ] ; end clause
    [(vector? r
     ) ; end vector?
     (list (vector 'seg r 0 (vector*-length r
                            ) ; end vector*-length
           ) ; end vector
     ) ; end list
    ] ; end clause
    [else (list (vector 'tree r 0
                ) ; end vector
          ) ; end list
    ] ; end else
  ) ; end cond
) ; end define

(define (push-chunk c d todo
        ) ; end push-chunk
  (cond
    [(chunk-empty? c
     ) ; end chunk-empty?
     todo
    ] ; end clause
    [(fx= d 0
     ) ; end fx=
     (append (map (lambda (seg
                          ) ; end seg
                    (vector 'seg (vector*-ref seg 0
                                 ) ; end vector*-ref
                            (vector*-ref seg 1
                            ) ; end vector*-ref
                            (vector*-ref seg 2
                            ) ; end vector*-ref
                    ) ; end vector
                  ) ; end lambda
                  (chunk-segments c
                  ) ; end chunk-segments
             ) ; end map
             todo
     ) ; end append
    ] ; end clause
    [else (cons (vector 'chunk c 0 d
                ) ; end vector
                todo
          ) ; end cons
    ] ; end else
  ) ; end cond
) ; end define

(define (cursor-next todo
        ) ; end cursor-next
  (cond
    [(null? todo
     ) ; end null?
     (values #f 0 0 '()
     ) ; end values
    ] ; end clause
    [else
     (define top (car todo
                 ) ; end car
     ) ; end define
     (define rest (cdr todo
                  ) ; end cdr
     ) ; end define
     (case (vector*-ref top 0
           ) ; end vector*-ref
       [(seg
        ) ; end seg
        (values (vector*-ref top 1
                ) ; end vector*-ref
                (vector*-ref top 2
                ) ; end vector*-ref
                (vector*-ref top 3
                ) ; end vector*-ref
                rest
        ) ; end values
       ] ; end clause
       [(chunk
        ) ; end chunk
        (define c (vector*-ref top 1
                  ) ; end vector*-ref
        ) ; end define
        (define i (vector*-ref top 2
                  ) ; end vector*-ref
        ) ; end define
        (define d (vector*-ref top 3
                  ) ; end vector*-ref
        ) ; end define
        (cond
          ;; fx>= 而非 fx=: 可变 sek 可在游标存活期间原地缩小块,
          ;; view 之外的槽不是块
          [(fx>= i (chunk-length c
                   ) ; end chunk-length
           ) ; end fx>=
           (cursor-next rest
           ) ; end cursor-next
          ] ; end clause
          [else
           (define rest* (cons (vector 'chunk c (fx+ i 1
                                                ) ; end fx+
                                       d
                               ) ; end vector
                               rest
                         ) ; end cons
           ) ; end define
           (cursor-next (push-chunk (chunk-ref c i
                                    ) ; end chunk-ref
                                    (fx- d 1
                                    ) ; end fx-
                                    rest*
                        ) ; end push-chunk
           ) ; end cursor-next
          ] ; end else
        ) ; end cond
       ] ; end clause
       [else
        (define t (vector*-ref top 1
                  ) ; end vector*-ref
        ) ; end define
        (define d (vector*-ref top 2
                  ) ; end vector*-ref
        ) ; end define
        (cond
          [(the-empty? t
           ) ; end the-empty?
           (cursor-next rest
           ) ; end cursor-next
          ] ; end clause
          [else
           (cursor-next
            (push-chunk (level-front t
                        ) ; end level-front
                        d
                        (cons (vector 'tree (level-middle t
                                            ) ; end level-middle
                                      (fx+ d 1
                                      ) ; end fx+
                              ) ; end vector
                              (push-chunk (level-back t
                                          ) ; end level-back
                                          d rest
                              ) ; end push-chunk
                        ) ; end cons
            ) ; end push-chunk
           ) ; end cursor-next
          ] ; end else
        ) ; end cond
       ] ; end else
     ) ; end case
    ] ; end else
  ) ; end cond
) ; end define
