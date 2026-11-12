#lang racket/base

;; ============================================================
;; parser/util/local-refs.rkt - 依赖本函数布局的标号写法, 改写成标号 (纯)
;; ============================================================
;;
;; rktasm 会改变函数体的布局: 寄存器分配插入溢出代码、.save/.restore 展开、调度在块内
;; 重排、发射按深度优先重排基本块并补删跳转。源码里 "往后 8 字节" 在输出里已不是同一处,
;; 事后按输出算字节会静默地跳错地方。所以在建 CFG 之前把这些写法改成 (合成) 标号,
;; 之后的变换都按标号处理:
;;
;;   数字局部标号  1: ... b 1b / cbz x0, 1f   (整个文件按源码顺序; 定义改成唯一的名字)
;;   .±N          b .+8、adr x0, .-4、b .     (本条指令往后/往前 N/4 条指令)
;;   本函数标号±N  b loop+4                    (标号之后第 N/4 条指令)
;;
;; ±N 的条件 (不满足就报错, 不猜): N 是 4 的倍数; 目标是同一函数里的一条指令; 两端之间
;; 只有指令与标号 (标号占 0 字节; .save、.call 一类在源码里定不下字节数)。
;; 其他函数的标号带加数报错 (那段代码同样会被变换); 函数外的标号 (数据) 与外部符号的
;; 加数原样留给链接器。
;;
;; resolve-local-references: (listof parse-result) -> (listof parse-result)
;; 出错的引用换成同一位置的 parse-error ('syntax)。

(require racket/list
         racket/match
         "ast.rkt"
         "frontend.rkt")

(provide resolve-local-references
         current-synthetic-scope)

(define (numeric-definition? name)
  (and (symbol? name) (regexp-match? #px"^[0-9]+$" (symbol->string name))))

(define (numeric-reference name)
  (and (symbol? name)
       (let ([m (regexp-match #px"^([0-9]+)([fb])$" (symbol->string name))])
         (and m (cons (cadr m) (string->symbol (caddr m)))))))

(define (label-definition item)
  (and (ast-directive? item) (eq? (ast-directive-kind item) 'label) (ast-directive-name item)))

;; 代码位置的标号: 数据段里定义的 (gnu-parser 标 '(data)) 不算 —— 函数中途切到 .rodata
;; 定义的表, tbl+8 原先被当作函数内标号改写到代码上, 表的地址丢了 (评审 2 F-2)
(define (code-label-definition item)
  (and (label-definition item)
       (not (memq 'data (ast-directive-args item)))
       (ast-directive-name item)))

;; ins 的操作数 (含内存操作数的偏移、数据指示的参数) 里的标号逐个换成 (f label)
(define (map-labels f item)
  (define (op* o)
    (cond
      [(ast-label? o) (f o)]
      [(ast-mem? o) (struct-copy ast-mem o [offset (let ([x (ast-mem-offset o)]) (if (ast-label? x) (f x) x))])]
      [(and (ast-pool? o) (ast-label? (ast-pool-value o))) (struct-copy ast-pool o [value (f (ast-pool-value o))])]
      [else o]))
  (cond
    [(ast-ins? item) (struct-copy ast-ins item [operands (map op* (ast-ins-operands item))])]
    [(and (ast-directive? item) (list? (ast-directive-args item)))
     (struct-copy ast-directive item [args (map op* (ast-directive-args item))])]
    [else item]))

(define (labels-of item)
  (define acc '())
  (map-labels (lambda (l) (set! acc (cons l acc)) l) item)
  (reverse acc))

(struct ref-error (message))

;; 区间里的项在源码里的写法 (报错用)。解析失败的行 (函数代码里的 .inst 一类) 项为 #f, 它本身
;; 另有报错 (评审 3 V-17(b): 原先一律写成 "?")
(define (directive-spelling d)
  (cond
    [(ast-directive? d)
     (case (ast-directive-kind d)
       [(save!) ".save"]
       [(load!) ".restore"]
       [(byte2) ".hword"]
       [(byte4) ".word"]
       [(byte8) ".quad"]
       [(byte16) ".octa"]
       [(section) (format ".section ~a" (ast-directive-name d))]
       [else (format ".~a" (ast-directive-kind d))])]
    [(not d) "一行报错的内容 (见该行的报错)"]
    [else (format "~a" d)]))

(define (error-result r message)
  (parse-result #f (parse-result-srcloc r) #f (parse-error message (parse-result-srcloc r) 'syntax)))

;; ------------------------------------------------------------
;; 数字局部标号
;; ------------------------------------------------------------

(define (resolve-numeric results)
  (define items (map parse-result-instruction results))
  ;; 指令引用另一个函数里的数字标号: 报错 (评审 2 F-13: 原先报 "未定义的标签 __asmp_n1_0",
  ;; 合成名泄漏到报错里; 那个函数的代码会被 rktasm 变换)。目标在所有函数之外 (模块级的数据段,
  ;; 1: .quad 42) 时照常引用: 数据不被变换, 两个汇编器都收 (评审 3 F-13: 原先也报 "在另一个函数里")
  (define ranges (function-ranges items))
  (define (range-of i) (for/first ([r (in-list ranges)] #:when (and (< (car r) i) (< i (cadr r)))) r))
  ;; 定义: 位置 -> 唯一名字; 每个数字的定义位置表
  (define-values (new-name defs)
    (for/fold ([new-name (hash)] [defs (hash)])
              ([item (in-list items)] [i (in-naturals)]
               #:when (numeric-definition? (label-definition item)))
      (define n (symbol->string (label-definition item)))
      (define k (length (hash-ref defs n '())))
      (values (hash-set new-name i (string->symbol (format "__asmp_n~a_~a~a" n k (current-synthetic-scope))))
              (hash-update defs n (lambda (l) (append l (list i))) '()))))
  (for/list ([r (in-list results)] [item (in-list items)] [i (in-naturals)])
    (cond
      [(hash-ref new-name i #f)
       => (lambda (nm) (struct-copy parse-result r [instruction (struct-copy ast-directive item [name nm])]))]
      [(not item) r]
      [else
       (define bad #f)
       (define item*
         (map-labels
          (lambda (l)
            (match (numeric-reference (ast-label-name l))
              [#f l]
              [(cons n dir)
               (define positions (hash-ref defs n '()))
               (define target
                 (if (eq? dir 'f)
                     (for/first ([p (in-list positions)] #:when (> p i)) p)
                     (for/last ([p (in-list positions)] #:when (< p i)) p)))
               (cond
                 [(and target (ast-ins? item) (range-of i) (range-of target)
                       (not (equal? (range-of i) (range-of target))))
                  (set! bad (format "数字局部标号 ~a~a: 目标在另一个函数里" n dir))
                  l]
                 [target (struct-copy ast-label l [name (hash-ref new-name target)])]
                 [else
                  (set! bad (format "数字局部标号 ~a~a: ~a没有 ~a:" n dir (if (eq? dir 'f) "往后" "往前") n))
                  l])]))
          item))
       (if bad (error-result r bad) (struct-copy parse-result r [instruction item*]))])))

;; ------------------------------------------------------------
;; .±N 与本函数标号±N
;; ------------------------------------------------------------

;; 函数的范围: (list 起始位置 结束位置) 的表 (结束位置为 end-function 的位置或末尾)
(define (function-ranges items)
  (let loop ([is items] [i 0] [start #f] [acc '()])
    (cond
      [(null? is) (reverse (if start (cons (list start i) acc) acc))]
      [else
       (define item (car is))
       (cond
         [(and (ast-directive? item) (eq? (ast-directive-kind item) 'function))
          (loop (cdr is) (add1 i) i (if start (cons (list start i) acc) acc))]
         [(and (ast-directive? item) (eq? (ast-directive-kind item) 'end-function) start)
          (loop (cdr is) (add1 i) #f (cons (list start i) acc))]
         [else (loop (cdr is) (add1 i) start acc)])])))

(define (resolve-relative results)
  (define items (list->vector (map parse-result-instruction results)))
  (define n (vector-length items))
  (define ranges (function-ranges (vector->list items)))
  (define (range-of i) (for/first ([r (in-list ranges)] #:when (and (< (car r) i) (< i (cadr r)))) r))
  ;; (函数起点 . 标号) -> 位置; 函数名 -> 函数起点 (函数名即入口, 位置取起点)
  (define label-pos
    (for*/fold ([h (hash)]) ([r (in-list ranges)] [i (in-range (car r) (cadr r))])
      (define name (if (= i (car r))
                       (ast-directive-name (vector-ref items i))
                       (code-label-definition (vector-ref items i))))
      (if name (hash-set h (cons (car r) name) i) h)))
  (define (defined-in-some-function? name)
    (for/or ([r (in-list ranges)]) (hash-ref label-pos (cons (car r) name) #f)))
  ;; 标号 (位置 from) 之后的第一条指令; 途中只许标号, 与 walk 同 (评审 2 F-3: 原先跳过
  ;; .word/.p2align/.save 一类, 它们的字节数在源码里定不下或不随代码变换)
  (define (first-ins-after-label from r name)
    (let loop ([j (add1 from)])
      (cond
        [(>= j (cadr r)) (raise (ref-error (format "标号 ~a 之后没有指令" name)))]
        [(ast-ins? (vector-ref items j)) j]
        [(label-definition (vector-ref items j)) (loop (add1 j))]
        [else
         (raise (ref-error (format "~a 与它之后的第一条指令之间有 ~a, 它的字节数在源码里定不下来"
                                   name (directive-spelling (vector-ref items j)))))])))
  ;; base 指令往后 (steps>0) 或往前数 steps 条指令; 途中只许指令与标号
  (define (walk base steps r)
    (define dir (if (negative? steps) -1 1))
    (let loop ([j base] [left (abs steps)])
      (cond
        [(zero? left) j]
        [else
         (define k (+ j dir))
         (cond
           [(or (<= k (car r)) (>= k (cadr r)))
            (raise (ref-error "目标在函数之外"))]
           [(ast-ins? (vector-ref items k)) (loop k (sub1 left))]
           [(label-definition (vector-ref items k)) (loop k left)]
           [else
            (raise (ref-error (format "区间里有 ~a, 它的字节数在源码里定不下来"
                                      (directive-spelling (vector-ref items k)))))])])))
  ;; 位置 -> 要插在它之前的合成标号
  (define inserted (make-hasheqv))
  (define counter 0)
  (define (label-at j)
    (or (hash-ref inserted j #f)
        (begin (set! counter (add1 counter))
               (let ([nm (string->symbol (format "__asmp_at~a~a" counter (current-synthetic-scope)))])
                 (hash-set! inserted j nm)
                 nm))))
  (define (resolve i l)
    (define name (ast-label-name l))
    (define addend (ast-label-addend l))
    (define r (range-of i))
    (define local-pos (and r (hash-ref label-pos (cons (car r) name) #f)))
    (cond
      [(eq? name '|.|)
       (unless r (raise (ref-error ". (本条指令的位置) 只能用在函数里")))
       (unless (zero? (modulo addend 4)) (raise (ref-error (format ".~a 不是 4 的倍数" (addend-suffix addend)))))
       (struct-copy ast-label l [name (label-at (walk i (quotient addend 4) r))] [addend 0])]
      [(zero? addend) l]
      [local-pos
       (unless (zero? (modulo addend 4))
         (raise (ref-error (format "~a~a: 加数不是 4 的倍数" name (addend-suffix addend)))))
       (define base (if (ast-ins? (vector-ref items local-pos))
                        local-pos
                        (first-ins-after-label local-pos r name)))
       (struct-copy ast-label l [name (label-at (walk base (quotient addend 4) r))] [addend 0])]
      [(defined-in-some-function? name)
       (raise (ref-error (format "~a~a: 另一个函数里的位置, 那段代码会被 rktasm 变换, 加数对不上输出"
                                 name (addend-suffix addend))))]
      [else l]))
  (define rewritten
    (for/list ([r (in-list results)] [i (in-naturals)])
      (define item (vector-ref items i))
      (cond
        [(not item) r]
        [else
         (with-handlers ([ref-error? (lambda (e) (error-result r (ref-error-message e)))])
           (struct-copy parse-result r [instruction (map-labels (lambda (l) (resolve i l)) item)]))])))
  ;; 插入合成标号
  (append*
   (for/list ([r (in-list rewritten)] [i (in-naturals)])
     (define nm (hash-ref inserted i #f))
     (if nm
         (let ([loc (parse-result-srcloc r)])
           (list (parse-result (ast-directive 'label nm '() loc) loc #f #f) r))
         (list r)))))

;; ------------------------------------------------------------
;; 整数 PC 偏移 (评审 2 V-1, 用户定 "改写成标号")
;; ------------------------------------------------------------
;; b #8、cbz x0, #-4、tbz x1, #3, #12、adr x2, #16、ldr x3, #8 (字面量) 的整数是相对本条
;; 指令的字节偏移, 与 .+N 同: 原先校验过就原样输出, 插入溢出装载后跳错 (本机实测 100/200
;; 错)。改成 . 加数, 由下面按 .+N 改写成合成标号。ADRP 的整数两个汇编器含义不同 (clang
;; 按 PC 相对的页, GNU as 按绝对地址), 报错
(define (pc-offset-position ins)
  (define m (ast-ins-mnemonic ins))
  (define ops (ast-ins-operands ins))
  (define n (length ops))
  (cond
    [(memq m '(b bl)) (and (= n 1) 0)]
    [(eq? m 'bc) (and (= n 1) 0)]
    [(memq m '(cbz cbnz adr)) (and (= n 2) 1)]
    [(memq m '(tbz tbnz)) (and (= n 3) 2)]
    [(regexp-match? #px"^cb[bh]?(gt|ge|hi|hs|eq|ne|lt|le|lo|ls)$" (symbol->string m)) (and (= n 3) 2)]
    ;; 字面量: 第二个操作数是数 (不是内存操作数)
    [(memq m '(ldr ldrsw prfm)) (and (= n 2) 1)]
    [else #f]))

(define (resolve-pc-integers results)
  (for/list ([r (in-list results)])
    (define ins (parse-result-instruction r))
    (define pos (and (ast-ins? ins) (pc-offset-position ins)))
    (define op (and pos (list-ref (ast-ins-operands ins) pos)))
    (cond
      [(not (ast-imm? op)) r]
      [(not (exact-integer? (ast-imm-value op))) r]
      [else
       (define label (ast-label '|.| #f (ast-imm-value op) (ast-imm-loc op)))
       (struct-copy parse-result r
                    [instruction (struct-copy ast-ins ins
                                              [operands (list-set (ast-ins-operands ins) pos label)])])])))

(define (reject-adrp-integers results)
  (for/list ([r (in-list results)])
    (define ins (parse-result-instruction r))
    (if (and (ast-ins? ins) (eq? (ast-ins-mnemonic ins) 'adrp)
             (= 2 (length (ast-ins-operands ins))) (ast-imm? (cadr (ast-ins-operands ins))))
        (error-result r "adrp 的整数偏移两个汇编器含义不同 (clang 按 PC 相对的页, GNU as 按绝对地址); 写成标号或符号")
        r)))

;; 合成标号名的后缀: 驱动对第二个起的每个输入文件设成 "_s<序号>"。数字标号按文件编号, 模块级数据段
;; 的 1: 改名后是模块级符号, 两个文件各有一个时原先都叫 __asmp_n1_0 (评审 3 F-9: llvm-mc 报
;; already defined)。第一个文件不加, 单文件输出不变
(define current-synthetic-scope (make-parameter ""))

(define (resolve-local-references results)
  (resolve-relative (resolve-numeric (resolve-pc-integers (reject-adrp-integers results)))))
