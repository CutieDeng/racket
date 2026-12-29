#lang racket/base

;; ============================================================
;; semantic/util/tail-call-outs.rkt - 有出参的函数的尾调用 (纯)
;; ============================================================
;;
;; 出参在每条返回指令之前搬进返回槽 (inline.rkt insert-return-moves)。函数以尾调用 (b h、条件分支
;; 到别的函数、br 出函数) 离开时没有返回指令, 不搬: 调用方从返回槽读到的是尾调用的目标返回的值。
;; 转交给返回同样值的函数时这是对的; 下面两种不是:
;;   - 目标不在某个返回槽返回值 (missing-tail-call-outs; 由 gives? 给出: 签名与上下文字段,
;;     stages.rkt): 调用方读到没有定义的值。错误;
;;   - 函数写了出参, 而写的值只流到尾调用, 没有被读过, 也到不了 ret (discarded-outs): 写的值没有
;;     用。可疑: 写的人可能以为它会返回。值另有去处的 (先算好出参, 不合条件时转交给慢路径) 不报。
;; 目标不返回 (returns? 给 'no) 的尾调用不算离开。brk、udf 与不返回的调用之后的代码不算, 与返回
;; 地址的检查 (pipeline/util/regalloc/return-address.rkt) 相同。
;; 用在内联展开之后: 形参在函数体里仍是原来的名字, 返回之前的搬移已在, 出参到得了 ret 就有读者。

(require racket/list
         racket/match
         racket/pvector
         racket/intmap
         "../../parser/util/ast.rkt"
         "control-flow.rkt"
         "use-def.rkt"
         (only-in "branch-info.rkt"
                  call-instruction? extract-branch-target indirect-jump? tail-call-target target-info))

(provide (struct-out discarded-out)
         discarded-outs
         missing-tail-call-outs)

(struct discarded-out
  (formal  ; ast-reg - 出参
   def     ; ast-ins - 写它的指令
   exit)   ; ast-ins - 尾调用
  #:transparent)

;; 控制走不过去的语句: brk、udf、对不返回的函数 (不是本函数的标号) 的调用
(define (stops? fn stmt returns?)
  (and (ast-ins? stmt)
       (or (and (memq (ast-ins-mnemonic stmt) '(brk udf)) #t)
           (and (call-instruction? stmt)
                (let ([l (branch-label stmt)])
                  (and l (not (fn-get-id fn l)) (eq? 'no (returns? l))))))))
(define (branch-label ins)
  (match (extract-branch-target ins)
    [(target-info 'label name) name]
    [_ #f]))

;; 块 k 里走得到的语句: 到第一条走不过去的为止 (含它)
(define (live-statements fn k returns?)
  (let loop ([xs (for/list ([s (in-pvector (basic-block-instructions (fn-get-block fn k)))]) s)])
    (cond [(null? xs) '()]
          [(stops? fn (car xs) returns?) (list (car xs))]
          [else (cons (car xs) (loop (cdr xs)))])))
;; 走完 stmts 之后去的块
(define (next-blocks fn k stmts returns?)
  (if (and (pair? stmts) (stops? fn (last stmts) returns?))
      '()
      (for/list ([succ (in-list (fn-successors fn k))] #:when succ) (bb-id-val succ))))

;; 函数里走得到的语句: (listof (list 块号 这条及其后的语句))。从入口、取了地址的标号与 bl 到的
;; 本函数标号走起
(define (statement-tails fn returns?)
  (define seen (make-hasheqv))
  (define called
    (for*/list ([kv (in-intmap-pairs (asm-function-blocks fn))]
                [s (in-pvector (basic-block-instructions (cdr kv)))]
                #:when (and (ast-ins? s) (call-instruction? s))
                [id (in-value (let ([l (branch-label s)]) (and l (fn-get-id fn l))))]
                #:when id)
      (bb-id-val id)))
  (let loop ([work (append (if (asm-function-entry fn) (list (bb-id-val (asm-function-entry fn))) '())
                           (fn-address-taken-entry-keys fn)
                           called)])
    (unless (null? work)
      (define k (car work))
      (cond
        [(hash-ref seen k #f) (loop (cdr work))]
        [else
         (define stmts (live-statements fn k returns?))
         (hash-set! seen k stmts)
         (loop (append (next-blocks fn k stmts returns?) (cdr work)))])))
  (for*/list ([k (in-list (sort (hash-keys seen) <))]
              [tail (in-list (let loop ([xs (hash-ref seen k)])
                               (if (null? xs) '() (cons xs (loop (cdr xs))))))])
    (list k tail)))

(define (local-label? fn) (lambda (l) (and (fn-get-id fn l) #t)))

;; outs: 本函数的返回槽 (listof (种类 . 编号)); gives?: 目标名 槽 -> 目标返回时那里有没有给调用方的
;; 值 (不知道时 #t)
;; -> (listof (list 尾调用 目标名 缺的返回槽))
(define (missing-tail-call-outs fn outs gives? returns?)
  (for*/list ([st (in-list (statement-tails fn returns?))]
              [ins (in-value (car (second st)))]
              #:when (ast-ins? ins)
              [target (in-value (tail-call-target ins (local-label? fn)))]
              #:when (and target (not (eq? (returns? target) 'no)))
              [missing (in-value (filter (lambda (p) (not (gives? target p))) outs))]
              #:when (pair? missing))
    (list ins target missing)))

;; formals: 出参 (out、inout) 的形参; entry-loc: 入口搬移带的位置 (函数头), 它们不是用户写的
;; -> (listof discarded-out), 每个形参与尾调用的组合一项
(define (discarded-outs fn formals returns? entry-loc)
  (define tails (statement-tails fn returns?))
  (define found
    (for*/list ([formal (in-list formals)]
                #:when (symbol? (ast-reg-id formal))
                [st (in-list tails)]
                [ins (in-value (car (second st)))]
                #:when (and (ast-ins? ins)
                            (not (and entry-loc (equal? (ast-ins-loc ins) entry-loc)))
                            (mentions? (use-def-flat-defs (extract-use-def ins)) formal))
                [exit (in-list (only-tail-call-exits fn formal (first st) (cdr (second st)) returns?))])
      (discarded-out formal ins exit)))
  (remove-duplicates found
                     (lambda (a b) (and (eq? (discarded-out-formal a) (discarded-out-formal b))
                                        (eq? (discarded-out-exit a) (discarded-out-exit b))))))

(define (mentions? refs reg)
  (for/or ([r (in-list refs)])
    (and (eq? (reg-ref-id r) (ast-reg-id reg))
         (eq? (register-kind-file (reg-ref-kind r)) (register-kind-file (ast-reg-kind reg))))))

;; reg 在块 k 里 rest 之前写的值: 有读者时 '(), 否则它到得了的尾调用
(define (only-tail-call-exits fn reg k rest returns?)
  (define seen (make-hasheqv))
  (let/ec return
    (define exits '())
    (define (walk k stmts)
      (cond
        [(null? stmts)
         (for ([s (in-list (next-blocks fn k (live-statements fn k returns?) returns?))])
           (unless (hash-ref seen s #f)
             (hash-set! seen s #t)
             (walk s (live-statements fn s returns?))))]
        [(ast-ins? (car stmts))
         (define ins (car stmts))
         (define ud (extract-use-def ins))
         (define target (tail-call-target ins (local-label? fn)))
         (when (mentions? (use-def-flat-uses ud) reg) (return '()))
         (when (if target
                   (not (eq? (returns? target) 'no))
                   (and (indirect-jump? ins) (null? (fn-successors fn k))))
           (set! exits (cons ins exits)))
         (unless (mentions? (use-def-flat-defs ud) reg)
           (walk k (cdr stmts)))]
        ;; 其余指示 (.save、.restore、弱 mov) 提到它时当作有读者
        [(mentioned-in-directive? (car stmts) reg) (return '())]
        [else (walk k (cdr stmts))]))
    (walk k rest)
    (reverse exits)))

(define (mentioned-in-directive? d reg)
  (and (ast-directive? d)
       (not (eq? (ast-directive-kind d) 'reg-interfere))
       (let loop ([x (ast-directive-args d)])
         (cond [(pair? x) (or (loop (car x)) (loop (cdr x)))]
               [(ast-reg? x) (and (eq? (ast-reg-id x) (ast-reg-id reg))
                                  (eq? (register-kind-file (ast-reg-kind x))
                                       (register-kind-file (ast-reg-kind reg))))]
               [else #f]))))
