#lang racket/base

;; ============================================================
;; grammar/util/compile.rkt - MRS Instructions.json -> 汇编语法数据 (纯)
;; ============================================================
;;
;; 输入是读好的 JSON (jsexpr); 输出:
;;
;;   (assembly-grammar
;;    (tokens (名字 正则) ...)                     MRS 终结符 (UInteger, SPACE, COMMA ...)
;;    (rules (规则名 rule   display 符号表) ...    序列规则; symbols 为 null 时符号表为 ()
;;           (规则名 choice display (符号表 ...)) ...)  选项规则, 每个候选一个符号表
;;    (encodings (编码名 父编码名|#f 符号表 encoded-in 字段宽度 固定位 指令组) ...))
;;
;; 符号: 字符串为字面量, 符号 (symbol) 为规则引用。display 为字符串或 #f。
;;   encoded-in: ((display 字段 ...) ...)
;;   字段宽度  : ((字段 . 位宽) ...)
;;   固定位    : ((字段 . 位串) ...), 位串不含引号, 可含 x; 别名代入 condition 的
;;               "字段 == '位串'" (含 && 连接)
;;   指令组    : 指令在 A64 指令组树里的路径, 如 "ldst/memop"、"sve/sve_memcld/sve_mem_cld_si"
;;               (别名取父指令的); grammar/util/effects.rkt 按它分访存与屏障
;; 只收 A64 指令集里的编码与别名, 以及它们可达的规则。
;;
;; <systemreg> 选项 (MRS/MSR/MRRS/MSRR) 在 Instructions.json 里只列两个代表名
;; (ACTLR_EL3、ACTLR_EL2); 全部具名系统寄存器在 Registers.json。system-registers
;; 给出时 (名字列表, 由 driver 从 Registers.json 导出的 sysreg-table.rktd 读),
;; 这些选项的候选换成每个名字一个字面量。名字到 op0/op1/CRn/CRm/op2 的编码仍由
;; syntax/sysreg.rkt 查; 语法只判写法。

(require racket/list
         racket/match
         racket/set
         racket/string)

(provide compile-grammar)

(define (compile-grammar json #:system-registers [system-registers #f])
  (define rules (hash-ref json 'assembly_rules))
  (define a64
    (for/first ([c (in-list (hash-ref json 'instructions))]
                #:when (equal? (hash-ref c 'name #f) "A64"))
      c))
  (define encodings (collect-encodings a64))
  (define reachable
    (for*/fold ([seen (set)]) ([e (in-list encodings)]
                               [s (in-list (encoding-symbols (car e)))])
      (reach rules s seen)))
  `(assembly-grammar
    (tokens
     ,@(for/list ([(k r) (in-hash rules)]
                  #:when (equal? (hash-ref r '_type #f) "Instruction.Rules.Token"))
         (list k (hash-ref r 'pattern ""))))
    (rules
     ,@(for/list ([rid (in-list (sort (set->list reachable) symbol<?))]
                  #:unless (equal? (hash-ref (hash-ref rules rid) '_type #f)
                                   "Instruction.Rules.Token"))
         (with-system-registers (compile-rule rid (hash-ref rules rid)) system-registers)))
    (encodings
     ,@(for/list ([e (in-list encodings)])
         (match-define (list node parent group) e)
         (append (compile-encoding node parent) (list group))))))

;; <systemreg> 选项的候选 -> 每个具名系统寄存器一个字面量 (大写, 按名排序)
(define (with-system-registers r names)
  (match r
    [(list rid 'choice "<systemreg>" _)
     #:when names
     (list rid 'choice "<systemreg>"
           (for/list ([n (in-list (sort (map string-upcase names) string<?))]) (list n)))]
    [_ r]))

;; ((节点 父节点|#f 指令组) ...): 指令与其别名 (别名的编码取父指令); 指令组为
;; 指令组名的路径 (不含指令集 A64)
(define (collect-encodings set-node)
  (let walk ([n set-node] [path '()])
    (cond
      [(not (hash? n)) '()]
      [else
       (match (hash-ref n '_type #f)
         ["Instruction.InstructionSet"
          (append-map (lambda (c) (walk c path)) (hash-ref n 'children '()))]
         ["Instruction.InstructionGroup"
          (define p (append path (list (format "~a" (hash-ref n 'name "")))))
          (append-map (lambda (c) (walk c p)) (hash-ref n 'children '()))]
         ["Instruction.Instruction"
          (define group (string-join path "/"))
          (cons (list n #f group)
                (for/list ([c (in-list (let ([l (hash-ref n 'children '())]) (if (list? l) l '())))]
                           #:when (and (hash? c)
                                       (equal? (hash-ref c '_type #f) "Instruction.InstructionAlias")))
                  (list c n group)))]
         [_ '()])])))

(define (symbol-list x)
  (let ([s (and (hash? x) (hash-ref x 'symbols #f))])
    (cond [(list? s) s] [(hash? s) (symbol-list s)] [else '()])))

(define (encoding-symbols node) (symbol-list (hash-ref node 'assembly (hash))))

(define (compile-symbol s)
  (match (hash-ref s '_type #f)
    ["Instruction.Symbols.Literal" (hash-ref s 'value "")]
    ["Instruction.Symbols.RuleReference" (string->symbol (hash-ref s 'rule_id ""))]
    [other (error 'compile-grammar "未知符号类型: ~a" other)]))

(define (reach rules s seen)
  (match (hash-ref s '_type #f)
    ["Instruction.Symbols.RuleReference"
     (define rid (string->symbol (hash-ref s 'rule_id "")))
     (cond
       [(set-member? seen rid) seen]
       [else
        (define r (hash-ref rules rid))
        (define seen2 (set-add seen rid))
        (match (hash-ref r '_type #f)
          ["Instruction.Rules.Rule"
           (for/fold ([acc seen2]) ([x (in-list (symbol-list (hash-ref r 'symbols #f)))])
             (reach rules x acc))]
          ["Instruction.Rules.Choice"
           (for*/fold ([acc seen2])
                      ([c (in-list (hash-ref r 'choices '()))]
                       [x (in-list (symbol-list c))])
             (reach rules x acc))]
          [_ seen2])])]
    [_ seen]))

(define (rule-display r)
  (let ([d (hash-ref r 'display #f)]) (and (string? d) d)))

(define (compile-rule rid r)
  (match (hash-ref r '_type #f)
    ["Instruction.Rules.Rule"
     (list rid 'rule (rule-display r) (map compile-symbol (symbol-list (hash-ref r 'symbols #f))))]
    ["Instruction.Rules.Choice"
     (list rid 'choice (rule-display r)
           (for/list ([c (in-list (hash-ref r 'choices '()))])
             (map compile-symbol (symbol-list c))))]))

(define (compile-encoding node parent)
  (define encoding (hash-ref (or parent node) 'encoding (hash)))
  (define values-list (hash-ref encoding 'values '()))
  (define widths
    (for*/list ([f (in-list values-list)]
                [name (in-value (hash-ref f 'name #f))]
                #:when name)
      (cons name (hash-ref (hash-ref f 'range (hash)) 'width 0))))
  (define condition-fixed (if parent (condition-fields (hash-ref node 'condition #f)) '()))
  (define fixed
    (for*/list ([f (in-list values-list)]
                [name (in-value (hash-ref f 'name #f))]
                [v (in-value (hash-ref (hash-ref f 'value (hash)) 'value #f))]
                #:when (and name (string? v) (regexp-match? #rx"^'[01x]+'$" v)))
      (cons name (or (let ([c (assoc name condition-fixed)]) (and c (cdr c)))
                     (substring v 1 (sub1 (string-length v)))))))
  (define encoded-in
    (for/list ([(d fs) (in-hash (hash-ref (hash-ref node '_meta (hash)) 'encoded_in (hash)))])
      (cons (symbol->string d)
            (for/list ([f (in-list fs)]) (hash-ref f 'value #f)))))
  (list (hash-ref node 'name "")
        (and parent (hash-ref parent 'name ""))
        (map compile-symbol (encoding-symbols node))
        (sort encoded-in string<? #:key car)
        widths
        fixed))

;; condition 里 "字段 == '位串'" 的固定值 (&& 连接); 位串去掉引号
(define (condition-fields c)
  (match c
    [(hash-table ('_type "AST.BinaryOp") ('op "&&") ('left l) ('right r) _ ...)
     (append (condition-fields l) (condition-fields r))]
    [(hash-table ('_type "AST.BinaryOp") ('op "==") ('left l) ('right r) _ ...)
     (match* (l r)
       [((hash-table ('_type "AST.Identifier") ('value (? string? f)) _ ...)
         (hash-table ('_type "Values.Value") ('value (? string? v)) _ ...))
        #:when (regexp-match? #rx"^'[01]+'$" v)
        (list (cons f (substring v 1 (sub1 (string-length v)))))]
       [(_ _) '()])]
    [_ '()]))
