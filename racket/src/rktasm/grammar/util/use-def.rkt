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

(require racket/list
         racket/match
         "../../parser/util/ast.rkt"
         "grammar.rkt"
         "match.rkt"
         "check.rkt"
         "print.rkt"
         (only-in "normalize.rkt" virtual-register-bases)
         "roles.rkt")

(provide instruction-roles
         instruction-roles/encoding
         instruction-match)

;; 第一个通过检查的 (values 编码 绑定 区间), 或 (values #f #f #f)。寄存器列表
;; 先按逗号写法匹配, 不成再按区间写法 (print.rkt); 有虚拟寄存器时再按其他替代编号的
;; 起点试 (normalize.rkt virtual-register-bases)
;; 内存操作数写明量为 0 的移位/扩展 (st1b … [x0, x1, lsl #0]、[x0, z1.d, uxtw #0]): 两个汇编器都收,
;; 校验按省略的写法匹配 (normalize.rkt 去掉 ", lsl #0]"); 按 AST 打印的文本照写, SVE/SME 字节访存的
;; MRS 写法没有 lsl, 匹配不到编码, 角色落到后备、访存类别落成 'none, 调度可任意换序 (评审 3
;; U-5、U-8)。第一次匹配不到时去掉这些再试; MRS 写明了 lsl #0 的编码 (LDRB 的 S=1) 先匹配上
(define (strip-zero-memory-shift ins)
  (define changed? #f)
  (define (mem* op)
    (cond
      [(and (ast-mem? op) (ast-shift? (ast-mem-shift op)) (eqv? (ast-shift-amount (ast-mem-shift op)) 0))
       (set! changed? #t)
       (struct-copy ast-mem op [shift #f])]
      [(and (ast-mem? op) (ast-extend? (ast-mem-extend op)) (eqv? (ast-extend-amount (ast-mem-extend op)) 0))
       (set! changed? #t)
       (struct-copy ast-mem op [extend (struct-copy ast-extend (ast-mem-extend op) [amount #f])])]
      [else op]))
  (define ops (map mem* (ast-ins-operands ins)))
  (and changed? (struct-copy ast-ins ins [operands ops])))

(define (instruction-match g ins)
  (define-values (e binds spans) (instruction-match* g ins))
  (cond
    [e (values e binds spans)]
    [(strip-zero-memory-shift ins) => (lambda (ins*) (instruction-match* g ins*))]
    [else (values #f #f #f)]))

(define (instruction-match* g ins)
  (define lists? (ormap ast-reglist? (ast-ins-operands ins)))
  (define bases (if (has-virtual-register? ins) virtual-register-bases '(0)))
  (let loop ([bases bases])
    (cond
      [(null? bases) (values #f #f #f)]
      [else
       (define-values (e binds spans) (instruction-match/text g ins #f (car bases)))
       (cond
         [e (values e binds spans)]
         [lists?
          (define-values (e2 binds2 spans2) (instruction-match/text g ins #t (car bases)))
          (if e2 (values e2 binds2 spans2) (loop (cdr bases)))]
         [else (loop (cdr bases))])])))

(define (has-virtual-register? ins)
  (for/or ([op (in-list (ast-ins-operands ins))])
    (cond [(ast-reg? op) (symbol? (ast-reg-id op))]
          [(ast-reglist? op) (ormap (lambda (r) (symbol? (ast-reg-id r))) (ast-reglist-regs op))]
          [(ast-mem? op) (for/or ([r (list (ast-mem-base op) (ast-mem-offset op))])
                           (and (ast-reg? r) (symbol? (ast-reg-id r))))]
          [else #f])))

(define (instruction-match/text g ins ranges? [base 0])
  (define-values (text spans) (instruction->text ins #:ranges? ranges? #:base base))
  (define mnemonic (string->symbol (car (regexp-match #px"^[^\\s]*" text))))
  (define hit
    (for*/first ([e (in-list (candidate-encodings g text))]
                 [binds (in-list (match-text (grammar-rules g) (grammar-tokens g)
                                             (encoding-symbols e) text))]
                 #:when (null? (check-bindings (grammar-rules g) (encoding-id e) (encoding-parent e)
                                               (encoding-encoded-in e) (encoding-widths e)
                                               (encoding-fixed e) mnemonic binds text
                                               #:excluded (encoding-excluded e))))
      (cons e binds)))
  (if hit
      (values (car hit) (cdr hit) spans)
      (values #f #f #f)))

(define (instruction-roles g ins)
  (define-values (e roles) (instruction-roles/encoding g ins))
  roles)

;; (values 匹配到的编码 角色列表), 没有匹配时 (values #f #f)
(define (instruction-roles/encoding g ins)
  (define-values (e binds spans) (instruction-match g ins))
  (values e (roles-of e binds spans ins)))

;; 合并谓词 (/M): 编码的符号里写死 "/M" (279 个编码), 或者在 <ZM> 里选了 M (MOVPRFX、
;; BRKA、BRKB 的 Pg/<ZM>, 字段 M; 评审 2 U-1: 原先只查写死的, 这三条的目的按只写算,
;; 未激活通道的旧值没有活着, 寄存器被别的值占用)。MRS 里产出 M 的选择规则只有 <ZM>。
(define (merging-predicate? e binds)
  (or (and (member "/M" (filter string? (encoding-symbols e))) #t)
      (for/or ([b (in-list binds)])
        (and (equal? (binding-display b) "<ZM>") (string-ci=? (binding-text b) "M")))))

(define (roles-of e binds spans ins)
  (and e
       (let* ([mnemonic (ast-ins-mnemonic ins)]
              [fixed (make-immutable-hash (encoding-fixed e))]
              [merging? (merging-predicate? e binds)]
              [roles
               (for/fold ([acc '()] [seen '()] #:result (reverse acc))
                         ([b (in-list binds)])
                 (define fields (cond [(assoc (binding-display b) (encoding-encoded-in e)) => cdr]
                                      [else '()]))
                 (define r (display-role (encoding-id e) (encoding-parent e) mnemonic fixed
                                         merging? fields))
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
         instruction-encoding/cached
         register-constraints/cached)
(struct grammar-use-def-impl (instruction-effects/cached instruction-roles/cached
                              instruction-encoding/cached register-constraints/cached))
(define current-grammar-use-def-impl (make-parameter #f))
(define (grammar-use-def-impl-of who)
  (or (current-grammar-use-def-impl)
      (error who "no implementation installed for ~a (require driver/wiring.rkt)"
             "grammar/component/use-def.rkt")))
(define (instruction-effects/cached a0)
  ((grammar-use-def-impl-instruction-effects/cached
    (grammar-use-def-impl-of 'instruction-effects/cached))
   a0))
(define (instruction-roles/cached a0)
  ((grammar-use-def-impl-instruction-roles/cached
    (grammar-use-def-impl-of 'instruction-roles/cached))
   a0))
(define (instruction-encoding/cached a0)
  ((grammar-use-def-impl-instruction-encoding/cached
    (grammar-use-def-impl-of 'instruction-encoding/cached))
   a0))
(define (register-constraints/cached a0)
  ((grammar-use-def-impl-register-constraints/cached
    (grammar-use-def-impl-of 'register-constraints/cached))
   a0))
