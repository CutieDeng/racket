#lang racket/base

;; ============================================================
;; pipeline/util/regalloc/spill-layout.rkt - 定长溢出区放在哪里 (纯)
;; ============================================================
;;
;; 溢出槽按 x29 寻址, 溢出区由插入的 sub sp 预留。插在哪里决定哪些用户寻址会错位:
;;   'below  建帧点 (mov x29, sp / .frame) 之后预留, 槽在 x29 之下 [x29, #-k]。建帧之后按 sp
;;           算的地址都下移溢出区的大小: 指向建帧前分配的用户区的会错位 (stp x29, x30,
;;           [sp, #-32]! 之后的 [sp, #16]; .save 与建帧点之间 sub sp 分出的区域。合并 v9.3-dev
;;           时查出, V1, 本机运行 2000/2000 错)
;;   'above  建帧前分配的区域之上预留: 预留点 P 在入口块里帧记录压栈 (stp x29, x30, [sp, #-N]!)
;;           之前, 没有压栈时在建帧点之前最后一个 .save 之后; 槽在 [x29, #D + k], D 为 P 到建帧
;;           点之间 sp 的下降量。按 x29 寻址 P 之上的内存 (栈传参数、调用方的帧) 会错位
;; 选法: 'below 不会错位 (建帧前没有用户区, 或建帧后不按 sp 寻址) 时取 'below (原先唯一的布局);
;; 否则 'above 不会错位时取 'above; 都会错位时报错。可伸缩槽 (z、谓词) 只按 'below 排: 移到 P 则
;; 建帧之前的 CFA 要按 VL 算。
;;
;; (spill-layout fn scalable?) -> (values 'below #f) | (values 'above D); 不能排时报错
;; (spill-reserve-point fn) -> (cons 'before-push 下标) | (cons 'after-save 下标) | #f: 入口块里
;;   'above 的预留点 (压栈那条的下标 / .save 的下一条的下标)
;; (sp-delta st) -> sp 的变化 (分配为负) | #f (写 sp 但认不出); 不写 sp 的为 0

(require racket/match
         racket/pvector
         racket/intmap
         "../../../parser/util/ast.rkt"
         "../../../semantic/util/control-flow.rkt"
         (only-in "../../../semantic/util/frame-pointer.rkt"
                  entry-frame-setup-index frame-record-push? frame-record-pop? fp-reg? sp-reg?
                  save-directive?))

(provide spill-layout
         spill-reserve-point
         sp-delta)

;; #n 或 #n, lsl #12
(define (imm-amount ops)
  (match ops
    [(list (? ast-imm? n)) (ast-imm-value n)]
    [(list (? ast-imm? n) (ast-shift 'lsl #f _) (? ast-imm? s))
     #:when (eqv? (ast-imm-value s) 12)
     (* (ast-imm-value n) 4096)]
    [(list (? ast-imm? n) (ast-shift 'lsl s _))
     #:when (eqv? s 12)
     (* (ast-imm-value n) 4096)]
    [_ #f]))

(define (sp-delta st)
  (cond
    [(not (ast-ins? st)) 0]
    [else
     (define ops (ast-ins-operands st))
     (define mem (for/first ([op (in-list ops)]
                             #:when (and (ast-mem? op) (sp-reg? (ast-mem-base op))
                                         (memq (ast-mem-index-mode op) '(pre post))))
                   op))
     (match (cons (ast-ins-mnemonic st) ops)
       [(list 'sub (? sp-reg?) (? sp-reg?) rest ...) (let ([n (imm-amount rest)]) (and n (- n)))]
       [(list 'add (? sp-reg?) (? sp-reg?) rest ...) (imm-amount rest)]
       [(list _ (? sp-reg?) _ ...) #f]
       [_ (cond
            [(not mem) 0]
            [(ast-imm? (ast-mem-offset mem)) (ast-imm-value (ast-mem-offset mem))]
            [else #f])])]))

(define (entry-instructions fn)
  (pvector->list (basic-block-instructions (fn-entry-block fn))))

;; 建帧点之前最后一条帧记录压栈; 没有时建帧点之前最后一个 .save 之后
(define (spill-reserve-point fn)
  (define setup-k (entry-frame-setup-index fn))
  (and setup-k
       (let ([before (for/list ([st (in-list (entry-instructions fn))] [k (in-range setup-k)]) (cons k st))])
         (cond
           [(for/last ([p (in-list before)] #:when (frame-record-push? (cdr p))) (car p))
            => (lambda (k) (cons 'before-push k))]
           [(for/last ([p (in-list before)] #:when (save-directive? (cdr p))) (car p))
            => (lambda (k) (cons 'after-save (add1 k)))]
           [else #f]))))

;; 建帧之后的语句 (入口块建帧点之后与其余各块)
(define (after-setup-statements fn setup-k)
  (define entry (fn-entry-block fn))
  (append
   (for/list ([st (in-list (entry-instructions fn))] [k (in-naturals)] #:when (> k setup-k)) st)
   (for*/list ([kv (in-intmap-pairs (asm-function-blocks fn))]
               #:unless (eq? (cdr kv) entry)
               [st (in-pvector (basic-block-instructions (cdr kv)))])
     st)))

(define (reads-reg? st pred)
  (for/or ([op (in-list (cdr (ast-ins-operands st)))])
    (pred op)))

;; 建帧后按 sp 寻址: [sp, #k] 与寄存器偏移的访存、读 sp 算地址 (add x0, sp, #k; mov x0, sp)。
;; 前/后变址的压栈弹栈与写 sp 的 (sub/add sp, sp, #n、addvl、mov sp, x29) 不算
(define (sp-addressing? st)
  (and (ast-ins? st)
       (not (match (ast-ins-operands st) [(cons (? sp-reg?) _) #t] [_ #f]))
       (for/or ([op (in-list (ast-ins-operands st))])
         (cond
           [(ast-mem? op) (and (sp-reg? (ast-mem-base op)) (eq? (ast-mem-index-mode op) 'offset))]
           [else (sp-reg? op)]))))

;; 按 x29 寻址到 x29 + D 及以上: [x29, #k] k ≥ D、寄存器偏移、add xN, x29, #k k ≥ D、
;; 别的读 x29 的 (mov x0, x29: 帧的地址传出去); sub xN, x29, #k 与 mov sp, x29 不算
(define (fp-reaches-above? st d)
  (and (ast-ins? st)
       (match (cons (ast-ins-mnemonic st) (ast-ins-operands st))
         [(list 'mov (? sp-reg?) (? fp-reg?)) #f]
         [(list 'sub _ (? fp-reg?) _ ...) #f]
         [(list 'add _ (? fp-reg?) rest ...) (let ([n (imm-amount rest)]) (or (not n) (>= n d)))]
         [(cons _ ops)
          (for/or ([op (in-list ops)] [i (in-naturals)])
            (cond
              [(ast-mem? op)
               (and (fp-reg? (ast-mem-base op))
                    (let ([off (ast-mem-offset op)])
                      (cond [(not off) (>= 0 d)]
                            [(ast-imm? off) (>= (ast-imm-value off) d)]
                            [else #t])))]
              [else (and (> i 0) (fp-reg? op))]))])))

(define (spill-layout fn scalable?)
  (define name (asm-function-name fn))
  (define setup-k (entry-frame-setup-index fn))
  (define point (spill-reserve-point fn))
  (cond
    [(or (not setup-k) (not point)) (values 'below #f)]
    [else
     (define instrs (entry-instructions fn))
     (define from (cdr point))
     (define between (for/list ([st (in-list instrs)] [k (in-naturals)] #:when (and (>= k from) (< k setup-k))) st))
     ;; D: P 到建帧点之间 sp 的下降量 (中间有 .save 或认不出的 sp 写法时 #f); 用户区: 其中帧记录
     ;; 之外由 sub sp 与压栈分出的字节数 (.save 的保存区不算, 用户不按 sp 访问它)
     (define-values (d user)
       (for/fold ([d 0] [user 0]) ([st (in-list between)])
         (define x (if (save-directive? st) #f (sp-delta st)))
         (values (and d x (- d x))
                 (+ user (cond [(save-directive? st) 0]
                               [(frame-record-push? st) (- (- (or x 0)) 16)]
                               [(and x (negative? x)) (- x)]
                               [else 0])))))
     (define after (after-setup-statements fn setup-k))
     (define below-breaks?
       (and (positive? user) (for/or ([st (in-list after)]) (sp-addressing? st))))
     ;; P 与建帧点之间按 sp 访存越过已分配的深度 (读 P 之上的内存, 如栈传参数)
     (define prologue-reaches-above?
       (and d
            (let loop ([sts between] [depth 0])
              (match sts
                ['() #f]
                [(cons st rest)
                 (define x (sp-delta st))
                 (define depth* (if x (- depth x) depth))
                 (or (and (ast-ins? st)
                          (for/or ([op (in-list (ast-ins-operands st))])
                            (and (ast-mem? op) (sp-reg? (ast-mem-base op)) (eq? (ast-mem-index-mode op) 'offset)
                                 (let ([off (ast-mem-offset op)])
                                   (or (not (ast-imm? off)) (>= (ast-imm-value off) depth*))))))
                     (loop rest depth*))]))))
     (define above-breaks?
       (or (not d) (not (zero? (modulo d 16)))
           prologue-reaches-above?
           (for/or ([st (in-list after)]) (fp-reaches-above? st d))))
     (cond
       [(not below-breaks?) (values 'below #f)]
       [scalable?
        (error 'rewrite-function
               "函数 ~a: 建帧前分配了 ~a 字节用户区, 建帧后又按 sp 寻址; z/谓词值的溢出区只能在建帧点之后预留, 会让这些按 sp 的地址错位"
               name user)]
       [(not above-breaks?) (values 'above d)]
       [else
        (error 'rewrite-function
               "函数 ~a 要溢出, 溢出区无处可放: 建帧前分配了 ~a 字节用户区且建帧后按 sp 寻址 (溢出区放建帧点之后会让它们错位), 又按 x29 寻址帧记录之上的内存或建帧前的 sp 写法认不出 (放帧记录之上会让它们错位)"
               name user)])]))
