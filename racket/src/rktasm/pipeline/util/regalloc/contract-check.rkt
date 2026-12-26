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
;; preserved (callee-saved): 三条
;;   - 尾调用之后由被调方返回到本函数的调用方, .restore 在它之前已经做过, 保存不了什么:
;;     被调方的契约不保住、本函数的契约要保住的寄存器是错误 (tail-call-violations);
;;   - 契约比平台多保住的寄存器 (abi= 声明的 tinyclob 的 x4-x15 一类; .call abi= 与
;;     --ipa-callconv-candidates 给按别的契约写的函数体做的副本也在内), 手写的指令或调用改写了
;;     而函数里没有 .save (extra-promise-violations);
;;   - 平台也保住的 (x19-x28、d8-d15), 函数里没有 .save 时由写的人手工保存, 汇编器不要求 .save;
;;     只在改写了它而全函数没有读过它 (入口的值已经丢了) 时给警告 (lost-callee-saved)。
;; 返回报错文本的表 (空表为通过)。

(require racket/list
         racket/promise
         racket/intbits
         racket/pvector
         "../../../parser/util/ast.rkt"
         "../../../semantic/util/control-flow.rkt"
         "../../../semantic/util/use-def.rkt"
         (only-in "../../../semantic/util/branch-info.rkt" call-instruction? tail-call-target
                  indirect-jump? function-return?)
         racket/intmap
         "liveness.rkt"
         "types.rkt"
         "abi.rkt"
         "callee-saved.rkt"
         "call-clobbers.rkt")

(provide fixed-register-violations
         tail-call-violations
         indirect-call-violations
         extra-promise-violations
         extra-promise-hand-restored
         lost-callee-saved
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
;; preserved: 尾调用、多出的承诺、没有保存的 callee-saved
;; ------------------------------------------------------------

;; 编号集 -> "x4-x7, x19" (连号合并)
(define (reg-range-names class bits)
  (define ns (for/list ([n (in-intbits bits)]) n))
  (let loop ([ns ns] [acc '()])
    (cond
      [(null? ns) (string-join* (reverse acc))]
      [else
       (define last (let run ([l (car ns)] [r (cdr ns)]) (if (and (pair? r) (= (car r) (add1 l))) (run (car r) (cdr r)) l)))
       (loop (filter (lambda (n) (> n last)) ns)
             (cons (if (= last (car ns))
                       (reg-name class last)
                       (format "~a-~a" (reg-name class (car ns)) (reg-name class last)))
                   acc))])))

(define (names-of bits-of)
  (string-join* (for*/list ([c (in-list classes)] [b (in-value (bits-of c))] #:unless (intbits-empty? b))
                  (reg-range-names c b))))

;; 报错里的函数名: 调用约定副本写源码里的名字
(define (function-text fn)
  (define origin (fn-get-info fn 'ipa-callconv-origin #f))
  (if origin
      (format "~a (按 abi=~a 做的调用约定副本)" origin (fn-get-info fn 'abi #f))
      (symbol->string (asm-function-name fn))))

(define (bits-minus bits ns)
  (for/fold ([b bits]) ([n (in-list ns)]) (if (intbits-ref b n) (intbits-clear b n) b)))

;; 尾调用 (直接的, 含条件的; 间接的 br, 目标按平台契约与构建里取了地址的每个函数) 的被调方不保住而
;; 本函数要保住的寄存器。
;; 不算: x30 (被调方拿它返回; 调用方的 bl 本来就改了它); 本函数 import 的上下文的字段 (族内传值,
;; 与显式 .save 列表同一条豁免); 到不返回的函数的; 本函数自己不返回时。
;; 函数里有取地址的标号时 br 也可以是跳转表, 汇编器分不出, 照样按尾调用查。
;; falls-into: 标号起头的函数落入的下一个函数 | #f
(define (tail-call-violations fn abi contracts #:falls-into [falls-into #f])
  (define (bad-bits target c)
    (define b (intbits-intersect (contract-preserved abi c)
                                 (abi-unpreserved (contract-of contracts target) c #:width (contract-saved-width abi c))))
    (if (eq? c 'gpr) (bits-minus b (cons 30 (fn-own-field-regs fn))) b))
  (define (check target loc how)
    (cond
      [(not (call-contracts-returns? contracts target)) #f]
      [else
       (define names (names-of (lambda (c) (bad-bits target c))))
       (and (not (string=? names ""))
            (format "~a: 函数 ~a ~a: 被调方的契约不保住 ~a, 而这个函数的契约要保住它们; 被调方直接返回到调用方, 之前的 .restore 不起作用。改成调用再返回 (.call 或 bl, 前后 .save/.restore, 然后 ret), 或给两个函数写相同的 abi="
                    (srcloc->string* loc) (function-text fn) how names))]))
  (define jump-table? (pair? (fn-get-info fn 'address-taken-labels '())))
  (define br-text (if jump-table? "间接尾调用 (br; 函数里有取地址的标号, 跳转表与尾调用分不出" "间接尾调用 (br"))
  (cond
    [(function-noreturn? fn) '()]
    [else
     (remove-duplicates
      (append
       (for*/list ([kv (in-intmap-pairs (asm-function-blocks fn))]
                   [ins (in-pvector (basic-block-instructions (cdr kv)))]
                   #:when (ast-ins? ins)
                   [msg (in-value
                         (cond
                           [(tail-call-target ins (lambda (l) (and (fn-get-id fn l) #t)))
                            => (lambda (t) (check t (ast-ins-loc ins) (format "尾调用 ~a" t)))]
                           [(indirect-jump? ins)
                            (or (check #f (ast-ins-loc ins) (format "~a; 被调方按平台契约算)" br-text))
                                (for/or ([t (in-list (call-contracts-indirect-targets contracts))])
                                  (check t (ast-ins-loc ins)
                                         (format "~a; 可以到取了地址的 ~a)" br-text t))))]
                           [else #f]))]
                   #:when msg)
         msg)
       (let ([msg (and falls-into (check falls-into #f (format "落入 ~a" falls-into)))])
         (if msg (list msg) '()))))]))

;; 间接调用 (blr 一类) 按平台契约分配、按平台契约算 .save all 要存的: 构建里取了地址的函数保住得比
;; 平台少时, 经地址调用它, 跨调用的值与调用方的 callee-saved 寄存器被改。汇编器不知道地址流到哪一条
;; blr, 每条都查 (x30 由调用指令本身写, 不算; 不返回的函数回不到 blr 之后, 不算)
(define (indirect-call-violations fn contracts)
  (define platform (contract-of contracts #f))
  (define narrower
    (for*/list ([t (in-list (call-contracts-indirect-targets contracts))]
                #:when (call-contracts-returns? contracts t)
                [names (in-value
                        (names-of (lambda (c)
                                    (define b (intbits-intersect
                                               (contract-preserved platform c)
                                               (abi-unpreserved (contract-of contracts t) c
                                                                #:width (contract-saved-width platform c))))
                                    (if (eq? c 'gpr) (bits-minus b '(30)) b))))]
                #:unless (string=? names ""))
      (cons t names)))
  (if (null? narrower)
      '()
      (remove-duplicates
       (for*/list ([kv (in-intmap-pairs (asm-function-blocks fn))]
                   [ins (in-pvector (basic-block-instructions (cdr kv)))]
                   #:when (and (ast-ins? ins) (call-instruction? ins) (not (direct-call-target ins)))
                   [p (in-list narrower)])
         (format "~a: 函数 ~a 的间接调用按平台契约汇编, 而构建里取了地址的 ~a 不保住 ~a: 经地址调用它时这些寄存器被改。给 ~a 写平台的契约 (去掉 abi=), 或直接调用它"
                 (srcloc->string* (ast-ins-loc ins)) (function-text fn) (car p) (cdr p) (car p))))))

;; 存到本函数的帧 (基址 sp、x29) 又从帧里装载的寄存器: 手工恢复。(class . n) 的 hash。
;; 只装载而没有存过的不算: 装载的不可能是入口的值 (帧里的位置、路径不比对)
(define (hand-restored fn)
  (define (frame-refs pick)
    (for*/hash ([kv (in-intmap-pairs (asm-function-blocks fn))]
                [ins (in-pvector (basic-block-instructions (cdr kv)))]
                #:when (and (ast-ins? ins)
                            (for/or ([op (in-list (ast-ins-operands ins))])
                              (and (ast-mem? op) (ast-reg? (ast-mem-base op))
                                   (memv (ast-reg-id (ast-mem-base op)) '(sp 29)))))
                [d (in-list (pick (extract-use-def ins)))]
                [r (in-value (reg-ref->reg-id d))]
                #:when (and (not (reg-id-virtual? r)) (exact-integer? (reg-id-id r))))
      (values (cons (reg-id-class r) (reg-id-id r)) #t)))
  (define stored (frame-refs use-def-flat-uses))
  (for/hash ([k (in-hash-keys (frame-refs use-def-flat-defs))] #:when (hash-ref stored k #f))
    (values k #t)))

;; 本函数写的与调用按契约改写的寄存器 (分配之前的函数: 手写的)
(define ((written-bits fn abi contracts) c)
  (for/fold ([b (fn-call-clobbers fn contracts c #:width (contract-saved-width abi c))])
            ([k (in-hash-keys (fn-physical-writes fn))] #:when (eq? (car k) c))
    (intbits-set b (cdr k))))

;; abi 比 base (平台契约, 或调用约定副本的原函数的契约) 多保住的寄存器里, 本函数改写了的, 按有没有
;; 从自己的帧里装载回来分成两组: (values 没有装载的 装载了的), 各是 class -> intbits 的过程。
;; 调用约定副本的函数体是按原函数的契约写的, 装载不是为了恢复: 一律算没有装载。
;; 只查没有 .save 的函数: 有显式列表的由 save-load.rkt 逐个查, .save all 收全部
(define (extra-promise-bits fn abi base contracts)
  (define written (written-bits fn abi contracts))
  (define clone? (and (fn-get-info fn 'ipa-callconv-origin #f) #t))
  (define restored (delay (if clone? (hash) (hand-restored fn))))
  (define (split c)
    (define mine (contract-preserved abi c))
    (define wider? (not (equal? (contract-saved-width abi c) (contract-saved-width base c))))
    (define extra (if wider? mine (intbits-subtract mine (contract-preserved base c))))
    (cond
      [(intbits-empty? extra) (values extra extra)]
      [else
       (define b (intbits-intersect extra (written c)))
       (define b* (if (eq? c 'gpr) (bits-minus b (cons 30 (fn-own-field-regs fn))) b))
       (for/fold ([lost intbits-empty] [kept intbits-empty]) ([n (in-intbits b*)])
         (if (hash-ref (force restored) (cons c n) #f)
             (values lost (intbits-set kept n))
             (values (intbits-set lost n) kept)))]))
  (define table (for/hasheq ([c (in-list classes)]) (values c (call-with-values (lambda () (split c)) cons))))
  (if (or (pair? (fn-save-lists fn)) (function-noreturn? fn))
      (values (lambda (c) intbits-empty) (lambda (c) intbits-empty))
      (values (lambda (c) (car (hash-ref table c))) (lambda (c) (cdr (hash-ref table c))))))

(define (extra-promise-violations fn abi base contracts)
  (define-values (lost _kept) (extra-promise-bits fn abi base contracts))
  (define names (names-of lost))
  (if (string=? names "")
      '()
      (list (format "~a: 函数 ~a 的契约 (abi=~a) 要保住 ~a, 而函数体 (手写的指令, 或它调用的函数) 改写它们, 又没有 .save。写 .save all / .restore all, 或去掉这个 abi="
                    (srcloc->string* (fn-get-info fn 'function-loc #f)) (function-text fn) (fn-get-info fn 'abi #f) names))))

;; 同上而从自己的帧里装载回来的: 汇编器认不出装载的是不是入口的值, 是警告。寄存器名的文本 | #f
(define (extra-promise-hand-restored fn abi base contracts)
  (define-values (_lost kept) (extra-promise-bits fn abi base contracts))
  (define names (names-of kept))
  (and (not (string=? names "")) names))

;; 没有 .save 的函数改写了 callee-saved 寄存器, 而全函数没有读过它 (没有存到内存或别的寄存器),
;; 也没有从自己的帧里装载它: 返回时不会是入口的值。寄存器名的文本 | #f。
;; 上下文字段的寄存器 (文件里任何一个上下文的) 与 x29、x30 不算
(define (lost-callee-saved fn abi contracts)
  (cond
    [(or (pair? (fn-save-lists fn)) (function-noreturn? fn) (not (returns-to-caller? fn))) #f]
    [else
     (define written (written-bits fn abi contracts))
     (define restored (hand-restored fn))
     (define read
       (for*/hash ([kv (in-intmap-pairs (asm-function-blocks fn))]
                   [ins (in-pvector (basic-block-instructions (cdr kv)))]
                   #:when (ast-ins? ins)
                   [u (in-list (use-def-flat-uses (extract-use-def ins)))])
         (define r (reg-ref->reg-id u))
         (values (cons (reg-id-class r) (reg-id-id r)) #t)))
     (define fields
       (append '(29 30) (fn-get-info fn 'context-regs '()) (fn-get-info fn 'inlined-context-regs '())
               (fn-get-info fn 'file-context-regs '())))
     (define platform (contract-of contracts #f))
     (define (bad c)
       (define b (intbits-intersect (intbits-intersect (contract-preserved abi c) (contract-preserved platform c))
                                    (written c)))
       (for/fold ([acc intbits-empty])
                 ([n (in-intbits (if (eq? c 'gpr) (bits-minus b fields) b))]
                  #:unless (or (hash-ref read (cons c n) #f) (hash-ref restored (cons c n) #f)))
         (intbits-set acc n)))
     (define names (names-of bad))
     (and (not (string=? names "")) names)]))

(define (returns-to-caller? fn)
  (for*/or ([kv (in-intmap-pairs (asm-function-blocks fn))]
            [ins (in-pvector (basic-block-instructions (cdr kv)))])
    (and (ast-ins? ins)
         (or (function-return? ins)
             (tail-call-target ins (lambda (l) (and (fn-get-id fn l) #t))))
         #t)))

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
    (for/list ([p (in-list (fn-field-pairs fn))] #:when (memv (car p) '(16 17))) p))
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
