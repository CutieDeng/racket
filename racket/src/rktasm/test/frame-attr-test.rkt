#lang racket

;; 栈帧分析方式与溢出去向的端到端测试 (docs/frame-ir-design.md 4.11): 以子进程运行 cli/as.rkt
;;   frame=auto (默认)  标准指示与直接调整 sp 都认; 认不出的 sp、x29 写法报错, 不论溢出与否
;;   frame=strict       直接调整 sp 报错
;;   frame=raw          不分析; 这个函数不能溢出到栈
;;   --frame            全局默认值, 函数上写的覆盖它
;;   spill=none         这个函数不许溢出; 取值不认识时报错

(require rackunit
         racket/file
         racket/runtime-path
         (only-in "support/native.rkt" ensure-cli-compiled!))

(define-runtime-path rktasm-root "..")
(define racket-exe (find-system-path 'exec-file))

(define (lines . xs) (string-append (string-join (flatten xs) "\n") "\n"))
(define (rng n f) (for/list ([i (in-range n)]) (f i)))

;; -> (values 退出码 标准输出与标准错误的文本 out.s 的内容或 #f)
(define (run-cli source . args)
  (ensure-cli-compiled!)
  (define dir (make-temporary-file "rktasm-frame-~a" 'directory))
  (dynamic-wind
   void
   (lambda ()
     (define in (build-path dir "in.asm"))
     (define out (build-path dir "out.s"))
     (display-to-file source in)
     (define msgs (open-output-string))
     (define code
       (parameterize ([current-directory rktasm-root]
                      [current-output-port msgs]
                      [current-error-port msgs])
         (apply system*/exit-code racket-exe "cli/as.rkt"
                "--gnu-input" "--apple" "--allow-sp-writes"
                (append args (list "-o" (path->string out) (path->string in))))))
     (values code
             (get-output-string msgs)
             (and (file-exists? out) (file->string out))))
   (lambda () (delete-directory/files dir))))

(define unrecognized-rx #rx"栈帧分析认不出这条")
(define internal-rx #rx"arity mismatch|内部错误|match: no matching")

;; attrs: .asmp.function 行上的属性文本; body: 函数体的行
(define (fn-source attrs . body)
  (lines ".text"
         (format ".asmp.function f abi=aapcs64 export~a" attrs)
         "f:"
         body
         ".asmp.end_function"))

;; 栈重对齐: sp 的深度从此不可知, auto 与 strict 都认不出
(define (realign-body)
  (list "  .save all"
        "  mov x29, sp"
        "  mov x9, sp"
        "  and sp, x9, #-64"
        "  add x0, x0, x1"
        "  mov sp, x29"
        "  .restore all"
        "  ret"))

;; 入口直接分配 32 字节局部区: auto 认, strict 不认
(define (direct-sub-body)
  (list "  .save all"
        "  mov x29, sp"
        "  sub sp, sp, #32"
        "  str x0, [sp, #8]"
        "  ldr x0, [sp, #8]"
        "  add sp, sp, #32"
        "  .restore all"
        "  ret"))

;; 30 个同时活跃的 GPR 值: 必须溢出 (带帧指针)
(define (press-body)
  (list "  .save all"
        "  mov x29, sp"
        (rng 30 (lambda (i) (format "  add x.v~a, x0, #~a" i (add1 i))))
        (rng 30 (lambda (i) (format "  eor x.v~a, x.v~a, x1" i i)))
        "  mov x.acc, #0"
        (rng 30 (lambda (i) (format "  add x.acc, x.acc, x.v~a" i)))
        "  mov x0, x.acc"
        "  .restore all"
        "  ret"))

(test-case "frame=auto (default): an unrecognized sp write is an error even without spilling"
  (define-values (code msgs asm) (run-cli (fn-source "" (realign-body))))
  (check-equal? code 1 msgs)
  (check-true (regexp-match? unrecognized-rx msgs) msgs)
  (check-true (regexp-match? #rx"and sp" msgs) msgs)
  (check-true (regexp-match? #rx"in[.]asm:[0-9]+" msgs) msgs)
  (check-true (regexp-match? #rx"frame=raw" msgs) msgs)
  (check-false (regexp-match? internal-rx msgs) msgs))

(test-case "frame=raw: the same function assembles, sp code is emitted as written"
  (define-values (code msgs asm) (run-cli (fn-source " frame=raw" (realign-body))))
  (check-equal? code 0 msgs)
  (check-true (and asm (regexp-match? #rx"and[ \t]+sp, x9, #" asm)) (format "~a" asm)))

(test-case "frame=raw: a function that needs stack spilling is rejected"
  (define-values (code0 msgs0 asm0) (run-cli (fn-source "" (press-body))))
  (check-equal? code0 0 msgs0)
  (define-values (code msgs asm) (run-cli (fn-source " frame=raw" (press-body))))
  (check-not-equal? code 0 msgs)
  (check-true (regexp-match? #rx"按 frame=raw 处理.*不能溢出到栈" msgs) msgs))

(test-case "frame=auto accepts a direct sub/add sp; frame=strict rejects it"
  (define-values (code0 msgs0 asm0) (run-cli (fn-source "" (direct-sub-body))))
  (check-equal? code0 0 msgs0)
  (define-values (code msgs asm) (run-cli (fn-source " frame=strict" (direct-sub-body))))
  (check-equal? code 1 msgs)
  (check-true (regexp-match? unrecognized-rx msgs) msgs)
  (check-true (regexp-match? #rx"sub sp" msgs) msgs))

(test-case "frame=auto and frame=strict produce the same output as no attribute"
  ;; 函数体里有会被注记的操作数 (按 sp、x29 的访问与取地址)
  (define body (list "  .save all" "  .frame 32" "  str x0, [x29, #-8]" "  ldr x1, [sp]" "  add x2, sp, #8"
                     "  mov x3, x29" "  add x0, x0, x1" "  .restore all" "  ret"))
  (define-values (c0 m0 a0) (run-cli (fn-source "" body)))
  (define-values (c1 m1 a1) (run-cli (fn-source " frame=auto" body)))
  (define-values (c2 m2 a2) (run-cli (fn-source " frame=strict" body)))
  (check-equal? (list c0 c1 c2) '(0 0 0) (string-append m0 m1 m2))
  (check-equal? a1 a0)
  (check-equal? a2 a0))

(test-case "--frame sets the default; the function attribute overrides it"
  (define-values (code msgs asm) (run-cli (fn-source "" (direct-sub-body)) "--frame" "strict"))
  (check-equal? code 1 msgs)
  (check-true (regexp-match? unrecognized-rx msgs) msgs)
  (define-values (code1 msgs1 asm1) (run-cli (fn-source " frame=auto" (direct-sub-body)) "--frame" "strict"))
  (check-equal? code1 0 msgs1)
  (define-values (code2 msgs2 asm2) (run-cli (fn-source "" (realign-body)) "--frame" "raw"))
  (check-equal? code2 0 msgs2)
  (define-values (code3 msgs3 asm3) (run-cli (fn-source "" (realign-body)) "--frame" "bogus"))
  (check-not-equal? code3 0 msgs3)
  (check-true (regexp-match? #rx"auto, strict, raw" msgs3) msgs3))

(test-case "frame= and spill= with unknown values are reported"
  (define-values (code msgs asm) (run-cli (fn-source " frame=bogus" (direct-sub-body))))
  (check-equal? code 1 msgs)
  (check-true (regexp-match? #rx"frame=bogus 不认识" msgs) msgs)
  (define-values (code1 msgs1 asm1) (run-cli (fn-source " spill=bogus" (direct-sub-body))))
  (check-equal? code1 1 msgs1)
  (check-true (regexp-match? #rx"spill=bogus 不认识" msgs1) msgs1)
  (define-values (code2 msgs2 asm2) (run-cli (fn-source " spill=stack" (direct-sub-body))))
  (check-equal? code2 1 msgs2)
  (check-true (regexp-match? #rx"spill=stack 尚未实现" msgs2) msgs2))

(test-case "spill=none: a function that needs spilling stops with the allocation error"
  (define-values (code msgs asm) (run-cli (fn-source " spill=none" (press-body))))
  (check-equal? code 1 msgs)
  (check-true (regexp-match? #rx"溢出被禁止" msgs) msgs)
  (check-false (regexp-match? internal-rx msgs) msgs)
  (define-values (code1 msgs1 asm1) (run-cli (fn-source " spill=auto" (press-body))))
  (check-equal? code1 0 msgs1))

(test-case ".function accepts frame= and spill="
  (define src
    (lines ".text"
           ".function g export abi=aapcs64 frame=raw spill=none ()"
           "  mov x9, sp"
           "  and sp, x9, #-64"
           "  mov sp, x9"
           "  ret"
           ".end"))
  (define-values (code msgs asm) (run-cli src))
  (check-equal? code 0 msgs)
  ;; 同一行的 spill=none 生效: 要溢出的函数体报「溢出被禁止」
  (define press
    (lines ".text" ".function g export abi=aapcs64 spill=none ()" (press-body) ".end"))
  (define-values (code1 msgs1 asm1) (run-cli press))
  (check-equal? code1 1 msgs1)
  (check-true (regexp-match? #rx"溢出被禁止" msgs1) msgs1))

;; ---- 复审 (2026-11-17) 查出的放过: 现在都报错 ----

;; 报错且提到 rx; 不是内部错误
(define (check-rejected name rx . body)
  (test-case name
    (define-values (code msgs asm) (run-cli (fn-source "" body)))
    (check-equal? code 1 msgs)
    (check-true (regexp-match? unrecognized-rx msgs) msgs)
    (check-true (regexp-match? rx msgs) msgs)
    (check-false (regexp-match? internal-rx msgs) msgs)))

(check-rejected "writing w29 while the frame is live is rejected"
                #rx"w29"
                "  stp x29, x30, [sp, #-32]!" "  mov x29, sp"
                "  add w29, w29, #1"
                "  ldr x0, [x29, #16]"
                "  ldp x29, x30, [sp], #32" "  ret")

(check-rejected "an atomic instruction with x29 as an operand is rejected"
                #rx"ldadd"
                "  stp x29, x30, [sp, #-32]!" "  mov x29, sp"
                "  ldadd x29, x0, [x1]"
                "  ldp x29, x30, [sp], #32" "  ret")

(check-rejected "setting up x29 with add x29, sp, #n is rejected"
                #rx"只认 mov x29, sp"
                "  stp x29, x30, [sp, #-32]!" "  add x29, sp, #16"
                "  ldr x0, [x29, #-8]"
                "  ldp x29, x30, [sp], #32" "  ret")

(check-rejected "an epilogue .restore reached with unbalanced sp on one path is rejected"
                #rx"结尾的 [.]restore 处 sp 不在"
                "  .save all" "  mov x19, x0" "  cbz x0, Lb3"
                "  sub sp, sp, #16"
                "Lb3:"
                "  .restore all" "  ret")

(check-rejected "x29 used after a merge where only one path set up the frame is rejected"
                #rx"各前驱上的状态不一致"
                "  stp x29, x30, [sp, #-16]!" "  cbz x0, Lm"
                "  mov x29, sp"
                "Lm:"
                "  ldr x0, [x29, #8]"
                "  ldp x29, x30, [sp], #16" "  ret")

(check-rejected "ret reached with sp below the entry depth is rejected"
                #rx"ret 处 sp 不在入口的深度"
                "  cbz x0, Lout" "  sub sp, sp, #16"
                "Lout:"
                "  ret")

;; 入口到不了、标号被取了地址的块留着 (可以经间接调用到达), 里面的 sp 用法照旧拒绝
(check-rejected "sp use in a block unreachable from the entry is rejected"
                #rx"入口到不了的块"
                "  adr x1, Ldead"
                "  ret"
                "Ldead:"
                "  add sp, sp, #16" "  ret")

;; 入口到不了、也没有被引用的块在分配之前删掉 (unreachable-blocks.rkt; 独立复审 r11 F2):
;; 不输出, 也不报错
(test-case "an unreferenced block unreachable from the entry is dropped without an error"
  (define-values (code msgs asm)
    (run-cli (fn-source "" (list "  ret" "Ldead:" "  add sp, sp, #16" "  ret"))))
  (check-equal? code 0 msgs)
  (check-false (regexp-match? #rx"add[ \t]+sp" asm) asm))

(check-rejected "moving sp above the entry sp is rejected"
                #rx"入口 sp 之上"
                "  add sp, sp, #16" "  sub sp, sp, #16" "  ret")

(check-rejected "wsp is rejected"
                #rx"wsp"
                "  sub sp, sp, #16" "  add wsp, wsp, #16" "  ret")

(test-case "frame=strict rejects restoring sp from x29 but accepts mov x29, sp"
  (define body (list "  .save all" "  mov x29, sp" "  sub sp, sp, #32" "  mov sp, x29" "  .restore all" "  ret"))
  (define-values (code msgs asm) (run-cli (fn-source " frame=strict" body)))
  (check-equal? code 1 msgs)
  (check-true (regexp-match? #rx"mov sp x29.*由 x29 复原 sp" msgs) msgs)
  (check-false (regexp-match? #rx"mov x29 sp[)]: 函数" msgs) msgs))

(test-case "a mid-function .save/.restore inside the dynamic area is accepted"
  (define body (list "  .save all" "  .frame" "  mov x9, #64" "  .alloca x9" "  str x1, [sp]"
                     "  .save x19" "  mov x19, x0" "  .restore x19"
                     "  .restore all" "  ret"))
  (define-values (code msgs asm) (run-cli (fn-source "" body)))
  (check-equal? code 0 msgs))

;; ---- 复审 (接线) 查出的 ----

(test-case "frame=raw: SVE-only spilling is rejected too"
  (define (body n)
    (list "  .save all" "  mov fp, sp" "  ptrue p0.d" "  mov x.p, x0"
          (rng n (lambda (i) (list (format "  ld1d {z.v~a.d}, p0/z, [x.p]" i) "  incb x.p")))
          "  mov z.s.d, z.v0.d"
          (rng (sub1 n) (lambda (i) (format "  add z.s.d, z.s.d, z.v~a.d" (add1 i))))
          "  st1d {z.s.d}, p0, [x1]" "  .restore all" "  ret"))
  (define-values (code0 msgs0 asm0) (run-cli (fn-source "" (body 40))))
  (check-equal? code0 0 msgs0)
  (check-true (and asm0 (regexp-match? #rx"addvl[ \t]+sp, sp, #-" asm0)) "对照: 不带 raw 时有可伸缩溢出区")
  (define-values (code msgs asm) (run-cli (fn-source " frame=raw" (body 40))))
  (check-not-equal? code 0 msgs)
  (check-true (regexp-match? #rx"按 frame=raw 处理.*不能溢出到栈" msgs) msgs))

(test-case "attribute values are case-insensitive; errors carry the function's location"
  (define-values (code msgs asm) (run-cli (fn-source " frame=RAW" (realign-body))))
  (check-equal? code 0 msgs)
  (define-values (code1 msgs1 asm1) (run-cli (fn-source " frame=bogus" (direct-sub-body))))
  (check-true (regexp-match? #rx"in[.]asm:[0-9]+[^\n]*frame=bogus 不认识" msgs1) msgs1))

(test-case "--continue-on-error: only the rejected function is dropped"
  (define src
    (lines ".text"
           ".asmp.function good abi=aapcs64 export" "good:" "  add x0, x0, x1" "  ret" ".asmp.end_function"
           ".asmp.function bad abi=aapcs64 export" "bad:" (realign-body) ".asmp.end_function"))
  (define-values (code msgs asm) (run-cli src "--continue-on-error"))
  (check-equal? code 1 msgs)
  (check-true (and asm (regexp-match? #rx"(?m:^_good:)" asm)) (format "~a" asm))
  (check-false (and asm (regexp-match? #rx"(?m:^_bad:)" asm)) (format "~a" asm)))

;; 内联体里的 sp 与零寄存器保持原样 (原先被改名成虚拟寄存器), 内联之后照常经过栈帧分析
(test-case "sp and xzr inside an inlined body stay physical"
  (define (src attrs body)
    (lines ".text"
           ".function callee (" "  inout: x.value" ")" "entry:" body "  ret" ".end"
           (format ".function app.main export~a ()" attrs) "entry:"
           "  mov x20, #41" "  .inline callee (x.value=x20)" "  ret" ".end"))
  (define-values (code msgs asm)
    (run-cli (src "" (list "  sub sp, sp, #16" "  str xzr, [sp, #8]" "  add x.value, x.value, #1" "  add sp, sp, #16"))))
  (check-equal? code 0 msgs)
  (check-true (and asm (regexp-match? #rx"sub[ \t]+sp, sp, #16" asm)) (format "~a" asm))
  (check-true (and asm (regexp-match? #rx"str[ \t]+xzr, \\[sp, #8\\]" asm)) (format "~a" asm))
  ;; 内联体里认不出的 sp 写法, 在调用方里报错
  (define-values (code1 msgs1 asm1)
    (run-cli (src "" (list "  mov x9, sp" "  and sp, x9, #-64" "  add x.value, x.value, #1" "  mov sp, x9"))))
  (check-equal? code1 1 msgs1)
  (check-true (regexp-match? unrecognized-rx msgs1) msgs1))

;; ---- 入口预留的溢出区 (docs/frame-ir-design.md 4.2) ----

(define (asm-ins-lines asm)
  (for/list ([l (in-list (string-split asm "\n"))] #:when (regexp-match? #px"^\\s+[a-z]" l)) (string-trim l)))

(test-case "the spill area is reserved where sp leaves the entry depth and released where it returns"
  ;; 两个出口; 各自的 ret 之前还回
  (define body
    (list "  .save all" "  mov x29, sp"
          (rng 30 (lambda (i) (format "  add x.v~a, x0, #~a" i (add1 i))))
          (rng 30 (lambda (i) (format "  eor x.v~a, x.v~a, x1" i i)))
          "  mov x.acc, #0"
          (rng 30 (lambda (i) (format "  add x.acc, x.acc, x.v~a" i)))
          "  cbz x.acc, Lzero"
          "  mov x0, x.acc" "  .restore all" "  ret"
          "Lzero:"
          "  mov x0, #1" "  .restore all" "  ret"))
  (define-values (code msgs asm) (run-cli (fn-source "" body)))
  (check-equal? code 0 msgs)
  (define ls (asm-ins-lines asm))
  (define reserve (regexp-match #px"^sub sp, sp, #([0-9]+)$" (car ls)))
  (check-true (and reserve #t) (format "~a" asm))
  (define release (format "add sp, sp, #~a" (cadr reserve)))
  (define rets (for/list ([l (in-list ls)] [i (in-naturals)] #:when (equal? l "ret")) i))
  (check-equal? (length rets) 2)
  (for ([i (in-list rets)])
    (check-equal? (list-ref ls (sub1 i)) release (format "~a" asm)))
  ;; 帧里没有别的 sub sp (溢出区不插在帧中间)
  (check-equal? (length (filter (lambda (l) (regexp-match? #px"^sub sp, sp, #" l)) ls)) 1 (format "~a" asm)))

