#lang racket

;; ============================================================
;; syntax/util/operand-check.rkt - 按位置的操作数约束与操作数间关系 (纯)
;; ============================================================
;;
;; 输入是 spec 条目操作数表解析出的约束/关系结构 (constraint.rkt) 与指令的
;; 操作数列表; 依赖元素大小的约束由操作数列表显式决定, 不经动态参数。
;; 位置 1 起 (与 validator 的第 N 个操作数一致)。

(require "../../parser/util/ast.rkt"
         "constraint.rkt"
         "memory-operand.rkt")

(provide resolve-operand-constraint
         operand-constraint-ok?
         relation-violation
         element-bits
         operand-element-bits
         operand-min-element-bits
         reg-identity)

;; ------------------------------------------------------------
;; 元素大小
;; ------------------------------------------------------------

(define (element-bits e)
  (case e
    [(b 8b 16b) 8]
    [(h 4h 8h) 16]
    [(s 2s 4s) 32]
    [(d 1d 2d) 64]
    [(q 1q) 128]
    [else #f]))

;; 寄存器操作数的元素位宽: Z/V 取元素后缀, 标量 b/h/s/d/q 取寄存器宽度
(define (reg-element-bits op)
  (match op
    [(ast-reg (or 'v 'z) _ _ _ element _ _) (element-bits element)]
    [(ast-reg (and kind (or 'b 'h 's 'd 'q)) _ _ _ _ _ _) (element-bits kind)]
    [_ #f]))

;; SVE 逻辑立即数的位宽: 第一个带元素后缀的 Z 寄存器
(define (operand-element-bits operands)
  (for/or ([op (in-list operands)])
    (match op
      [(ast-reg 'z _ _ _ element _ _) (element-bits element)]
      [_ #f])))

;; 立即数移位的元素大小: 各寄存器操作数中最小的元素位宽 (窄化右移取目标,
;; 加宽左移取源)
(define (operand-min-element-bits operands)
  (define known (filter values (map reg-element-bits operands)))
  (and (pair? known) (apply min known)))

;; 向量的字节数 (EXT 的下标上界)
(define (vector-bytes op)
  (match op
    [(ast-reg 'v _ _ _ element _ _)
     (case element
       [(8b 4h 2s 1d) 8]
       [(16b 8h 4s 2d) 16]
       [else #f])]
    [_ #f]))

;; ------------------------------------------------------------
;; 按位置的约束
;; ------------------------------------------------------------

;; 依赖元素大小的约束代入为具体范围; 元素大小未知时原样返回 (判定为不通过)
(define (resolve-operand-constraint c operands)
  (match c
    [(bitmask-imm 'elem) (bitmask-imm (operand-element-bits operands))]
    [(shift-imm dir)
     (define e (operand-min-element-bits operands))
     (cond
       [(not e) c]
       [(eq? dir 'left) (imm-range 0 (sub1 e) 1)]
       [else (imm-range 1 e 1)])]
    [_ c]))

(define (operand-constraint-ok? c value operands)
  (validate-constraint (resolve-operand-constraint c operands) value))

;; ------------------------------------------------------------
;; 操作数间关系
;; ------------------------------------------------------------

;; 寄存器标识 (kind . id); 寄存器列表取各寄存器的标识
(define (reg-identity op)
  (match op
    [(ast-reg kind id _ _ _ _ _) (cons kind id)]
    [(ast-reglist regs _) (map reg-identity regs)]
    [_ #f]))

(define (operand-at operands pos)
  (and (<= 1 pos (length operands)) (list-ref operands (sub1 pos))))

(define (gpr-width op)
  (match op
    [(ast-reg 'x _ _ _ _ _ _) 64]
    [(ast-reg 'w _ _ _ _ _ _) 32]
    [_ #f]))

;; ------------------------------------------------------------
;; 选项操作数
;; ------------------------------------------------------------

;; 位置上的写法 (大写字符串); 形状不适用时 #f (不检查)
(define (choice-literal source op)
  (define (up s) (string-upcase (if (symbol? s) (symbol->string s) (format "~a" s))))
  (match* (source op)
    [('element (ast-reg (or 'v 'z 'p) _ _ _ element _ _)) (and element (up element))]
    [('element (ast-reglist (cons (ast-reg (or 'v 'z 'p) _ _ _ element _ _) _) _)) (and element (up element))]
    [('keyword (ast-shift kind _ _)) (up kind)]
    [('keyword (ast-extend kind _ _)) (up kind)]
    [('keyword (ast-label name _ _ _)) (up name)]
    [('keyword (ast-name name _)) (up name)]
    ;; 条件码: HS/LO 是 CS/CC 的同义写法
    [('keyword (ast-cond code _))
     (match (up code) ["HS" "CS"] ["LO" "CC"] [c c])]
    [('number (ast-imm v _)) (and (exact-integer? v) (number->string v))]
    [('number (ast-shift _ (? exact-integer? v) _)) (number->string v)]
    [('number (ast-extend _ (? exact-integer? v) _)) (number->string v)]
    [(_ _) #f]))

(define (bits-compatible? a b)
  (or (not (= (string-length a) (string-length b)))
      (for/and ([x (in-string a)] [y (in-string b)])
        (or (char=? x y) (char=? x #\x) (char=? y #\x)))))

;; 先查各位置的写法是否为候选之一, 再查共用字段的位串一致
(define (choice-violation entries operands)
  (define-values (picked violation)
    (for/fold ([picked '()] [violation #f])
              ([e (in-list entries)] #:unless violation)
      (match e
        [(list pos source alts)
         (define lit (choice-literal source (operand-at operands pos)))
         (cond
           [(not lit) (values picked #f)]
           [(assoc lit alts)
            => (lambda (a) (values (cons (list pos lit (cdr a)) picked) #f))]
           [else
            (values picked
                    (list 'message
                          (format "第 ~a 个操作数 ~a 不允许, 应为 ~a"
                                  pos (string-downcase lit)
                                  (string-join (map (lambda (a) (string-downcase (car a))) alts) "/"))))])]
        [_ (values picked #f)])))
  (define (describe p) (format "第 ~a 个操作数 ~a" (first p) (string-downcase (second p))))
  (or violation
      (let loop ([ps (reverse picked)])
        (match ps
          ['() #f]
          [(cons a rest)
           (or (for*/or ([b (in-list rest)]
                         [fa (in-list (third a))]
                         [fb (in-value (assoc (car fa) (third b)))]
                         #:when (and fb (not (bits-compatible? (cdr fa) (cdr fb)))))
                 (list 'message (format "~a与~a不匹配" (describe a) (describe b))))
               (loop rest))]))))

;; 违反时返回描述:
;;   (list 'tied 位置0起列表 字段名 ((位置0起 . 标识) ...))   绑定操作数
;;   (list 'message 文本)                                       其他关系
;; 满足 (或操作数形状不适用) 时返回 #f
(define (relation-violation rel operands)
  (match rel
    [(tied-operands groups)
     (for/or ([g (in-list groups)])
       (define positions (cdr g))
       (define regs
         (for/list ([p (in-list positions)] #:when (operand-at operands p))
           (cons (sub1 p) (reg-identity (operand-at operands p)))))
       (and (> (length (remove-duplicates (filter values (map cdr regs)))) 1)
            (list 'tied (map sub1 positions) (car g) regs)))]
    [(gpr-width-relation kind r-pos other-pos)
     (define w (gpr-width (operand-at operands r-pos)))
     (define other (operand-at operands other-pos))
     (and w other (gpr-width-violation kind w r-pos other other-pos))]
    [(vector-index-relation imm-pos vec-pos)
     (define imm (operand-at operands imm-pos))
     (define bytes (vector-bytes (operand-at operands vec-pos)))
     (and (ast-imm? imm) bytes
          (not (< (ast-imm-value imm) bytes))
          (list 'message (format "下标 ~a 超出范围 [0, ~a] (第 ~a 个操作数为 ~a 字节向量)"
                                 (ast-imm-value imm) (sub1 bytes) vec-pos bytes)))]
    [(choice-relation entries) (choice-violation entries operands)]
    [(memory-relation pos base forms)
     (define msg (memory-violation base forms (operand-at operands pos)))
     (and msg (list 'message (format "第 ~a 个操作数: ~a" pos msg)))]
    [(operand-forms-relation entries)
     (for/or ([e (in-list entries)])
       (define pos (car e))
       (define op (operand-at operands pos))
       (define msg
         (match* ((cdr e) op)
           [('sp (ast-reg (or 'x 'w) 'zr _ _ _ _ _)) "不能是零寄存器 (此处寄存器 31 为 SP)"]
           [('zr (ast-reg (or 'x 'w) 'sp _ _ _ _ _)) "不能是 SP (此处寄存器 31 为零寄存器)"]
           [('imm (ast-label name #f _ _)) (format "应为立即数, 不是符号 ~a" name)]
           [('lane (ast-reg (or 'v 'z) _ _ #f _ _ _)) "须带元素下标 (如 v1.s@1)"]
           [('whole (ast-reg (or 'v 'z) _ _ (? values) _ _ _)) "不能带元素下标"]
           [((and w (or 'b 'h 's 'd 'q)) (ast-reg (and k (or 'b 'h 's 'd 'q)) _ _ _ _ _ _))
            (and (not (eq? w k)) (format "应为 ~a 寄存器" w))]
           [((list 'reglist n) (ast-reglist regs _))
            (and (not (= n (length regs))) (format "寄存器列表应有 ~a 个寄存器" n))]
           [(_ _) #f]))
       (and msg (list 'message (format "第 ~a 个操作数~a" pos msg))))]
    [(implied-extend-relation sp-positions r-pos)
     (cond
       [(not (for/or ([p (in-list sp-positions)])
               (match (operand-at operands p)
                 [(ast-reg _ 'sp _ _ _ _ _) #t]
                 [_ #f])))
        (list 'message "省略扩展方式只在目标或第一个源为 SP 时允许; 请写出扩展方式 (如 uxtw/uxtx)")]
       [(and r-pos (eqv? (gpr-width (operand-at operands r-pos)) 32))
        (list 'message (format "省略扩展方式时第 ~a 个操作数应为 X 寄存器 (隐含 UXTX); W 寄存器须写扩展方式" r-pos))]
       [else #f])]
    [_ #f]))

(define (gpr-width-violation kind w r-pos other other-pos)
  (case kind
    [(element)
     (define e (reg-element-bits other))
     (define want (and e (if (= e 64) 64 32)))
     (and want (not (= w want))
          (list 'message (format "第 ~a 个操作数应为 ~a 寄存器 (第 ~a 个操作数的元素为 ~a 位)"
                                 r-pos (if (= want 64) "X" "W") other-pos e)))]
    [(same)
     (define w2 (gpr-width other))
     (and w2 (not (= w w2))
          (list 'message (format "第 ~a 个与第 ~a 个操作数须同为 W 或同为 X 寄存器"
                                 r-pos other-pos)))]
    [(bit)
     (and (= w 32) (ast-imm? other) (>= (ast-imm-value other) 32)
          (list 'message (format "W 寄存器的位号须在 [0, 31], 实际 ~a" (ast-imm-value other))))]
    [(extend)
     (define ext
       (match other
         [(ast-extend k _ _) k]
         [(ast-shift 'lsl _ _) 'lsl]
         [_ #f]))
     (define want (and ext (if (memq ext '(uxtx sxtx lsl)) 64 32)))
     (and want (not (= w want))
          (list 'message (format "第 ~a 个操作数应为 ~a 寄存器 (扩展方式 ~a)"
                                 r-pos (if (= want 64) "X" "W") ext)))]
    [else #f]))
