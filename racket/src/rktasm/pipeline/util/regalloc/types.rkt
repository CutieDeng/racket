#lang racket

;; 由 pipeline/component/regalloc/types.rkt 拆出的纯定义 (docs/design-structure.md P2b);
;; 组件 require 本文件并再导出

(require "../../../semantic/util/use-def.rkt"
         (only-in "../../../parser/util/ast.rkt" ast-reg-kind ast-reg-id register-kind-file register-file-prefix)
         racket/omap)

(provide (struct-out reg-id)
         (struct-out reg-group)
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
         canonical-width
         format-phys-reg
         format-reg-id
         reg-id-compare
         reg-group-compare
         reg<?
         reg-group-member-at
         reg-group-has-virtual?
         reg-ref->reg-id
         ast-reg->reg-id
         reg-id-physical?
         reg-id-gpr?
         reg-id-fpr?
         make-gpr
         make-fpr
         make-virtual-gpr
         make-virtual-fpr)


;; ============================================================
;; 数据结构
;; ============================================================

;; 统一寄存器标识
;; class: 'gpr | 'fpr | 'predicate
;; id: number (物理) | symbol (虚拟)
;; virtual?: boolean
;;
;; 注意: 同一物理寄存器的不同视图 (如 d0, s0, v0.4s) 归一化为同一个 reg-id
;; width 字段保留但不参与身份比较，仅用于调试/格式化
(struct reg-id (class width id virtual?) #:transparent)

;; 寄存器组 - 必须连续分配的寄存器序列
;; id: symbol - 组的唯一标识
;; members: (listof reg-id) - 成员寄存器（按顺序）
;; class: 'gpr | 'fpr - 寄存器类
;; alignment: integer - 对齐要求（1=无要求，2=偶数起始，4=4对齐...）
(struct reg-group (id members class alignment) #:transparent)

;; 每类寄存器的规范 width（用于归一化）
(define (canonical-width class)
  (case class
    [(gpr) 64]
    [(fpr) 128]
    [(predicate) 16]
    [else 64]))

;; 诊断与转储里的寄存器名: 物理 x3、虚拟 x.name; 前缀只看寄存器堆 (x v p, 见 ast.rkt
;; register-file-prefix)。原先分配、干涉、活跃、重写、ABI 推断、性能报告各写一份, 重写器的
;; 不认谓词 (打印 "?"), ABI 推断的谓词类叫 'pred (评审 2 S-7)
(define (format-phys-reg class id)
  (format "~a~a" (register-file-prefix class) id))

(define (format-reg-id r)
  (if (reg-id-virtual? r)
      (format "~a.~a" (register-file-prefix (reg-id-class r)) (reg-id-id r))
      (format-phys-reg (reg-id-class r) (reg-id-id r))))

;; ============================================================
;; 比较器
;; ============================================================

;; 本地三态比较基元 (原 vendor comparator 语义)
(define (integer-compare a b)
  (cond [(< a b) '<]
        [(= a b) '=]
        [else '>]))

(define (symbol-compare a b)
  (let ([sa (symbol->string a)] [sb (symbol->string b)])
    (cond [(string<? sa sb) '<]
          [(string=? sa sb) '=]
          [else '>])))

(define (reg-class->int c)
  (case c
    [(gpr) 0]
    [(fpr) 1]
    [(predicate) 2]
    [else 3]))

;; 比较时忽略 width，只比较 class + virtual? + id
(define (reg-id-compare a b)
  (define (class->int c) (reg-class->int c))

  (define class-cmp (integer-compare (class->int (reg-id-class a))
                                      (class->int (reg-id-class b))))
  (if (not (eq? class-cmp '=))
      class-cmp
      (let ([virt-cmp (integer-compare (if (reg-id-virtual? a) 1 0)
                                        (if (reg-id-virtual? b) 1 0))])
        (if (not (eq? virt-cmp '=))
            virt-cmp
            (cond
              [(and (number? (reg-id-id a)) (number? (reg-id-id b)))
               (integer-compare (reg-id-id a) (reg-id-id b))]
              [(and (symbol? (reg-id-id a)) (symbol? (reg-id-id b)))
               (symbol-compare (reg-id-id a) (reg-id-id b))]
              [(number? (reg-id-id a)) '<]
              [else '>])))))

;; 寄存器组比较器
(define (reg-group-compare a b)
  (symbol-compare (reg-group-id a) (reg-group-id b)))

;; reg-id 严格小于谓词 — 语义与 reg-id-compare 的 '< 分支逐位一致
;; (class→int 字典序, 再 virtual? (物理<虚拟), 再 id: 数值/符号名,
;;  数值 id < 符号 id)
(define (reg<? a b)
  (define ca (reg-class->int (reg-id-class a)))
  (define cb (reg-class->int (reg-id-class b)))
  (cond
    [(< ca cb) #t]
    [(> ca cb) #f]
    [else
     (define va (if (reg-id-virtual? a) 1 0))
     (define vb (if (reg-id-virtual? b) 1 0))
     (cond
       [(< va vb) #t]
       [(> va vb) #f]
       [else
        (define ia (reg-id-id a))
        (define ib (reg-id-id b))
        (cond
          [(and (number? ia) (number? ib)) (< ia ib)]
          [(and (symbol? ia) (symbol? ib))
           (string<? (symbol->string ia) (symbol->string ib))]
          [(number? ia) #t]
          [else #f])])]))

;; 获取组中第 i 个成员
(define (reg-group-member-at group i)
  (list-ref (reg-group-members group) i))

;; 组中是否有虚拟寄存器
(define (reg-group-has-virtual? group)
  (for/or ([m (in-list (reg-group-members group))])
    (reg-id-virtual? m)))

;; ============================================================
;; 从 use-def 的 reg-ref 转换
;; ============================================================

;; 将 reg-ref / ast-reg 转换为归一化的 reg-id (两者共用这一份; 原先 interference、
;; remat-split、schedule、rewriter 各写一份)
;; 同一物理寄存器的不同视图 (x0/w0, v0/d0/s0/h0/b0/z0) 得到相同的 reg-id
(define (kind+id->reg-id kind id)
  (define class (register-kind-file kind))
  ;; sp 和 zr 是特殊符号，不是虚拟寄存器
  (define virtual? (and (symbol? id)
                        (not (memq id '(sp zr)))))
  (define actual-id
    (cond
      [(eq? id 'sp) 31]
      [(eq? id 'zr) 31]
      [else id]))
  ;; 使用规范 width，忽略实际视图的 width
  (reg-id class (canonical-width class) actual-id virtual?))

(define (reg-ref->reg-id ref)
  (kind+id->reg-id (reg-ref-kind ref) (reg-ref-id ref)))

(define (ast-reg->reg-id r)
  (kind+id->reg-id (ast-reg-kind r) (ast-reg-id r)))

;; ============================================================
;; 查询函数
;; ============================================================

(define (reg-id-physical? r)
  (not (reg-id-virtual? r)))

(define (reg-id-gpr? r)
  (eq? (reg-id-class r) 'gpr))

(define (reg-id-fpr? r)
  (eq? (reg-id-class r) 'fpr))

;; ============================================================
;; 构造辅助函数
;; ============================================================

(define (make-gpr id)
  (reg-id 'gpr (canonical-width 'gpr) id #f))

(define (make-fpr id)
  (reg-id 'fpr (canonical-width 'fpr) id #f))

(define (make-virtual-gpr name)
  (reg-id 'gpr (canonical-width 'gpr) name #t))

(define (make-virtual-fpr name)
  (reg-id 'fpr (canonical-width 'fpr) name #t))

;; reg-id 键宏单态化有序映射实例
(define-omap reg-om #:key-compare reg-id-compare)

;; ------------------------------------------------------------
;; 接口 (docs/design-structure.md §5): pipeline/component/regalloc/types.rkt 的实现由 driver/wiring.rkt 装上
;; ------------------------------------------------------------
(provide (struct-out pipeline-types-impl)
         current-pipeline-types-impl
         make-reg-group)
(struct pipeline-types-impl (make-reg-group))
(define current-pipeline-types-impl (make-parameter #f))
(define (pipeline-types-impl-of who)
  (or (current-pipeline-types-impl)
      (error who "no implementation installed for ~a (require driver/wiring.rkt)"
             "pipeline/component/regalloc/types.rkt")))
;; 带关键字的转发: 签名与实现相同 (没给的关键字不传, 缺省值只在实现里); 原先
;; make-keyword-procedure + keyword-apply 收任意参数, 每次调用多一层 (评审 1 R4-6)
(define absent (string->uninterned-symbol "absent"))
(define (make-reg-group members #:alignment [alignment absent])
  (define f (pipeline-types-impl-make-reg-group (pipeline-types-impl-of 'make-reg-group)))
  (if (eq? alignment absent) (f members) (f members #:alignment alignment)))
