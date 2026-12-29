#lang racket/base

;; racket/private/sek-etree — 组件层: 短暂 (ephemeral) Sek 序列 (论文 §3.6)
;;
;; 顶层 front/back 是裸 support: (data 向量, head, size) 直接放在记录字段里, 没有
;; chunk 记录、没有 owner 比较 (论文: "the front and back chunks at the top level
;; are uniquely owned by the ephemeral sequence")。shared? 位做惰性写时复制:
;; snapshot / edit 之后 data 向量与持久树共享, 置位; 之后第一次写 (push/set!) 先
;; 复制成新的 LEAF-CAP 向量再写, pop 只收缩本地 head/size 不碰 data。
;; 空的一侧用长度 0 的共享向量表示, 第一次 push 时分配。
;;
;;   字段: owner | fdata fhead fsize fshared? fsupport | ifront | middle | iback | bdata bhead bsize bshared? bsupport
;;   顺序: front ; ifront ; middle ; iback ; back
;;   ifront/iback 是 chunk 记录, 恒为空或满; 只有满块才压入 middle (保证不变量 3)。
;;
;; 生命周期 (owner 纪律): snapshot / split! / append! (被吞并方) / copy 之后换新 owner。
;; 本结构不保证线程安全 (与论文一致)。

(require racket/fixnum
         racket/unsafe/ops
         racket/performance-hint
         (only-in racket/vector vector*-copy
         ) ; end only-in
         (only-in racket/private/for prop:sequence
         ) ; end only-in
         "sek-chunk.rkt"
         "sek-concurrent.rkt"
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
         esek-ref esek-set! esek-ref/checked esek-set!/checked
         ;; 供公开层内联两端快路径
         mutable-sek-fdata mutable-sek-fhead mutable-sek-fsize
         mutable-sek-bdata mutable-sek-bhead mutable-sek-bsize
         mutable-sek-ifront mutable-sek-middle mutable-sek-iback
         esek-clear!
         esek-append! esek-split!
         esek-snapshot root->esek esek-copy
         esek-for-each esek-fold esek->list esek->vector
         esek-cursor
         esek-check
         esek-print
) ; end provide

(define NO-DATA (vector
                ) ; end vector
) ; end define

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
            (cond
              [v (loop c cb v s e vb ib eb
                 ) ; end loop
              ] ; end clause
              ;; a 用完时 b 也必须用完: 比较过程可能重入修改序列, 长度不再相等
              [(fx< ib eb
               ) ; end fx<
               #f
              ] ; end clause
              [else
               (define-values (v2 s2 e2 c2
                              ) ; end v2
                 (cursor-next cb
                 ) ; end cursor-next
               ) ; end define-values
               (not v2
               ) ; end not
              ] ; end else
            ) ; end cond
           ] ; end clause
           [(fx= ib eb
            ) ; end fx=
            (define-values (v s e c
                           ) ; end v
              (cursor-next cb
              ) ; end cursor-next
            ) ; end define-values
            ;; b 先用完: a 还有元素
            (and v
                 (loop ca c va ia ea v s e
                 ) ; end loop
            ) ; end and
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

(struct mutable-sek (%owner
                     %fdata %fhead %fsize %fshared? %fsupport
                     %ifront %middle %iback
                     %bdata %bhead %bsize %bshared? %bsupport
                    ) ; end %owner
  #:mutable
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

;; 字段访问走无检查宏 (理由见 sek-chunk.rkt 的 support 定义处); 序号 = 字段定义顺序
(define-syntax-rule (mutable-sek-owner e
                    ) ; end mutable-sek-owner
  (unsafe-struct*-ref e 0
  ) ; end unsafe-struct*-ref
) ; end define-syntax-rule
(define-syntax-rule (set-mutable-sek-owner! e v
                    ) ; end set-mutable-sek-owner!
  (unsafe-struct*-set! e 0 v
  ) ; end unsafe-struct*-set!
) ; end define-syntax-rule
(define-syntax-rule (mutable-sek-fdata e
                    ) ; end mutable-sek-fdata
  (unsafe-struct*-ref e 1
  ) ; end unsafe-struct*-ref
) ; end define-syntax-rule
(define-syntax-rule (set-mutable-sek-fdata! e v
                    ) ; end set-mutable-sek-fdata!
  (unsafe-struct*-set! e 1 v
  ) ; end unsafe-struct*-set!
) ; end define-syntax-rule
(define-syntax-rule (mutable-sek-fhead e
                    ) ; end mutable-sek-fhead
  (unsafe-struct*-ref e 2
  ) ; end unsafe-struct*-ref
) ; end define-syntax-rule
(define-syntax-rule (set-mutable-sek-fhead! e v
                    ) ; end set-mutable-sek-fhead!
  (unsafe-struct*-set! e 2 v
  ) ; end unsafe-struct*-set!
) ; end define-syntax-rule
(define-syntax-rule (mutable-sek-fsize e
                    ) ; end mutable-sek-fsize
  (unsafe-struct*-ref e 3
  ) ; end unsafe-struct*-ref
) ; end define-syntax-rule
(define-syntax-rule (set-mutable-sek-fsize! e v
                    ) ; end set-mutable-sek-fsize!
  (unsafe-struct*-set! e 3 v
  ) ; end unsafe-struct*-set!
) ; end define-syntax-rule
(define-syntax-rule (mutable-sek-fshared? e
                    ) ; end mutable-sek-fshared?
  (unsafe-struct*-ref e 4
  ) ; end unsafe-struct*-ref
) ; end define-syntax-rule
(define-syntax-rule (set-mutable-sek-fshared?! e v
                    ) ; end set-mutable-sek-fshared?!
  (unsafe-struct*-set! e 4 v
  ) ; end unsafe-struct*-set!
) ; end define-syntax-rule
(define-syntax-rule (mutable-sek-fsupport e
                    ) ; end mutable-sek-fsupport
  (unsafe-struct*-ref e 5
  ) ; end unsafe-struct*-ref
) ; end define-syntax-rule
(define-syntax-rule (set-mutable-sek-fsupport! e v
                    ) ; end set-mutable-sek-fsupport!
  (unsafe-struct*-set! e 5 v
  ) ; end unsafe-struct*-set!
) ; end define-syntax-rule
(define-syntax-rule (mutable-sek-ifront e
                    ) ; end mutable-sek-ifront
  (unsafe-struct*-ref e 6
  ) ; end unsafe-struct*-ref
) ; end define-syntax-rule
(define-syntax-rule (set-mutable-sek-ifront! e v
                    ) ; end set-mutable-sek-ifront!
  (unsafe-struct*-set! e 6 v
  ) ; end unsafe-struct*-set!
) ; end define-syntax-rule
(define-syntax-rule (mutable-sek-middle e
                    ) ; end mutable-sek-middle
  (unsafe-struct*-ref e 7
  ) ; end unsafe-struct*-ref
) ; end define-syntax-rule
(define-syntax-rule (set-mutable-sek-middle! e v
                    ) ; end set-mutable-sek-middle!
  (unsafe-struct*-set! e 7 v
  ) ; end unsafe-struct*-set!
) ; end define-syntax-rule
(define-syntax-rule (mutable-sek-iback e
                    ) ; end mutable-sek-iback
  (unsafe-struct*-ref e 8
  ) ; end unsafe-struct*-ref
) ; end define-syntax-rule
(define-syntax-rule (set-mutable-sek-iback! e v
                    ) ; end set-mutable-sek-iback!
  (unsafe-struct*-set! e 8 v
  ) ; end unsafe-struct*-set!
) ; end define-syntax-rule
(define-syntax-rule (mutable-sek-bdata e
                    ) ; end mutable-sek-bdata
  (unsafe-struct*-ref e 9
  ) ; end unsafe-struct*-ref
) ; end define-syntax-rule
(define-syntax-rule (set-mutable-sek-bdata! e v
                    ) ; end set-mutable-sek-bdata!
  (unsafe-struct*-set! e 9 v
  ) ; end unsafe-struct*-set!
) ; end define-syntax-rule
(define-syntax-rule (mutable-sek-bhead e
                    ) ; end mutable-sek-bhead
  (unsafe-struct*-ref e 10
  ) ; end unsafe-struct*-ref
) ; end define-syntax-rule
(define-syntax-rule (set-mutable-sek-bhead! e v
                    ) ; end set-mutable-sek-bhead!
  (unsafe-struct*-set! e 10 v
  ) ; end unsafe-struct*-set!
) ; end define-syntax-rule
(define-syntax-rule (mutable-sek-bsize e
                    ) ; end mutable-sek-bsize
  (unsafe-struct*-ref e 11
  ) ; end unsafe-struct*-ref
) ; end define-syntax-rule
(define-syntax-rule (set-mutable-sek-bsize! e v
                    ) ; end set-mutable-sek-bsize!
  (unsafe-struct*-set! e 11 v
  ) ; end unsafe-struct*-set!
) ; end define-syntax-rule
(define-syntax-rule (mutable-sek-bshared? e
                    ) ; end mutable-sek-bshared?
  (unsafe-struct*-ref e 12
  ) ; end unsafe-struct*-ref
) ; end define-syntax-rule
(define-syntax-rule (set-mutable-sek-bshared?! e v
                    ) ; end set-mutable-sek-bshared?!
  (unsafe-struct*-set! e 12 v
  ) ; end unsafe-struct*-set!
) ; end define-syntax-rule
(define-syntax-rule (mutable-sek-bsupport e
                    ) ; end mutable-sek-bsupport
  (unsafe-struct*-ref e 13
  ) ; end unsafe-struct*-ref
) ; end define-syntax-rule
(define-syntax-rule (set-mutable-sek-bsupport! e v
                    ) ; end set-mutable-sek-bsupport!
  (unsafe-struct*-set! e 13 v
  ) ; end unsafe-struct*-set!
) ; end define-syntax-rule

(define (make-esek
        ) ; end make-esek
  (mutable-sek (make-owner
               ) ; end make-owner
               NO-DATA 0 0 #t #f
               empty-chunk the-empty empty-chunk
               NO-DATA 0 0 #t #f
  ) ; end mutable-sek
) ; end define

(define (esek-length e
        ) ; end esek-length
  (fx+ (mutable-sek-fsize e
       ) ; end mutable-sek-fsize
       (fx+ (chunk-weight (mutable-sek-ifront e
                          ) ; end mutable-sek-ifront
            ) ; end chunk-weight
            (fx+ (tree-weight (mutable-sek-middle e
                              ) ; end mutable-sek-middle
                 ) ; end tree-weight
                 (fx+ (chunk-weight (mutable-sek-iback e
                                    ) ; end mutable-sek-iback
                      ) ; end chunk-weight
                      (mutable-sek-bsize e
                      ) ; end mutable-sek-bsize
                 ) ; end fx+
            ) ; end fx+
       ) ; end fx+
  ) ; end fx+
) ; end define

(define (esek-empty? e
        ) ; end esek-empty?
  (and (fx= 0 (mutable-sek-fsize e
              ) ; end mutable-sek-fsize
       ) ; end fx=
       (fx= 0 (mutable-sek-bsize e
              ) ; end mutable-sek-bsize
       ) ; end fx=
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
;; 裸 support 工具

;; 复制一侧成独占向量: 容量已是 LEAF-CAP 时整块 vector*-copy (head 不变, view 外的槽不清, 同 fresh-from);
;; 否则 (空侧 NO-DATA) 新建 LEAF-CAP 向量, head 归 0。返回 (values data head)
(define (copy-raw data head size
        ) ; end copy-raw
  (cond
    [(unsafe-fx= (unsafe-vector*-length data
                 ) ; end unsafe-vector*-length
                 LEAF-CAP
     ) ; end unsafe-fx=
     (values (vector*-copy data
             ) ; end vector*-copy
             head
     ) ; end values
    ] ; end clause
    [else
     (define v (make-vector LEAF-CAP #f
               ) ; end make-vector
     ) ; end define
     (copy-view! data head size (unsafe-vector*-length data
                                ) ; end unsafe-vector*-length
                 v 0
     ) ; end copy-view!
     (values v 0
     ) ; end values
    ] ; end else
  ) ; end cond
) ; end define

;; 写之前保证 front/back 独占
(define (own-front! e
        ) ; end own-front!
  (when (mutable-sek-fshared? e
        ) ; end mutable-sek-fshared?
    (define-values (v h
                   ) ; end v
      (copy-raw (mutable-sek-fdata e
                ) ; end mutable-sek-fdata
                (mutable-sek-fhead e
                ) ; end mutable-sek-fhead
                (mutable-sek-fsize e
                ) ; end mutable-sek-fsize
      ) ; end copy-raw
    ) ; end define-values
    (set-mutable-sek-fdata! e v
    ) ; end set-mutable-sek-fdata!
    (set-mutable-sek-fhead! e h
    ) ; end set-mutable-sek-fhead!
    (set-mutable-sek-fshared?! e #f
    ) ; end set-mutable-sek-fshared?!
    (set-mutable-sek-fsupport! e #f
    ) ; end set-mutable-sek-fsupport!
  ) ; end when
) ; end define

(define (own-back! e
        ) ; end own-back!
  (when (mutable-sek-bshared? e
        ) ; end mutable-sek-bshared?
    (define-values (v h
                   ) ; end v
      (copy-raw (mutable-sek-bdata e
                ) ; end mutable-sek-bdata
                (mutable-sek-bhead e
                ) ; end mutable-sek-bhead
                (mutable-sek-bsize e
                ) ; end mutable-sek-bsize
      ) ; end copy-raw
    ) ; end define-values
    (set-mutable-sek-bdata! e v
    ) ; end set-mutable-sek-bdata!
    (set-mutable-sek-bhead! e h
    ) ; end set-mutable-sek-bhead!
    (set-mutable-sek-bshared?! e #f
    ) ; end set-mutable-sek-bshared?!
    (set-mutable-sek-bsupport! e #f
    ) ; end set-mutable-sek-bsupport!
  ) ; end when
) ; end define

;; 共享侧的单调认领 (论文 §3.3): 成功则槽已属于本侧, 可直接写
(define (claim-back! e
        ) ; end claim-back!
  (define s (mutable-sek-bsupport e
            ) ; end mutable-sek-bsupport
  ) ; end define
  (define data (mutable-sek-bdata e
               ) ; end mutable-sek-bdata
  ) ; end define
  (define cap (unsafe-vector*-length data
              ) ; end unsafe-vector*-length
  ) ; end define
  (define h (mutable-sek-bhead e
            ) ; end mutable-sek-bhead
  ) ; end define
  (define n (mutable-sek-bsize e
            ) ; end mutable-sek-bsize
  ) ; end define
  (and s
       (unsafe-fx> cap 0
       ) ; end unsafe-fx>
       (let ([r (support-range s
                ) ; end support-range
             ] ; end r
            ) ; end form
         (define rh (range-head r
                    ) ; end range-head
         ) ; end define
         (define rn (range-size r
                    ) ; end range-size
         ) ; end define
         (and (unsafe-fx< rn cap
              ) ; end unsafe-fx<
              (unsafe-fx= (wrap+ (unsafe-fx+ h n
                                 ) ; end unsafe-fx+
                                 cap
                          ) ; end wrap+
                          (wrap+ (unsafe-fx+ rh rn
                                 ) ; end unsafe-fx+
                                 cap
                          ) ; end wrap+
              ) ; end unsafe-fx=
              (checked-field-cas! support? s 1 r (pack rh (unsafe-fx+ rn 1
                                                  ) ; end unsafe-fx+
                                         ) ; end pack
              ) ; end checked-field-cas!
         ) ; end and
       ) ; end let
  ) ; end and
) ; end define

;; 返回认领到的新 head, 或 #f
(define (claim-front! e
        ) ; end claim-front!
  (define s (mutable-sek-fsupport e
            ) ; end mutable-sek-fsupport
  ) ; end define
  (define data (mutable-sek-fdata e
               ) ; end mutable-sek-fdata
  ) ; end define
  (define cap (unsafe-vector*-length data
              ) ; end unsafe-vector*-length
  ) ; end define
  (define h (mutable-sek-fhead e
            ) ; end mutable-sek-fhead
  ) ; end define
  (and s
       (unsafe-fx> cap 0
       ) ; end unsafe-fx>
       (let ([r (support-range s
                ) ; end support-range
             ] ; end r
            ) ; end form
         (define rh (range-head r
                    ) ; end range-head
         ) ; end define
         (define rn (range-size r
                    ) ; end range-size
         ) ; end define
         (and (unsafe-fx< rn cap
              ) ; end unsafe-fx<
              (unsafe-fx= h rh
              ) ; end unsafe-fx=
              (let ([h* (wrap- (unsafe-fx- rh 1
                               ) ; end unsafe-fx-
                               cap
                        ) ; end wrap-
                    ] ; end h*
                   ) ; end form
                (and (checked-field-cas! support? s 1 r (pack h* (unsafe-fx+ rn 1
                                                         ) ; end unsafe-fx+
                                                ) ; end pack
                     ) ; end checked-field-cas!
                     h*
                ) ; end and
              ) ; end let
         ) ; end and
       ) ; end let
  ) ; end and
) ; end define

;; 把一侧包装成 chunk 记录 (共享时 owner 为 none); 包装后该侧视为共享
(define (wrap-front e
        ) ; end wrap-front
  (define n (mutable-sek-fsize e
            ) ; end mutable-sek-fsize
  ) ; end define
  (cond
    [(fx= n 0
     ) ; end fx=
     empty-chunk
    ] ; end clause
    [else
     (define data (mutable-sek-fdata e
                  ) ; end mutable-sek-fdata
     ) ; end define
     (define h (mutable-sek-fhead e
               ) ; end mutable-sek-fhead
     ) ; end define
     (cond
       [(mutable-sek-fshared? e
        ) ; end mutable-sek-fshared?
        ;; 同一 data 只能有一个 support 管辖 range, 复用
        (make-chunk (mutable-sek-fsupport e
                    ) ; end mutable-sek-fsupport
                    h n none n
        ) ; end make-chunk
       ] ; end clause
       [else
        (define s (support data (pack h n
                                ) ; end pack
                  ) ; end support
        ) ; end define
        (set-mutable-sek-fshared?! e #t
        ) ; end set-mutable-sek-fshared?!
        (set-mutable-sek-fsupport! e s
        ) ; end set-mutable-sek-fsupport!
        (make-chunk s h n (mutable-sek-owner e
                          ) ; end mutable-sek-owner
                    n
        ) ; end make-chunk
       ] ; end else
     ) ; end cond
    ] ; end else
  ) ; end cond
) ; end define

(define (wrap-back e
        ) ; end wrap-back
  (define n (mutable-sek-bsize e
            ) ; end mutable-sek-bsize
  ) ; end define
  (cond
    [(fx= n 0
     ) ; end fx=
     empty-chunk
    ] ; end clause
    [else
     (define data (mutable-sek-bdata e
                  ) ; end mutable-sek-bdata
     ) ; end define
     (define h (mutable-sek-bhead e
               ) ; end mutable-sek-bhead
     ) ; end define
     (cond
       [(mutable-sek-bshared? e
        ) ; end mutable-sek-bshared?
        (make-chunk (mutable-sek-bsupport e
                    ) ; end mutable-sek-bsupport
                    h n none n
        ) ; end make-chunk
       ] ; end clause
       [else
        (define s (support data (pack h n
                                ) ; end pack
                  ) ; end support
        ) ; end define
        (set-mutable-sek-bshared?! e #t
        ) ; end set-mutable-sek-bshared?!
        (set-mutable-sek-bsupport! e s
        ) ; end set-mutable-sek-bsupport!
        (make-chunk s h n (mutable-sek-owner e
                          ) ; end mutable-sek-owner
                    n
        ) ; end make-chunk
       ] ; end else
     ) ; end cond
    ] ; end else
  ) ; end cond
) ; end define

;; 用一个 chunk 记录装入一侧 (chunk 归当前 owner 独占时 data 可直接写)
(define (adopt-front! e c
        ) ; end adopt-front!
  (set-mutable-sek-fdata! e (chunk-data c
                            ) ; end chunk-data
  ) ; end set-mutable-sek-fdata!
  (set-mutable-sek-fhead! e (chunk-vhead c
                            ) ; end chunk-vhead
  ) ; end set-mutable-sek-fhead!
  (set-mutable-sek-fsize! e (chunk-vsize c
                            ) ; end chunk-vsize
  ) ; end set-mutable-sek-fsize!
  (define shared? (not (eq? (chunk-owner c
                            ) ; end chunk-owner
                            (mutable-sek-owner e
                            ) ; end mutable-sek-owner
                       ) ; end eq?
                  ) ; end not
  ) ; end define
  (set-mutable-sek-fshared?! e shared?
  ) ; end set-mutable-sek-fshared?!
  (set-mutable-sek-fsupport! e (and shared? (chunk-support c
                                            ) ; end chunk-support
                               ) ; end and
  ) ; end set-mutable-sek-fsupport!
) ; end define

(define (adopt-back! e c
        ) ; end adopt-back!
  (set-mutable-sek-bdata! e (chunk-data c
                            ) ; end chunk-data
  ) ; end set-mutable-sek-bdata!
  (set-mutable-sek-bhead! e (chunk-vhead c
                            ) ; end chunk-vhead
  ) ; end set-mutable-sek-bhead!
  (set-mutable-sek-bsize! e (chunk-vsize c
                            ) ; end chunk-vsize
  ) ; end set-mutable-sek-bsize!
  (define shared? (not (eq? (chunk-owner c
                            ) ; end chunk-owner
                            (mutable-sek-owner e
                            ) ; end mutable-sek-owner
                       ) ; end eq?
                  ) ; end not
  ) ; end define
  (set-mutable-sek-bshared?! e shared?
  ) ; end set-mutable-sek-bshared?!
  (set-mutable-sek-bsupport! e (and shared? (chunk-support c
                                            ) ; end chunk-support
                               ) ; end and
  ) ; end set-mutable-sek-bsupport!
) ; end define

;; 装入一个已经进了持久树的 chunk: 无论 owner, 一律视为共享
(define (adopt-shared-front! e c
        ) ; end adopt-shared-front!
  (set-mutable-sek-fdata! e (chunk-data c
                            ) ; end chunk-data
  ) ; end set-mutable-sek-fdata!
  (set-mutable-sek-fhead! e (chunk-vhead c
                            ) ; end chunk-vhead
  ) ; end set-mutable-sek-fhead!
  (set-mutable-sek-fsize! e (chunk-vsize c
                            ) ; end chunk-vsize
  ) ; end set-mutable-sek-fsize!
  (set-mutable-sek-fshared?! e #t
  ) ; end set-mutable-sek-fshared?!
  (set-mutable-sek-fsupport! e (chunk-support c
                               ) ; end chunk-support
  ) ; end set-mutable-sek-fsupport!
) ; end define

(define (adopt-shared-back! e c
        ) ; end adopt-shared-back!
  (set-mutable-sek-bdata! e (chunk-data c
                            ) ; end chunk-data
  ) ; end set-mutable-sek-bdata!
  (set-mutable-sek-bhead! e (chunk-vhead c
                            ) ; end chunk-vhead
  ) ; end set-mutable-sek-bhead!
  (set-mutable-sek-bsize! e (chunk-vsize c
                            ) ; end chunk-vsize
  ) ; end set-mutable-sek-bsize!
  (set-mutable-sek-bshared?! e #t
  ) ; end set-mutable-sek-bshared?!
  (set-mutable-sek-bsupport! e (chunk-support c
                               ) ; end chunk-support
  ) ; end set-mutable-sek-bsupport!
) ; end define

(define (clear-front! e
        ) ; end clear-front!
  (set-mutable-sek-fdata! e NO-DATA
  ) ; end set-mutable-sek-fdata!
  (set-mutable-sek-fhead! e 0
  ) ; end set-mutable-sek-fhead!
  (set-mutable-sek-fsize! e 0
  ) ; end set-mutable-sek-fsize!
  (set-mutable-sek-fshared?! e #t
  ) ; end set-mutable-sek-fshared?!
  (set-mutable-sek-fsupport! e #f
  ) ; end set-mutable-sek-fsupport!
) ; end define

(define (clear-back! e
        ) ; end clear-back!
  (set-mutable-sek-bdata! e NO-DATA
  ) ; end set-mutable-sek-bdata!
  (set-mutable-sek-bhead! e 0
  ) ; end set-mutable-sek-bhead!
  (set-mutable-sek-bsize! e 0
  ) ; end set-mutable-sek-bsize!
  (set-mutable-sek-bshared?! e #t
  ) ; end set-mutable-sek-bshared?!
  (set-mutable-sek-bsupport! e #f
  ) ; end set-mutable-sek-bsupport!
) ; end define

;; ---------------------------------------------------------------------------
;; push

(define (esek-push-front! e x
        ) ; end esek-push-front!
  (define n (mutable-sek-fsize e
            ) ; end mutable-sek-fsize
  ) ; end define
  (cond
    [(unsafe-fx< n LEAF-CAP
     ) ; end unsafe-fx<
     (cond
       [(not (mutable-sek-fshared? e
             ) ; end mutable-sek-fshared?
        ) ; end not
        (define data (mutable-sek-fdata e
                     ) ; end mutable-sek-fdata
        ) ; end define
        (define h0 (unsafe-fx- (mutable-sek-fhead e
                               ) ; end mutable-sek-fhead
                               1
                   ) ; end unsafe-fx-
        ) ; end define
        (define h (if (unsafe-fx< h0 0
                      ) ; end unsafe-fx<
                      (unsafe-fx+ h0 LEAF-CAP
                      ) ; end unsafe-fx+
                      h0
                  ) ; end if
        ) ; end define
        (checked-vset! data h x
        ) ; end checked-vset!
        (set-mutable-sek-fhead! e h
        ) ; end set-mutable-sek-fhead!
        (set-mutable-sek-fsize! e (unsafe-fx+ n 1
                                  ) ; end unsafe-fx+
        ) ; end set-mutable-sek-fsize!
       ] ; end clause
       [(claim-front! e
        ) ; end claim-front!
        => (lambda (h
                   ) ; end h
             (checked-vset! (mutable-sek-fdata e
                                  ) ; end mutable-sek-fdata
                                  h x
             ) ; end checked-vset!
             (set-mutable-sek-fhead! e h
             ) ; end set-mutable-sek-fhead!
             (set-mutable-sek-fsize! e (unsafe-fx+ n 1
                                       ) ; end unsafe-fx+
             ) ; end set-mutable-sek-fsize!
           ) ; end lambda
       ] ; end clause
       [else
        (own-front! e
        ) ; end own-front!
        (define data (mutable-sek-fdata e
                     ) ; end mutable-sek-fdata
        ) ; end define
        (define h0 (unsafe-fx- (mutable-sek-fhead e
                               ) ; end mutable-sek-fhead
                               1
                   ) ; end unsafe-fx-
        ) ; end define
        (define h (if (unsafe-fx< h0 0
                      ) ; end unsafe-fx<
                      (unsafe-fx+ h0 LEAF-CAP
                      ) ; end unsafe-fx+
                      h0
                  ) ; end if
        ) ; end define
        (checked-vset! data h x
        ) ; end checked-vset!
        (set-mutable-sek-fhead! e h
        ) ; end set-mutable-sek-fhead!
        (set-mutable-sek-fsize! e (unsafe-fx+ n 1
                                  ) ; end unsafe-fx+
        ) ; end set-mutable-sek-fsize!
       ] ; end else
     ) ; end cond
    ] ; end clause
    [else
     (define i (mutable-sek-ifront e
               ) ; end mutable-sek-ifront
     ) ; end define
     (unless (chunk-empty? i
             ) ; end chunk-empty?
       (set-mutable-sek-middle!
        e (tree-push-front (mutable-sek-owner e
                           ) ; end mutable-sek-owner
                           (mutable-sek-middle e
                           ) ; end mutable-sek-middle
                           i (chunk-weight i
                             ) ; end chunk-weight
                           1
          ) ; end tree-push-front
       ) ; end set-mutable-sek-middle!
     ) ; end unless
     (set-mutable-sek-ifront! e (wrap-front e
                                ) ; end wrap-front
     ) ; end set-mutable-sek-ifront!
     (define data (make-vector LEAF-CAP #f
                  ) ; end make-vector
     ) ; end define
     (checked-vset! data (unsafe-fx- LEAF-CAP 1
                               ) ; end unsafe-fx-
                          x
     ) ; end checked-vset!
     (set-mutable-sek-fdata! e data
     ) ; end set-mutable-sek-fdata!
     (set-mutable-sek-fhead! e (unsafe-fx- LEAF-CAP 1
                               ) ; end unsafe-fx-
     ) ; end set-mutable-sek-fhead!
     (set-mutable-sek-fsize! e 1
     ) ; end set-mutable-sek-fsize!
     (set-mutable-sek-fshared?! e #f
     ) ; end set-mutable-sek-fshared?!
     ;; 新向量独占: 不再保留 wrap-front 给旧向量建的 support
     (set-mutable-sek-fsupport! e #f
     ) ; end set-mutable-sek-fsupport!
    ] ; end else
  ) ; end cond
) ; end define

(define (esek-push-back! e x
        ) ; end esek-push-back!
  (define n (mutable-sek-bsize e
            ) ; end mutable-sek-bsize
  ) ; end define
  (cond
    [(unsafe-fx< n LEAF-CAP
     ) ; end unsafe-fx<
     (cond
       [(not (mutable-sek-bshared? e
             ) ; end mutable-sek-bshared?
        ) ; end not
        (define data (mutable-sek-bdata e
                     ) ; end mutable-sek-bdata
        ) ; end define
        (define j (unsafe-fx+ (mutable-sek-bhead e
                              ) ; end mutable-sek-bhead
                              n
                  ) ; end unsafe-fx+
        ) ; end define
        (checked-vset! data (if (unsafe-fx>= j LEAF-CAP
                                      ) ; end unsafe-fx>=
                                      (unsafe-fx- j LEAF-CAP
                                      ) ; end unsafe-fx-
                                      j
                                  ) ; end if
                             x
        ) ; end checked-vset!
        (set-mutable-sek-bsize! e (unsafe-fx+ n 1
                                  ) ; end unsafe-fx+
        ) ; end set-mutable-sek-bsize!
       ] ; end clause
       [(claim-back! e
        ) ; end claim-back!
        (raw-set! (mutable-sek-bdata e
                  ) ; end mutable-sek-bdata
                  (mutable-sek-bhead e
                  ) ; end mutable-sek-bhead
                  n x
        ) ; end raw-set!
        (set-mutable-sek-bsize! e (unsafe-fx+ n 1
                                  ) ; end unsafe-fx+
        ) ; end set-mutable-sek-bsize!
       ] ; end clause
       [else
        (own-back! e
        ) ; end own-back!
        (raw-set! (mutable-sek-bdata e
                  ) ; end mutable-sek-bdata
                  (mutable-sek-bhead e
                  ) ; end mutable-sek-bhead
                  n x
        ) ; end raw-set!
        (set-mutable-sek-bsize! e (unsafe-fx+ n 1
                                  ) ; end unsafe-fx+
        ) ; end set-mutable-sek-bsize!
       ] ; end else
     ) ; end cond
    ] ; end clause
    [else
     (define i (mutable-sek-iback e
               ) ; end mutable-sek-iback
     ) ; end define
     (unless (chunk-empty? i
             ) ; end chunk-empty?
       (set-mutable-sek-middle!
        e (tree-push-back (mutable-sek-owner e
                          ) ; end mutable-sek-owner
                          (mutable-sek-middle e
                          ) ; end mutable-sek-middle
                          i (chunk-weight i
                            ) ; end chunk-weight
                          1
          ) ; end tree-push-back
       ) ; end set-mutable-sek-middle!
     ) ; end unless
     (set-mutable-sek-iback! e (wrap-back e
                               ) ; end wrap-back
     ) ; end set-mutable-sek-iback!
     (define data (make-vector LEAF-CAP #f
                  ) ; end make-vector
     ) ; end define
     (checked-vset! data 0 x
     ) ; end checked-vset!
     (set-mutable-sek-bdata! e data
     ) ; end set-mutable-sek-bdata!
     (set-mutable-sek-bhead! e 0
     ) ; end set-mutable-sek-bhead!
     (set-mutable-sek-bsize! e 1
     ) ; end set-mutable-sek-bsize!
     (set-mutable-sek-bshared?! e #f
     ) ; end set-mutable-sek-bshared?!
     ;; 新向量独占: 不再保留 wrap-back 给旧向量建的 support
     (set-mutable-sek-bsupport! e #f
     ) ; end set-mutable-sek-bsupport!
    ] ; end else
  ) ; end cond
) ; end define

;; ---------------------------------------------------------------------------
;; pop (前提: 非空)

;; 保证 front 非空 (若序列非空)
(define (refill-front! e
        ) ; end refill-front!
  (when (fx= 0 (mutable-sek-fsize e
               ) ; end mutable-sek-fsize
        ) ; end fx=
    (cond
      [(not (chunk-empty? (mutable-sek-ifront e
                          ) ; end mutable-sek-ifront
            ) ; end chunk-empty?
       ) ; end not
       (adopt-front! e (mutable-sek-ifront e
                       ) ; end mutable-sek-ifront
       ) ; end adopt-front!
       (set-mutable-sek-ifront! e empty-chunk
       ) ; end set-mutable-sek-ifront!
      ] ; end clause
      ;; middle 只读一次: 两次读之间另一个线程可能把它清空
      [(let ([m (mutable-sek-middle e
                ) ; end mutable-sek-middle
             ] ; end m
            ) ; end let args
         (and (not (the-empty? m
                   ) ; end the-empty?
              ) ; end not
              m
         ) ; end and
       ) ; end let
       => (lambda (m0
                  ) ; end lambda args
            (define-values (c m
                           ) ; end c
              (tree-pop-front (mutable-sek-owner e
                           ) ; end mutable-sek-owner
                           m0 1
              ) ; end tree-pop-front
            ) ; end define-values
            (set-mutable-sek-middle! e m
            ) ; end set-mutable-sek-middle!
            (adopt-front! e c
            ) ; end adopt-front!
          ) ; end lambda
      ] ; end clause
      [(not (chunk-empty? (mutable-sek-iback e
                          ) ; end mutable-sek-iback
            ) ; end chunk-empty?
       ) ; end not
       (adopt-front! e (mutable-sek-iback e
                       ) ; end mutable-sek-iback
       ) ; end adopt-front!
       (set-mutable-sek-iback! e empty-chunk
       ) ; end set-mutable-sek-iback!
      ] ; end clause
      [else
       (set-mutable-sek-fdata! e (mutable-sek-bdata e
                                 ) ; end mutable-sek-bdata
       ) ; end set-mutable-sek-fdata!
       (set-mutable-sek-fhead! e (mutable-sek-bhead e
                                 ) ; end mutable-sek-bhead
       ) ; end set-mutable-sek-fhead!
       (set-mutable-sek-fsize! e (mutable-sek-bsize e
                                 ) ; end mutable-sek-bsize
       ) ; end set-mutable-sek-fsize!
       (set-mutable-sek-fshared?! e (mutable-sek-bshared? e
                                    ) ; end mutable-sek-bshared?
       ) ; end set-mutable-sek-fshared?!
       ;; 独占侧不带 support
       (set-mutable-sek-fsupport! e (and (mutable-sek-bshared? e
                                         ) ; end mutable-sek-bshared?
                                         (mutable-sek-bsupport e
                                         ) ; end mutable-sek-bsupport
                                    ) ; end and
       ) ; end set-mutable-sek-fsupport!
       (clear-back! e
       ) ; end clear-back!
      ] ; end else
    ) ; end cond
  ) ; end when
) ; end define

(define (refill-back! e
        ) ; end refill-back!
  (when (fx= 0 (mutable-sek-bsize e
               ) ; end mutable-sek-bsize
        ) ; end fx=
    (cond
      [(not (chunk-empty? (mutable-sek-iback e
                          ) ; end mutable-sek-iback
            ) ; end chunk-empty?
       ) ; end not
       (adopt-back! e (mutable-sek-iback e
                      ) ; end mutable-sek-iback
       ) ; end adopt-back!
       (set-mutable-sek-iback! e empty-chunk
       ) ; end set-mutable-sek-iback!
      ] ; end clause
      ;; middle 只读一次: 两次读之间另一个线程可能把它清空
      [(let ([m (mutable-sek-middle e
                ) ; end mutable-sek-middle
             ] ; end m
            ) ; end let args
         (and (not (the-empty? m
                   ) ; end the-empty?
              ) ; end not
              m
         ) ; end and
       ) ; end let
       => (lambda (m0
                  ) ; end lambda args
            (define-values (c m
                           ) ; end c
              (tree-pop-back (mutable-sek-owner e
                           ) ; end mutable-sek-owner
                           m0 1
              ) ; end tree-pop-back
            ) ; end define-values
            (set-mutable-sek-middle! e m
            ) ; end set-mutable-sek-middle!
            (adopt-back! e c
            ) ; end adopt-back!
          ) ; end lambda
      ] ; end clause
      [(not (chunk-empty? (mutable-sek-ifront e
                          ) ; end mutable-sek-ifront
            ) ; end chunk-empty?
       ) ; end not
       (adopt-back! e (mutable-sek-ifront e
                      ) ; end mutable-sek-ifront
       ) ; end adopt-back!
       (set-mutable-sek-ifront! e empty-chunk
       ) ; end set-mutable-sek-ifront!
      ] ; end clause
      [else
       (set-mutable-sek-bdata! e (mutable-sek-fdata e
                                 ) ; end mutable-sek-fdata
       ) ; end set-mutable-sek-bdata!
       (set-mutable-sek-bhead! e (mutable-sek-fhead e
                                 ) ; end mutable-sek-fhead
       ) ; end set-mutable-sek-bhead!
       (set-mutable-sek-bsize! e (mutable-sek-fsize e
                                 ) ; end mutable-sek-fsize
       ) ; end set-mutable-sek-bsize!
       (set-mutable-sek-bshared?! e (mutable-sek-fshared? e
                                    ) ; end mutable-sek-fshared?
       ) ; end set-mutable-sek-bshared?!
       ;; 独占侧不带 support
       (set-mutable-sek-bsupport! e (and (mutable-sek-fshared? e
                                         ) ; end mutable-sek-fshared?
                                         (mutable-sek-fsupport e
                                         ) ; end mutable-sek-fsupport
                                    ) ; end and
       ) ; end set-mutable-sek-bsupport!
       (clear-front! e
       ) ; end clear-front!
      ] ; end else
    ) ; end cond
  ) ; end when
) ; end define

(define (esek-pop-front! e
        ) ; end esek-pop-front!
  (when (fx= 0 (mutable-sek-fsize e
               ) ; end mutable-sek-fsize
        ) ; end fx=
    (refill-front! e
    ) ; end refill-front!
  ) ; end when
  (define data (mutable-sek-fdata e
               ) ; end mutable-sek-fdata
  ) ; end define
  (define h (mutable-sek-fhead e
            ) ; end mutable-sek-fhead
  ) ; end define
  (define n (mutable-sek-fsize e
            ) ; end mutable-sek-fsize
  ) ; end define
  ;; 补充后仍为空只能是另一个线程 pop 了
  (unless (fx> n 0
          ) ; end fx>
    (concurrent-modification
    ) ; end concurrent-modification
  ) ; end unless
  (define x (checked-vref data h
            ) ; end checked-vref
  ) ; end define
  (unless (mutable-sek-fshared? e
          ) ; end mutable-sek-fshared?
    (checked-vset! data h #f
    ) ; end checked-vset!
  ) ; end unless
  (define h1 (unsafe-fx+ h 1
             ) ; end unsafe-fx+
  ) ; end define
  (set-mutable-sek-fhead! e (if (unsafe-fx>= h1 (unsafe-vector*-length data
                                                ) ; end unsafe-vector*-length
                                ) ; end unsafe-fx>=
                                0 h1
                            ) ; end if
  ) ; end set-mutable-sek-fhead!
  (set-mutable-sek-fsize! e (unsafe-fx- n 1
                            ) ; end unsafe-fx-
  ) ; end set-mutable-sek-fsize!
  x
) ; end define

(define (esek-pop-back! e
        ) ; end esek-pop-back!
  (when (fx= 0 (mutable-sek-bsize e
               ) ; end mutable-sek-bsize
        ) ; end fx=
    (refill-back! e
    ) ; end refill-back!
  ) ; end when
  (define data (mutable-sek-bdata e
               ) ; end mutable-sek-bdata
  ) ; end define
  (define h (mutable-sek-bhead e
            ) ; end mutable-sek-bhead
  ) ; end define
  (define n (mutable-sek-bsize e
            ) ; end mutable-sek-bsize
  ) ; end define
  ;; 补充后仍为空只能是另一个线程 pop 了
  (unless (fx> n 0
          ) ; end fx>
    (concurrent-modification
    ) ; end concurrent-modification
  ) ; end unless
  (define j (unsafe-fx+ h (unsafe-fx- n 1
                          ) ; end unsafe-fx-
            ) ; end unsafe-fx+
  ) ; end define
  (define cap (unsafe-vector*-length data
              ) ; end unsafe-vector*-length
  ) ; end define
  (define i (if (unsafe-fx>= j cap
                ) ; end unsafe-fx>=
                (unsafe-fx- j cap
                ) ; end unsafe-fx-
                j
            ) ; end if
  ) ; end define
  (define x (checked-vref data i
            ) ; end checked-vref
  ) ; end define
  (unless (mutable-sek-bshared? e
          ) ; end mutable-sek-bshared?
    (checked-vset! data i #f
    ) ; end checked-vset!
  ) ; end unless
  (set-mutable-sek-bsize! e (unsafe-fx- n 1
                            ) ; end unsafe-fx-
  ) ; end set-mutable-sek-bsize!
  x
) ; end define

(define (esek-first e
        ) ; end esek-first
  (when (fx= 0 (mutable-sek-fsize e
               ) ; end mutable-sek-fsize
        ) ; end fx=
    (refill-front! e
    ) ; end refill-front!
  ) ; end when
  (checked-vref (mutable-sek-fdata e
                      ) ; end mutable-sek-fdata
                      (mutable-sek-fhead e
                      ) ; end mutable-sek-fhead
  ) ; end checked-vref
) ; end define

(define (esek-last e
        ) ; end esek-last
  (when (fx= 0 (mutable-sek-bsize e
               ) ; end mutable-sek-bsize
        ) ; end fx=
    (refill-back! e
    ) ; end refill-back!
  ) ; end when
  (define data (mutable-sek-bdata e
               ) ; end mutable-sek-bdata
  ) ; end define
  (define j (unsafe-fx+ (mutable-sek-bhead e
                        ) ; end mutable-sek-bhead
                        (unsafe-fx- (mutable-sek-bsize e
                                    ) ; end mutable-sek-bsize
                                    1
                        ) ; end unsafe-fx-
            ) ; end unsafe-fx+
  ) ; end define
  (define cap (unsafe-vector*-length data
              ) ; end unsafe-vector*-length
  ) ; end define
  (checked-vref data (if (unsafe-fx>= j cap
                               ) ; end unsafe-fx>=
                               (unsafe-fx- j cap
                               ) ; end unsafe-fx-
                               j
                           ) ; end if
  ) ; end checked-vref
) ; end define

;; ---------------------------------------------------------------------------
;; ref / set!

(begin-encourage-inline
  (define (raw-ref data h i
          ) ; end raw-ref
    (define j (unsafe-fx+ h i
              ) ; end unsafe-fx+
    ) ; end define
    (define cap (unsafe-vector*-length data
                ) ; end unsafe-vector*-length
    ) ; end define
    (checked-vref data (if (unsafe-fx>= j cap
                                 ) ; end unsafe-fx>=
                                 (unsafe-fx- j cap
                                 ) ; end unsafe-fx-
                                 j
                             ) ; end if
    ) ; end checked-vref
  ) ; end define
  (define (raw-set! data h i x
          ) ; end raw-set!
    (define j (unsafe-fx+ h i
              ) ; end unsafe-fx+
    ) ; end define
    (define cap (unsafe-vector*-length data
                ) ; end unsafe-vector*-length
    ) ; end define
    (checked-vset! data (if (unsafe-fx>= j cap
                                  ) ; end unsafe-fx>=
                                  (unsafe-fx- j cap
                                  ) ; end unsafe-fx-
                                  j
                              ) ; end if
                         x
    ) ; end checked-vset!
  ) ; end define
) ; end begin-encourage-inline

;; 越界时才算长度报错 (正常路径不多走一遍五段权重); i 已是非负 fixnum
(define (range-fail who e i
        ) ; end range-fail
  (raise-range-error who "mutable-sek" "" i e 0 (fx- (esek-length e
                                                     ) ; end esek-length
                                                     1
                                                ) ; end fx-
  ) ; end raise-range-error
) ; end define

(define (esek-ref/checked who e i
        ) ; end esek-ref/checked
  (define wf (mutable-sek-fsize e
             ) ; end mutable-sek-fsize
  ) ; end define
  (cond
    [(unsafe-fx< i wf
     ) ; end unsafe-fx<
     (raw-ref (mutable-sek-fdata e
              ) ; end mutable-sek-fdata
              (mutable-sek-fhead e
              ) ; end mutable-sek-fhead
              i
     ) ; end raw-ref
    ] ; end clause
    [else
     (define i1 (unsafe-fx- i wf
                ) ; end unsafe-fx-
     ) ; end define
     (define fi (mutable-sek-ifront e
                ) ; end mutable-sek-ifront
     ) ; end define
     (define wfi (chunk-weight fi
                 ) ; end chunk-weight
     ) ; end define
     (cond
       [(unsafe-fx< i1 wfi
        ) ; end unsafe-fx<
        (chunk-ref fi i1
        ) ; end chunk-ref
       ] ; end clause
       [else
        (define i2 (unsafe-fx- i1 wfi
                   ) ; end unsafe-fx-
        ) ; end define
        (define m (mutable-sek-middle e
                  ) ; end mutable-sek-middle
        ) ; end define
        (define wm (tree-weight m
                   ) ; end tree-weight
        ) ; end define
        (cond
          [(unsafe-fx< i2 wm
           ) ; end unsafe-fx<
           (tree-ref m i2 1
           ) ; end tree-ref
          ] ; end clause
          [else
           (define i3 (unsafe-fx- i2 wm
                      ) ; end unsafe-fx-
           ) ; end define
           (define bi (mutable-sek-iback e
                      ) ; end mutable-sek-iback
           ) ; end define
           (define wbi (chunk-weight bi
                       ) ; end chunk-weight
           ) ; end define
           (cond
             [(unsafe-fx< i3 wbi
              ) ; end unsafe-fx<
              (chunk-ref bi i3
              ) ; end chunk-ref
             ] ; end clause
             [else
              (define i4 (unsafe-fx- i3 wbi
                         ) ; end unsafe-fx-
              ) ; end define
              (if (unsafe-fx< i4 (mutable-sek-bsize e
                                 ) ; end mutable-sek-bsize
                  ) ; end unsafe-fx<
                  (raw-ref (mutable-sek-bdata e
                           ) ; end mutable-sek-bdata
                           (mutable-sek-bhead e
                           ) ; end mutable-sek-bhead
                           i4
                  ) ; end raw-ref
                  (range-fail who e i
                  ) ; end range-fail
              ) ; end if
             ] ; end else
           ) ; end cond
          ] ; end else
        ) ; end cond
       ] ; end else
     ) ; end cond
    ] ; end else
  ) ; end cond
) ; end define

(define (esek-ref e i
        ) ; end esek-ref
  (esek-ref/checked 'mutable-sek-ref e i
  ) ; end esek-ref/checked
) ; end define

(define (esek-set!/checked who e i x
        ) ; end esek-set!/checked
  (define wf (mutable-sek-fsize e
             ) ; end mutable-sek-fsize
  ) ; end define
  (cond
    [(unsafe-fx< i wf
     ) ; end unsafe-fx<
     (own-front! e
     ) ; end own-front!
     (raw-set! (mutable-sek-fdata e
               ) ; end mutable-sek-fdata
               (mutable-sek-fhead e
               ) ; end mutable-sek-fhead
               i x
     ) ; end raw-set!
    ] ; end clause
    [else
     (define id (mutable-sek-owner e
                ) ; end mutable-sek-owner
     ) ; end define
     (define i1 (unsafe-fx- i wf
                ) ; end unsafe-fx-
     ) ; end define
     (define fi (mutable-sek-ifront e
                ) ; end mutable-sek-ifront
     ) ; end define
     (define wfi (chunk-weight fi
                 ) ; end chunk-weight
     ) ; end define
     (cond
       [(unsafe-fx< i1 wfi
        ) ; end unsafe-fx<
        (set-mutable-sek-ifront! e (chunk-set id fi i1 x 0
                                   ) ; end chunk-set
        ) ; end set-mutable-sek-ifront!
       ] ; end clause
       [else
        (define i2 (unsafe-fx- i1 wfi
                   ) ; end unsafe-fx-
        ) ; end define
        (define m (mutable-sek-middle e
                  ) ; end mutable-sek-middle
        ) ; end define
        (define wm (tree-weight m
                   ) ; end tree-weight
        ) ; end define
        (cond
          [(unsafe-fx< i2 wm
           ) ; end unsafe-fx<
           (set-mutable-sek-middle! e (tree-set id m i2 x 1
                                      ) ; end tree-set
           ) ; end set-mutable-sek-middle!
          ] ; end clause
          [else
           (define i3 (unsafe-fx- i2 wm
                      ) ; end unsafe-fx-
           ) ; end define
           (define bi (mutable-sek-iback e
                      ) ; end mutable-sek-iback
           ) ; end define
           (define wbi (chunk-weight bi
                       ) ; end chunk-weight
           ) ; end define
           (cond
             [(unsafe-fx< i3 wbi
              ) ; end unsafe-fx<
              (set-mutable-sek-iback! e (chunk-set id bi i3 x 0
                                        ) ; end chunk-set
              ) ; end set-mutable-sek-iback!
             ] ; end clause
             [else
              (define i4 (unsafe-fx- i3 wbi
                         ) ; end unsafe-fx-
              ) ; end define
              (cond
                [(unsafe-fx< i4 (mutable-sek-bsize e
                                ) ; end mutable-sek-bsize
                 ) ; end unsafe-fx<
                 (own-back! e
                 ) ; end own-back!
                 (raw-set! (mutable-sek-bdata e
                           ) ; end mutable-sek-bdata
                           (mutable-sek-bhead e
                           ) ; end mutable-sek-bhead
                           i4 x
                 ) ; end raw-set!
                ] ; end clause
                [else (range-fail who e i
                      ) ; end range-fail
                ] ; end else
              ) ; end cond
             ] ; end else
           ) ; end cond
          ] ; end else
        ) ; end cond
       ] ; end else
     ) ; end cond
    ] ; end else
  ) ; end cond
) ; end define

(define (esek-set! e i x
        ) ; end esek-set!
  (esek-set!/checked 'mutable-sek-set! e i x
  ) ; end esek-set!/checked
) ; end define

;; ---------------------------------------------------------------------------
;; 形态转换

(define (esek-clear! e
        ) ; end esek-clear!
  (set-mutable-sek-owner! e (make-owner
                            ) ; end make-owner
  ) ; end set-mutable-sek-owner!
  (clear-front! e
  ) ; end clear-front!
  (set-mutable-sek-ifront! e empty-chunk
  ) ; end set-mutable-sek-ifront!
  (set-mutable-sek-middle! e the-empty
  ) ; end set-mutable-sek-middle!
  (set-mutable-sek-iback! e empty-chunk
  ) ; end set-mutable-sek-iback!
  (clear-back! e
  ) ; end clear-back!
) ; end define

;; 把内块压入 middle、两侧包装成 chunk, 返回满足层不变量的深度 0 树 (owner 不变),
;; 并把 e 的状态同步成这棵树 (populate 可能原地改了 e 独占的块, 所以必须回写);
;; 之后两侧视为共享 (惰性写时复制 / 单调认领)。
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
  (define f0 (wrap-front e
             ) ; end wrap-front
  ) ; end define
  (define b0 (wrap-back e
             ) ; end wrap-back
  ) ; end define
  ;; 只有 back 有元素 (push-back 建起来再 snapshot 的常见形态) 时把它放到 front:
  ;; 两种都是合法的层, 放 front 让随机 ref 少判断一次
  (define-values (f b
                 ) ; end f
    (if (and (chunk-empty? f0
             ) ; end chunk-empty?
             (the-empty? m2
             ) ; end the-empty?
        ) ; end and
        (values b0 f0
        ) ; end values
        (values f0 b0
        ) ; end values
    ) ; end if
  ) ; end define-values
  (define w (fx+ (chunk-weight f
                 ) ; end chunk-weight
                 (fx+ (tree-weight m2
                      ) ; end tree-weight
                      (chunk-weight b
                      ) ; end chunk-weight
                 ) ; end fx+
            ) ; end fx+
  ) ; end define
  (cond
    [(fx= 0 w
     ) ; end fx=
     (set-mutable-sek-middle! e the-empty
     ) ; end set-mutable-sek-middle!
     the-empty
    ] ; end clause
    [else
     (define t0 (level w f m2 b
                ) ; end level
     ) ; end define
     (define t (populate-back id (populate-front id t0 0
                                 ) ; end populate-front
                              0
               ) ; end populate-back
     ) ; end define
     ;; populate 没动 (常见): e 的两侧已由 wrap 标成共享、middle 就是 m2, 不必回写
     (if (eq? t t0
         ) ; end eq?
         (set-mutable-sek-middle! e m2
         ) ; end set-mutable-sek-middle!
         (sync-from-tree! e t
         ) ; end sync-from-tree!
     ) ; end if
     t
    ] ; end else
  ) ; end cond
) ; end define

;; e 的五段 := 树 t 的三段 (两侧共享)
(define (sync-from-tree! e t
        ) ; end sync-from-tree!
  (set-mutable-sek-ifront! e empty-chunk
  ) ; end set-mutable-sek-ifront!
  (set-mutable-sek-iback! e empty-chunk
  ) ; end set-mutable-sek-iback!
  (cond
    [(the-empty? t
     ) ; end the-empty?
     (clear-front! e
     ) ; end clear-front!
     (set-mutable-sek-middle! e the-empty
     ) ; end set-mutable-sek-middle!
     (clear-back! e
     ) ; end clear-back!
    ] ; end clause
    [else
     (adopt-shared-front! e (level-front t
                            ) ; end level-front
     ) ; end adopt-shared-front!
     (set-mutable-sek-middle! e (level-middle t
                                ) ; end level-middle
     ) ; end set-mutable-sek-middle!
     (adopt-shared-back! e (level-back t
                           ) ; end level-back
     ) ; end adopt-shared-back!
    ] ; end else
  ) ; end cond
) ; end define

;; 用树装回 (新 owner); 两侧共享
(define (tree->esek! e t
        ) ; end tree->esek!
  (set-mutable-sek-owner! e (make-owner
                            ) ; end make-owner
  ) ; end set-mutable-sek-owner!
  (sync-from-tree! e t
  ) ; end sync-from-tree!
) ; end define

;; snapshot: O(1); e 换新 owner, 两侧惰性复制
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
  (define t (root->level r
            ) ; end root->level
  ) ; end define
  (cond
    [(the-empty? t
     ) ; end the-empty?
     (make-esek
     ) ; end make-esek
    ] ; end clause
    [else
     (define f (level-front t
               ) ; end level-front
     ) ; end define
     (define b (level-back t
               ) ; end level-back
     ) ; end define
     (mutable-sek (make-owner
                  ) ; end make-owner
                  (chunk-data f
                  ) ; end chunk-data
                  (chunk-vhead f
                  ) ; end chunk-vhead
                  (chunk-vsize f
                  ) ; end chunk-vsize
                  #t (chunk-support f
                     ) ; end chunk-support
                  empty-chunk (level-middle t
                              ) ; end level-middle
                  empty-chunk
                  (chunk-data b
                  ) ; end chunk-data
                  (chunk-vhead b
                  ) ; end chunk-vhead
                  (chunk-vsize b
                  ) ; end chunk-vsize
                  #t (chunk-support b
                     ) ; end chunk-support
     ) ; end mutable-sek
    ] ; end else
  ) ; end cond
) ; end define

(define (esek-copy e
        ) ; end esek-copy
  (root->esek (esek-snapshot e
              ) ; end esek-snapshot
  ) ; end root->esek
) ; end define

;; dst := dst ; src, src 清空换 owner
;; dst := dst ; src, src 清空换 owner。dst eq? src 时追加自身的一份副本 (长度加倍):
;; 先换 owner 使 dst 的每个块都成为共享块, 再把树与自身拼接 (与内核 sek-esek-append! 一致)
(define (esek-append! dst src
        ) ; end esek-append!
  (cond
    [(eq? dst src
     ) ; end eq?
     (define t (esek->tree dst
               ) ; end esek->tree
     ) ; end define
     (set-mutable-sek-owner! dst (make-owner
                                 ) ; end make-owner
     ) ; end set-mutable-sek-owner!
     (sync-from-tree! dst (tree-concat (mutable-sek-owner dst
                                       ) ; end mutable-sek-owner
                                       t t 0
                          ) ; end tree-concat
     ) ; end sync-from-tree!
    ] ; end clause
    [else
     (define t1 (esek->tree dst
                ) ; end esek->tree
     ) ; end define
     (define t2 (esek->tree src
                ) ; end esek->tree
     ) ; end define
     (esek-clear! src
     ) ; end esek-clear!
     (define id (mutable-sek-owner dst
                ) ; end mutable-sek-owner
     ) ; end define
     (define t (tree-concat id t1 t2 0
               ) ; end tree-concat
     ) ; end define
     ;; dst 的 owner 不变: t2 中的块 owner 已死, dst 独占的块仍独占; 两侧按共享装入
     (sync-from-tree! dst t
     ) ; end sync-from-tree!
    ] ; end else
  ) ; end cond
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

(define (raw-for-each data h n proc
        ) ; end raw-for-each
  (define cap (unsafe-vector*-length data
              ) ; end unsafe-vector*-length
  ) ; end define
  (let loop ([q 0
             ] ; end q
            ) ; end form
    (when (unsafe-fx< q n
          ) ; end unsafe-fx<
      (define j (unsafe-fx+ h q
                ) ; end unsafe-fx+
      ) ; end define
      (proc (checked-vref data (if (unsafe-fx>= j cap
                                         ) ; end unsafe-fx>=
                                         (unsafe-fx- j cap
                                         ) ; end unsafe-fx-
                                         j
                                     ) ; end if
            ) ; end checked-vref
      ) ; end proc
      (loop (unsafe-fx+ q 1
            ) ; end unsafe-fx+
      ) ; end loop
    ) ; end when
  ) ; end let
) ; end define

(define (raw-fold data h n proc acc
        ) ; end raw-fold
  (define cap (unsafe-vector*-length data
              ) ; end unsafe-vector*-length
  ) ; end define
  (let loop ([q 0
             ] ; end q
             [acc acc
             ] ; end acc
            ) ; end form
    (if (unsafe-fx< q n
        ) ; end unsafe-fx<
        (let ([j (unsafe-fx+ h q
                 ) ; end unsafe-fx+
              ] ; end j
             ) ; end form
          (loop (unsafe-fx+ q 1
                ) ; end unsafe-fx+
                (proc (checked-vref data (if (unsafe-fx>= j cap
                                                   ) ; end unsafe-fx>=
                                                   (unsafe-fx- j cap
                                                   ) ; end unsafe-fx-
                                                   j
                                               ) ; end if
                      ) ; end checked-vref
                      acc
                ) ; end proc
          ) ; end loop
        ) ; end let
        acc
    ) ; end if
  ) ; end let
) ; end define

(define (esek-for-each e proc
        ) ; end esek-for-each
  (let loop ([cur (esek-cursor e
                  ) ; end esek-cursor
             ] ; end cur
            ) ; end form
    (define-values (v s end cur*
                   ) ; end v
      (cursor-next cur
      ) ; end cursor-next
    ) ; end define-values
    (when v
      (let seg ([i s
                ] ; end i
               ) ; end form
        (when (fx< i end
              ) ; end fx<
          (proc (vector*-ref v i
                ) ; end vector*-ref
          ) ; end proc
          (seg (fx+ i 1
               ) ; end fx+
          ) ; end seg
        ) ; end when
      ) ; end let
      (loop cur*
      ) ; end loop
    ) ; end when
  ) ; end let
) ; end define

(define (esek-fold e proc acc
        ) ; end esek-fold
  (let loop ([cur (esek-cursor e
                  ) ; end esek-cursor
             ] ; end cur
             [acc acc
             ] ; end acc
            ) ; end form
    (define-values (v s end cur*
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
                (if (fx< i end
                    ) ; end fx<
                    (seg (fx+ i 1
                         ) ; end fx+
                         (proc (vector*-ref v i
                               ) ; end vector*-ref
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

(define (esek->list e
        ) ; end esek->list
  (reverse (esek-fold e cons '()
           ) ; end esek-fold
  ) ; end reverse
) ; end define

(define (esek->vector e
        ) ; end esek->vector
  (define v (checked-make-vector (esek-length e
                                 ) ; end esek-length
            ) ; end checked-make-vector
  ) ; end define
  (esek-fold e (lambda (x i
                       ) ; end x
                 (checked-vset! v i x
                 ) ; end checked-vset!
                 (fx+ i 1
                 ) ; end fx+
               ) ; end lambda
             0
  ) ; end esek-fold
  v
) ; end define

;; 分段游标 (与 root-cursor 同协议)
(define (raw-segs data h n
        ) ; end raw-segs
  (define cap (unsafe-vector*-length data
              ) ; end unsafe-vector*-length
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
     (list (vector 'seg data h (fx+ h n
                               ) ; end fx+
           ) ; end vector
     ) ; end list
    ] ; end clause
    [else (list (vector 'seg data h cap
                ) ; end vector
                (vector 'seg data 0 (fx- n (fx- cap h
                                           ) ; end fx-
                                    ) ; end fx-
                ) ; end vector
          ) ; end list
    ] ; end else
  ) ; end cond
) ; end define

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
  (append (raw-segs (mutable-sek-fdata e
                    ) ; end mutable-sek-fdata
                    (mutable-sek-fhead e
                    ) ; end mutable-sek-fhead
                    (mutable-sek-fsize e
                    ) ; end mutable-sek-fsize
          ) ; end raw-segs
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
          (raw-segs (mutable-sek-bdata e
                    ) ; end mutable-sek-bdata
                    (mutable-sek-bhead e
                    ) ; end mutable-sek-bhead
                    (mutable-sek-bsize e
                    ) ; end mutable-sek-bsize
          ) ; end raw-segs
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
  (define (check-raw data h n shared? support
          ) ; end check-raw
    (define cap (vector-length data
                ) ; end vector-length
    ) ; end define
    (unless (fx<= n cap
            ) ; end fx<=
      (error who "raw side larger than its vector: ~a > ~a" n cap
      ) ; end error
    ) ; end unless
    (unless (or (fx= n 0
                ) ; end fx=
                (fx< h cap
                ) ; end fx<
            ) ; end or
      (error who "raw head out of range"
      ) ; end error
    ) ; end unless
    (unless (or shared? (fx= cap LEAF-CAP
                        ) ; end fx=
            ) ; end or
      (error who "owned raw side must have LEAF-CAP slots"
      ) ; end error
    ) ; end unless
    ;; 独占侧不得保留 support 记录 (否则旧 support 及其向量一直可达)
    (when (and (not shared?
               ) ; end not
               support
          ) ; end and
      (error who "owned raw side must not keep a support record"
      ) ; end error
    ) ; end when
  ) ; end define
  (check-raw (mutable-sek-fdata e
             ) ; end mutable-sek-fdata
             (mutable-sek-fhead e
             ) ; end mutable-sek-fhead
             (mutable-sek-fsize e
             ) ; end mutable-sek-fsize
             (mutable-sek-fshared? e
             ) ; end mutable-sek-fshared?
             (mutable-sek-fsupport e
             ) ; end mutable-sek-fsupport
  ) ; end check-raw
  (check-raw (mutable-sek-bdata e
             ) ; end mutable-sek-bdata
             (mutable-sek-bhead e
             ) ; end mutable-sek-bhead
             (mutable-sek-bsize e
             ) ; end mutable-sek-bsize
             (mutable-sek-bshared? e
             ) ; end mutable-sek-bshared?
             (mutable-sek-bsupport e
             ) ; end mutable-sek-bsupport
  ) ; end check-raw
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
