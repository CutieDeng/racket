#lang racket

(require "../../util/regalloc/types.rkt")   ; 纯定义 (P2b)

;; ============================================================
;; pipeline/component/regalloc/types.rkt - 寄存器分配类型定义
;; ============================================================
;;
;; 统一的寄存器标识类型，用于整个寄存器分配流程

(require "../../../semantic/util/use-def.rkt")

(provide
  ;; 数据结构
  (struct-out reg-id)
  (struct-out reg-group)

  ;; 比较器
  reg-id-compare
  reg-group-compare
  reg<?

  ;; reg-id 键单态化有序映射 (racket/omap 实例, 替代 vendor ordered-map)
  reg-om-empty
  reg-om-empty?
  reg-om?
  reg-om-count
  reg-om-set
  reg-om-ref
  reg-om-has-key?
  reg-om-delete
  reg-om-min
  reg-om->pairs
  in-reg-om

  ;; 转换
  reg-ref->reg-id

  ;; 查询
  reg-id-virtual?
  reg-id-physical?
  reg-id-gpr?
  reg-id-fpr?
  canonical-width

  ;; 寄存器组
  make-reg-group
  reg-group-member-at
  reg-group-has-virtual?

  ;; 构造辅助
  make-gpr
  make-fpr
  make-virtual-gpr
  make-virtual-fpr)


;; ============================================================
;; 寄存器组辅助函数
;; ============================================================

;; 创建寄存器组
;; 自动生成组 ID，推断 class
(define group-counter 0)

(define (make-reg-group members #:alignment [alignment 1])
  (when (null? members)
    (error 'make-reg-group "寄存器组不能为空"))
  (set! group-counter (add1 group-counter))
  (define id (string->symbol (format "group~a" group-counter)))
  (define class (reg-id-class (car members)))
  ;; 验证所有成员是同一 class
  (for ([m (in-list members)])
    (unless (eq? (reg-id-class m) class)
      (error 'make-reg-group "寄存器组成员必须是同一类: ~a vs ~a" class (reg-id-class m))))
  (reg-group id members class alignment))

;; 接口的实现 (docs/design-structure.md §5; driver/wiring.rkt 装上)
(provide pipeline-types-implementation)
(define pipeline-types-implementation
  (pipeline-types-impl make-reg-group))
