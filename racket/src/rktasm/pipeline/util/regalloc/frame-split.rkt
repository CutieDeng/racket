#lang racket/base

;; ============================================================
;; pipeline/util/regalloc/frame-split.rkt - 建帧之前、拆帧之后的值 (预分配, 纯)
;; ============================================================
;;
;; 溢出槽按 x29 寻址, 只在建帧点 (mov fp, sp 或 .frame) 与拆帧点之间成立。两侧之外的值
;; 不能溢出, 跨过边界的值在边界处复制一份, 边界内外各用各的虚拟寄存器。
;;
;; 建帧点 (评审 2 R-11): 原先建帧点之前的值也可以溢出, 溢出代码按调用方的 x29 寻址,
;; 写进调用方的帧 (.save all; mov x.p, x0; mov x.o, x1; mov fp, sp 段错误)。
;;   - 跨过建帧点的虚拟寄存器在建帧点之后复制一份 (mov v', v), 之后 (入口块的其余部分与
;;     其他块) 改用 v';
;;   - 建帧点之前出现的虚拟寄存器不能溢出。
;; 建帧点按 fn-entry-frame-pointer? 的判定 (重写器用它选按 x29 溢出的策略) 取入口块里第一
;; 条 mov fp, sp 或 .frame。入口块是跳转目标 (有前驱) 时不分割: 建帧点之前的代码会再次执行。
;;
;; 拆帧点: 恢复了 x29 的 load! (.restore all、列表里有 x29/fp) 拆了帧: 之后按 x29 寻址的溢出槽已不在
;; 本函数的帧里, callee-saved 也已换回调用方的值 (评审 2 U-3/R-10: 原先跨 .restore all 的
;; 值分到 x19 返回调用方的 x19; 或者溢出, 重新装载 ldr x16, [x29, #-8] 读调用方的帧)。
;;   - 跨过拆帧点的虚拟寄存器在拆帧点之前复制一份 (mov v', v), 之后改用 v': v' 只活在拆帧点
;;     到使用之间, 放 caller-saved; 原来的 v 只活到拆帧点之前, 照常放 callee-saved 或溢出;
;;   - 拆帧点之后用到的虚拟寄存器 (含 v' 与之后新定义的) 不能溢出: 返回它们的集合, 流水线
;;     溢出代价设为最大, 分配后仍被溢出则报错;
;;   - 值从拆帧点所在的块活出去 (之后的使用在别的块) 报错: 拆帧点之后不再分割。评审 3 R-1:
;;     原先只在拆帧块里拆帧点之后也引用了它时才报, 只在后继块里用的值不报、不进不溢出的集合,
;;     照常溢出, 在后继块里按已换回调用方值的 x29 装载 (exit 139)。
;; 手写尾声弹出帧记录 (ldp x29, x30, [sp], #N) 同样是拆帧点 (评审 3 R-2: 原先只认 .restore, 之后的
;; 值照常溢出, 按调用方的 x29 装载)。

(require racket/list
         racket/match
         racket/pvector
         racket/intmap
         racket/intbits
         "../../../parser/util/ast.rkt"
         "../../../semantic/util/control-flow.rkt"
         "../../../semantic/util/use-def.rkt"
         (only-in "../../../semantic/util/frame-pointer.rkt"
                  fn-entry-frame-pointer? entry-frame-setup-index frame-record-pop?)
         "types.rkt"
         "liveness.rkt"
         "value-width.rkt")

(provide copy-ins
         split-across-setup
         setup-head-vregs
         split-across-teardown
         teardown-tail-vregs)

;; 拆帧点: 恢复 x29 的 load!, 或手写尾声弹出帧记录
(define (teardown-point? st)
  (or (teardown-load? st) (frame-record-pop? st)))

;; 恢复 x29 的 load!
(define (teardown-load? st)
  (and (ast-directive? st) (eq? (ast-directive-kind st) 'load!)
       (let ([args (ast-directive-args st)])
         (and (pair? args)
              (or (eq? (car args) 'all)
                  (and (list? (car args))
                       (for/or ([r (in-list (car args))])
                         ;; 列表按寄存器堆存取, w29 也是恢复 x29
                         (and (ast-reg? r)
                              (or (eq? (ast-reg-id r) 'fp)
                                  (and (memq (ast-reg-kind r) '(x w)) (eqv? (ast-reg-id r) 29)))))))))))

;; 语句里虚拟寄存器的 (类 . 名) 引用: defs uses
(define (vrefs st)
  (define ud (and (ast-ins? st) (extract-use-def st)))
  (define (conv refs)
    (for*/list ([r (in-list refs)]
                [rid (in-value (reg-ref->reg-id r))]
                #:when (reg-id-virtual? rid))
      rid))
  (if ud
      (values (conv (use-def-flat-defs ud)) (conv (use-def-flat-uses ud)))
      (values '() '())))

;; 语句里把虚拟寄存器 (类 class 名 old) 改名为 new
(define (rename-vreg st class old new)
  (define (r* op)
    (match op
      [(? ast-reg?)
       (if (and (eq? (ast-reg-id op) old) (eq? (register-kind-file (ast-reg-kind op)) class))
           (struct-copy ast-reg op [id new])
           op)]
      [(? ast-mem?) (struct-copy ast-mem op [base (r* (ast-mem-base op))] [offset (r* (ast-mem-offset op))])]
      [(? ast-reglist?) (struct-copy ast-reglist op [regs (map r* (ast-reglist-regs op))])]
      [(? ast-form?) (struct-copy ast-form op [pieces (map (lambda (p) (if (ast-reg? p) (r* p) p)) (ast-form-pieces op))])]
      [_ op]))
  (if (ast-ins? st)
      (struct-copy ast-ins st [operands (map r* (ast-ins-operands st))])
      st))

;; 复制一个虚拟寄存器: mov v', v (GPR x; FPR 按宽度 v.16b 或 z.d; 谓词 p.b)
(define (copy-ins class width new old loc)
  (define (reg kind id el) (ast-reg kind id #f #f el #f no-srcloc))
  (case class
    [(gpr) (ast-ins 'mov #f (list (reg 'x new #f) (reg 'x old #f)) loc)]
    [(fpr) (if (eq? width 'vl)
               (ast-ins 'mov #f (list (reg 'z new 'd) (reg 'z old 'd)) loc)
               (ast-ins 'mov #f (list (reg 'v new '16b) (reg 'v old '16b)) loc))]
    [(predicate) (ast-ins 'mov #f (list (reg 'p new 'b) (reg 'p old 'b)) loc)]
    [else (error 'split-across-teardown "不认识的寄存器类: ~a" class)]))

(define (split-across-teardown fn)
  (define liveness (analyze-liveness fn))
  (define widths (fn-fpr-value-widths fn))
  (define counter 0)
  (define new-blocks
    (for/fold ([blocks (asm-function-blocks fn)])
              ([kv (in-intmap-pairs (asm-function-blocks fn))])
      (define block (cdr kv))
      (define instrs (pvector->list (basic-block-instructions block)))
      (define k (index-where instrs teardown-point?))
      (cond
        [(not k) blocks]
        [else
         (define before (take instrs k))
         (define td (list-ref instrs k))
         (define after (drop instrs (add1 k)))
         ;; 拆帧点之后先用后定义 (或只用) 的虚拟寄存器 = 跨过拆帧点活着的
         (define-values (live-in-after _defined)
           (for/fold ([live '()] [defined '()]) ([st (in-list after)])
             (define-values (ds us) (vrefs st))
             (values (append live (for/list ([u (in-list us)]
                                             #:unless (member u defined)
                                             #:unless (member u live))
                                    u))
                     (append defined ds))))
         ;; 活出本块的报错
         (define out-idx (get-live-out liveness (basic-block-id block)))
         (define index-reg (fn-liveness-index-reg liveness))
         (for ([i (in-intbits out-idx)])
           (define r (pvector-ref index-reg i))
           (when (reg-id-virtual? r)
             (error 'split-across-teardown
                    "函数 ~a: 虚拟寄存器 ~a 在拆帧 (.restore 恢复 x29) 之后活出了基本块; 拆帧之后的值须在同一块里用完"
                    (asm-function-name fn) (reg-id-id r))))
         (define-values (copies after*)
           (for/fold ([copies '()] [after after]) ([r (in-list live-in-after)])
             (set! counter (add1 counter))
             (define new (string->symbol (format "~a$td~a" (reg-id-id r) counter)))
             (values (cons (copy-ins (reg-id-class r) (hash-ref widths (reg-id-id r) #f) new (reg-id-id r)
                                     (ast-srcloc td))
                           copies)
                     (map (lambda (st) (rename-vreg st (reg-id-class r) (reg-id-id r) new)) after))))
         (intmap-set blocks (car kv)
                     (struct-copy basic-block block
                                  [instructions (list->pvector (append before (reverse copies) (list td) after*))]))])))
  (struct-copy asm-function fn [blocks new-blocks]))

;; 拆帧点之后出现的虚拟寄存器 (不能溢出)
(define (teardown-tail-vregs fn)
  (for*/fold ([acc '()] #:result (remove-duplicates acc))
             ([kv (in-intmap-pairs (asm-function-blocks fn))])
    (define instrs (pvector->list (basic-block-instructions (cdr kv))))
    (define k (index-where instrs teardown-point?))
    (if k
        (for/fold ([acc acc]) ([st (in-list (drop instrs (add1 k)))])
          (define-values (ds us) (vrefs st))
          (append ds us acc))
        acc)))

;; ------------------------------------------------------------
;; 建帧点
;; ------------------------------------------------------------

;; 入口块里建帧点的下标 (frame-pointer.rkt entry-frame-setup-index); 不按 x29 溢出
;; (fn-entry-frame-pointer? 不成立) 或入口块有前驱时 #f
(define (setup-index fn)
  (define entry (fn-entry-block fn))
  (and entry
       (fn-entry-frame-pointer? fn)
       (null? (fn-predecessors fn (basic-block-id entry)))
       (entry-frame-setup-index fn)))

(define (split-across-setup fn)
  (define k (setup-index fn))
  (cond
    [(not k) fn]
    [else
     (define entry (fn-entry-block fn))
     (define entry-key (bb-id-val (basic-block-id entry)))
     (define instrs (pvector->list (basic-block-instructions entry)))
     (define before (take instrs k))
     (define setup (list-ref instrs k))
     (define after (drop instrs (add1 k)))
     (define before-vregs
       (remove-duplicates
        (for*/list ([st (in-list before)]
                    [r (in-list (let-values ([(ds us) (vrefs st)]) (append ds us)))])
          r)))
     ;; 建帧点之后活着的虚拟寄存器: 入口块活出的, 按入口块其余部分向后推
     (define liveness (analyze-liveness fn))
     (define index-reg (fn-liveness-index-reg liveness))
     (define live-out
       (for*/list ([i (in-intbits (get-live-out liveness (basic-block-id entry)))]
                   [r (in-value (pvector-ref index-reg i))]
                   #:when (reg-id-virtual? r))
         r))
     (define live-after-setup
       (for/fold ([live live-out]) ([st (in-list (reverse after))])
         (define-values (ds us) (vrefs st))
         (remove-duplicates (append us (remove* ds live)))))
     (define crossing (filter (lambda (r) (member r live-after-setup)) before-vregs))
     (cond
       [(null? crossing) fn]
       [else
        (define widths (fn-fpr-value-widths fn))
        (define renames
          (for/list ([r (in-list crossing)] [n (in-naturals 1)])
            (cons r (string->symbol (format "~a$fs~a" (reg-id-id r) n)))))
        (define (rename-all st)
          (for/fold ([st st]) ([rn (in-list renames)])
            (rename-vreg st (reg-id-class (car rn)) (reg-id-id (car rn)) (cdr rn))))
        (define copies
          (for/list ([rn (in-list renames)])
            (copy-ins (reg-id-class (car rn)) (hash-ref widths (reg-id-id (car rn)) #f)
                      (cdr rn) (reg-id-id (car rn)) (ast-srcloc setup))))
        (define new-blocks
          (for/fold ([blocks (asm-function-blocks fn)])
                    ([kv (in-intmap-pairs (asm-function-blocks fn))])
            (define block (cdr kv))
            (define new-instrs
              (if (equal? (car kv) entry-key)
                  (append before (list setup) copies (map rename-all after))
                  (map rename-all (pvector->list (basic-block-instructions block)))))
            (intmap-set blocks (car kv)
                        (struct-copy basic-block block [instructions (list->pvector new-instrs)]))))
        (struct-copy asm-function fn [blocks new-blocks])])]))

;; 建帧点之前出现的虚拟寄存器 (不能溢出)
(define (setup-head-vregs fn)
  (define k (setup-index fn))
  (if k
      (remove-duplicates
       (for*/list ([st (in-list (take (pvector->list (basic-block-instructions (fn-entry-block fn))) k))]
                   [r (in-list (let-values ([(ds us) (vrefs st)]) (append ds us)))])
         r))
      '()))
