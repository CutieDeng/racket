#lang racket
(require "../driver/wiring.rkt")   ; 装配组件的接口 (docs/design-structure.md §5)

;; ============================================================
;; 调度 (ASMP_SCHED=1) 保持的次序: 端到端
;; ============================================================
;; 评审 1 R2-3..R2-8 的复现 (scratchpad review-2/e2e): 调度后这些依赖的先后不能变。

(require rackunit
         rackunit/text-ui
         racket/runtime-path
         racket/file)

(require (only-in "../assembler/component/assemble.rkt" assemble as-options default-as-options))   ; in-process 汇编
(define-runtime-path rktasm-root "..")

(define (assemble-sched src)
  (define dir (make-temporary-file "asmp-sched-order-~a" 'directory))
  (dynamic-wind
    void
    (lambda ()
      (define in-path (build-path dir "in.asm"))
      (define out-path (build-path dir "out.S"))
      (call-with-output-file in-path #:exists 'truncate/replace
        (lambda (o) (display src o)))
      (define code
        (parameterize ([current-directory rktasm-root]
                       [current-error-port (open-output-nowhere)])
          (assemble (path->string in-path)
                    #:input-syntax 'gnu
                    #:output (path->string out-path)
                    ;; --sched (库入口不读 ASMP_SCHED; v9.3-dev 5fa7596082)
                    #:options (struct-copy as-options default-as-options [scheduler-all? #t]))))
      (unless (zero? code) (error 'assemble-sched "汇编失败"))
      (for/list ([l (in-list (file->lines out-path))]
                 #:when (regexp-match? #px"^\\s+[a-z]" l))
        (string-downcase (string-trim l))))
    (lambda () (delete-directory/files dir))))

(define (function . body)
  (string-append ".asmp.function f export\n" (string-join body "\n") "\n  ret\n.asmp.end_function\n"))

;; 第一条以 prefix 开头的输出行的位置
(define (pos lines prefix)
  (or (index-where lines (lambda (l) (string-prefix? l prefix)))
      (error 'pos "没有 ~a:\n~a" prefix (string-join lines "\n"))))

(define-syntax-rule (check-before lines a b)
  (check-true (< (pos lines a) (pos lines b)) (format "~a 应在 ~a 之前:\n~a" a b (string-join lines "\n"))))

(define order-tests
  (test-suite
   "调度保持的次序"

   (test-case "R2-3 同基址按访问宽度判重叠: stp q0, q1 写 32 字节"
     (define ls (assemble-sched (function "  stp q0, q1, [x0, #0]" "  ldr x2, [x0, #16]"
                                          "  add x3, x2, #1" "  add x3, x3, #1" "  str x3, [x1]")))
     (check-before ls "stp q0, q1" "ldr x2"))

   (test-case "R2-4 获取语义的加载之后的访存不提前"
     (define ls (assemble-sched (function "  ldar x4, [x0]" "  ldr x5, [x1]" "  add x6, x5, #1"
                                          "  str x6, [x2]" "  str x4, [x3]")))
     (check-before ls "ldar x4" "ldr x5"))

   (test-case "R2-5 MOPS 序言写 NZCV"
     (define ls (assemble-sched (function "  cmp x9, x10" "  cpyfp [x0]!, [x1]!, x2!"
                                          "  cpyfm [x0]!, [x1]!, x2!" "  cpyfe [x0]!, [x1]!, x2!"
                                          "  cset w11, eq" "  str w11, [x12]")))
     (check-before ls "cmp x9" "cpyfp")
     (check-before ls "cpyfp" "cset w11"))

   (test-case "R2-5 FJCVTZS 写 NZCV"
     (define ls (assemble-sched (function "  fsqrt d1, d1" "  fsqrt d1, d1" "  fjcvtzs w0, d1"
                                          "  cset w1, eq" "  str w1, [x2]")))
     (check-before ls "fjcvtzs" "cset w1"))

   (test-case "R2-6 FFR"
     (define ls (assemble-sched (function "  setffr" "  ldff1d {z0.d}, p0/z, [x0]" "  rdffr p1.b"
                                          "  st1d {z0.d}, p1, [x1]")))
     (check-before ls "setffr" "ldff1d")
     (check-before ls "ldff1d" "rdffr"))

   (test-case "R2-7 movprfx 与其后一条相邻"
     (define ls (assemble-sched (function "  movprfx z0, z1" "  fmla z0.s, p0/m, z2.s, z3.s"
                                          "  fmla z0.s, p0/m, z4.s, z5.s" "  add x1, x2, x3"
                                          "  add x4, x5, x6")))
     (check-equal? (add1 (pos ls "movprfx")) (pos ls "fmla z0.s, p0/m, z2.s")))

   (test-case "R2-8 .call 与读写 ZA 的指令保持次序"
     (define ls (assemble-sched
                 (string-append
                  ".function sme.clear (\n  inout: x.v\n)\nentry:\n  zero {za}\n  add x.v, x.v, #1\n  ret\n.end\n"
                  ".function app export ()\nentry:\n  .save all\n  mov x9, #3\n"
                  "  fmopa za0.s, p0/m, p0/m, z0.s, z0.s\n  mova z2.s, p0/m, za0h.s[w12, 0]\n"
                  "  st1w {z2.s}, p0, [x3]\n  .call sme.clear (\n    x.v=x9\n  )\n  str x9, [x1]\n  .restore all\n  ret\n.end\n")))
     (check-before ls "mova z2.s" "bl "))))

(module+ main
  (void (run-tests order-tests)))

(module+ test
  (void (run-tests order-tests)))
