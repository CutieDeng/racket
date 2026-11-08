#lang racket/base

;; ============================================================
;; grammar/util/names.rkt - 架构名操作数 (纯)
;; ============================================================
;;
;; 解析器把不是寄存器、数、条件码、移位/扩展的标识符一律读成 ast-label。按匹配到的
;; 编码在该位置的写法分三种:
;;   - <label> (分支目标、ADR/ADRP、LDR 字面量; MRS 里唯一取符号的 display): 符号,
;;     仍为 ast-label
;;   - 寄存器 display (编码字段为寄存器字段 (roles.rkt 的 register-field?), 写法带编号,
;;     如 X0 匹配 "X" UInteger): 解析器没有读成寄存器的寄存器写法, use-def 与寄存器
;;     分配看不见它, 报错 (不改写)。PRFM 的 <prfop> 也编在 Rt 里, 但写法是名字, 不算
;;   - 其余 (字面量与名字的 display: 屏障选项 ish、预取操作 pldl1keep、SVE 模式 vl8、
;;     TLBI/DC/IC/AT 操作、BTI 目标、系统寄存器、zt0 ...): 架构名, 改为 ast-name:
;;     输出原样 (不加 Apple 的符号前缀 "_"), 不参与标号改名
;;
;; architectural-names: grammar × ast-ins -> (values ast-ins 落在寄存器位置的标识符的
;; 列表)。没有不带重定位的 ast-label 与 ast-name 操作数, 或没有编码匹配 (汇编器扩展
;; 写法) 时原样返回、列表为空。

(require racket/list
         "../../parser/util/ast.rkt"
         "match.rkt"
         "roles.rkt"
         "grammar.rkt"
         "use-def.rkt")

(provide architectural-names)

(define (bare-label? op)
  (and (ast-label? op) (not (ast-label-reloc op))))

(define (identifier op)
  (cond [(bare-label? op) (ast-label-name op)]
        [(ast-name? op) (ast-name-name op)]
        [else #f]))

(define (architectural-names g ins)
  (define ops (ast-ins-operands ins))
  (cond
    [(not (ormap identifier ops)) (values ins '())]
    [else
     (define-values (e binds spans) (instruction-match g ins))
     (cond
       [(not e) (values ins '())]
       [else
        (define (bindings-at span)
          (for/list ([b (in-list binds)]
                     #:when (and (< (binding-start b) (cdr span))
                                 (> (binding-end b) (car span))))
            b))
        (define (register-binding? b)
          (and (pair? (binding-numbers b))
               (cond [(assoc (binding-display b) (encoding-encoded-in e))
                      => (lambda (p) (ormap register-field? (cdr p)))]
                     [else #f])))
        (define-values (new-ops bad)
          (for/fold ([acc '()] [bad '()] #:result (values (reverse acc) (reverse bad)))
                    ([op (in-list ops)] [span (in-list spans)])
            (define name (identifier op))
            (define bs (if name (bindings-at span) '()))
            (cond
              [(not name) (values (cons op acc) bad)]
              [(ormap register-binding? bs) (values (cons op acc) (cons name bad))]
              [(and (bare-label? op) (member "<label>" (map binding-display bs))) (values (cons op acc) bad)]
              [(ast-name? op) (values (cons op acc) bad)]
              [else (values (cons (ast-name name (ast-label-loc op)) acc) bad)])))
        (values (struct-copy ast-ins ins [operands new-ops]) bad)])]))
