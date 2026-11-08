#lang racket
(require "../driver/wiring.rkt")   ; 装配组件的接口 (docs/design-structure.md §5)

;; ============================================================
;; 控制流图的构建 (semantic/util/control-flow.rkt)
;; ============================================================
;; 原为该模块里只打印的 module+ test (要装配才能解析指令, 跑不起来; 评审 1 R4-1)

(require rackunit
         rackunit/text-ui
         "../parser/util/ast.rkt"
         "../parser/util/parser.rkt"
         "../semantic/util/control-flow.rkt")

(define (label name) (ast-directive 'label name '() no-srcloc))

;; start: mov/cmp/b.ge done; loop: add/cmp/b.lt loop; done: ret
(define items
  (list (ast-directive 'function 'main '() no-srcloc)
        (label 'start)
        (parse-instruction '(mov x0 0))
        (parse-instruction '(cmp x0 10))
        (parse-instruction '(b.ge done))
        (label 'loop)
        (parse-instruction '(add x0 x0 1))
        (parse-instruction '(cmp x0 10))
        (parse-instruction '(b.lt loop))
        (label 'done)
        (parse-instruction '(ret))))

(define control-flow-tests
  (test-suite
   "控制流图"

   (test-case "块、入口与边"
     (define cfg (build-cfg items 'test))
     (define fn (cfg-get-function-by-name cfg 'main))
     (check-true (asm-function? fn))
     (check-equal? (fn-block-count fn) 3)
     (define (id l) (fn-get-id fn l))
     (define (succs l) (sort (map bb-id-val (fn-successors fn (id l))) <))
     (define (preds l) (sort (map bb-id-val (fn-predecessors fn (id l))) <))
     (check-equal? (asm-function-entry fn) (id 'start))
     (check-equal? (succs 'start) (sort (list (bb-id-val (id 'loop)) (bb-id-val (id 'done))) <))
     (check-equal? (succs 'loop) (sort (list (bb-id-val (id 'loop)) (bb-id-val (id 'done))) <))
     (check-equal? (succs 'done) '())
     (check-equal? (preds 'done) (sort (list (bb-id-val (id 'start)) (bb-id-val (id 'loop))) <))
     (check-equal? (map basic-block-id (fn-exit-blocks fn)) (list (id 'done))))))

(module+ test
  (void (run-tests control-flow-tests)))
