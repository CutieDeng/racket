#lang racket/base

;; ============================================================
;; grammar/util/reg-constraints.rkt - 虚拟寄存器的编号约束 (纯)
;; ============================================================
;;
;; 校验时虚拟寄存器按出现序取替代编号 (print.rkt), 编号上的约束对它们恒过: 字段比
;; 寄存器堆窄 (MUL 按元素 .H 的 <Vm> 只有 4 位 → V0-V15; SVE 按元素的 <Zm> 3 位)、
;; 成对 (CASP <Xs>, <X(s+1)> 偶数起的连续两个)、对齐 (SME2 多向量列表)。分配出的
;; 物理寄存器可能不合法 (评审 1 R1-11)。
;;
;; register-constraints: grammar × ast-ins -> 约束表, 每项
;;   (list 'range reg 可取编号表)          单个虚拟寄存器操作数
;;   (list 'group (reg ...) 首个可取编号表) 几个操作数或一个寄存器列表, 取连续编号
;;   (list 'distinct reg reg)              两个操作数 (至少一个虚拟) 须为不同寄存器
;;                                         (reg-relations.rkt: 写回基址、STXR 状态、
;;                                         LDP 目的、MOPS; 评审 2 U-6/V-2)
;; reg 为 AST 里的 ast-reg (虚拟)。求法: 其余虚拟寄存器放在不冲突的编号, 逐个试编号,
;; 按 MRS 匹配与取值检查判定 (instruction-match)。只对 register-constrained?
;; 的编码求 (字段窄于寄存器堆或有序列), 其余返回空表。

(require racket/list
         racket/match
         "../../parser/util/ast.rkt"
         "grammar.rkt"
         "check.rkt"
         "match.rkt"
         "roles.rkt"
         "reg-relations.rkt"
         "use-def.rkt")

(provide register-number-constrained?
         register-constrained?
         register-constraints)

(define (register-class kind) (register-kind-file kind))

(define (class-size cls) (case cls [(gpr) 31] [(predicate) 16] [(fpr) 32]))

;; 编码的寄存器编号受字段宽度或序列约束
(define (register-number-constrained? e)
  (define fixed (encoding-fixed e))
  (define widths (encoding-widths e))
  (define (free-bits f)
    (cond [(assoc f fixed) => (lambda (p) (for/sum ([c (in-string (cdr p))]) (if (char=? c #\x) 1 0)))]
          [(assoc f widths) => cdr]
          [else 0]))
  (or (positive? (hash-count (sequence-displays (encoding-encoded-in e))))
      (for/or ([d+fs (in-list (encoding-encoded-in e))])
        (define regs (filter register-field? (cdr d+fs)))
        (and (pair? regs)
             (< (apply + (map free-bits regs))
                (if (regexp-match? #rx"^P" (car regs)) 4 5))))))

;; 编码对虚拟寄存器有约束: 编号受限, 或有须为不同寄存器的操作数
(define (register-constrained? e)
  (or (register-number-constrained? e) (distinct-registers-encoding? (encoding-id e))))

;; 操作数里的虚拟寄存器单元: (list 'one 操作数位置 reg) 或 (list 'list 操作数位置 (reg ...))
(define (units ins)
  (for/fold ([acc '()] #:result (reverse acc))
            ([op (in-list (ast-ins-operands ins))] [i (in-naturals)])
    (cond
      [(and (ast-reg? op) (symbol? (ast-reg-id op))) (cons (list 'one i op) acc)]
      [(and (ast-reglist? op) (ormap (lambda (r) (symbol? (ast-reg-id r))) (ast-reglist-regs op)))
       (cons (list 'list i (ast-reglist-regs op)) acc)]
      [else acc])))

(define (vkey r) (cons (register-class (ast-reg-kind r)) (ast-reg-id r)))

;; 把虚拟寄存器按 assign (vkey -> 编号) 换成物理寄存器
(define (substitute ins assign)
  (define (sub r)
    (cond [(and (ast-reg? r) (hash-ref assign (vkey r) #f))
           => (lambda (n) (struct-copy ast-reg r [id n]))]
          [else r]))
  (struct-copy ast-ins ins
               [operands
                (for/list ([op (in-list (ast-ins-operands ins))])
                  (cond
                    [(ast-reg? op) (sub op)]
                    [(ast-reglist? op) (struct-copy ast-reglist op [regs (map sub (ast-reglist-regs op))])]
                    [(ast-mem? op) (struct-copy ast-mem op [base (sub (ast-mem-base op))]
                                                [offset (sub (ast-mem-offset op))])]
                    [else op]))]))

(define (all-virtual-keys ins)
  (define (regs op)
    (cond [(ast-reg? op) (list op)]
          [(ast-reglist? op) (ast-reglist-regs op)]
          [(ast-mem? op) (filter ast-reg? (list (ast-mem-base op) (ast-mem-offset op)))]
          [else '()]))
  (remove-duplicates
   (for*/list ([op (in-list (ast-ins-operands ins))] [r (in-list (regs op))]
               #:when (symbol? (ast-reg-id r)))
     (vkey r))))

(define (physical-numbers ins)
  (define (regs op)
    (cond [(ast-reg? op) (list op)]
          [(ast-reglist? op) (ast-reglist-regs op)]
          [(ast-mem? op) (filter ast-reg? (list (ast-mem-base op) (ast-mem-offset op)))]
          [else '()]))
  (for*/fold ([h (hash)])
             ([op (in-list (ast-ins-operands ins))] [r (in-list (regs op))]
              #:when (exact-integer? (ast-reg-id r)))
    (hash-update h (register-class (ast-reg-kind r)) (lambda (l) (cons (ast-reg-id r) l)) '())))

;; fixed: vkey -> 编号 (正在试的单元); 其余虚拟寄存器取不冲突的编号, 寄存器列表
;; 取连续的一段
(define (complete-assignment ins fixed)
  (define taken0
    (for/fold ([h (physical-numbers ins)]) ([(k n) (in-hash fixed)])
      (hash-update h (car k) (lambda (l) (cons n l)) '())))
  (define (free? taken cls n) (not (memv n (hash-ref taken cls '()))))
  ;; 先放列表
  (define-values (assign1 taken1)
    (for/fold ([assign fixed] [taken taken0])
              ([u (in-list (units ins))]
               #:when (eq? (car u) 'list)
               #:unless (for/or ([r (in-list (caddr u))]) (hash-ref fixed (vkey r) #f)))
      (define regs (caddr u))
      (define cls (register-class (ast-reg-kind (car regs))))
      (define k (length regs))
      (define start
        (for/first ([n (in-range (- (class-size cls) k -1))]
                    #:when (for/and ([j (in-range k)]) (free? taken cls (+ n j))))
          n))
      (for/fold ([assign assign] [taken taken])
                ([r (in-list regs)] [j (in-naturals)])
        (define n (+ (or start 0) j))
        (values (hash-set assign (vkey r) n)
                (hash-update taken cls (lambda (l) (cons n l)) '())))))
  (for/fold ([assign assign1] [taken taken1] #:result assign)
            ([k (in-list (all-virtual-keys ins))] #:unless (hash-ref assign1 k #f))
    (define cls (car k))
    (define n (for/first ([i (in-range (class-size cls))] #:when (free? taken cls i)) i))
    (values (hash-set assign k (or n 0))
            (hash-update taken cls (lambda (l) (cons n l)) '()))))

(define (valid? g ins fixed)
  (define-values (e binds spans) (instruction-match g (substitute ins (complete-assignment ins fixed))))
  (and e #t))

;; 寄存器列表或一串操作数 regs 取 n, n+1, ... 时能通过的 n
(define (allowed-starts g ins regs)
  (define cls (register-class (ast-reg-kind (car regs))))
  (define k (length regs))
  (for/list ([n (in-range (class-size cls))]
             #:when (<= (+ n k) (class-size cls))
             #:when (let ([fixed (for/fold ([h (hash)]) ([r (in-list regs)] [j (in-naturals)])
                                   (hash-set h (vkey r) (+ n j)))])
                      ;; 同一虚拟寄存器在列表里出现两次时不能取两个号
                      (and (= (hash-count fixed) (length (remove-duplicates (map vkey regs))))
                           (valid? g ins fixed))))
    n))

;; 序列: 同名带序号的 display 落在不同操作数上 (CASP <Xs>, <X(s+1)>) -> 操作数位置表 (按序号)
(define (sequence-operand-groups e binds spans)
  (define seq (sequence-displays (encoding-encoded-in e)))
  (define (operand-of b)
    (for/first ([sp (in-list spans)] [i (in-naturals)]
                #:when (and (< (binding-start b) (cdr sp)) (> (binding-end b) (car sp))))
      i))
  (define by-field
    (for/fold ([h (hash)]) ([b (in-list binds)])
      (define s (hash-ref seq (binding-display b) #f))
      (define i (and s (operand-of b)))
      (if i (hash-update h (caddr s) (lambda (l) (cons (cons (car s) i) l)) '()) h)))
  (for/list ([(f l) (in-hash by-field)]
             #:when (> (length (remove-duplicates (map cdr l))) 1))
    (map cdr (sort (remove-duplicates l) < #:key car))))

;; 绑定所在的操作数里的寄存器: 寄存器操作数本身, 内存操作数的基址 (<Xn|SP>)
(define (binding-register b spans ins)
  (for/first ([span (in-list spans)]
              [op (in-list (ast-ins-operands ins))]
              #:when (and (>= (binding-start b) (car span)) (<= (binding-end b) (cdr span))))
    (cond
      [(ast-reg? op) op]
      [(and (ast-mem? op) (equal? (binding-display b) "<Xn|SP>") (ast-reg? (ast-mem-base op)))
       (ast-mem-base op)]
      [else #f])))

(define (distinct-constraints e binds spans ins)
  (for*/list ([r (in-list (distinct-register-pairs (encoding-id e) binds))]
              [a (in-value (binding-register (car r) spans ins))]
              [b (in-value (binding-register (cadr r) spans ins))]
              #:when (and a b (or (symbol? (ast-reg-id a)) (symbol? (ast-reg-id b)))))
    (list 'distinct a b)))

(define (register-constraints g ins)
  (define-values (e binds spans) (instruction-match g ins))
  (cond
    [(or (not e) (not (register-constrained? e))) '()]
    [(not (register-number-constrained? e)) (distinct-constraints e binds spans ins)]
    [else
     (define us (units ins))
     (define seq-groups
       (for/list ([idxs (in-list (sequence-operand-groups e binds spans))]
                  #:when (for/and ([i (in-list idxs)]) (assv-unit i us 'one)))
         (for/list ([i (in-list idxs)]) (caddr (assv-unit i us 'one)))))
     (define in-seq (apply append seq-groups))
     (append
      (distinct-constraints e binds spans ins)
      (for/list ([regs (in-list seq-groups)])
        (list 'group regs (allowed-starts g ins regs)))
      (for*/list ([u (in-list us)]
                  #:unless (and (eq? (car u) 'one) (memq (caddr u) in-seq))
                  [regs (in-value (if (eq? (car u) 'one) (list (caddr u)) (caddr u)))]
                  [ok (in-value (allowed-starts g ins regs))]
                  #:unless (= (length ok)
                              (- (class-size (register-class (ast-reg-kind (car regs)))) (length regs) -1)))
        (if (eq? (car u) 'one)
            (list 'range (car regs) ok)
            (list 'group regs ok))))]))

(define (assv-unit i us kind)
  (for/first ([u (in-list us)] #:when (and (= (cadr u) i) (eq? (car u) kind))) u))
