#lang racket/base

;; ============================================================
;; semantic/util/unreachable-blocks.rkt - 删掉从入口到不了的块 (纯)
;; ============================================================
;;
;; 内联展开之后、分配之前用 (assembler/util/stages.rkt)。独立复审 r11 F2: 无条件跳转之后的
;; 代码、内联模板里 .return 之后的代码、两臂都 .return 之后的汇合块从入口到不了; 栈帧的数据流
;; (frame-lift.rkt) 只走入口可达的块, 这些块里一旦用到被溢出的值就报 "溢出的值在帧之外用到",
;; 整个文件不出产物。输出阶段 (codegen/util/emit.rkt) 本来就不输出它们。
;;
;; 留下的块 = 从入口块沿 "控制流的后继" 与 "语句按符号引用的本函数标号" 能到的。语句引用的
;; 标号 (symbol-refs.rkt statement-symbol-refs) 含 bl 的目标 (函数内子程序) 和分支的目标,
;; 所以 "被 bl 调用的块" "分支表没有认出的分支的目标" 都留下。只被到不了的块引用的块一并
;; 删掉。删掉的块不输出, 也不报错。
;;
;; 有取地址的标号的函数不删块 (函数信息 'layout-preserving, control-flow.rkt: 标号被数据
;; .quad L、adr / adrp / ldr 字面量一类非分支指令引用): 它的块可以经算出的地址从任何地方进入,
;; 分支表的布局靠块的位置, 全部按源码顺序留着 (复审 r19 G6、G8: 原先把取地址的标号与模块级
;; 数据引用的名字当作根, 表项 Ltab: b La; b Lb 里除第一项之外没有标号, 仍被删)。别的函数的
;; 指令引用本函数的标号在前面的阶段就是错误, 不用在这里当根。

(require racket/pvector
         racket/intmap
         racket/graph
         "../../parser/util/ast.rkt"
         "control-flow.rkt"
         "symbol-refs.rkt")

(provide fn-entry-reachable-keys
         fn-address-taken-reachable-keys
         fn-drop-unreachable-blocks
         cfg-drop-unreachable-blocks)

;; 从 roots (块号的表) 能到的块号: hasheqv 块号 -> #t。refs?: 语句引用的本函数标号也算后继
(define (reachable-keys fn roots refs?)
  (define seen (make-hasheqv))
  (let loop ([work roots])
    (unless (null? work)
      (define k (car work))
      (cond
        [(hash-ref seen k #f) (loop (cdr work))]
        [else
         (hash-set! seen k #t)
         (define block (fn-get-block fn k))
         (define succs
           (for/list ([s (in-list (fn-successors fn k))] #:when s) (bb-id-val s)))
         (define referenced
           (if (and refs? block)
               (for*/list ([st (in-pvector (basic-block-instructions block))]
                           [name (in-list (statement-symbol-refs st))]
                           [id (in-value (fn-get-id fn name))]
                           #:when id)
                 (bb-id-val id))
               '()))
         (loop (append succs referenced (cdr work)))])))
  seen)

;; 只沿控制流的后继、从入口能到的块号 (报错文本用: 栈帧的数据流走的就是这些)
(define (fn-entry-reachable-keys fn)
  (define entry (asm-function-entry fn))
  (if entry (reachable-keys fn (list (bb-id-val entry)) #f) (make-hasheqv)))

;; 从取地址的标号沿控制流的后继能到的块号: 起点是每个取地址的标号的块, 以及紧接其后的
;; 分支表项 (control-flow.rkt fn-address-taken-entry-keys, 与 br 的后继同一个判定)
(define (fn-address-taken-reachable-keys fn)
  (reachable-keys fn (fn-address-taken-entry-keys fn) #f))

;; -> asm-function (没有可删的块时是 fn 本身)
(define (fn-drop-unreachable-blocks fn)
  (define entry (asm-function-entry fn))
  (cond
    [(not entry) fn]
    [(fn-get-info fn 'layout-preserving #f) fn]
    [else
     (define roots (list (bb-id-val entry)))
     (define keep (reachable-keys fn roots #t))
     (define dead
       (for/list ([(k _b) (in-intmap (asm-function-blocks fn))] #:unless (hash-ref keep k #f)) k))
     (cond
       [(null? dead) fn]
       [else
        (define dead? (for/hasheqv ([k (in-list dead)]) (values k #t)))
        (define bbid->vid (asm-function-bbid->vid fn))
        (define-values (g vid->bbid* bbid->vid*)
          (for/fold ([g (asm-function-graph fn)]
                     [v->b (asm-function-vid->bbid fn)]
                     [b->v bbid->vid])
                    ([k (in-list dead)])
            (define vid (intmap-ref bbid->vid k #f))
            (if vid
                (values (graph-remove-vertex* g vid)
                        (intmap-remove v->b (vertex-id-val vid))
                        (intmap-remove b->v k))
                (values g v->b b->v))))
        (struct-copy asm-function fn
                     [graph g]
                     [blocks (for/fold ([m (asm-function-blocks fn)]) ([k (in-list dead)]) (intmap-remove m k))]
                     [id->label (for/fold ([m (asm-function-id->label fn)]) ([k (in-list dead)])
                                  (if (intmap-ref m k #f) (intmap-remove m k) m))]
                     [label->id (for/hasheq ([(name id) (in-hash (asm-function-label->id fn))]
                                             #:unless (hash-ref dead? (bb-id-val id) #f))
                                  (values name id))]
                     [vid->bbid vid->bbid*]
                     [bbid->vid bbid->vid*])])]))

;; cfg 的每个函数删掉到不了的块。-> cfg (没有可删的块时是 cfg 本身)
(define (cfg-drop-unreachable-blocks cfg)
  (for*/fold ([cfg cfg])
             ([i (in-range (cfg-function-count cfg))]
              [fn (in-value (cfg-get-function cfg i))]
              #:when fn)
    (define fn* (fn-drop-unreachable-blocks fn))
    (if (eq? fn* fn)
        cfg
        (struct-copy control-flow-graph cfg
                     [functions (intmap-set (control-flow-graph-functions cfg) (asm-function-id fn) fn*)]))))
