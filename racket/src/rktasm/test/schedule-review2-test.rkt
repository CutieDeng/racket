#lang racket
(require "../driver/wiring.rkt")   ; 装配组件的接口 (docs/design-structure.md §5)

;; ============================================================
;; 调度 (ASMP_SCHED=1) 的依赖: 评审 2 U-10..U-17
;; ============================================================
;; 端到端: 汇编 GNU 输入, 看输出指令的先后 (含 .inst 行, 按其注释里的原指令)。原样复现评审
;; 的探测程序 (scratchpad review2/roles/t); U-10/U-11 另在本机链接运行验证过结果。

(require rackunit
         rackunit/text-ui
         racket/runtime-path
         racket/file
         "../pipeline/component/schedule.rkt"
         "../parser/util/ast.rkt"
         "../parser/component/gnu-parser.rkt"
         "../pipeline/util/regalloc/types.rkt")

(require (only-in "../assembler/component/assemble.rkt" assemble as-options default-as-options))
(define-runtime-path rktasm-root "..")

(define (assemble-sched src)
  (define dir (make-temporary-file "asmp-sched-r2-~a" 'directory))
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
                 #:when (regexp-match? #px"^\\s+([a-z]|\\.inst)" l))
        (string-downcase (string-trim l))))
    (lambda () (delete-directory/files dir))))

(define (function . body)
  (string-append ".asmp.function f export\n" (string-join body "\n") "\n  ret\n.asmp.end_function\n"))

;; 第一条含 text 的输出行的位置
(define (pos lines text)
  (or (index-where lines (lambda (l) (string-contains? l text)))
      (error 'pos "没有 ~a:\n~a" text (string-join lines "\n"))))

(define-syntax-rule (check-before lines a b)
  (check-true (< (pos lines a) (pos lines b)) (format "~a 应在 ~a 之前:\n~a" a b (string-join lines "\n"))))

(define (line->ins text)
  (define-values (items _s)
    (parse-gnu-line/state text 't 2
                          (let-values ([(n s) (parse-gnu-line/state ".asmp.function f export" 't 1 (make-gnu-state))]) s)))
  (findf ast-ins? items))


(define NZCV (reg-id 'nzcv 0 'nzcv #f))
(define review2-schedule-tests
  (test-suite
   "调度的依赖 (评审 2 U-10..U-17)"

   ;; U-10: .call 之后的 NZCV 写者原先提到 .call 之前 (运行得 110, 应 111)
   (test-case "U-10 .call 之后的 NZCV 写者不提前"
     (define ls (assemble-sched
                 (string-append
                  ".function clob (inout: x.v)\nentry:\n  adds x.v, x.v, #0\n  ret\n.end\n"
                  ".function app export ()\nentry:\n  stp x29, x30, [sp, #-16]!\n  mov x29, sp\n"
                  "  ldr x9, [x0]\n  ldr x4, [x0, #8]\n  .call clob (\n    x.v=x9\n  )\n"
                  "  adds x5, x1, x2\n  adc x6, x4, xzr\n  add x0, x6, x9\n"
                  "  ldp x29, x30, [sp], #16\n  ret\n.end\n")))
     (check-before ls "bl clob" "adds x5"))

   ;; U-11: .call 之后写物理寄存器的指令原先提到 .call 之前, 被被调方破坏 (运行得 27, 应 1046)
   (test-case "U-11 .call 写调用方的物理寄存器"
     (define ls (assemble-sched
                 (string-append
                  ".function clob3 (inout: x.v)\nentry:\n  add x.t1, x.v, #1\n  add x.t2, x.v, #2\n"
                  "  add x.t3, x.v, #3\n  add x.t4, x.v, #4\n  eor x.v, x.t1, x.t2\n  eor x.v, x.v, x.t3\n"
                  "  eor x.v, x.v, x.t4\n  ret\n.end\n"
                  ".function app export ()\nentry:\n  stp x29, x30, [sp, #-16]!\n  mov x29, sp\n"
                  "  ldr x9, [x0]\n  .call clob3 (\n    x.v=x9\n  )\n  mov x3, #42\n  mov x4, #1000\n"
                  "  add x0, x9, x3\n  add x0, x0, x4\n  ldp x29, x30, [sp], #16\n  ret\n.end\n")))
     (check-before ls "bl clob3" "mov x3, #42")
     (check-before ls "bl clob3" "mov x4, #1000"))

   ;; U-10: 标志已死的写者不插到后面的写者与其读者之间 (中间隔一个 .call)
   (test-case "U-10 真写者保持源序"
     (define nodes
       (vector (sched-node 0 (ast-ins 'adds #f '() no-srcloc) '() (list NZCV) 1 'none 'none)
               (sched-node 1 (ast-directive 'call 'g (hash) no-srcloc) '() '() 1 'none 'none)
               (sched-node 2 (ast-ins 'cmp #f '() no-srcloc) '() (list NZCV) 1 'none 'none)
               (sched-node 3 (ast-ins 'cset #f '() no-srcloc) (list NZCV) '() 1 'none 'none)))
     (define-values (succs preds) (build-region-dag nodes))
     ;; adds -> .call -> cmp (.call 既读又写标志, 独立复审 r11 F8)
     (check-not-false (member 1 (vector-ref succs 0)) "adds -> .call")
     (check-not-false (member 2 (vector-ref succs 1)) ".call -> cmp"))

   ;; 读标志者 (adcs、cset) 排在其后会改写 NZCV 的 .call 之前 (合并 v9.3-dev fa5e79e38d 时补的
   ;; 回归: 本分支原先 .call 与它们之间无边, adds; bl; adcs 本机运行得 d 少 1)
   (test-case "读标志者排在其后改写 NZCV 的 .call 之前"
     (define (reaches? succs from to)
       (let loop ([todo (list from)] [seen '()])
         (cond [(null? todo) #f]
               [(eqv? (car todo) to) #t]
               [(memv (car todo) seen) (loop (cdr todo) seen)]
               [else (loop (append (cdr todo) (vector-ref succs (car todo))) (cons (car todo) seen))])))
     (define-values (s1 _p1)
       (build-region-dag
        (vector (sched-node 0 (ast-ins 'adds #f '() no-srcloc) '() (list NZCV) 1 'none 'none)
                (sched-node 1 (ast-ins 'adcs #f '() no-srcloc) (list NZCV) (list NZCV) 1 'none 'none)
                (sched-node 2 (ast-directive 'call 'g (hash) no-srcloc) '() '() 1 'none 'none))))
     (check-true (reaches? s1 1 2) "adcs ->* .call")
     (define-values (s2 _p2)
       (build-region-dag
        (vector (sched-node 0 (ast-ins 'adds #f '() no-srcloc) '() (list NZCV) 1 'none 'none)
                (sched-node 1 (ast-ins 'cset #f '() no-srcloc) (list NZCV) '() 1 'none 'none)
                (sched-node 2 (ast-ins 'cmp #f '() no-srcloc) '() (list NZCV) 1 'none 'none)
                (sched-node 3 (ast-directive 'call 'g (hash) no-srcloc) '() '() 1 'none 'none))))
     (check-true (reaches? s2 1 3) "cset ->* .call"))

   ;; U-12: RCWCLR/RCWSET/RCWSWP 在 ldst/memop 组, 原先不算写 NZCV
   (test-case "U-12 RCW* 写 NZCV"
     (define ls (assemble-sched (function "  ldr x9, [x5]" "  rcwclr x9, x1, [x2]" "  cset w3, eq"
                                          "  str w3, [x4]")))
     (check-before ls "rcwclr" "cset w3"))

   ;; U-16: SETG*O (FEAT_MOPS_GO) 原先不算 MOPS: 写回的 x1! 记成只读
   (test-case "U-16 SETGO* 写回寄存器"
     (define ls (assemble-sched (function "  setgop [x0]!, x1!" "  setgom [x0]!, x1!" "  setgoe [x0]!, x1!"
                                          "  add x5, x1, #1" "  str x5, [x6]")))
     (check-before ls "setgoe" "add x5, x1"))

   ;; 评审 3 U-4: 装载原先只依赖最近一个可能别名的存储; 别名不传递, str [x0] 与 str [x0, #16]
   ;; 之间没有边, ldr [x1] (x1 可能等于 x0) 排到了 str [x0] 之前
   (test-case "U-4 装载依赖全部可能别名的存储"
     (define ls (assemble-sched (function "  mul x2, x2, x2" "  mul x2, x2, x2" "  str x2, [x0, #0]"
                                          "  str x3, [x0, #16]" "  ldr x4, [x1]" "  add x0, x4, #0")))
     (check-before ls "str x2, [x0" "ldr x4, [x1]"))

   ;; 评审 3 U-5: SVE 字节访存写明 lsl #0 时匹配不到编码, 访存类别原先落成 'none, ldrb 排到
   ;; st1b 之前 (流模式运行得 16, 应 194481)
   (test-case "U-5 写明 lsl #0 的 SVE 字节存储不与装载换序"
     (define ls (assemble-sched (function "  smstart sm" "  ptrue p0.b" "  mov z0.b, #5" "  add z0.b, z0.b, z0.b"
                                          "  add z0.b, z0.b, z0.b" "  st1b {z0.b}, p0, [x0, x1, lsl #0]"
                                          "  ldrb w3, [x2]" "  add w3, w3, #1" "  mul w3, w3, w3" "  mul w3, w3, w3"
                                          "  smstop sm" "  mov x0, x3")))
     (check-before ls "st1b" "ldrb w3"))

   ;; U-13: LDAP 成对、LSUI 的非特权独占 (LDATXR) 原先不算有序访存
   (test-case "U-13 获取语义与独占的访存不换序"
     (define ls (assemble-sched (function "  ldr x9, [x8]" "  ldap x0, x1, [x9]" "  ldr x5, [x6]"
                                          "  mul x5, x5, x5" "  mul x5, x5, x5" "  str x5, [x7]"
                                          "  ldatxr x10, [x9]" "  ldr x11, [x12]" "  mul x11, x11, x11"
                                          "  str x11, [x13]")))
     (check-before ls "ldap x0, x1" "ldr x5")
     (check-before ls "ldatxr" "ldr x11"))

   ;; U-13 的正则按族改写时一度漏了 LDAPURS[BHW] 与成对原子 LDCLRP/LDSETP 的 A/L/AL 形式
   ;; (原正则有): 一并查
   (test-case "U-13 LDAPURSW 与成对原子 LDCLRPA 不换序"
     (define ls (assemble-sched (function "  ldr x9, [x8]" "  ldapursw x3, [x9]" "  ldr x5, [x6]"
                                          "  mul x5, x5, x5" "  mul x5, x5, x5" "  str x5, [x7]"
                                          "  ldclrpa x0, x1, [x9]" "  ldr x11, [x12]" "  mul x11, x11, x11"
                                          "  str x11, [x13]")))
     (check-before ls "ldapursw" "ldr x5")
     (check-before ls "ldclrpa" "ldr x11"))

   ;; U-14: MOPS 序言、主体、收尾之间原先插入无关指令
   (test-case "U-14 MOPS 三条相邻"
     (define ls (assemble-sched (function "  ldr x9, [x3]" "  cpyfp [x0]!, [x1]!, x2!"
                                          "  cpyfm [x0]!, [x1]!, x2!" "  cpyfe [x0]!, [x1]!, x2!"
                                          "  add x10, x9, #1" "  mul x11, x10, x10" "  str x11, [x4]")))
     (check-equal? (add1 (pos ls "cpyfp")) (pos ls "cpyfm"))
     (check-equal? (add1 (pos ls "cpyfm")) (pos ls "cpyfe")))

   ;; U-15: STZ2G 清零 32 字节, 原先按寄存器当 8 字节, [x1, #16] 的加载提到它之前
   (test-case "U-15 标签存储按颗粒算访问宽度"
     (define ls (assemble-sched (function "  ldr x9, [x8]" "  add x9, x9, #1" "  stz2g x9, [x1, #0]"
                                          "  ldr x2, [x1, #16]" "  mul x2, x2, x2" "  str x2, [x3]")))
     (check-before ls "stz2g" "ldr x2, [x1, #16]"))

   ;; U-17: xzr 的号也是 31, 原先 adds xzr / ldadd x1, xzr 当写 SP 的屏障
   (test-case "U-17 写 xzr 不是屏障"
     (for ([t (list "adds xzr, x1, x2" "ldadd x1, xzr, [x2]" "cmp x1, x2")])
       (check-false (barrier? (line->ins t)) t))
     (check-not-false (barrier? (line->ins "add sp, sp, #16")) "写 sp")
     ;; 评审 3 U-9: udf 一定引发异常 (LLVM hasSideEffects), 原先不是屏障
     (check-not-false (barrier? (line->ins "udf #0")) "udf"))
))

(module+ test
  (void (run-tests review2-schedule-tests)))
