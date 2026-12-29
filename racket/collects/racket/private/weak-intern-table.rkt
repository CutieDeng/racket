#lang racket/base

;; ============================================================
;; private/weak-intern-table.rkt — racket/intset 与 racket/ipmap 共用的弱内插表
;; ============================================================
;;
;; 表把桶 hash h (0 <= h < 2^30) 映射到内插节点。节点只由 weak-box 持有, 死节点由 GC
;; 回收, 死 weak-box 由迁移清除。桶为 #f、一个 weak-box 或 weak-box 列表。
;; h 由使用者用下面"桶 hash"一节的函数算出。
;;
;; 存储 (按 VM 选定, 见 vector-store?):
;;   - CS: 桶向量, 长度 2^b, 下标 = h 的高 b 位; 同一桶里可有不同 h 的节点 (match
;;     比较完整结构)。表满 (放入数达到长度) 时迁移到两倍长的新向量。
;;   - BC: hasheqv, 键为 h。表的增长由 C 实现内部完成, 迁移只用于清扫。
;;     (BC 解释执行, Racket 写的桶向量每次内插比 C 的 hasheqv 慢约 0.3 µs,
;;     intset 构造吞吐降到约 0.55 倍; CS 上相反, hasheqv 比桶向量慢 2–4 倍。)
;;
;; 渐进式迁移: 扩容 (CS)、缩容和清扫都是迁移: 换上新存储, 旧存储留在 old 并
;; 冻结 (不再写入), 之后每次表操作顺带迁移 old 中 STEP 个桶 (存活 weak-box 原样
;; 放入新存储, 死项丢弃)。查找先查新存储, 再查 old 中对应桶。
;;   CS 的 old 中已迁移的桶置 #f。BC 的 old 不改动 (hash-iterate 位置要求表不变),
;;   已迁移的桶仍留在 old 里: 其中的存活 weak-box 已全部在新存储中, 查找先查新
;;   存储, 所以 old 中的这份旧拷贝只可能再次找到同一个节点, 不会造成重复。
;;
;; 不变式: 任一原子区结束时, 每个已内插的存活节点恰在新存储中、或在 old 尚未
;; 迁移的桶中 (CS) / old 中 (BC), 且新存储中没有两个 match 相同的节点。
;;
;; 并发: 每次对表的读写在一个原子区 (unsafe-start-atomic) 内完成。区内不发生线程
;; 切换, 不交付 break, 所以持有者不会在区中途被 kill、suspend 或打断。不存在跨原子区、
;; 归属某个线程的进行中工作: 迁移进度只是表的状态, 任何线程的下一次表操作都会
;; 推进它。原子区内只做存储读写、weak-box 读与分配、整数、eqv? 与大小有界的纯数据的比较、结构
;; 构造, 不调用用户代码、不阻塞、不抛异常, 所以不套 dynamic-wind。
;; 区内工作量: CS 为 O(STEP + 桶长), 新向量较大时在原子区外分配 (见
;; request-migration!), 避免区内 O(n) 的清零。BC 为 O(STEP + 桶长), 但 hasheqv
;; 插入触发的内部扩容是 O(n), 发生在原子区内。

(require (only-in '#%unsafe unsafe-start-atomic unsafe-end-atomic
                  unsafe-vector*-ref unsafe-vector*-set!
         ) ; end only-in
         (for-syntax racket/base
         ) ; end for-syntax
) ; end require

(provide make-weak-intern-table
         intern-hash-key
         intern-hash-pair
         intern-hash-step
         intern-hash-finish
         nat-residue
         intern-next-id!
         with-intern-atomic
         intern-fast
         intern-find
         intern-for-each-live
         intern-add!
         intern-live-count
         intern-table-stats
) ; end provide

(define vector-store? (eq? (system-type 'vm
                           ) ; end system-type
                           'chez-scheme
                      ) ; end eq?
) ; end define

;; ---- 桶 hash: 每个 place 实例随机种子的通用 hash ----
;;
;; intset/ipmap 的结构 hash 是公开的线性组合, 相同值的输入可以直接构造。桶只按下面
;; 几个函数的结果分配: 种子在模块实例化时随机选取, 对任意一组事先选定的不同输入,
;; 两个输入同值的概率不超过约 L/P (L 是输入的 29 位段数), 桶长的期望因此是常数。
;;
;; 这个概率只对一次应用成立。intern-hash-pair 对两个参数是线性的, 逐层套用时不同的
;; 树可以对所有种子都同值 (((a b) (c d)) 中 b 与 c 的系数同为 LEFT-A * RIGHT-A)。
;; 因此内部节点的输入不能是子节点的 intern-hash-pair 结果, 而是子节点的编号: 节点
;; 都已内插, 编号 (intern-next-id!) 与种子无关并且互不相同, 不同的子节点对就是不同
;; 的输入。intern-hash-key 的结果可以代替叶节点的编号, 因为叶节点不再有下层。
;;
;; 结果都在 [0, P)。P 是小于 2^30 的最大素数; 64 位 VM 上所有中间值小于 P^2 < 2^60,
;; 是 fixnum; 32 位 VM 上可能是 bignum (结果相同, 较慢)。

(define P 1073741789
) ; end define
(define LIMB-BITS 29
) ; end define
(define LIMB-MASK (sub1 (arithmetic-shift 1 LIMB-BITS
                        ) ; end arithmetic-shift
                  ) ; end sub1
) ; end define

;; 种子取自系统熵; 取不到时 (受限环境) 退到以时钟为种子的独立伪随机数发生器,
;; 不读写 current-pseudo-random-generator。
(define (random-seed-bytes n
        ) ; end random-seed-bytes
  (or (with-handlers ([exn:fail? (lambda (e
                                         ) ; end e
                                         #f
                                 ) ; end lambda
                      ] ; end exn:fail?
                     ) ; end
        (let ([fill! (dynamic-require ''#%kernel 'crypto-random-bytes! (lambda () #f
                                                                       ) ; end lambda
                     ) ; end dynamic-require
              ] ; end fill!
              [bs (make-bytes n
                  ) ; end make-bytes
              ] ; end bs
             ) ; end
          (and fill! (begin (fill! bs 0 n
                            ) ; end fill!
                            bs
                     ) ; end begin
          ) ; end and
        ) ; end let
      ) ; end with-handlers
      (let ([g (make-pseudo-random-generator
               ) ; end make-pseudo-random-generator
            ] ; end g
            [bs (make-bytes n
                ) ; end make-bytes
            ] ; end bs
           ) ; end
        (for ([i (in-range n
                 ) ; end in-range
              ] ; end i
             ) ; end
          (bytes-set! bs i (random 256 g
                           ) ; end random
          ) ; end bytes-set!
        ) ; end for
        bs
      ) ; end let
  ) ; end or
) ; end define

(define-values (KEY-A KEY-B KEY-R LEFT-A RIGHT-A PAIR-B
               ) ; end KEY-A
  (let ([bs (random-seed-bytes 48
            ) ; end random-seed-bytes
        ] ; end bs
       ) ; end
    (define (pick i
            ) ; end pick
            ; [1, P)
      (add1 (remainder (integer-bytes->integer bs #f #f (* i 8
                                                        ) ; end *
                                               (* (add1 i
                                                  ) ; end add1
                                                  8
                                               ) ; end *
                       ) ; end integer-bytes->integer
                       (sub1 P
                       ) ; end sub1
            ) ; end remainder
      ) ; end add1
    ) ; end define
    (values (pick 0
            ) ; end pick
            (pick 1
            ) ; end pick
            (pick 2
            ) ; end pick
            (pick 3
            ) ; end pick
            (pick 4
            ) ; end pick
            (pick 5
            ) ; end pick
    ) ; end values
  ) ; end let
) ; end define-values

;; 非负整数 k 的 29 位段为系数、KEY-R 为自变量的多项式模 P。
(define-syntax-rule (nat-residue k-expr
                    ) ; end nat-residue
  (let ([k k-expr
        ] ; end k
       ) ; end
    (if (<= k LIMB-MASK
        ) ; end <=
        k
        (big-residue k
        ) ; end big-residue
    ) ; end if
  ) ; end let
) ; end define-syntax-rule

(define (big-residue k
        ) ; end big-residue
  (if (fixnum? k
      ) ; end fixnum?
      (let loop ([k k
                 ] ; end k
                ) ; end
        (if (<= k LIMB-MASK
            ) ; end <=
            k
            (remainder (+ (* (loop (arithmetic-shift k (- LIMB-BITS
                                                       ) ; end -
                                   ) ; end arithmetic-shift
                             ) ; end loop
                             KEY-R
                          ) ; end *
                          (bitwise-and k LIMB-MASK
                          ) ; end bitwise-and
                       ) ; end +
                       P
            ) ; end remainder
        ) ; end if
      ) ; end let
      ;; 对半分, 使耗时为 O(n log n) 而不是逐段右移的 O(n^2)
      (let-values ([(r pow
                    ) ; end r
                    (let loop ([k k
                               ] ; end k
                                [limbs (quotient (+ (integer-length k
                                                    ) ; end integer-length
                                                    (sub1 LIMB-BITS
                                                    ) ; end sub1
                                                 ) ; end +
                                                 LIMB-BITS
                                       ) ; end quotient
                                ] ; end limbs
                              ) ; end
                      (if (= limbs 1
                          ) ; end =
                          (values k KEY-R
                          ) ; end values
                          (let*-values ([(low
                                         ) ; end low
                                          (quotient limbs 2
                                          ) ; end quotient
                                        ] ; end
                                        [(bits
                                         ) ; end bits
                                          (* low LIMB-BITS
                                          ) ; end *
                                        ] ; end
                                        [(hi hi-pow
                                         ) ; end hi
                                          (loop (arithmetic-shift k (- bits
                                                                    ) ; end -
                                                ) ; end arithmetic-shift
                                                (- limbs low
                                                ) ; end -
                                          ) ; end loop
                                        ] ; end
                                        [(lo lo-pow
                                         ) ; end lo
                                          (loop (bitwise-and k (sub1 (arithmetic-shift 1 bits
                                                                     ) ; end arithmetic-shift
                                                               ) ; end sub1
                                                ) ; end bitwise-and
                                                low
                                          ) ; end loop
                                        ] ; end
                                       ) ; end
                            (values (remainder (+ (* hi lo-pow
                                                  ) ; end *
                                                  lo
                                               ) ; end +
                                               P
                                    ) ; end remainder
                                    (remainder (* hi-pow lo-pow
                                               ) ; end *
                                               P
                                    ) ; end remainder
                            ) ; end values
                          ) ; end let*-values
                      ) ; end if
                    ) ; end let
                   ] ; end
                  ) ; end
        r
      ) ; end let-values
  ) ; end if
) ; end define

;; 键 k (非负整数) 的 hash。
(define-syntax-rule (intern-hash-key k
                    ) ; end intern-hash-key
  (remainder (+ (* KEY-A (nat-residue k
                         ) ; end nat-residue
                ) ; end *
                KEY-B
             ) ; end +
             P
  ) ; end remainder
) ; end define-syntax-rule

;; 非负整数序列的 hash 的一步: 以 KEY-A 为自变量的多项式, x 是下一项, 须小于 P 或为
;; nat-residue 的结果。从 1 开始累积, 首项系数 1 区分长度; 最后用 intern-hash-finish:
;; 末项的系数是 1, 只在末项上相近的输入此时结果也相近, 而桶按 hash 的高位分配。
(define-syntax-rule (intern-hash-step acc x
                    ) ; end intern-hash-step
  (remainder (+ (* acc KEY-A
                ) ; end *
                x
             ) ; end +
             P
  ) ; end remainder
) ; end define-syntax-rule

(define-syntax-rule (intern-hash-finish acc
                    ) ; end intern-hash-finish
  (intern-hash-step acc KEY-B
  ) ; end intern-hash-step
) ; end define-syntax-rule

;; 有序对的 hash; x、y 在 [0, 2^30) 内, 并且不得是本函数的结果 (见上)。
(define-syntax-rule (intern-hash-pair x y
                    ) ; end intern-hash-pair
  (remainder (+ (remainder (* LEFT-A x
                           ) ; end *
                           P
                ) ; end remainder
                (* RIGHT-A y
                ) ; end *
                PAIR-B
             ) ; end +
             P
  ) ; end remainder
) ; end define-syntax-rule

;; ---- 表 ----

(define MIN-SIZE 1024
) ; end define ; CS 桶向量最小长度; BC 清扫阈值下限
(define INLINE-ALLOC 65536
) ; end define ; 不超过此长度的新向量在原子区内直接分配
(define STEP 4
) ; end define ; 每次表操作迁移的旧桶数
(define MIN-SAMPLE-SIZE 4096
) ; end define ; 存活项多于此数时才抽样判死率
(define CHECK-PERIOD 255
) ; end define ; 每 256 次放入看一次 GC 哨兵

;; 表状态放在一个可变向量里, 字段用 unsafe-vector*-ref 宏访问。
(define-syntax (define-itab-fields stx
               ) ; end define-itab-fields
  (syntax-case stx ()
    [(_ field ...
     ) ; end _
     (with-syntax ([((i get set
                     ) ; end i
                     ...
                    ) ; end bindings
                    (for/list ([f (in-list (syntax->list #'(field ...
                                                           ) ; end field
                                           ) ; end syntax->list
                                  ) ; end in-list
                               ] ; end f
                               [i (in-naturals
                                  ) ; end in-naturals
                               ] ; end i
                              ) ; end bindings
                      (list i
                            (datum->syntax f (string->symbol (format "itab-~a" (syntax-e f
                                                                               ) ; end syntax-e
                                                             ) ; end format
                                             ) ; end string->symbol
                            ) ; end datum->syntax
                            (datum->syntax f (string->symbol (format "set-itab-~a!" (syntax-e f
                                                                                    ) ; end syntax-e
                                                             ) ; end format
                                             ) ; end string->symbol
                            ) ; end datum->syntax
                      ) ; end list
                    ) ; end for/list
                   ] ; end bindings
                   [count (length (syntax->list #'(field ...
                                                  ) ; end field
                                  ) ; end syntax->list
                          ) ; end length
                   ] ; end count
                   [size-id (datum->syntax stx 'ITAB-SIZE
                            ) ; end datum->syntax
                   ] ; end size-id
                  ) ; end bindings
       #'(begin
           (define size-id count
           ) ; end define
           (define-syntax-rule (get t
                               ) ; end get
                               (unsafe-vector*-ref t i
                               ) ; end unsafe-vector*-ref
           ) ; end define-syntax-rule
           ...
           (define-syntax-rule (set t v
                               ) ; end set
                               (unsafe-vector*-set! t i v
                               ) ; end unsafe-vector*-set!
           ) ; end define-syntax-rule
           ...
         ) ; end begin
     ) ; end with-syntax
    ] ; end bindings
  ) ; end syntax-case
) ; end define-syntax

(define-itab-fields
  buckets         ; 新存储: 桶向量 (CS) 或 hasheqv (BC)
  shift           ; CS: 30 - log2(桶向量长度)
  n               ; 新存储中放入的 weak-box 数 (含其后死亡的)
  old             ; 迁移中的旧存储, 或 #f
  old-shift
  cursor          ; old 中下一个待迁移的位置: 下标 (CS) 或 hash-iterate 位置/#f (BC)
  visited         ; 本次迁移已访问的旧桶数
  old-count       ; 本次迁移开始时 old 的桶数 (抽样步长)
  want            ; CS: 待在原子区外分配的新向量长度, 或 #f
  pending         ; (or old want): 有迁移或待分配时为真, 原子区内与 old/want 同时更新
  canary          ; GC 哨兵: 值被回收说明发生过 GC
  samples         ; 上次迁移时抽取的存活 weak-box 样本
  new-samples     ; 本次迁移正在抽取的样本
  sample-sweep?   ; 本次迁移由样本触发
  sample-misfire? ; 上次样本触发的迁移发现过半存活: 暂停样本触发
  n-at-trigger
  passes-started
  passes-finished
  last-live       ; 最近一次迁移完成时的存活数
  last-id         ; 最近一次 intern-next-id! 的结果
  node-hash
) ; end define-itab-fields ; 节点 -> 桶 hash h

(define (make-store size
        ) ; end make-store
  (if vector-store? (make-vector size #f
                    ) ; end make-vector
                    (make-hasheqv
                    ) ; end make-hasheqv
  ) ; end if
) ; end define

(define (make-weak-intern-table node-hash
        ) ; end make-weak-intern-table
  (let ([t (make-vector ITAB-SIZE #f
           ) ; end make-vector
        ] ; end t
       ) ; end bindings
    (set-itab-buckets! t (make-store MIN-SIZE
                         ) ; end make-store
    ) ; end set-itab-buckets!
    (set-itab-shift! t (vector-shift MIN-SIZE
                       ) ; end vector-shift
    ) ; end set-itab-shift!
    (set-itab-n! t 0
    ) ; end set-itab-n!
    (set-itab-old! t #f
    ) ; end set-itab-old!
    (set-itab-old-shift! t 0
    ) ; end set-itab-old-shift!
    (set-itab-cursor! t #f
    ) ; end set-itab-cursor!
    (set-itab-visited! t 0
    ) ; end set-itab-visited!
    (set-itab-old-count! t 0
    ) ; end set-itab-old-count!
    (set-itab-want! t #f
    ) ; end set-itab-want!
    (set-itab-pending! t #f
    ) ; end set-itab-pending!
    (set-itab-canary! t (make-weak-box (box #t
                                       ) ; end box
                        ) ; end make-weak-box
    ) ; end set-itab-canary!
    (set-itab-samples! t '()
    ) ; end set-itab-samples!
    (set-itab-new-samples! t '()
    ) ; end set-itab-new-samples!
    (set-itab-sample-sweep?! t #f
    ) ; end set-itab-sample-sweep?!
    (set-itab-sample-misfire?! t #f
    ) ; end set-itab-sample-misfire?!
    (set-itab-n-at-trigger! t 0
    ) ; end set-itab-n-at-trigger!
    (set-itab-passes-started! t 0
    ) ; end set-itab-passes-started!
    (set-itab-passes-finished! t 0
    ) ; end set-itab-passes-finished!
    (set-itab-last-live! t 0
    ) ; end set-itab-last-live!
    (set-itab-last-id! t 0
    ) ; end set-itab-last-id!
    (set-itab-node-hash! t node-hash
    ) ; end set-itab-node-hash!
    t
  ) ; end let
) ; end define

;; ---- 存储与桶 ----

;; 长度为 2^b 的桶向量对应的 shift = 30 - b。
(define (vector-shift len
        ) ; end vector-shift
  (- 30 (integer-length (sub1 len
                        ) ; end sub1
        ) ; end integer-length
  ) ; end -
) ; end define

;; h 在 shift 对应的桶向量中的下标: h 的高 30 - shift 位。
(define-syntax-rule (vector-index h shift
                    ) ; end vector-index
  (arithmetic-shift h
                    (- shift
                    ) ; end -
  ) ; end arithmetic-shift
) ; end define-syntax-rule

;; 按存储对象本身的类型分派 (局部值上的类型检查; 引用模块级的 vector-store?
;; 在 BC 上每次都是一次跨模块变量访问)。
(define-syntax-rule (store-ref store-expr h shift
                    ) ; end store-ref
  (let ([store store-expr
        ] ; end store
       ) ; end bindings
    (if (vector? store
        ) ; end vector?
        (vector-ref store (vector-index h shift
                          ) ; end vector-index
        ) ; end vector-ref
        (hash-ref store h #f
        ) ; end hash-ref
    ) ; end if
  ) ; end let
) ; end define-syntax-rule

(define-syntax-rule (store-set! store-expr h shift b
                    ) ; end store-set!
  (let ([store store-expr
        ] ; end store
       ) ; end bindings
    (if (vector? store
        ) ; end vector?
        (vector-set! store (vector-index h shift
                           ) ; end vector-index
                           b
        ) ; end vector-set!
        (hash-set! store h b
        ) ; end hash-set!
    ) ; end if
  ) ; end let
) ; end define-syntax-rule

;; 桶 b 中满足 match-expr 的第一个存活节点, 否则 #f。在展开处内联, 不分配闭包。
(define-syntax-rule (bucket-scan b-expr (n
                                        ) ; end n
                                        match-expr
                    ) ; end bucket-scan
  (let ([b b-expr
        ] ; end b
       ) ; end bindings
    (cond
      [(weak-box? b
       ) ; end weak-box?
       (let ([n (weak-box-value b
                ) ; end weak-box-value
             ] ; end n
            ) ; end bindings
         (and n match-expr n
         ) ; end and
       ) ; end let
      ] ; end clause
      [(pair? b
       ) ; end pair?
       (let loop ([bs b
                  ] ; end bs
                 ) ; end bindings
         (and (pair? bs
              ) ; end pair?
              (let ([n (weak-box-value (car bs
                                       ) ; end car
                       ) ; end weak-box-value
                    ] ; end n
                   ) ; end bindings
                (if (and n match-expr
                    ) ; end and
                    n
                    (loop (cdr bs
                          ) ; end cdr
                    ) ; end loop
                ) ; end if
              ) ; end let
         ) ; end and
       ) ; end let
      ] ; end clause
      [else #f
      ] ; end else
    ) ; end cond
  ) ; end let
) ; end define-syntax-rule

;; 把 wb 加入桶 b, 顺带剔除死项。
(define-syntax-rule (bucket-push b-expr wb-expr
                    ) ; end bucket-push
  (let ([b b-expr
        ] ; end b
        [wb wb-expr
        ] ; end wb
       ) ; end bindings
    (cond
      [(not b
       ) ; end not
       wb
      ] ; end clause
      [(weak-box? b
       ) ; end weak-box?
       (if (weak-box-value b
           ) ; end weak-box-value
           (list wb b
           ) ; end list
           wb
       ) ; end if
      ] ; end clause
      [else (bucket-push-list b wb
            ) ; end bucket-push-list
      ] ; end else
    ) ; end cond
  ) ; end let
) ; end define-syntax-rule

(define (bucket-push-list b wb
        ) ; end bucket-push-list
  (let ([live (let loop ([bs b
                         ] ; end bs
                        ) ; end bindings
                (cond
                  [(null? bs
                   ) ; end null?
                   '()
                  ] ; end clause
                  [(weak-box-value (car bs
                                   ) ; end car
                   ) ; end weak-box-value
                   (cons (car bs
                         ) ; end car
                         (loop (cdr bs
                               ) ; end cdr
                         ) ; end loop
                   ) ; end cons
                  ] ; end clause
                  [else (loop (cdr bs
                              ) ; end cdr
                        ) ; end loop
                  ] ; end else
                ) ; end cond
              ) ; end let
        ] ; end live
       ) ; end bindings
    (if (null? live
        ) ; end null?
        wb (cons wb live
           ) ; end cons
    ) ; end if
  ) ; end let
) ; end define

(define (bucket-for-each-live b f
        ) ; end bucket-for-each-live
  (cond
    [(weak-box? b
     ) ; end weak-box?
     (let ([n (weak-box-value b
              ) ; end weak-box-value
           ] ; end n
          ) ; end bindings
       (when n (f n
               ) ; end f
       ) ; end when
     ) ; end let
    ] ; end clause
    [(pair? b
     ) ; end pair?
     (for ([wb (in-list b
               ) ; end in-list
           ] ; end wb
          ) ; end bindings
       (let ([n (weak-box-value wb
                ) ; end weak-box-value
             ] ; end n
            ) ; end bindings
         (when n (f n
                 ) ; end f
         ) ; end when
       ) ; end let
     ) ; end for
    ] ; end clause
    [else (void
          ) ; end void
    ] ; end else
  ) ; end cond
) ; end define

;; ---- 原子区 ----

;; 有迁移或待分配、或 GC 哨兵已死时先做一步 (pending-work!), 然后在原子区内执行 body。
;; 哨兵在每次表操作 (含命中) 时都看: 只有命中的负载也要能在大量节点死亡后开始清扫。
;; body 必须满足本文件开头对原子区的要求。pending 在原子区外读, 只作提示:
;; 它与 old/want 在同一原子区内更新, 读到旧值只会让这一步推迟到下一次表操作;
;; 查找所需的 old 在 body 的原子区内重新读取。
(define-syntax-rule (with-intern-atomic t body ...
                    ) ; end with-intern-atomic
  (let ([tt t
        ] ; end tt
       ) ; end bindings
    (when (or (itab-pending tt
              ) ; end itab-pending
              (not (weak-box-value (itab-canary tt
                                   ) ; end itab-canary
                   ) ; end weak-box-value
              ) ; end not
          ) ; end or
      (pending-work! tt
      ) ; end pending-work!
    ) ; end when
    (unsafe-start-atomic
    ) ; end unsafe-start-atomic
    (let ([result (let () body ...
                  ) ; end let
          ] ; end result
         ) ; end bindings
      (unsafe-end-atomic
      ) ; end unsafe-end-atomic
      result
    ) ; end let
  ) ; end let
) ; end define-syntax-rule

;; 原子区外调用: 推进迁移 STEP 个桶, 或在哨兵已死时决定是否清扫 (单独的原子区);
;; 有待分配的新向量则分配并换上。
(define (pending-work! t
        ) ; end pending-work!
  (unsafe-start-atomic
  ) ; end unsafe-start-atomic
  (cond
    [(itab-old t
     ) ; end itab-old
     (migrate! t STEP
     ) ; end migrate!
    ] ; end clause
    [(itab-want t
     ) ; end itab-want
     (void
     ) ; end void
    ] ; end clause
    [(weak-box-value (itab-canary t
                     ) ; end itab-canary
     ) ; end weak-box-value
     (void
     ) ; end void
    ] ; end clause
    [else (after-gc! t
          ) ; end after-gc!
    ] ; end else
  ) ; end cond
  (unsafe-end-atomic
  ) ; end unsafe-end-atomic
  (when (itab-want t
        ) ; end itab-want
    (allocate-pending! t
    ) ; end allocate-pending!
  ) ; end when
) ; end define

(define (update-pending! t
        ) ; end update-pending!
  (set-itab-pending! t (or (itab-old t
                           ) ; end itab-old
                           (itab-want t
                           ) ; end itab-want
                           #f
                       ) ; end or
  ) ; end set-itab-pending!
) ; end define

;; 内插快路径: 在原子区内查 h, 命中 match-expr 则返回已有节点, 否则用
;; make-expr 建节点加入。
(define-syntax-rule (intern-fast t h-expr (n
                                          ) ; end n
                                          match-expr make-expr
                    ) ; end intern-fast
  (let ([h h-expr
        ] ; end h
        [tt t
        ] ; end tt
       ) ; end bindings
    (with-intern-atomic tt
      (let* ([store (itab-buckets tt
                    ) ; end itab-buckets
             ] ; end store
             [b (store-ref store h (itab-shift tt
                                   ) ; end itab-shift
                ) ; end store-ref
             ] ; end b
            ) ; end bindings
        (or (bucket-scan b (n
                           ) ; end n
                           match-expr
            ) ; end bucket-scan
            (let ([old (itab-old tt
                       ) ; end itab-old
                  ] ; end old
                 ) ; end bindings
              (and old
                   (bucket-scan (store-ref old h (itab-old-shift tt
                                                 ) ; end itab-old-shift
                                ) ; end store-ref
                                (n
                                ) ; end n
                                match-expr
                   ) ; end bucket-scan
              ) ; end and
            ) ; end let
            (add-node! tt store h b make-expr
            ) ; end add-node!
        ) ; end or
      ) ; end let*
    ) ; end with-intern-atomic
  ) ; end let
) ; end define-syntax-rule

;; ---- 原子区内的操作 ----

;; 新节点的编号, 在 [1, P) 内递增; 创建 P - 1 个节点之后重复。
(define-syntax-rule (intern-next-id! t-expr
                    ) ; end intern-next-id!
  (let* ([t t-expr
         ] ; end t
         [last (itab-last-id t
               ) ; end itab-last-id
         ] ; end last
         [id (if (eqv? last (sub1 P
                            ) ; end sub1
                 ) ; end eqv?
                 1 (add1 last
                   ) ; end add1
             ) ; end if
         ] ; end id
        ) ; end bindings
    (set-itab-last-id! t id
    ) ; end set-itab-last-id!
    id
  ) ; end let*
) ; end define-syntax-rule

(define (old-bucket t h
        ) ; end old-bucket
  (let ([old (itab-old t
             ) ; end itab-old
        ] ; end old
       ) ; end bindings
    (and old (store-ref old h (itab-old-shift t
                              ) ; end itab-old-shift
             ) ; end store-ref
    ) ; end and
  ) ; end let
) ; end define

(define (find-in b match?
        ) ; end find-in
  (bucket-scan b (n
                 ) ; end n
                 (match? n
                 ) ; end match?
  ) ; end bucket-scan
) ; end define

;; 原子区内: h 的存活节点中满足 match? 的一个, 否则 #f。
(define (intern-find t h match?
        ) ; end intern-find
  (or (find-in (store-ref (itab-buckets t
                          ) ; end itab-buckets
                          h (itab-shift t
                            ) ; end itab-shift
               ) ; end store-ref
               match?
      ) ; end find-in
      (find-in (old-bucket t h
               ) ; end old-bucket
               match?
      ) ; end find-in
  ) ; end or
) ; end define

;; 原子区内: 对 h 所在桶 (新旧两处) 的每个存活节点调用 f。f 须满足原子区要求。
;; BC 的 old 中已迁移的桶仍在, 同一节点可能被调用两次。
(define (intern-for-each-live t h f
        ) ; end intern-for-each-live
  (bucket-for-each-live (store-ref (itab-buckets t
                                   ) ; end itab-buckets
                                   h (itab-shift t
                                     ) ; end itab-shift
                        ) ; end store-ref
                        f
  ) ; end bucket-for-each-live
  (bucket-for-each-live (old-bucket t h
                        ) ; end old-bucket
                        f
  ) ; end bucket-for-each-live
) ; end define

;; 原子区内: 加入节点 (调用方已确认新旧存储中都没有相同节点)。返回 node。
(define (intern-add! t h node
        ) ; end intern-add!
  (let ([store (itab-buckets t
               ) ; end itab-buckets
        ] ; end store
       ) ; end bindings
    (add-node! t store h (store-ref store h (itab-shift t
                                            ) ; end itab-shift
                         ) ; end store-ref
                         node
    ) ; end add-node!
  ) ; end let
) ; end define

;; store 是新存储, b 是其中 h 的桶。在展开处内联 (BC 解释执行时函数调用占比大)。
(define-syntax-rule (add-node! t-expr store-expr h-expr b-expr node-expr
                    ) ; end add-node!
  (let* ([t t-expr
         ] ; end t
         [store store-expr
         ] ; end store
         [h h-expr
         ] ; end h
         [b b-expr
         ] ; end b
         [node node-expr
         ] ; end node
         [n (add1 (itab-n t
                  ) ; end itab-n
            ) ; end add1
         ] ; end n
        ) ; end bindings
    (store-set! store h (itab-shift t
                        ) ; end itab-shift
                        (bucket-push b (make-weak-box node
                                       ) ; end make-weak-box
                        ) ; end bucket-push
    ) ; end store-set!
    (set-itab-n! t n
    ) ; end set-itab-n!
    (when (eqv? 0 (bitwise-and n CHECK-PERIOD
                  ) ; end bitwise-and
          ) ; end eqv?
      (after-add! t n
      ) ; end after-add!
    ) ; end when
    node
  ) ; end let*
) ; end define-syntax-rule

;; 原子区内, 每 256 次放入: CS 表满 (可超出至多 255 项) 则扩容。
;; 迁移或待分配进行中时不触发。
(define (after-add! t n
        ) ; end after-add!
  (when (and vector-store?
             (not (itab-old t
                  ) ; end itab-old
             ) ; end not
             (not (itab-want t
                  ) ; end itab-want
             ) ; end not
             (>= n (vector-length (itab-buckets t
                                  ) ; end itab-buckets
                   ) ; end vector-length
             ) ; end >=
        ) ; end and
    (request-migration! t (* 2 (vector-length (itab-buckets t
                                              ) ; end itab-buckets
                               ) ; end vector-length
                          ) ; end *
    ) ; end request-migration!
  ) ; end when
) ; end define

;; 原子区内, 无迁移与待分配、GC 哨兵已死 (发生过 GC) 时: BC 表比上次迁移后的
;; 存活数翻倍则清扫; 样本过半死亡则清扫; 否则换新哨兵。
(define (after-gc! t
        ) ; end after-gc!
  (let ([n (itab-n t
           ) ; end itab-n
        ] ; end n
       ) ; end bindings
    (cond
      [(and (not vector-store?
            ) ; end not
            (>= n (* 2 (max MIN-SIZE (itab-last-live t
                                     ) ; end itab-last-live
                       ) ; end max
                  ) ; end *
            ) ; end >=
       ) ; end and
       (start-sweep! t #f
       ) ; end start-sweep!
      ] ; end clause
      [(and (not (itab-sample-misfire? t
                 ) ; end itab-sample-misfire?
            ) ; end not
            (samples-mostly-dead? (itab-samples t
                                  ) ; end itab-samples
            ) ; end samples-mostly-dead?
       ) ; end and
       (start-sweep! t #t
       ) ; end start-sweep!
      ] ; end clause
      [else
       (renew-canary! t
       ) ; end renew-canary!
      ] ; end else
    ) ; end cond
  ) ; end let
) ; end define

(define (renew-canary! t
        ) ; end renew-canary!
  (set-itab-canary! t (make-weak-box (box #t
                                     ) ; end box
                      ) ; end make-weak-box
  ) ; end set-itab-canary!
) ; end define

(define (samples-mostly-dead? samples
        ) ; end samples-mostly-dead?
  (and (pair? samples
       ) ; end pair?
       (let loop ([s samples
                  ] ; end s
                  [dead 0
                  ] ; end dead
                  [tot 0
                  ] ; end tot
                 ) ; end bindings
         (cond
           [(null? s
            ) ; end null?
            (>= (* 2 dead
                ) ; end *
                tot
            ) ; end >=
           ] ; end clause
           [(weak-box-value (car s
                            ) ; end car
            ) ; end weak-box-value
            (loop (cdr s
                  ) ; end cdr
                  dead (add1 tot
                       ) ; end add1
            ) ; end loop
           ] ; end clause
           [else (loop (cdr s
                       ) ; end cdr
                       (add1 dead
                       ) ; end add1
                       (add1 tot
                       ) ; end add1
                 ) ; end loop
           ] ; end else
         ) ; end cond
       ) ; end let
  ) ; end and
) ; end define

(define (start-sweep! t by-samples?
        ) ; end start-sweep!
  (set-itab-sample-sweep?! t by-samples?
  ) ; end set-itab-sample-sweep?!
  (set-itab-n-at-trigger! t (itab-n t
                            ) ; end itab-n
  ) ; end set-itab-n-at-trigger!
  (request-migration! t (current-size t
                        ) ; end current-size
  ) ; end request-migration!
) ; end define

(define (current-size t
        ) ; end current-size
  (if vector-store? (vector-length (itab-buckets t
                                   ) ; end itab-buckets
                    ) ; end vector-length
                    MIN-SIZE
  ) ; end if
) ; end define

;; 原子区内: 请求迁移到大小 size 的新存储。BC 的 hasheqv 与 CS 的小向量直接分配
;; 并开始; CS 的大向量记入 want, 由 with-intern-atomic 在离开原子区后分配。
(define (request-migration! t size
        ) ; end request-migration!
  (if (or (not vector-store?
          ) ; end not
          (<= size INLINE-ALLOC
          ) ; end <=
      ) ; end or
      (start-migration! t (make-store size
                          ) ; end make-store
      ) ; end start-migration!
      (begin
        (set-itab-want! t size
        ) ; end set-itab-want!
        (update-pending! t
        ) ; end update-pending!
      ) ; end begin
  ) ; end if
) ; end define

(define (start-migration! t store
        ) ; end start-migration!
  (let ([old (itab-buckets t
             ) ; end itab-buckets
        ] ; end old
       ) ; end bindings
    (set-itab-old! t old
    ) ; end set-itab-old!
    (set-itab-old-shift! t (itab-shift t
                           ) ; end itab-shift
    ) ; end set-itab-old-shift!
    (cond
      [vector-store?
       (set-itab-cursor! t 0
       ) ; end set-itab-cursor!
       (set-itab-old-count! t (vector-length old
                              ) ; end vector-length
       ) ; end set-itab-old-count!
       (set-itab-shift! t (vector-shift (vector-length store
                                        ) ; end vector-length
                          ) ; end vector-shift
       ) ; end set-itab-shift!
      ] ; end vector-store?
      [else
       (set-itab-cursor! t (hash-iterate-first old
                           ) ; end hash-iterate-first
       ) ; end set-itab-cursor!
       (set-itab-old-count! t (hash-count old
                              ) ; end hash-count
       ) ; end set-itab-old-count!
      ] ; end else
    ) ; end cond
    (set-itab-buckets! t store
    ) ; end set-itab-buckets!
    (set-itab-visited! t 0
    ) ; end set-itab-visited!
    (set-itab-n! t 0
    ) ; end set-itab-n!
    (set-itab-want! t #f
    ) ; end set-itab-want!
    (update-pending! t
    ) ; end update-pending!
    (set-itab-new-samples! t '()
    ) ; end set-itab-new-samples!
    (set-itab-passes-started! t (add1 (itab-passes-started t
                                      ) ; end itab-passes-started
                                ) ; end add1
    ) ; end set-itab-passes-started!
  ) ; end let
) ; end define

;; 原子区外: 分配 want 长度的向量, 回到原子区换上 (若仍需要)。
;; 分配中途被 break 或 kill 不留下任何状态: want 仍在, 下一次表操作重试。
;; 原子区外的分配受当前线程所属 custodian 的内存上限检查; 表为整个 place 共用,
;; 不属于这个线程, 所以上限拒绝时改在原子区内分配 (原子区内不做该检查),
;; 否则受限线程的每次表操作都会因别人的扩容而失败, 只有受限线程使用时表永不扩容。
;; 上限为 'suspend 时, 线程可能在原子区外的分配处被挂起; 此时不持有任何表状态,
;; want 仍在, 其他线程的下一次表操作会自己分配。
(define (allocate-pending! t
        ) ; end allocate-pending!
  (let ([size (itab-want t
              ) ; end itab-want
        ] ; end size
       ) ; end bindings
    (when size
      (let ([vec (with-handlers ([exn:fail:out-of-memory? (lambda (e
                                                                  ) ; end e
                                                                  #f
                                                          ) ; end lambda
                                 ] ; end exn:fail:out-of-memory?
                                ) ; end bindings
                   (make-vector size #f
                   ) ; end make-vector
                 ) ; end with-handlers
            ] ; end vec
           ) ; end bindings
        (unsafe-start-atomic
        ) ; end unsafe-start-atomic
        (when (and (eqv? (itab-want t
                         ) ; end itab-want
                         size
                   ) ; end eqv?
                   (not (itab-old t
                        ) ; end itab-old
                   ) ; end not
              ) ; end and
          (start-migration! t (or vec (make-vector size #f
                                      ) ; end make-vector
                              ) ; end or
          ) ; end start-migration!
        ) ; end when
        (unsafe-end-atomic
        ) ; end unsafe-end-atomic
      ) ; end let
    ) ; end when
  ) ; end let
) ; end define

;; 原子区内: 迁移 old 中最多 k 个桶。存活项沿用原 weak-box, 死项丢弃。
;; 游标与已访问数在循环里用局部变量, 结束时写回。
(define (migrate! t k
        ) ; end migrate!
  (let ([old (itab-old t
             ) ; end itab-old
        ] ; end old
        [stride (max 1 (quotient (itab-old-count t
                                 ) ; end itab-old-count
                                 8
                       ) ; end quotient
                ) ; end max
        ] ; end stride
       ) ; end bindings
    (define (move! b h visited
            ) ; end move!
      (let ([first-live (move-bucket! t b h
                        ) ; end move-bucket!
            ] ; end first-live
           ) ; end bindings
        (when (and first-live (zero? (remainder visited stride
                                     ) ; end remainder
                              ) ; end zero?
              ) ; end and
          (set-itab-new-samples! t (cons first-live (itab-new-samples t
                                                    ) ; end itab-new-samples
                                   ) ; end cons
          ) ; end set-itab-new-samples!
        ) ; end when
      ) ; end let
    ) ; end define
    (if (vector? old
        ) ; end vector?
        (let ([len (vector-length old
                   ) ; end vector-length
              ] ; end len
             ) ; end bindings
          (let loop ([pos (itab-cursor t
                          ) ; end itab-cursor
                     ] ; end pos
                     [k k
                     ] ; end k
                     [visited (itab-visited t
                              ) ; end itab-visited
                     ] ; end visited
                    ) ; end bindings
            (cond
              [(= pos len
               ) ; end =
               (finish-migration! t
               ) ; end finish-migration!
              ] ; end clause
              [(zero? k
               ) ; end zero?
               (set-itab-cursor! t pos
               ) ; end set-itab-cursor!
               (set-itab-visited! t visited
               ) ; end set-itab-visited!
              ] ; end clause
              [else
               (let ([b (vector-ref old pos
                        ) ; end vector-ref
                     ] ; end b
                    ) ; end bindings
                 (when b
                   (move! b #f visited
                   ) ; end move!
                   (vector-set! old pos #f
                   ) ; end vector-set!
                 ) ; end when
               ) ; end let
               (loop (add1 pos
                     ) ; end add1
                     (sub1 k
                     ) ; end sub1
                     (add1 visited
                     ) ; end add1
               ) ; end loop
              ] ; end else
            ) ; end cond
          ) ; end let
        ) ; end let
        (let loop ([pos (itab-cursor t
                        ) ; end itab-cursor
                   ] ; end pos
                   [k k
                   ] ; end k
                   [visited (itab-visited t
                            ) ; end itab-visited
                   ] ; end visited
                  ) ; end bindings
          (cond
            [(not pos
             ) ; end not
             (finish-migration! t
             ) ; end finish-migration!
            ] ; end clause
            [(zero? k
             ) ; end zero?
             (set-itab-cursor! t pos
             ) ; end set-itab-cursor!
             (set-itab-visited! t visited
             ) ; end set-itab-visited!
            ] ; end clause
            [else
             (let ([b (hash-iterate-value old pos
                      ) ; end hash-iterate-value
                   ] ; end b
                  ) ; end bindings
               ;; 单个死 weak-box 是最常见的情形, 不取键
               (unless (and (weak-box? b
                            ) ; end weak-box?
                            (not (weak-box-value b
                                 ) ; end weak-box-value
                            ) ; end not
                       ) ; end and
                 (move! b (hash-iterate-key old pos
                          ) ; end hash-iterate-key
                          visited
                 ) ; end move!
               ) ; end unless
             ) ; end let
             (loop (hash-iterate-next old pos
                   ) ; end hash-iterate-next
                   (sub1 k
                   ) ; end sub1
                   (add1 visited
                   ) ; end add1
             ) ; end loop
            ] ; end else
          ) ; end cond
        ) ; end let
    ) ; end if
  ) ; end let
) ; end define

;; 原子区内: 把桶 b 的存活 weak-box 放入新存储, 返回第一个存活的 weak-box 或 #f。
;; h 为 #f 时 (CS) 按节点自身的 hash 定位。
(define (move-bucket! t b h
        ) ; end move-bucket!
  (if (weak-box? b
      ) ; end weak-box?
      (and (move-box! t b h
           ) ; end move-box!
           b
      ) ; end and
      (let loop ([bs b
                 ] ; end bs
                 [first #f
                 ] ; end first
                ) ; end bindings
        (if (null? bs
            ) ; end null?
            first
            (loop (cdr bs
                  ) ; end cdr
                  (if (and (move-box! t (car bs
                                        ) ; end car
                                        h
                           ) ; end move-box!
                           (not first
                           ) ; end not
                      ) ; end and
                      (car bs
                      ) ; end car
                      first
                  ) ; end if
            ) ; end loop
        ) ; end if
      ) ; end let
  ) ; end if
) ; end define

(define (move-box! t wb h
        ) ; end move-box!
  (let ([node (weak-box-value wb
              ) ; end weak-box-value
        ] ; end node
       ) ; end bindings
    (and node
         (let* ([store (itab-buckets t
                       ) ; end itab-buckets
                ] ; end store
                [shift (itab-shift t
                       ) ; end itab-shift
                ] ; end shift
                [h (or h ((itab-node-hash t
                          ) ; end itab-node-hash
                          node
                         ) ; end bindings
                   ) ; end or
                ] ; end h
                [b (store-ref store h shift
                   ) ; end store-ref
                ] ; end b
               ) ; end bindings
           ;; O(1) 放入, 不剔除死项 (加入新节点时 bucket-push 会剔除): 剔除要复制
           ;; 整个桶, 长桶的迁移会变成 O(桶长²)
           (store-set! store h shift (cond
                                       [(not b
                                        ) ; end not
                                        wb
                                       ] ; end clause
                                       [(weak-box? b
                                        ) ; end weak-box?
                                        (list wb b
                                        ) ; end list
                                       ] ; end clause
                                       [else (cons wb b
                                             ) ; end cons
                                       ] ; end else
                                     ) ; end cond
           ) ; end store-set!
           (set-itab-n! t (add1 (itab-n t
                                ) ; end itab-n
                          ) ; end add1
           ) ; end set-itab-n!
           #t
         ) ; end let*
    ) ; end and
  ) ; end let
) ; end define

(define (finish-migration! t
        ) ; end finish-migration!
  (let ([n (itab-n t
           ) ; end itab-n
        ] ; end n
        [size (current-size t
              ) ; end current-size
        ] ; end size
       ) ; end bindings
    (set-itab-old! t #f
    ) ; end set-itab-old!
    (update-pending! t
    ) ; end update-pending!
    (set-itab-cursor! t #f
    ) ; end set-itab-cursor!
    (set-itab-last-live! t n
    ) ; end set-itab-last-live!
    (set-itab-passes-finished! t (itab-passes-started t
                                 ) ; end itab-passes-started
    ) ; end set-itab-passes-finished!
    (set-itab-samples! t (if (> n MIN-SAMPLE-SIZE
                             ) ; end >
                             (itab-new-samples t
                             ) ; end itab-new-samples
                             '()
                         ) ; end if
    ) ; end set-itab-samples!
    (set-itab-new-samples! t '()
    ) ; end set-itab-new-samples!
    ;; 样本触发却发现过半存活: 样本误导, 暂停样本触发直到下次迁移
    (set-itab-sample-misfire?! t (and (itab-sample-sweep? t
                                      ) ; end itab-sample-sweep?
                                      (> (* 2 n
                                         ) ; end *
                                         (itab-n-at-trigger t
                                         ) ; end itab-n-at-trigger
                                      ) ; end >
                                 ) ; end and
    ) ; end set-itab-sample-misfire?!
    (set-itab-sample-sweep?! t #f
    ) ; end set-itab-sample-sweep?!
    (renew-canary! t
    ) ; end renew-canary!
    ;; CS: 存活项不足长度的 1/4 时缩到不小于 2n 的 2 的幂
    (when (and vector-store? (> size MIN-SIZE
                             ) ; end >
                             (< (* 4 n
                                ) ; end *
                                size
                             ) ; end <
          ) ; end and
      (request-migration! t (max MIN-SIZE (pow2-at-least (* 2 n
                                                         ) ; end *
                                          ) ; end pow2-at-least
                            ) ; end max
      ) ; end request-migration!
    ) ; end when
  ) ; end let
) ; end define

(define (pow2-at-least k
        ) ; end pow2-at-least
  (arithmetic-shift 1 (integer-length (sub1 (max 1 k
                                            ) ; end max
                                      ) ; end sub1
                      ) ; end integer-length
  ) ; end arithmetic-shift
) ; end define

;; ---- 计数与诊断 ----

;; 完成一次在调用之后开始的完整迁移 (清除调用前已死的项), 返回其完成时的存活数。
;; 每一步是单独的原子区; 迁移由谁推进无关紧要, 调用线程被 kill 或打断不影响表。
(define (intern-live-count t
        ) ; end intern-live-count
  (unsafe-start-atomic
  ) ; end unsafe-start-atomic
  ;; 进行中的迁移开始于调用之前, 不算; 需要再下一次
  (define target (add1 (itab-passes-started t
                       ) ; end itab-passes-started
                 ) ; end add1
  ) ; end define
  (unsafe-end-atomic
  ) ; end unsafe-end-atomic
  (let loop ()
    (unsafe-start-atomic
    ) ; end unsafe-start-atomic
    (define action
      (cond
        [(>= (itab-passes-finished t
             ) ; end itab-passes-finished
             target
         ) ; end >=
         'done
        ] ; end clause
        [(itab-old t
         ) ; end itab-old
         (migrate! t 256
         ) ; end migrate!
         'again
        ] ; end clause
        [(itab-want t
         ) ; end itab-want
         'allocate
        ] ; end clause
        [else (request-migration! t (current-size t
                                    ) ; end current-size
              ) ; end request-migration!
              'again
        ] ; end else
      ) ; end cond
    ) ; end define
    (define live (itab-last-live t
                 ) ; end itab-last-live
    ) ; end define
    (unsafe-end-atomic
    ) ; end unsafe-end-atomic
    (case action
      [(done
       ) ; end done
       live
      ] ; end clause
      [(allocate
       ) ; end allocate
       (allocate-pending! t
       ) ; end allocate-pending!
       (loop
       ) ; end loop
      ] ; end clause
      [else (loop
            ) ; end loop
      ] ; end else
    ) ; end case
  ) ; end let
) ; end define

;; 测试与诊断用: (vector 存储大小 n 迁移中? 已访问旧桶数 want 已开始迁移数 已完成迁移数)。
(define (intern-table-stats t
        ) ; end intern-table-stats
  (unsafe-start-atomic
  ) ; end unsafe-start-atomic
  (define v (vector (if vector-store?
                        (vector-length (itab-buckets t
                                       ) ; end itab-buckets
                        ) ; end vector-length
                        (hash-count (itab-buckets t
                                    ) ; end itab-buckets
                        ) ; end hash-count
                    ) ; end if
                    (itab-n t
                    ) ; end itab-n
                    (and (itab-old t
                         ) ; end itab-old
                         #t
                    ) ; end and
                    (itab-visited t
                    ) ; end itab-visited
                    (itab-want t
                    ) ; end itab-want
                    (itab-passes-started t
                    ) ; end itab-passes-started
                    (itab-passes-finished t
                    ) ; end itab-passes-finished
            ) ; end vector
  ) ; end define
  (unsafe-end-atomic
  ) ; end unsafe-end-atomic
  v
) ; end define
