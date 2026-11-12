#lang racket/base

;; codegen/util/debug-reg-map.rkt - 虚拟寄存器映射的调试信息 (纯)
;;
;; - 共用助手: 寄存器名、编译器内部虚拟寄存器 (__asmp_*) 的判定、空分配记录的判定;
;;   codegen/component/emit.rkt (DWARF 变量) 与下面的映射注释共用这一份
;; - --debug-reg-map 的注释块: 每个函数的分配 / 合并 / 溢出, 按分配迭代分段

(require "../../semantic/util/control-flow.rkt"
         (only-in "../../parser/util/ast.rkt" synthetic-name? derived-reg-name?)
         "../../pipeline/util/pipeline.rkt"
         "../../pipeline/util/regalloc/types.rkt"
         "../../pipeline/util/regalloc/allocator.rkt"
         "../../pipeline/util/regalloc/interference.rkt"
         "../../pipeline/util/regalloc/abi.rkt"
         racket/list
         racket/string
         racket/format
         racket/pvector)

(provide debug-reg-id->name
         debug-internal-reg-id?
         debug-alloc-record-empty?
         format-debug-reg-map/result)

;; reg-id 的宽度恒为类的规范宽度 (types.rkt canonical-width: gpr 64、fpr 128、谓词 16), 名字只看类;
;; 按视图的名字在 'views 里 (pipeline/util/pipeline.rkt)。名字取 types.rkt 的 format-reg-id (x/v/p)。
;; 评审 3 S-7(a): 原先按类 × 宽度另写一张前缀表 (8/16/32 位的分支走不到, FPR 名写 q, 与
;; format-reg-id 的 v 两套)
(define (debug-reg-id->name r)
  (format-reg-id r))

;; 编译器生成的虚拟寄存器 (合成名 __asmp_*) 与分配器的派生副本 (x.t$sv 一类) 不出现在调试信息里
;; (评审 3 S-7(d): 原先只认 __asmp_ 前缀, -g 输出名为 x.t$sv 的 DWARF 变量)
(define (debug-internal-reg-id? r)
  (and (reg-id-virtual? r)
       (or (synthetic-name? (reg-id-id r)) (derived-reg-name? (reg-id-id r)))))

;; 没有分配、合并与溢出的记录
(define (debug-alloc-record-empty? record)
  (define alloc (hash-ref record 'allocation #f))
  (or (not alloc)
      (and (reg-om-empty? (alloc-result-assignment alloc))
           (reg-om-empty? (alloc-result-coalesced alloc))
           (= (pvector-length (alloc-result-spilled alloc)) 0))))

;; ============================================================
;; --debug-reg-map 注释块
;; ============================================================

;; reg 的类配物理编号 id
(define (debug-phys-reg->string reg id)
  (debug-reg-id->name (reg-id (reg-id-class reg) (reg-id-width reg) id #f)))

(define (debug-allocation-target->string abi reg color)
  (define class (reg-id-class reg))
  (define phys (abi-color->reg abi class color))
  (cond
    [phys (debug-phys-reg->string reg phys)]
    [(exact-nonnegative-integer? color) (format "color#~a" color)]
    [else (~a color)]))

(define (debug-view-names record reg)
  (for/list ([view (in-list (hash-ref record 'views '()))]
             #:when (equal? (hash-ref view 'reg #f) reg))
    (hash-ref view 'name)))

(define (debug-display-names record reg)
  (if (debug-internal-reg-id? reg)
      '()
      (let ([names (debug-view-names record reg)])
        (if (null? names)
            (list (debug-reg-id->name reg))
            names))))

(define (debug-virtual-assignment-lines record alloc abi)
  (append*
   (for/list ([kv (in-reg-om (alloc-result-assignment alloc))]
              #:when (and (reg-id-virtual? (car kv))
                          (not (debug-internal-reg-id? (car kv)))))
     (define reg (car kv))
     (define color (cdr kv))
     (for/list ([name (in-list (debug-display-names record reg))])
       (format "~a -> ~a"
               name
               (debug-view-target name abi reg color))))))

;; 分配的去向按视图的写法 (d.t -> d0、z.zz -> z0、w.n -> w0): 映射保留源码视图 (评审 3 F-22:
;; 原先按寄存器的类与宽度写, FPR 的 d、z 视图都写成 q0)
(define (debug-view-target name abi reg color)
  (define phys (abi-color->reg abi (reg-id-class reg) color))
  (define m (regexp-match #px"^([a-z]+)\\." name))
  (if (and phys m)
      (format "~a~a" (cadr m) phys)
      (debug-allocation-target->string abi reg color)))

(define (debug-coalesced-lines record alloc)
  (append*
   (for/list ([kv (in-reg-om (alloc-result-coalesced alloc))]
              #:when (and (reg-id-virtual? (car kv))
                          (not (debug-internal-reg-id? (car kv)))
                          (not (debug-internal-reg-id? (cdr kv)))))
     (for/list ([name (in-list (debug-display-names record (car kv)))])
       (format "~a -> ~a"
               name
               (debug-reg-id->name (cdr kv)))))))

(define (debug-spilled-lines record alloc)
  (append*
   (for/list ([reg (in-pvector (alloc-result-spilled alloc))]
              #:when (and (reg-id-virtual? reg)
                          (not (debug-internal-reg-id? reg))))
     (debug-display-names record reg))))

;; 分配器按迭代记下的记录 (fn 信息 'debug-reg-maps); 没有时用结果本身
(define (debug-reg-map-records result)
  (define fn (pipeline-result-function result))
  (define stored-records (fn-get-info fn 'debug-reg-maps #f))
  (define records
    (if (and stored-records (pair? stored-records))
        stored-records
        (list (hash 'iteration (pipeline-result-iterations result)
                    'allocation (pipeline-result-allocation result)
                    'effective-abi (multi-class-ig-effective-abi
                                    (pipeline-result-interference result))))))
  (define non-empty-records
    (filter (lambda (record) (not (debug-alloc-record-empty? record)))
            records))
  (if (null? non-empty-records) records non-empty-records))

(define (comment-block comment-prefix title lines)
  (define prefix (format "~a " comment-prefix))
  (string-join
   (cons (format "~a~a" prefix title)
         (if (null? lines)
             (list (format "~a  (none)" prefix))
             (for/list ([line (in-list lines)])
               (format "~a  ~a" prefix line))))
   "\n"))

;; result: pipeline-result; comment-prefix: 输出语法的注释符
(define (format-debug-reg-map/result result comment-prefix)
  (define fn (pipeline-result-function result))
  (define records (debug-reg-map-records result))
  (define (format-record record)
    (define alloc (hash-ref record 'allocation))
    (define abi (hash-ref record 'effective-abi))
    (define iter (hash-ref record 'iteration #f))
    (define allocated (debug-virtual-assignment-lines record alloc abi))
    (define coalesced (debug-coalesced-lines record alloc))
    (define spilled (debug-spilled-lines record alloc))
    (string-join
     (append
      (if iter
          (list (format "~a iteration ~a:" comment-prefix iter))
          '())
      (list
       (comment-block comment-prefix "allocated:" allocated)
       (comment-block comment-prefix "coalesced:" coalesced)
       (comment-block comment-prefix "spilled:" spilled)))
     "\n"))
  (string-join
   (append
    (list (format "~a asmp debug reg map: ~a"
                  comment-prefix
                  (asm-function-name fn)))
    (for/list ([record (in-list records)])
      (format-record record))
    (list (format "~a end asmp debug reg map" comment-prefix)))
   "\n"))
