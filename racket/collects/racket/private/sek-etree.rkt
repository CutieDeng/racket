#lang racket/base

;; racket/private/sek-etree — 组件层: 短暂 (ephemeral) Sek 序列 (论文 §3.6)
;;
;; 字段: owner, front, ifront, middle, iback, back。
;;   front/back: 顶层块 (深度 0); ifront/iback: 内块, 恒为空或满;
;;   middle: 深度 1 的持久树 (条目 = 深度 0 的块)。
;; 元素顺序: front ; ifront ; middle ; iback ; back。
;; 顶层无不变量 (1): front 可为空而 middle 非空, pop 时再补。
;;
;; 生命周期 (owner 纪律): snapshot / split! / append! (被吞并方) / copy 之后
;; 相关序列换新 owner, 保证"owner 不等于当前 id 的块都已没有活的独占者"。
;; 本结构不保证线程安全 (与论文一致)。

(require racket/fixnum
         racket/unsafe/ops
         (only-in racket/private/for prop:sequence
         ) ; end only-in
         "sek-chunk.rkt"
         "sek-ptree.rkt"
) ; end require

(provide (rename-out [mutable-sek? esek?
                     ] ; end mutable-sek?
         ) ; end rename-out
         struct:mutable-sek
         esek-length esek-empty?
         make-esek
         esek-push-front! esek-push-back!
         esek-pop-front! esek-pop-back!
         esek-first esek-last
         esek-ref esek-set!
         esek-clear!
         esek-append! esek-split!
         esek-snapshot root->esek esek-copy
         esek-for-each esek-fold esek->list esek->vector
         esek-cursor
         esek-check
         esek-print
) ; end provide

;; ---------------------------------------------------------------------------

(define (esek-print e port mode
        ) ; end esek-print
  (case mode
    [(#t #f
     ) ; end t
     (write-string "#<mutable-sek" port
     ) ; end write-string
     (unless (esek-empty? e
             ) ; end esek-empty?
       (write-string ":" port
       ) ; end write-string
     ) ; end unless
    ] ; end clause
    [else (write-string "(mutable-sek" port
          ) ; end write-string
    ] ; end else
  ) ; end case
  (esek-for-each e
                 (lambda (x
                         ) ; end x
                   (write-string " " port
                   ) ; end write-string
                   (case mode
                     [(#t
                      ) ; end t
                      (write x port
                      ) ; end write
                     ] ; end clause
                     [(#f
                      ) ; end f
                      (display x port
                      ) ; end display
                     ] ; end clause
                     [else (print x port
                           ) ; end print
                     ] ; end else
                   ) ; end case
                 ) ; end lambda
  ) ; end esek-for-each
  (write-string (if (or (eq? mode #t
                        ) ; end eq?
                        (eq? mode #f
                        ) ; end eq?
                    ) ; end or
                    ">" ")"
                ) ; end if
                port
  ) ; end write-string
) ; end define

(define (esek-equal? a b recur
        ) ; end esek-equal?
  (and (fx= (esek-length a
            ) ; end esek-length
            (esek-length b
            ) ; end esek-length
       ) ; end fx=
       (let loop ([ca (esek-cursor a
                      ) ; end esek-cursor
                  ] ; end ca
                  [cb (esek-cursor b
                      ) ; end esek-cursor
                  ] ; end cb
                  [va #f
                  ] ; end va
                  [ia 0
                  ] ; end ia
                  [ea 0
                  ] ; end ea
                  [vb #f
                  ] ; end vb
                  [ib 0
                  ] ; end ib
                  [eb 0
                  ] ; end eb
                 ) ; end form
         (cond
           [(fx= ia ea
            ) ; end fx=
            (define-values (v s e c
                           ) ; end v
              (cursor-next ca
              ) ; end cursor-next
            ) ; end define-values
            (if v (loop c cb v s e vb ib eb
                  ) ; end loop
                #t
            ) ; end if
           ] ; end clause
           [(fx= ib eb
            ) ; end fx=
            (define-values (v s e c
                           ) ; end v
              (cursor-next cb
              ) ; end cursor-next
            ) ; end define-values
            (loop ca c va ia ea v s e
            ) ; end loop
           ] ; end clause
           [else
            (and (recur (vector*-ref va ia
                        ) ; end vector*-ref
                        (vector*-ref vb ib
                        ) ; end vector*-ref
                 ) ; end recur
                 (loop ca cb va (fx+ ia 1
                                ) ; end fx+
                   ea vb (fx+ ib 1
                         ) ; end fx+
                   eb
                 ) ; end loop
            ) ; end and
           ] ; end else
         ) ; end cond
       ) ; end let
  ) ; end and
) ; end define

(define (esek-hash e recur
        ) ; end esek-hash
  (esek-fold e (lambda (x acc
                       ) ; end x
                 (fx+/wraparound (fx*/wraparound acc 31
                                 ) ; end fx*/wraparound
                                 (recur x
                                 ) ; end recur
                 ) ; end fx+/wraparound
               ) ; end lambda
             (esek-length e
             ) ; end esek-length
  ) ; end esek-fold
) ; end define

(struct mutable-sek ([owner #:mutable
                     ] ; end owner
                     [front #:mutable
                     ] ; end front
                     [ifront #:mutable
                     ] ; end ifront
                     [middle #:mutable
                     ] ; end middle
                     [iback #:mutable
                     ] ; end iback
                     [back #:mutable
                     ] ; end back
                    ) ; end form
  #:authentic #:sealed
  #:property prop:custom-print-quotable 'never
  #:property prop:custom-write esek-print
  #:property prop:equal+hash (list esek-equal?
                                   esek-hash
                                   (lambda (e recur
                                           ) ; end e
                                     (esek-length e
                                     ) ; end esek-length
                                   ) ; end lambda
                             ) ; end list
  #:property prop:sequence (lambda (e
                                   ) ; end e
                             (esek-sequence e
                             ) ; end esek-sequence
                           ) ; end lambda
) ; end struct

(define (make-esek
        ) ; end make-esek
  (mutable-sek (make-owner
               ) ; end make-owner
               empty-chunk empty-chunk the-empty empty-chunk empty-chunk
  ) ; end mutable-sek
) ; end define

(define (esek-length e
        ) ; end esek-length
  (fx+ (chunk-weight (mutable-sek-front e
                     ) ; end mutable-sek-front
       ) ; end chunk-weight
       (fx+ (chunk-weight (mutable-sek-ifront e
                          ) ; end mutable-sek-ifront
            ) ; end chunk-weight
            (fx+ (tree-weight (mutable-sek-middle e
                              ) ; end mutable-sek-middle
                 ) ; end tree-weight
                 (fx+ (chunk-weight (mutable-sek-iback e
                                    ) ; end mutable-sek-iback
                      ) ; end chunk-weight
                      (chunk-weight (mutable-sek-back e
                                    ) ; end mutable-sek-back
                      ) ; end chunk-weight
                 ) ; end fx+
            ) ; end fx+
       ) ; end fx+
  ) ; end fx+
) ; end define

(define (esek-empty? e
        ) ; end esek-empty?
  (and (chunk-empty? (mutable-sek-front e
                     ) ; end mutable-sek-front
       ) ; end chunk-empty?
       (chunk-empty? (mutable-sek-back e
                     ) ; end mutable-sek-back
       ) ; end chunk-empty?
       (chunk-empty? (mutable-sek-ifront e
                     ) ; end mutable-sek-ifront
       ) ; end chunk-empty?
       (chunk-empty? (mutable-sek-iback e
                     ) ; end mutable-sek-iback
       ) ; end chunk-empty?
       (the-empty? (mutable-sek-middle e
                   ) ; end mutable-sek-middle
       ) ; end the-empty?
  ) ; end and
) ; end define

;; ---------------------------------------------------------------------------
;; push

(define (esek-push-front! e x
        ) ; end esek-push-front!
  (define id (mutable-sek-owner e
             ) ; end mutable-sek-owner
  ) ; end define
  (define f (mutable-sek-front e
            ) ; end mutable-sek-front
  ) ; end define
  (cond
    [(not (chunk-full? f 0
          ) ; end chunk-full?
     ) ; end not
     (define f* (chunk-push-front id f x 1 0
                ) ; end chunk-push-front
     ) ; end define
     (unless (eq? f f*
             ) ; end eq?
       (set-mutable-sek-front! e f*
       ) ; end set-mutable-sek-front!
     ) ; end unless
    ] ; end clause
    [else
     (define i (mutable-sek-ifront e
               ) ; end mutable-sek-ifront
     ) ; end define
     (unless (chunk-empty? i
             ) ; end chunk-empty?
       (set-mutable-sek-middle!
        e (tree-push-front id (mutable-sek-middle e
                              ) ; end mutable-sek-middle
                           i (chunk-weight i
                             ) ; end chunk-weight
                           1
          ) ; end tree-push-front
       ) ; end set-mutable-sek-middle!
     ) ; end unless
     (set-mutable-sek-ifront! e f
     ) ; end set-mutable-sek-ifront!
     (set-mutable-sek-front! e (chunk-singleton id x 1 0
                               ) ; end chunk-singleton
     ) ; end set-mutable-sek-front!
    ] ; end else
  ) ; end cond
) ; end define

(define (esek-push-back! e x
        ) ; end esek-push-back!
  (define id (mutable-sek-owner e
             ) ; end mutable-sek-owner
  ) ; end define
  (define b (mutable-sek-back e
            ) ; end mutable-sek-back
  ) ; end define
  (cond
    [(not (chunk-full? b 0
          ) ; end chunk-full?
     ) ; end not
     (define b* (chunk-push-back id b x 1 0
                ) ; end chunk-push-back
     ) ; end define
     (unless (eq? b b*
             ) ; end eq?
       (set-mutable-sek-back! e b*
       ) ; end set-mutable-sek-back!
     ) ; end unless
    ] ; end clause
    [else
     (define i (mutable-sek-iback e
               ) ; end mutable-sek-iback
     ) ; end define
     (unless (chunk-empty? i
             ) ; end chunk-empty?
       (set-mutable-sek-middle!
        e (tree-push-back id (mutable-sek-middle e
                             ) ; end mutable-sek-middle
                          i (chunk-weight i
                            ) ; end chunk-weight
                          1
          ) ; end tree-push-back
       ) ; end set-mutable-sek-middle!
     ) ; end unless
     (set-mutable-sek-iback! e b
     ) ; end set-mutable-sek-iback!
     (set-mutable-sek-back! e (chunk-singleton id x 1 0
                              ) ; end chunk-singleton
     ) ; end set-mutable-sek-back!
    ] ; end else
  ) ; end cond
) ; end define

;; ---------------------------------------------------------------------------
;; pop (前提: 非空)

;; 保证 front 非空 (若序列非空)
(define (refill-front! e
        ) ; end refill-front!
  (when (chunk-empty? (mutable-sek-front e
                      ) ; end mutable-sek-front
        ) ; end chunk-empty?
    (define id (mutable-sek-owner e
               ) ; end mutable-sek-owner
    ) ; end define
    (cond
      [(not (chunk-empty? (mutable-sek-ifront e
                          ) ; end mutable-sek-ifront
            ) ; end chunk-empty?
       ) ; end not
       (set-mutable-sek-front! e (mutable-sek-ifront e
                                 ) ; end mutable-sek-ifront
       ) ; end set-mutable-sek-front!
       (set-mutable-sek-ifront! e empty-chunk
       ) ; end set-mutable-sek-ifront!
      ] ; end clause
      [(not (the-empty? (mutable-sek-middle e
                        ) ; end mutable-sek-middle
            ) ; end the-empty?
       ) ; end not
       (define-values (c m
                      ) ; end c
         (tree-pop-front id (mutable-sek-middle e
                            ) ; end mutable-sek-middle
                         1
         ) ; end tree-pop-front
       ) ; end define-values
       (set-mutable-sek-front! e c
       ) ; end set-mutable-sek-front!
       (set-mutable-sek-middle! e m
       ) ; end set-mutable-sek-middle!
      ] ; end clause
      [(not (chunk-empty? (mutable-sek-iback e
                          ) ; end mutable-sek-iback
            ) ; end chunk-empty?
       ) ; end not
       (set-mutable-sek-front! e (mutable-sek-iback e
                                 ) ; end mutable-sek-iback
       ) ; end set-mutable-sek-front!
       (set-mutable-sek-iback! e empty-chunk
       ) ; end set-mutable-sek-iback!
      ] ; end clause
      [else
       (set-mutable-sek-front! e (mutable-sek-back e
                                 ) ; end mutable-sek-back
       ) ; end set-mutable-sek-front!
       (set-mutable-sek-back! e empty-chunk
       ) ; end set-mutable-sek-back!
      ] ; end else
    ) ; end cond
  ) ; end when
) ; end define

(define (refill-back! e
        ) ; end refill-back!
  (when (chunk-empty? (mutable-sek-back e
                      ) ; end mutable-sek-back
        ) ; end chunk-empty?
    (define id (mutable-sek-owner e
               ) ; end mutable-sek-owner
    ) ; end define
    (cond
      [(not (chunk-empty? (mutable-sek-iback e
                          ) ; end mutable-sek-iback
            ) ; end chunk-empty?
       ) ; end not
       (set-mutable-sek-back! e (mutable-sek-iback e
                                ) ; end mutable-sek-iback
       ) ; end set-mutable-sek-back!
       (set-mutable-sek-iback! e empty-chunk
       ) ; end set-mutable-sek-iback!
      ] ; end clause
      [(not (the-empty? (mutable-sek-middle e
                        ) ; end mutable-sek-middle
            ) ; end the-empty?
       ) ; end not
       (define-values (c m
                      ) ; end c
         (tree-pop-back id (mutable-sek-middle e
                           ) ; end mutable-sek-middle
                        1
         ) ; end tree-pop-back
       ) ; end define-values
       (set-mutable-sek-back! e c
       ) ; end set-mutable-sek-back!
       (set-mutable-sek-middle! e m
       ) ; end set-mutable-sek-middle!
      ] ; end clause
      [(not (chunk-empty? (mutable-sek-ifront e
                          ) ; end mutable-sek-ifront
            ) ; end chunk-empty?
       ) ; end not
       (set-mutable-sek-back! e (mutable-sek-ifront e
                                ) ; end mutable-sek-ifront
       ) ; end set-mutable-sek-back!
       (set-mutable-sek-ifront! e empty-chunk
       ) ; end set-mutable-sek-ifront!
      ] ; end clause
      [else
       (set-mutable-sek-back! e (mutable-sek-front e
                                ) ; end mutable-sek-front
       ) ; end set-mutable-sek-back!
       (set-mutable-sek-front! e empty-chunk
       ) ; end set-mutable-sek-front!
      ] ; end else
    ) ; end cond
  ) ; end when
) ; end define

(define (esek-pop-front! e
        ) ; end esek-pop-front!
  (define f (mutable-sek-front e
            ) ; end mutable-sek-front
  ) ; end define
  (cond
    [(not (chunk-empty? f
          ) ; end chunk-empty?
     ) ; end not
     (define-values (x f*
                    ) ; end x
       (chunk-pop-front (mutable-sek-owner e
                        ) ; end mutable-sek-owner
                        f 0
       ) ; end chunk-pop-front
     ) ; end define-values
     (unless (eq? f f*
             ) ; end eq?
       (set-mutable-sek-front! e f*
       ) ; end set-mutable-sek-front!
     ) ; end unless
     x
    ] ; end clause
    [else
     (refill-front! e
     ) ; end refill-front!
     (define-values (x f*
                    ) ; end x
       (chunk-pop-front (mutable-sek-owner e
                        ) ; end mutable-sek-owner
                        (mutable-sek-front e
                        ) ; end mutable-sek-front
                        0
       ) ; end chunk-pop-front
     ) ; end define-values
     (set-mutable-sek-front! e f*
     ) ; end set-mutable-sek-front!
     x
    ] ; end else
  ) ; end cond
) ; end define

(define (esek-pop-back! e
        ) ; end esek-pop-back!
  (define b (mutable-sek-back e
            ) ; end mutable-sek-back
  ) ; end define
  (cond
    [(not (chunk-empty? b
          ) ; end chunk-empty?
     ) ; end not
     (define-values (x b*
                    ) ; end x
       (chunk-pop-back (mutable-sek-owner e
                       ) ; end mutable-sek-owner
                       b 0
       ) ; end chunk-pop-back
     ) ; end define-values
     (unless (eq? b b*
             ) ; end eq?
       (set-mutable-sek-back! e b*
       ) ; end set-mutable-sek-back!
     ) ; end unless
     x
    ] ; end clause
    [else
     (refill-back! e
     ) ; end refill-back!
     (define-values (x b*
                    ) ; end x
       (chunk-pop-back (mutable-sek-owner e
                       ) ; end mutable-sek-owner
                       (mutable-sek-back e
                       ) ; end mutable-sek-back
                       0
       ) ; end chunk-pop-back
     ) ; end define-values
     (set-mutable-sek-back! e b*
     ) ; end set-mutable-sek-back!
     x
    ] ; end else
  ) ; end cond
) ; end define

(define (esek-first e
        ) ; end esek-first
  (refill-front! e
  ) ; end refill-front!
  (chunk-first (mutable-sek-front e
               ) ; end mutable-sek-front
  ) ; end chunk-first
) ; end define

(define (esek-last e
        ) ; end esek-last
  (refill-back! e
  ) ; end refill-back!
  (chunk-last (mutable-sek-back e
              ) ; end mutable-sek-back
  ) ; end chunk-last
) ; end define

;; ---------------------------------------------------------------------------
;; ref / set!

(define (esek-ref e i
        ) ; end esek-ref
  (define f (mutable-sek-front e
            ) ; end mutable-sek-front
  ) ; end define
  (define wf (chunk-weight f
             ) ; end chunk-weight
  ) ; end define
  (cond
    [(fx< i wf
     ) ; end fx<
     (chunk-ref f i
     ) ; end chunk-ref
    ] ; end clause
    [else
     (define i1 (fx- i wf
                ) ; end fx-
     ) ; end define
     (define fi (mutable-sek-ifront e
                ) ; end mutable-sek-ifront
     ) ; end define
     (define wfi (chunk-weight fi
                 ) ; end chunk-weight
     ) ; end define
     (cond
       [(fx< i1 wfi
        ) ; end fx<
        (chunk-ref fi i1
        ) ; end chunk-ref
       ] ; end clause
       [else
        (define i2 (fx- i1 wfi
                   ) ; end fx-
        ) ; end define
        (define m (mutable-sek-middle e
                  ) ; end mutable-sek-middle
        ) ; end define
        (define wm (tree-weight m
                   ) ; end tree-weight
        ) ; end define
        (cond
          [(fx< i2 wm
           ) ; end fx<
           (tree-ref m i2 1
           ) ; end tree-ref
          ] ; end clause
          [else
           (define i3 (fx- i2 wm
                      ) ; end fx-
           ) ; end define
           (define bi (mutable-sek-iback e
                      ) ; end mutable-sek-iback
           ) ; end define
           (define wbi (chunk-weight bi
                       ) ; end chunk-weight
           ) ; end define
           (if (fx< i3 wbi
               ) ; end fx<
               (chunk-ref bi i3
               ) ; end chunk-ref
               (chunk-ref (mutable-sek-back e
                          ) ; end mutable-sek-back
                          (fx- i3 wbi
                          ) ; end fx-
               ) ; end chunk-ref
           ) ; end if
          ] ; end else
        ) ; end cond
       ] ; end else
     ) ; end cond
    ] ; end else
  ) ; end cond
) ; end define

(define (esek-set! e i x
        ) ; end esek-set!
  (define id (mutable-sek-owner e
             ) ; end mutable-sek-owner
  ) ; end define
  (define f (mutable-sek-front e
            ) ; end mutable-sek-front
  ) ; end define
  (define wf (chunk-weight f
             ) ; end chunk-weight
  ) ; end define
  (cond
    [(fx< i wf
     ) ; end fx<
     (set-mutable-sek-front! e (chunk-set id f i x 0
                               ) ; end chunk-set
     ) ; end set-mutable-sek-front!
    ] ; end clause
    [else
     (define i1 (fx- i wf
                ) ; end fx-
     ) ; end define
     (define fi (mutable-sek-ifront e
                ) ; end mutable-sek-ifront
     ) ; end define
     (define wfi (chunk-weight fi
                 ) ; end chunk-weight
     ) ; end define
     (cond
       [(fx< i1 wfi
        ) ; end fx<
        (set-mutable-sek-ifront! e (chunk-set id fi i1 x 0
                                   ) ; end chunk-set
        ) ; end set-mutable-sek-ifront!
       ] ; end clause
       [else
        (define i2 (fx- i1 wfi
                   ) ; end fx-
        ) ; end define
        (define m (mutable-sek-middle e
                  ) ; end mutable-sek-middle
        ) ; end define
        (define wm (tree-weight m
                   ) ; end tree-weight
        ) ; end define
        (cond
          [(fx< i2 wm
           ) ; end fx<
           (set-mutable-sek-middle! e (tree-set id m i2 x 1
                                      ) ; end tree-set
           ) ; end set-mutable-sek-middle!
          ] ; end clause
          [else
           (define i3 (fx- i2 wm
                      ) ; end fx-
           ) ; end define
           (define bi (mutable-sek-iback e
                      ) ; end mutable-sek-iback
           ) ; end define
           (define wbi (chunk-weight bi
                       ) ; end chunk-weight
           ) ; end define
           (if (fx< i3 wbi
               ) ; end fx<
               (set-mutable-sek-iback! e (chunk-set id bi i3 x 0
                                         ) ; end chunk-set
               ) ; end set-mutable-sek-iback!
               (set-mutable-sek-back!
                e (chunk-set id (mutable-sek-back e
                                ) ; end mutable-sek-back
                             (fx- i3 wbi
                             ) ; end fx-
                             x 0
                  ) ; end chunk-set
               ) ; end set-mutable-sek-back!
           ) ; end if
          ] ; end else
        ) ; end cond
       ] ; end else
     ) ; end cond
    ] ; end else
  ) ; end cond
) ; end define

;; ---------------------------------------------------------------------------
;; 形态转换

(define (esek-clear! e
        ) ; end esek-clear!
  (set-mutable-sek-owner! e (make-owner
                            ) ; end make-owner
  ) ; end set-mutable-sek-owner!
  (set-mutable-sek-front! e empty-chunk
  ) ; end set-mutable-sek-front!
  (set-mutable-sek-ifront! e empty-chunk
  ) ; end set-mutable-sek-ifront!
  (set-mutable-sek-middle! e the-empty
  ) ; end set-mutable-sek-middle!
  (set-mutable-sek-iback! e empty-chunk
  ) ; end set-mutable-sek-iback!
  (set-mutable-sek-back! e empty-chunk
  ) ; end set-mutable-sek-back!
) ; end define

;; 把内块压入 middle, 返回满足层不变量的深度 0 树 (不改 owner)
(define (esek->tree e
        ) ; end esek->tree
  (define id (mutable-sek-owner e
             ) ; end mutable-sek-owner
  ) ; end define
  (define fi (mutable-sek-ifront e
             ) ; end mutable-sek-ifront
  ) ; end define
  (define bi (mutable-sek-iback e
             ) ; end mutable-sek-iback
  ) ; end define
  (define m0 (mutable-sek-middle e
             ) ; end mutable-sek-middle
  ) ; end define
  (define m1 (if (chunk-empty? fi
                 ) ; end chunk-empty?
                 m0 (tree-push-front id m0 fi (chunk-weight fi
                                              ) ; end chunk-weight
                                     1
                    ) ; end tree-push-front
             ) ; end if
  ) ; end define
  (define m2 (if (chunk-empty? bi
                 ) ; end chunk-empty?
                 m1 (tree-push-back id m1 bi (chunk-weight bi
                                             ) ; end chunk-weight
                                    1
                    ) ; end tree-push-back
             ) ; end if
  ) ; end define
  (set-mutable-sek-ifront! e empty-chunk
  ) ; end set-mutable-sek-ifront!
  (set-mutable-sek-iback! e empty-chunk
  ) ; end set-mutable-sek-iback!
  (set-mutable-sek-middle! e m2
  ) ; end set-mutable-sek-middle!
  (define t (level (fx+ (chunk-weight (mutable-sek-front e
                                      ) ; end mutable-sek-front
                        ) ; end chunk-weight
                        (fx+ (tree-weight m2
                             ) ; end tree-weight
                             (chunk-weight (mutable-sek-back e
                                           ) ; end mutable-sek-back
                             ) ; end chunk-weight
                        ) ; end fx+
                   ) ; end fx+
                   (mutable-sek-front e
                   ) ; end mutable-sek-front
                   m2 (mutable-sek-back e
                      ) ; end mutable-sek-back
            ) ; end level
  ) ; end define
  (if (fx= 0 (level-weight t
             ) ; end level-weight
      ) ; end fx=
      the-empty
      (populate-back id (populate-front id t 0
                        ) ; end populate-front
                     0
      ) ; end populate-back
  ) ; end if
) ; end define

;; 用树装回 (新 owner)
(define (tree->esek! e t
        ) ; end tree->esek!
  (set-mutable-sek-owner! e (make-owner
                            ) ; end make-owner
  ) ; end set-mutable-sek-owner!
  (set-mutable-sek-ifront! e empty-chunk
  ) ; end set-mutable-sek-ifront!
  (set-mutable-sek-iback! e empty-chunk
  ) ; end set-mutable-sek-iback!
  (cond
    [(the-empty? t
     ) ; end the-empty?
     (set-mutable-sek-front! e empty-chunk
     ) ; end set-mutable-sek-front!
     (set-mutable-sek-middle! e the-empty
     ) ; end set-mutable-sek-middle!
     (set-mutable-sek-back! e empty-chunk
     ) ; end set-mutable-sek-back!
    ] ; end clause
    [else
     (set-mutable-sek-front! e (level-front t
                               ) ; end level-front
     ) ; end set-mutable-sek-front!
     (set-mutable-sek-middle! e (level-middle t
                                ) ; end level-middle
     ) ; end set-mutable-sek-middle!
     (set-mutable-sek-back! e (level-back t
                              ) ; end level-back
     ) ; end set-mutable-sek-back!
    ] ; end else
  ) ; end cond
) ; end define

;; snapshot: O(1) (长序列); e 换新 owner
(define (esek-snapshot e
        ) ; end esek-snapshot
  (define t (esek->tree e
            ) ; end esek->tree
  ) ; end define
  (set-mutable-sek-owner! e (make-owner
                            ) ; end make-owner
  ) ; end set-mutable-sek-owner!
  (root-normalize t
  ) ; end root-normalize
) ; end define

;; edit: 共享全部块, 新 owner; 首次写时复制
(define (root->esek r
        ) ; end root->esek
  (define e (make-esek
            ) ; end make-esek
  ) ; end define
  (define t (root->level r
            ) ; end root->level
  ) ; end define
  (unless (the-empty? t
          ) ; end the-empty?
    (set-mutable-sek-front! e (level-front t
                              ) ; end level-front
    ) ; end set-mutable-sek-front!
    (set-mutable-sek-middle! e (level-middle t
                               ) ; end level-middle
    ) ; end set-mutable-sek-middle!
    (set-mutable-sek-back! e (level-back t
                             ) ; end level-back
    ) ; end set-mutable-sek-back!
  ) ; end unless
  e
) ; end define

(define (esek-copy e
        ) ; end esek-copy
  (root->esek (esek-snapshot e
              ) ; end esek-snapshot
  ) ; end root->esek
) ; end define

;; dst := dst ; src, src 清空换 owner
(define (esek-append! dst src
        ) ; end esek-append!
  (unless (eq? dst src
          ) ; end eq?
    (define t1 (esek->tree dst
               ) ; end esek->tree
    ) ; end define
    (define t2 (esek->tree src
               ) ; end esek->tree
    ) ; end define
    (esek-clear! src
    ) ; end esek-clear!
    (define t (tree-concat (mutable-sek-owner dst
                           ) ; end mutable-sek-owner
                           t1 t2 0
              ) ; end tree-concat
    ) ; end define
    ;; dst 的 owner 不变: t2 中的块 owner 已死 (src 已换), dst 独占的块仍独占
    (set-mutable-sek-ifront! dst empty-chunk
    ) ; end set-mutable-sek-ifront!
    (set-mutable-sek-iback! dst empty-chunk
    ) ; end set-mutable-sek-iback!
    (cond
      [(the-empty? t
       ) ; end the-empty?
       (set-mutable-sek-front! dst empty-chunk
       ) ; end set-mutable-sek-front!
       (set-mutable-sek-middle! dst the-empty
       ) ; end set-mutable-sek-middle!
       (set-mutable-sek-back! dst empty-chunk
       ) ; end set-mutable-sek-back!
      ] ; end clause
      [else
       (set-mutable-sek-front! dst (level-front t
                                   ) ; end level-front
       ) ; end set-mutable-sek-front!
       (set-mutable-sek-middle! dst (level-middle t
                                    ) ; end level-middle
       ) ; end set-mutable-sek-middle!
       (set-mutable-sek-back! dst (level-back t
                                  ) ; end level-back
       ) ; end set-mutable-sek-back!
      ] ; end else
    ) ; end cond
  ) ; end unless
) ; end define

;; e := e[0, i), 返回新序列 e[i, n); 两者都换新 owner
(define (esek-split! e i
        ) ; end esek-split!
  (define t (esek->tree e
            ) ; end esek->tree
  ) ; end define
  (define-values (t1 t2
                 ) ; end t1
    (tree-split (mutable-sek-owner e
                ) ; end mutable-sek-owner
                t i 0
    ) ; end tree-split
  ) ; end define-values
  (tree->esek! e t1
  ) ; end tree->esek!
  (define e2 (make-esek
             ) ; end make-esek
  ) ; end define
  (tree->esek! e2 t2
  ) ; end tree->esek!
  e2
) ; end define

;; ---------------------------------------------------------------------------
;; 遍历

(define (esek-for-each e proc
        ) ; end esek-for-each
  (chunk-for-each (mutable-sek-front e
                  ) ; end mutable-sek-front
                  proc
  ) ; end chunk-for-each
  (chunk-for-each (mutable-sek-ifront e
                  ) ; end mutable-sek-ifront
                  proc
  ) ; end chunk-for-each
  (tree-for-each (mutable-sek-middle e
                 ) ; end mutable-sek-middle
                 1 proc
  ) ; end tree-for-each
  (chunk-for-each (mutable-sek-iback e
                  ) ; end mutable-sek-iback
                  proc
  ) ; end chunk-for-each
  (chunk-for-each (mutable-sek-back e
                  ) ; end mutable-sek-back
                  proc
  ) ; end chunk-for-each
) ; end define

(define (esek-fold e proc acc
        ) ; end esek-fold
  (let* ([acc (chunk-fold (mutable-sek-front e
                          ) ; end mutable-sek-front
                          proc acc
              ) ; end chunk-fold
         ] ; end acc
         [acc (chunk-fold (mutable-sek-ifront e
                          ) ; end mutable-sek-ifront
                          proc acc
              ) ; end chunk-fold
         ] ; end acc
         [acc (tree-fold (mutable-sek-middle e
                         ) ; end mutable-sek-middle
                         1 proc acc
              ) ; end tree-fold
         ] ; end acc
         [acc (chunk-fold (mutable-sek-iback e
                          ) ; end mutable-sek-iback
                          proc acc
              ) ; end chunk-fold
         ] ; end acc
        ) ; end form
    (chunk-fold (mutable-sek-back e
                ) ; end mutable-sek-back
                proc acc
    ) ; end chunk-fold
  ) ; end let*
) ; end define

(define (esek->list e
        ) ; end esek->list
  (reverse (esek-fold e cons '()
           ) ; end esek-fold
  ) ; end reverse
) ; end define

(define (esek->vector e
        ) ; end esek->vector
  (define v (make-vector (esek-length e
                         ) ; end esek-length
                         #f
            ) ; end make-vector
  ) ; end define
  (esek-fold e (lambda (x i
                       ) ; end x
                 (vector*-set! v i x
                 ) ; end vector*-set!
                 (fx+ i 1
                 ) ; end fx+
               ) ; end lambda
             0
  ) ; end esek-fold
  v
) ; end define

;; 分段游标 (与 root-cursor 同协议)
(define (esek-cursor e
        ) ; end esek-cursor
  (define (segs c
          ) ; end segs
    (map (lambda (s
                 ) ; end s
           (vector 'seg (vector*-ref s 0
                        ) ; end vector*-ref
                   (vector*-ref s 1
                   ) ; end vector*-ref
                   (vector*-ref s 2
                   ) ; end vector*-ref
           ) ; end vector
         ) ; end lambda
                        (chunk-segments c
                        ) ; end chunk-segments
    ) ; end map
  ) ; end define
  (append (segs (mutable-sek-front e
                ) ; end mutable-sek-front
          ) ; end segs
          (segs (mutable-sek-ifront e
                ) ; end mutable-sek-ifront
          ) ; end segs
          (list (vector 'tree (mutable-sek-middle e
                              ) ; end mutable-sek-middle
                        1
                ) ; end vector
          ) ; end list
          (segs (mutable-sek-iback e
                ) ; end mutable-sek-iback
          ) ; end segs
          (segs (mutable-sek-back e
                ) ; end mutable-sek-back
          ) ; end segs
  ) ; end append
) ; end define

(define (esek-sequence e
        ) ; end esek-sequence
  (make-do-sequence
   (lambda ()
     (define (advance pos
             ) ; end advance
       ; pos = (vector v i end cursor)
       (define-values (v s end c
                      ) ; end v
         (cursor-next (vector*-ref pos 3
                      ) ; end vector*-ref
         ) ; end cursor-next
       ) ; end define-values
       (if v (vector v s end c
             ) ; end vector
           #f
       ) ; end if
     ) ; end define
     (values (lambda (pos
                     ) ; end pos
               (vector*-ref (vector*-ref pos 0
                            ) ; end vector*-ref
                            (vector*-ref pos 1
                            ) ; end vector*-ref
               ) ; end vector*-ref
             ) ; end lambda
             (lambda (pos
                     ) ; end pos
               (define i (fx+ (vector*-ref pos 1
                              ) ; end vector*-ref
                              1
                         ) ; end fx+
               ) ; end define
               (if (fx< i (vector*-ref pos 2
                          ) ; end vector*-ref
                   ) ; end fx<
                   (vector (vector*-ref pos 0
                           ) ; end vector*-ref
                           i (vector*-ref pos 2
                             ) ; end vector*-ref
                           (vector*-ref pos 3
                           ) ; end vector*-ref
                   ) ; end vector
                   (advance pos
                   ) ; end advance
               ) ; end if
             ) ; end lambda
             (advance (vector #f 0 0 (esek-cursor e
                                     ) ; end esek-cursor
                      ) ; end vector
             ) ; end advance
             (lambda (pos
                     ) ; end pos
               pos
             ) ; end lambda
             #f
             #f
     ) ; end values
   ) ; end lambda
  ) ; end make-do-sequence
) ; end define

;; ---------------------------------------------------------------------------
;; 不变量校验

(define (esek-check e who
        ) ; end esek-check
  (define id (mutable-sek-owner e
             ) ; end mutable-sek-owner
  ) ; end define
  (chunk-check (mutable-sek-front e
               ) ; end mutable-sek-front
               0 who id
  ) ; end chunk-check
  (chunk-check (mutable-sek-back e
               ) ; end mutable-sek-back
               0 who id
  ) ; end chunk-check
  (for-each (lambda (c
                    ) ; end c
              (chunk-check c 0 who id
              ) ; end chunk-check
              (unless (or (chunk-empty? c
                          ) ; end chunk-empty?
                          (chunk-full? c 0
                          ) ; end chunk-full?
                      ) ; end or
                (error who "inner chunk neither empty nor full: ~a" (chunk-length c
                                                                    ) ; end chunk-length
                ) ; end error
              ) ; end unless
            ) ; end lambda
            (list (mutable-sek-ifront e
                  ) ; end mutable-sek-ifront
                  (mutable-sek-iback e
                  ) ; end mutable-sek-iback
            ) ; end list
  ) ; end for-each
  (tree-check (mutable-sek-middle e
              ) ; end mutable-sek-middle
              1 who id
  ) ; end tree-check
  #t
) ; end define
