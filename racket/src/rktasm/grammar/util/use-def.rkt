#lang racket/base

;; ============================================================
;; grammar/util/use-def.rkt - 按匹配到的编码定各操作数的读写角色 (纯)
;; ============================================================
;;
;; instruction-roles: grammar × ast-ins -> 每个 AST 操作数的角色列表
;; ('def | 'use | 'def+use | #f), 或 #f (没有编码匹配且通过取值检查)。
;; 指令先印成文本 (print.rkt), 按 MRS 语法匹配, 取第一个通过检查的匹配;
;; 寄存器 display (roles.rkt) 的角色按字符区间落到所在的操作数, 同一操作数里
;; 有读有写的为 def+use。同一寄存器出现几次 (破坏性操作的 <Zdn> 两次, SQDECD
;; 的 <Xdn>/<Wdn> 两个视图) 时, 角色落在第一次, 之后的只读。没有寄存器 display
;; 的操作数为 #f。
;;
;; register-sequences: 编码要求连号、写在不同操作数里的通用寄存器 (CASP 的 <Xs>,
;; <X(s+1)> 与 <Xt>, <X(t+1)>; MRRS 的 <Xt>, <Xt+1>): 同名带序号、由同一字段编码
;; 的 display (check.rkt sequence-displays)。返回 (listof (cons 对齐 (listof 操作数
;; 下标))), 下标按序号; 首个寄存器号须是个数的倍数 (ARM ARM, check.rkt 第 8 节)。
;; 寄存器列表 ({<Vt>, <Vt2>}) 在一个操作数里, 不在其中 (use-def 按列表分组)。

(require racket/list
         racket/match
         "../../parser/util/ast.rkt"
         "grammar.rkt"
         "match.rkt"
         "check.rkt"
         "print.rkt"
         "roles.rkt")

(provide instruction-roles
         instruction-roles/encoding
         instruction-match
         instruction-match-info
         register-sequences)

;; 第一个通过检查的 (values 编码 绑定 区间), 或 (values #f #f #f)。寄存器列表
;; 先按逗号写法匹配, 不成再按区间写法 (print.rkt)
(define (instruction-match g ins)
  (define-values (e binds spans) (instruction-match/text g ins #f))
  (if (or e (not (ormap ast-reglist? (ast-ins-operands ins))))
      (values e binds spans)
      (instruction-match/text g ins #t)))

(define (instruction-match/text g ins ranges?)
  (define-values (text spans) (instruction->text ins #:ranges? ranges?))
  (define mnemonic (string->symbol (car (regexp-match #px"^[^\\s]*" text))))
  (define hit
    (for*/first ([e (in-list (candidate-encodings g text))]
                 [binds (in-list (match-text (grammar-rules g) (grammar-tokens g)
                                             (encoding-symbols e) text))]
                 #:when (null? (check-bindings (grammar-rules g) (encoding-id e) (encoding-parent e)
                                               (encoding-encoded-in e) (encoding-widths e)
                                               (encoding-fixed e) (encoding-group e) mnemonic binds text)))
      (cons e binds)))
  (if hit
      (values (car hit) (cdr hit) spans)
      (values #f #f #f)))

;; 匹配结果 (编码 绑定 操作数区间) 的连号通用寄存器
(define (register-sequences e binds spans)
  (define seqs (if e (sequence-displays (encoding-encoded-in e)) (hash)))
  (define members                       ; (list 字段 序号 操作数下标 个数)
    (for*/list ([b (in-list (or binds '()))]
                [s (in-value (hash-ref seqs (binding-display b) #f))]
                #:when (and s (regexp-match? #rx"^<[XW]" (binding-display b)))
                [oi (in-value (for/first ([span (in-list spans)] [i (in-naturals)]
                                          #:when (and (>= (binding-start b) (car span))
                                                      (<= (binding-end b) (cdr span))))
                                i))]
                #:when oi)
      (list (caddr s) (car s) oi (cadr s))))
  (for*/list ([grp (in-list (group-by car members))]
              [ois (in-value (map caddr (sort grp < #:key cadr)))]
              #:when (> (length (remove-duplicates ois)) 1))
    (cons (cadddr (car grp)) ois)))

(define (instruction-roles g ins)
  (define-values (e roles) (instruction-roles/encoding g ins))
  roles)

;; (values 匹配到的编码 角色列表), 没有匹配时 (values #f #f)
(define (instruction-roles/encoding g ins)
  (define-values (e binds spans) (instruction-match g ins))
  (values e (roles-of e binds spans ins)))

;; (values 编码 角色列表 连号寄存器), 没有匹配时 (values #f #f '())
(define (instruction-match-info g ins)
  (define-values (e binds spans) (instruction-match g ins))
  (values e (roles-of e binds spans ins) (register-sequences e binds spans)))

(define (roles-of e binds spans ins)
  (and e
       (let* ([mnemonic (ast-ins-mnemonic ins)]
              [fixed (make-immutable-hash (encoding-fixed e))]
              [roles
               (for/fold ([acc '()] [seen '()] #:result (reverse acc))
                         ([b (in-list binds)])
                 (define fields (cond [(assoc (binding-display b) (encoding-encoded-in e)) => cdr]
                                      [else '()]))
                 (define r (display-role (encoding-id e) (encoding-parent e) mnemonic fixed
                                         (encoding-symbols e) fields))
                 ;; 破坏性字段 (Rdn 的 <Xdn> 与 <Wdn> 两个视图) 按字段算重复; 其余按
                 ;; display (<Vt> 与 <Vt2> 同在 Rt, 但 Vt2 是 Vt+1, 不是同一寄存器)
                 (define reg-field (findf register-field? fields))
                 (define key (if (and reg-field (regexp-match? #rx"(dn|da|dm)$" reg-field))
                                 reg-field
                                 (binding-display b)))
                 (cond
                   [(not r) (values acc seen)]
                   [(member key seen) (values (cons (cons b 'use) acc) seen)]
                   [else (values (cons (cons b r) acc) (cons key seen))]))])
         (for/list ([span (in-list spans)])
           (for/fold ([acc #f]) ([br (in-list roles)])
             (define b (car br))
             (if (and (>= (binding-start b) (car span)) (<= (binding-end b) (cdr span)))
                 (cond [(not acc) (cdr br)] [(eq? acc (cdr br)) acc] [else 'def+use])
                 acc))))))

;; ------------------------------------------------------------
;; 接口 (docs/design-structure.md §5): grammar/component/use-def.rkt 的实现由 driver/wiring.rkt 装上
;; ------------------------------------------------------------
(provide (struct-out grammar-use-def-impl)
         current-grammar-use-def-impl
         instruction-effects/cached
         instruction-roles/cached
         instruction-sequences/cached)
(struct grammar-use-def-impl (instruction-effects/cached instruction-roles/cached instruction-sequences/cached))
(define current-grammar-use-def-impl (make-parameter #f))
(define (grammar-use-def-impl-of who)
  (or (current-grammar-use-def-impl)
      (error who "no implementation installed for grammar/component/use-def.rkt (require driver/wiring.rkt)")))
(define (instruction-effects/cached a0) ((grammar-use-def-impl-instruction-effects/cached (grammar-use-def-impl-of 'instruction-effects/cached)) a0))
(define (instruction-roles/cached a0) ((grammar-use-def-impl-instruction-roles/cached (grammar-use-def-impl-of 'instruction-roles/cached)) a0))
(define (instruction-sequences/cached a0) ((grammar-use-def-impl-instruction-sequences/cached (grammar-use-def-impl-of 'instruction-sequences/cached)) a0))
