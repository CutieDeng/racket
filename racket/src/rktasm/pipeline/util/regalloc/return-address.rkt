#lang racket/base

;; ============================================================
;; pipeline/util/regalloc/return-address.rkt - 返回时 x30 是不是调用方的返回地址 (纯)
;; ============================================================
;;
;; 调用 (bl、blr 一族) 把 x30 改成调用之后的地址。函数没有保存 x30 就返回时, ret 跳回那条调用
;; 之后, 再走到同一条 ret, 不停地循环。原先 .call 放在没有 .save 的函数里照常汇编、不报。
;;
;; 沿控制流图从入口向前算: 每一点上 x30、以及 .save 存下的 x30, 在某条路径上是不是已被调用改写。
;;   调用              x30 已改写
;;   .save (含 x30)    存下的 := x30 的状态 (调用之后才 .save, 存的不是返回地址)
;;   .restore (含 x30) x30 := 存下的状态
;;   写 x30 而不读它   x30 是新值 (手写的 ldp x29, x30, [sp], #16、mov x30, x9), 按已恢复算
;;   又读又写 (autiasp 一类) 不变
;; 查的是把 x30 交回去的指令: 用 x30 的返回、br x30、尾调用 (被调方以 x30 返回), 与标号起头的
;; 函数的末尾 (落入下一个函数)。到不了的代码, brk、udf 与不返回的调用之后的代码不查。
;; 函数内子程序从它的标号另算一遍: 进入时 x30 是它的返回地址。bl 到的本函数标号与取了地址的标号
;; (可以经 blr 进入; 含跳转表里紧接其后的表项) 都算; 后者即使是跳转表的一项, 进入之后又调用而不保存就返回同样是错的。
;; 没有覆盖 (docs/abi-contract.md 第 3 节): 调用之后才用手写的指令存或复制 x30、再写回来或经它
;; 返回的, 按已恢复算。bl 到本函数里不返回的子程序, 其后的代码照算。
;;
;; 被调方返不返回由 returns? 给出 (stages.rkt): 名字 -> 'yes | 'no (noreturn) | 'unknown (本次
;; 构建之外, 或间接跳转)。可疑而不是错误的 (certain? 为 #f):
;;   - 尾调用到 'unknown 的: 目标可以是 abort 一类;
;;   - 落入下一个函数的: 下一个函数可以是本函数的尾声;
;;   - 改写了的 x30 只有经 br 到函数内的边才带得到的: br 的后继是全部取了地址的标号, 其中可以有
;;     实际上只经调用进入的子程序。

(require racket/list
         racket/match
         racket/intmap
         racket/pvector
         "../../../parser/util/ast.rkt"
         "../../../semantic/util/control-flow.rkt"
         "../../../semantic/util/use-def.rkt"
         (only-in "../../../semantic/util/branch-info.rkt"
                  call-instruction? function-return? indirect-jump? tail-call-target
                  extract-branch-target target-info)
         (only-in "call-clobbers.rkt" direct-call-target)
         (only-in "liveness.rkt" regalloc-stmt-use-def))

(provide (struct-out lost-return)
         lost-returns)

(struct lost-return
  (exit      ; 语句 - 返回、尾调用, 或落入下一个函数的最后一条 (可以是末尾标号之后的 .align)
   how       ; 'return | 'tail-call | 'fall-through
   call      ; ast-ins - 改写 x30 的调用 (有几条时取其中一条)
   certain?) ; #t: 错误; #f: 可疑
  #:transparent)

;; 编号 30。符号 lr 是名为 lr 的虚拟寄存器 (x.lr), 不是 x30
(define (link-register? r)
  (and (gpr-kind? (reg-ref-kind r)) (eqv? (reg-ref-id r) 30)))
(define (reads-x30? ud) (and ud (ormap link-register? (use-def-flat-uses ud))))
(define (writes-x30? ud) (and ud (ormap link-register? (use-def-flat-defs ud))))

;; 状态: (cons x30 存下的), 各是 #f (返回地址还在) 或改写它的调用指令; 到不了为 #f
(define entry-state '(#f . #f))
(define (join a b)
  (cond [(not a) b]
        [(not b) a]
        [else (cons (or (car a) (car b)) (or (cdr a) (cdr b)))]))

;; -> (listof lost-return)
(define (lost-returns fn returns?)
  (define called-labels
    (for*/list ([kv (in-intmap-pairs (asm-function-blocks fn))]
                [stmt (in-pvector (basic-block-instructions (cdr kv)))]
                #:when (and (ast-ins? stmt) (call-instruction? stmt)))
      (direct-call-target stmt)))
  (define entries   ; 块号
    (remove-duplicates
     (append (for/list ([id (in-list (cons (asm-function-entry fn)
                                           (for/list ([l (in-list called-labels)]) (and l (fn-get-id fn l)))))]
                        #:when id)
               (bb-id-val id))
             (fn-address-taken-entry-keys fn))))
  (define (analyse follow-indirect?)
    (append* (for/list ([e (in-list entries)]) (lost-returns-from fn returns? e follow-indirect?))))
  (define found (remove-duplicates (analyse #t) #:key lost-return-exit eq?))
  (define direct (if (null? found) '() (map lost-return-exit (analyse #f))))
  (for/list ([p (in-list found)])
    (if (memq (lost-return-exit p) direct) p (struct-copy lost-return p [certain? #f]))))

;; 从块号 entry 起, 进入时 x30 是返回地址。follow-indirect?: 走不走 br 到函数内的边
(define (lost-returns-from fn returns? entry follow-indirect?)
  (define (local-label? l) (and (fn-get-id fn l) #t))
  ;; 标号起头的函数的最后一条语句, 其后落入下一个函数
  (define falls-out
    (and (function-end-fallthrough fn)
         (fn-get-info fn 'label-function #f)
         (not (function-noreturn? fn))
         (for*/last ([kv (in-intmap-pairs (asm-function-blocks fn))]
                     [stmt (in-pvector (basic-block-instructions (cdr kv)))])
           stmt)))

  ;; 一条语句 -> 语句之后的状态; report! 收 (语句 离开方式 调用 确定?)
  (define (step stmt state k report!)
    (define lost (car state))
    (define (leave! how returns)
      (when (and lost (not (eq? returns 'no)))
        (report! stmt how lost (eq? returns 'yes))))
    (cond
      [(and (ast-directive? stmt) (memq (ast-directive-kind stmt) '(save! load!)))
       (define ud (regalloc-stmt-use-def stmt #t))
       (cond [(reads-x30? ud) (cons lost lost)]
             [(writes-x30? ud) (cons (cdr state) (cdr state))]
             [else state])]
      [(not (ast-ins? stmt)) state]
      [(call-instruction? stmt)
       (define target (direct-call-target stmt))
       (and (not (and target (not (local-label? target)) (eq? (returns? target) 'no)))
            (cons stmt (cdr state)))]
      [(function-return? stmt)
       (when (reads-x30? (extract-use-def stmt)) (leave! 'return 'yes))
       #f]
      [(memq (ast-ins-mnemonic stmt) '(brk udf)) #f]
      [(tail-call-target stmt local-label?)
       => (lambda (target) (leave! 'tail-call (returns? target)) state)]
      [(indirect-jump? stmt)
       (match (extract-branch-target stmt)
         [(target-info 'register (? ast-reg? r))
          #:when (eqv? (ast-reg-id r) 30)
          (leave! 'return 'yes)]
         ;; 有函数内的后继的是跳转表
         [_ (when (null? (fn-successors fn k)) (leave! 'tail-call 'unknown))])
       (and follow-indirect? state)]
      [else
       (define ud (extract-use-def stmt))
       (if (and (writes-x30? ud) (not (reads-x30? ud)))
           (cons #f (cdr state))
           state)]))

  (define (run-block k state report!)
    (for/fold ([s state]) ([stmt (in-pvector (basic-block-instructions (fn-get-block fn k)))])
      (define after (and s (step stmt s k report!)))
      (when (and after (car after) (eq? stmt falls-out))
        (report! stmt 'fall-through (car after) #f))
      after))

  (define states (make-hasheqv (list (cons entry entry-state))))   ; 块号 -> 入口状态
  (let loop ([work (list entry)])
    (unless (null? work)
      (define out (run-block (car work) (hash-ref states (car work)) void))
      (loop
       (for*/fold ([rest (cdr work)])
                  ([succ (in-list (if out (fn-successors fn (car work)) '()))]
                   #:when succ)
         (define k (bb-id-val succ))
         (define old (hash-ref states k #f))
         (define new (join old out))
         (cond
           [(equal? (state-bits old) (state-bits new)) rest]
           [else (hash-set! states k new)
                 (if (memv k rest) rest (append rest (list k)))])))))

  (define found '())
  (for ([k (in-list (sort (hash-keys states) <))])
    (run-block k (hash-ref states k)
               (lambda (stmt how call certain?)
                 (set! found (cons (lost-return stmt how call certain?) found)))))
  (reverse found))

;; 不动点只看改写与否, 不看是哪条调用
(define (state-bits s) (and s (cons (and (car s) #t) (and (cdr s) #t))))
