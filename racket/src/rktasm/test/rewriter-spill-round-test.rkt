#lang racket
(require "../driver/wiring.rkt")   ; 装配组件的接口 (docs/design-structure.md §5)
(require "support/native.rkt")   ; 本机测试的共用辅助 (评审 3 S-10)

(require rackunit
         rackunit/text-ui
         "../parser/component/frontend.rkt"
         "../parser/util/ast.rkt"
         "../semantic/util/control-flow.rkt"
         "../pipeline/util/regalloc/rewriter.rkt"
         (only-in "../pipeline/util/regalloc/frame-lift.rkt" frame-annotate)
         "../pipeline/util/regalloc/allocator.rkt"
         "../pipeline/util/regalloc/types.rkt"
         "../pipeline/component/pipeline.rkt"
         "../codegen/component/emit.rkt"
         racket/intmap
         racket/pvector
         racket/file)

;; ============================================================
;; 多轮溢出重写: 分配循环每轮溢出都调用一次 rewrite-function
;; 前一轮的栈槽与临时寄存器 (x16/x17) 已在函数里, 本轮不得复用。
;; 直接调用改写器 (pipeline/util/regalloc/rewriter.rkt) 指定溢出集合; 经完整流水线的
;; 溢出用例在 test/rewriter-multiround-test.rkt
;; ============================================================

;; 溢出重写要栈帧分析的结果 (建帧深度、sp 离开与回到入口深度的语句; frame-lift.rkt); 汇编器主流程
;; 与分配管线会做, 这里直接调改写器, 自己做
(define (analysed fn)
  (define-values (fn* problems _n) (frame-annotate fn #:mode 'auto))
  (unless (null? problems) (error 'analysed "栈帧分析认不出: ~a" problems))
  (fn-set-info (fn-set-info fn* 'frame 'auto) 'frame-analysed #t))

(define (source->first-function source)
  (define results (parse-string source #:validate? #t))
  (when (parse-results-has-errors? results)
    (error 'source->first-function "parse errors:\n~a"
           (format-parse-errors-report results)))
  (define items
    (for/list ([r (in-list (parse-results-items results))]
               #:when (parse-result-ok? r))
      (parse-result-instruction r)))
  (analysed (cfg-get-function (build-cfg items) 0)))

;; 16 字节的手写帧, 两个值
(define gcc16-source #<<ASM
.text
.asmp.function f abi=aapcs64 export
f:
  stp x29, x30, [sp, #-16]!
  mov x29, sp
  mov x.a, x0
  add x.b, x.a, x1
  add x0, x.b, x.a
  ldp x29, x30, [sp], #16
  ret
.asmp.end_function
ASM
  )

;; GNU 语法的源码
(define (gnu-source->first-function source)
  (define results (parse-string source #:syntax 'gnu #:validate? #t))
  (when (parse-results-has-errors? results)
    (error 'gnu-source->first-function "parse errors:\n~a" (format-parse-errors-report results)))
  (analysed (cfg-get-function (build-cfg (for/list ([r (in-list (parse-results-items results))]
                                                    #:when (parse-result-ok? r))
                                           (parse-result-instruction r)))
                              0)))

;; 建帧前的用户区 [sp, #16] 建帧后按 sp 存取: 溢出区放在帧记录之上 (spill-layout.rkt)
(define gcc-two-source #<<ASM
.asmp.function two_gcc abi=aapcs64 export
two_gcc:
  stp x29, x30, [sp, #-32]!
  mov x29, sp
  str x1, [sp, #16]
  mov x.a, x0
  mov x.b, x1
  add x0, x.a, x.b
  ldp x29, x30, [sp], #32
  ret
.asmp.end_function
ASM
  )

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

   ;; 改写器给出的偏移是槽在溢出区里的位置 (x29 带 'spill 注记); 加上 x29 到帧顶的距离在保存区
   ;; 大小确定之后 (frame-lower.rkt), 这里直接调改写器, 看到的是换算之前的
   (test-case "第二轮的栈槽排在第一轮之上, 不与第一轮重叠"
     (define fn2 (spill-round (spill-round (source->first-function two-operand-source) 'a) 'b))
     (define stores (fp-offsets fn2 'str))
     (check-equal? (length stores) 2)
     (check-equal? (length (remove-duplicates stores)) 2 (format "store offsets ~a" stores))
     ;; 两轮各预留 16 字节, 所有槽位都在溢出区的 [0, 32) 内
     (check-equal? (sp-adjust-total fn2 'sub) 32)
     (check-equal? (sp-adjust-total fn2 'add) 32)
     (for ([off (in-list stores)])
       (check-true (<= 0 off 24) (format "offset ~a" off))))

   (test-case "溢出区在帧记录压栈之前预留: 第二轮预留在第一轮之外, 第一轮的槽不动"
     (define fn1 (spill-round (gnu-source->first-function gcc-two-source) 'a))
     (define fn2 (spill-round fn1 'b))
     ;; 槽在溢出区里的偏移: 第一轮 a 在 0, 第二轮 b 在 16 (换算之后是 x29 + 32 + 偏移)
     (check-equal? (remove-duplicates (fp-offsets fn1 'str)) '(0))
     (check-equal? (sort (remove-duplicates (fp-offsets fn2 'str)) <) '(0 16))
     ;; 两轮的 sub sp 都在帧记录压栈之前, 还回都在弹出之后
     (define texts (map ast->string (instructions fn2)))
     (check-equal? (take texts 3) '("(sub sp sp #16)" "(sub sp sp #16)" "(stp x29 x30 (sp #-32 !))") (format "~a" texts))
     (check-equal? (take-right texts 4) '("(ldp x29 x30 (sp #32) post)" "(add sp sp #16)" "(add sp sp #16)" "(ret)") (format "~a" texts)))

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

   (test-case "有别名合并进来的溢出代表不重物化"
     ;; x.c 合并进 x.a, x.a 溢出。x.a 的定义只有 movz (可重物化), 但 add 写 x.c 即写 x.a:
     ;; 重物化在使用点只重建出 1, add 的结果丢掉。代表须照常存进栈槽 (合并 v9.3-dev 时移植)
     (define fn
       (source->first-function #<<ASM
(: function remat_alias (abi aapcs64))
(: label entry)
(: save! all)
  (mov x29 sp)
  (movz x.a 1)
  (mov x.c x.a)
  (add x.c x.c 1)
  (add x0 x.c 0)
(: load! all)
  (ret)
(: end-function)
ASM
                               ))
     (define rewritten
       (rewrite-function fn (alloc-result reg-om-empty
                                          (pvector (make-virtual-gpr 'a))
                                          (reg-om-set reg-om-empty
                                                      (make-virtual-gpr 'c)
                                                      (make-virtual-gpr 'a)))))
     (define texts (map ast->string (instructions rewritten)))
     (check-equal? (length (filter (lambda (t) (regexp-match? #rx"^\\(movz " t)) texts)) 1 (format "~a" texts))
     ;; add x0 读的是从栈槽装回的值 (add 存回的), 不是重建的 1
     (define before-use
       (for/first ([t (in-list texts)] [next (in-list (cdr texts))] #:when (regexp-match? #rx"^\\(add x0 " next)) t))
     (check-true (and before-use (regexp-match? #rx"^\\(ldr " before-use)) (format "~a" texts)))

   (test-case "x16/x17 不够时借用寄存器: madd 三个源与目标都溢出"
     (run-native-case
      madd-source '(a b c d)
      "uint64_t f(uint64_t a, uint64_t b, uint64_t c);"
      "f(a, b, c)" "a * b + c + a"))

   (test-case "越界存回: 地址寄存器不覆盖待存回的值"
     ;; 先占 40 个槽, 使 a/b 的槽在 FP-256 之外; ldp 的两个目标都要存回
     (run-native-case
      ldp-source (append (for/list ([i (in-range 40)]) (string->symbol (format "pad~a" i))) '(a b))
      "uint64_t f(const uint64_t *p);"
      "({ uint64_t m[2] = {a, b}; f(m); })" "a - b"))

   ;; 先直接调改写器溢出一轮, 再交给分配管线, 函数信息里没有「分析过」的记号 (只有 'frame):
   ;; 管线不能对它再做一次栈帧分析 —— 预留溢出区的 sub sp 已在代码里, 重算的建帧深度会多出
   ;; 溢出区的大小, 槽偏移多加一份, 写进调用方的区域 (原先槽在 [x29, #32], 即调用方的 sp)
   (test-case "已溢出重写的函数交给管线: 槽偏移不重复加溢出区"
     (define fn0 (gnu-source->first-function gcc16-source))
     (define fn (struct-copy asm-function fn0 [info (hash-remove (asm-function-info fn0) 'frame-analysed)]))
     (define result (run-pipeline (spill-round fn 'a) default-pipeline-config))
     (check-equal? (pipeline-result-errors result) '())
     (define texts (map ast->string (instructions (pipeline-result-function result))))
     ;; 16 字节的帧记录之上就是溢出区: 槽在 [x29, #16]
     (check-not-false (member "(str x16 (x29 #16))" texts) (format "~a" texts))
     (check-false (for/or ([t (in-list texts)]) (regexp-match? #rx"x29 #32" t)) (format "~a" texts)))))

;; madd 之后读回 x0: 借来的 x0 若未恢复, 结果就错
(define madd-source #<<ASM
(: function f (abi aapcs64))
(: label entry)
(: save! all)
  (mov x29 sp)
  (mov x.a x0)
  (mov x.b x1)
  (mov x.c x2)
  (madd x.d x.a x.b x.c)
  (add x0 x.d x0)
(: load! all)
  (ret)
(: end-function)
ASM
  )

(define ldp-source #<<ASM
(: function f (abi aapcs64))
(: label entry)
(: save! all)
  (mov x29 sp)
  (ldp x.a x.b (x0))
  (sub x0 x.a x.b)
(: load! all)
  (ret)
(: end-function)
ASM
  )

(define (native-with-clang?)
  (and (native-aarch64?) (find-executable-path "clang")))

;; 按给定溢出集合重写一次, 跑完余下流水线, 与 C 参考比对 20000 组输入
(define (run-native-case source spill-names c-decl c-call c-want)
  (define fn1 (rewrite-function (source->first-function source)
                                (alloc-result reg-om-empty
                                              (for/pvector ([n (in-list spill-names)])
                                                (make-virtual-gpr n))
                                              reg-om-empty)))
  (define result (run-pipeline fn1 default-pipeline-config))
  (check-equal? (pipeline-result-errors result) '())
  (define asm-text
    (parameterize ([current-emit-config (if (eq? native-asm-syntax 'apple) apple-emit-config default-emit-config)])
      (emit-function/result result)))
  (cond
    [(not (native-with-clang?))
     (printf "skip native rewriter test on ~a/~a\n" (system-type 'os) (system-type 'arch))]
    [else
     (define dir (make-temporary-file "asmp-rewriter-~a" 'directory))
     (dynamic-wind
      void
      (lambda ()
        (define asm (build-path dir "f.s"))
        (define c (build-path dir "h.c"))
        (define exe (build-path dir "h"))
        (display-to-file (string-append ".text\n.globl " (native-c-symbol "f") "\n" asm-text) asm)
        (display-to-file
         (format #<<C
#include <stdint.h>
~a
int main(void) {
  uint64_t s = 0x9e3779b97f4a7c15ULL; long bad = 0;
  for (int i = 0; i < 20000; i++) {
    s ^= s << 13; s ^= s >> 7; s ^= s << 17;
    uint64_t a = s, b = s * 3 + 1, c = s >> 3;
    if (~a != ~a) bad++;
  }
  return bad != 0;
}

C
                 c-decl c-call c-want)
         c)
        (check-true (system* (find-executable-path "clang") "-O1" c asm "-o" exe) "link")
        (check-true (system* exe) (format "run: ~a" asm-text)))
      (lambda () (delete-directory/files dir)))]))

(module+ main
  (void (run-tests multiround-tests)))

(module+ test
  (void (run-tests multiround-tests)))
