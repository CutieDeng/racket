#lang racket/base

;; ============================================================
;; pipeline/util/regalloc/value-copy.rkt - 值复制 (transparent move) 判定 (纯)
;; ============================================================
;;
;; 一条传送 `mov d, s` 是值复制, 当且仅当传送之后 d 与 s 在函数里能被读到的位一样:
;; 传送宽度为 W 位 (mov w 32、mov x 64、fmov s 32、mov v.16b 128 ...), d 与 s 在函数里
;; 出现过的每个视图都不宽于 W (传送本身的视图也算)。这时 d 与 s 能被读到的只有低 W 位,
;; 传送把低 W 位原样复制。
;;
;; 值复制有两个用处, 依据是同一条:
;;   1. 干涉图: 传送处 d 的定义不与 s 连边 (Chaitin 的 move 规则)。d 与 s 在下一次
;;      定义其中之一之前能读到的位相同, 放进同一寄存器不改变任何读; 之后的定义处照常
;;      与另一个连边。原先不分传送, s 在传送后还活跃时两者必干涉, 合并永远不成。
;;   2. 分配之后 d 与 s 落在同一寄存器时删掉这条传送: 寄存器里已经是 s 的值, d 只读
;;      低 W 位, 与 s 的低 W 位相同。mov w0, w0 这类自传送清高位, emit 不删
;;      (emit.rkt whole-register-self-move?), 这里按函数内的视图证明了高位读不到。
;;
;; 物理寄存器的读者可以在函数之外 (调用、返回、上下文字段), 视图无从统计: 只认整个
;; 寄存器的传送 (mov x、函数里没有 z/p 时的 mov v.16b、不带谓词的 mov z)。
;; sp/zr 不算 (两者的 reg-id 都是 31 号)。

(require racket/list
         racket/pvector
         "../../../parser/util/ast.rkt"
         "../../../semantic/util/control-flow.rkt")

(provide fn-copy-info
         copy-info?
         value-copy?
         value-copy-self-move?)

;; widths: hash (cons class id) -> 位数 | 'vl | 'unknown (虚拟寄存器的最宽视图)
;; scalable?: 函数里出现 z/p/pn
(struct copy-info (widths scalable?))

(define (kind-class kind)
  (case kind
    [(x w) 'gpr]
    [(b h s d q v z) 'fpr]
    [(p pn) 'predicate]
    [else #f]))

;; 向量排列的总宽度; 带下标 (元素) 或不认识的排列为 #f
(define (arrangement-width element)
  (and element
       (let ([e (string-downcase (format "~a" element))])
         (cond
           [(member e '("16b" "8h" "4s" "2d" "1q")) 128]
           [(member e '("8b" "4h" "2s" "1d")) 64]
           [else #f]))))

;; 一次出现读写的位数: 'vl 最宽; 'unknown 表示不能断定 (按最宽处理)
(define (view-width r)
  (define kind (ast-reg-kind r))
  (cond
    [(or (ast-reg-index r) (ast-reg-group-size r) (ast-reg-pred-mode r))
     (if (eq? kind 'z) 'vl 'unknown)]
    [else
     (case kind
       [(x) 64] [(w) 32]
       [(b) 8] [(h) 16] [(s) 32] [(d) 64] [(q) 128]
       [(v) (or (arrangement-width (ast-reg-element r)) 'unknown)]
       [(z p pn) 'vl]
       [else 'unknown])]))

(define (width-rank w)
  (cond [(exact-integer? w) w] [(eq? w 'vl) 1000000] [else 2000000]))

(define (wider a b)
  (if (> (width-rank b) (width-rank a)) b a))

(define (directive-registers args)
  (let loop ([x args])
    (cond
      [(ast-reg? x) (list x)]
      [(pair? x) (append (loop (car x)) (loop (cdr x)))]
      [(vector? x) (loop (vector->list x))]
      [(or (ast-mem? x) (ast-reglist? x) (ast-form? x)) (operand-registers x)]
      [else '()])))

(define (statement-registers stmt)
  (cond
    [(ast-ins? stmt) (append-map operand-registers (ast-ins-operands stmt))]
    [(ast-directive? stmt) (directive-registers (ast-directive-args stmt))]
    [else '()]))

(define (virtual-id? id)
  (and (symbol? id) (not (memq id '(sp zr)))))

(define (fn-copy-info fn)
  (define widths (make-hash))
  (define scalable? #f)
  (fn-for-each-block fn
    (lambda (b)
      (for* ([stmt (in-pvector (basic-block-instructions b))]
             [r (in-list (statement-registers stmt))])
        (define kind (ast-reg-kind r))
        (when (memq kind '(z p pn)) (set! scalable? #t))
        (define class (kind-class kind))
        (when (and class (virtual-id? (ast-reg-id r)))
          (define key (cons class (ast-reg-id r)))
          (hash-set! widths key (wider (hash-ref widths key 0) (view-width r)))))))
  (copy-info widths scalable?))

;; 传送的宽度 W: 两个操作数视图相同、宽度可断定时
(define (copy-width ins)
  (define ops (ast-ins-operands ins))
  (and (= (length ops) 2)
       (andmap ast-reg? ops)
       (let ([d (first ops)] [s (second ops)])
         (define dk (ast-reg-kind d))
         ;; 两个视图相同, 不带下标、组、谓词 (mov z3.s, z3.s[1] 是广播一个元素)
         (and (eq? dk (ast-reg-kind s))
              (equal? (and (ast-reg-element d) (string-downcase (format "~a" (ast-reg-element d))))
                      (and (ast-reg-element s) (string-downcase (format "~a" (ast-reg-element s)))))
              (for/and ([r (in-list ops)])
                (not (or (ast-reg-index r) (ast-reg-group-size r) (ast-reg-pred-mode r))))
              (let ([w (view-width d)])
                (and (not (eq? w 'unknown))
                     (case (ast-ins-mnemonic ins)
                       [(mov) (and (memq dk '(x w v z)) w)]
                       [(fmov) (and (memq dk '(h s d)) w)]
                       [else #f])))))))

;; 一个操作数在宽度 W 的传送里是否只携带低 W 位
(define (operand-fits? info r w)
  (define id (ast-reg-id r))
  (define class (kind-class (ast-reg-kind r)))
  (cond
    [(virtual-id? id)
     (define vw (hash-ref (copy-info-widths info) (cons class id) 'unknown))
     (<= (width-rank vw) (width-rank w))]
    [(exact-integer? id)
     (case class
       [(gpr) (eqv? w 64)]
       [(fpr) (or (eq? w 'vl) (and (eqv? w 128) (not (copy-info-scalable? info))))]
       [else #f])]
    [else #f]))

;; ins (分配前, 含虚拟寄存器) 是值复制
(define (value-copy? info ins)
  (and (ast-ins? ins)
       (let ([w (copy-width ins)])
         (and w
              (eq? (kind-class (ast-reg-kind (first (ast-ins-operands ins))))
                   (kind-class (ast-reg-kind (second (ast-ins-operands ins)))))
              (for/and ([r (in-list (ast-ins-operands ins))])
                (operand-fits? info r w))))))

;; ins 是值复制, 分配后 new-ins 的两个操作数是同一寄存器: 可删
(define (value-copy-self-move? info ins new-ins)
  (and (value-copy? info ins)
       (ast-ins? new-ins)
       (let ([ops (ast-ins-operands new-ins)])
         (and (= (length ops) 2)
              (andmap ast-reg? ops)
              (exact-integer? (ast-reg-id (first ops)))
              (eqv? (ast-reg-id (first ops)) (ast-reg-id (second ops)))
              (eq? (kind-class (ast-reg-kind (first ops)))
                   (kind-class (ast-reg-kind (second ops))))))))
