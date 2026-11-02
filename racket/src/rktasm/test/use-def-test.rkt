#lang racket

(require rackunit
         rackunit/text-ui
         "../parser/ast.rkt"
         "../semantic/use-def.rkt")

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
                    '(use use use))))))

(module+ main
  (void (run-tests use-def-tests)))

(module+ test
  (void (run-tests use-def-tests)))
