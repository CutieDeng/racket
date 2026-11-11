#lang racket/base

;; ============================================================
;; grammar/util/names.rkt - 架构名操作数 (纯)
;; ============================================================
;;
;; 解析器把不是寄存器、数、条件码、移位/扩展的标识符一律读成 ast-label。匹配到的编码
;; 在该位置是 <label> (分支目标、ADR/ADRP、LDR 字面量; MRS 里唯一取符号的 display)
;; 时才是符号; 其余位置 (屏障选项 ish、预取操作 pldl1keep、SVE 模式 vl8、
;; TLBI/DC/IC/AT 操作、BTI 目标、系统寄存器 ...) 是架构名, 改为 ast-name: 输出原样
;; (不加 Apple 的符号前缀 "_"), 不参与标号改名。
;;
;; architectural-names: grammar × ast-ins -> ast-ins。没有不带重定位的 ast-label
;; 操作数, 或没有编码匹配 (汇编器扩展写法) 时原样返回。
;;
;; 落在寄存器 display (<Xd>、<Vn>.<T> ...) 上的标号不改: 那是解析器没认出的寄存器
;; 写法, 改成架构名会让 use-def 与寄存器分配看不见这个寄存器。
;; architectural-names/labels 另外返回这些标号的名字, 由前端报错。
;;
;; 反过来, 寄存器名写在 <label> 位置 (cbz x0, b1; 标号叫 b1): 解析器读成寄存器, 输出
;; 原样, 而 b1: 的定义按标号改名, 引用成了未定义符号 (B1 时整块当不可达删掉)。clang 拒,
;; GNU as 收成外部符号的重定位; 按验收规则不收。register-names-at-labels 返回这些寄存器
;; 的写法, 由前端报错 (评审 2 V-5)。

(require racket/list
         "../../parser/util/ast.rkt"
         "match.rkt"
         "use-def.rkt")

(provide architectural-names
         architectural-names/labels
         register-names-at-labels)

;; 寄存器 display: <Xd>、<Wn|WSP>、<Vt2>、<Zda>、<PNg>、<X(t+1)> ...; 不含 ZA 瓦片
;; (<ZAda> 裸写时读成标号, 是架构名)。按字段名判不行: PRFM 的 <prfop> 在 Rt 字段
(define register-display-rx #px"^<(?:(?:[WXBHSDQVZRP]|PN)[a-z0-9]|[WX]\\()")

(define (bare-label? op)
  (and (ast-label? op) (not (ast-label-reloc op)) (zero? (ast-label-addend op))))

(define (architectural-names g ins)
  (let-values ([(ins* _) (architectural-names/labels g ins)]) ins*))

;; (values ast-ins 落在寄存器 display 上的标号名表)
(define (architectural-names/labels g ins)
  (define ops (ast-ins-operands ins))
  (cond
    [(not (ormap bare-label? ops)) (values ins '())]
    [else
     (define-values (e binds spans) (instruction-match g ins))
     (cond
       [(not e) (values ins '())]
       [else
        (define (binding-at? span ok?)
          (for/or ([b (in-list binds)])
            (and (ok? b)
                 (< (binding-start b) (cdr span))
                 (> (binding-end b) (car span)))))
        (define (label-binding? b) (equal? (binding-display b) "<label>"))
        (define (register-binding? b)
          (regexp-match? register-display-rx (binding-display b)))
        (define-values (ops* bad)
          (for/fold ([acc '()] [bad '()] #:result (values (reverse acc) (reverse bad)))
                    ([op (in-list ops)] [span (in-list spans)])
            (cond
              [(not (bare-label? op)) (values (cons op acc) bad)]
              [(binding-at? span label-binding?) (values (cons op acc) bad)]
              [(binding-at? span register-binding?)
               (values (cons op acc) (cons (ast-label-name op) bad))]
              [else (values (cons (ast-name (ast-label-name op) (ast-label-loc op)) acc) bad)])))
        (values (struct-copy ast-ins ins [operands ops*]) bad)])]))

;; 可能取 <label> 的助记符 (分支、ADR/ADRP、LDR/LDRSW/PRFM 字面量、CMPBR)
(define label-mnemonic-rx #px"^(b|bc|bl|cbn?z|tbn?z|adrp?|ldr|ldrsw|prfm|cb[a-z]+|aut(ia|ib)sppc|reta[ab]sppc)$")

;; 落在 <label> 上的寄存器操作数的写法 ("b1" ...)
(define (register-names-at-labels g ins)
  (define ops (ast-ins-operands ins))
  (cond
    ;; 正常写法里 <label> 是最后一个操作数 (标号); 最后一个是寄存器时才匹配
    [(not (and (regexp-match? label-mnemonic-rx (symbol->string (ast-ins-mnemonic ins)))
               (pair? ops) (ast-reg? (last ops))))
     '()]
    [else
     (define-values (e binds spans) (instruction-match g ins))
     (if (not e)
         '()
         (for/list ([op (in-list ops)] [span (in-list spans)]
                    #:when (and (ast-reg? op)
                                (for/or ([b (in-list binds)])
                                  (and (equal? (binding-display b) "<label>")
                                       (< (binding-start b) (cdr span))
                                       (> (binding-end b) (car span))))))
           (format "~a~a" (ast-reg-kind op) (ast-reg-id op))))]))
