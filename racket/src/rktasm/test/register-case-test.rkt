#lang racket
(require "../driver/wiring.rkt")   ; 装配组件的接口 (docs/design-structure.md §5)

;; 大小写: 寄存器种类字母与编号、谓词模式、关键字不分大小写; 虚拟寄存器名区分大小写
;; (parser/util/parser.rkt)。大写的物理寄存器 (X0、V1.4S、SP) 原先被读成标号, MRS
;; 校验不分大小写收下, names.rkt 再改成架构名, use-def 与寄存器分配看不见它:
;; `mov x.a, #1; MOV X0, #5; add x.b, x.a, #1` 把 x.a 分到 x0, 被 MOV X0 覆盖。

(require rackunit
         "../parser/component/frontend.rkt"
         "../parser/util/ast.rkt"
         "../parser/util/parser.rkt"
         "../parser/component/gnu-parser.rkt"
         "../semantic/util/control-flow.rkt"
         "../semantic/util/inline.rkt"
         "../pipeline/component/pipeline.rkt"
         "../pipeline/component/regalloc/abi-config.rkt"
         "../codegen/component/emit.rkt"
         "../grammar/util/names.rkt"
         "../grammar/util/store.rkt")

(define (parse-one line)
  (define-values (nodes _s) (parse-gnu-line/state line "t" 1 (make-gnu-state)))
  (findf ast-ins? nodes))

(define (compile-gnu source)
  (define r (parse-string source #:source 'register-case-test #:syntax 'gnu #:validate? #t))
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

(define (function name . body)
  (string-append ".asmp.function " name " abi=aapcs64 export\n" name ":\n"
                 (string-join (map (lambda (l) (string-append "  " l)) body) "\n")
                 "\n.asmp.end_function\n"))

;; 产物里第一条匹配 rx 的指令的第 k 个操作数 (寄存器名)
(define (operand-of asm rx k)
  (for/first ([line (in-list (string-split asm "\n"))]
              #:when (regexp-match? rx line))
    (list-ref (regexp-split #px"\\s*,\\s*" (cadr (regexp-match #px"^\\s*\\S+\\s+(.*)$" line))) k)))

(test-case "upper-case physical registers and keywords are registers and keywords"
  (match-define (ast-ins _ _ (list xd xn wm ext amt) _) (parse-one "ADD X0, SP, W2, UXTW #2"))
  (check-equal? (list (ast-reg-kind xd) (ast-reg-id xd)) '(x 0))
  (check-equal? (list (ast-reg-kind xn) (ast-reg-id xn)) '(x sp))
  (check-equal? (list (ast-reg-kind wm) (ast-reg-id wm)) '(w 2))
  (check-equal? (ast-extend-kind ext) 'uxtw)
  (match-define (ast-ins _ _ (list v1 v2 _) _) (parse-one "ADD V1.4S, V2.4S, V3.4S"))
  (check-equal? (list (ast-reg-kind v1) (ast-reg-id v1)) '(v 1))
  (match-define (ast-ins _ _ (list _ pg mem) _) (parse-one "LD1W {Z0.S}, P0/Z, [X1, X2, LSL #2]"))
  (check-equal? (list (ast-reg-kind pg) (ast-reg-pred-mode pg)) '(p z))
  (check-equal? (ast-reg-id (ast-mem-base mem)) 1)
  (check-equal? (ast-shift-kind (ast-mem-shift mem)) 'lsl)
  (match-define (ast-ins _ _ (list _ _ _ c) _) (parse-one "CSEL X0, X1, XZR, LO"))
  (check-equal? (ast-cond-code c) 'lo)
  (check-equal? (ast-reg-kind (try-parse-register 'PN8)) 'pn)
  (check-equal? (ast-reg-id (try-parse-register 'WSP)) 'sp)
  (check-equal? (ast-reg-id (try-parse-register 'FP)) 29)
  ;; S 表达式输入: 关键字同样不分大小写
  (match-define (ast-ins _ _ (list _ _ _ sh _) _) (parse-instruction '(add X0 X1 X2 LSL 3)))
  (check-equal? (ast-shift-kind sh) 'lsl))

(test-case "virtual register: the kind letter ignores case, the name keeps it"
  (match-define (ast-ins _ _ (list a b c) _) (parse-one "add X.km, x.Km, W.km"))
  (check-equal? (list (ast-reg-kind a) (ast-reg-id a)) '(x km))
  (check-equal? (list (ast-reg-kind b) (ast-reg-id b)) '(x Km))
  (check-equal? (list (ast-reg-kind c) (ast-reg-id c)) '(w km)))

(test-case "an identifier in a register position is not turned into a name"
  ;; 解析器现在不产生这样的 AST; 直接构造 (修复前 MOV X0, #5 读成的样子)。frontend
  ;; 把列表非空报为校验错误
  (define-values (ins bad)
    (architectural-names/labels (current-grammar)
                                (ast-ins 'mov #f (list (ast-label 'X0 #f 0 no-srcloc) (ast-imm 5 no-srcloc)) no-srcloc)))
  (check-equal? bad '(X0))
  (check-true (ast-label? (car (ast-ins-operands ins))))
  ;; 名字的 display 仍改为 ast-name (PRFM 的 <prfop> 编在 Rt, 写法是名字)
  (define-values (prfm bad2)
    (architectural-names/labels (current-grammar)
                                (ast-ins 'prfm #f (list (ast-label 'PLDL1KEEP #f 0 no-srcloc)
                                                        (ast-mem (ast-reg 'x 0 #f #f #f #f no-srcloc) #f 'offset #f #f no-srcloc))
                                         no-srcloc)))
  (check-equal? bad2 '())
  (check-true (ast-name? (car (ast-ins-operands prfm)))))

;; 分配: x.a 跨过 MOV X0 仍要用, 不能分到 x0 (修复前 MOV X0 读成标号, x.a 分到 x0 并被
;; 覆盖, x.b 算错, 没有任何报错)。每个函数一个用例
(test-case "allocation sees upper-case X0"
  (define asm (compile-gnu (function "f1" "mov x.a, #1" "MOV X0, #5" "add x.b, x.a, #1"
                                     "str x.b, [x1]" "ret")))
  (check-not-equal? (operand-of asm #px"^\\s*mov\\s+\\S+,\\s*#1$" 0) "x0" asm))

(test-case "allocation sees upper-case W0"
  (define asm (compile-gnu (function "f2" "mov w.a, #1" "MOV W0, #5" "add w.b, w.a, #1"
                                     "str w.b, [x1]" "ret")))
  (check-not-equal? (operand-of asm #px"^\\s*mov\\s+\\S+,\\s*#1$" 0) "w0" asm))

(test-case "allocation sees upper-case V0.4S"
  (define asm (compile-gnu (function "f3" "movi v.a.4s, #1" "MOVI V0.4S, #2"
                                     "add v.b.4s, v.a.4s, v.a.4s" "st1 {v.b.4s}, [x1]" "ret")))
  (check-false (regexp-match? #px"^v0\\." (operand-of asm #px"^\\s*movi\\s+\\S+,\\s*#1$" 0)) asm))

(test-case "upper-case SP is the stack pointer, not a symbol"
  (define asm (compile-gnu (function "f4" "MOV X.a, SP" "add x0, x.a, #16" "ret")))
  (check-equal? (operand-of asm #px"^\\s*mov\\s" 1) "sp" asm))
