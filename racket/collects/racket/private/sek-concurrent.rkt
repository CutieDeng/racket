#lang racket/base

;; racket/private/sek-concurrent — 计算层: 并发误用检测
;;
;; 多个线程 (包括绿色线程: Racket 线程在过程调用处切换) 无同步地修改同一个
;; mutable-sek 时, 一个操作可能读到来自不同更新的字段: 一次更新的 head、另一次
;; 更新的 size、被 pop 清成 #f 的槽。纯 Racket 实现为了速度用 unsafe 访问, 这样的
;; 读会越出对象。本模块提供带检查的访问: 向量下标对照实际长度, 记录字段访问先查
;; 类型; 检查失败抛 exn:fail:contract "concurrent modification detected"。
;; 不加锁; 竞争中操作的结果未定义, 但不破坏内存。消息与内核 rumble/sek.ss 一致。

(require racket/unsafe/ops
) ; end require

(provide concurrent-modification
         checked-vref checked-vset! checked-vset/copy checked-make-vector
         checked-field-ref checked-field-set! checked-field-cas!
) ; end provide

(define (concurrent-modification
        ) ; end concurrent-modification
  (raise-arguments-error 'mutable-sek
                         "concurrent modification detected;\n the sequence was changed by another thread without synchronization"
  ) ; end raise-arguments-error
) ; end define

;; 长度来自尺寸或权重的向量: 竞争之后它们可能为负
(define (checked-make-vector n
        ) ; end checked-make-vector
  (if (and (fixnum? n
           ) ; end fixnum?
           (unsafe-fx>= n 0
           ) ; end unsafe-fx>=
      ) ; end and
      (make-vector n #f
      ) ; end make-vector
      (concurrent-modification
      ) ; end concurrent-modification
  ) ; end if
) ; end define

;; v 必须是向量, i 必须是 fixnum (调用方的值都来自只放这两种值的字段)
(define-syntax-rule (checked-vref v i
                    ) ; end checked-vref
  (let ([v* v
        ] ; end v*
        [i* i
        ] ; end i*
       ) ; end let args
    (if (and (unsafe-fx>= i* 0
             ) ; end unsafe-fx>=
             (unsafe-fx< i* (unsafe-vector*-length v*
                            ) ; end unsafe-vector*-length
             ) ; end unsafe-fx<
        ) ; end and
        (unsafe-vector*-ref v* i*
        ) ; end unsafe-vector*-ref
        (concurrent-modification
        ) ; end concurrent-modification
    ) ; end if
  ) ; end let
) ; end define-syntax-rule

(define-syntax-rule (checked-vset! v i x
                    ) ; end checked-vset!
  (let ([v* v
        ] ; end v*
        [i* i
        ] ; end i*
       ) ; end let args
    (if (and (unsafe-fx>= i* 0
             ) ; end unsafe-fx>=
             (unsafe-fx< i* (unsafe-vector*-length v*
                            ) ; end unsafe-vector*-length
             ) ; end unsafe-fx<
        ) ; end and
        (unsafe-vector*-set! v* i* x
        ) ; end unsafe-vector*-set!
        (concurrent-modification
        ) ; end concurrent-modification
    ) ; end if
  ) ; end let
) ; end define-syntax-rule

(define-syntax-rule (checked-vset/copy v i x
                    ) ; end checked-vset/copy
  (let ([v* v
        ] ; end v*
        [i* i
        ] ; end i*
       ) ; end let args
    (if (and (unsafe-fx>= i* 0
             ) ; end unsafe-fx>=
             (unsafe-fx< i* (unsafe-vector*-length v*
                            ) ; end unsafe-vector*-length
             ) ; end unsafe-fx<
        ) ; end and
        (unsafe-vector*-set/copy v* i* x
        ) ; end unsafe-vector*-set/copy
        (concurrent-modification
        ) ; end concurrent-modification
    ) ; end if
  ) ; end let
) ; end define-syntax-rule

;; pred? 是 #:authentic #:sealed 结构的谓词, k 是字段序号
(define-syntax-rule (checked-field-ref pred? x k
                    ) ; end checked-field-ref
  (let ([x* x
        ] ; end x*
       ) ; end let args
    (if (pred? x*
        ) ; end pred?
        (unsafe-struct*-ref x* k
        ) ; end unsafe-struct*-ref
        (concurrent-modification
        ) ; end concurrent-modification
    ) ; end if
  ) ; end let
) ; end define-syntax-rule

(define-syntax-rule (checked-field-set! pred? x k v
                    ) ; end checked-field-set!
  (let ([x* x
        ] ; end x*
       ) ; end let args
    (if (pred? x*
        ) ; end pred?
        (unsafe-struct*-set! x* k v
        ) ; end unsafe-struct*-set!
        (concurrent-modification
        ) ; end concurrent-modification
    ) ; end if
  ) ; end let
) ; end define-syntax-rule

(define-syntax-rule (checked-field-cas! pred? x k old new
                    ) ; end checked-field-cas!
  (let ([x* x
        ] ; end x*
       ) ; end let args
    (if (pred? x*
        ) ; end pred?
        (unsafe-struct*-cas! x* k old new
        ) ; end unsafe-struct*-cas!
        (concurrent-modification
        ) ; end concurrent-modification
    ) ; end if
  ) ; end let
) ; end define-syntax-rule
