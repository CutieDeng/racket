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

(require racket/list
         "../../parser/util/ast.rkt"
         "match.rkt"
         "use-def.rkt")

(provide architectural-names)

(define (bare-label? op)
  (and (ast-label? op) (not (ast-label-reloc op))))

(define (architectural-names g ins)
  (define ops (ast-ins-operands ins))
  (cond
    [(not (ormap bare-label? ops)) ins]
    [else
     (define-values (e binds spans) (instruction-match g ins))
     (cond
       [(not e) ins]
       [else
        (define (label-at? span)
          (for/or ([b (in-list binds)])
            (and (equal? (binding-display b) "<label>")
                 (< (binding-start b) (cdr span))
                 (> (binding-end b) (car span)))))
        (struct-copy ast-ins ins
                     [operands
                      (for/list ([op (in-list ops)] [span (in-list spans)])
                        (if (and (bare-label? op) (not (label-at? span)))
                            (ast-name (ast-label-name op) (ast-label-loc op))
                            op))])])]))
