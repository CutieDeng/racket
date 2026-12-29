#lang racket/base

;; racket/private/sek-chunk — 计算层: Sek 的块 (chunk)
;;
;; 一个块 = support (定容环形缓冲, 可被多个块共享) + view (support 上的一段区间)
;;        + owner (独占标记) + weight (块内条目的原子元素总数)。
;;
;; 三种原地更新路径 (论文 §3.3):
;;   - 独占 (owner eq? 当前 id): 直接改 support/view;
;;   - 单调: 共享块在 view 端与 support 端对齐且有空槽时, 用 CAS 认领 range 后写槽;
;;   - 其他: 复制到新 support, 新块归当前 id 独占。
;;
;; 深度约定: 深度 d 的块装"深度 d-1 的块", d=0 装原子; 条目权重 d=0 为 1,
;; 否则为子块 weight。容量 d=0 为 LEAF-CAP, 否则 NODE-CAP。
;;
;; 本模块无模块级可变状态 (empty-chunk 是只读哑块: 容量 0 的 support, 任何
;; push 都走复制路径, 不会写到它上面)。

(require racket/fixnum
         racket/unsafe/ops
         "sek-concurrent.rkt"
         racket/performance-hint
         (only-in racket/vector vector*-copy
         ) ; end only-in
) ; end require

(provide LEAF-CAP NODE-CAP SHORT-MAX MAXW-SHIFT
         depth-cap depth-maxw item-weight
         make-owner none
         support support? support-data support-range set-support-range!
         chunk chunk? chunk-support chunk-data chunk-vhead chunk-vsize chunk-owner chunk-weight
         set-chunk-vhead! set-chunk-vsize! set-chunk-weight!
         empty-chunk
         chunk-cap chunk-empty? chunk-full? chunk-length
         chunk-ref chunk-first chunk-last
         chunk-push-front chunk-push-back
         chunk-pop-front chunk-pop-back
         chunk-set
         chunk-singleton chunk-of-list chunk-of-items chunk-copy chunk-from-vector
         chunk-locate chunk-descend chunk-descend-set
         chunk-split3 chunk-split2 chunk-append chunk-fuse-list
         chunk-for-each chunk-fold chunk->list
         chunk-segments
         chunk-check
         make-chunk pack range-head range-size wrap+ wrap- copy-view!
) ; end provide

;; ---------------------------------------------------------------------------
;; 参数

;; 2026-11-13 本机实测 (ref/set/push 于 1e4、1e6): 128/16 (论文默认) 在
;; {128/16, 64/16, 32/32, 64/32, 128/32} 中各项最优或持平, 故采用。
(define LEAF-CAP 128
) ; end define
(define NODE-CAP 16
) ; end define
(define SHORT-MAX 32
) ; end define

(begin-encourage-inline
  (define (depth-cap d
          ) ; end depth-cap
    (if (unsafe-fx= d 0
        ) ; end unsafe-fx=
        LEAF-CAP NODE-CAP
    ) ; end if
  ) ; end define
) ; end begin-encourage-inline

;; MAXW[d]: 深度 d 的块中一个条目的最大权重 = LEAF-CAP * NODE-CAP^(d-1)
(define MAXW
  (let ([v (make-vector 64 (most-positive-fixnum
                           ) ; end most-positive-fixnum
           ) ; end make-vector
        ] ; end v
       ) ; end form
    (vector-set! v 0 1
    ) ; end vector-set!
    (let loop ([d 1
               ] ; end d
               [w LEAF-CAP
               ] ; end w
              ) ; end form
      (when (and (fx< d 64
                 ) ; end fx<
                 (fixnum? w
                 ) ; end fixnum?
            ) ; end and
        (vector-set! v d w
        ) ; end vector-set!
        (loop (fx+ d 1
              ) ; end fx+
          (* w NODE-CAP
          ) ; end *
        ) ; end loop
      ) ; end when
    ) ; end let
    v
  ) ; end let
) ; end define

(define (depth-maxw d
        ) ; end depth-maxw
  (vector*-ref MAXW d
  ) ; end vector*-ref
) ; end define

;; 容量为 2 的幂: packed 定位用移位代替除法。MAXW-SHIFT[d] = log2 MAXW[d]
(define LEAF-SHIFT (sub1 (integer-length LEAF-CAP
                         ) ; end integer-length
                   ) ; end sub1
) ; end define
(define NODE-SHIFT (sub1 (integer-length NODE-CAP
                         ) ; end integer-length
                   ) ; end sub1
) ; end define
(unless (and (fx= LEAF-CAP (fxlshift 1 LEAF-SHIFT
                           ) ; end fxlshift
             ) ; end fx=
             (fx= NODE-CAP (fxlshift 1 NODE-SHIFT
                           ) ; end fxlshift
             ) ; end fx=
        ) ; end and
  (error 'sek "chunk capacities must be powers of two"
  ) ; end error
) ; end unless
(define MAXW-SHIFT
  (let ([v (make-vector 64 0
           ) ; end make-vector
        ] ; end v
       ) ; end form
    (let loop ([d 1
               ] ; end d
               [sh LEAF-SHIFT
               ] ; end sh
              ) ; end form
      (when (fx< d 64
            ) ; end fx<
        (vector-set! v d sh
        ) ; end vector-set!
        (loop (fx+ d 1
              ) ; end fx+
          (fx+ sh NODE-SHIFT
          ) ; end fx+
        ) ; end loop
      ) ; end when
    ) ; end let
    v
  ) ; end let
) ; end define

;; ---------------------------------------------------------------------------
;; owner

(struct owner ()
) ; end struct
(define (make-owner
        ) ; end make-owner
  (owner
  ) ; end owner
) ; end define
(define none (owner
             ) ; end owner
) ; end define

;; 调用方 id 为 #f (持久模式) 时, 新块记为 none (永不被认作独占)
(define (own id
        ) ; end own
  (or id none
  ) ; end or
) ; end define

;; ---------------------------------------------------------------------------
;; support: 环形缓冲; range = head<<16 | size

;; 字段访问走 checked-field-ref / checked-field-set! (下同): 单线程时每个字段只会由
;; 构造放入声明类型的值, 但多个线程无同步地修改同一个 mutable-sek 时, 从槽里读出的
;; 值可能是被 pop 清成的 #f, 所以访问前查记录类型, 失败报并发修改 (见
;; sek-concurrent.rkt)。字段序号 = 定义顺序, 改字段须同步改宏。
(struct support (%data [%range #:mutable
                       ] ; end %range
                ) ; end %data
  #:authentic #:sealed
) ; end struct
(define-syntax-rule (support-data s
                    ) ; end support-data
  (checked-field-ref support? s 0
  ) ; end checked-field-ref
) ; end define-syntax-rule
(define-syntax-rule (support-range s
                    ) ; end support-range
  (checked-field-ref support? s 1
  ) ; end checked-field-ref
) ; end define-syntax-rule
(define-syntax-rule (set-support-range! s v
                    ) ; end set-support-range!
  (checked-field-set! support? s 1 v
  ) ; end checked-field-set!
) ; end define-syntax-rule

(begin-encourage-inline
  (define (pack head size
          ) ; end pack
    (unsafe-fxior (unsafe-fxlshift head 16
                  ) ; end unsafe-fxlshift
                  size
    ) ; end unsafe-fxior
  ) ; end define
  (define (range-head r
          ) ; end range-head
    (unsafe-fxrshift r 16
    ) ; end unsafe-fxrshift
  ) ; end define
  (define (range-size r
          ) ; end range-size
    (unsafe-fxand r #xFFFF
    ) ; end unsafe-fxand
  ) ; end define
) ; end begin-encourage-inline



(begin-encourage-inline
  (define (wrap+ i cap
          ) ; end wrap+
    (if (unsafe-fx>= i cap
        ) ; end unsafe-fx>=
        (unsafe-fx- i cap
        ) ; end unsafe-fx-
        i
    ) ; end if
  ) ; end define
) ; end begin-encourage-inline
(begin-encourage-inline
  (define (wrap- i cap
          ) ; end wrap-
    (if (unsafe-fx< i 0
        ) ; end unsafe-fx<
        (unsafe-fx+ i cap
        ) ; end unsafe-fx+
        i
    ) ; end if
  ) ; end define
) ; end begin-encourage-inline

;; ---------------------------------------------------------------------------
;; chunk

;; data 字段缓存 support 的向量 (support 的 data 不变), 省一次间接访问
;; data 字段缓存 support 的向量 (support 的 data 不变), 省一次间接访问
(struct chunk (%support %data [%vhead #:mutable
                              ] ; end %vhead
                        [%vsize #:mutable
                        ] ; end %vsize
                        %owner [%weight #:mutable
                               ] ; end %weight
              ) ; end %support
  #:authentic #:sealed
) ; end struct
(define-syntax-rule (chunk-support c
                    ) ; end chunk-support
  (checked-field-ref chunk? c 0
  ) ; end checked-field-ref
) ; end define-syntax-rule
(define-syntax-rule (chunk-data c
                    ) ; end chunk-data
  (checked-field-ref chunk? c 1
  ) ; end checked-field-ref
) ; end define-syntax-rule
(define-syntax-rule (chunk-vhead c
                    ) ; end chunk-vhead
  (checked-field-ref chunk? c 2
  ) ; end checked-field-ref
) ; end define-syntax-rule
(define-syntax-rule (chunk-vsize c
                    ) ; end chunk-vsize
  (checked-field-ref chunk? c 3
  ) ; end checked-field-ref
) ; end define-syntax-rule
(define-syntax-rule (chunk-owner c
                    ) ; end chunk-owner
  (checked-field-ref chunk? c 4
  ) ; end checked-field-ref
) ; end define-syntax-rule
(define-syntax-rule (chunk-weight c
                    ) ; end chunk-weight
  (checked-field-ref chunk? c 5
  ) ; end checked-field-ref
) ; end define-syntax-rule
(define-syntax-rule (set-chunk-vhead! c v
                    ) ; end set-chunk-vhead!
  (checked-field-set! chunk? c 2 v
  ) ; end checked-field-set!
) ; end define-syntax-rule
(define-syntax-rule (set-chunk-vsize! c v
                    ) ; end set-chunk-vsize!
  (checked-field-set! chunk? c 3 v
  ) ; end checked-field-set!
) ; end define-syntax-rule
(define-syntax-rule (set-chunk-weight! c v
                    ) ; end set-chunk-weight!
  (checked-field-set! chunk? c 5 v
  ) ; end checked-field-set!
) ; end define-syntax-rule

(define (make-chunk s vhead vsize owner weight
        ) ; end make-chunk
  (chunk s (support-data s
           ) ; end support-data
         vhead vsize owner weight
  ) ; end chunk
) ; end define

(define empty-chunk (make-chunk (support (vector
                                         ) ; end vector
                                         0
                                ) ; end support
                                0 0 none 0
                    ) ; end make-chunk
) ; end define

(begin-encourage-inline
  (define (item-weight x d
          ) ; end item-weight
    (if (unsafe-fx= d 0
        ) ; end unsafe-fx=
        1 (chunk-weight x
          ) ; end chunk-weight
    ) ; end if
  ) ; end define
) ; end begin-encourage-inline

(begin-encourage-inline
  (define (chunk-cap c
          ) ; end chunk-cap
    (unsafe-vector*-length (chunk-data c
                           ) ; end chunk-data
    ) ; end unsafe-vector*-length
  ) ; end define
) ; end begin-encourage-inline
(begin-encourage-inline
  (define (chunk-empty? c
          ) ; end chunk-empty?
    (unsafe-fx= 0 (chunk-vsize c
                  ) ; end chunk-vsize
    ) ; end unsafe-fx=
  ) ; end define
) ; end begin-encourage-inline
(begin-encourage-inline
  (define (chunk-length c
          ) ; end chunk-length
    (chunk-vsize c
    ) ; end chunk-vsize
  ) ; end define
) ; end begin-encourage-inline
(begin-encourage-inline
  (define (chunk-full? c d
          ) ; end chunk-full?
    (unsafe-fx= (chunk-vsize c
                ) ; end chunk-vsize
                (if (unsafe-fx= d 0
                    ) ; end unsafe-fx=
                    LEAF-CAP NODE-CAP
                ) ; end if
    ) ; end unsafe-fx=
  ) ; end define
) ; end begin-encourage-inline

;; 跨模块内联的前提是函数体自包含 (不再调用本模块的其他函数), 所以 slot 与 chunk-ref
;; 各自展开 wrap+ 的逻辑, 不互相调用。
(begin-encourage-inline
  (define (slot c i
          ) ; end slot
    (define j (unsafe-fx+ (chunk-vhead c
                          ) ; end chunk-vhead
                          i
              ) ; end unsafe-fx+
    ) ; end define
    (define cap (unsafe-vector*-length (chunk-data c
                                       ) ; end chunk-data
                ) ; end unsafe-vector*-length
    ) ; end define
    (if (unsafe-fx>= j cap
        ) ; end unsafe-fx>=
        (unsafe-fx- j cap
        ) ; end unsafe-fx-
        j
    ) ; end if
  ) ; end define

  ;; 前提: 0 ≤ i < vsize (内部调用方保证)
  (define (chunk-ref c i
          ) ; end chunk-ref
    (define d (chunk-data c
              ) ; end chunk-data
    ) ; end define
    (define j (unsafe-fx+ (chunk-vhead c
                          ) ; end chunk-vhead
                          i
              ) ; end unsafe-fx+
    ) ; end define
    (define cap (unsafe-vector*-length d
                ) ; end unsafe-vector*-length
    ) ; end define
    (checked-vref d (if (unsafe-fx>= j cap
                              ) ; end unsafe-fx>=
                              (unsafe-fx- j cap
                              ) ; end unsafe-fx-
                              j
                          ) ; end if
    ) ; end checked-vref
  ) ; end define
) ; end begin-encourage-inline

(begin-encourage-inline
  (define (chunk-first c
          ) ; end chunk-first
    (checked-vref (chunk-data c
                        ) ; end chunk-data
                        (chunk-vhead c
                        ) ; end chunk-vhead
    ) ; end checked-vref
  ) ; end define
  (define (chunk-last c
          ) ; end chunk-last
    (define d (chunk-data c
              ) ; end chunk-data
    ) ; end define
    (define j (unsafe-fx+ (chunk-vhead c
                          ) ; end chunk-vhead
                          (unsafe-fx- (chunk-vsize c
                                      ) ; end chunk-vsize
                                      1
                          ) ; end unsafe-fx-
              ) ; end unsafe-fx+
    ) ; end define
    (define cap (unsafe-vector*-length d
                ) ; end unsafe-vector*-length
    ) ; end define
    (checked-vref d (if (unsafe-fx>= j cap
                              ) ; end unsafe-fx>=
                              (unsafe-fx- j cap
                              ) ; end unsafe-fx-
                              j
                          ) ; end if
    ) ; end checked-vref
  ) ; end define
) ; end begin-encourage-inline


;; 把 (data, h, n, cap) 环形区间的 n 个槽复制到 dest 的 [at, at+n)
(define (copy-view! data h n cap dest at
        ) ; end copy-view!
  (cond
    [(fx= n 0
     ) ; end fx=
     (void
     ) ; end void
    ] ; end clause
    ;; h 与 n 来自可能被竞争撕裂的字段: 报并发修改, 不报 vector-copy! 的下标错误
    [(not (and (fx> n 0
               ) ; end fx>
               (fx<= n cap
               ) ; end fx<=
               (fx>= h 0
               ) ; end fx>=
               (fx< h cap
               ) ; end fx<
               (fx>= at 0
               ) ; end fx>=
               (fx<= (fx+ at n
                     ) ; end fx+
                     (vector-length dest
                     ) ; end vector-length
               ) ; end fx<=
          ) ; end and
     ) ; end not
     (concurrent-modification
     ) ; end concurrent-modification
    ] ; end clause
    [(fx<= (fx+ h n
           ) ; end fx+
           cap
     ) ; end fx<=
     (vector-copy! dest at data h (fx+ h n
                                  ) ; end fx+
     ) ; end vector-copy!
    ] ; end clause
    [else
     (define k (fx- cap h
               ) ; end fx-
     ) ; end define
     (vector-copy! dest at data h cap
     ) ; end vector-copy!
     (vector-copy! dest (fx+ at k
                        ) ; end fx+
                   data 0 (fx- n k
                          ) ; end fx-
     ) ; end vector-copy!
    ] ; end else
  ) ; end cond
) ; end define

;; 新建独占块, 容量 (depth-cap d), 内容 = c 的 view (前置 extra-front 个空位)
;; 复制成独占新块: 容量相同时整块 vector*-copy (memcpy, 比 make-vector+copy 快 ~40%),
;; 保持 head 不变, 再把 view 之外的槽清成 #f (不保留已弹出元素); 容量不同 (哑块) 时
;; 退回 make-vector + 分段复制, head 归 0。
;; 复制成独占新块: 容量相同时整块 vector*-copy (memcpy), 保持 head 不变; 容量不同 (哑块) 时
;; 退回 make-vector + 分段复制, head 归 0。view 之外的槽不清: 它们引用的值本来就被原
;; support 留着 (持久 pop 只收缩 view), 清槽每次要多写 cap-n 个字。
(define (fresh-from c d id
        ) ; end fresh-from
  (define n (chunk-vsize c
            ) ; end chunk-vsize
  ) ; end define
  (define h (chunk-vhead c
            ) ; end chunk-vhead
  ) ; end define
  (define data (chunk-data c
               ) ; end chunk-data
  ) ; end define
  (define cap (depth-cap d
              ) ; end depth-cap
  ) ; end define
  (cond
    [(unsafe-fx= (unsafe-vector*-length data
                 ) ; end unsafe-vector*-length
                 cap
     ) ; end unsafe-fx=
     (make-chunk (support (vector*-copy data
                          ) ; end vector*-copy
                          (pack h n
                          ) ; end pack
                 ) ; end support
                 h n (own id
                     ) ; end own
                 (chunk-weight c
                 ) ; end chunk-weight
     ) ; end make-chunk
    ] ; end clause
    [else
     (define data* (make-vector cap #f
                   ) ; end make-vector
     ) ; end define
     (copy-view! data h n (unsafe-vector*-length data
                          ) ; end unsafe-vector*-length
                 data* 0
     ) ; end copy-view!
     (make-chunk (support data* (pack 0 n
                                ) ; end pack
                 ) ; end support
                 0 n (own id
                     ) ; end own
                 (chunk-weight c
                 ) ; end chunk-weight
     ) ; end make-chunk
    ] ; end else
  ) ; end cond
) ; end define

(define (chunk-copy id c d
        ) ; end chunk-copy
  (fresh-from c d id
  ) ; end fresh-from
) ; end define

(define (chunk-singleton id x w d
        ) ; end chunk-singleton
  (define data (make-vector (depth-cap d
                            ) ; end depth-cap
                            #f
               ) ; end make-vector
  ) ; end define
  (vector*-set! data 0 x
  ) ; end vector*-set!
  (make-chunk (support data (pack 0 1
                            ) ; end pack
              ) ; end support
              0 1 (own id
                  ) ; end own
              w
  ) ; end make-chunk
) ; end define

;; 新独占块 = v[start, end) 的复制 (条目数 ≤ 容量), w: 总权重
(define (chunk-from-vector id v start end w d
        ) ; end chunk-from-vector
  (define n (fx- end start
            ) ; end fx-
  ) ; end define
  (define data (make-vector (depth-cap d
                            ) ; end depth-cap
                            #f
               ) ; end make-vector
  ) ; end define
  (vector-copy! data 0 v start end
  ) ; end vector-copy!
  (make-chunk (support data (pack 0 n
                            ) ; end pack
              ) ; end support
              0 n (own id
                  ) ; end own
              w
  ) ; end make-chunk
) ; end define

;; items: 条目列表 (长度 ≤ 容量), w: 总权重
;; items: 条目列表 (长度 ≤ 容量), w: 总权重
(define (chunk-of-list id items w d
        ) ; end chunk-of-list
  (define data (make-vector (depth-cap d
                            ) ; end depth-cap
                            #f
               ) ; end make-vector
  ) ; end define
  (define n
    (let loop ([items items
               ] ; end items
               [i 0
               ] ; end i
              ) ; end form
      (cond
        [(null? items
         ) ; end null?
         i
        ] ; end clause
        [else (vector*-set! data i (car items
                                   ) ; end car
              ) ; end vector*-set!
              (loop (cdr items
                    ) ; end cdr
                (fx+ i 1
                ) ; end fx+
              ) ; end loop
        ] ; end else
      ) ; end cond
    ) ; end let
  ) ; end define
  (make-chunk (support data (pack 0 n
                            ) ; end pack
              ) ; end support
              0 n (own id
                  ) ; end own
              w
  ) ; end make-chunk
) ; end define

;; 新独占块 = 向量 items 的 [s, e) 段 (深度 d 的条目, 条目数 ≤ 容量), 权重现算
(define (chunk-of-items id items s e d
        ) ; end chunk-of-items
  (define n (fx- e s
            ) ; end fx-
  ) ; end define
  (define data (make-vector (depth-cap d
                            ) ; end depth-cap
                            #f
               ) ; end make-vector
  ) ; end define
  (vector-copy! data 0 items s e
  ) ; end vector-copy!
  (define w
    (if (fx= d 0
        ) ; end fx=
        n
        (let loop ([i s
                   ] ; end i
                   [w 0
                   ] ; end w
                  ) ; end form
          (if (fx< i e
              ) ; end fx<
              (loop (fx+ i 1
                    ) ; end fx+
                (fx+ w (chunk-weight (vector*-ref items i
                                     ) ; end vector*-ref
                       ) ; end chunk-weight
                ) ; end fx+
              ) ; end loop
              w
          ) ; end if
        ) ; end let
    ) ; end if
  ) ; end define
  (make-chunk (support data (pack 0 n
                            ) ; end pack
              ) ; end support
              0 n (own id
                  ) ; end own
              w
  ) ; end make-chunk
) ; end define

;; ---------------------------------------------------------------------------
;; push

;; 前提: 块未满 (调用方保证)
(begin-encourage-inline
  (define (chunk-push-back id c x w d
          ) ; end chunk-push-back
    (if (eq? (chunk-owner c
             ) ; end chunk-owner
             id
        ) ; end eq?
        (owned-push-back! c x w
        ) ; end owned-push-back!
        (persistent-push-back id c x w d
        ) ; end persistent-push-back
    ) ; end if
  ) ; end define
) ; end begin-encourage-inline

;; 独占块原地追加 (调用方保证未满)
(begin-encourage-inline
  (define (owned-push-back! c x w
          ) ; end owned-push-back!
    (define s (chunk-support c
              ) ; end chunk-support
    ) ; end define
    (define data (chunk-data c
                 ) ; end chunk-data
    ) ; end define
    (define cap (unsafe-vector*-length data
                ) ; end unsafe-vector*-length
    ) ; end define
    (define h (chunk-vhead c
              ) ; end chunk-vhead
    ) ; end define
    (define n (chunk-vsize c
              ) ; end chunk-vsize
    ) ; end define
    (define j (unsafe-fx+ h n
              ) ; end unsafe-fx+
    ) ; end define
    (checked-vset! data (if (unsafe-fx>= j cap
                                  ) ; end unsafe-fx>=
                                  (unsafe-fx- j cap
                                  ) ; end unsafe-fx-
                                  j
                              ) ; end if
                         x
    ) ; end checked-vset!
    (set-support-range! s (pack h (unsafe-fx+ n 1
                                  ) ; end unsafe-fx+
                          ) ; end pack
    ) ; end set-support-range!
    (set-chunk-vsize! c (unsafe-fx+ n 1
                        ) ; end unsafe-fx+
    ) ; end set-chunk-vsize!
    (set-chunk-weight! c (unsafe-fx+ (chunk-weight c
                                     ) ; end chunk-weight
                                     w
                         ) ; end unsafe-fx+
    ) ; end set-chunk-weight!
    c
  ) ; end define
) ; end begin-encourage-inline

;; 共享块: 对齐则 CAS 认领后单调写入, 否则复制
(define (persistent-push-back id c x w d
        ) ; end persistent-push-back
  (define s (chunk-support c
            ) ; end chunk-support
  ) ; end define
  (define data (chunk-data c
               ) ; end chunk-data
  ) ; end define
  (define cap (unsafe-vector*-length data
              ) ; end unsafe-vector*-length
  ) ; end define
  (define h (chunk-vhead c
            ) ; end chunk-vhead
  ) ; end define
  (define n (chunk-vsize c
            ) ; end chunk-vsize
  ) ; end define
  (define back (wrap+ (unsafe-fx+ h n
                      ) ; end unsafe-fx+
                      cap
               ) ; end wrap+
  ) ; end define
  (let retry ()
    (define r (support-range s
              ) ; end support-range
    ) ; end define
    (define rh (range-head r
               ) ; end range-head
    ) ; end define
    (define rn (range-size r
               ) ; end range-size
    ) ; end define
    (cond
      [(and (unsafe-fx< rn cap
            ) ; end unsafe-fx<
            (unsafe-fx= back (wrap+ (unsafe-fx+ rh rn
                                    ) ; end unsafe-fx+
                                    cap
                             ) ; end wrap+
            ) ; end unsafe-fx=
       ) ; end and
       (cond
         [(checked-field-cas! support? s 1 r (pack rh (unsafe-fx+ rn 1
                                              ) ; end unsafe-fx+
                                     ) ; end pack
          ) ; end checked-field-cas!
          (checked-vset! data back x
          ) ; end checked-vset!
          (make-chunk s h (unsafe-fx+ n 1
                          ) ; end unsafe-fx+
                      none (unsafe-fx+ (chunk-weight c
                                       ) ; end chunk-weight
                                       w
                           ) ; end unsafe-fx+
          ) ; end make-chunk
         ] ; end clause
         [else (retry
               ) ; end retry
         ] ; end else
       ) ; end cond
      ] ; end clause
      [else (owned-push-back! (fresh-from c d id
                              ) ; end fresh-from
                              x w
            ) ; end owned-push-back!
      ] ; end else
    ) ; end cond
  ) ; end let
) ; end define

(begin-encourage-inline
  (define (chunk-push-front id c x w d
          ) ; end chunk-push-front
    (if (eq? (chunk-owner c
             ) ; end chunk-owner
             id
        ) ; end eq?
        (owned-push-front! c x w
        ) ; end owned-push-front!
        (persistent-push-front id c x w d
        ) ; end persistent-push-front
    ) ; end if
  ) ; end define
) ; end begin-encourage-inline

(begin-encourage-inline
  (define (owned-push-front! c x w
          ) ; end owned-push-front!
    (define s (chunk-support c
              ) ; end chunk-support
    ) ; end define
    (define data (chunk-data c
                 ) ; end chunk-data
    ) ; end define
    (define cap (unsafe-vector*-length data
                ) ; end unsafe-vector*-length
    ) ; end define
    (define h0 (unsafe-fx- (chunk-vhead c
                           ) ; end chunk-vhead
                           1
               ) ; end unsafe-fx-
    ) ; end define
    (define h (if (unsafe-fx< h0 0
                  ) ; end unsafe-fx<
                  (unsafe-fx+ h0 cap
                  ) ; end unsafe-fx+
                  h0
              ) ; end if
    ) ; end define
    (define n (chunk-vsize c
              ) ; end chunk-vsize
    ) ; end define
    (checked-vset! data h x
    ) ; end checked-vset!
    (set-support-range! s (pack h (unsafe-fx+ n 1
                                  ) ; end unsafe-fx+
                          ) ; end pack
    ) ; end set-support-range!
    (set-chunk-vhead! c h
    ) ; end set-chunk-vhead!
    (set-chunk-vsize! c (unsafe-fx+ n 1
                        ) ; end unsafe-fx+
    ) ; end set-chunk-vsize!
    (set-chunk-weight! c (unsafe-fx+ (chunk-weight c
                                     ) ; end chunk-weight
                                     w
                         ) ; end unsafe-fx+
    ) ; end set-chunk-weight!
    c
  ) ; end define
) ; end begin-encourage-inline

(define (persistent-push-front id c x w d
        ) ; end persistent-push-front
  (define s (chunk-support c
            ) ; end chunk-support
  ) ; end define
  (define data (chunk-data c
               ) ; end chunk-data
  ) ; end define
  (define cap (unsafe-vector*-length data
              ) ; end unsafe-vector*-length
  ) ; end define
  (define h (chunk-vhead c
            ) ; end chunk-vhead
  ) ; end define
  (define n (chunk-vsize c
            ) ; end chunk-vsize
  ) ; end define
  (let retry ()
    (define r (support-range s
              ) ; end support-range
    ) ; end define
    (define rh (range-head r
               ) ; end range-head
    ) ; end define
    (define rn (range-size r
               ) ; end range-size
    ) ; end define
    (cond
      [(and (unsafe-fx< rn cap
            ) ; end unsafe-fx<
            (unsafe-fx= h rh
            ) ; end unsafe-fx=
       ) ; end and
       (define h* (wrap- (unsafe-fx- rh 1
                         ) ; end unsafe-fx-
                         cap
                  ) ; end wrap-
       ) ; end define
       (cond
         [(checked-field-cas! support? s 1 r (pack h* (unsafe-fx+ rn 1
                                              ) ; end unsafe-fx+
                                     ) ; end pack
          ) ; end checked-field-cas!
          (checked-vset! data h* x
          ) ; end checked-vset!
          (make-chunk s h* (unsafe-fx+ n 1
                           ) ; end unsafe-fx+
                      none (unsafe-fx+ (chunk-weight c
                                       ) ; end chunk-weight
                                       w
                           ) ; end unsafe-fx+
          ) ; end make-chunk
         ] ; end clause
         [else (retry
               ) ; end retry
         ] ; end else
       ) ; end cond
      ] ; end clause
      [else (owned-push-front! (fresh-from c d id
                               ) ; end fresh-from
                               x w
            ) ; end owned-push-front!
      ] ; end else
    ) ; end cond
  ) ; end let
) ; end define

;; ---------------------------------------------------------------------------
;; pop  → (values x c')
;; 前提: 块非空

(begin-encourage-inline
  (define (chunk-pop-front id c d
          ) ; end chunk-pop-front
    (if (eq? (chunk-owner c
             ) ; end chunk-owner
             id
        ) ; end eq?
        (owned-pop-front! c d
        ) ; end owned-pop-front!
        (persistent-pop-front c d
        ) ; end persistent-pop-front
    ) ; end if
  ) ; end define
) ; end begin-encourage-inline

(define (owned-pop-front! c d
        ) ; end owned-pop-front!
  (define data (chunk-data c
               ) ; end chunk-data
  ) ; end define
  (define h (chunk-vhead c
            ) ; end chunk-vhead
  ) ; end define
  (define n (chunk-vsize c
            ) ; end chunk-vsize
  ) ; end define
  ;; 前提非空; 空块只能来自另一个线程的 pop (尺寸只读一次)
  (unless (fx> n 0
          ) ; end fx>
    (concurrent-modification
    ) ; end concurrent-modification
  ) ; end unless
  (define x (checked-vref data h
            ) ; end checked-vref
  ) ; end define
  (checked-vset! data h #f
  ) ; end checked-vset!
  (define h* (wrap+ (unsafe-fx+ h 1
                    ) ; end unsafe-fx+
                    (unsafe-vector*-length data
                    ) ; end unsafe-vector*-length
             ) ; end wrap+
  ) ; end define
  (set-support-range! (chunk-support c
                      ) ; end chunk-support
                      (pack h* (unsafe-fx- n 1
                               ) ; end unsafe-fx-
                      ) ; end pack
  ) ; end set-support-range!
  (set-chunk-vhead! c h*
  ) ; end set-chunk-vhead!
  (set-chunk-vsize! c (unsafe-fx- n 1
                      ) ; end unsafe-fx-
  ) ; end set-chunk-vsize!
  (set-chunk-weight! c (unsafe-fx- (chunk-weight c
                                   ) ; end chunk-weight
                                   (item-weight x d
                                   ) ; end item-weight
                       ) ; end unsafe-fx-
  ) ; end set-chunk-weight!
  (values x c
  ) ; end values
) ; end define

(define (persistent-pop-front c d
        ) ; end persistent-pop-front
  (define h (chunk-vhead c
            ) ; end chunk-vhead
  ) ; end define
  (define n (chunk-vsize c
            ) ; end chunk-vsize
  ) ; end define
  ;; 前提非空; 空块只能来自另一个线程的 pop (尺寸只读一次)
  (unless (fx> n 0
          ) ; end fx>
    (concurrent-modification
    ) ; end concurrent-modification
  ) ; end unless
  (define x (checked-vref (chunk-data c
                                ) ; end chunk-data
                                h
            ) ; end checked-vref
  ) ; end define
  (if (unsafe-fx= n 1
      ) ; end unsafe-fx=
      (values x empty-chunk
      ) ; end values
      (values x (chunk (chunk-support c
                       ) ; end chunk-support
                       (chunk-data c
                       ) ; end chunk-data
                       (wrap+ (unsafe-fx+ h 1
                              ) ; end unsafe-fx+
                              (depth-cap d
                              ) ; end depth-cap
                       ) ; end wrap+
                       (unsafe-fx- n 1
                       ) ; end unsafe-fx-
                       none
                       (unsafe-fx- (chunk-weight c
                                   ) ; end chunk-weight
                                   (item-weight x d
                                   ) ; end item-weight
                       ) ; end unsafe-fx-
                ) ; end chunk
      ) ; end values
  ) ; end if
) ; end define

(begin-encourage-inline
  (define (chunk-pop-back id c d
          ) ; end chunk-pop-back
    (if (eq? (chunk-owner c
             ) ; end chunk-owner
             id
        ) ; end eq?
        (owned-pop-back! c d
        ) ; end owned-pop-back!
        (persistent-pop-back c d
        ) ; end persistent-pop-back
    ) ; end if
  ) ; end define
) ; end begin-encourage-inline

(define (owned-pop-back! c d
        ) ; end owned-pop-back!
  (define data (chunk-data c
               ) ; end chunk-data
  ) ; end define
  (define h (chunk-vhead c
            ) ; end chunk-vhead
  ) ; end define
  (define n (chunk-vsize c
            ) ; end chunk-vsize
  ) ; end define
  ;; 前提非空; 空块只能来自另一个线程的 pop (尺寸只读一次)
  (unless (fx> n 0
          ) ; end fx>
    (concurrent-modification
    ) ; end concurrent-modification
  ) ; end unless
  (define i (wrap+ (unsafe-fx+ h (unsafe-fx- n 1
                                 ) ; end unsafe-fx-
                   ) ; end unsafe-fx+
                   (unsafe-vector*-length data
                   ) ; end unsafe-vector*-length
            ) ; end wrap+
  ) ; end define
  (define x (checked-vref data i
            ) ; end checked-vref
  ) ; end define
  (checked-vset! data i #f
  ) ; end checked-vset!
  (set-support-range! (chunk-support c
                      ) ; end chunk-support
                      (pack h (unsafe-fx- n 1
                              ) ; end unsafe-fx-
                      ) ; end pack
  ) ; end set-support-range!
  (set-chunk-vsize! c (unsafe-fx- n 1
                      ) ; end unsafe-fx-
  ) ; end set-chunk-vsize!
  (set-chunk-weight! c (unsafe-fx- (chunk-weight c
                                   ) ; end chunk-weight
                                   (item-weight x d
                                   ) ; end item-weight
                       ) ; end unsafe-fx-
  ) ; end set-chunk-weight!
  (values x c
  ) ; end values
) ; end define

(define (persistent-pop-back c d
        ) ; end persistent-pop-back
  (define h (chunk-vhead c
            ) ; end chunk-vhead
  ) ; end define
  (define n (chunk-vsize c
            ) ; end chunk-vsize
  ) ; end define
  ;; 前提非空; 空块只能来自另一个线程的 pop (尺寸只读一次)
  (unless (fx> n 0
          ) ; end fx>
    (concurrent-modification
    ) ; end concurrent-modification
  ) ; end unless
  (define x (checked-vref (chunk-data c
                                ) ; end chunk-data
                                (wrap+ (unsafe-fx+ h (unsafe-fx- n 1
                                                     ) ; end unsafe-fx-
                                       ) ; end unsafe-fx+
                                       (depth-cap d
                                       ) ; end depth-cap
                                ) ; end wrap+
            ) ; end checked-vref
  ) ; end define
  (if (unsafe-fx= n 1
      ) ; end unsafe-fx=
      (values x empty-chunk
      ) ; end values
      (values x (chunk (chunk-support c
                       ) ; end chunk-support
                       (chunk-data c
                       ) ; end chunk-data
                       h (unsafe-fx- n 1
                         ) ; end unsafe-fx-
                       none
                       (unsafe-fx- (chunk-weight c
                                   ) ; end chunk-weight
                                   (item-weight x d
                                   ) ; end item-weight
                       ) ; end unsafe-fx-
                ) ; end chunk
      ) ; end values
  ) ; end if
) ; end define

;; ---------------------------------------------------------------------------
;; set: 替换第 i 个条目

(define (chunk-set id c i x d
        ) ; end chunk-set
  (define old (chunk-ref c i
              ) ; end chunk-ref
  ) ; end define
  (define dw (unsafe-fx- (item-weight x d
                         ) ; end item-weight
                         (item-weight old d
                         ) ; end item-weight
             ) ; end unsafe-fx-
  ) ; end define
  (cond
    [(eq? (chunk-owner c
          ) ; end chunk-owner
          id
     ) ; end eq?
     (checked-vset! (chunk-data c
                          ) ; end chunk-data
                          (slot c i
                          ) ; end slot
                          x
     ) ; end checked-vset!
     (set-chunk-weight! c (unsafe-fx+ (chunk-weight c
                                      ) ; end chunk-weight
                                      dw
                          ) ; end unsafe-fx+
     ) ; end set-chunk-weight!
     c
    ] ; end clause
    ;; 写回同一值: 不复制 (参考实现 set_shared 的同一性快路径)
    [(and (eq? x old
          ) ; end eq?
          (unsafe-fx= dw 0
          ) ; end unsafe-fx=
     ) ; end and
     c
    ] ; end clause
    [else
     (define data (chunk-data c
                  ) ; end chunk-data
     ) ; end define
     (define n (chunk-vsize c
               ) ; end chunk-vsize
     ) ; end define
     (define h (chunk-vhead c
               ) ; end chunk-vhead
     ) ; end define
     (cond
       [(unsafe-fx= (unsafe-vector*-length data
                    ) ; end unsafe-vector*-length
                    (depth-cap d
                    ) ; end depth-cap
        ) ; end unsafe-fx=
        ;; 复制+写入一个原语完成 (view 外的槽不清, 同 fresh-from)
        (make-chunk (support (checked-vset/copy data (slot c i
                                                           ) ; end slot
                                                      x
                             ) ; end checked-vset/copy
                             (pack h n
                             ) ; end pack
                    ) ; end support
                    h n (own id
                        ) ; end own
                    (unsafe-fx+ (chunk-weight c
                                ) ; end chunk-weight
                                dw
                    ) ; end unsafe-fx+
        ) ; end make-chunk
       ] ; end clause
       [else
        (define c* (fresh-from c d id
                   ) ; end fresh-from
        ) ; end define
        (checked-vset! (chunk-data c*
                             ) ; end chunk-data
                             (slot c* i
                             ) ; end slot
                             x
        ) ; end checked-vset!
        (set-chunk-weight! c* (unsafe-fx+ (chunk-weight c
                                          ) ; end chunk-weight
                                          dw
                              ) ; end unsafe-fx+
        ) ; end set-chunk-weight!
        c*
       ] ; end else
     ) ; end cond
    ] ; end else
  ) ; end cond
) ; end define

;; ---------------------------------------------------------------------------
;; 按权重定位 (d ≥ 1): 返回 (values 条目下标 q, 条目内偏移 j)

(define (chunk-locate c i d
        ) ; end chunk-locate
  (define n (chunk-vsize c
            ) ; end chunk-vsize
  ) ; end define
  (define sh (checked-vref MAXW-SHIFT d
             ) ; end checked-vref
  ) ; end define
  (cond
    [(unsafe-fx= (chunk-weight c
                 ) ; end chunk-weight
                 (unsafe-fxlshift n sh
                 ) ; end unsafe-fxlshift
     ) ; end unsafe-fx=
     ; packed
     (values (unsafe-fxrshift i sh
             ) ; end unsafe-fxrshift
             (unsafe-fxand i (unsafe-fx- (unsafe-fxlshift 1 sh
                                         ) ; end unsafe-fxlshift
                                         1
                             ) ; end unsafe-fx-
             ) ; end unsafe-fxand
     ) ; end values
    ] ; end clause
    [else
     (let loop ([q 0
                ] ; end q
                [i i
                ] ; end i
               ) ; end form
       (define w (chunk-weight (chunk-ref c q
                               ) ; end chunk-ref
                 ) ; end chunk-weight
       ) ; end define
       (if (unsafe-fx< i w
           ) ; end unsafe-fx<
           (values q i
           ) ; end values
           (loop (unsafe-fx+ q 1
                 ) ; end unsafe-fx+
             (unsafe-fx- i w
             ) ; end unsafe-fx-
           ) ; end loop
       ) ; end if
     ) ; end let
    ] ; end else
  ) ; end cond
) ; end define

;; 取深度 d 的块 c 中第 i 个原子
;; 取深度 d 的块 c 中第 i 个原子。packed 情形内联 (移位定位), 避免每层一次多值返回;
;; 只有非 packed 块才走 chunk-locate 的线性扫描。
(define (chunk-descend c i d
        ) ; end chunk-descend
  (let loop ([c c
             ] ; end c
             [i i
             ] ; end i
             [d d
             ] ; end d
            ) ; end form
    (cond
      [(unsafe-fx= d 0
       ) ; end unsafe-fx=
       (chunk-ref c i
       ) ; end chunk-ref
      ] ; end clause
      [else
       (define sh (checked-vref MAXW-SHIFT d
                  ) ; end checked-vref
       ) ; end define
       (cond
         [(unsafe-fx= (chunk-weight c
                      ) ; end chunk-weight
                      (unsafe-fxlshift (chunk-vsize c
                                       ) ; end chunk-vsize
                                       sh
                      ) ; end unsafe-fxlshift
          ) ; end unsafe-fx=
          (loop (chunk-ref c (unsafe-fxrshift i sh
                             ) ; end unsafe-fxrshift
                ) ; end chunk-ref
                (unsafe-fxand i (unsafe-fx- (unsafe-fxlshift 1 sh
                                            ) ; end unsafe-fxlshift
                                            1
                                ) ; end unsafe-fx-
                ) ; end unsafe-fxand
                (unsafe-fx- d 1
                ) ; end unsafe-fx-
          ) ; end loop
         ] ; end clause
         [else
          (define-values (q j
                         ) ; end q
            (chunk-locate c i d
            ) ; end chunk-locate
          ) ; end define-values
          (loop (chunk-ref c q
                ) ; end chunk-ref
            j (unsafe-fx- d 1
              ) ; end unsafe-fx-
          ) ; end loop
         ] ; end else
       ) ; end cond
      ] ; end else
    ) ; end cond
  ) ; end let
) ; end define

;; 把第 i 个原子替换为 x; 权重不变。原地成功时返回同一块 (eq?)。
(define (chunk-descend-set id c i x d
        ) ; end chunk-descend-set
  (cond
    [(fx= d 0
     ) ; end fx=
     (chunk-set id c i x 0
     ) ; end chunk-set
    ] ; end clause
    [else
     (define-values (q j
                    ) ; end q
       (chunk-locate c i d
       ) ; end chunk-locate
     ) ; end define-values
     (define sub (chunk-ref c q
                 ) ; end chunk-ref
     ) ; end define
     (define sub* (chunk-descend-set id sub j x (fx- d 1
                                                ) ; end fx-
                  ) ; end chunk-descend-set
     ) ; end define
     (if (eq? sub sub*
         ) ; end eq?
         c
         (chunk-set id c q sub* d
         ) ; end chunk-set
     ) ; end if
    ] ; end else
  ) ; end cond
) ; end define

;; ---------------------------------------------------------------------------
;; 分裂 / 拼接

;; 共享 support 的 view (start, len 为条目计数)
;; 共享 support 的 view (start, len 为条目计数)。只读 chunk 记录本身: 容量取 depth-cap,
;; data 指针从记录的缓存字段拿, 不碰 support 记录也不碰 data 向量 (大序列随机 split 时
;; 那两个对象几乎必然缓存不命中, 实测 1e6 时 split 的一半时间花在这里)。
(define (chunk-view c start len w d
        ) ; end chunk-view
  ;; view 不越出 c 的 view; 只有竞争下的长度会违反
  (unless (and (fx>= start 0
               ) ; end fx>=
               (fx>= len 0
               ) ; end fx>=
               (fx<= (fx+ start len
                     ) ; end fx+
                     (chunk-vsize c
                     ) ; end chunk-vsize
               ) ; end fx<=
          ) ; end and
    (concurrent-modification
    ) ; end concurrent-modification
  ) ; end unless
  (if (fx= len 0
      ) ; end fx=
      empty-chunk
      (chunk (chunk-support c
             ) ; end chunk-support
             (chunk-data c
             ) ; end chunk-data
             (wrap+ (fx+ (chunk-vhead c
                         ) ; end chunk-vhead
                         start
                    ) ; end fx+
                    (depth-cap d
                    ) ; end depth-cap
             ) ; end wrap+
             len none w
      ) ; end chunk
  ) ; end if
) ; end define

;; 三路分裂: 权重下标 i 所在条目 e, 其前的条目 c1, 其后的条目 c2
;; 三路分裂: 权重下标 i 所在条目 e, 其前的条目 c1, 其后的条目 c2
;; 三路分裂: 权重下标 i 所在条目 e, 其前的条目 c1, 其后的条目 c2
(define (chunk-split3 c i d
        ) ; end chunk-split3
  (define n (chunk-vsize c
            ) ; end chunk-vsize
  ) ; end define
  (cond
    [(fx= d 0
     ) ; end fx=
     (values (chunk-view c 0 i i d
             ) ; end chunk-view
             (chunk-ref c i
             ) ; end chunk-ref
             (chunk-view c (fx+ i 1
                           ) ; end fx+
                         (fx- n (fx+ i 1
                                ) ; end fx+
                         ) ; end fx-
                         (fx- n (fx+ i 1
                                ) ; end fx+
                         ) ; end fx-
                         d
             ) ; end chunk-view
     ) ; end values
    ] ; end clause
    [else
     (define-values (q j
                    ) ; end q
       (chunk-locate c i d
       ) ; end chunk-locate
     ) ; end define-values
     (define e (chunk-ref c q
               ) ; end chunk-ref
     ) ; end define
     (define w1 (fx- i j
                ) ; end fx-
     ) ; end define
     (values (chunk-view c 0 q w1 d
             ) ; end chunk-view
             e
             (chunk-view c (fx+ q 1
                           ) ; end fx+
                         (fx- n (fx+ q 1
                                ) ; end fx+
                         ) ; end fx-
                         (fx- (chunk-weight c
                              ) ; end chunk-weight
                              (fx+ w1 (chunk-weight e
                                      ) ; end chunk-weight
                              ) ; end fx+
                         ) ; end fx-
                         d
             ) ; end chunk-view
     ) ; end values
    ] ; end else
  ) ; end cond
) ; end define

;; 二路分裂 (仅深度 0): [0, i) 与 [i, n), 两个共享 support 的 view, 不复制


;; 二路分裂 (仅深度 0): [0, i) 与 [i, n), 两个共享 support 的 view, 不复制
;; 二路分裂 (仅深度 0): [0, i) 与 [i, n), 两个共享 support 的 view, 不复制
(define (chunk-split2 c i
        ) ; end chunk-split2
  (define n (chunk-vsize c
            ) ; end chunk-vsize
  ) ; end define
  (values (chunk-view c 0 i i 0
          ) ; end chunk-view
          (chunk-view c i (fx- n i
                          ) ; end fx-
                      (fx- n i
                      ) ; end fx-
                      0
          ) ; end chunk-view
  ) ; end values
) ; end define

;; 新独占块 = a 的条目 ++ b 的条目 (前提: 总数 ≤ 容量)
;; 新独占块 = a 的条目 ++ b 的条目 (前提: 总数 ≤ 容量)。a 的 view 从槽 0 连续且容量相同时,
;; 整块 vector*-copy 起步 (省掉 make-vector 的填充), 再接上 b。
(define (chunk-append id a b d
        ) ; end chunk-append
  (define na (chunk-vsize a
             ) ; end chunk-vsize
  ) ; end define
  (define nb (chunk-vsize b
             ) ; end chunk-vsize
  ) ; end define
  (define cap (depth-cap d
              ) ; end depth-cap
  ) ; end define
  (define adata (chunk-data a
                ) ; end chunk-data
  ) ; end define
  (define data
    (cond
      [(and (unsafe-fx= (chunk-vhead a
                        ) ; end chunk-vhead
                        0
            ) ; end unsafe-fx=
            (unsafe-fx= (unsafe-vector*-length adata
                        ) ; end unsafe-vector*-length
                        cap
            ) ; end unsafe-fx=
       ) ; end and
       (define v (vector*-copy adata
                 ) ; end vector*-copy
       ) ; end define
       ;; a 的 view 之外、b 要占的位置之后的槽清掉
       (let loop ([q (unsafe-fx+ na nb
                     ) ; end unsafe-fx+
                  ] ; end q
                 ) ; end form
         (when (unsafe-fx< q cap
               ) ; end unsafe-fx<
           (checked-vset! v q #f
           ) ; end checked-vset!
           (loop (unsafe-fx+ q 1
                 ) ; end unsafe-fx+
           ) ; end loop
         ) ; end when
       ) ; end let
       v
      ] ; end clause
      [else
       (define v (make-vector cap #f
                 ) ; end make-vector
       ) ; end define
       (copy-view! adata (chunk-vhead a
                         ) ; end chunk-vhead
                   na (unsafe-vector*-length adata
                      ) ; end unsafe-vector*-length
                   v 0
       ) ; end copy-view!
       v
      ] ; end else
    ) ; end cond
  ) ; end define
  (copy-view! (chunk-data b
              ) ; end chunk-data
              (chunk-vhead b
              ) ; end chunk-vhead
              nb (chunk-cap b
                 ) ; end chunk-cap
              data na
  ) ; end copy-view!
  (make-chunk (support data (pack 0 (unsafe-fx+ na nb
                                    ) ; end unsafe-fx+
                            ) ; end pack
              ) ; end support
              0 (unsafe-fx+ na nb
                ) ; end unsafe-fx+
              (own id
              ) ; end own
              (unsafe-fx+ (chunk-weight a
                          ) ; end chunk-weight
                          (chunk-weight b
                          ) ; end chunk-weight
              ) ; end unsafe-fx+
  ) ; end make-chunk
) ; end define

;; 从左到右贪心融合相邻可合并 (和 ≤ 容量) 的块; 输入块非空
;; 结果中相邻两块条目数之和 > 容量 (密度不变量)
(define (chunk-fuse-list id cs d
        ) ; end chunk-fuse-list
  (define cap (depth-cap d
              ) ; end depth-cap
  ) ; end define
  (cond
    [(null? cs
     ) ; end null?
     '()
    ] ; end clause
    [else
     (let loop ([acc (car cs
                     ) ; end car
                ] ; end acc
                [cs (cdr cs
                    ) ; end cdr
                ] ; end cs
                [out '()
                ] ; end out
               ) ; end form
       (cond
         [(null? cs
          ) ; end null?
          (reverse (cons acc out
                   ) ; end cons
          ) ; end reverse
         ] ; end clause
         [(fx<= (fx+ (chunk-vsize acc
                     ) ; end chunk-vsize
                     (chunk-vsize (car cs
                                  ) ; end car
                     ) ; end chunk-vsize
                ) ; end fx+
                cap
          ) ; end fx<=
          (loop (chunk-append id acc (car cs
                                     ) ; end car
                              d
                ) ; end chunk-append
            (cdr cs
            ) ; end cdr
            out
          ) ; end loop
         ] ; end clause
         [else (loop (car cs
                     ) ; end car
                 (cdr cs
                 ) ; end cdr
                 (cons acc out
                 ) ; end cons
               ) ; end loop
         ] ; end else
       ) ; end cond
     ) ; end let
    ] ; end else
  ) ; end cond
) ; end define

;; ---------------------------------------------------------------------------
;; 遍历条目

(define (chunk-for-each c proc
        ) ; end chunk-for-each
  (define data (chunk-data c
               ) ; end chunk-data
  ) ; end define
  (define cap (vector*-length data
              ) ; end vector*-length
  ) ; end define
  (define h (chunk-vhead c
            ) ; end chunk-vhead
  ) ; end define
  (define n (chunk-vsize c
            ) ; end chunk-vsize
  ) ; end define
  (let loop ([q 0
             ] ; end q
            ) ; end form
    (when (fx< q n
          ) ; end fx<
      (proc (vector*-ref data (wrap+ (fx+ h q
                                     ) ; end fx+
                                     cap
                              ) ; end wrap+
            ) ; end vector*-ref
      ) ; end proc
      (loop (fx+ q 1
            ) ; end fx+
      ) ; end loop
    ) ; end when
  ) ; end let
) ; end define

(define (chunk-fold c proc acc
        ) ; end chunk-fold
  (define data (chunk-data c
               ) ; end chunk-data
  ) ; end define
  (define cap (vector*-length data
              ) ; end vector*-length
  ) ; end define
  (define h (chunk-vhead c
            ) ; end chunk-vhead
  ) ; end define
  (define n (chunk-vsize c
            ) ; end chunk-vsize
  ) ; end define
  (let loop ([q 0
             ] ; end q
             [acc acc
             ] ; end acc
            ) ; end form
    (if (fx< q n
        ) ; end fx<
        (loop (fx+ q 1
              ) ; end fx+
          (proc (vector*-ref data (wrap+ (fx+ h q
                                         ) ; end fx+
                                         cap
                                  ) ; end wrap+
                ) ; end vector*-ref
                acc
          ) ; end proc
        ) ; end loop
        acc
    ) ; end if
  ) ; end let
) ; end define

(define (chunk->list c
        ) ; end chunk->list
  (reverse (chunk-fold c cons '()
           ) ; end chunk-fold
  ) ; end reverse
) ; end define

;; 把 view 拆成 1 或 2 个连续段 (vector start end), 供游标按段遍历
(define (chunk-segments c
        ) ; end chunk-segments
  (define data (chunk-data c
               ) ; end chunk-data
  ) ; end define
  (define cap (vector*-length data
              ) ; end vector*-length
  ) ; end define
  (define h (chunk-vhead c
            ) ; end chunk-vhead
  ) ; end define
  (define n (chunk-vsize c
            ) ; end chunk-vsize
  ) ; end define
  (cond
    [(fx= n 0
     ) ; end fx=
     '()
    ] ; end clause
    ;; 游标的消费方 (racket/sek 的 for 子句) 不查下标, 竞争撕裂的 view 不能交给它们
    [(not (and (fx> n 0
               ) ; end fx>
               (fx<= n cap
               ) ; end fx<=
               (fx>= h 0
               ) ; end fx>=
               (fx< h cap
               ) ; end fx<
          ) ; end and
     ) ; end not
     (concurrent-modification
     ) ; end concurrent-modification
    ] ; end clause
    [(fx<= (fx+ h n
           ) ; end fx+
           cap
     ) ; end fx<=
     (list (vector data h (fx+ h n
                          ) ; end fx+
           ) ; end vector
     ) ; end list
    ] ; end clause
    [else (list (vector data h cap
                ) ; end vector
                (vector data 0 (fx- n (fx- cap h
                                      ) ; end fx-
                               ) ; end fx-
                ) ; end vector
          ) ; end list
    ] ; end else
  ) ; end cond
) ; end define

;; ---------------------------------------------------------------------------
;; 不变量校验 (测试用): 权重一致、view ⊆ range、独占块 view = range

(define (chunk-check c d who [id #f
                             ] ; end id
        ) ; end chunk-check
  (define n (chunk-vsize c
            ) ; end chunk-vsize
  ) ; end define
  (define cap (chunk-cap c
              ) ; end chunk-cap
  ) ; end define
  (unless (or (eq? c empty-chunk
              ) ; end eq?
              (fx= cap (depth-cap d
                       ) ; end depth-cap
              ) ; end fx=
          ) ; end or
    (error who "chunk capacity ~a at depth ~a" cap d
    ) ; end error
  ) ; end unless
  (unless (fx<= n cap
          ) ; end fx<=
    (error who "view larger than capacity"
    ) ; end error
  ) ; end unless
  (define r (support-range (chunk-support c
                           ) ; end chunk-support
            ) ; end support-range
  ) ; end define
  (define rh (range-head r
             ) ; end range-head
  ) ; end define
  (define rn (range-size r
             ) ; end range-size
  ) ; end define
  ;; view 必须落在 range 内 (环形)
  (unless (fx= n 0
          ) ; end fx=
    (define off (wrap- (fx- (chunk-vhead c
                            ) ; end chunk-vhead
                            rh
                       ) ; end fx-
                       cap
                ) ; end wrap-
    ) ; end define
    (unless (fx<= (fx+ off n
                  ) ; end fx+
                  rn
            ) ; end fx<=
      (error who "view outside support range: vhead ~a vsize ~a head ~a size ~a"
             (chunk-vhead c
             ) ; end chunk-vhead
             n rh rn
      ) ; end error
    ) ; end unless
  ) ; end unless
  ;; 独占块: view 与 range 重合
  (when (and id (eq? (chunk-owner c
                     ) ; end chunk-owner
                     id
                ) ; end eq?
        ) ; end and
    (unless (and (fx= (chunk-vhead c
                      ) ; end chunk-vhead
                      rh
                 ) ; end fx=
                 (fx= n rn
                 ) ; end fx=
            ) ; end and
      (error who "owned chunk whose view differs from its support range"
      ) ; end error
    ) ; end unless
  ) ; end when
  (define w
    (chunk-fold c (lambda (x acc
                          ) ; end x
                    (fx+ acc (item-weight x d
                             ) ; end item-weight
                    ) ; end fx+
                  ) ; end lambda
                0
    ) ; end chunk-fold
  ) ; end define
  (unless (fx= w (chunk-weight c
                 ) ; end chunk-weight
          ) ; end fx=
    (error who "weight mismatch: field ~a computed ~a (depth ~a)" (chunk-weight c
                                                                  ) ; end chunk-weight
           w d
    ) ; end error
  ) ; end unless
  (when (fx> d 0
        ) ; end fx>
    (chunk-for-each c (lambda (sub
                              ) ; end sub
                        (chunk-check sub (fx- d 1
                                         ) ; end fx-
                                     who id
                        ) ; end chunk-check
                      ) ; end lambda
    ) ; end chunk-for-each
  ) ; end when
  #t
) ; end define
