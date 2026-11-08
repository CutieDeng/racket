#lang racket
(require "../driver/wiring.rkt")   ; 装配组件的接口 (docs/design-structure.md §5)

;; 寄存器分配: 同一条指令里不能同号的寄存器 (pipeline/util/regalloc/interference.rkt
;; add-same-instruction-edges)。分配后的每条指令再过一遍 MRS 校验 (含 check.rkt §9
;; 寄存器重叠), 不通过即为分配出了 CONSTRAINED UNPREDICTABLE。

(require rackunit
         "../parser/component/frontend.rkt"
         "../parser/util/ast.rkt"
         "../semantic/util/control-flow.rkt"
         "../semantic/util/inline.rkt"
         "../pipeline/component/pipeline.rkt"
         "../pipeline/component/regalloc/abi-config.rkt"
         "../codegen/component/emit.rkt"
         "../grammar/component/store.rkt"
         "../grammar/util/validate.rkt"
         "../grammar/util/normalize.rkt")

(define (compile-gnu source)
  (define r (parse-string source #:source 'same-ins-test #:syntax 'gnu #:validate? #t))
  (check-equal? (parse-results-error-count r) 0 "源码通过校验")
  (define items (for/list ([x (in-list (parse-results-items r))] #:when (parse-result-ok? x))
                  (parse-result-instruction x)))
  (default-abi-name 'aapcs64)
  (define cfg (expand-inline-cfg (build-cfg items)))
  (parameterize ([current-emit-config default-emit-config])
    (string-join
     (for/list ([i (in-range (cfg-function-count cfg))])
       (emit-function/result (run-pipeline (cfg-get-function cfg i) default-pipeline-config)))
     "\n")))

;; 产物里的指令行 (缩进开头、非伪指令), 校验不通过的
(define (unpredictable-lines asm)
  (for*/list ([line (in-list (string-split asm "\n"))]
              #:when (regexp-match? #px"^\\s+[a-z]" line)
              [t (in-value (instruction-text line))]
              #:when t
              #:when (eq? (car (validate-text (current-grammar) t)) 'invalid))
    (string-trim line)))

(define (function name . body)
  (string-append ".asmp.function " name " abi=aapcs64 export\n" name ":\n"
                 (string-join (map (lambda (l) (string-append "  " l)) body) "\n")
                 "\n.asmp.end_function\n"))

(define cases
  (list
   ;; 独占存储的状态寄存器与在本指令死去的基址 / 数据 (修复前: stxr w0, x1, [x0])
   (function "st_base_dies" "mov x.p, x0" "add x.v, x1, #1" "stxr w.s, x.v, [x.p]" "mov w0, w.s" "ret")
   (function "st_phys_base" "add x.v, x1, #1" "stlxr w.s, x.v, [x0]" "add w0, w.s, #3" "ret")
   (function "stp_dies" "add x.lo, x1, #1" "add x.hi, x2, #1" "stlxp w.s, x.lo, x.hi, [x0]" "mov w0, w.s" "ret")
   ;; 128 位 LL/SC 写: LDXP 的结果只为建立独占监视, 之后不用 (修复前: ldxp x3, x3, [x0])
   (function "store128" "mov x.p, x0" "mov x.lo, x1" "mov x.hi, x2" "retry:"
             "ldxp x.t1, x.t2, [x.p]" "stlxp w.s, x.lo, x.hi, [x.p]" "cbnz w.s, retry" "ret")
   ;; 一对加载的两个结果都不用 (修复前: ldp x0, x0, [x0])
   (function "dead_pair" "ldp x.a, x.b, [x0]" "mov x0, #0" "ret")
   ;; 回写加载: 数据与回写的基址都不再用
   (function "dead_wb" "mov x.p, x0" "ldr x.v, [x.p], #8" "mov x0, #0" "ret")))

(for ([src (in-list cases)])
  (define asm (compile-gnu src))
  (check-equal? (unpredictable-lines asm) '()
                (car (regexp-match #px"function ([a-z0-9_]+)" src))))
