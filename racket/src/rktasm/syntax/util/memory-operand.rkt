#lang racket

;; ============================================================
;; syntax/util/memory-operand.rkt - 内存操作数的校验 (纯)
;; ============================================================
;;
;; 1. template-operands: 解析器把 [Xn, #imm]! 与 [Xn], #imm 各作一个 ast-mem
;;    (index-mode 'pre / 'post); 模板里前变址是 "[...]" 与 "!" 两部分、后变址是
;;    "[...]" 与偏移两部分。校验前按模板拆开, 使操作数位置与模板部分一一对应,
;;    前/后变址的编码才会被选中。
;; 2. memory-violation: 按 memory-spec.rkt 推出的写法表核对 ast-mem 的基址与偏移。

(require "../../parser/util/ast.rkt")

(provide template-operands
         memory-violation)

;; ------------------------------------------------------------
;; 按模板排列
;; ------------------------------------------------------------

(define (template-operands operands)
  (append*
   (for/list ([op (in-list operands)])
     (match op
       [(ast-mem base offset 'pre shift extend loc)
        (list (ast-mem base offset 'offset shift extend loc) (ast-writeback loc))]
       [(ast-mem base offset 'post _ _ loc)
        (if offset
            (list (ast-mem base #f 'offset #f #f loc) offset)
            (list (ast-mem base #f 'offset #f #f loc)))]
       [_ (list op)]))))

;; ------------------------------------------------------------
;; 写法核对
;; ------------------------------------------------------------

;; op 不是 ast-mem 时不查 (#f); 违反时返回消息
(define (memory-violation base forms op)
  (match op
    [(ast-mem b offset _ shift extend _)
     (or (base-violation base b)
         (and (not (for/or ([f (in-list forms)]) (form-matches? f offset shift extend)))
              (format "内存操作数的偏移不符合, 应为: ~a"
                      (string-join (map describe-form forms) " | "))))]
    [_ #f]))

(define (up s) (string-upcase (if (symbol? s) (symbol->string s) (format "~a" s))))

(define (base-violation base b)
  (match* (base b)
    [((list 'x) (ast-reg 'x id _ _ _ _ _)) (and (eq? id 'zr) "基址寄存器 31 是 SP, 不能写 XZR")]
    [((list 'x) _) "基址应为 X 寄存器或 SP"]
    [((list 'z els ...) (ast-reg 'z _ _ _ e _ _))
     (and (not (and e (member (up e) els)))
          (format "基址应为 Z 寄存器 .~a" (string-join (map string-downcase els) "/.")))]
    [((list 'z _ ...) _) "基址应为 Z 寄存器"]
    [(_ _) #f]))

;; 修饰 (关键字 量): 不写修饰为 ("" none)
(define (modifier shift extend)
  (match* (shift extend)
    [(#f #f) (values "" 'none)]
    [((ast-shift k a _) #f) (values (up k) (or a 'none))]
    [(#f (ast-extend k a _)) (values (up k) (or a 'none))]
    [(_ _) (values #f #f)]))

(define (mods-match? mods width shift extend)
  (define-values (kw amount) (modifier shift extend))
  (and kw
       (for/or ([m (in-list mods)])
         (match m
           [(list k w amounts)
            (and (equal? k kw) (eq? w width) (member amount amounts) #t)]))))

(define (form-matches? f offset shift extend)
  (match f
    [(list 'none) (not (or offset shift extend))]
    [(list 'imm lo hi step)
     (and (not shift) (not extend)
          (match offset
            [(ast-imm v _) (and (exact-integer? v) (<= lo v hi) (zero? (modulo v step)))]
            ;; :lo12:sym 等重定位: 取值由链接器定
            [(ast-label _ reloc _ _) (and reloc #t)]
            [_ #f]))]
    [(list 'imm-vl lo hi)
     (and (not extend)
          (match* (offset shift)
            [((ast-imm v _) (ast-shift '|mul vl| _ _)) (and (exact-integer? v) (<= lo v hi))]
            [(_ _) #f]))]
    [(list 'literal n)
     (and (not shift) (not extend)
          (match offset [(ast-imm v _) (equal? v n)] [_ #f]))]
    [(list 'reg mods)
     (match offset
       [(ast-reg (and kind (or 'x 'w)) id _ _ _ _ _)
        (and (not (eq? id 'sp)) (mods-match? mods kind shift extend))]
       [_ #f])]
    [(list 'zreg els mods)
     (match offset
       [(ast-reg 'z _ _ _ e _ _)
        (and e (member (up e) els) (mods-match? mods 'z shift extend))]
       [_ #f])]
    [_ #f]))

(define (describe-form f)
  (define (mods->text mods)
    (string-join
     (for/list ([m (in-list mods)])
       (match m
         [(list "" _ _) "不写"]
         [(list k _ amounts)
          (format "~a~a" (string-downcase k)
                  (match (remq 'none amounts)
                    ['() ""]
                    [ns (format " #~a" (string-join (map number->string ns) "/#"))]))]))
     ", "))
  (match f
    [(list 'none) "无偏移"]
    [(list 'imm lo hi 1) (format "#imm (~a 到 ~a)" lo hi)]
    [(list 'imm lo hi step) (format "#imm (~a 到 ~a, ~a 的倍数)" lo hi step)]
    [(list 'imm-vl lo hi) (format "#imm, mul vl (~a 到 ~a)" lo hi)]
    [(list 'literal n) (format "#~a" n)]
    [(list 'reg mods) (format "寄存器 (~a)" (mods->text mods))]
    [(list 'zreg els mods)
     (format "Z 寄存器 .~a (~a)" (string-join (map string-downcase els) "/.") (mods->text mods))]
    [_ (format "~s" f)]))
