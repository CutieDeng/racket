#lang racket

(require rackunit
         rackunit/text-ui
         "../parser/frontend.rkt"
         "../parser/ast.rkt"
         "../semantic/control-flow.rkt"
         "../pipeline/regalloc/rewriter.rkt"
         "../pipeline/regalloc/allocator.rkt"
         "../pipeline/regalloc/types.rkt"
         racket/intmap
         racket/pvector)

;; ============================================================
;; 多轮溢出重写: 分配循环每轮溢出都调用一次 rewrite-function
;; 前一轮的栈槽与临时寄存器 (x16/x17) 已在函数里, 本轮不得复用
;; ============================================================

(define (source->first-function source)
  (define results (parse-string source #:validate? #t))
  (when (parse-results-has-errors? results)
    (error 'source->first-function "parse errors:\n~a"
           (format-parse-errors-report results)))
  (define items
    (for/list ([r (in-list (parse-results-items results))]
               #:when (parse-result-ok? r))
      (parse-result-instruction r)))
  (cfg-get-function (build-cfg items) 0))

(define (spill-round fn . names)
  (rewrite-function fn (alloc-result reg-om-empty
                                     (for/pvector ([n (in-list names)]) (make-virtual-gpr n))
                                     reg-om-empty)))

(define (instructions fn)
  (for*/list ([kv (in-intmap-pairs (asm-function-blocks fn))]
              [ins (in-pvector (basic-block-instructions (cdr kv)))]
              #:when (ast-ins? ins))
    ins))

;; [x29, #off] 的 str/ldr 偏移
(define (fp-offsets fn mnem)
  (for*/list ([ins (in-list (instructions fn))]
              #:when (eq? (ast-ins-mnemonic ins) mnem)
              [op (in-list (ast-ins-operands ins))]
              #:when (and (ast-mem? op)
                          (ast-reg? (ast-mem-base op))
                          (eqv? (ast-reg-id (ast-mem-base op)) 29)))
    (ast-imm-value (ast-mem-offset op))))

(define (sp-adjust-total fn mnem)
  (for/sum ([ins (in-list (instructions fn))]
            #:when (and (eq? (ast-ins-mnemonic ins) mnem)
                        (match (ast-ins-operands ins)
                          [(list (ast-reg _ 'sp _ _ _ _ _) (ast-reg _ 'sp _ _ _ _ _) (ast-imm _ _)) #t]
                          [_ #f])))
    (ast-imm-value (third (ast-ins-operands ins)))))

(define two-operand-source #<<ASM
(: function two_rounds (abi aapcs64))
(: label entry)
(: save! all)
  (mov x29 sp)
  (mov x.a x0)
  (mov x.b x1)
  (add x0 x.a x.b)
(: load! all)
  (ret)
(: end-function)
ASM
  )

(define multiround-tests
  (test-suite
   "多轮溢出重写"

   (test-case "第二轮的栈槽排在第一轮之下"
     (define fn2 (spill-round (spill-round (source->first-function two-operand-source) 'a) 'b))
     (define stores (fp-offsets fn2 'str))
     (check-equal? (length stores) 2)
     (check-equal? (length (remove-duplicates stores)) 2 (format "store offsets ~a" stores))
     ;; 两轮各预留 16 字节, 所有槽位都在 [fp-32, fp) 内
     (check-equal? (sp-adjust-total fn2 'sub) 32)
     (check-equal? (sp-adjust-total fn2 'add) 32)
     (for ([off (in-list stores)])
       (check-true (<= -32 off -8) (format "offset ~a" off))))

   (test-case "第二轮的临时寄存器避开第一轮已占用的 x16"
     (define fn2 (spill-round (spill-round (source->first-function two-operand-source) 'a) 'b))
     (define add-ins
       (for/first ([ins (in-list (instructions fn2))]
                   #:when (eq? (ast-ins-mnemonic ins) 'add)
                   #:when (eqv? (ast-reg-id (first (ast-ins-operands ins))) 0))
         ins))
     (check-not-false add-ins)
     (define srcs (map ast-reg-id (cdr (ast-ins-operands add-ins))))
     (check-equal? (length (remove-duplicates srcs)) 2 (format "add sources ~a" srcs)))

   (test-case "合并进溢出节点的别名按代表寄存器装载/保存"
     ;; x.a 合并进 x.c, x.c 溢出: x.a 的定义要存进 x.c 的槽, mov x.c, x.a 要先装载
     (define fn
       (source->first-function #<<ASM
(: function coalesced_spill (abi aapcs64))
(: label entry)
(: save! all)
  (mov x29 sp)
  (mov x.a x0)
  (mov x.c x.a)
  (add x0 x.c 1)
(: load! all)
  (ret)
(: end-function)
ASM
                               ))
     (define rewritten
       (rewrite-function fn (alloc-result reg-om-empty
                                          (pvector (make-virtual-gpr 'c))
                                          (reg-om-set reg-om-empty
                                                      (make-virtual-gpr 'a)
                                                      (make-virtual-gpr 'c)))))
     (define texts (map ast->string (instructions rewritten)))
     (check-false (ormap (lambda (t) (regexp-match? #rx"x\\.a" t)) texts) (format "~a" texts))
     (check-equal? (length (fp-offsets rewritten 'str)) 2 (format "~a" texts))
     (check-equal? (length (fp-offsets rewritten 'ldr)) 2 (format "~a" texts)))

   (test-case "同一轮内临时寄存器不足时报错而非复用"
     (define fn
       (source->first-function #<<ASM
(: function three_loads (abi aapcs64))
(: label entry)
(: save! all)
  (mov x29 sp)
  (mov x.a x0)
  (mov x.b x1)
  (mov x.c x2)
  (madd x0 x.a x.b x.c)
(: load! all)
  (ret)
(: end-function)
ASM
                               ))
     (check-exn #rx"临时寄存器"
                (lambda () (spill-round fn 'a 'b 'c))))))

(module+ main
  (void (run-tests multiround-tests)))

(module+ test
  (void (run-tests multiround-tests)))
