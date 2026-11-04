#lang racket
(require "../driver/wiring.rkt")   ; 装配组件的接口 (docs/design-structure.md §5)

(require rackunit
         rackunit/text-ui
         "../parser/util/ast.rkt"
         "../semantic/component/use-def.rkt")

;; ============================================================
;; semantic/use-def.rkt 单元测试
;; ============================================================

(define (reg kind id) (ast-reg kind id #f #f #f #f no-srcloc))
(define (imm v) (ast-imm v no-srcloc))
(define (lbl name) (ast-label name #f no-srcloc))
(define (make-ins mnem . operands)
  (ast-ins mnem #f operands no-srcloc))

(define (roles ins)
  (map operand-ref-role (use-def-result-operands (extract-use-def ins))))

(define use-def-tests
  (test-suite
   "use-def"

   (test-suite
    "fallback 的分支判定"

    (test-case "分支助记符精确匹配"
      (for ([m '(b bl br blr brb bc ret retaa braaz blrab cbz cbnz tbz tbnz
                 cbble cbhlo cbeq cbhs)])
        (check-true (branch-mnemonic? m) (symbol->string m))))

    (test-case "b 开头的非分支不算分支"
      (for ([m '(bfi bfxil bfc bfm bic bics bsl bif bit bcax bfcvt bfdot brk bti
                 bswap cbx tbx)])
        (check-false (branch-mnemonic? m) (symbol->string m))))

    (test-case "无数据库条目的 CB<cc> 操作数全为 use"
      (check-equal? (roles (make-ins 'cbble (reg 'w 'a) (reg 'w 'b) (lbl "L")))
                    '(use use use))))

   (test-suite
    "movk"

    (test-case "Rd 读改写 (只替换一个 16 位段)"
      (check-equal? (roles (make-ins 'movk (reg 'x 'r) (imm #x5678)
                                     (ast-shift 'lsl #f no-srcloc) (imm 16)))
                    '(def+use use use use))
      (check-equal? (roles (make-ins 'movk (reg 'w 'r) (imm 1)))
                    '(def+use use)))

    (test-case "movz/movn 的 Rd 仍只写"
      (check-equal? (roles (make-ins 'movz (reg 'x 'r) (imm 1))) '(def use))
      (check-equal? (roles (make-ins 'movn (reg 'x 'r) (imm 1))) '(def use))))

   (test-suite
    "寄存器移位"

    (test-case "lsl/lsr/asr Rd, Rn, Rm: Rd 只写"
      (for ([m '(lsl lsr asr)] [k '(x w x)])
        (check-equal? (roles (make-ins m (reg k 'd) (reg k 'a) (reg k 'b)))
                      '(def use use)
                      (symbol->string m))))

    (test-case "SVE 谓词形式仍按数据库 (Zdn 读改写)"
      (define zdn (ast-reg 'z 0 #f #f 'd #f no-srcloc))
      (define pg (ast-reg 'p 0 #f #f #f 'm no-srcloc))
      (define zm (ast-reg 'z 1 #f #f 'd #f no-srcloc))
      (check-equal? (car (roles (make-ins 'lsl zdn pg zdn zm))) 'def+use)))))

(module+ main
  (void (run-tests use-def-tests)))

(module+ test
  (void (run-tests use-def-tests)))
