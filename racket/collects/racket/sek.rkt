#lang racket/base

;; racket/sek — 可接可分的 transient 序列 (驱动层 / 公开 API)
;;
;; 依据 Charguéraud & Pottier, "A Catenable, Splittable, Transient Sequence
;; Data Structure", PACMPL 10 (ICFP) 308, 2026。从零实现, 见 sek.design.md。
;;
;; 两种形态:
;;   sek          持久 (不可变值), 每个操作返回新序列;
;;   mutable-sek  短暂 (原地更新);
;;   mutable-sek-snapshot / sek->mutable-sek 在两者之间 O(1) 转换 (长序列)。
;;
;; 实现有两个后端: Racket CS 的内核原语 (racket/src/cs/rumble/sek.ss) 或 pure-Racket
;; (private/sek-fallback.rkt 及其 sek-chunk / sek-ptree / sek-etree 三层)。
;; Racket CS 上由 private/sek-runtime-adapter.rkt 在装载时选择 (内核自检通过用内核,
;; PLT_SEK_FALLBACK 非空强制 pure-Racket); 其他 VM 没有内核原语, 本模块在展开期直接
;; 静态 require pure-Racket 实现, 不装载 adapter。本模块只放两个后端共用的宏:
;; in-sek / in-mutable-sek 的 for 快路径与 for/sek 系列推导式。

(require racket/fixnum
         racket/unsafe/ops
         (only-in racket/private/serialize-structs make-deserialize-info
         ) ; end only-in
         (for-syntax racket/base
                     syntax/for-body
         ) ; end for-syntax
) ; end require

;; 后端选择在展开期按 VM 分支: .zo 按 VM 分目录存放, 交叉编译要求宿主与目标同一 VM
;; (见 setup/cross-system.rkt), 所以展开期的 (system-type 'vm) 就是运行期的 VM。
;; 非 CS 分支排除 sek-fallback 的三个内部导出, 并补上 adapter 独有的后端名查询。
(define-syntax (require-sek-backend stx
               ) ; end require-sek-backend
  (datum->syntax
   stx
   (if (eq? (system-type 'vm
            ) ; end system-type
            'chez-scheme
       ) ; end eq?
       '(require "private/sek-runtime-adapter.rkt"
        ) ; end require
       '(begin
          (require (except-in "private/sek-fallback.rkt"
                              sek-root sek-struct sek-struct?
                   ) ; end except-in
          ) ; end require
          (define (sek-runtime-adapter-backend
                  ) ; end sek-runtime-adapter-backend
            (quote racket
            ) ; end quote
          ) ; end define
        ) ; end begin
   ) ; end if
   stx
  ) ; end datum->syntax
) ; end define-syntax

(require-sek-backend
) ; end require-sek-backend

(provide sek sek? empty-sek sek-empty? sek-length
         sek-ref sek-set sek-first sek-last sek-rest
         sek-push-front sek-push-back sek-pop-front sek-pop-back
         sek-append sek-split sek-take sek-drop sek-sublist
         sek-take-right sek-drop-right
         sek-insert sek-delete
         sek-map sek-for-each sek-fold sek-filter sek-reverse
         sek-member? sek-index-of sek-find sek-sort
         list->sek sek->list vector->sek sek->vector sequence->sek
         in-sek for/sek for*/sek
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
         in-mutable-sek for/mutable-sek for*/mutable-sek
) ; end provide

;; 测试用: 后端名与不变量校验
(module+ internals
  (provide sek-runtime-adapter-backend sek-check mutable-sek-check
  ) ; end provide
) ; end module+

;; 序列化: 两个后端都把 sek 写成 (vector 元素向量), 反序列化入口统一在这里, 序列化形式
;; 不含后端私有模块路径, 所以一个后端写出的数据另一个后端可以读入
(module+ deserialize
  (provide deserialize-sek
  ) ; end provide
  (define deserialize-sek
    (make-deserialize-info (lambda (vec
                                   ) ; end vec
                             (if (vector? vec
                                 ) ; end vector?
                                 (vector->sek vec
                                 ) ; end vector->sek
                                 (error 'sek "invalid deserialization"
                                 ) ; end error
                             ) ; end if
                           ) ; end lambda
                           (lambda () (error 'deserialize-sek "cannot have cycles"
                                      ) ; end error
                           ) ; end lambda
    ) ; end make-deserialize-info
  ) ; end define
  (module declare-preserve-for-embedding racket/kernel
  ) ; end module
) ; end module+

;; 快路径: 按段遍历, 段内零分配; 游标起点由后端提供 (带参数检查)
(define-syntax define-cursor-sequence
  (syntax-rules ()
    [(_ name proc-id cursor-start
     ) ; end _
     (define-sequence-syntax name
       (lambda () #'proc-id
       ) ; end lambda
       (lambda (stx
               ) ; end stx
         (syntax-case stx ()
           [[(x
             ) ; end x
             (_ s-expr
             ) ; end _
            ] ; end clause
            #'[(x
               ) ; end x
               (:do-in
                ([(s
                  ) ; end s
                  s-expr
                 ] ; end clause
                ) ; end form
                (void
                ) ; end void
                ([cur (cursor-start s
                      ) ; end cursor-start
                 ] ; end cur
                 [v #f
                 ] ; end v
                 [i 0
                 ] ; end i
                 [end 0
                 ] ; end end
                ) ; end form
                #t
                ([(x v* i* end* cur*
                  ) ; end x
                  (if (fx< i end
                      ) ; end fx<
                      (values (unsafe-vector*-ref v i
                              ) ; end unsafe-vector*-ref
                              v i end cur
                      ) ; end values
                      (let-values ([(v2 s2 e2 c2
                                    ) ; end v2
                                    (sek-cursor-next cur
                                    ) ; end sek-cursor-next
                                   ] ; end clause
                                  ) ; end form
                        (if v2
                            (values (unsafe-vector*-ref v2 s2
                                    ) ; end unsafe-vector*-ref
                                    v2 s2 e2 c2
                            ) ; end values
                            (values #f #f 0 0 c2
                            ) ; end values
                        ) ; end if
                      ) ; end let-values
                  ) ; end if
                 ] ; end clause
                ) ; end form
                v*
                #t
                (cur* v* (fx+ i* 1
                         ) ; end fx+
                      end*
                ) ; end cur*
               ) ; end :do-in
              ] ; end clause
           ] ; end clause
           [_ #f
           ] ; end _
         ) ; end syntax-case
       ) ; end lambda
     ) ; end define-sequence-syntax
    ] ; end clause
  ) ; end syntax-rules
) ; end define-syntax

(define-cursor-sequence in-sek in-sek/proc sek-cursor-start
) ; end define-cursor-sequence
(define-cursor-sequence in-mutable-sek in-mutable-sek/proc mutable-sek-cursor-start
) ; end define-cursor-sequence

(define-for-syntax (make-for/sek for/fold/derived-id finish-id
                   ) ; end make-for/sek
  (lambda (stx
          ) ; end stx
    (syntax-case stx ()
      [(_ clauses body0 body ...
       ) ; end _
       (with-syntax ([((pre-body ...
                       ) ; end pre-body
                       (post-body ...
                       ) ; end post-body
                      ) ; end form
                      (split-for-body stx #'(body0 body ...
                                            ) ; end body0
                      ) ; end split-for-body
                     ] ; end clause
                     [for/fold/derived for/fold/derived-id
                     ] ; end for/fold/derived
                     [finish finish-id
                     ] ; end finish
                    ) ; end form
         ;; `done` marks a returned result: re-entering the body
         ;; afterwards would add to the sek that the result came from
         ;; (`for/sek`) or to the returned sek itself (`for/mutable-sek`).
         ;; `i` counts the elements added so far.  It is an accumulator
         ;; so that a continuation captured anywhere in an iteration (a
         ;; sequence, a `#:when` guard, the body) holds the count of
         ;; that iteration, which differs from the length of `e` once
         ;; the continuation is re-entered after later elements were
         ;; added.
         #`(let ([done (box #f
                       ) ; end box
                 ] ; end done
                ) ; end bindings
             (for/fold/derived #,stx ([e (mutable-sek
                                         ) ; end mutable-sek
                                      ] ; end e
                                      [i 0
                                      ] ; end i
                                      #:result (begin0
                                                 (finish e
                                                 ) ; end finish
                                                 (set-box! done #t
                                                 ) ; end set-box!
                                               ) ; end begin0
                                     ) ; end form
                               clauses
               pre-body ...
               (let ([v (let () post-body ...
                        ) ; end let
                     ] ; end v
                    ) ; end bindings
                 ;; an iteration resumed by a continuation sees another length
                 (when (or (unbox done
                           ) ; end unbox
                           (not (eqv? i (mutable-sek-length e
                                        ) ; end mutable-sek-length
                                ) ; end eqv?
                           ) ; end not
                       ) ; end or
                   (raise-arguments-error '#,(syntax-case stx () [(form . _) #'form])
                                          "continuation re-entered while or after building the result"
                   ) ; end raise-arguments-error
                 ) ; end when
                 (mutable-sek-push-back! e v
                 ) ; end mutable-sek-push-back!
               ) ; end let
               (values e (fx+ i 1
                         ) ; end fx+
               ) ; end values
             ) ; end for/fold/derived
           ) ; end let
       ) ; end with-syntax
      ] ; end clause
    ) ; end syntax-case
  ) ; end lambda
) ; end define-for-syntax

(define-syntax for/sek (make-for/sek #'for/fold/derived #'mutable-sek-snapshot
                       ) ; end make-for/sek
) ; end define-syntax
(define-syntax for*/sek (make-for/sek #'for*/fold/derived #'mutable-sek-snapshot
                        ) ; end make-for/sek
) ; end define-syntax
(define-syntax for/mutable-sek (make-for/sek #'for/fold/derived #'values
                               ) ; end make-for/sek
) ; end define-syntax
(define-syntax for*/mutable-sek (make-for/sek #'for*/fold/derived #'values
                                ) ; end make-for/sek
) ; end define-syntax
