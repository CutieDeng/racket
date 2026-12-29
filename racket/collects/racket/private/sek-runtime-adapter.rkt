#lang racket/base

;; racket/private/sek-runtime-adapter — 驱动层: 选后端。Racket CS 内核的 core-sek-* 原语
;; (racket/src/cs/rumble/sek.ss) 可用且自检通过时绑定到内核, 否则绑定到 pure-Racket
;; 的 sek-fallback.rkt (BC 与其他运行时)。两套实现的可观察行为必须一致 (同一套
;; sek.rktl 两个后端各跑一遍)。环境变量 PLT_SEK_FALLBACK 非空时强制走 pure-Racket。
;;
;; 内核值是内核记录 (sek / mutable-sek); 打印、相等、序列、流、序列化的
;; struct 属性由本模块通过 core-*-install-struct-property! 装到内核记录类型上。
;; 内核没有的派生操作 (map/filter/sort/...) 在本模块用内核原语实现; 参数检查报公开名。

(require (only-in racket/private/for prop:sequence prop:stream
         ) ; end only-in
         racket/private/serialize-structs
         (only-in racket/private/sort vector-sort!
         ) ; end only-in
         racket/fixnum
         racket/unsafe/ops
         "sek-concurrent.rkt"
         (only-in '#%linklet primitive-table
         ) ; end only-in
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
         sek-runtime-adapter-backend
         sek-check mutable-sek-check
) ; end provide

(define (maybe-kernel name
        ) ; end maybe-kernel
  (with-handlers ([exn:fail? (lambda (_
                                     ) ; end _
                               #f
                             ) ; end lambda
                  ] ; end exn:fail?
                 ) ; end form
    (dynamic-require ''#%kernel name
    ) ; end dynamic-require
  ) ; end with-handlers
) ; end define

(define-syntax-rule (define-kernel id ...
                    ) ; end define-kernel
  (begin (define id (maybe-kernel 'id
                    ) ; end maybe-kernel
         ) ; end define
    ...
  ) ; end begin
) ; end define-syntax-rule

(define-kernel
  core-sek? core-sek-empty core-sek-length core-sek-empty? core-sek-ref core-sek-set
  core-sek-first core-sek-last core-sek-rest
  core-sek-push-front core-sek-push-back core-sek-pop-front core-sek-pop-back
  core-sek-append2 core-sek-split core-sek-sublist core-sek-insert core-sek-delete
  core-list->sek core-vector->sek core-sek->vector core-sek->list core-sek-for-each core-sek-fold
  core-sek-cursor-start core-sek-cursor-next core-sek-check
  core-mutable-sek? make-core-mutable-sek core-mutable-sek-length core-mutable-sek-empty?
  core-mutable-sek-ref core-mutable-sek-set! core-mutable-sek-first core-mutable-sek-last
  core-mutable-sek-push-front! core-mutable-sek-push-back! core-mutable-sek-pop-front! core-mutable-sek-pop-back!
  core-mutable-sek-append! core-mutable-sek-split! core-mutable-sek-clear!
  core-mutable-sek-snapshot core-sek->mutable-sek core-mutable-sek-copy
  core-mutable-sek-for-each core-mutable-sek-fold core-mutable-sek-cursor-start
  core-mutable-sek->vector core-mutable-sek->list core-mutable-sek-check
) ; end define-kernel

;; protected primitives: `primitive-table` is itself protected, so only
;; a module declared with the original code inspector reaches this table
(define unsafe-primitives (primitive-table '#%unsafe
                          ) ; end primitive-table
) ; end define

(define (maybe-unsafe name
        ) ; end maybe-unsafe
  (and unsafe-primitives (hash-ref unsafe-primitives name #f
                         ) ; end hash-ref
  ) ; end and
) ; end define

(define core-sek-install-struct-property!
  (maybe-unsafe 'core-sek-install-struct-property!
  ) ; end maybe-unsafe
) ; end define
(define core-mutable-sek-install-struct-property!
  (maybe-unsafe 'core-mutable-sek-install-struct-property!
  ) ; end maybe-unsafe
) ; end define

(define core-bindings
  (list core-sek? core-sek-length core-sek-empty? core-sek-ref core-sek-set
        core-sek-first core-sek-last core-sek-rest
        core-sek-push-front core-sek-push-back core-sek-pop-front core-sek-pop-back
        core-sek-append2 core-sek-split core-sek-sublist core-sek-insert core-sek-delete
        core-list->sek core-vector->sek core-sek->vector core-sek->list core-sek-for-each core-sek-fold
        core-sek-cursor-start core-sek-cursor-next core-sek-check core-sek-install-struct-property!
        core-mutable-sek? make-core-mutable-sek core-mutable-sek-length core-mutable-sek-empty?
        core-mutable-sek-ref core-mutable-sek-set! core-mutable-sek-first core-mutable-sek-last
        core-mutable-sek-push-front! core-mutable-sek-push-back! core-mutable-sek-pop-front! core-mutable-sek-pop-back!
        core-mutable-sek-append! core-mutable-sek-split! core-mutable-sek-clear!
        core-mutable-sek-snapshot core-sek->mutable-sek core-mutable-sek-copy
        core-mutable-sek-for-each core-mutable-sek-fold core-mutable-sek-cursor-start
        core-mutable-sek->vector core-mutable-sek->list core-mutable-sek-check
        core-mutable-sek-install-struct-property!
  ) ; end list
) ; end define

;; 只看名字不够 (旧内核可能带不同语义的同名原语): 跑一遍真实操作并校验不变量
;; 只看名字不够 (旧内核可能带不同语义的同名原语): 跑一遍真实操作并校验不变量, 包括分段
;; 游标协议 (cursor-start / cursor-next 四值); 协议不符的旧内核在这里回退, 而不是在第一个
;; in-sek 处失败
(define kernel?
  (and (not (getenv "PLT_SEK_FALLBACK"
            ) ; end getenv
       ) ; end not
       (andmap procedure? core-bindings
       ) ; end andmap
       (core-sek? core-sek-empty
       ) ; end core-sek?
       (with-handlers ([exn:fail? (lambda (_
                                          ) ; end _
                                    #f
                                  ) ; end lambda
                       ] ; end exn:fail?
                      ) ; end form
         (define s (core-list->sek '(1 2 3
                                    ) ; end 1
                   ) ; end core-list->sek
         ) ; end define
         (define e (core-sek->mutable-sek s
                   ) ; end core-sek->mutable-sek
         ) ; end define
         (core-mutable-sek-push-back! e 4
         ) ; end core-mutable-sek-push-back!
         (define s2 (core-mutable-sek-snapshot e
                    ) ; end core-mutable-sek-snapshot
         ) ; end define
         (define-values (a b
                        ) ; end a
           (core-sek-split (core-sek-append2 s2 s
                           ) ; end core-sek-append2
                           5
           ) ; end core-sek-split
         ) ; end define-values
         (define (cursor->list cur
                 ) ; end cursor->list
           (let loop ([cur cur
                      ] ; end cur
                      [acc '()
                      ] ; end acc
                     ) ; end form
             (define-values (v start end cur*
                            ) ; end v
               (core-sek-cursor-next cur
               ) ; end core-sek-cursor-next
             ) ; end define-values
             (if v
                 (loop cur* (let seg ([i start
                                      ] ; end i
                                      [acc acc
                                      ] ; end acc
                                     ) ; end form
                              (if (fx< i end
                                  ) ; end fx<
                                  (seg (fx+ i 1
                                       ) ; end fx+
                                       (cons (vector-ref v i
                                             ) ; end vector-ref
                                             acc
                                       ) ; end cons
                                  ) ; end seg
                                  acc
                              ) ; end if
                            ) ; end let
                 ) ; end loop
                 (reverse acc
                 ) ; end reverse
             ) ; end if
           ) ; end let
         ) ; end define
         (and (core-sek? s
              ) ; end core-sek?
              (= 3 (core-sek-length s
                   ) ; end core-sek-length
              ) ; end =
              (= 4 (core-sek-length s2
                   ) ; end core-sek-length
              ) ; end =
              (equal? (core-sek->list a
                      ) ; end core-sek->list
                      '(1 2 3 4 1
                       ) ; end 1
              ) ; end equal?
              (equal? (core-sek->list b
                      ) ; end core-sek->list
                      '(2 3
                       ) ; end 2
              ) ; end equal?
              (equal? (cursor->list (core-sek-cursor-start a
                                    ) ; end core-sek-cursor-start
                      ) ; end cursor->list
                      '(1 2 3 4 1
                       ) ; end 1
              ) ; end equal?
              (equal? (cursor->list (core-mutable-sek-cursor-start e
                                    ) ; end core-mutable-sek-cursor-start
                      ) ; end cursor->list
                      '(1 2 3 4
                       ) ; end 1
              ) ; end equal?
              (core-sek-check s2 'sek-adapter-probe
              ) ; end core-sek-check
              (core-mutable-sek-check e 'sek-adapter-probe
              ) ; end core-mutable-sek-check
         ) ; end and
       ) ; end with-handlers
  ) ; end and
) ; end define

(define (sek-runtime-adapter-backend
        ) ; end sek-runtime-adapter-backend
  (if kernel? 'kernel 'racket
  ) ; end if
) ; end define

;; ---------------------------------------------------------------------------
;; 两个后端的绑定。fallback 模块只在需要时加载。

(define-syntax-rule (collapse p
                    ) ; end collapse
  (module-path-index-join p (variable-reference->module-path-index (#%variable-reference
                                                                   ) ; end %variable-reference
                            ) ; end variable-reference->module-path-index
  ) ; end module-path-index-join
) ; end define-syntax-rule

(define fallback
  (and (not kernel?
       ) ; end not
       (let ([mpi (collapse "sek-fallback.rkt"
                  ) ; end collapse
             ] ; end mpi
            ) ; end form
         (lambda (name
                 ) ; end name
           (dynamic-require mpi name
           ) ; end dynamic-require
         ) ; end lambda
       ) ; end let
  ) ; end and
) ; end define

(define-syntax-rule (define-backend (id kernel-expr
                                    ) ; end id
                                    ...
                    ) ; end define-backend
  (begin (define id (if kernel? kernel-expr (fallback 'id
                                            ) ; end fallback
                    ) ; end if
         ) ; end define
    ...
  ) ; end begin
) ; end define-syntax-rule

;; ---- 内核分支下的派生操作 (fallback 已自带) ----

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

;; 内核分支的派生操作以 k-* 为内部名, 闭包的推断名取公开名: object-name 与 arity 错误消息
;; 都显示公开名; 不用 procedure-rename (CS 上那会多包一层)
(define-syntax-rule (define/public-name (k-id pub-id . formals
                                        ) ; end k-id
                                        body ...
                    ) ; end define/public-name
  (define k-id (let ([pub-id (lambda formals body ...
                             ) ; end lambda
                     ] ; end pub-id
                    ) ; end form
                 pub-id
               ) ; end let
  ) ; end define
) ; end define-syntax-rule

;; 与内核 sek-bound-fail / fallback 的 bound-fail 同一措辞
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

(define/public-name (k-sek sek . xs
                    ) ; end k-sek
  (core-list->sek xs
  ) ; end core-list->sek
) ; end define/public-name

(define k-sek-append
  (let ([sek-append
         (case-lambda
           [() core-sek-empty
           ] ; end clause
           [(s
            ) ; end s
            (unless (core-sek? s
                    ) ; end core-sek?
              (raise-argument-error 'sek-append "sek?" s
              ) ; end raise-argument-error
            ) ; end unless
            s
           ] ; end clause
           [(a b
            ) ; end a
            (core-sek-append2 a b
            ) ; end core-sek-append2
           ] ; end clause
           [(a . rest
            ) ; end a
            (let loop ([r a
                       ] ; end r
                       [rest rest
                       ] ; end rest
                      ) ; end form
              (if (null? rest
                  ) ; end null?
                  r
                  (loop (core-sek-append2 r (car rest
                                            ) ; end car
                        ) ; end core-sek-append2
                    (cdr rest
                    ) ; end cdr
                  ) ; end loop
              ) ; end if
            ) ; end let
           ] ; end clause
         ) ; end case-lambda
        ] ; end sek-append
       ) ; end form
    sek-append
  ) ; end let
) ; end define

;; take/drop 自己做下标检查 (措辞同 treelist-take/drop: 不带 starting/ending 前缀),
;; 不依赖内核 sublist 对越界起点/终点的报法
(define/public-name (k-sek-take sek-take s i
                    ) ; end k-sek-take
  (unless (core-sek? s
          ) ; end core-sek?
    (raise-argument-error 'sek-take "sek?" s
    ) ; end raise-argument-error
  ) ; end unless
  (define n (core-sek-length s
            ) ; end core-sek-length
  ) ; end define
  (unless (and (fixnum? i
               ) ; end fixnum?
               (fx>= i 0
               ) ; end fx>=
               (fx<= i n
               ) ; end fx<=
          ) ; end and
    (bound-fail 'sek-take s n i
    ) ; end bound-fail
  ) ; end unless
  (core-sek-sublist 'sek-take s 0 i
  ) ; end core-sek-sublist
) ; end define/public-name
(define/public-name (k-sek-drop sek-drop s i
                    ) ; end k-sek-drop
  (unless (core-sek? s
          ) ; end core-sek?
    (raise-argument-error 'sek-drop "sek?" s
    ) ; end raise-argument-error
  ) ; end unless
  (define n (core-sek-length s
            ) ; end core-sek-length
  ) ; end define
  (unless (and (fixnum? i
               ) ; end fixnum?
               (fx>= i 0
               ) ; end fx>=
               (fx<= i n
               ) ; end fx<=
          ) ; end and
    (bound-fail 'sek-drop s n i
    ) ; end bound-fail
  ) ; end unless
  (core-sek-sublist 'sek-drop s i n
  ) ; end core-sek-sublist
) ; end define/public-name
(define/public-name (k-sek-sublist sek-sublist s start end
                    ) ; end k-sek-sublist
  (core-sek-sublist 'sek-sublist s start end
  ) ; end core-sek-sublist
) ; end define/public-name

(define/public-name (k-sek-take-right sek-take-right s i
                    ) ; end k-sek-take-right
  (unless (core-sek? s
          ) ; end core-sek?
    (raise-argument-error 'sek-take-right "sek?" s
    ) ; end raise-argument-error
  ) ; end unless
  (define n (core-sek-length s
            ) ; end core-sek-length
  ) ; end define
  (unless (and (fixnum? i
               ) ; end fixnum?
               (fx>= i 0
               ) ; end fx>=
               (fx<= i n
               ) ; end fx<=
          ) ; end and
    (bound-fail 'sek-take-right s n i
    ) ; end bound-fail
  ) ; end unless
  (core-sek-sublist 'sek-take-right s (fx- n i
                                      ) ; end fx-
                    n
  ) ; end core-sek-sublist
) ; end define/public-name

(define/public-name (k-sek-drop-right sek-drop-right s i
                    ) ; end k-sek-drop-right
  (unless (core-sek? s
          ) ; end core-sek?
    (raise-argument-error 'sek-drop-right "sek?" s
    ) ; end raise-argument-error
  ) ; end unless
  (define n (core-sek-length s
            ) ; end core-sek-length
  ) ; end define
  (unless (and (fixnum? i
               ) ; end fixnum?
               (fx>= i 0
               ) ; end fx>=
               (fx<= i n
               ) ; end fx<=
          ) ; end and
    (bound-fail 'sek-drop-right s n i
    ) ; end bound-fail
  ) ; end unless
  (core-sek-sublist 'sek-drop-right s 0 (fx- n i
                                        ) ; end fx-
  ) ; end core-sek-sublist
) ; end define/public-name

(define/public-name (k-sek-map sek-map s proc
                    ) ; end k-sek-map
  (unless (core-sek? s
          ) ; end core-sek?
    (raise-argument-error 'sek-map "sek?" s
    ) ; end raise-argument-error
  ) ; end unless
  (check-proc 'sek-map proc 1
  ) ; end check-proc
  (define e (make-core-mutable-sek
            ) ; end make-core-mutable-sek
  ) ; end define
  (define done? #f
  ) ; end define
  (core-sek-for-each s (lambda (x
                               ) ; end x
                         (define n (core-mutable-sek-length e
                                   ) ; end core-mutable-sek-length
                         ) ; end define
                         (define y (proc x
                                   ) ; end proc
                         ) ; end define
                         (check-not-reentered 'sek-map done? n (core-mutable-sek-length e
                                                               ) ; end core-mutable-sek-length
                         ) ; end check-not-reentered
                         (core-mutable-sek-push-back! e y
                         ) ; end core-mutable-sek-push-back!
                       ) ; end lambda
  ) ; end core-sek-for-each
  (begin0
    (core-mutable-sek-snapshot e
    ) ; end core-mutable-sek-snapshot
    (set! done? #t
    ) ; end set!
  ) ; end begin0
) ; end define/public-name

(define/public-name (k-sek-filter sek-filter s pred
                    ) ; end k-sek-filter
  (unless (core-sek? s
          ) ; end core-sek?
    (raise-argument-error 'sek-filter "sek?" s
    ) ; end raise-argument-error
  ) ; end unless
  (check-proc 'sek-filter pred 1
  ) ; end check-proc
  (define e (make-core-mutable-sek
            ) ; end make-core-mutable-sek
  ) ; end define
  (define done? #f
  ) ; end define
  (core-sek-for-each s (lambda (x
                               ) ; end x
                         (define n (core-mutable-sek-length e
                                   ) ; end core-mutable-sek-length
                         ) ; end define
                         (define keep? (pred x
                                       ) ; end pred
                         ) ; end define
                         (check-not-reentered 'sek-filter done? n (core-mutable-sek-length e
                                                                  ) ; end core-mutable-sek-length
                         ) ; end check-not-reentered
                         (when keep?
                           (core-mutable-sek-push-back! e x
                           ) ; end core-mutable-sek-push-back!
                         ) ; end when
                       ) ; end lambda
  ) ; end core-sek-for-each
  (begin0
    (core-mutable-sek-snapshot e
    ) ; end core-mutable-sek-snapshot
    (set! done? #t
    ) ; end set!
  ) ; end begin0
) ; end define/public-name

;; Re-entering a callback's continuation, while the result is built or
;; after it was returned, would add to the transient that already holds
;; the later elements of the first run; an error, as for `for/pvector`.
;; `n` is the transient's length when the callback was called, so a
;; resumed callback sees a different length (or the finished flag).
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

(define/public-name (k-sek-reverse sek-reverse s
                    ) ; end k-sek-reverse
  (unless (core-sek? s
          ) ; end core-sek?
    (raise-argument-error 'sek-reverse "sek?" s
    ) ; end raise-argument-error
  ) ; end unless
  (define e (make-core-mutable-sek
            ) ; end make-core-mutable-sek
  ) ; end define
  (core-sek-for-each s (lambda (x
                               ) ; end x
                         (core-mutable-sek-push-front! e x
                         ) ; end core-mutable-sek-push-front!
                       ) ; end lambda
  ) ; end core-sek-for-each
  (core-mutable-sek-snapshot e
  ) ; end core-mutable-sek-snapshot
) ; end define/public-name

(define/public-name (k-sek-for-each sek-for-each s proc
                    ) ; end k-sek-for-each
  (unless (core-sek? s
          ) ; end core-sek?
    (raise-argument-error 'sek-for-each "sek?" s
    ) ; end raise-argument-error
  ) ; end unless
  (check-proc 'sek-for-each proc 1
  ) ; end check-proc
  (core-sek-for-each s proc
  ) ; end core-sek-for-each
) ; end define/public-name

(define/public-name (k-sek-fold sek-fold s proc init
                    ) ; end k-sek-fold
  (unless (core-sek? s
          ) ; end core-sek?
    (raise-argument-error 'sek-fold "sek?" s
    ) ; end raise-argument-error
  ) ; end unless
  (check-proc 'sek-fold proc 2
  ) ; end check-proc
  (core-sek-fold s proc init
  ) ; end core-sek-fold
) ; end define/public-name

(define/public-name (k-sek-index-of sek-index-of s x [eql? equal?
                                                     ] ; end eql?
                    ) ; end k-sek-index-of
  (unless (core-sek? s
          ) ; end core-sek?
    (raise-argument-error 'sek-index-of "sek?" s
    ) ; end raise-argument-error
  ) ; end unless
  (check-proc 'sek-index-of eql? 2
  ) ; end check-proc
  (let/ec k
    (core-sek-fold s (lambda (y i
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
    ) ; end core-sek-fold
    #f
  ) ; end let/ec
) ; end define/public-name

(define/public-name (k-sek-member? sek-member? s x [eql? equal?
                                                   ] ; end eql?
                    ) ; end k-sek-member?
  (unless (core-sek? s
          ) ; end core-sek?
    (raise-argument-error 'sek-member? "sek?" s
    ) ; end raise-argument-error
  ) ; end unless
  (check-proc 'sek-member? eql? 2
  ) ; end check-proc
  (and (k-sek-index-of s x eql?
       ) ; end k-sek-index-of
       #t
  ) ; end and
) ; end define/public-name

;; 第一个满足 pred 的元素, 没有则 #f; 按段遍历, 命中即停 (不经续延)
(define/public-name (k-sek-find sek-find s pred
                    ) ; end k-sek-find
  (unless (core-sek? s
          ) ; end core-sek?
    (raise-argument-error 'sek-find "sek?" s
    ) ; end raise-argument-error
  ) ; end unless
  (check-proc 'sek-find pred 1
  ) ; end check-proc
  (let loop ([cur (core-sek-cursor-start s
                  ) ; end core-sek-cursor-start
             ] ; end cur
            ) ; end form
    (define-values (v start end cur*
                   ) ; end v
      (core-sek-cursor-next cur
      ) ; end core-sek-cursor-next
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
) ; end define/public-name

;; 经向量排序: core-sek->vector 返回新向量, 原地排好再建 sek (core-vector->sek 也复制)
(define/public-name (k-sek-sort sek-sort s less-than? #:key [get-key #f
                                                            ] ; end get-key
                                #:cache-keys? [cache-keys? #f
                                              ] ; end cache-keys?
                    ) ; end k-sek-sort
  (unless (core-sek? s
          ) ; end core-sek?
    (raise-argument-error 'sek-sort "sek?" s
    ) ; end raise-argument-error
  ) ; end unless
  (check-sort-arguments 'sek-sort less-than? get-key
  ) ; end check-sort-arguments
  (define vec (core-sek->vector s
              ) ; end core-sek->vector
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
  (core-vector->sek vec
  ) ; end core-vector->sek
) ; end define/public-name

(define/public-name (k-vector->sek vector->sek v
                    ) ; end k-vector->sek
  (unless (vector? v
          ) ; end vector?
    (raise-argument-error 'vector->sek "vector?" v
    ) ; end raise-argument-error
  ) ; end unless
  (core-vector->sek (if (impersonator? v
                        ) ; end impersonator?
                        (plain-copy v
                        ) ; end plain-copy
                        v
                    ) ; end if
  ) ; end core-vector->sek
) ; end define/public-name

(define (plain-copy v
        ) ; end plain-copy
  (define v* (make-vector (vector-length v
                          ) ; end vector-length
                          #f
             ) ; end make-vector
  ) ; end define
  (vector-copy! v* 0 v
  ) ; end vector-copy!
  v*
) ; end define

(define/public-name (k-sequence->sek sequence->sek seq
                    ) ; end k-sequence->sek
  (cond
    [(core-sek? seq
     ) ; end core-sek?
     seq
    ] ; end clause
    [(list? seq
     ) ; end list?
     (core-list->sek seq
     ) ; end core-list->sek
    ] ; end clause
    [(vector? seq
     ) ; end vector?
     (k-vector->sek seq
     ) ; end k-vector->sek
    ] ; end clause
    ;; 快照即可 (O(1), 之后 seq 的写走写时复制); 不必先 copy
    [(core-mutable-sek? seq
     ) ; end core-mutable-sek?
     (core-mutable-sek-snapshot seq
     ) ; end core-mutable-sek-snapshot
    ] ; end clause
    [(sequence? seq
     ) ; end sequence?
     (define e (make-core-mutable-sek
               ) ; end make-core-mutable-sek
     ) ; end define
     ;; the element's index is the transient's length, unless the
     ;; sequence's continuation was re-entered
     (for ([x seq
           ] ; end x
           [i (in-naturals
              ) ; end in-naturals
           ] ; end i
          ) ; end form
       (unless (eqv? i (core-mutable-sek-length e
                       ) ; end core-mutable-sek-length
               ) ; end eqv?
         (raise-arguments-error 'sequence->sek "continuation re-entered while or after building the result"
         ) ; end raise-arguments-error
       ) ; end unless
       (core-mutable-sek-push-back! e x
       ) ; end core-mutable-sek-push-back!
     ) ; end for
     (core-mutable-sek-snapshot e
     ) ; end core-mutable-sek-snapshot
    ] ; end clause
    [else (raise-argument-error 'sequence->sek "sequence?" seq
          ) ; end raise-argument-error
    ] ; end else
  ) ; end cond
) ; end define/public-name

(define/public-name (k-mutable-sek mutable-sek . xs
                    ) ; end k-mutable-sek
  (define e (make-core-mutable-sek
            ) ; end make-core-mutable-sek
  ) ; end define
  (for-each (lambda (x
                    ) ; end x
              (core-mutable-sek-push-back! e x
              ) ; end core-mutable-sek-push-back!
            ) ; end lambda
    xs
  ) ; end for-each
  e
) ; end define/public-name

(define/public-name (k-make-mutable-sek make-mutable-sek n [v #f
                                                           ] ; end v
                    ) ; end k-make-mutable-sek
  (unless (exact-nonnegative-integer? n
          ) ; end exact-nonnegative-integer?
    (raise-argument-error 'make-mutable-sek "exact-nonnegative-integer?" n
    ) ; end raise-argument-error
  ) ; end unless
  (define e (make-core-mutable-sek
            ) ; end make-core-mutable-sek
  ) ; end define
  (let loop ([i 0
             ] ; end i
            ) ; end form
    (when (< i n
          ) ; end <
      (core-mutable-sek-push-back! e v
      ) ; end core-mutable-sek-push-back!
      (loop (add1 i
            ) ; end add1
      ) ; end loop
    ) ; end when
  ) ; end let
  e
) ; end define/public-name

(define/public-name (k-mutable-sek-for-each mutable-sek-for-each e proc
                    ) ; end k-mutable-sek-for-each
  (unless (core-mutable-sek? e
          ) ; end core-mutable-sek?
    (raise-argument-error 'mutable-sek-for-each "mutable-sek?" e
    ) ; end raise-argument-error
  ) ; end unless
  (check-proc 'mutable-sek-for-each proc 1
  ) ; end check-proc
  (core-mutable-sek-for-each e proc
  ) ; end core-mutable-sek-for-each
) ; end define/public-name

(define/public-name (k-mutable-sek-fold mutable-sek-fold e proc init
                    ) ; end k-mutable-sek-fold
  (unless (core-mutable-sek? e
          ) ; end core-mutable-sek?
    (raise-argument-error 'mutable-sek-fold "mutable-sek?" e
    ) ; end raise-argument-error
  ) ; end unless
  (check-proc 'mutable-sek-fold proc 2
  ) ; end check-proc
  (core-mutable-sek-fold e proc init
  ) ; end core-mutable-sek-fold
) ; end define/public-name

(define/public-name (k-list->mutable-sek list->mutable-sek lst
                    ) ; end k-list->mutable-sek
  (unless (list? lst
          ) ; end list?
    (raise-argument-error 'list->mutable-sek "list?" lst
    ) ; end raise-argument-error
  ) ; end unless
  (core-sek->mutable-sek (core-list->sek lst
                         ) ; end core-list->sek
  ) ; end core-sek->mutable-sek
) ; end define/public-name

(define/public-name (k-vector->mutable-sek vector->mutable-sek v
                    ) ; end k-vector->mutable-sek
  (unless (vector? v
          ) ; end vector?
    (raise-argument-error 'vector->mutable-sek "vector?" v
    ) ; end raise-argument-error
  ) ; end unless
  (core-sek->mutable-sek (core-vector->sek (if (impersonator? v
                                               ) ; end impersonator?
                                               (plain-copy v
                                               ) ; end plain-copy
                                               v
                                           ) ; end if
                         ) ; end core-vector->sek
  ) ; end core-sek->mutable-sek
) ; end define/public-name

(define/public-name (k-sequence->mutable-sek sequence->mutable-sek seq
                    ) ; end k-sequence->mutable-sek
  (cond
    [(core-mutable-sek? seq
     ) ; end core-mutable-sek?
     (core-mutable-sek-copy seq
     ) ; end core-mutable-sek-copy
    ] ; end clause
    [(core-sek? seq
     ) ; end core-sek?
     (core-sek->mutable-sek seq
     ) ; end core-sek->mutable-sek
    ] ; end clause
    [(list? seq
     ) ; end list?
     (k-list->mutable-sek seq
     ) ; end k-list->mutable-sek
    ] ; end clause
    [(vector? seq
     ) ; end vector?
     (k-vector->mutable-sek seq
     ) ; end k-vector->mutable-sek
    ] ; end clause
    [(sequence? seq
     ) ; end sequence?
     (define e (make-core-mutable-sek
               ) ; end make-core-mutable-sek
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
       (check-not-reentered 'sequence->mutable-sek done? i (core-mutable-sek-length e
                                                           ) ; end core-mutable-sek-length
       ) ; end check-not-reentered
       (core-mutable-sek-push-back! e x
       ) ; end core-mutable-sek-push-back!
     ) ; end for
     (set! done? #t
     ) ; end set!
     e
    ] ; end clause
    [else (raise-argument-error 'sequence->mutable-sek "sequence?" seq
          ) ; end raise-argument-error
    ] ; end else
  ) ; end cond
) ; end define/public-name

;; 通用 (慢) 序列: make-do-sequence 位置 = (vector v i end cursor)
(define (cursor-sequence cursor next
        ) ; end cursor-sequence
  (make-do-sequence
   (lambda ()
     (define (advance c
             ) ; end advance
       (define-values (v s e c*
                      ) ; end v
         (next c
         ) ; end next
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

(define/public-name (k-in-sek/proc in-sek/proc s
                    ) ; end k-in-sek/proc
  (cursor-sequence (core-sek-cursor-start s
                   ) ; end core-sek-cursor-start
                   core-sek-cursor-next
  ) ; end cursor-sequence
) ; end define/public-name
(define/public-name (k-in-mutable-sek/proc in-mutable-sek/proc e
                    ) ; end k-in-mutable-sek/proc
  (cursor-sequence (core-mutable-sek-cursor-start e
                   ) ; end core-mutable-sek-cursor-start
                   core-sek-cursor-next
  ) ; end cursor-sequence
) ; end define/public-name

;; ---- 内核记录的 struct 属性 ----

(define (k-print name len cursor-start port mode v
        ) ; end k-print
  (case mode
    [(#t #f
     ) ; end t
     (write-string "#<" port
     ) ; end write-string
     (write-string name port
     ) ; end write-string
     (unless (fx= 0 len
             ) ; end fx=
       (write-string ":" port
       ) ; end write-string
     ) ; end unless
    ] ; end clause
    [else (write-string "(" port
          ) ; end write-string
      (write-string name port
      ) ; end write-string
    ] ; end else
  ) ; end case
  (let loop ([cur (cursor-start v
                  ) ; end cursor-start
             ] ; end cur
            ) ; end form
    (define-values (vec s e cur*
                   ) ; end vec
      (core-sek-cursor-next cur
      ) ; end core-sek-cursor-next
    ) ; end define-values
    (when vec
      (let seg ([i s
                ] ; end i
               ) ; end form
        (when (fx< i e
              ) ; end fx<
          (write-string " " port
          ) ; end write-string
          (define x (vector*-ref vec i
                    ) ; end vector*-ref
          ) ; end define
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
          (seg (fx+ i 1
               ) ; end fx+
          ) ; end seg
        ) ; end when
      ) ; end let
      (loop cur*
      ) ; end loop
    ) ; end when
  ) ; end let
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

(define (k-equal? ca cb recur
        ) ; end k-equal?
  (let loop ([ca ca
             ] ; end ca
             [cb cb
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
         (core-sek-cursor-next ca
         ) ; end core-sek-cursor-next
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
            (core-sek-cursor-next cb
            ) ; end core-sek-cursor-next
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
         (core-sek-cursor-next cb
         ) ; end core-sek-cursor-next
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
) ; end define

(define (k-hash fold len v recur
        ) ; end k-hash
  (fold v (lambda (x acc
                  ) ; end x
            (fx+/wraparound (fx*/wraparound acc 31
                            ) ; end fx*/wraparound
                            (recur x
                            ) ; end recur
            ) ; end fx+/wraparound
          ) ; end lambda
        len
  ) ; end fold
) ; end define

(when kernel?
  (core-sek-install-struct-property! prop:custom-print-quotable 'never
  ) ; end core-sek-install-struct-property!
  (core-sek-install-struct-property!
   prop:custom-write
   (lambda (s port mode
           ) ; end s
     (k-print "sek" (core-sek-length s
                    ) ; end core-sek-length
              core-sek-cursor-start port mode s
     ) ; end k-print
   ) ; end lambda
  ) ; end core-sek-install-struct-property!
  (core-sek-install-struct-property!
   prop:equal+hash
   (list (lambda (a b recur
                 ) ; end a
           (and (fx= (core-sek-length a
                     ) ; end core-sek-length
                     (core-sek-length b
                     ) ; end core-sek-length
                ) ; end fx=
                (k-equal? (core-sek-cursor-start a
                          ) ; end core-sek-cursor-start
                          (core-sek-cursor-start b
                          ) ; end core-sek-cursor-start
                          recur
                ) ; end k-equal?
           ) ; end and
         ) ; end lambda
         (lambda (s recur
                 ) ; end s
           (k-hash core-sek-fold (core-sek-length s
                                 ) ; end core-sek-length
                   s recur
           ) ; end k-hash
         ) ; end lambda
         (lambda (s recur
                 ) ; end s
           (core-sek-length s
           ) ; end core-sek-length
         ) ; end lambda
   ) ; end list
  ) ; end core-sek-install-struct-property!
  (core-sek-install-struct-property! prop:sequence k-in-sek/proc
  ) ; end core-sek-install-struct-property!
  (core-sek-install-struct-property!
   prop:stream
   (vector core-sek-empty? core-sek-first core-sek-rest
   ) ; end vector
  ) ; end core-sek-install-struct-property!
  (core-sek-install-struct-property!
   prop:serializable
   (make-serialize-info (lambda (s
                                ) ; end s
                          (vector (core-sek->vector s
                                  ) ; end core-sek->vector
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
  ) ; end core-sek-install-struct-property!
  (core-mutable-sek-install-struct-property! prop:custom-print-quotable 'never
  ) ; end core-mutable-sek-install-struct-property!
  (core-mutable-sek-install-struct-property!
   prop:custom-write
   (lambda (e port mode
           ) ; end e
     (k-print "mutable-sek" (core-mutable-sek-length e
                            ) ; end core-mutable-sek-length
              core-mutable-sek-cursor-start port mode e
     ) ; end k-print
   ) ; end lambda
  ) ; end core-mutable-sek-install-struct-property!
  (core-mutable-sek-install-struct-property!
   prop:equal+hash
   (list (lambda (a b recur
                 ) ; end a
           (and (fx= (core-mutable-sek-length a
                     ) ; end core-mutable-sek-length
                     (core-mutable-sek-length b
                     ) ; end core-mutable-sek-length
                ) ; end fx=
                (k-equal? (core-mutable-sek-cursor-start a
                          ) ; end core-mutable-sek-cursor-start
                          (core-mutable-sek-cursor-start b
                          ) ; end core-mutable-sek-cursor-start
                          recur
                ) ; end k-equal?
           ) ; end and
         ) ; end lambda
         (lambda (e recur
                 ) ; end e
           (k-hash core-mutable-sek-fold (core-mutable-sek-length e
                                         ) ; end core-mutable-sek-length
                   e recur
           ) ; end k-hash
         ) ; end lambda
         (lambda (e recur
                 ) ; end e
           (core-mutable-sek-length e
           ) ; end core-mutable-sek-length
         ) ; end lambda
   ) ; end list
  ) ; end core-mutable-sek-install-struct-property!
  (core-mutable-sek-install-struct-property! prop:sequence k-in-mutable-sek/proc
  ) ; end core-mutable-sek-install-struct-property!
) ; end when

;; ---- 导出绑定 ----

(define-backend
  (sek k-sek
  ) ; end sek
  (sek? core-sek?
  ) ; end sek?
  (empty-sek core-sek-empty
  ) ; end empty-sek
  (sek-empty? core-sek-empty?
  ) ; end sek-empty?
  (sek-length core-sek-length
  ) ; end sek-length
  (sek-ref core-sek-ref
  ) ; end sek-ref
  (sek-set core-sek-set
  ) ; end sek-set
  (sek-first core-sek-first
  ) ; end sek-first
  (sek-last core-sek-last
  ) ; end sek-last
  (sek-rest core-sek-rest
  ) ; end sek-rest
  (sek-push-front core-sek-push-front
  ) ; end sek-push-front
  (sek-push-back core-sek-push-back
  ) ; end sek-push-back
  (sek-pop-front core-sek-pop-front
  ) ; end sek-pop-front
  (sek-pop-back core-sek-pop-back
  ) ; end sek-pop-back
  (sek-append k-sek-append
  ) ; end sek-append
  (sek-split core-sek-split
  ) ; end sek-split
  (sek-take k-sek-take
  ) ; end sek-take
  (sek-drop k-sek-drop
  ) ; end sek-drop
  (sek-sublist k-sek-sublist
  ) ; end sek-sublist
  (sek-take-right k-sek-take-right
  ) ; end sek-take-right
  (sek-drop-right k-sek-drop-right
  ) ; end sek-drop-right
  (sek-insert core-sek-insert
  ) ; end sek-insert
  (sek-delete core-sek-delete
  ) ; end sek-delete
  (sek-map k-sek-map
  ) ; end sek-map
  (sek-for-each k-sek-for-each
  ) ; end sek-for-each
  (sek-fold k-sek-fold
  ) ; end sek-fold
  (sek-filter k-sek-filter
  ) ; end sek-filter
  (sek-reverse k-sek-reverse
  ) ; end sek-reverse
  (sek-member? k-sek-member?
  ) ; end sek-member?
  (sek-index-of k-sek-index-of
  ) ; end sek-index-of
  (sek-find k-sek-find
  ) ; end sek-find
  (sek-sort k-sek-sort
  ) ; end sek-sort
  (list->sek core-list->sek
  ) ; end list->sek
  (sek->list core-sek->list
  ) ; end sek->list
  (vector->sek k-vector->sek
  ) ; end vector->sek
  (sek->vector core-sek->vector
  ) ; end sek->vector
  (sequence->sek k-sequence->sek
  ) ; end sequence->sek
  (sek-cursor-start core-sek-cursor-start
  ) ; end sek-cursor-start
  (sek-cursor-next core-sek-cursor-next
  ) ; end sek-cursor-next
  (in-sek/proc k-in-sek/proc
  ) ; end in-sek/proc
  (sek->mutable-sek core-sek->mutable-sek
  ) ; end sek->mutable-sek
  (mutable-sek-snapshot core-mutable-sek-snapshot
  ) ; end mutable-sek-snapshot
  (mutable-sek-copy core-mutable-sek-copy
  ) ; end mutable-sek-copy
  (mutable-sek k-mutable-sek
  ) ; end mutable-sek
  (mutable-sek? core-mutable-sek?
  ) ; end mutable-sek?
  (make-mutable-sek k-make-mutable-sek
  ) ; end make-mutable-sek
  (mutable-sek-empty? core-mutable-sek-empty?
  ) ; end mutable-sek-empty?
  (mutable-sek-length core-mutable-sek-length
  ) ; end mutable-sek-length
  (mutable-sek-ref core-mutable-sek-ref
  ) ; end mutable-sek-ref
  (mutable-sek-set! core-mutable-sek-set!
  ) ; end mutable-sek-set!
  (mutable-sek-first core-mutable-sek-first
  ) ; end mutable-sek-first
  (mutable-sek-last core-mutable-sek-last
  ) ; end mutable-sek-last
  (mutable-sek-push-front! core-mutable-sek-push-front!
  ) ; end mutable-sek-push-front!
  (mutable-sek-push-back! core-mutable-sek-push-back!
  ) ; end mutable-sek-push-back!
  (mutable-sek-pop-front! core-mutable-sek-pop-front!
  ) ; end mutable-sek-pop-front!
  (mutable-sek-pop-back! core-mutable-sek-pop-back!
  ) ; end mutable-sek-pop-back!
  (mutable-sek-append! core-mutable-sek-append!
  ) ; end mutable-sek-append!
  (mutable-sek-split! core-mutable-sek-split!
  ) ; end mutable-sek-split!
  (mutable-sek-clear! core-mutable-sek-clear!
  ) ; end mutable-sek-clear!
  (mutable-sek-for-each k-mutable-sek-for-each
  ) ; end mutable-sek-for-each
  (mutable-sek-fold k-mutable-sek-fold
  ) ; end mutable-sek-fold
  (list->mutable-sek k-list->mutable-sek
  ) ; end list->mutable-sek
  (mutable-sek->list core-mutable-sek->list
  ) ; end mutable-sek->list
  (vector->mutable-sek k-vector->mutable-sek
  ) ; end vector->mutable-sek
  (mutable-sek->vector core-mutable-sek->vector
  ) ; end mutable-sek->vector
  (sequence->mutable-sek k-sequence->mutable-sek
  ) ; end sequence->mutable-sek
  (mutable-sek-cursor-start core-mutable-sek-cursor-start
  ) ; end mutable-sek-cursor-start
  (in-mutable-sek/proc k-in-mutable-sek/proc
  ) ; end in-mutable-sek/proc
  ;; 测试用的不变量校验 (两个后端都有; fallback 的版本先做 sek?/mutable-sek? 检查)
  (sek-check core-sek-check
  ) ; end sek-check
  (mutable-sek-check core-mutable-sek-check
  ) ; end mutable-sek-check
) ; end define-backend

;; 测试用的不变量校验 (两个后端都有)