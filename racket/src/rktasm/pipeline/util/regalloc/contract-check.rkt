#lang racket/base

;; ============================================================
;; pipeline/util/regalloc/contract-check.rkt - 本函数一侧的契约检查 (纯)
;; ============================================================
;;
;; fixed (never-change, docs/abi-contract.md): 本函数全程不写这些寄存器, 调用方的值在
;; 本函数和它调用的函数里都读得到 (上下文透传)。分配器不分配它们 (abi.rkt reg-allocatable);
;; 这里查分配管不到的两处:
;;   - 手写的指令写了 fixed 寄存器;
;;   - 调用的被调方契约没有把本函数的 fixed 寄存器也定为 fixed: 被调方 (或它再调用的
;;     函数) 可能改写它, 只是 callee-saved 也不够 —— 被调方执行期间可以改, 它调用的函数
;;     读到的就不是透传的值。
;; 返回报错文本的表 (空表为通过)。

(require racket/list
         racket/intbits
         racket/pvector
         "../../../parser/util/ast.rkt"
         "../../../semantic/util/control-flow.rkt"
         "../../../semantic/util/use-def.rkt"
         (only-in "../../../semantic/util/branch-info.rkt" call-instruction? tail-call-target)
         racket/intmap
         "liveness.rkt"
         "types.rkt"
         "abi.rkt"
         "call-clobbers.rkt")

(provide fixed-register-violations
         veneer-field-violations)

(define classes '(gpr fpr predicate))

(define (reg-name class n)
  (case class [(gpr) (format "x~a" n)] [(fpr) (format "v~a" n)] [else (format "p~a" n)]))

(define (fixed-register-violations fn abi contracts)
  (define fixed-of
    (for/hasheq ([c (in-list classes)])
      (define cfg (abi-get-class-config abi c))
      (values c (if cfg (reg-class-config-fixed cfg) intbits-empty))))
  (cond
    [(for/and ([c (in-list classes)]) (intbits-empty? (hash-ref fixed-of c))) '()]
    [else
     (define out '())
     (fn-for-each-block fn
       (lambda (block)
         (for ([ins (in-pvector (basic-block-instructions block))] #:when (ast-ins? ins))
           (define loc (ast-ins-loc ins))
           ;; 手写的写
           (for ([d (in-list (use-def-flat-defs (extract-use-def ins)))])
             (define r (reg-ref->reg-id d))
             (when (and (not (reg-id-virtual? r))
                        (exact-integer? (reg-id-id r))
                        (intbits-ref (hash-ref fixed-of (reg-id-class r) intbits-empty) (reg-id-id r)))
               (set! out (cons (format "~a: 函数 ~a 的 ABI 规定 ~a 不变 (fixed), 这条指令写了它"
                                       (srcloc->string* loc) (asm-function-name fn)
                                       (reg-name (reg-id-class r) (reg-id-id r)))
                               out))))
           ;; 调用与尾调用改写 (评审 3 R-10: 原先不看尾调用, omul 函数 b 到 aapcs64 函数不报)
           (define tail (tail-call-target ins (lambda (l) (and (fn-get-id fn l) #t))))
           (when (or (call-instruction? ins) tail)
             (for ([c (in-list classes)])
               (define callee-cfg (abi-get-class-config (if tail (contract-of contracts tail) (callee-contract contracts ins)) c))
               (define bad (intbits-subtract (hash-ref fixed-of c)
                                             (if callee-cfg (reg-class-config-fixed callee-cfg) intbits-empty)))
               (unless (intbits-empty? bad)
                 (set! out (cons (format "~a: 函数 ~a 的 ABI 规定 ~a 不变 (fixed), 被调方的契约没有把它也定为不变"
                                         (srcloc->string* loc) (asm-function-name fn)
                                         (string-join* (for/list ([n (in-intbits bad)]) (reg-name c n))))
                                 out))))))))
     (remove-duplicates (reverse out))]))

(define (string-join* xs)
  (apply string-append (add-between xs ", ")))

(define (srcloc->string* loc)
  (if (and (srcloc? loc) (srcloc-source loc))
      (format "~a:~a" (srcloc-source loc) (srcloc-line loc))
      "?"))

;; ------------------------------------------------------------
;; 上下文字段在 x16/x17 上、经链接器的 stub 或跳板的调用 (复审 r16 C3, r17 F6/F8, r19 G1/G2)
;; ------------------------------------------------------------
;; x16/x17 (IP0/IP1) 按 AAPCS64 可以被链接器插在 bl / b 与它的目标之间的代码改写: 到另一个
;; 动态库的 bl 经 stub (adrp x16; ldr x16; br x16), 超出范围时经跳板 (veneer)。汇编器看不到
;; 这些代码。受影响的是按名字的直接转移 (bl 名字、b 名字、条件分支到名字); 间接转移
;; (blr、br) 直接到寄存器里的地址, 链接器不在它们上面插代码, 不查 (r19 G2: 原先 br x.r 把
;; x16 上的字段当跳转寄存器也被拒)。
;; import 了上下文的函数里, 对一条到 "文件之外" 的直接转移, 绑在 x16 或 x17 的字段在下面的
;; 情形报错:
;;   - bl: 字段在调用之后还活着 (活跃分析的结果, 带 ABI 隐式读: ret 读本函数写过的字段);
;;   - bl: 字段是被调方读的 (call-contracts 的 context-reads, 本文件里的函数才有; r19 G1:
;;     被调方是本文件里导出的弱定义、读 x16 上的字段, 调用方不写它、之后也不读它, 原先不报,
;;     被调方读到 stub 改过的值, top(1) 得 4363715433, 应为 1001);
;;   - bl: 本函数在到这条 bl 的某条路径上写过字段 (调用处带着值; 外部的被调方读不读
;;     不知道);
;;   - 尾调用 (b、条件分支到名字): 字段是这条转移读的寄存器 (被调方读的、本函数写过的)。
;; "文件之外": 不是本函数的标号 (bl 到本函数的标号是函数内子程序, r17 F6), 也不是本文件里
;; 定义、链接时直接绑定的函数 (call-contracts 的 local-functions; 导出的弱定义不算直接绑定,
;; assembler/util/stages.rkt direct-bound-function?)。
;; 查不到的: 本函数没写过、调用之后不活跃、被调方不读 (或不知道读不读) 的字段, 即值由
;; 调用者写好、只是经过本函数的 (复审 r21 H4);
;; 被调方在本文件里而超出 bl 的范围。fn 的函数信息上已挂 'call-contracts。返回报错文本的表 (空表为通过)。
(define (veneer-field-violations fn contracts)
  (define fields
    (for/list ([p (in-list (fn-get-info fn 'context-fields '()))] #:when (memv (car p) '(16 17))) p))
  (cond
    [(null? fields) '()]
    [else
     (define liveness (analyze-liveness fn))
     (define reg-index (fn-liveness-reg-index liveness))
     (define (index-of n) (reg-om-ref reg-index (reg-ref->reg-id (reg-ref 'x n 'direct)) #f))
     (define (local-label? l) (and (fn-get-id fn l) #t))
     (define (outside? t) (and t (not (local-label? t)) (not (call-contracts-local-function? contracts t))))
     (define out '())
     (define (report! ins p callee how)
       (set! out
             (cons (format "~a: 函数 ~a 的上下文字段 '~a' 绑在 x~a, ~a; ~a 不在本文件里定义, 或者它是导出的弱定义 (符号可以被别的定义取代), 链接器可以在这条指令与被调方之间插入 stub 或跳板 (veneer), 它们按平台约定改写 x16、x17。把字段绑到别的寄存器, 或把被调方放进同一个源文件并且不写 weak"
                           (srcloc->string* (ast-ins-loc ins)) (asm-function-name fn)
                           (cdr p) (car p) how callee)
                   out)))
     (define written-before (fields-written-before fn (map car fields)))
     (fn-for-each-block fn
       (lambda (block)
         (define k (bb-id-val (basic-block-id block)))
         (define instrs (basic-block-instructions block))
         (for/fold ([live (get-live-out liveness (basic-block-id block))])
                   ([i (in-range (sub1 (pvector-length instrs)) -1 -1)])
           (define ins (pvector-ref instrs i))
           (define ud (regalloc-stmt-use-def ins liveness))
           (cond
             [ud
              (when (ast-ins? ins)
                (define uses (use-def-flat-uses ud))
                (define (used? n)
                  (for/or ([u (in-list uses)])
                    (define r (reg-ref->reg-id u))
                    (and (not (reg-id-virtual? r)) (eq? (reg-id-class r) 'gpr) (eqv? (reg-id-id r) n))))
                (cond
                  [(call-instruction? ins)
                   (define t (direct-call-target ins))
                   (when (outside? t)
                     (define callee-reads (map cdr (call-contracts-context-reads contracts t)))
                     (for ([p (in-list fields)])
                       (define idx (index-of (car p)))
                       (cond
                         [(memv (car p) callee-reads)
                          (report! ins p t "是被调方读的字段, 由调用 (bl) 带给它")]
                         [(and idx (intbits-ref live idx))
                          (report! ins p t "在调用 (bl) 之后还要读")]
                          ;; 本函数在到这条 bl 的某条路径上写过字段: 值已经在寄存器里, 外部的
                          ;; 被调方读不读不知道。"文件里有函数读它" 不算判据 (复审 r21 H4: 那样
                          ;; import 该上下文的函数都不能 bl 外部符号, 调用之后才写字段的也被拒)
                          [(memv (car p) (hash-ref written-before (cons k i) '()))
                           (report! ins p t "在调用 (bl) 之前本函数写过它, 调用处带着值")]
                         [else (void)])))]
                  [else
                   (define t (tail-call-target ins local-label?))
                   (when (outside? t)
                     (for ([p (in-list fields)] #:when (used? (car p)))
                       (report! ins p t (format "由尾调用 (~a) 带给被调方或调用者" (ast-ins-mnemonic ins)))))]))
              (define live1
                (for/fold ([l live]) ([d (in-list (use-def-flat-defs ud))])
                  (define idx (reg-om-ref reg-index (reg-ref->reg-id d) #f))
                  (if idx (intbits-clear l idx) l)))
              (for/fold ([l live1]) ([u (in-list (use-def-flat-uses ud))])
                (define idx (reg-om-ref reg-index (reg-ref->reg-id u) #f))
                (if idx (intbits-set l idx) l))]
             [else live]))))
     (remove-duplicates (reverse out))]))

;; 每条语句之前, regs (GPR 编号) 里在从入口到这里的某条路径上被写过的: hash (块号 . 下标) -> 编号的表
(define (fields-written-before fn regs)
  (define (writes ins)
    (if (ast-ins? ins)
        (for*/list ([d (in-list (use-def-flat-defs (extract-use-def ins)))]
                    [r (in-value (reg-ref->reg-id d))]
                    #:when (and (not (reg-id-virtual? r)) (eq? (reg-id-class r) 'gpr) (memv (reg-id-id r) regs)))
          (reg-id-id r))
        '()))
  (define (union a b) (remove-duplicates (append a b)))
  (define in (make-hasheqv))
  (define at (make-hash))
  (define entry (asm-function-entry fn))
  (when entry
    (let loop ([work (list (bb-id-val entry))])
      (unless (null? work)
        (define k (car work))
        (define block (fn-get-block fn k))
        (define out
          (for/fold ([cur (hash-ref in k '())])
                    ([ins (in-pvector (basic-block-instructions block))] [i (in-naturals)])
            (hash-set! at (cons k i) cur)
            (union cur (writes ins))))
        (loop
         (for/fold ([acc (cdr work)]) ([succ (in-list (fn-successors fn k))] #:when succ)
           (define sk (bb-id-val succ))
           (define old (hash-ref in sk #f))
           (define new (union (or old '()) out))
           (cond
             [(and old (= (length old) (length new))) acc]
             [else (hash-set! in sk new) (if (memv sk acc) acc (append acc (list sk)))]))))))
  at)
