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
;; 上下文字段在调用与返回处的隐式读 (复审 r12 3-B)
;; 字段换成物理寄存器之后, 写好的字段原先没有读者: 它与 ret / bl 之间定义的虚拟寄存器
;; 可以分到同一个寄存器。三例在修复前都输出错码 (运行: hi=2236d88fe5618cf9, 应为
;; 121fa00ad77d742; 另两例 x9 被 add x9, x0, #13 / #14 覆盖)

;; 15 个同时活跃的虚拟寄存器, 求和到 x.s
(define (pressure-on base)
  (list (rng 15 (lambda (i) (format "  add x.t~a, ~a, #~a" i base i)))
        "  mov x.s, #0"
        (rng 15 (lambda (i) (format "  add x.s, x.s, x.t~a" i)))))

;; 输出指令里写 xN / wN 的行的下标
(define (writes-to ins n)
  (define rx (pregexp (format "^[a-z0-9.]+ [xw]~a," n)))
  (for/list ([l (in-list ins)] [i (in-naturals)] #:when (regexp-match? rx l)) i))

(test-case "上下文 (r12 3-B): 字段 hi=x1 写好之后到 ret 不被别的值占用"
  (define-values (code msgs out)
    (run-cli (lines ".context c128 (scope library) lo0=x0 hi=x1"
                    ".function cx1 export (context c128)"
                    "entry:"
                    "  mov x.a, x.lo0"
                    "  mov x.b, x.hi"
                    "  mul x.lo, x.a, x.b"
                    "  umulh x.hi, x.a, x.b"
                    (pressure-on "x.lo")
                    "  mov x.lo0, x.s"
                    "  ret"
                    ".end")))
  (check-equal? code 0 msgs)
  (define ins (function-instructions out "cx1"))
  (define w (writes-to ins 1))
  (check-equal? (length w) 1 (format "~s" ins))
  (check-regexp-match #px"^umulh x1," (list-ref ins (car w))))

(test-case "上下文: 不是返回寄存器的字段 (r=x9) 写好之后到 ret 同样"
  (define-values (code msgs out)
    (run-cli (lines ".context cr (scope library) a=x0 r=x9"
                    ".function cx2 (context cr)"
                    "entry:"
                    "  add x.r, x.a, #1"
                    (pressure-on "x.a")
                    "  mov x.a, x.s"
                    "  ret"
                    ".end")))
  (check-equal? code 0 msgs)
  (define ins (function-instructions out "cx2"))
  (check-equal? (map (lambda (i) (list-ref ins i)) (writes-to ins 9)) '("add x9, x0, #1") (format "~s" ins)))

;; 以下各例里受检的函数自己不写字段 r (x9): 字段由别的函数写好, 经它带到读它的函数, 或者由
;; 它调用的函数写好, 经它带回。它自己写过的话, ret 的读已经让 x9 活到函数末尾, 测不到 bl 与
;; 传递 (复审 r13 F6: 原先的两例在去掉 bl 的读、去掉传递的变异下照样通过)
(define ctx-cr ".context cr (scope library) a=x0 r=x9")
(define ctx-leaf (list ".function cleaf (context cr)" "entry:" "  add x.a, x.a, x.r" "  ret" ".end"))
(define ctx-wleaf (list ".function cwleaf (context cr)" "entry:" "  add x.r, x.a, #1000" "  ret" ".end"))

;; 函数 name 的指令里, 下标在 [from, to) 的写 x9 的行
(define (x9-writes ins from to)
  (for/list ([i (in-list (writes-to ins 9))] #:when (and (<= from i) (< i to))) (list-ref ins i)))

(define (check-no-x9-write-before-call out name)
  (define ins (function-instructions out name))
  (define call (index-of-line ins #px"^bl "))
  (check-not-false call (format "~s" ins))
  (check-equal? (x9-writes ins 0 call) '() (format "~s" ins)))

(define (check-no-x9-write-after-call out name)
  (define ins (function-instructions out name))
  (define call (index-of-line ins #px"^bl "))
  (check-not-false call (format "~s" ins))
  (check-equal? (x9-writes ins (add1 call) (length ins)) '() (format "~s" ins)))

(test-case "上下文: bl 读被调方读的字段 (字段由调用方的调用方写好, 本函数只带过去)"
  (define-values (code msgs out)
    (run-cli (lines ctx-cr ctx-leaf
                    ".function cx3 (context cr)" "entry:" "  .save all"
                    (pressure-on "x.a")
                    "  mov x.a, x.s" "  bl cleaf" "  .restore all" "  ret" ".end")))
  (check-equal? code 0 msgs)
  (check-no-x9-write-before-call out "cx3"))

(test-case "上下文: 被调方只经它调用的函数读的字段, 调用它的 bl 也读 (沿 bl 传递)"
  (define-values (code msgs out)
    (run-cli (lines ctx-cr ctx-leaf
                    ".function cx4mid (context cr)" "entry:" "  .save all" "  bl cleaf" "  .restore all" "  ret" ".end"
                    ".function cx4 (context cr)" "entry:" "  .save all"
                    (pressure-on "x.a")
                    "  mov x.a, x.s" "  bl cx4mid" "  .restore all" "  ret" ".end")))
  (check-equal? code 0 msgs)
  (check-no-x9-write-before-call out "cx4"))

(test-case "上下文 (r13 F1): 读的字段沿尾调用传递 (被调方 b 到读字段的函数)"
  (define-values (code msgs out)
    (run-cli (lines ctx-cr ctx-leaf
                    ".function cx6g (context cr)" "entry:" "  add x.a, x.a, #3" "  b cleaf" ".end"
                    ".function cx6 (context cr)" "entry:" "  .save all"
                    (pressure-on "x.a")
                    "  mov x.a, x.s" "  bl cx6g" "  .restore all" "  ret" ".end")))
  (check-equal? code 0 msgs)
  (check-no-x9-write-before-call out "cx6"))

(test-case "上下文: ret 读本函数调用的函数写的字段 (沿 bl 传递)"
  (define-values (code msgs out)
    (run-cli (lines ctx-cr ctx-wleaf
                    ".function cx7 (context cr)" "entry:" "  .save all" "  bl cwleaf"
                    (pressure-on "x.a")
                    "  mov x.a, x.s" "  .restore all" "  ret" ".end")))
  (check-equal? code 0 msgs)
  (check-no-x9-write-after-call out "cx7"))

(test-case "上下文 (r13 F1): 写的字段沿尾调用传递 (被调方 b 到写字段的函数)"
  (define-values (code msgs out)
    (run-cli (lines ctx-cr ctx-wleaf
                    ".function cx8g (context cr)" "entry:" "  add x.a, x.a, #3" "  b cwleaf" ".end"
                    ".function cx8 (context cr)" "entry:" "  .save all" "  bl cx8g"
                    (pressure-on "x.a")
                    "  mov x.a, x.s" "  .restore all" "  ret" ".end")))
  (check-equal? code 0 msgs)
  (check-no-x9-write-after-call out "cx8"))

(test-case "上下文 (r13 F2): 写好字段之后以尾调用离开, 尾调用处读本函数写过的字段"
  (define-values (code msgs out)
    (run-cli (lines ctx-cr
                    ".function cx9f (context cr)" "entry:" "  add x.a, x.a, #5" "  ret" ".end"
                    ".function cx9 (context cr)" "entry:"
                    "  add x.r, x.a, #1000"
                    (pressure-on "x.a")
                    "  mov x.a, x.s" "  b cx9f" ".end")))
  (check-equal? code 0 msgs)
  (define ins (function-instructions out "cx9"))
  (check-equal? (x9-writes ins 0 (length ins)) '("add x9, x0, #1000") (format "~s" ins)))

(test-case "上下文 (r14 R6): 尾调用读目标函数读的字段 (本函数只带过去, 以 b 离开)"
  (define-values (code msgs out)
    (run-cli (lines ctx-cr ctx-leaf
                    ".function cx12 (context cr)" "entry:"
                    (pressure-on "x.a")
                    "  mov x.a, x.s" "  b cleaf" ".end")))
  (check-equal? code 0 msgs)
  (define ins (function-instructions out "cx12"))
  (check-equal? (x9-writes ins 0 (length ins)) '() (format "~s" ins)))

(test-case "上下文 (r13 F3): 调用链中间是没有签名的函数时字段照样传递"
  (define-values (code msgs out)
    (run-cli (lines ctx-cr ctx-leaf ctx-wleaf
                    ;; 读方向: cx10r 不 import 上下文、没有签名, 调用读字段的 cleaf
                    ".asmp.function cx10r" "cx10r:"
                    "  stp x29, x30, [sp, #-16]!" "  mov x29, sp"
                    (pressure-on "x0")
                    "  mov x0, x.s" "  bl cleaf" "  ldp x29, x30, [sp], #16" "  ret" ".asmp.end_function"
                    ;; 写方向: cx10w 调用写字段的 cwleaf 之后原样带回
                    ".asmp.function cx10w" "cx10w:"
                    "  stp x29, x30, [sp, #-16]!" "  mov x29, sp" "  bl cwleaf"
                    (pressure-on "x0")
                    "  mov x0, x.s" "  ldp x29, x30, [sp], #16" "  ret" ".asmp.end_function")))
  (check-equal? code 0 msgs)
  (check-no-x9-write-before-call out "cx10r")
  (check-no-x9-write-after-call out "cx10w"))

(test-case "上下文 (r13 F4): 被调方写的字段落在 callee-saved 时, 跨 bl 的值不分到它"
  ;; 字段 r=x19; 原先 x.k 分到 x19 (契约 ABI 的改写集里没有), 被 cx11w 的写覆盖
  (define-values (code msgs out)
    (run-cli (lines ".context cs (scope library) a=x0 r=x19"
                    ".function cx11w (context cs)" "entry:" "  add x.r, x.a, #1" "  ret" ".end"
                    ".function cx11 export (in: x.p, out: x.res, context cs)" "entry:" "  .save all"
                    "  add x.k, x.p, #100" "  mov x.a, x.p" "  bl cx11w" "  add x.res, x.k, #0"
                    "  .restore all" "  ret" ".end")))
  (check-equal? code 0 msgs)
  (define ins (function-instructions out "cx11"))
  (check-false (for/or ([l (in-list ins)]) (regexp-match? #px"^add x19," l)) (format "~s" ins)))

;; 字段寄存器在 import 了上下文的函数里不分给虚拟寄存器 (interference.rkt; 复审 r14 R1、R2、
;; R3、R5): 字段的读者可以在别的函数、别的源文件里, 逐个位置加隐式读补不全。以下各例的函数
;; 都不碰字段 r (x9), 上面的隐式读规则对它们不起作用
(test-case "上下文 (r14 R1/R2): 不碰字段的族内函数里, 字段寄存器也不分给虚拟寄存器"
  ;; 字段由调用方写好, 经过本函数 (bl 本函数再 ret, 或 b 到本函数) 带回去
  (define-values (code msgs out)
    (run-cli (lines ctx-cr
                    ".function cx13 (context cr)" "entry:"
                    (pressure-on "x.a")
                    "  mov x.a, x.s" "  ret" ".end")))
  (check-equal? code 0 msgs)
  (define ins (function-instructions out "cx13"))
  (check-equal? (x9-writes ins 0 (length ins)) '() (format "~s" ins)))

(test-case "上下文 (r14 R3/R5): 被调方不在本文件 (外部符号、blr) 时, 写好的字段到调用之间不被占用"
  (define-values (code msgs out)
    (run-cli (lines ctx-cr ".extern cxext"
                    ".function cx14 export (context cr)" "entry:" "  .save all"
                    (pressure-on "x.a")
                    "  mov x.a, x.s" "  bl cxext" "  .restore all" "  ret" ".end"
                    ".function cx15 export (in: x.fp, context cr)" "entry:" "  .save all"
                    "  mov x.f, x.fp"
                    (pressure-on "x.f")
                    "  mov x.a, x.s" "  blr x.f" "  .restore all" "  ret" ".end")))
  (check-equal? code 0 msgs)
  (for ([name (in-list '("cx14" "cx15"))])
    (define ins (function-instructions out name))
    (check-equal? (x9-writes ins 0 (length ins)) '() (format "~a: ~s" name ins))))

(test-case "上下文 (r15 B1): 字段绑在 x16、x17 时, 溢出代码不拿它们当临时寄存器"
  ;; 函数不碰 r、q, 没有 .save: x0 (字段 a) 不能分, 16 个值只有 x1-x15 可放, 溢出一个。
  ;; 原先溢出的装载、存回经 x16 (add x16, x0, #0 之后 fmov d16, x16), 覆盖调用方写好的字段
  (define-values (code msgs out)
    (run-cli (lines ".context cc (scope library) a=x0 r=x16 q=x17"
                    ".function cx17 (context cc)" "entry:"
                    (pressure-on "x.a")
                    "  mov x.a, x.s" "  ret" ".end")))
  (check-equal? code 0 msgs)
  (define ins (function-instructions out "cx17"))
  ;; 确实溢出了 (落脚到 NEON 或栈), 且没有一条指令写 x16、x17
  (check-true (for/or ([l (in-list ins)]) (regexp-match? #px"^(fmov d[0-9]+, x[0-9]+|str x[0-9]+, \\[)" l))
              (format "没有溢出, 测不到: ~s" ins))
  (check-equal? (append (writes-to ins 16) (writes-to ins 17)) '() (format "~s" ins)))

(test-case "上下文: 只读字段的函数里, 读完之后字段寄存器同样不分给虚拟寄存器"
  (define-values (code msgs out)
    (run-cli (lines ctx-cr
                    ".function cx5 (context cr)" "entry:"
                    "  add x.k, x.a, x.r"
                    (pressure-on "x.k")
                    "  mov x.a, x.s" "  ret" ".end")))
  (check-equal? code 0 msgs)
  (define ins (function-instructions out "cx5"))
  (check-equal? (x9-writes ins 0 (length ins)) '() (format "~s" ins)))

(test-case "上下文: 没有 import 上下文的同一函数体照常用 x9 (对照)"
  (define-values (code msgs out)
    (run-cli (lines ".function cx16 (in: x.a0, out: x.r0)" "entry:"
                    (pressure-on "x.a0")
                    "  mov x.r0, x.s" "  ret" ".end")))
  (check-equal? code 0 msgs)
  (define ins (function-instructions out "cx16"))
  (check-true (pair? (x9-writes ins 0 (length ins))) (format "~s" ins)))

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
