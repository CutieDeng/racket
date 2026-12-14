#lang racket
(require "../driver/wiring.rkt")   ; 装配组件的接口 (docs/design-structure.md §5)

;; ============================================================
;; 读写角色到寄存器分配的端到端检查
;; ============================================================
;;
;; 读改写的目的寄存器、内存操作数里的向量寄存器、隐式的 x30 一旦记错, 寄存器分配
;; 就会把仍活着的值所在的寄存器分给别的虚拟寄存器。每例汇编一段 GNU 语法源, 在
;; 输出里核对: 被读的寄存器在读之前没有被另一个值覆盖。
;; 例子取自评审 1 的复现 (reviews/rktasm-logimm-review-1.md R2-1、R2-2)。

(require "support/clang.rkt")   ; clang-accepts? (评审 2 S-6/S-14)
(require "support/native.rkt")  ; 本机运行 (评审 3 S-9)
(require rackunit
         rackunit/text-ui
         racket/runtime-path
         racket/file)

(require (only-in "../assembler/component/assemble.rkt" assemble))   ; in-process 汇编
(define-runtime-path rktasm-root "..")

(define (assemble-gnu src #:apple? [apple? #f])
  (define dir (make-temporary-file "asmp-roles-~a" 'directory))
  (dynamic-wind
    void
    (lambda ()
      (define in-path (build-path dir "in.asm"))
      (define out-path (build-path dir "out.S"))
      (call-with-output-file in-path #:exists 'truncate/replace
        (lambda (o) (display src o)))
      (define code
        (parameterize ([current-directory rktasm-root])
          (assemble (path->string in-path)
                    #:input-syntax 'gnu #:default-abi 'aapcs64 #:asm-syntax (if apple? 'apple 'gnu)
                    #:output (path->string out-path))))
      (unless (zero? code) (error 'assemble-gnu "汇编失败"))
      (file->string out-path))
    (lambda () (delete-directory/files dir))))

;; 输出的指令行 (去掉注释与空白, 小写)
(define (instruction-lines asm)
  (for/list ([l (in-list (string-split asm "\n"))]
             #:when (regexp-match? #px"^\\s+[a-z]" l))
    (string-downcase (string-trim (car (regexp-split #rx"//|;" l))))))

;; 第一条匹配 rx 的指令的第 k 个捕获
(define (capture lines rx [k 1])
  (for/or ([l (in-list lines)])
    (define m (regexp-match rx l))
    (and m (list-ref m k))))

(define (function . body)
  (string-append ".asmp.function f export\n"
                 (string-join body "\n")
                 "\n  ret\n.asmp.end_function\n"))

(define roles-e2e-tests
  (test-suite
   "读写角色 -> 寄存器分配"

   (test-case "SABAL 的累加器在 ld1 之后仍是 movi 的值"
     (define ls (instruction-lines
                 (assemble-gnu (function "  movi v.acc.8h, #1"
                                         "  ld1 {v.a.8b}, [x0]"
                                         "  ld1 {v.b.8b}, [x1]"
                                         "  sabal v.acc.8h, v.a.8b, v.b.8b"
                                         "  st1 {v.acc.8h}, [x2]"))))
     (define acc (capture ls #px"^movi (v[0-9]+)\\.8h"))
     (check-equal? (capture ls #px"^sabal (v[0-9]+)\\.8h") acc)
     (check-not-equal? (capture ls #px"^ld1 \\{ ?(v[0-9]+)\\.8b ?\\}, \\[x0\\]") acc)
     (check-not-equal? (capture ls #px"^ld1 \\{ ?(v[0-9]+)\\.8b ?\\}, \\[x1\\]") acc))

   (test-case "BIC 向量立即数读目的寄存器"
     (define ls (instruction-lines
                 (assemble-gnu (function "  ld1 {v.a.4s}, [x0]"
                                         "  ld1 {v.b.4s}, [x1]"
                                         "  st1 {v.b.4s}, [x2]"
                                         "  bic v.a.4s, #255"
                                         "  st1 {v.a.4s}, [x3]"))))
     (define a (capture ls #px"^ld1 \\{ ?(v[0-9]+)\\.4s ?\\}, \\[x0\\]"))
     (check-equal? (capture ls #px"^bic (v[0-9]+)\\.4s") a)
     (check-not-equal? (capture ls #px"^ld1 \\{ ?(v[0-9]+)\\.4s ?\\}, \\[x1\\]") a))

   (test-case "PACIA 的 Xd 读改写"
     (define ls (instruction-lines
                 (assemble-gnu (function "  mov x.p, x0"
                                         "  ldr x.k, [x1]"
                                         "  ldr x.q, [x1, #8]"
                                         "  pacia x.p, x.k"
                                         "  str x.q, [x2]"
                                         "  str x.p, [x2, #8]"))))
     (define p (capture ls #px"^pacia (x[0-9]+), "))
     (check-equal? (capture ls #px"^str (x[0-9]+), \\[x2, #8\\]") p)
     (check-not-equal? (capture ls #px"^ldr (x[0-9]+), \\[x1, #8\\]") p)
     ;; x.p 来自 x0: 要么就分到 x0, 要么有 mov 从 x0 取
     (check-true (or (equal? p "x0")
                     (and (member (format "mov ~a, x0" p) ls) #t))))

   (test-case "SCLAMP 的 Zd 是被夹的值"
     (define ls (instruction-lines
                 (assemble-gnu (function "  ld1d {z.v.d}, p0/z, [x0]"
                                         "  ld1d {z.lo.d}, p0/z, [x1]"
                                         "  ld1d {z.hi.d}, p0/z, [x2]"
                                         "  sclamp z.v.d, z.lo.d, z.hi.d"
                                         "  st1d {z.v.d}, p0, [x3]"))))
     (check-equal? (capture ls #px"^sclamp (z[0-9]+)\\.d")
                   (capture ls #px"^ld1d \\{ ?(z[0-9]+)\\.d ?\\}, p0/z, \\[x0\\]")))

   (test-case "gather 的向量变址在 gather 之前不被覆盖"
     (define ls (instruction-lines
                 (assemble-gnu (function "  ld1d {z.idx.d}, p0/z, [x1]"
                                         "  ld1d {z.t.d}, p0/z, [x2]"
                                         "  ld1d {z.r.d}, p0/z, [x0, z.idx.d, lsl #3]"
                                         "  st1d {z.t.d}, p0, [x3]"
                                         "  st1d {z.r.d}, p0, [x4]"))))
     (define idx (capture ls #px"^ld1d \\{ ?(z[0-9]+)\\.d ?\\}, p0/z, \\[x1\\]"))
     (check-equal? (capture ls #px"^ld1d \\{ ?z[0-9]+\\.d ?\\}, p0/z, \\[x0, (z[0-9]+)\\.d") idx)
     (check-not-equal? (capture ls #px"^ld1d \\{ ?(z[0-9]+)\\.d ?\\}, p0/z, \\[x2\\]") idx))

   ;; 评审 2 S-7 之后查到: 分支表原先没有 bc.cond 与 CB<cc>, CFG 不连到 Lt 的边, x.a 在 Lt
   ;; 的使用看不到, 分配给它的寄存器先给了 x.c (两次 ldr 都写 x0)
   (test-case "bc.eq、cbeq 的目标处用的值在分支之前不被覆盖"
     (for ([branch (in-list '("  cmp x.c, #0\n  bc.eq Lt" "  cbeq x.c, #0, Lt" "  cmp x.c, #0\n  b.eq Lt"))])
       (define ls (instruction-lines
                   (assemble-gnu (string-append
                                  ".asmp.function f export\nf:\n"
                                  "  ldr x.a, [x1]\n  ldr x.c, [x2]\n  add x.c, x.c, #1\n"
                                  branch "\n  mov x0, x.c\n  ret\nLt:\n  add x0, x.a, #7\n  ret\n"
                                  ".asmp.end_function\n"))))
       (define a (capture ls #px"^ldr (x[0-9]+), \\[x1\\]"))
       (check-not-equal? (capture ls #px"^ldr (x[0-9]+), \\[x2\\]") a branch)
       (check-equal? (capture ls #px"^add x0, (x[0-9]+), #7") a branch)))

   ;; 评审 3 R-6/U-1: 条件尾调用 (取到时控制交给 ext) 原先不算尾调用, 不读参数寄存器, 已设好的
   ;; x0 被 ldr 的值占用 (ELF 运行 taken=1001, 应 43)
   (test-case "条件尾调用读被调方的参数寄存器"
     (for ([br (in-list '("cmp x1, #0\n  b.eq ext" "cmp x1, #0\n  bc.eq ext" "cbz x1, ext" "cbnz x1, ext"
                          "tbz x1, #3, ext" "cbeq x1, #0, ext" "cmp x1, #0\n  b.al ext"))])
       (define ls (instruction-lines
                   (assemble-gnu (string-append
                                  ".asmp.extern ext abi=aapcs64\n.asmp.function f export\nf:\n"
                                  "  mov x0, #42\n  ldr x.t, [x2]\n  " br "\n  add x0, x.t, #1\n  ret\n"
                                  ".asmp.end_function\n"))))
       (check-not-equal? (capture ls #px"^ldr (x[0-9]+), \\[x2\\]") "x0" br)))

   ;; 评审 3 U-3: smc/hvc 原先不读 SMCCC 参数、不写结果寄存器 (评审 2 U-2 只修了 svc): mov x0/x1
   ;; 之后的装载分到 x0/x1, 跨 smc 的值放在 x0-x17
   (test-case "smc/hvc 按 SMCCC 读写 x0-x17"
     (for ([m (in-list '("smc #0" "hvc #0"))])
       (define ls (instruction-lines
                   (assemble-gnu (string-append
                                  ".asmp.function f export\nf:\n  .save all\n  mov fp, sp\n"
                                  "  mov x0, #0x40\n  mov x1, #7\n  ldr x.t, [x2]\n  ldr x.u, [x3]\n  " m "\n"
                                  "  add x0, x.t, x.u\n  .restore all\n  ret\n.asmp.end_function\n"))))
       (for ([rx (list #px"^ldr (x[0-9]+), \\[x2\\]$" #px"^ldr (x[0-9]+), \\[x3\\]$")])
         (define r (capture ls rx))
         (check-true (and r (>= (string->number (substring r 1)) 18)) (format "~a: ~a" m (string-join ls "\n"))))))

   ;; 评审 3 R-6: 只经条件尾调用写内存的函数原先记为不写内存, 重物化把调用之前的装载挪到调用之后
   (test-case "条件尾调用计入写内存的摘要"
     (define ls (instruction-lines
                 (assemble-gnu (string-append
                                ".asmp.function w abi=aapcs64\nw:\n  mov x9, #77\n  str x9, [x0]\n  ret\n.asmp.end_function\n"
                                ".asmp.function g abi=aapcs64\ng:\n  cbnz x1, w\n  ret\n.asmp.end_function\n"
                                ".asmp.function top abi=aapcs64 export\ntop:\n  .save all\n  mov fp, sp\n"
                                "  mov x.p, x0\n  mov x.o, x2\n  ldr x.v, [x.p]\n"
                                "  mov x0, x.p\n  mov x1, #1\n  bl g\n  mov x0, x.p\n  mov x1, #0\n  bl g\n"
                                "  str x.v, [x.o]\n  .restore all\n  ret\n.asmp.end_function\n"))))
     (define (index-of rx) (for/first ([l (in-list ls)] [i (in-naturals)] #:when (regexp-match? rx l)) i))
     (define first-bl (index-of #px"^bl g$"))
     (check-not-false first-bl)
     (check-true (< (index-of #px"^ldr x[0-9]+, \\[x[0-9]+\\]$") first-bl) (string-join ls "\n")))

   (test-case "gather 的向量基址在 gather 之前不被覆盖"
     (define ls (instruction-lines
                 (assemble-gnu (function "  ld1d {z.base.d}, p0/z, [x1]"
                                         "  ld1d {z.t.d}, p0/z, [x2]"
                                         "  ld1d {z.r.d}, p0/z, [z.base.d, #8]"
                                         "  st1d {z.t.d}, p0, [x3]"
                                         "  st1d {z.r.d}, p0, [x4]"))))
     (define base (capture ls #px"^ld1d \\{ ?(z[0-9]+)\\.d ?\\}, p0/z, \\[x1\\]"))
     (check-equal? (capture ls #px"^ld1d \\{ ?z[0-9]+\\.d ?\\}, p0/z, \\[(z[0-9]+)\\.d, #8\\]") base)
     (check-not-equal? (capture ls #px"^ld1d \\{ ?(z[0-9]+)\\.d ?\\}, p0/z, \\[x2\\]") base))

   (test-case "大写的物理寄存器是寄存器 (评审 1 R3-1)"
     (define ls (instruction-lines
                 (assemble-gnu (function "  add x.t, x1, x2"
                                         "  mov X0, #7"
                                         "  ADD V2.4S, V3.4S, V4.4S"
                                         "  ldr X3, [SP, #8]"
                                         "  add x0, x.t, X3"))))
     (define t (capture ls #px"^add (x[0-9]+), x1, x2"))
     (check-not-equal? t "x0")
     (check-not-equal? t "x3")
     (check-equal? (capture ls #px"^add x0, (x[0-9]+), x3") t)
     (check-not-false (member "add v2.4s, v3.4s, v4.4s" ls) (string-join ls "\n")))

   (test-case "有 save! 时 ret 读 x30: 不保存 x30 的 save! 下虚拟寄存器不分到 x30"
     ;; 只保存 x19-x29 (不含 x30); 27 个同时活着的 GPR 用满 x0-x15、x19-x29。x29 要列上: 没有
     ;; 建帧时它可分配, 显式列表覆盖不了分配结果报错 (评审 2 U-4; 原先列表只到 x28, x29 被改写不保存)
     (define live (for/list ([i (in-range 27)]) (format "x.v~a" i)))
     (define ls (instruction-lines
                 (assemble-gnu
                  (string-append
                   ".asmp.function f export\n"
                   "  .save x19, x20, x21, x22, x23, x24, x25, x26, x27, x28, x29\n"
                   (string-append*
                    (for/list ([v (in-list live)] [i (in-naturals)])
                      (format "  ldr ~a, [x0, #~a]\n" v (* 8 i))))
                   (string-append*
                    (for/list ([v (in-list live)] [i (in-naturals)])
                      (format "  str ~a, [x1, #~a]\n" v (* 8 i))))
                   "  .restore x19, x20, x21, x22, x23, x24, x25, x26, x27, x28, x29\n"
                   "  ret\n.asmp.end_function\n"))))
     (check-false (for/or ([l (in-list ls)]) (regexp-match? #px"\\b[xw]30\\b|\\blr\\b" l))
                  (string-join ls "\n")))))

;; ============================================================
;; 可伸缩值的溢出 (评审 1 R5-8): z 按 VL、谓词按 PL 存取, 溢出区由 addvl 预留
;; ============================================================



;; movprfx 与下一条: 溢出的装载/存回不能插在两条之间 (评审 2 U-7)。n 个 z 值, w_i = v_i +
;; v_(i+1) 全部活到最后 (movprfx 的源、后一条的源、movprfx 的目的都会溢出), 交替用不带谓词与
;; 带合并谓词的 movprfx
(define (movprfx-spill-source n)
  (define (p fmt . a) (string-append (apply format fmt a) "\n"))
  (string-append
   (p ".asmp.function mp export") (p "mp:") (p "  .save all") (p "  mov fp, sp")
   (p "  ptrue p0.d") (p "  mov x.p, x0")
   (string-append* (for/list ([i n]) (string-append (p "  ld1d {z.v~a.d}, p0/z, [x.p]" i) (p "  incb x.p"))))
   (string-append*
    (for/list ([i (in-range 0 (sub1 n))])
      (string-append
       (if (even? i) (p "  movprfx z.w~a, z.v~a" i i) (p "  movprfx z.w~a.d, p0/m, z.v~a.d" i i))
       (p "  add z.w~a.d, p0/m, z.w~a.d, z.v~a.d" i i (add1 i)))))
   (p "  mov z.s.d, z.w0.d")
   (string-append*
    (for/list ([i (in-range 1 (sub1 n))])
      (string-append (p "  lsl z.s.d, z.s.d, #1") (p "  add z.s.d, z.s.d, z.w~a.d" i))))
   (p "  st1d {z.s.d}, p0, [x1]") (p "  .restore all") (p "  ret") (p ".asmp.end_function")))

(define sve-spill-tests
  (test-suite
   "可伸缩值的溢出"



   (test-case "movprfx 与下一条之间不插装载/存回 (评审 2 U-7)"
     (define asm (assemble-gnu (movprfx-spill-source 32)))
     (define ls (instruction-lines asm))
     (define pairs (for/list ([l ls] [next (cdr ls)] #:when (regexp-match? #px"^movprfx " l)) next))
     (check-equal? (length pairs) 31)
     (check-true (andmap (lambda (l) (regexp-match? #px"^add z" l)) pairs) (string-join pairs "\n"))
     ;; 有溢出的目的: 后一条之后存回
     ;; (存回之前先把槽的地址算进一个 GPR: add xT, x29, #n, 可能再 addvl; 帧顶布局)
     (check-true (for/or ([l ls] [rest (cddr (append ls '("" "")))] [tail (in-naturals 2)])
                   (and (regexp-match? #px"^movprfx " l)
                        (let ([after (dropf (list-tail ls tail)
                                            (lambda (x) (regexp-match? #px"^(add x[0-9]+, x29, #|addvl x[0-9]+, x[0-9]+, #)" x)))])
                          (and (pair? after) (regexp-match? #px"^str z" (car after)))))))
     (check-true (clang-accepts? asm)))

   (test-case "溢出区超过 31 个 VL: addvl 拆成几条 (立即数 [-32, 31])"
     ;; 40 个 z 值溢出 44 个 VL; 原先写成 addvl sp, sp, #-44, 两个汇编器都拒
     (define asm (assemble-gnu (movprfx-spill-source 40)))
     (define adj (for/list ([l (instruction-lines asm)] #:when (regexp-match? #px"^addvl sp, sp, #" l))
                   (string->number (cadr (regexp-match #px"#(-?[0-9]+)$" l)))))
     (check-true (andmap (lambda (k) (<= -32 k 31)) adj) (format "~a" adj))
     (check-true (> (length adj) 2) (format "~a" adj))
     (check-equal? (apply + adj) 0)
     (check-true (clang-accepts? asm)))

   (test-case "重载拆分 (remat-split) 的装载在 movprfx 之前 (评审 2 U-7)"
     ;; x.c 从不变的基址装载、跨调用活着: 拆成在使用点重载, 使用点是 movprfx 后的 cpy
     (define asm
       (assemble-gnu
        (string-append
         ".asmp.extern ext\n.asmp.function rs export\nrs:\n  .save all\n  mov fp, sp\n"
         "  mov x.b, x0\n  ldr x.c, [x.b, #8]\n  bl ext\n  ptrue p0.d\n  ld1d {z.s.d}, p0/z, [x.b]\n"
         "  movprfx z.t, z.s\n  cpy z.t.d, p0/m, x.c\n  st1d {z.t.d}, p0, [x.b]\n  bl ext\n"
         "  add x0, x.c, #1\n  .restore all\n  ret\n.asmp.end_function\n")))
     (define ls (instruction-lines asm))
     (define after (for/first ([l ls] [next (cdr ls)] #:when (regexp-match? #px"^movprfx " l)) next))
     (check-true (regexp-match? #px"^cpy " after) (string-join ls "\n"))
     (check-true (clang-accepts? asm)))))

;; ============================================================
;; 同一条指令里须为不同寄存器的操作数 (评审 2 U-6/V-2、V-3)
;; ============================================================
;; 源只在本条指令里活着、目的之后不再用时, 原先与状态寄存器、写回的基址、另一个目的分到
;; 同一个寄存器: stxr w0, x0, [x1]、ldr x1, [x1], #8、ldp x1, x1, [x1] (clang 都拒);
;; ldp x1, x1, [x1], #16 两个汇编器都收, 但 Rt = Rt2 是 ARM ARM 的 CONSTRAINED
;; UNPREDICTABLE。

;; (名字 指令 须两两不同的前 k 个寄存器 源 ...): 不写回的 LDP 的基址可以是目的
(define distinct-cases
  (list (list "stxr" #px"^stxr " 3 "  add x.v, x1, #1" "  add x.p, x2, #8" "  stxr w.s, x.v, [x.p]" "  mov w0, w.s")
        (list "stxp" #px"^stxp " 4 "  add x.v, x1, #1" "  add x.u, x1, #2" "  add x.p, x2, #8"
              "  stxp w.s, x.v, x.u, [x.p]" "  mov w0, w.s")
        (list "ldr 后变址" #px"^ldr " 2 "  add x.b, x1, #8" "  ldr x.a, [x.b], #8")
        (list "ldr 前变址" #px"^ldr " 2 "  add x.b, x1, #8" "  ldr x.a, [x.b, #8]!")
        (list "ldp 后变址" #px"^ldp " 3 "  add x.b, x1, #8" "  ldp x.a, x.c, [x.b], #16")
        (list "ldp" #px"^ldp " 2 "  add x.b, x1, #8" "  ldp x.a, x.c, [x.b]")))

(define distinct-tests
  (test-suite
   "同一条指令里须为不同寄存器的操作数"

   (test-case "状态、写回基址、两个目的分到不同的寄存器"
     (for ([c (in-list distinct-cases)])
       (match-define (list name rx k body ...) c)
       (define asm (assemble-gnu (apply function body)))
       (define line (findf (lambda (l) (regexp-match? rx l)) (instruction-lines asm)))
       (define nums (take (regexp-match* #px"\\b[wx]([0-9]+)\\b" line #:match-select cadr) k))
       (check-equal? (length (remove-duplicates nums)) k (format "~a: ~a" name line))
       (check-true (clang-accepts? asm) name)))

   ;; 评审 2 R-17: v.b 同在 {a, b} 与 {b, c} 两组; 原先各成一组, 后着色的覆盖先前的颜色,
   ;; 输出 st1 { v3.16b, v5.16b } (clang 拒)。现在按相对位置并成 {a, b, c}
   (test-case "同一个寄存器在两个列表里: 并成一组"
     (define asm (assemble-gnu (function "  ld1 {v.a.16b, v.b.16b}, [x0]" "  ld1 {v.c.16b}, [x1]"
                                         "  st1 {v.b.16b, v.c.16b}, [x2]" "  st1 {v.a.16b, v.b.16b}, [x3]")))
     (for ([l (instruction-lines asm)] #:when (regexp-match? #px"^(ld1|st1) \\{" l))
       (define ns (map string->number (regexp-match* #px"v([0-9]+)\\." l #:match-select cadr)))
       (check-equal? ns (for/list ([i (length ns)]) (+ (car ns) i)) l))
     (check-true (clang-accepts? asm)))

   (test-case "同一个寄存器在两个列表里的相对位置矛盾: 报错"
     (check-exn #rx"同一位置有两个寄存器|相对位置矛盾"
                (lambda ()
                  (parameterize ([current-error-port (open-output-nowhere)])
                    (assemble-gnu (function "  ld1 {v.a.16b, v.b.16b}, [x0]" "  ld1 {v.c.16b}, [x1]"
                                            "  st1 {v.a.16b, v.c.16b}, [x2]" "  st1 {v.b.16b}, [x3]"))))))

   ;; 评审 2 R-19: .save/.restore 写 FPR 虚拟寄存器, 压力下原先迭代到上限
   (test-case ".save/.restore 的 FPR 虚拟寄存器降成复制"
     (define src
       (string-append
        ".asmp.function vs abi=aapcs64 export\nvs:\n  .save all\n  mov fp, sp\n"
        (string-append* (for/list ([i 34]) (format "  ldr q.v~a, [x0, #~a]\n" i (* 16 i))))
        "  ldr q.t, [x1]\n  .save q.t\n  add v.t.4s, v.t.4s, v.t.4s\n  str q.t, [x2]\n  .restore q.t\n  str q.t, [x3]\n"
        "  add v.s.4s, v.v0.4s, v.v1.4s\n"
        (string-append* (for/list ([i (in-range 2 34)]) (format "  add v.s.4s, v.s.4s, v.v~a.4s\n" i)))
        "  str q.s, [x4]\n  .restore all\n  ret\n.asmp.end_function\n"))
     (define asm (assemble-gnu src))
     (check-true (clang-accepts? asm))
     ;; 评审 3 S-9: 原先只查 clang 收。本机运行: .save 之后改写的值存到 x2, .restore 之后的原值存到 x3
     (cond
       [(not (and (native-aarch64?) (find-executable-path "clang")))
        (skip-native "FPR 虚拟寄存器 .save/.restore 的本机运行 (需 macOS 或 Linux 的 aarch64 与 clang)")]
       [else
        (call-with-temp-dir
         (lambda (dir)
           (define s-path (build-path dir "vs.s"))
           (define c-path (build-path dir "h.c"))
           (define exe (build-path dir "h"))
           (write-text s-path (assemble-gnu src #:apple? (eq? native-asm-syntax 'apple)))
           (write-text c-path #<<C
#include <stdint.h>
#include <stdio.h>
extern void vs(const uint32_t *v, const uint32_t *t, uint32_t *o2, uint32_t *o3, uint32_t *o4);
int main(void) {
  static uint32_t v[34 * 4];
  uint32_t t[4] = {1, 2, 3, 0x7fffffff}, o2[4], o3[4], o4[4];
  for (int i = 0; i < 34 * 4; i++) v[i] = (uint32_t)i * 2654435761u;
  vs(v, t, o2, o3, o4);
  int bad = 0;
  for (int l = 0; l < 4; l++) {
    uint32_t s = 0;
    for (int i = 0; i < 34; i++) s += v[i * 4 + l];
    if (o2[l] != t[l] + t[l] || o3[l] != t[l] || o4[l] != s) bad++;
  }
  printf("bad=%d", bad);
  return bad != 0;
}

C
                       )
           (check-true (run-command (find-executable-path "clang") "-O1" (path->string c-path) (path->string s-path)
                                    "-o" (path->string exe)))
           (check-equal? (with-output-to-string (lambda () (system* exe))) "bad=0")))]))

   (test-case "LD64B 的 Xt 是八个寄存器, 不能是虚拟寄存器"
     (check-exn #rx"八个寄存器"
                (lambda ()
                  (parameterize ([current-error-port (open-output-nowhere)])
                    (assemble-gnu (function "  add x.k, x1, #1" "  ld64b x.t, [x3]" "  add x0, x.t, x.k"))))))))

(define parse-tests
  (test-suite
   "虚拟寄存器名"
   (test-case "x.n! 不是寄存器名 (评审 1 R3-2)"
     (check-exn exn:fail?
                (lambda ()
                  (parameterize ([current-error-port (open-output-nowhere)]
                                 [current-output-port (open-output-nowhere)])
                    (assemble-gnu (function "  mov x.n, x2" "  cpyfp [x0]!, [x1]!, x.n!"))))))))

(module+ main
  (void (run-tests roles-e2e-tests) (run-tests sve-spill-tests) (run-tests distinct-tests)
        (run-tests parse-tests)))

(module+ test
  (void (run-tests roles-e2e-tests) (run-tests sve-spill-tests) (run-tests distinct-tests)
        (run-tests parse-tests)))
