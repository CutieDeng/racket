#lang racket/base

;; racket/private/sek-fallback — 驱动层的 pure-Racket 后端 (racket/sek 的适配器在没有内核
;; core-sek-* 原语时绑定到这里; 有内核时这个模块不被加载)
;;
;; 依据 Charguéraud & Pottier, "A Catenable, Splittable, Transient Sequence
;; Data Structure", PACMPL 10 (ICFP) 308, 2026. 从零实现, 见 sek.design.md。
;;
;; 两种形态:
;;   sek          持久 (不可变值), 每个操作返回新序列;
;;   mutable-sek  短暂 (原地更新);
;;   mutable-sek-snapshot / sek->mutable-sek 在两者之间 O(1) 转换 (长序列)。
;;
;; 复杂度 (K = 块容量, n = 长度): ref/set O(K log_K n), 全 packed 时 ref O(log_K n);
;; 两端 push O(K log_K n) (顶层对齐时 O(1)), pop O(log_K n) (顶层 O(1));
;; append/split O(K log_K n + log_K^2 n); 短暂 push/pop 摊还 O(log_K N)。

(require racket/fixnum
         racket/unsafe/ops
         racket/performance-hint
         (only-in racket/private/for prop:sequence prop:stream
         ) ; end only-in
         racket/private/serialize-structs
         (only-in racket/private/sort vector-sort!
         ) ; end only-in
         ;; 驱动层只依赖组件层/计算层的 sek-ptree 与 sek-etree; 块层名字经 sek-ptree 转发
         "sek-ptree.rkt"
         "sek-etree.rkt"
         "sek-concurrent.rkt"
) ; end require

(provide sek sek? empty-sek sek-empty? sek-length
         sek-ref sek-set sek-first sek-last sek-rest
         sek-push-front sek-push-back sek-pop-front sek-pop-back
         sek-append sek-split sek-take sek-drop sek-sublist
         sek-take-right sek-drop-right
         sek-insert sek-delete
         sek-map sek-for-each sek-fold sek-filter sek-reverse
         sek-member? sek-index-of sek-find sek-sort
         list->sek sek->list vector->sek sek->vector sequence->sek
         sek-cursor-start sek-cursor-next in-sek/proc
         sek->mutable-sek mutable-sek-snapshot mutable-sek-copy
         ;; 短暂
         mutable-sek mutable-sek? make-mutable-sek
         mutable-sek-empty? mutable-sek-length
         mutable-sek-ref mutable-sek-set! mutable-sek-first mutable-sek-last
         mutable-sek-push-front! mutable-sek-push-back!
         mutable-sek-pop-front! mutable-sek-pop-back!
         mutable-sek-append! mutable-sek-split! mutable-sek-clear!
         mutable-sek-for-each mutable-sek-fold
         list->mutable-sek mutable-sek->list vector->mutable-sek mutable-sek->vector
         sequence->mutable-sek
         mutable-sek-cursor-start in-mutable-sek/proc
         sek-struct? sek-struct sek-root
         ;; 测试用的不变量校验
         sek-check mutable-sek-check
) ; end provide

;; ===========================================================================
;; 持久 sek: 根 = the-empty | 短向量 | level

(define (sek-print s port mode
        ) ; end sek-print
  (case mode
    [(#t #f
     ) ; end t
     (write-string "#<sek" port
     ) ; end write-string
     (unless (sek-empty? s
             ) ; end sek-empty?
       (write-string ":" port
       ) ; end write-string
     ) ; end unless
    ] ; end clause
    [else (write-string "(sek" port
          ) ; end write-string
    ] ; end else
  ) ; end case
  (root-for-each (sek-root/unchecked s
                 ) ; end sek-root/unchecked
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
  ) ; end root-for-each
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

(define (sek-equal? a b recur
        ) ; end sek-equal?
  (and (fx= (sek-length a
            ) ; end sek-length
            (sek-length b
            ) ; end sek-length
       ) ; end fx=
       (let loop ([ca (root-cursor (sek-root a
                                   ) ; end sek-root
                      ) ; end root-cursor
                  ] ; end ca
                  [cb (root-cursor (sek-root b
                                   ) ; end sek-root
                      ) ; end root-cursor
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

(define (sek-hash s recur
        ) ; end sek-hash
  (root-fold (sek-root/unchecked s
             ) ; end sek-root/unchecked
             (lambda (x acc
                     ) ; end x
               (fx+/wraparound (fx*/wraparound acc 31
                               ) ; end fx*/wraparound
                               (recur x
                               ) ; end recur
               ) ; end fx+/wraparound
             ) ; end lambda
             (sek-length s
             ) ; end sek-length
  ) ; end root-fold
) ; end define

(struct sek-struct (root
                   ) ; end root
  #:authentic #:sealed
  #:reflection-name 'sek
  #:property prop:custom-print-quotable 'never
  #:property prop:custom-write sek-print
  #:property prop:equal+hash (list sek-equal? sek-hash (lambda (s recur
                                                               ) ; end s
                                                         (sek-length s
                                                         ) ; end sek-length
                                                       ) ; end lambda
                             ) ; end list
  #:property prop:sequence (lambda (s
                                   ) ; end s
                             (in-sek/proc s
                             ) ; end in-sek/proc
                           ) ; end lambda
  #:property prop:stream (vector (lambda (s
                                         ) ; end s
                                   (sek-empty? s
                                   ) ; end sek-empty?
                                 ) ; end lambda
                                 (lambda (s
                                         ) ; end s
                                   (sek-first s
                                   ) ; end sek-first
                                 ) ; end lambda
                                 (lambda (s
                                         ) ; end s
                                   (sek-rest s
                                   ) ; end sek-rest
                                 ) ; end lambda
                         ) ; end vector
  #:property prop:serializable
  (make-serialize-info (lambda (s
                               ) ; end s
                         (vector (sek->vector s
                                 ) ; end sek->vector
                         ) ; end vector
                       ) ; end lambda
                       ;; 反序列化入口统一在 racket/sek 的 deserialize 子模块: 序列化形式
                       ;; 不含后端私有模块路径, 一个后端写出的数据另一个后端可以读入
                       (cons 'deserialize-sek
                             (module-path-index-join '(submod racket/sek deserialize
                                                      ) ; end submod
                                                     #f
                             ) ; end module-path-index-join
                       ) ; end cons
                       #f
                       (or (current-load-relative-directory
                           ) ; end current-load-relative-directory
                           (current-directory
                           ) ; end current-directory
                       ) ; end or
  ) ; end make-serialize-info
) ; end struct

(define sek? sek-struct?
) ; end define
(define sek-root sek-struct-root
) ; end define
;; 入口 check-sek 之后的根读取不再做记录检查 (理由同 sek-chunk.rkt 的 support 定义处)
(define-syntax-rule (sek-root/unchecked s
                    ) ; end sek-root/unchecked
  (unsafe-struct*-ref s 0
  ) ; end unsafe-struct*-ref
) ; end define-syntax-rule

;; 测试用: 暴露根与校验
(module+ internals
  (provide sek-root root-check esek-check
  ) ; end provide
) ; end module+
(define (wrap root
        ) ; end wrap
  (if (the-empty? root
      ) ; end the-empty?
      empty-sek (sek-struct root
                ) ; end sek-struct
  ) ; end if
) ; end define

(define empty-sek (sek-struct the-empty
                  ) ; end sek-struct
) ; end define

(define-syntax-rule (check-sek who s
                    ) ; end check-sek
  (unless (sek? s
          ) ; end sek?
    (raise-argument-error who "sek?" s
    ) ; end raise-argument-error
  ) ; end unless
) ; end define-syntax-rule

(define (index-fail who s n i
        ) ; end index-fail
  (if (exact-nonnegative-integer? i
      ) ; end exact-nonnegative-integer?
      (raise-range-error who "sek" "" i s 0 (fx- n 1
                                            ) ; end fx-
      ) ; end raise-range-error
      (raise-argument-error who "exact-nonnegative-integer?" i
      ) ; end raise-argument-error
  ) ; end if
) ; end define

(define (bound-fail who s n i
        ) ; end bound-fail
  (if (exact-nonnegative-integer? i
      ) ; end exact-nonnegative-integer?
      (raise-range-error who "sek" "" i s 0 n
      ) ; end raise-range-error
      (raise-argument-error who "exact-nonnegative-integer?" i
      ) ; end raise-argument-error
  ) ; end if
) ; end define

(define-syntax-rule (check-index who s n i
                    ) ; end check-index
  (unless (and (fixnum? i
               ) ; end fixnum?
               (fx>= i 0
               ) ; end fx>=
               (fx< i n
               ) ; end fx<
          ) ; end and
    (index-fail who s n i
    ) ; end index-fail
  ) ; end unless
) ; end define-syntax-rule

(define-syntax-rule (check-bound who s n i
                    ) ; end check-bound
  (unless (and (fixnum? i
               ) ; end fixnum?
               (fx>= i 0
               ) ; end fx>=
               (fx<= i n
               ) ; end fx<=
          ) ; end and
    (bound-fail who s n i
    ) ; end bound-fail
  ) ; end unless
) ; end define-syntax-rule

(define (check-nonempty who s
        ) ; end check-nonempty
  (when (sek-empty? s
        ) ; end sek-empty?
    (raise-arguments-error who "sek is empty" "sek" s
    ) ; end raise-arguments-error
  ) ; end when
) ; end define

(define (check-proc who proc arity
        ) ; end check-proc
  (unless (and (procedure? proc
               ) ; end procedure?
               (procedure-arity-includes? proc arity
               ) ; end procedure-arity-includes?
          ) ; end and
    (raise-argument-error who (format "(procedure-arity-includes/c ~a)" arity
                              ) ; end format
                          proc
    ) ; end raise-argument-error
  ) ; end unless
) ; end define

(define (sek . xs
        ) ; end sek
  (wrap (list->root xs
        ) ; end list->root
  ) ; end wrap
) ; end define

(define (sek-empty? s
        ) ; end sek-empty?
  (check-sek 'sek-empty? s
  ) ; end check-sek
  (the-empty? (sek-root/unchecked s
              ) ; end sek-root/unchecked
  ) ; end the-empty?
) ; end define

(define (sek-length s
        ) ; end sek-length
  (check-sek 'sek-length s
  ) ; end check-sek
  (root-length (sek-root/unchecked s
               ) ; end sek-root/unchecked
  ) ; end root-length
) ; end define

;; ---- ref 的计算层路径在本模块内联展开 ----------------------------------------
;; 分层是抽象的: 下面几个函数在逻辑上属于计算层 (与 sek-ptree 的 tree-ref、sek-chunk 的
;; chunk-descend / chunk-ref 等价), 之所以抄在驱动层文件里, 是因为 schemify 不把它们跨
;; 模块内联 (实测 chunk-ref 调用 1.6 ns, 内联 0.7 ns), 而随机 ref 每层都要走一次。
;; 字段读取用的 chunk-data / chunk-vhead / chunk-vsize / chunk-weight 与 level-* 是
;; sek-chunk / sek-ptree 导出的无检查访问宏 (本模块经 sek-ptree 取得, 不直接依赖 sek-chunk,
;; 也不抄字段序号): 进入前 check-sek 已证明 s 是 sek, 根之下的每个值都由构造保证类型。
;; 名字里的 "/inlined-here" 标明这一点; 改 sek-chunk / sek-ptree 的对应逻辑时要同步改这里。

;; chunk-ref 的内联版: 环形 view 中第 i 个条目
(define-syntax-rule (chunk-ref/inlined-here c i
                    ) ; end chunk-ref/inlined-here
  (let* ([d (chunk-data c
            ) ; end chunk-data
         ] ; end d
         [j (unsafe-fx+ (chunk-vhead c
                        ) ; end chunk-vhead
                        i
            ) ; end unsafe-fx+
         ] ; end j
         [cap (unsafe-vector*-length d
              ) ; end unsafe-vector*-length
         ] ; end cap
        ) ; end form
    (checked-vref d (if (unsafe-fx>= j cap
                              ) ; end unsafe-fx>=
                              (unsafe-fx- j cap
                              ) ; end unsafe-fx-
                              j
                          ) ; end if
    ) ; end checked-vref
  ) ; end let*
) ; end define-syntax-rule

;; chunk-descend 的内联版: 深度 d 的块 c 中第 i 个原子 (packed 用移位, 否则线性定位)
(define (chunk-descend/inlined-here c i d
        ) ; end chunk-descend/inlined-here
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
       (chunk-ref/inlined-here c i
       ) ; end chunk-ref/inlined-here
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
          (loop (chunk-ref/inlined-here c (unsafe-fxrshift i sh
                                          ) ; end unsafe-fxrshift
                ) ; end chunk-ref/inlined-here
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
          (loop (chunk-ref/inlined-here c q
                ) ; end chunk-ref/inlined-here
            j (unsafe-fx- d 1
              ) ; end unsafe-fx-
          ) ; end loop
         ] ; end else
       ) ; end cond
      ] ; end else
    ) ; end cond
  ) ; end let
) ; end define

;; tree-ref 的内联版: 深度 0 的层 t 中第 i 个原子 (0 ≤ i < weight)。
;; middle 为空 (短序列、栈) 时只在两端块之间二选一, 少走一层判断。
(define (tree-ref/inlined-here t i
        ) ; end tree-ref/inlined-here
  (let loop ([t t
             ] ; end t
             [i i
             ] ; end i
             [d 0
             ] ; end d
            ) ; end form
    (define f (level-front t
              ) ; end level-front
    ) ; end define
    (define wf (chunk-weight f
               ) ; end chunk-weight
    ) ; end define
    (define m (level-middle t
              ) ; end level-middle
    ) ; end define
    (cond
      [(the-empty? m
       ) ; end the-empty?
       (if (unsafe-fx< i wf
           ) ; end unsafe-fx<
           (chunk-descend/inlined-here f i d
           ) ; end chunk-descend/inlined-here
           (chunk-descend/inlined-here (level-back t
                                       ) ; end level-back
                                       (unsafe-fx- i wf
                                       ) ; end unsafe-fx-
                                       d
           ) ; end chunk-descend/inlined-here
       ) ; end if
      ] ; end clause
      [(unsafe-fx< i wf
       ) ; end unsafe-fx<
       (chunk-descend/inlined-here f i d
       ) ; end chunk-descend/inlined-here
      ] ; end clause
      [else
       (define i* (unsafe-fx- i wf
                  ) ; end unsafe-fx-
       ) ; end define
       (define wm (level-weight m
                  ) ; end level-weight
       ) ; end define
       (if (unsafe-fx< i* wm
           ) ; end unsafe-fx<
           (loop m i* (unsafe-fx+ d 1
                      ) ; end unsafe-fx+
           ) ; end loop
           (chunk-descend/inlined-here (level-back t
                                       ) ; end level-back
                                       (unsafe-fx- i* wm
                                       ) ; end unsafe-fx-
                                       d
           ) ; end chunk-descend/inlined-here
       ) ; end if
      ] ; end else
    ) ; end cond
  ) ; end let
) ; end define

(define (sek-ref s i
        ) ; end sek-ref
  (check-sek 'sek-ref s
  ) ; end check-sek
  (define r (sek-root/unchecked s
            ) ; end sek-root/unchecked
  ) ; end define
  (cond
    [(level? r
     ) ; end level?
     (check-index 'sek-ref s (level-weight r
                             ) ; end level-weight
                  i
     ) ; end check-index
     (tree-ref/inlined-here r i
     ) ; end tree-ref/inlined-here
    ] ; end clause
    [(vector? r
     ) ; end vector?
     (check-index 'sek-ref s (vector*-length r
                             ) ; end vector*-length
                  i
     ) ; end check-index
     (vector*-ref r i
     ) ; end vector*-ref
    ] ; end clause
    [else (check-index 'sek-ref s 0 i
          ) ; end check-index
    ] ; end else
  ) ; end cond
) ; end define





(define (sek-set s i x
        ) ; end sek-set
  (check-sek 'sek-set s
  ) ; end check-sek
  (check-index 'sek-set s (root-length (sek-root/unchecked s
                                       ) ; end sek-root/unchecked
                          ) ; end root-length
               i
  ) ; end check-index
  (sek-struct (root-set (sek-root/unchecked s
                        ) ; end sek-root/unchecked
                        i x
              ) ; end root-set
  ) ; end sek-struct
) ; end define

(define (sek-first s
        ) ; end sek-first
  (check-sek 'sek-first s
  ) ; end check-sek
  (define r (sek-root/unchecked s
            ) ; end sek-root/unchecked
  ) ; end define
  (when (the-empty? r
        ) ; end the-empty?
    (raise-arguments-error 'sek-first "sek is empty" "sek" s
    ) ; end raise-arguments-error
  ) ; end when
  (root-first r
  ) ; end root-first
) ; end define

(define (sek-last s
        ) ; end sek-last
  (check-sek 'sek-last s
  ) ; end check-sek
  (define r (sek-root/unchecked s
            ) ; end sek-root/unchecked
  ) ; end define
  (when (the-empty? r
        ) ; end the-empty?
    (raise-arguments-error 'sek-last "sek is empty" "sek" s
    ) ; end raise-arguments-error
  ) ; end when
  (root-last r
  ) ; end root-last
) ; end define

(define (sek-rest s
        ) ; end sek-rest
  (check-sek 'sek-rest s
  ) ; end check-sek
  (define r (sek-root/unchecked s
            ) ; end sek-root/unchecked
  ) ; end define
  (when (the-empty? r
        ) ; end the-empty?
    (raise-arguments-error 'sek-rest "sek is empty" "sek" s
    ) ; end raise-arguments-error
  ) ; end when
  (define-values (x r*
                 ) ; end x
    (root-pop-front r
    ) ; end root-pop-front
  ) ; end define-values
  (wrap r*
  ) ; end wrap
) ; end define

(define (sek-push-front s x
        ) ; end sek-push-front
  (check-sek 'sek-push-front s
  ) ; end check-sek
  (sek-struct (root-push-front (sek-root/unchecked s
                               ) ; end sek-root/unchecked
                               x
              ) ; end root-push-front
  ) ; end sek-struct
) ; end define

(define (sek-push-back s x
        ) ; end sek-push-back
  (check-sek 'sek-push-back s
  ) ; end check-sek
  (sek-struct (root-push-back (sek-root/unchecked s
                              ) ; end sek-root/unchecked
                              x
              ) ; end root-push-back
  ) ; end sek-struct
) ; end define

(define (sek-pop-front s
        ) ; end sek-pop-front
  (check-sek 'sek-pop-front s
  ) ; end check-sek
  (define r (sek-root/unchecked s
            ) ; end sek-root/unchecked
  ) ; end define
  (when (the-empty? r
        ) ; end the-empty?
    (raise-arguments-error 'sek-pop-front "sek is empty" "sek" s
    ) ; end raise-arguments-error
  ) ; end when
  (define-values (x r*
                 ) ; end x
    (root-pop-front r
    ) ; end root-pop-front
  ) ; end define-values
  (values x (wrap r*
            ) ; end wrap
  ) ; end values
) ; end define

(define (sek-pop-back s
        ) ; end sek-pop-back
  (check-sek 'sek-pop-back s
  ) ; end check-sek
  (define r (sek-root/unchecked s
            ) ; end sek-root/unchecked
  ) ; end define
  (when (the-empty? r
        ) ; end the-empty?
    (raise-arguments-error 'sek-pop-back "sek is empty" "sek" s
    ) ; end raise-arguments-error
  ) ; end when
  (define-values (x r*
                 ) ; end x
    (root-pop-back r
    ) ; end root-pop-back
  ) ; end define-values
  (values x (wrap r*
            ) ; end wrap
  ) ; end values
) ; end define

(define sek-append
  (case-lambda
    [() empty-sek
    ] ; end clause
    [(s
     ) ; end s
     (check-sek 'sek-append s
     ) ; end check-sek
     s
    ] ; end clause
    [(a b
     ) ; end a
     (check-sek 'sek-append a
     ) ; end check-sek
     (check-sek 'sek-append b
     ) ; end check-sek
     (wrap (root-concat (sek-root a
                        ) ; end sek-root
                        (sek-root b
                        ) ; end sek-root
           ) ; end root-concat
     ) ; end wrap
    ] ; end clause
    [(a . rest
     ) ; end a
     (check-sek 'sek-append a
     ) ; end check-sek
     (let loop ([r (sek-root a
                   ) ; end sek-root
                ] ; end r
                [rest rest
                ] ; end rest
               ) ; end form
       (cond
         [(null? rest
          ) ; end null?
          (wrap r
          ) ; end wrap
         ] ; end clause
         [else
          (check-sek 'sek-append (car rest
                                 ) ; end car
          ) ; end check-sek
          (loop (root-concat r (sek-root (car rest
                                         ) ; end car
                               ) ; end sek-root
                ) ; end root-concat
            (cdr rest
            ) ; end cdr
          ) ; end loop
         ] ; end else
       ) ; end cond
     ) ; end let
    ] ; end clause
  ) ; end case-lambda
) ; end define

(define (sek-split s i
        ) ; end sek-split
  (check-sek 'sek-split s
  ) ; end check-sek
  (check-bound 'sek-split s (root-length (sek-root/unchecked s
                                         ) ; end sek-root/unchecked
                            ) ; end root-length
               i
  ) ; end check-bound
  (define-values (a b
                 ) ; end a
    (root-split (sek-root/unchecked s
                ) ; end sek-root/unchecked
                i
    ) ; end root-split
  ) ; end define-values
  (values (wrap a
          ) ; end wrap
          (wrap b
          ) ; end wrap
  ) ; end values
) ; end define

(define (sek-take s i
        ) ; end sek-take
  (check-sek 'sek-take s
  ) ; end check-sek
  (check-bound 'sek-take s (root-length (sek-root/unchecked s
                                        ) ; end sek-root/unchecked
                           ) ; end root-length
               i
  ) ; end check-bound
  (wrap (root-sublist (sek-root/unchecked s
                      ) ; end sek-root/unchecked
                      0 i
        ) ; end root-sublist
  ) ; end wrap
) ; end define

(define (sek-drop s i
        ) ; end sek-drop
  (check-sek 'sek-drop s
  ) ; end check-sek
  (check-bound 'sek-drop s (root-length (sek-root/unchecked s
                                        ) ; end sek-root/unchecked
                           ) ; end root-length
               i
  ) ; end check-bound
  (wrap (root-sublist (sek-root/unchecked s
                      ) ; end sek-root/unchecked
                      i (root-length (sek-root/unchecked s
                                     ) ; end sek-root/unchecked
                        ) ; end root-length
        ) ; end root-sublist
  ) ; end wrap
) ; end define

(define (sek-take-right s i
        ) ; end sek-take-right
  (check-sek 'sek-take-right s
  ) ; end check-sek
  (define n (root-length (sek-root/unchecked s
                         ) ; end sek-root/unchecked
            ) ; end root-length
  ) ; end define
  (check-bound 'sek-take-right s n i
  ) ; end check-bound
  (wrap (root-sublist (sek-root/unchecked s
                      ) ; end sek-root/unchecked
                      (fx- n i
                      ) ; end fx-
                      n
        ) ; end root-sublist
  ) ; end wrap
) ; end define

(define (sek-drop-right s i
        ) ; end sek-drop-right
  (check-sek 'sek-drop-right s
  ) ; end check-sek
  (define n (root-length (sek-root/unchecked s
                         ) ; end sek-root/unchecked
            ) ; end root-length
  ) ; end define
  (check-bound 'sek-drop-right s n i
  ) ; end check-bound
  (wrap (root-sublist (sek-root/unchecked s
                      ) ; end sek-root/unchecked
                      0 (fx- n i
                        ) ; end fx-
        ) ; end root-sublist
  ) ; end wrap
) ; end define

;; 与 treelist-sublist 同一套检查与措辞: 起点在 [0, n], 终点在 [start, n]
(define (sublist-fail who s n i at-least what
        ) ; end sublist-fail
  (if (exact-nonnegative-integer? i
      ) ; end exact-nonnegative-integer?
      (raise-range-error who "sek" what i s at-least n
      ) ; end raise-range-error
      (raise-argument-error who "exact-nonnegative-integer?" i
      ) ; end raise-argument-error
  ) ; end if
) ; end define

(define (sek-sublist s start end
        ) ; end sek-sublist
  (check-sek 'sek-sublist s
  ) ; end check-sek
  (define n (root-length (sek-root/unchecked s
                         ) ; end sek-root/unchecked
            ) ; end root-length
  ) ; end define
  (unless (and (fixnum? start
               ) ; end fixnum?
               (fx>= start 0
               ) ; end fx>=
               (fx<= start n
               ) ; end fx<=
          ) ; end and
    (sublist-fail 'sek-sublist s n start 0 "starting "
    ) ; end sublist-fail
  ) ; end unless
  (unless (and (fixnum? end
               ) ; end fixnum?
               (fx>= end start
               ) ; end fx>=
               (fx<= end n
               ) ; end fx<=
          ) ; end and
    (sublist-fail 'sek-sublist s n end start "ending "
    ) ; end sublist-fail
  ) ; end unless
  (wrap (root-sublist (sek-root/unchecked s
                      ) ; end sek-root/unchecked
                      start end
        ) ; end root-sublist
  ) ; end wrap
) ; end define

(define (sek-insert s i x
        ) ; end sek-insert
  (check-sek 'sek-insert s
  ) ; end check-sek
  (define n (root-length (sek-root/unchecked s
                         ) ; end sek-root/unchecked
            ) ; end root-length
  ) ; end define
  (check-bound 'sek-insert s n i
  ) ; end check-bound
  (define r (sek-root/unchecked s
            ) ; end sek-root/unchecked
  ) ; end define
  (cond
    [(fx= i 0
     ) ; end fx=
     (sek-struct (root-push-front r x
                 ) ; end root-push-front
     ) ; end sek-struct
    ] ; end clause
    [(fx= i n
     ) ; end fx=
     (sek-struct (root-push-back r x
                 ) ; end root-push-back
     ) ; end sek-struct
    ] ; end clause
    [else
     (define-values (a b
                    ) ; end a
       (root-split r i
       ) ; end root-split
     ) ; end define-values
     (sek-struct (root-concat (root-push-back a x
                              ) ; end root-push-back
                              b
                 ) ; end root-concat
     ) ; end sek-struct
    ] ; end else
  ) ; end cond
) ; end define

(define (sek-delete s i
        ) ; end sek-delete
  (check-sek 'sek-delete s
  ) ; end check-sek
  (define n (root-length (sek-root/unchecked s
                         ) ; end sek-root/unchecked
            ) ; end root-length
  ) ; end define
  (check-index 'sek-delete s n i
  ) ; end check-index
  (define r (sek-root/unchecked s
            ) ; end sek-root/unchecked
  ) ; end define
  (cond
    [(fx= i 0
     ) ; end fx=
     (let-values ([(x r*
                   ) ; end x
                   (root-pop-front r
                   ) ; end root-pop-front
                  ] ; end clause
                 ) ; end form
       (wrap r*
       ) ; end wrap
     ) ; end let-values
    ] ; end clause
    [(fx= i (fx- n 1
            ) ; end fx-
     ) ; end fx=
     (let-values ([(x r*
                   ) ; end x
                   (root-pop-back r
                   ) ; end root-pop-back
                  ] ; end clause
                 ) ; end form
       (wrap r*
       ) ; end wrap
     ) ; end let-values
    ] ; end clause
    [else
     (define-values (a b
                    ) ; end a
       (root-split r i
       ) ; end root-split
     ) ; end define-values
     (define-values (x b*
                    ) ; end x
       (root-pop-front b
       ) ; end root-pop-front
     ) ; end define-values
     (wrap (root-concat a b*
           ) ; end root-concat
     ) ; end wrap
    ] ; end else
  ) ; end cond
) ; end define

;; ---------------------------------------------------------------------------
;; 高阶操作 (经短暂序列构建)

(define (sek-for-each s proc
        ) ; end sek-for-each
  (check-sek 'sek-for-each s
  ) ; end check-sek
  (unless (and (procedure? proc
               ) ; end procedure?
               (procedure-arity-includes? proc 1
               ) ; end procedure-arity-includes?
          ) ; end and
    (raise-argument-error 'sek-for-each "(procedure-arity-includes/c 1)" proc
    ) ; end raise-argument-error
  ) ; end unless
  (root-for-each (sek-root/unchecked s
                 ) ; end sek-root/unchecked
                 proc
  ) ; end root-for-each
) ; end define

(define (sek-fold s proc init
        ) ; end sek-fold
  (check-sek 'sek-fold s
  ) ; end check-sek
  (unless (and (procedure? proc
               ) ; end procedure?
               (procedure-arity-includes? proc 2
               ) ; end procedure-arity-includes?
          ) ; end and
    (raise-argument-error 'sek-fold "(procedure-arity-includes/c 2)" proc
    ) ; end raise-argument-error
  ) ; end unless
  (root-fold (sek-root/unchecked s
             ) ; end sek-root/unchecked
             proc init
  ) ; end root-fold
) ; end define

(define (sek-map s proc
        ) ; end sek-map
  (check-sek 'sek-map s
  ) ; end check-sek
  (unless (and (procedure? proc
               ) ; end procedure?
               (procedure-arity-includes? proc 1
               ) ; end procedure-arity-includes?
          ) ; end and
    (raise-argument-error 'sek-map "(procedure-arity-includes/c 1)" proc
    ) ; end raise-argument-error
  ) ; end unless
  (define e (make-esek
            ) ; end make-esek
  ) ; end define
  (define done? #f
  ) ; end define
  (root-for-each (sek-root/unchecked s
                 ) ; end sek-root/unchecked
                 (lambda (x
                         ) ; end x
                   (define n (esek-length e
                             ) ; end esek-length
                   ) ; end define
                   (define y (proc x
                             ) ; end proc
                   ) ; end define
                   (check-not-reentered 'sek-map done? n (esek-length e
                                                         ) ; end esek-length
                   ) ; end check-not-reentered
                   (esek-push-back! e y
                   ) ; end esek-push-back!
                 ) ; end lambda
  ) ; end root-for-each
  (begin0
    (wrap (esek-snapshot e
          ) ; end esek-snapshot
    ) ; end wrap
    (set! done? #t
    ) ; end set!
  ) ; end begin0
) ; end define

(define (sek-filter s pred
        ) ; end sek-filter
  (check-sek 'sek-filter s
  ) ; end check-sek
  (unless (and (procedure? pred
               ) ; end procedure?
               (procedure-arity-includes? pred 1
               ) ; end procedure-arity-includes?
          ) ; end and
    (raise-argument-error 'sek-filter "(procedure-arity-includes/c 1)" pred
    ) ; end raise-argument-error
  ) ; end unless
  (define e (make-esek
            ) ; end make-esek
  ) ; end define
  (define done? #f
  ) ; end define
  (root-for-each (sek-root/unchecked s
                 ) ; end sek-root/unchecked
                 (lambda (x
                         ) ; end x
                   (define n (esek-length e
                             ) ; end esek-length
                   ) ; end define
                   (define keep? (pred x
                                 ) ; end pred
                   ) ; end define
                   (check-not-reentered 'sek-filter done? n (esek-length e
                                                            ) ; end esek-length
                   ) ; end check-not-reentered
                   (when keep?
                     (esek-push-back! e x
                     ) ; end esek-push-back!
                   ) ; end when
                 ) ; end lambda
  ) ; end root-for-each
  (begin0
    (wrap (esek-snapshot e
          ) ; end esek-snapshot
    ) ; end wrap
    (set! done? #t
    ) ; end set!
  ) ; end begin0
) ; end define

;; Re-entering a callback's continuation, while the result is built or
;; after it was returned, would add to the transient that already holds
;; the later elements of the first run; an error, as for `for/pvector`.
;; `n` is the transient's length when the callback was called.
(define (check-not-reentered who done? n len
        ) ; end check-not-reentered
  (when (or done?
            (not (eqv? n len
                 ) ; end eqv?
            ) ; end not
        ) ; end or
    (raise-arguments-error who "continuation re-entered while or after building the result"
    ) ; end raise-arguments-error
  ) ; end when
) ; end define

(define (sek-reverse s
        ) ; end sek-reverse
  (check-sek 'sek-reverse s
  ) ; end check-sek
  (define e (make-esek
            ) ; end make-esek
  ) ; end define
  (root-for-each (sek-root/unchecked s
                 ) ; end sek-root/unchecked
                 (lambda (x
                         ) ; end x
                   (esek-push-front! e x
                   ) ; end esek-push-front!
                 ) ; end lambda
  ) ; end root-for-each
  (wrap (esek-snapshot e
        ) ; end esek-snapshot
  ) ; end wrap
) ; end define

(define (sek-member? s x [eql? equal?
                         ] ; end eql?
        ) ; end sek-member?
  (check-sek 'sek-member? s
  ) ; end check-sek
  (check-proc 'sek-member? eql? 2
  ) ; end check-proc
  (and (sek-index-of s x eql?
       ) ; end sek-index-of
       #t
  ) ; end and
) ; end define

(define (sek-index-of s x [eql? equal?
                          ] ; end eql?
        ) ; end sek-index-of
  (check-sek 'sek-index-of s
  ) ; end check-sek
  (check-proc 'sek-index-of eql? 2
  ) ; end check-proc
  (let/ec k
    (root-fold (sek-root/unchecked s
               ) ; end sek-root/unchecked
               (lambda (y i
                       ) ; end y
                 (if (eql? x y
                     ) ; end eql?
                     (k i
                     ) ; end k
                     (fx+ i 1
                     ) ; end fx+
                 ) ; end if
               ) ; end lambda
               0
    ) ; end root-fold
    #f
  ) ; end let/ec
) ; end define

;; 第一个满足 pred 的元素, 没有则 #f; 按段遍历, 命中即停 (不经续延)
(define (sek-find s pred
        ) ; end sek-find
  (check-sek 'sek-find s
  ) ; end check-sek
  (check-proc 'sek-find pred 1
  ) ; end check-proc
  (let loop ([cur (root-cursor (sek-root/unchecked s
                               ) ; end sek-root/unchecked
                  ) ; end root-cursor
             ] ; end cur
            ) ; end form
    (define-values (v start end cur*
                   ) ; end v
      (cursor-next cur
      ) ; end cursor-next
    ) ; end define-values
    (and v
         (let seg ([i start
                   ] ; end i
                  ) ; end form
           (if (fx< i end
               ) ; end fx<
               (let ([x (checked-vref v i
                        ) ; end checked-vref
                     ] ; end x
                    ) ; end form
                 (if (pred x
                     ) ; end pred
                     x (seg (fx+ i 1
                            ) ; end fx+
                       ) ; end seg
                 ) ; end if
               ) ; end let
               (loop cur*
               ) ; end loop
           ) ; end if
         ) ; end let
    ) ; end and
  ) ; end let
) ; end define

;; 与 treelist-sort 同一套关键字语义与检查
(define (check-sort-arguments who less-than? get-key
        ) ; end check-sort-arguments
  (check-proc who less-than? 2
  ) ; end check-proc
  (unless (or (not get-key
              ) ; end not
              (and (procedure? get-key
                   ) ; end procedure?
                   (procedure-arity-includes? get-key 1
                   ) ; end procedure-arity-includes?
              ) ; end and
          ) ; end or
    (raise-argument-error who "(procedure-arity-includes/c 1)" get-key
    ) ; end raise-argument-error
  ) ; end unless
) ; end define

;; 经向量排序: root->vector 返回新向量, 原地排好再建根 (vector->root 也复制, 不与之共享)
(define (sek-sort s less-than? #:key [get-key #f
                                     ] ; end get-key
                  #:cache-keys? [cache-keys? #f
                                ] ; end cache-keys?
        ) ; end sek-sort
  (check-sek 'sek-sort s
  ) ; end check-sek
  (check-sort-arguments 'sek-sort less-than? get-key
  ) ; end check-sort-arguments
  (define vec (root->vector (sek-root/unchecked s
                            ) ; end sek-root/unchecked
              ) ; end root->vector
  ) ; end define
  (when (fx> (vector*-length vec
             ) ; end vector*-length
             1
        ) ; end fx>
    (vector-sort! vec less-than? 0 (vector*-length vec
                                   ) ; end vector*-length
                  get-key cache-keys?
    ) ; end vector-sort!
  ) ; end when
  (wrap (vector->root vec
        ) ; end vector->root
  ) ; end wrap
) ; end define

;; ---------------------------------------------------------------------------
;; 转换

(define (list->sek lst
        ) ; end list->sek
  (unless (list? lst
          ) ; end list?
    (raise-argument-error 'list->sek "list?" lst
    ) ; end raise-argument-error
  ) ; end unless
  (wrap (list->root lst
        ) ; end list->root
  ) ; end wrap
) ; end define

(define (sek->list s
        ) ; end sek->list
  (check-sek 'sek->list s
  ) ; end check-sek
  (root->list (sek-root/unchecked s
              ) ; end sek-root/unchecked
  ) ; end root->list
) ; end define

(define (vector->sek v
        ) ; end vector->sek
  (unless (vector? v
          ) ; end vector?
    (raise-argument-error 'vector->sek "vector?" v
    ) ; end raise-argument-error
  ) ; end unless
  (wrap (vector->root (if (impersonator? v
                          ) ; end impersonator?
                          (vector-copy v
                          ) ; end vector-copy
                          v
                      ) ; end if
        ) ; end vector->root
  ) ; end wrap
) ; end define

(define (vector-copy v
        ) ; end vector-copy
  (define v* (make-vector (vector-length v
                          ) ; end vector-length
                          #f
             ) ; end make-vector
  ) ; end define
  (vector-copy! v* 0 v
  ) ; end vector-copy!
  v*
) ; end define

(define (sek->vector s
        ) ; end sek->vector
  (check-sek 'sek->vector s
  ) ; end check-sek
  (root->vector (sek-root/unchecked s
                ) ; end sek-root/unchecked
  ) ; end root->vector
) ; end define

(define (sequence->sek seq
        ) ; end sequence->sek
  (cond
    [(sek? seq
     ) ; end sek?
     seq
    ] ; end clause
    [(list? seq
     ) ; end list?
     (list->sek seq
     ) ; end list->sek
    ] ; end clause
    [(vector? seq
     ) ; end vector?
     (vector->sek seq
     ) ; end vector->sek
    ] ; end clause
    [(mutable-sek? seq
     ) ; end mutable-sek?
     ;; 快照即可 (O(1), 之后 seq 的写走写时复制); 不必先 copy
     (wrap (esek-snapshot seq
           ) ; end esek-snapshot
     ) ; end wrap
    ] ; end clause
    [(sequence? seq
     ) ; end sequence?
     (define e (make-esek
               ) ; end make-esek
     ) ; end define
     ;; the element's index is the transient's length, unless the
     ;; sequence's continuation was re-entered
     (for ([x seq
           ] ; end x
           [i (in-naturals
              ) ; end in-naturals
           ] ; end i
          ) ; end form
       (unless (eqv? i (esek-length e
                       ) ; end esek-length
               ) ; end eqv?
         (raise-arguments-error 'sequence->sek "continuation re-entered while or after building the result"
         ) ; end raise-arguments-error
       ) ; end unless
       (esek-push-back! e x
       ) ; end esek-push-back!
     ) ; end for
     (wrap (esek-snapshot e
           ) ; end esek-snapshot
     ) ; end wrap
    ] ; end clause
    [else (raise-argument-error 'sequence->sek "sequence?" seq
          ) ; end raise-argument-error
    ] ; end else
  ) ; end cond
) ; end define

(define (sek->mutable-sek s
        ) ; end sek->mutable-sek
  (check-sek 'sek->mutable-sek s
  ) ; end check-sek
  (root->esek (sek-root/unchecked s
              ) ; end sek-root/unchecked
  ) ; end root->esek
) ; end define

(define (mutable-sek-snapshot e
        ) ; end mutable-sek-snapshot
  (check-esek 'mutable-sek-snapshot e
  ) ; end check-esek
  (wrap (esek-snapshot e
        ) ; end esek-snapshot
  ) ; end wrap
) ; end define

(define (mutable-sek-copy e
        ) ; end mutable-sek-copy
  (check-esek 'mutable-sek-copy e
  ) ; end check-esek
  (esek-copy e
  ) ; end esek-copy
) ; end define

;; ---------------------------------------------------------------------------
;; 序列 / 推导式

(define (in-sek/proc s
        ) ; end in-sek/proc
  (check-sek 'in-sek s
  ) ; end check-sek
  (cursor-sequence (root-cursor (sek-root/unchecked s
                                ) ; end sek-root/unchecked
                   ) ; end root-cursor
  ) ; end cursor-sequence
) ; end define

(define (cursor-sequence cursor
        ) ; end cursor-sequence
  (make-do-sequence
   (lambda ()
     (define (advance c
             ) ; end advance
       (define-values (v s e c*
                      ) ; end v
         (cursor-next c
         ) ; end cursor-next
       ) ; end define-values
       (if v (vector v s e c*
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
                   (advance (vector*-ref pos 3
                            ) ; end vector*-ref
                   ) ; end advance
               ) ; end if
             ) ; end lambda
             (advance cursor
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


(define (sek-cursor s
        ) ; end sek-cursor
  (root-cursor (sek-root/unchecked s
               ) ; end sek-root/unchecked
  ) ; end root-cursor
) ; end define





;; ===========================================================================
;; 短暂 mutable-sek

(define mutable-sek? esek?
) ; end define

(define-syntax-rule (check-esek who e
                    ) ; end check-esek
  (unless (esek? e
          ) ; end esek?
    (raise-argument-error who "mutable-sek?" e
    ) ; end raise-argument-error
  ) ; end unless
) ; end define-syntax-rule

(define (check-eindex who e n i
        ) ; end check-eindex
  (unless (and (fixnum? i
               ) ; end fixnum?
               (fx>= i 0
               ) ; end fx>=
               (fx< i n
               ) ; end fx<
          ) ; end and
    (if (exact-nonnegative-integer? i
        ) ; end exact-nonnegative-integer?
        (raise-range-error who "mutable-sek" "" i e 0 (fx- n 1
                                                      ) ; end fx-
        ) ; end raise-range-error
        (raise-argument-error who "exact-nonnegative-integer?" i
        ) ; end raise-argument-error
    ) ; end if
  ) ; end unless
) ; end define

(define (check-ebound who e n i
        ) ; end check-ebound
  (unless (and (fixnum? i
               ) ; end fixnum?
               (fx>= i 0
               ) ; end fx>=
               (fx<= i n
               ) ; end fx<=
          ) ; end and
    (if (exact-nonnegative-integer? i
        ) ; end exact-nonnegative-integer?
        (raise-range-error who "mutable-sek" "" i e 0 n
        ) ; end raise-range-error
        (raise-argument-error who "exact-nonnegative-integer?" i
        ) ; end raise-argument-error
    ) ; end if
  ) ; end unless
) ; end define

(define (check-enonempty who e
        ) ; end check-enonempty
  (when (esek-empty? e
        ) ; end esek-empty?
    (raise-arguments-error who "mutable-sek is empty" "mutable-sek" e
    ) ; end raise-arguments-error
  ) ; end when
) ; end define

(define (mutable-sek . xs
        ) ; end mutable-sek
  (define e (make-esek
            ) ; end make-esek
  ) ; end define
  (for-each (lambda (x
                    ) ; end x
              (esek-push-back! e x
              ) ; end esek-push-back!
            ) ; end lambda
    xs
  ) ; end for-each
  e
) ; end define

(define (make-mutable-sek n [v #f
                            ] ; end v
        ) ; end make-mutable-sek
  (unless (exact-nonnegative-integer? n
          ) ; end exact-nonnegative-integer?
    (raise-argument-error 'make-mutable-sek "exact-nonnegative-integer?" n
    ) ; end raise-argument-error
  ) ; end unless
  (define e (make-esek
            ) ; end make-esek
  ) ; end define
  (let loop ([i 0
             ] ; end i
            ) ; end form
    (when (< i n
          ) ; end <
      (esek-push-back! e v
      ) ; end esek-push-back!
      (loop (add1 i
            ) ; end add1
      ) ; end loop
    ) ; end when
  ) ; end let
  e
) ; end define

(define (mutable-sek-empty? e
        ) ; end mutable-sek-empty?
  (check-esek 'mutable-sek-empty? e
  ) ; end check-esek
  (esek-empty? e
  ) ; end esek-empty?
) ; end define
(define (mutable-sek-length e
        ) ; end mutable-sek-length
  (check-esek 'mutable-sek-length e
  ) ; end check-esek
  (esek-length e
  ) ; end esek-length
) ; end define

;; mutable-sek-ref 的两端快路径在此内联 (计算层逻辑, 与 sek-etree 的 esek-ref/checked 等价;
;; 命名同 sek-ref 的 /inlined-here 约定): front/back 是裸 support, 命中时一次环形下标即可。
(define (mutable-sek-ref e i
        ) ; end mutable-sek-ref
  (check-esek 'mutable-sek-ref e
  ) ; end check-esek
  (unless (and (fixnum? i
               ) ; end fixnum?
               (fx>= i 0
               ) ; end fx>=
          ) ; end and
    ;; 大整数下标报越界, 负数/非整数报参数错 (与 sek-ref / 内核一致)
    (check-eindex 'mutable-sek-ref e (esek-length e
                                     ) ; end esek-length
                  i
    ) ; end check-eindex
  ) ; end unless
  (define wf (mutable-sek-fsize e
             ) ; end mutable-sek-fsize
  ) ; end define
  (cond
    [(unsafe-fx< i wf
     ) ; end unsafe-fx<
     (define d (mutable-sek-fdata e
               ) ; end mutable-sek-fdata
     ) ; end define
     (define j (unsafe-fx+ (mutable-sek-fhead e
                           ) ; end mutable-sek-fhead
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
    ] ; end clause
    [else
     ;; 只剩 back 时 (无内块、middle 为空) 直接取 back, 否则走完整五段
     (define rest (unsafe-fx- i wf
                  ) ; end unsafe-fx-
     ) ; end define
     (cond
       [(and (chunk-empty? (mutable-sek-ifront e
                           ) ; end mutable-sek-ifront
             ) ; end chunk-empty?
             (the-empty? (mutable-sek-middle e
                         ) ; end mutable-sek-middle
             ) ; end the-empty?
             (chunk-empty? (mutable-sek-iback e
                           ) ; end mutable-sek-iback
             ) ; end chunk-empty?
             (unsafe-fx< rest (mutable-sek-bsize e
                              ) ; end mutable-sek-bsize
             ) ; end unsafe-fx<
        ) ; end and
        (define d (mutable-sek-bdata e
                  ) ; end mutable-sek-bdata
        ) ; end define
        (define j (unsafe-fx+ (mutable-sek-bhead e
                              ) ; end mutable-sek-bhead
                              rest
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
       ] ; end clause
       [else (esek-ref/checked 'mutable-sek-ref e i
             ) ; end esek-ref/checked
       ] ; end else
     ) ; end cond
    ] ; end else
  ) ; end cond
) ; end define

(define (mutable-sek-set! e i x
        ) ; end mutable-sek-set!
  (check-esek 'mutable-sek-set! e
  ) ; end check-esek
  (unless (and (fixnum? i
               ) ; end fixnum?
               (fx>= i 0
               ) ; end fx>=
          ) ; end and
    (check-eindex 'mutable-sek-set! e (esek-length e
                                      ) ; end esek-length
                  i
    ) ; end check-eindex
  ) ; end unless
  (esek-set!/checked 'mutable-sek-set! e i x
  ) ; end esek-set!/checked
) ; end define

(define (mutable-sek-first e
        ) ; end mutable-sek-first
  (check-esek 'mutable-sek-first e
  ) ; end check-esek
  (check-enonempty 'mutable-sek-first e
  ) ; end check-enonempty
  (esek-first e
  ) ; end esek-first
) ; end define

(define (mutable-sek-last e
        ) ; end mutable-sek-last
  (check-esek 'mutable-sek-last e
  ) ; end check-esek
  (check-enonempty 'mutable-sek-last e
  ) ; end check-enonempty
  (esek-last e
  ) ; end esek-last
) ; end define

(define (mutable-sek-push-front! e x
        ) ; end mutable-sek-push-front!
  (check-esek 'mutable-sek-push-front! e
  ) ; end check-esek
  (esek-push-front! e x
  ) ; end esek-push-front!
) ; end define
(define (mutable-sek-push-back! e x
        ) ; end mutable-sek-push-back!
  (check-esek 'mutable-sek-push-back! e
  ) ; end check-esek
  (esek-push-back! e x
  ) ; end esek-push-back!
) ; end define

(define (mutable-sek-pop-front! e
        ) ; end mutable-sek-pop-front!
  (check-esek 'mutable-sek-pop-front! e
  ) ; end check-esek
  (check-enonempty 'mutable-sek-pop-front! e
  ) ; end check-enonempty
  (esek-pop-front! e
  ) ; end esek-pop-front!
) ; end define

(define (mutable-sek-pop-back! e
        ) ; end mutable-sek-pop-back!
  (check-esek 'mutable-sek-pop-back! e
  ) ; end check-esek
  (check-enonempty 'mutable-sek-pop-back! e
  ) ; end check-enonempty
  (esek-pop-back! e
  ) ; end esek-pop-back!
) ; end define

(define (mutable-sek-append! dst src
        ) ; end mutable-sek-append!
  (check-esek 'mutable-sek-append! dst
  ) ; end check-esek
  (check-esek 'mutable-sek-append! src
  ) ; end check-esek
  (esek-append! dst src
  ) ; end esek-append!
) ; end define

(define (mutable-sek-split! e i
        ) ; end mutable-sek-split!
  (check-esek 'mutable-sek-split! e
  ) ; end check-esek
  (check-ebound 'mutable-sek-split! e (esek-length e
                                      ) ; end esek-length
                i
  ) ; end check-ebound
  (esek-split! e i
  ) ; end esek-split!
) ; end define

(define (mutable-sek-clear! e
        ) ; end mutable-sek-clear!
  (check-esek 'mutable-sek-clear! e
  ) ; end check-esek
  (esek-clear! e
  ) ; end esek-clear!
) ; end define

(define (mutable-sek-for-each e proc
        ) ; end mutable-sek-for-each
  (check-esek 'mutable-sek-for-each e
  ) ; end check-esek
  (unless (and (procedure? proc
               ) ; end procedure?
               (procedure-arity-includes? proc 1
               ) ; end procedure-arity-includes?
          ) ; end and
    (raise-argument-error 'mutable-sek-for-each "(procedure-arity-includes/c 1)" proc
    ) ; end raise-argument-error
  ) ; end unless
  (esek-for-each e proc
  ) ; end esek-for-each
) ; end define

(define (mutable-sek-fold e proc init
        ) ; end mutable-sek-fold
  (check-esek 'mutable-sek-fold e
  ) ; end check-esek
  (unless (and (procedure? proc
               ) ; end procedure?
               (procedure-arity-includes? proc 2
               ) ; end procedure-arity-includes?
          ) ; end and
    (raise-argument-error 'mutable-sek-fold "(procedure-arity-includes/c 2)" proc
    ) ; end raise-argument-error
  ) ; end unless
  (esek-fold e proc init
  ) ; end esek-fold
) ; end define

(define (list->mutable-sek lst
        ) ; end list->mutable-sek
  (unless (list? lst
          ) ; end list?
    (raise-argument-error 'list->mutable-sek "list?" lst
    ) ; end raise-argument-error
  ) ; end unless
  (root->esek (list->root lst
              ) ; end list->root
  ) ; end root->esek
) ; end define

(define (mutable-sek->list e
        ) ; end mutable-sek->list
  (check-esek 'mutable-sek->list e
  ) ; end check-esek
  (esek->list e
  ) ; end esek->list
) ; end define

(define (vector->mutable-sek v
        ) ; end vector->mutable-sek
  (unless (vector? v
          ) ; end vector?
    (raise-argument-error 'vector->mutable-sek "vector?" v
    ) ; end raise-argument-error
  ) ; end unless
  (root->esek (vector->root (if (impersonator? v
                                ) ; end impersonator?
                                (vector-copy v
                                ) ; end vector-copy
                                v
                            ) ; end if
              ) ; end vector->root
  ) ; end root->esek
) ; end define

(define (mutable-sek->vector e
        ) ; end mutable-sek->vector
  (check-esek 'mutable-sek->vector e
  ) ; end check-esek
  (esek->vector e
  ) ; end esek->vector
) ; end define

(define (sequence->mutable-sek seq
        ) ; end sequence->mutable-sek
  (cond
    [(mutable-sek? seq
     ) ; end mutable-sek?
     (esek-copy seq
     ) ; end esek-copy
    ] ; end clause
    [(sek? seq
     ) ; end sek?
     (sek->mutable-sek seq
     ) ; end sek->mutable-sek
    ] ; end clause
    [(list? seq
     ) ; end list?
     (list->mutable-sek seq
     ) ; end list->mutable-sek
    ] ; end clause
    [(vector? seq
     ) ; end vector?
     (vector->mutable-sek seq
     ) ; end vector->mutable-sek
    ] ; end clause
    [(sequence? seq
     ) ; end sequence?
     (define e (make-esek
               ) ; end make-esek
     ) ; end define
     ;; `e` itself is the result, so once it is returned a re-entered
     ;; continuation of the sequence must not add to it, even when the
     ;; index still matches
     (define done? #f
     ) ; end define
     ;; the element's index is the transient's length, unless the
     ;; sequence's continuation was re-entered
     (for ([x seq
           ] ; end x
           [i (in-naturals
              ) ; end in-naturals
           ] ; end i
          ) ; end form
       (check-not-reentered 'sequence->mutable-sek done? i (esek-length e
                                                           ) ; end esek-length
       ) ; end check-not-reentered
       (esek-push-back! e x
       ) ; end esek-push-back!
     ) ; end for
     (set! done? #t
     ) ; end set!
     e
    ] ; end clause
    [else (raise-argument-error 'sequence->mutable-sek "sequence?" seq
          ) ; end raise-argument-error
    ] ; end else
  ) ; end cond
) ; end define

(define (in-mutable-sek/proc e
        ) ; end in-mutable-sek/proc
  (check-esek 'in-mutable-sek e
  ) ; end check-esek
  (cursor-sequence (esek-cursor e
                   ) ; end esek-cursor
  ) ; end cursor-sequence
) ; end define



;; 供 racket/sek 的 in-sek / for 快路径: 带参数检查的游标起点与步进.
;; 游标帧对块做无检查访问, 所以对外的游标是只有本模块能构造的结构体
(struct public-cursor (frames
                   ) ; end fields
) ; end struct
(define (sek-cursor-start s
        ) ; end sek-cursor-start
  (check-sek 'in-sek s
  ) ; end check-sek
  (public-cursor (root-cursor (sek-root/unchecked s
                           ) ; end sek-root/unchecked
              ) ; end root-cursor
  ) ; end public-cursor
) ; end define
(define (sek-cursor-next cur
        ) ; end sek-cursor-next
  (unless (public-cursor? cur
          ) ; end public-cursor?
    (raise-argument-error 'sek-cursor-next "sek-cursor?" cur
    ) ; end raise-argument-error
  ) ; end unless
  (define-values (v s e rest
                 ) ; end define-values formals
    (cursor-next (public-cursor-frames cur
                 ) ; end public-cursor-frames
    ) ; end cursor-next
  ) ; end define-values
  (values v s e (public-cursor rest
                ) ; end public-cursor
  ) ; end values
) ; end define
(define (mutable-sek-cursor-start e
        ) ; end mutable-sek-cursor-start
  (check-esek 'in-mutable-sek e
  ) ; end check-esek
  (public-cursor (esek-cursor e
              ) ; end esek-cursor
  ) ; end public-cursor
) ; end define

;; ---------------------------------------------------------------------------
;; 测试用的不变量校验 (适配器在 pure-Racket 后端下绑定到这里; 内核后端用 core-*-check)

(define (sek-check s who
        ) ; end sek-check
  (check-sek who s
  ) ; end check-sek
  (root-check (sek-root/unchecked s
              ) ; end sek-root/unchecked
              who
  ) ; end root-check
) ; end define

(define (mutable-sek-check e who
        ) ; end mutable-sek-check
  (check-esek who e
  ) ; end check-esek
  (esek-check e who
  ) ; end esek-check
) ; end define
