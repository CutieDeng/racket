#lang racket/base

;; ============================================================
;; pipeline/util/regalloc/context-flow.rkt - 上下文字段的值在函数之间的流动 (纯)
;; ============================================================
;;
;; .context 的字段是函数族之间传值的物理寄存器。分配器按单个函数工作: 没有 import 上下文的函数
;; 可以把虚拟寄存器分到字段的寄存器, 外部函数按平台约定改写它, .save all / .restore all 把它
;; 恢复成入口的值。这里在全部函数分配之后 (每个物理寄存器都已知) 对一个源文件里的全部函数求
;; "字段的寄存器里现在是谁写的值", 在读字段的位置检查 (docs/abi-contract.md 第 6 节)。
;;
;; 来源 (origin), 每个字段寄存器在每一点是一个集合:
;;   entry               函数入口的值
;;   (write f)           f 作为字段写的 (f import 了含它的上下文)
;;   (write f cs)        内联进来的 f 按它 import 的上下文 cs 的字段写的, 而 cs 不是调用方的 (两个上下文
;;                       的字段占用同一个寄存器)
;;   (hand f)            f 没有 import 上下文, 手写的指令按物理名字写的 (内联进来的 f 的也是)
;;   (ret f)             f 的返回值 (返回槽恰是字段的寄存器)
;;   (virtual f)         f 里汇编器生成的写 (分到它的虚拟寄存器、溢出代码)
;;   (slot f 位置 g s)   f 里 .call g 的参数槽、返回槽; s: 这一次 .call 的展开 (origin-loc.rkt)
;;   (call f 位置 g)     f 对文件之外的 g (#f: 间接调用) 的调用按契约可以改写它
;;   (stub f 位置 g)     链接器插在到 g 的直接转移上的 stub、跳板改写 x16/x17
;;   (plt f 位置 g)      g 是 ELF 上可以被抢占的符号, 经 PLT 时改写 x16/x17
;;   (lost f self?)      f (self? 为 #f 时是它调用的函数) 写了字段, 又由 f 的 .restore all 恢复成入口的值
;;   (retaddr f 位置)    x30 上的字段: f 在这个位置的调用写进的返回地址
;; 函数的摘要: 出口处每个字段寄存器的来源 (entry 代入调用点之前的), 与读到入口值的字段
;; (含途中的 call、plt、lost)。求最小不动点。
;;
;; 查的读: import 了上下文的函数按字段读, 与调用这样的函数时它读到的入口的值。
;;
;; 错误: 读到 virtual、slot、stub (汇编器或链接器改写的, 写的人看不到);
;;       导出的函数读一个 callee-saved 字段, 而写它的函数把它恢复了、本函数没有写过它;
;;       导出的函数返回时 callee-saved 的 library 字段带着调用链上写的值 (C 调用者的寄存器被改)。
;; 警告: 读到 hand、call (调用之前写过这个字段)、plt、lost (本函数也写过它, 分不出要哪一个), 或
;;       import 了别的上下文的函数写的。
;; x30 上的字段: 每个调用改写它, 返回与尾调用按它跳转。读到 retaddr 是错误; import 了这个上下文的
;; 函数返回、尾调用时 x30 不是入口的值 (从帧里装载的按返回地址算) 是错误。x29 不查。

(require racket/list
         racket/set
         racket/string
         racket/pvector
         racket/intmap
         racket/intbits
         "../../../parser/util/ast.rkt"
         "../../../semantic/util/control-flow.rkt"
         "../../../semantic/util/origin-loc.rkt"
         "../../../semantic/util/use-def.rkt"
         (only-in "../../../semantic/util/branch-info.rkt" call-instruction? tail-call-target
                  indirect-jump? function-return?)
         "types.rkt"
         "abi.rkt"
         "callee-saved.rkt"
         "call-clobbers.rkt")

(provide context-flow-findings)

(define entry 'entry)
(define only-entry (set entry))
(define (kind? o k) (and (pair? o) (eq? (car o) k)))
(define (any-kind? os . ks) (for/or ([o (in-set os)]) (and (pair? o) (memq (car o) ks) #t)))

;; 签名、契约的槽 ((kind . 编号) ...) 里 GPR (x、w) 的编号
(define (gpr-slots pairs)
  (for/list ([p (in-list pairs)] #:when (eq? (register-kind-file (car p)) 'gpr)) (cdr p)))

;; 来源全是这一次 .call 展开 (site) 自己放的 (参数、返回值的搬移在读它)
(define (own-call-value? os site)
  (and site (positive? (set-count os))
       (for/and ([o (in-set os)]) (and (kind? o 'slot) (eq? (list-ref o 4) site)))))

;; 内联进来的、没有 import 含 r 的上下文的函数的指令: 函数名 | #f
(define (inlined-stranger ins r)
  (define o (loc-inline-origin (ast-ins-loc ins)))
  (and o (not (memv r (inline-origin-regs o))) (inline-origin-function o)))

(define (owners-of pairs r) (for/list ([p (in-list pairs)] #:when (eqv? (car p) r)) (cdr p)))

;; 内联进来的指令写 r 的来源, 与 bl 调用同一个函数时它的写相同 | #f (不是内联进来的, 或与调用方
;; import 同一个含 r 的上下文: 算调用方写的)。mine: 调用方自己 import 的含 r 的上下文
(define (inlined-write ins r mine)
  (define o (loc-inline-origin (ast-ins-loc ins)))
  (cond
    [(not o) #f]
    [(not (memv r (inline-origin-regs o))) `(hand ,(inline-origin-function o))]
    [else
     (define theirs (owners-of (inline-origin-owners o) r))
     (and (not (ormap (lambda (c) (memq c mine)) theirs))
          `(write ,(inline-origin-function o) ,theirs))]))

;; 一条指令的派生信息, 一个文件的全部 flow 共用 (指令是唯一的对象, 数据流要反复走每个块)。
;; uses / defs: 字段寄存器里这条指令读、写的; frame?: 访问本函数的帧
(struct insinfo (uses defs frame?))

(define (ins-info cache regs ins)
  (or (hash-ref cache ins #f)
      (let* ([ud (extract-use-def ins)]
             [keep (lambda (rs) (for/list ([r (in-list rs)] #:when (memv r regs)) r))]
             [v (insinfo (keep (gprs (use-def-flat-uses ud)))
                         (keep (gprs (use-def-flat-defs ud)))
                         (frame-access? ins))])
        (hash-set! cache ins v)
        v)))

;; 语句读、写的物理 GPR 编号
(define (gprs refs)
  (for*/list ([ref (in-list refs)]
              [r (in-value (reg-ref->reg-id ref))]
              #:when (and (not (reg-id-virtual? r)) (eq? (reg-id-class r) 'gpr) (exact-integer? (reg-id-id r))))
    (reg-id-id r)))

(define (frame-access? ins)
  (for/or ([op (in-list (ast-ins-operands ins))])
    (and (ast-mem? op) (ast-reg? (ast-mem-base op))
         (memv (ast-reg-id (ast-mem-base op)) '(sp 29))
         #t)))

(define (self-move? ins)
  (define ops (ast-ins-operands ins))
  (and (eq? (ast-ins-mnemonic ins) 'mov) (= 2 (length ops))
       (andmap ast-reg? ops)
       (eq? (ast-reg-kind (car ops)) (ast-reg-kind (cadr ops)))
       (equal? (ast-reg-id (car ops)) (ast-reg-id (cadr ops)))))

;; 一个函数的固定信息。own: 它的字段寄存器; hand-defs: 手写的指令按物理名字写的;
;; owners: 字段寄存器 -> 它自己 import 的含这个寄存器的上下文名的表 (内联进来的函数的不算)
(struct finfo (name before after abi exported? own hand-defs saved owners))

;; before: 分配之前的函数, after: 分配之后、.save/.restore 展开之前的
(define (make-finfo before after contracts)
  (define name (asm-function-name before))
  (define abi (contract-of contracts name))
  (define own (append (fn-get-info before 'context-regs '()) (fn-get-info before 'inlined-context-regs '())))
  (define defs (mutable-seteqv))
  (for* ([kv (in-intmap-pairs (asm-function-blocks before))]
         [ins (in-pvector (basic-block-instructions (cdr kv)))]
         #:when (and (ast-ins? ins) (not (loc-call-site (ast-ins-loc ins)))))
    (for ([n (in-list (gprs (use-def-flat-defs (extract-use-def ins))))]) (set-add! defs n)))
  ;; .save all 实际保存的: 契约要保住的里, 函数体提到的与调用按契约改写的 (save-load.rkt)
  (define mentioned
    (for*/seteqv ([kv (in-intmap-pairs (asm-function-blocks after))]
                  [ins (in-pvector (basic-block-instructions (cdr kv)))]
                  #:when (ast-ins? ins)
                  [ud (in-value (extract-use-def ins))]
                  [n (in-list (append (gprs (use-def-flat-uses ud)) (gprs (use-def-flat-defs ud))))])
      n))
  (define clobbered (fn-call-clobbers after contracts 'gpr))
  (define saved
    (for/list ([n (in-intbits (contract-preserved abi 'gpr))]
               #:when (or (set-member? mentioned n) (intbits-ref clobbered n)))
      n))
  (define owner-pairs (fn-get-info before 'context-owners '()))
  (finfo name before after abi (and (fn-get-info before 'export #f) #t) own
         defs saved
         (lambda (r) (owners-of owner-pairs r))))

(define (local-label? fn l) (and (fn-get-id fn l) (not (eq? l (asm-function-name fn)))))

;; 列表里的 / .save all 存的寄存器里属于 regs 的
(define (directive-regs st f regs)
  (define args (ast-directive-args st))
  (define spec (and (pair? args) (car args)))
  (define (gpr-number r)
    (and (ast-reg? r) (eq? (register-kind-file (ast-reg-kind r)) 'gpr)
         (case (ast-reg-id r) [(fp) 29] [(lr) 30] [else (ast-reg-id r)])))
  (cond
    ;; .save all 总是存 x29、x30 (save-load.rkt)
    [(eq? spec 'all) (filter (lambda (r) (or (memv r '(29 30)) (memv r (finfo-saved f)))) regs)]
    [(list? spec)
     (for*/list ([r (in-list spec)]
                 [n (in-value (gpr-number r))]
                 #:when (memv n regs))
       n)]
    [else '()]))

;; 状态: hash, 键 r (寄存器)、(save . r) (.save 的槽)、(frame . r) (手写存到帧里的; 入口处是
;; unstored: 这条路径上还没有存过 r)
(define unstored 'unstored)
(define (state-join a b)
  (cond
    [(not a) b]
    [else (for/fold ([a a]) ([(k v) (in-hash b)]) (hash-set a k (set-union v (hash-ref a k (set)))))]))

;; fns: ((分配之前 . 分配之后) ...); preemptible: ELF 上可以被抢占的函数名
;; -> (values 错误 警告), 文本的表
(define (context-flow-findings fns contracts preemptible)
  (define regs
    (sort (remove-duplicates
           (for*/list ([p (in-list fns)]
                       [n (in-list (append (fn-get-info (car p) 'file-context-regs '())
                                           (fn-get-info (car p) 'context-regs '())))]
                       #:unless (eqv? n 29))
             n))
          <))
  (cond
    [(null? regs) (values '() '())]
    [else
     (define infos
       (for/list ([p (in-list fns)]) (make-finfo (car p) (cdr p) contracts)))
     (define field-names
       (for*/fold ([h (hasheqv)]) ([f (in-list infos)]
                                   [p (in-list (append (fn-get-info (finfo-before f) 'inlined-context-fields '())
                                                       (fn-get-info (finfo-before f) 'context-fields '())))])
         (hash-set h (car p) (cdr p))))
     (define by-name (for/hasheq ([f (in-list infos)]) (values (finfo-name f) f)))
     (define none (hasheqv))
     (define cache (make-hasheq))
     (define-values (exits reads)
       (let loop ([exits (hasheq)] [reads (hasheq)])
         (define-values (exits* reads*)
           (for/fold ([ex exits] [rd reads]) ([f (in-list infos)])
             (define-values (x r) (flow f regs by-name contracts preemptible ex rd void cache))
             (values (hash-set ex (finfo-name f) x) (hash-set rd (finfo-name f) r))))
         (if (and (equal? exits exits*) (equal? reads reads*))
             (values exits reads)
             (loop exits* reads*))))
     (define errors '())
     (define warnings '())
     (define (add! level msg)
       (if (eq? level 'error)
           (unless (member msg errors) (set! errors (cons msg errors)))
           (unless (member msg warnings) (set! warnings (cons msg warnings)))))
     (for ([f (in-list infos)])
       (flow f regs by-name contracts preemptible exits reads
             (lambda (loc r origins via) (report f loc r origins via by-name field-names add!))
             cache)
       (check-exported f (hash-ref exits (finfo-name f) none) by-name field-names add!))
     (values (reverse errors) (reverse warnings))]))

;; 一个函数的前向数据流。exits / reads: 各函数的摘要; read!: 每个读字段的位置 (位置 寄存器 来源 被调方)
;; -> (values 出口的来源 (hasheqv r -> set) 读到入口值的字段 (hasheqv r -> 途中的来源))
(define (flow f regs by-name contracts preemptible exits reads read! cache)
  (define fn (finfo-after f))
  (define me (finfo-name f))
  (define own (finfo-own f))
  (define (own? r) (and (memv r own) #t))
  (define exit-state (hasheqv))
  (define entry-reads (hasheqv))
  (define ret-regs (gpr-slots (call-contracts-return-reads contracts me)))

  (define (exit! st)
    (set! exit-state
          (for/fold ([h exit-state]) ([r (in-list regs)])
            (define os
              (for/set ([o (in-set (hash-ref st r))])
                (if (and (memv r ret-regs) (or (equal? o `(virtual ,me)) (equal? o `(hand ,me)))) `(ret ,me) o)))
            (hash-set h r (set-union os (hash-ref h r (set)))))))
  (define (note-read! loc r origins via)
    (read! loc r origins via)
    (when (set-member? origins entry)
      (define old (hash-ref entry-reads r #f))
      ;; 常见的是读到纯粹的入口值而这个字段已经记下: 不建集合
      (cond
        [(not (any-kind? origins 'call 'plt 'lost))
         (unless old (set! entry-reads (hash-set entry-reads r (set))))]
        [else
         (define extra
           (for/set ([o (in-set origins)] #:when (and (pair? o) (memq (car o) '(call plt lost)))) o))
         (unless (and old (subset? extra old))
           (set! entry-reads (hash-set entry-reads r (if old (set-union old extra) extra))))])))

  ;; 把控制交给 t (#f: 间接) 之后的状态。direct?: 按名字的转移 (链接器可以插 stub)
  (define (transfer-to t ins st direct?)
    (define loc (ast-ins-loc ins))
    (define site (loc-call-site loc))
    (define outs (and site (call-site-outs site)))
    (define arg-regs (if site (gpr-slots (call-contracts-arg-reads contracts t)) '()))
    (define known (and t (hash-ref exits t #f)))
    (define in-file? (and t (hash-has-key? by-name t)))
    ;; 参数槽恰是字段的寄存器而实参就是这个字段时没有搬移, 被调方把字段的值当参数读
    (for ([r (in-list arg-regs)] #:when (own? r))
      (define os (hash-ref st r))
      (unless (own-call-value? os site)
        (note-read! loc r os #f)))
    (define st1
      (for/fold ([st st]) ([r (in-list regs)])
        (cond
          [(memv r arg-regs) (hash-set st r (set `(write ,me)))]     ; .call 摆好的参数
          [(and direct? (memv r '(16 17)) (not (call-contracts-local-function? contracts t)))
           (hash-set st r (set `(stub ,me ,loc ,t)))]
          [(and direct? (memv r '(16 17)) (memq t preemptible))
           (hash-set st r (set-add (hash-ref st r) `(plt ,me ,loc ,t)))]
          [else st])))
    (cond
      [in-file?
       (for ([(r tags) (in-hash (hash-ref reads t (hasheqv)))])
         (note-read! loc r (set-union (hash-ref st1 r) tags) t))
       (for/fold ([st2 st1]) ([r (in-list regs)])
         (define os
           (for/fold ([acc (set)]) ([o (in-set (if known (hash-ref known r (set)) (set)))])
             ;; 被调方没有改: 是调用之前的, 含 .call 的参数搬移写进来的
             (cond [(eq? o entry) (set-union acc (hash-ref (if (memv r arg-regs) st st1) r))]
                   [(and outs (memv r outs)) (set-add acc `(write ,me))]
                   [(and site (kind? o 'ret)) (set-add acc `(slot ,me ,loc ,t ,site))]
                   [else (set-add acc o)])))
         (hash-set st2 r os))]
      [else
       (define unpreserved (abi-unpreserved (contract-of contracts t) 'gpr))
       (define rets (cons 1 (gpr-slots (call-contracts-return-reads contracts t))))
       (for/fold ([st2 st1]) ([r (in-list regs)])
         (cond
           [(not (intbits-ref unpreserved r)) st2]
           [(memv r rets) (hash-set st2 r (set `(ret ,t)))]
           [(any-kind? (hash-ref st1 r) 'stub) st2]
           [else (hash-set st2 r (set-add (hash-ref st1 r) `(call ,me ,loc ,t)))]))]))

  ;; 间接的转移: 到文件之外 (按平台契约), 或到构建里取了地址的任何一个函数
  (define (transfer-indirect ins st direct?)
    (for/fold ([acc (transfer-to #f ins st direct?)])
              ([t (in-list (call-contracts-indirect-targets contracts))] #:when (hash-has-key? by-name t))
      (state-join acc (transfer-to t ins st #f))))

  (define (step st0 ins)
    (cond
      [(and (ast-directive? ins) (eq? (ast-directive-kind ins) 'save!))
       (for/fold ([st st0]) ([r (in-list (directive-regs ins f regs))])
         (hash-set st (cons 'save r) (hash-ref st r)))]
      [(and (ast-directive? ins) (eq? (ast-directive-kind ins) 'load!))
       (define all? (let ([a (ast-directive-args ins)]) (and (pair? a) (eq? (car a) 'all))))
       (for/fold ([st st0]) ([r (in-list (directive-regs ins f regs))])
         (define saved (hash-ref st (cons 'save r) #f))
         (cond
           [(not saved) st]
           [else
            ;; 列表里写出这个寄存器的是有意恢复; 导出的函数恢复它是对 C 调用者的义务
            (define overwritten (set-subtract (hash-ref st r) saved))
            (define lost?
              (and all? (not (finfo-exported? f))
                   (any-kind? overwritten 'write)))
            (hash-set st r (if lost? (set-add saved `(lost ,me ,(set-member? overwritten `(write ,me)))) saved))]))]
      [(not (ast-ins? ins)) st0]
      [(self-move? ins) st0]
      [else
       (define info (ins-info cache regs ins))
       (define loc (ast-ins-loc ins))
       (define site (loc-call-site loc))
       (define defs (insinfo-defs info))
       (define uses (insinfo-uses info))
       (define frame? (insinfo-frame? info))
       (define store? (and frame? (null? defs)))
       ;; 读字段的只有 import 了上下文的函数: 别的函数里 x0 一类是参数、返回值 (内联进来的这种函数的
       ;; 指令也是)。存到自己的帧里可以只是替调用方保存, 不算读入口的值。.call 的搬移读它自己放进槽里的
       ;; 值 (返回值搬到出参) 不是读字段。返回按 x30 跳转由 check-return-address! 查
       (for ([r (in-list uses)] #:when (own? r))
         (define os (hash-ref st0 r))
         (unless (or (inlined-stranger ins r) (own-call-value? os site)
                     (and (eqv? r 30) (function-return? ins)))
           ((if store? read! note-read!) loc r os #f)))
       (define st1
         (if store?
             (for/fold ([st st0]) ([r (in-list uses)])
               (hash-set st (cons 'frame r) (hash-ref st r)))
             st0))
       (define st2
         (for/fold ([st st1]) ([r (in-list defs)])
           (define outs (and site (call-site-outs site)))
           (define hand? (or (own? r) (set-member? (finfo-hand-defs f) r)))
           ;; 这条指令按名字写 r 时的来源
           (define fresh
             (cond
               [(not hand?) `(virtual ,me)]
               [(inlined-write ins r ((finfo-owners f) r))]
               [(own? r) `(write ,me)]
               [else `(hand ,me)]))
           (hash-set
            st r
            (cond
              [(and outs (memv r outs)) (set `(write ,me))]
              [site (set (if (own? r) `(slot ,me ,loc #f ,site) `(virtual ,me)))]
              ;; 从帧里装载: 这条路径上存过 r 时是存下的值 (帧里的位置不比对); 没有存过的路径上是
              ;; 这条指令写的新值, 不当作恢复
              [(and frame? hand?)
               (define os (hash-ref st1 (cons 'frame r)))
               (if (set-member? os unstored) (set-add (set-remove os unstored) fresh) os)]
              [else (set fresh)]))))
       ;; x30 上的字段: 返回、尾调用按它跳转; 调用把返回地址写进去
       (define (check-return-address! st)
         (when (and (memv 30 regs) (own? 30))
           (read! loc 30 (hash-ref st 30) 'return)))
       (define st3
         (if (and (memv 30 regs) (call-instruction? ins)) (hash-set st2 30 (set `(retaddr ,me ,loc))) st2))
       (cond
         [(call-instruction? ins)
          (define t (and (eq? (ast-ins-mnemonic ins) 'bl) (direct-call-target ins)))
          (cond
            [(and t (local-label? fn t)) st3]                ; 函数内子程序
            [t (transfer-to t ins st3 #t)]
            [else (transfer-indirect ins st3 (eq? (ast-ins-mnemonic ins) 'bl))])]
         [(function-return? ins) (check-return-address! st2) (exit! st2) st2]
         [(tail-call-target ins (lambda (l) (and (fn-get-id fn l) #t)))
          => (lambda (t) (check-return-address! st2) (exit! (transfer-to t ins st2 #t)) st2)]
         ;; 函数里有取地址的标号时 br 也可以是跳转表: 到标号的后继在控制流图里, 这里另按转移出函数算
         [(indirect-jump? ins)
          (check-return-address! st2)
          (exit! (transfer-indirect ins st2 #f))
          st2]
         [else st2])]))

  (define start (asm-function-entry fn))
  (when start
    (define in (make-hasheqv))
    (define (key b) (if (bb-id? b) (bb-id-val b) b))
    (hash-set! in (key start)
               (for*/hash ([r (in-list regs)] [kv (in-list (list (cons r only-entry) (cons (cons 'frame r) (set unstored))))])
                 (values (car kv) (cdr kv))))
    ;; read! 在数据流稳定之后再做一遍时才报: 途中的状态不完整。note-read! 的集合只增, 不影响
    (define saved-read! read!)
    (set! read! void)
    (let loop ([work (list (key start))])
      (unless (null? work)
        (define k (car work))
        (define out
          (for/fold ([st (hash-ref in k)]) ([ins (in-pvector (basic-block-instructions (fn-get-block fn k)))])
            (step st ins)))
        (loop
         (for/fold ([acc (cdr work)]) ([s (in-list (fn-successors fn k))] #:when s)
           (define old (hash-ref in (key s) #f))
           (define new (state-join old out))
           (cond [(equal? old new) acc]
                 [else (hash-set! in (key s) new) (if (memv (key s) acc) acc (append acc (list (key s))))])))))
    (set! read! saved-read!)
    (unless (eq? read! void)
      (for ([k (in-list (sort (hash-keys in) <))])
        (for/fold ([st (hash-ref in k)]) ([ins (in-pvector (basic-block-instructions (fn-get-block fn k)))])
          (step st ins)))))
  (values exit-state entry-reads))

;; ------------------------------------------------------------
;; 报告
;; ------------------------------------------------------------

(define (loc->text loc)
  (if (and (srcloc? loc) (srcloc-line loc)) (format "~a:~a" (srcloc-source loc) (srcloc-line loc)) "?"))
(define (callee-text t) (if t (format "~a" t) "间接调用的函数"))

(define (report f loc r origins via by-name field-names add!)
  (if (eq? via 'return)
      (report-return f loc r origins field-names add!)
      (report-read f loc r origins via by-name field-names add!)))

;; import 了 x30 上的字段的函数在 loc 返回或尾调用: x30 须是入口的返回地址
(define (report-return f loc r origins field-names add!)
  (define others (for/list ([o (in-set origins)] #:when (and (pair? o) (not (kind? o 'lost)))) o))
  (unless (null? others)
    (add! 'error
          (format "~a: 函数 ~a 在这里返回 (或尾调用), 按 x30 跳转, 而 x30 (上下文字段 '~a') 不是入口的返回地址: ~a。x30 上的字段用完之后要从帧里装载回返回地址 (.save 存了它), 或把字段绑到别的寄存器"
                  (loc->text loc) (finfo-name f) (hash-ref field-names r "?")
                  (string-join
                   (sort (remove-duplicates
                          (for/list ([o (in-list others)])
                            (case (car o)
                              [(retaddr) (format "~a 处的调用写的返回地址" (loc->text (caddr o)))]
                              [(write) (format "~a 写的字段值" (cadr o))]
                              [else (format "~s" o)])))
                         string<?)
                   "、")))))

(define (report-read f loc r origins via by-name field-names add!)
  ;; 读到的全是入口的值时没有可报的: 不建表、不组装文本 (每条指令的每个字段都走这里)
  (when (for/or ([o (in-set origins)]) (pair? o))
    (report-read* f loc r origins (for/list ([o (in-set origins)] #:when (pair? o)) o)
                  via by-name field-names add!)))

(define (report-read* f loc r origins causes via by-name field-names add!)
  (define me (finfo-name f))
  ;; 多数读不出消息 (来源是本函数自己写的字段值): 位置的文本只在真要报的时候组装
  (define (where)
    (format "~a: 函数 ~a ~a上下文字段 '~a' (x~a)" (loc->text loc) me
            (if via (format "调用的 ~a 读" via) "读") (hash-ref field-names r "?") r))
  (define written? (any-kind? origins 'write 'hand 'ret))
  (define remedy "把字段绑到别的寄存器, 或让改写它的函数保存并恢复它 (.save / .restore 列出这个寄存器)")
  ;; 消息按来源排序 (同一个读的几条消息顺序固定); 只有一个来源时不排
  (for ([o (in-list (if (null? (cdr causes))
                        causes
                        (sort causes string<? #:key (lambda (o) (format "~s" o)))))])
    (define (say level fmt . args) (add! level (format "~a, ~a" (where) (apply format fmt args))))
    (case (car o)
      [(retaddr)
       (say 'error "而 ~a 处的调用把返回地址写进 x~a, 字段的值已被改写。x30 上的字段只能在一个函数里、两次调用之间用 (值传不到别的函数); 把字段绑到别的寄存器"
            (loc->text (caddr o)) r)]
      [(virtual)
       (say 'error "而函数 ~a 没有 import 含这个字段的上下文, 分配器把它的虚拟寄存器分到了 x~a, 字段的值已被改写。给 ~a import 这个上下文 (字段的寄存器就不再分配), 或~a"
            (cadr o) r (cadr o) remedy)]
      [(slot)
       (say 'error "而 ~a 处的 .call 把参数或返回值放在 x~a, 字段的值已被改写。~a" (loc->text (caddr o)) r "把字段绑到别的寄存器, 或在 .call 之前把值存到虚拟寄存器")]
      [(stub)
       (say 'error "而 ~a 处到 ~a 的转移离开本文件 (或目标是导出的弱定义), 链接器可以在途中插入 stub 或跳板, 它们改写 x16、x17。把字段绑到别的寄存器"
            (loc->text (caddr o)) (callee-text (cadddr o)))]
      [(plt)
       (say 'warning "而 ~a 处调用的 ~a 是导出的默认可见性的符号, 链接进 ELF 共享库时可以被抢占, 这条调用经 PLT, PLT 改写 x16、x17。给 ~a 写 visibility=hidden, 或把字段绑到别的寄存器"
            (loc->text (caddr o)) (cadddr o) (cadddr o))]
      [(call)
       (when (or (any-kind? origins 'write 'hand) (finfo-exported? f))
         (say 'warning "它在 ~a 处的调用之前就写好了, 而 ~a 按它的调用约定可以改写 x~a: 调用之后是原来的值还是被调方留下的值, 汇编器分不出。要原来的值时先存到虚拟寄存器或 callee-saved 的字段"
              (loc->text (caddr o)) (callee-text (cadddr o)) r))]
      [(hand)
       (unless (eq? (cadr o) me)
         (say 'warning "而函数 ~a 没有 import 含这个字段的上下文, 手写的指令写了 x~a: 汇编器分不出它是给字段赋值还是当临时寄存器用。给 ~a import 这个上下文并按字段名写, 或换别的寄存器"
              (cadr o) r (cadr o)))]
      [(write)
       (define g (hash-ref by-name (cadr o) #f))
       (define mine ((finfo-owners f) r))
       (define theirs (cond [(pair? (cddr o)) (caddr o)]
                            [(and g (not (eq? g f))) ((finfo-owners g) r)]
                            [else '()]))
       (when (and (memv r (finfo-own f)) (pair? mine) (pair? theirs)
                  (not (ormap (lambda (c) (memq c mine)) theirs)))
         (say 'warning "而函数 ~a 按另一个上下文 ~a 的字段写了 x~a。两个上下文的字段占用同一个寄存器, 改用不同的寄存器, 或 import 同一个上下文"
              (cadr o) (string-join (map symbol->string theirs) "、") r))]
      [(lost)
       (define g (cadr o))
       (define who (if (caddr o) (format "函数 ~a 写了这个字段, 又由" g) (format "函数 ~a 调用的函数写了这个字段, 又由 ~a 的" g g)))
       (cond
         [written?
          (say 'warning "而~a .restore all 恢复成入口的值: 这里读到的是调用 ~a 之前的值。要 ~a 写的值时, 它的 .save 改成显式列表, 不列 x~a; 有意恢复时在列表里写出 x~a"
               who g g r r)]
         [(and (finfo-exported? f) (memv r (for/list ([n (in-intbits (contract-preserved (finfo-abi f) 'gpr))]) n)))
          (say 'error "而~a .restore all 恢复成入口的值, 之前没有别的函数写过它: 读到的是 C 调用者的 x~a。~a 的 .save 改成显式列表, 不列 x~a"
               who r g r)]
         [else (void)])]
      [else (void)])))

;; 导出的函数返回时, 文件里任何一个 library 上下文的 callee-saved 字段须是入口的值: 入口的值 (含
;; .restore 恢复的、从帧里装载回存下的值的) 之外的来源都是错误, 不论是族内函数写的、别的上下文的函数
;; 写的、没有 import 上下文的函数分配或手写的、外部函数按契约改写的。只属于 process / signal 上下文的
;; 寄存器不查 (有意跨库保留)。函数体自己用到的字段由 apply-contexts.rkt 查 (L1)。
;; 没有 import 上下文的本函数手写的是警告, 与 lost-callee-saved 同一级 (手写约定的函数存在);
;; lost-callee-saved 不查上下文字段的寄存器, 这里替它查, 帧里存过的才算恢复
(define (check-exported f exit by-name field-names add!)
  (when (finfo-exported? f)
    (define me (finfo-name f))
    (define kept (contract-preserved (finfo-abi f) 'gpr))
    (define library (fn-get-info (finfo-before f) 'file-library-saved '()))
    (define (cause o r)
      (and (memv r library)
           (case (car o)
             [(write hand)
              (and (not (and (eq? (car o) 'hand) (eq? (cadr o) me)))
                   (format "~a 写成上下文字段 '~a' 的值" (cadr o) (hash-ref field-names r "?")))]
             [(lost) #f]
             [else
              (case (car o)
                [(virtual) (format "~a 里分配器分到这个寄存器的值改写 (~a 没有 import 含字段 '~a' 的上下文)"
                                   (cadr o) (cadr o) (hash-ref field-names r "?"))]
                [(call) (format "~a 处调用的 ~a 改写 (它的契约不保住 x~a)" (loc->text (caddr o)) (callee-text (cadddr o)) r)]
                [(slot) (format "~a 处 .call 的参数或返回值改写" (loc->text (caddr o)))]
                [(ret) (format "~a 的返回值改写" (cadr o))]
                [else (format "~s 改写" o)])])))
    (for* ([(r origins) (in-hash exit)]
           #:when (and (<= 19 r 28) (intbits-ref kept r)))
      (define causes
        (sort (remove-duplicates
               (for*/list ([o (in-set origins)] #:when (pair? o) [c (in-value (cause o r))] #:when c) c))
              string<?))
      (when (and (memv r library) (set-member? origins `(hand ,me)))
        (add! 'warning
              (format "~a: 导出函数 ~a 返回时 callee-saved 寄存器 x~a 不是入口的值: 它自己的手写指令改写了 x~a (文件里的上下文字段 '~a' 也在这个寄存器上, 它没有 import), 没有 .save, 也没有在这条路径上存到帧里再装载回来。写 .save / .restore; 有意交给调用方时 import 这个上下文, 或写 abi=naked"
                      (loc->text (fn-get-info (finfo-before f) 'function-loc #f))
                      me r r (hash-ref field-names r "?"))))
      (unless (null? causes)
        (add! 'error
              (format "~a: 导出函数 ~a 返回时 callee-saved 寄存器 x~a (上下文字段 '~a') 不是入口的值: 已被 ~a, ~a 没有恢复它, 调用者的 x~a 被改。在 ~a 的 .save / .restore 列表里列出 x~a (.save all 只存函数体自己用到的)"
                      (loc->text (fn-get-info (finfo-before f) 'function-loc #f))
                      me r (hash-ref field-names r "?") (string-join causes "、") me r me r))))))
