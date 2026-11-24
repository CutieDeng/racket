#lang racket

;; 独立复审 r11 (AArch64 主线) 查出的 7 项静默错码, 每项一个最小输入: 以子进程运行
;; cli/as.rkt, 检查输出的汇编文本或报错。旗标同 crypto/asm/regen.sh 的主线旗标。
;;   F1  --elim 不删有作用的同寄存器传送 (mov wN, wN; fmov dN, dN; 元素间复制; 广播)
;;   F5  条件分支的目标就是落空的后继、这一块排到函数末尾时补 b
;;   F7  没有签名的函数写好的 x1 (x0:x1 返回) 在 ret 之前不被重新分配
;;   F3  借用寄存器时的保存位置越过 sp 之下的 128 字节 (红区), 不覆盖函数放在那里的数据
;;   F4  函数体里进出流模式时 GPR 溢出值不落脚在 NEON 寄存器, 报错
;;   F6  带签名的函数里调用本函数内的标号: 报错
;;   F8  --sched 不把置标志的指令排到 .call 的另一侧
;; 以及对这些修改的复审 r12 补的情形 (各用例标 r12)。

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
  (define dir (make-temporary-file "rktasm-r11-~a" 'directory))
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
                "--gnu-input" "--apple" "--elim" "--default-abi" "aapcs64" "--allow-sp-writes"
                (append args (list "-o" (path->string out) (path->string in))))))
     (values code
             (get-output-string msgs)
             (and (file-exists? out) (file->string out))))
   (lambda () (delete-directory/files dir))))

;; 输出里的指令行 (去掉指示、标号、注释、空行), 各行去掉首尾空白
(define (instruction-lines text)
  (for/list ([l (in-list (string-split text "\n"))]
             #:unless (regexp-match? #px"^\\s*($|[.;]|[A-Za-z_$.0-9]+:)" l))
    (string-trim l)))

;; 名字为 name 的函数在输出里的指令行 (到下一个全局标号为止)
(define (function-instructions text name)
  (define start (regexp-match-positions (regexp (string-append "(?m:^_" (regexp-quote name) ":)")) text))
  (check-not-false start (format "输出里没有 _~a" name))
  (define rest (substring text (cdar start)))
  (define end (regexp-match-positions #rx"(?m:^_[A-Za-z0-9_]+:)" rest))
  (instruction-lines (if end (substring rest 0 (caar end)) rest)))

(define (index-of-line ls rx)
  (for/first ([l (in-list ls)] [i (in-naturals)] #:when (regexp-match? rx l)) i))

;; ------------------------------------------------------------
;; F1

(test-case "F1: --elim 保留有作用的同寄存器传送"
  (define-values (code msgs out)
    (run-cli (lines ".function f1a export (" "  in: x.a," "  out: x.r" ")"
                    "entry:"
                    "  mov w.a, w.a"            ; 清高 32 位
                    "  mov x.r, x.a"
                    "  ret"
                    ".end"
                    ".function f1b export (" "  in: x.a," "  out: x.r" ")"
                    "entry:"
                    "  mov w.t, w.a"            ; 两个虚拟寄存器合并到同一物理寄存器
                    "  mov x.r, x.t"
                    "  ret"
                    ".end"
                    ".function f1p export ()"
                    "entry:"
                    "  mov w5, w5"
                    "  fmov s2, s2"
                    "  fmov d3, d3"
                    "  mov v1.b[3], v1.b[0]"
                    "  mov v4.d[1], v4.d[0]"
                    "  mov v6.8b, v6.8b"
                    "  mov z3.s, z3.s[1]"
                    "  ret"
                    ".end")))
  (check-equal? code 0 msgs)
  (check-equal? (function-instructions out "f1a") '("mov w0, w0" "ret"))
  (check-equal? (function-instructions out "f1b") '("mov w0, w0" "ret"))
  (check-equal? (function-instructions out "f1p")
                '("mov w5, w5" "fmov s2, s2" "fmov d3, d3" "mov v1.b[3], v1.b[0]"
                  "mov v4.d[1], v4.d[0]" "mov v6.8b, v6.8b" "mov z3.s, z3.s[1]" "ret")))

(test-case "F1: 整个寄存器到自身的传送仍然删掉"
  (define-values (code msgs out)
    (run-cli (lines ".function f1n export ()"
                    "entry:"
                    "  mov x5, x5"
                    "  mov v1.16b, v1.16b"
                    "  ret"
                    ".end"
                    ".function f1nz export ()"
                    "entry:"
                    "  mov x5, x5"
                    "  mov z3.d, z3.d"
                    "  orr z4.d, z4.d, z4.d"
                    "  ret"
                    ".end")))
  (check-equal? code 0 msgs)
  (check-equal? (function-instructions out "f1n") '("ret"))
  (check-equal? (function-instructions out "f1nz") '("ret")))

(test-case "F1: 同一函数里 mov xN, xN 删掉、mov wN, wN 留下"
  (define-values (code msgs out)
    (run-cli (lines ".function f1k export ()" "entry:" "  mov x5, x5" "  mov w6, w6" "  ret" ".end")))
  (check-equal? code 0 msgs)
  (check-equal? (function-instructions out "f1k") '("mov w6, w6" "ret")))

(test-case "F1 (r12 1-A): 函数用到 z 寄存器时 mov vN.16b, vN.16b 也保留 (写 V 清零 z 的高位)"
  (define-values (code msgs out)
    (run-cli (lines ".function f1z export ()"
                    "entry:"
                    "  ptrue p0.b"
                    "  ld1b z0.b, p0/z, [x0]"
                    "  mov v0.16b, v0.16b"
                    "  st1b z0.b, p0, [x0]"
                    "  mov x5, x5"
                    "  ret"
                    ".end")))
  (check-equal? code 0 msgs)
  (define ins (function-instructions out "f1z"))
  (check-not-false (member "mov v0.16b, v0.16b" ins) (format "~s" ins))
  (check-false (member "mov x5, x5" ins) (format "~s" ins)))

;; ------------------------------------------------------------
;; F5

(test-case "F5: 条件分支的目标就是落空的后继时补 b"
  (define-values (code msgs out)
    (run-cli (lines ".function f5 export (" "  in: x.a," "  out: x.r" ")"
                    "entry:"
                    "  mov x.r, #1"
                    "  cbnz x.a, K8"
                    "  b K9"
                    "K8:"
                    "  add x.r, x.r, #10"
                    "  tbnz x.a, #61, K9"
                    "K9:"
                    "  add x.r, x.r, #100"
                    "  ret"
                    ".end"
                    ".function f5_next export (" "  in: x.a," "  out: x.r" ")"
                    "entry:"
                    "  mov x.r, #7777"
                    "  ret"
                    ".end")))
  (check-equal? code 0 msgs)
  (define ins (function-instructions out "f5"))
  ;; 函数的最后一条指令是离开本块的无条件转移 (ret 或 b), 不是条件分支
  (check-regexp-match #px"^(ret|b )" (last ins) (format "~s" ins))
  ;; tbnz 之后紧跟到同一标号的 b, 或 tbnz 已被去掉而它的块紧接目标块
  (define i (index-of-line ins #rx"^tbnz "))
  (when i
    (check-regexp-match #rx"^b .*K9" (list-ref ins (add1 i)) (format "~s" ins))))

;; ------------------------------------------------------------
;; F7

(test-case "F7: 没有签名的函数写好的 x1 在 ret 之前不被别的值占用"
  (define-values (code msgs out)
    (run-cli (lines ".asmp.function f7 abi=aapcs64 export"
                    "f7:"
                    "  mov x.a, x0"
                    "  mov x.b, x1"
                    "  umulh x.hi, x.a, x.b"
                    "  mul x.lo, x.a, x.b"
                    "  mov x1, x.hi"
                    (rng 15 (lambda (i) (format "  add x.t~a, x.lo, #~a" i i)))
                    "  mov x.s, #0"
                    (rng 15 (lambda (i) (format "  add x.s, x.s, x.t~a" i)))
                    "  mov x0, x.s"
                    "  ret"
                    ".asmp.end_function")))
  (check-equal? code 0 msgs)
  (define ins (function-instructions out "f7"))
  ;; x1 的最后一次写入是高半 (umulh 直接写 x1, 或 mov x1, <高半>); 其后到 ret 没有指令再写 x1
  (define writes-x1
    (for/list ([l (in-list ins)] [i (in-naturals)] #:when (regexp-match? #px"^[a-z0-9.]+ [xw]1," l)) i))
  (check-true (pair? writes-x1) (format "~s" ins))
  (define last-write (list-ref ins (last writes-x1)))
  (check-regexp-match #px"^(umulh x1,|mov x1, x[0-9]+$)" last-write (format "~s" ins)))

(test-case "F7: 只读 x1 的函数里 x1 读完之后照常可分配 (对照)"
  (define-values (code msgs out)
    (run-cli (lines ".asmp.function f7r abi=aapcs64 export"
                    "f7r:"
                    "  add x.t, x0, x1"
                    "  mov x0, x.t"
                    "  ret"
                    ".asmp.end_function")))
  (check-equal? code 0 msgs)
  (check-equal? (function-instructions out "f7r") '("add x0, x0, x1" "ret")))

(test-case "F7 (r12 3-A): 调用之后原样返回被调方的 x1"
  (define-values (code msgs out)
    (run-cli (lines ".extern ext128"
                    ".asmp.function f7c abi=aapcs64 export"
                    "f7c:"
                    "  .save all"
                    "  mov fp, sp"
                    "  bl ext128"                      ; 返回值在 x0:x1
                    "  mov x.lo, x0"
                    (rng 15 (lambda (i) (format "  add x.t~a, x.lo, #~a" i i)))
                    "  mov x.s, #0"
                    (rng 15 (lambda (i) (format "  add x.s, x.s, x.t~a" i)))
                    "  mov x0, x.s"
                    "  .restore all"
                    "  ret"
                    ".asmp.end_function")))
  (check-equal? code 0 msgs)
  (define ins (function-instructions out "f7c"))
  (define call (index-of-line ins #rx"^bl _ext128"))
  (check-not-false call (format "~s" ins))
  ;; bl 之后没有指令写 x1
  (check-equal? (for/list ([l (in-list (list-tail ins (add1 call)))]
                           #:when (regexp-match? #px"^(?!ldp|stp|str|cmp|tst|cb|tb|b)[a-z0-9.]+ [xw]1," l))
                  l)
                '()
                (format "~s" ins)))

;; ------------------------------------------------------------
;; F3

;; 没有帧、无调用: 22 个同时活跃的 GPR 值, 其中三个是 madd 的源
(define (pressure-body extra-first extra-last)
  (list extra-first
        (rng 3 (lambda (i) (format "  add x.s~a, x.a, #~a" (add1 i) (add1 i))))
        (rng 20 (lambda (i) (format "  add x.h~a, x.a, #~a" i (+ 10 i))))
        (rng 20 (lambda (i) (format "  add x.h~a, x.h~a, x.h~a" i i (modulo (add1 i) 20))))
        "  madd x.s4, x.s1, x.s2, x.s3"
        (rng 20 (lambda (i) (format "  eor x.h~a, x.h~a, x.h~a" i i (modulo (+ i 3) 20))))
        "  mov x.r, x.s4"
        (rng 20 (lambda (i) (format "  add x.r, x.r, x.h~a" i)))
        extra-last
        "  ret"))

(define (f3-source . body)
  (lines ".function f3 export (" "  in: x.a," "  out: x.r" ")"
         "entry:"
         body
         ".end"))

;; 借用的保存位置: str xN, [sp, #-144]! / ldr xN, [sp], #144, 越过 sp 之下的 128 字节
(define (check-borrow-skips-red-zone source . args)
  (define-values (code msgs out) (apply run-cli source args))
  (check-equal? code 0 msgs)
  (check-regexp-match #px"str x[0-9]+, \\[sp, #-144\\]!" out "这个输入须触发借用")
  (check-regexp-match #px"ldr x[0-9]+, \\[sp\\], #144" out)
  ;; 没有别的带写回、写到 sp 之下 128 字节以内的压栈
  (check-false (regexp-match? #px"\\[sp, #-(?:[0-9]|[0-9][0-9]|1[01][0-9]|12[0-8])\\]!" out)
               "有压栈写进 sp 之下的 128 字节"))

(test-case "F3: 借用的压栈越过红区 (函数按 [sp, #-16] 存取)"
  (check-borrow-skips-red-zone
   (f3-source (pressure-body "  str x.a, [sp, #-16]"
                             (list "  ldr x.b, [sp, #-16]" "  add x.r, x.r, x.b")))))

(test-case "F3 (r12 4-A): 经 sp 的拷贝访问红区时同样"
  (check-borrow-skips-red-zone
   (f3-source (pressure-body (list "  mov x.p, sp" "  str x.a, [x.p, #-16]")
                             (list "  ldr x.b, [x.p, #-16]" "  add x.r, x.r, x.b")))))

(test-case "F3: 不用红区的函数里借用也越过 (不按写法区分)"
  (check-borrow-skips-red-zone (f3-source (pressure-body '() '()))))

;; ------------------------------------------------------------
;; F4

(define (f4-source switch-on switch-off)
  (lines ".function f4 export (" "  in: x.a," "  out: x.r" ")"
         "entry:"
         (rng 26 (lambda (i) (format "  add x.h~a, x.a, #~a" i (+ 10 i))))
         switch-on
         "  cntd x.n"
         switch-off
         "  mov x.r, x.n"
         (rng 26 (lambda (i) (format "  add x.r, x.r, x.h~a" i)))
         "  ret"
         ".end"))

(define (check-no-neon-parking source)
  (define-values (code msgs out) (run-cli source))
  (cond
    [(zero? code)
     ;; 不需要溢出时没有问题; 需要时不得把 GPR 值放进 d16-d31
     (check-false (regexp-match? #px"fmov d(1[6-9]|2[0-9]|3[01]), x" out) "GPR 值落脚在 NEON 寄存器")]
    [else
     (check-regexp-match #rx"进出流模式" msgs)]))

(test-case "F4: 函数体里 smstart/smstop 时不用 NEON 寄存器落脚"
  (check-no-neon-parking (f4-source "  smstart sm" "  smstop sm")))

(test-case "F4: 写 SVCR 同样算"
  (check-no-neon-parking (f4-source "  msr svcrsm, #1" "  msr svcrsm, #0")))

(test-case "F4 (r12 5-A): 只开关 ZA 不清 V 寄存器, 照常落脚"
  (for ([pair (in-list '(("  smstart za" "  smstop za") ("  msr svcrza, #1" "  msr svcrza, #0")))])
    (define-values (code msgs out) (run-cli (f4-source (first pair) (second pair))))
    (check-equal? code 0 msgs)
    (check-regexp-match #px"fmov d(1[6-9]|2[0-9]|3[01]), x" out)))

(test-case "F4: 没有模式切换的同一函数照常落脚 (对照)"
  (define-values (code msgs out) (run-cli (f4-source '() '())))
  (check-equal? code 0 msgs)
  (check-regexp-match #px"fmov d(1[6-9]|2[0-9]|3[01]), x" out))

;; ------------------------------------------------------------
;; F6

(define (f6-source signature? )
  (lines (if signature?
             (list ".function f6 export (" "  in: x.a," "  out: x.r" ")" "entry:")
             (list ".asmp.function f6 abi=aapcs64 export" "f6:" "  mov x.a, x0"))
         "  .save all"
         "  mov fp, sp"
         "  add x.k0, x.a, #1"
         "  mov x0, x.a"
         "  bl sub1"
         "  mov x.r, x0"
         "  add x.r, x.r, x.k0"
         (if signature? '() "  mov x0, x.r")
         "  .restore all"
         "  ret"
         "sub1:"
         "  add x.t0, x0, #100"
         "  mov x0, x.t0"
         "  ret"
         (if signature? ".end" ".asmp.end_function")))

(test-case "F6: 带签名的函数里调用本函数内的标号报错"
  (define-values (code msgs out) (run-cli (f6-source #t)))
  (check-not-equal? code 0)
  (check-regexp-match #rx"不支持调用本函数内的标号 \\(bl sub1\\)" msgs))

(test-case "F6: 不带签名的同一函数体照常汇编 (对照)"
  (define-values (code msgs out) (run-cli (f6-source #f)))
  (check-equal? code 0 msgs))

(test-case "F6 (r12 6-A): 取本函数标号的地址再间接调用同样报错"
  (define-values (code msgs out)
    (run-cli (lines ".function f6a export (" "  in: x.a," "  out: x.r" ")"
                    "entry:"
                    "  .save all"
                    "  mov fp, sp"
                    "  mov x0, x.a"
                    "  adr x.f, sub1"
                    "  blr x.f"
                    "  mov x.r, x0"
                    "  .restore all"
                    "  ret"
                    "sub1:"
                    "  add x0, x0, #100"
                    "  ret"
                    ".end")))
  (check-not-equal? code 0)
  (check-regexp-match #rx"取本函数标号 sub1 的地址而又有间接调用" msgs))

(test-case "F6 (r12 6-B): 签名没有出参时没有返回传送可插, 不拒绝"
  (define-values (code msgs out)
    (run-cli (lines ".function f6n export (" "  in: x.a" ")"
                    "entry:"
                    "  .save all"
                    "  mov fp, sp"
                    "  mov x0, x.a"
                    "  bl sub1"
                    "  .restore all"
                    "  ret"
                    "sub1:"
                    "  add x0, x0, #100"
                    "  ret"
                    ".end")))
  (check-equal? code 0 msgs))

;; ------------------------------------------------------------
;; F8

(define f8-source
  (lines ".function f8_sub (" "  in: x.a, x.b," "  out: x.d" ")"
         "entry:"
         "  subs x.d, x.a, x.b"        ; 借位留在 C 标志里
         "  ret"
         ".end"
         ".function f8 export (" "  in: x.pa, x.pb," "  out: x.r" ")"
         "entry:"
         "  .save all"
         "  mov fp, sp"
         "  ldr x.u, [x.pa]"
         "  ldr x.v, [x.pb]"
         "  mov x.c, #1"
         "L1:"
         "  adds x.t, x.v, #846"
         "  .call f8_sub (x.a=x.u, x.b=x.v, x.d=x.d)"
         "  lsl w.w, w.u, #29"
         "  sub x.c, x.c, #1"
         "  cbnz x.c, L1"
         "  cset x.r, cc"
         "  add x.r, x.r, x.d, lsl #8"
         "  eor x.r, x.r, x.t, lsl #32"
         "  eor x.r, x.r, x.w, lsl #16"
         "  .restore all"
         "  ret"
         ".end"))

(define (check-flag-order . args)
  (define-values (code msgs out) (apply run-cli f8-source args))
  (check-equal? code 0 msgs)
  (define ins (function-instructions out "f8"))
  (define adds (index-of-line ins #rx"^adds "))
  (define call (index-of-line ins #rx"^bl _f8_sub"))
  (define cset (index-of-line ins #rx"^cset "))
  (check-true (and adds call cset #t) (format "~s" ins))
  (check-true (< adds call cset) (format "置标志的 adds 须在 bl 之前: ~s" ins)))

(test-case "F8: --sched 下 adds 仍在 .call 之前"
  (check-flag-order "--sched"))

(test-case "F8: 不带 --sched (对照)"
  (check-flag-order))
