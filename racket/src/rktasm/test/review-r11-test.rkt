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
;;   F2  从入口到不了、没有被引用的块在分配之前删掉 (原先里面用到溢出值时报错)
;;   F9  .inline 给被调方写了的 in: 形参做副本
;; 上下文字段 (.context) 的各项见文件中部 (复审 r12-r16)。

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

;; 同上, 但留着局部标号行 (Lf$K9:)
(define (function-lines text name)
  (define start (regexp-match-positions (regexp (string-append "(?m:^_" (regexp-quote name) ":)")) text))
  (check-not-false start (format "输出里没有 _~a" name))
  (define rest (substring text (cdar start)))
  (define end (regexp-match-positions #rx"(?m:^_[A-Za-z0-9_]+:)" rest))
  (for/list ([l (in-list (string-split (if end (substring rest 0 (caar end)) rest) "\n"))]
             #:unless (regexp-match? #px"^\\s*($|[.;])" l))
    (string-trim l)))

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
  ;; K8 块的 add #10 之后控制必到 K9: 可以先有到 K9 的 tbnz (留着或被去掉都行), 再是到 K9
  ;; 的 b, 或者紧接 K9 的标号。带标号看, tbnz 被去掉时同样查
  (define ls (function-lines out "f5"))
  (define k8 (index-of-line ls #px"^add x[0-9]+, x[0-9]+, #10$"))
  (check-not-false k8 (format "~s" ls))
  (define after
    (let ([rest (list-tail ls (add1 k8))])
      (if (and (pair? rest) (regexp-match? #px"^tbnz .*K9$" (car rest))) (cdr rest) rest)))
  (check-true (and (pair? after) (regexp-match? #px"^(b [^ ]*K9|[^ ]*K9:)$" (car after)))
              (format "~s" ls)))

;; ------------------------------------------------------------
;; 函数末尾落到函数之外: .function / .asmp.function 声明的函数报错

(define (asmp-fn name . body)
  (lines (format ".asmp.function ~a abi=aapcs64 export" name) (format "~a:" name) body ".asmp.end_function"))
(define ret-fn (asmp-fn "tail_ok" "  ret"))

(define (check-falls-off source name pattern)
  (define-values (code msgs out) (run-cli (string-append source ret-fn)))
  (check-not-equal? code 0 msgs)
  (check-regexp-match (regexp (format "函数 '~a' 的末尾会落到函数之外: ~a" name pattern)) msgs))

(test-case "落出函数: 最后一条是普通指令"
  (check-falls-off (asmp-fn "fo1" "  add x0, x0, #1") "fo1" "最后一条指令"))

(test-case "落出函数: 最后一条是条件分支 (评审 R1 的输入)"
  (check-falls-off (asmp-fn "fo2" "  mov x9, #3" "loop:" "  subs x9, x9, #1" "  b.ne loop") "fo2" "最后一条指令"))

(test-case "落出函数: 最后一条是调用"
  (check-falls-off (string-append ".extern ext_abort\n" (asmp-fn "fo3" "  bl ext_abort")) "fo3" "最后一条指令"))

(test-case "落出函数: 有签名的函数"
  (check-falls-off (lines ".function fo4 export (" "  in: x.a," "  out: x.r" ")" "entry:" "  add x.r, x.a, #1" ".end")
                   "fo4" "最后一条指令"))

(test-case "落出函数: 函数体没有指令"
  (check-falls-off (lines ".asmp.function fo5 abi=aapcs64 export" ".asmp.end_function") "fo5" "函数体没有指令"))

(test-case "不算落出: ret、到本函数标号的 b、尾调用、br、brk、udf 结尾; noreturn 属性"
  (define-values (code msgs out)
    (run-cli (lines ".extern ext_abort"
                    (asmp-fn "ok1" "  cbz x0, t" "  ret" "t:" "  add x0, x0, #1" "  b ok1")
                    (asmp-fn "ok2" "  b tail_ok")
                    (asmp-fn "ok3" "  br x1")
                    (asmp-fn "ok4" "  brk #1")
                    (asmp-fn "ok5" "  udf #0")
                    ".asmp.function ok6 abi=aapcs64 export noreturn" "ok6:" "  bl ext_abort" ".asmp.end_function"
                    ret-fn)))
  (check-equal? code 0 msgs))

(test-case "noreturn: .function 的属性; noreturn=false 不算"
  (define-values (code msgs out)
    (run-cli (lines ".extern ext_abort"
                    ".function nr1 export noreturn (" "  in: x.a" ")" "entry:" "  mov x0, x.a" "  bl ext_abort" ".end"
                    ret-fn)))
  (check-equal? code 0 msgs)
  (check-falls-off (lines ".extern ext_abort"
                          ".asmp.function nr2 abi=aapcs64 export noreturn=false" "nr2:" "  bl ext_abort" ".asmp.end_function")
                   "nr2" "最后一条指令"))

(test-case "只被 .inline 展开的模板不查: 体的末尾是展开处的出口"
  (define-values (code msgs out)
    (run-cli (lines ".function addone (inout: x.v)" "entry:" "  add x.v, x.v, #1" ".end"
                    ".function tcaller export (" "  in: x.a," "  out: x.r" ")" "entry:"
                    "  mov x.r, x.a" "  .inline addone (x.v=x.r)" "  ret" ".end")))
  (check-equal? code 0 msgs)
  (check-false (regexp-match? #rx"(?m:^_addone:)" out) out))

(test-case "末尾的 .inline 按展开出的指令看: 模板不结束时调用方落出去"
  (check-falls-off (lines ".function addone2 (inout: x.v)" "entry:" "  add x.v, x.v, #1" ".end"
                          ".function tcaller2 export (" "  in: x.a," "  out: x.r" ")" "entry:"
                          "  mov x.r, x.a" "  .inline addone2 (x.v=x.r)" ".end")
                   "tcaller2" "最后一条指令"))

(test-case "落入下一个函数的标号函数按源码顺序输出: 最后一块不排到中间、条件分支不删"
  ;; 原先 tail 排在 X 之前, 落进 X (返回 7) 而不是 fb2
  (define-values (code msgs out)
    (run-cli (lines ".text" ".globl fa2" "fa2:" "  cbz x0, X" "  b tail" "X:" "  mov x0, #7" "  ret"
                    "tail:" "  add x0, x0, #1" ".globl fb2" "fb2:" "  mov x0, #9" "  ret")))
  (check-equal? code 0 msgs)
  (check-regexp-match #rx"^add x0, x0, #1$" (last (function-instructions out "fa2")))
  ;; 原先最后一块的 b.ne mid 被删, 条件不成立时进 mid 而不是 fb3
  (define-values (code3 msgs3 out3)
    (run-cli (lines ".text" ".globl fa3" "fa3:" "  cbz x0, tail" "  ret" "mid:" "  add x0, x0, #1" "  ret"
                    "tail:" "  subs x0, x0, #1" "  b.ne mid" ".globl fb3" "fb3:" "  mov x0, #9" "  ret")))
  (check-equal? code3 0 msgs3)
  (check-regexp-match #rx"^b[.]ne " (last (function-instructions out3 "fa3"))))

(test-case "标号起头的普通函数不查; 最后一块的条件分支之后不补 b (评审 R1)"
  ;; fa 落入 fb。原先 b.ne loop 之后补出 b loop: 条件不成立时跳回循环, 到不了 fb
  (define-values (code msgs out)
    (run-cli (lines ".text" ".globl fa" "fa:" "  mov x9, #3" "loop:" "  subs x9, x9, #1" "  b.ne loop"
                    ".globl fb" "fb:" "  ret")))
  (check-equal? code 0 msgs)
  (define ins (function-instructions out "fa"))
  (check-regexp-match #rx"^b[.]ne " (last ins) (format "~s" ins)))

;; ------------------------------------------------------------
;; 不写参数表的 .function 是没有签名的函数

(define (bare-fn-body)
  (list "entry:" "  mov x.o, x2" "  add x.t, x0, #8" "  mov x0, #77"
        (rng 15 (lambda (i) (format "  add x.t~a, x.t, #~a" i (add1 i))))
        "  mov x.s, #0"
        (rng 15 (lambda (i) (format "  add x.s, x.s, x.t~a" i)))
        "  str x.s, [x.o]" "  ret" ".end"))
(define (x0-writes ins)
  (for/list ([l (in-list ins)] #:when (regexp-match? #px"^[a-z0-9.]+ [xw]0," l)) l))

(test-case ".function 不写参数表: ret 读 ABI 的返回寄存器, 写好的 x0 不被占用"
  ;; 原先按空签名: mov x0, #77 之后 x0 分给虚拟寄存器 (add x0, x8, #10)
  (define-values (code msgs out) (run-cli (lines ".function bf1 export" (bare-fn-body))))
  (check-equal? code 0 msgs)
  (check-equal? (x0-writes (function-instructions out "bf1")) '("mov x0, #77")))

(test-case ".function 写空表 (): 声明没有返回, x0 照常可分配 (对照)"
  (define-values (code msgs out) (run-cli (lines ".function bf2 export ()" (bare-fn-body))))
  (check-equal? code 0 msgs)
  (check-true (> (length (x0-writes (function-instructions out "bf2"))) 1)))

(test-case ".function 不写参数表, 属性在后: abi= 与 export 照常"
  (define-values (code msgs out)
    (run-cli (lines ".function bf3 export abi=aapcs64" "entry:" "  add x0, x0, x1" "  ret" ".end")))
  (check-equal? code 0 msgs)
  (check-equal? (function-instructions out "bf3") '("add x0, x0, x1" "ret")))

(test-case ".function 不写参数表: 不是 .call 的目标 (与 .asmp.function 相同), 用 bl 调用"
  (define (src call-line)
    (lines ".function bleaf" "entry:" "  add x0, x0, #1" "  ret" ".end"
           ".function bcaller export (" "  in: x.a," "  out: x.r" ")" "entry:"
           "  mov x0, x.a" call-line "  mov x.r, x0" "  ret" ".end"))
  (define-values (code msgs out) (run-cli (src "  .call bleaf ()")))
  (check-not-equal? code 0 msgs)
  (check-regexp-match #rx"[.]call target has no [.]function signature: bleaf" msgs)
  (define-values (code2 msgs2 out2) (run-cli (src "  bl bleaf")))
  (check-equal? code2 0 msgs2))

(test-case ".inline 没有签名的目标不能带绑定 (原先绑定被丢掉, x.q 没有被写)"
  (define (src head call-line)
    (lines head "entry:" "  mov x.r, #5" ".end"
           ".function bic export (" "  in: x.p," "  out: x.q" ")" "entry:"
           "  mov x.q, x.p" call-line "  ret" ".end"))
  (for ([head (in-list '(".function bil" ".asmp.function bil"))])
    (define-values (code msgs out) (run-cli (src head "  .inline bil (x.r=x.q)")))
    (check-not-equal? code 0 head)
    (check-regexp-match #rx"inline bil 的目标没有签名" msgs)
    (define-values (code2 msgs2 out2) (run-cli (src head "  .inline bil ()")))
    (check-equal? code2 0 msgs2)))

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

(test-case "F7: 只读 x1 的函数输出不变 (对照)"
  (define-values (code msgs out)
    (run-cli (lines ".asmp.function f7r abi=aapcs64 export"
                    "f7r:"
                    "  add x.t, x0, x1"
                    "  mov x0, x.t"
                    "  ret"
                    ".asmp.end_function")))
  (check-equal? code 0 msgs)
  (check-equal? (function-instructions out "f7r") '("add x0, x0, x1" "ret")))

;; 没有签名的函数可以把入口的 x1 原样作为 x0:x1 返回的高半: 函数体不写 x1 (读或不读) 时
;; ret 仍读它, 寄存器压力下虚拟寄存器不分到 x1。原先只在函数体写过 x1 或有调用时才读,
;; 14 个同时活着的临时值里有一个分到 x1 (add x1, x15, #10)。
(define (f7-passthrough name first-line)
  (lines (format ".asmp.function ~a abi=aapcs64 export" name)
         (format "~a:" name)
         first-line
         (rng 14 (lambda (i) (format "  add x.t~a, x.t, #~a" i (add1 i))))
         "  mov x.s, #0"
         (rng 14 (lambda (i) (format "  add x.s, x.s, x.t~a" i)))
         "  mov x0, x.s"
         "  ret"
         ".asmp.end_function"))

(define (writes-x1 ins)
  (for/list ([l (in-list ins)] #:when (regexp-match? #px"^[a-z0-9.]+ [xw]1," l)) l))

(test-case "F7 补集: 不读不写 x1 的无签名函数里 x1 不被占用"
  (define-values (code msgs out) (run-cli (f7-passthrough "f7p" "  add x.t, x0, #8")))
  (check-equal? code 0 msgs)
  (check-equal? (writes-x1 (function-instructions out "f7p")) '()))

(test-case "F7 补集: 只读 x1 的无签名函数里 x1 读完之后不被占用"
  (define-values (code msgs out) (run-cli (f7-passthrough "f7q" "  add x.t, x0, x1")))
  (check-equal? code 0 msgs)
  (check-equal? (writes-x1 (function-instructions out "f7q")) '()))

(test-case "F7 补集: 无签名函数里 v2、v3 不被占用"
  ;; 20 个同时活着的 q 值: 原先分到 v2、v3
  (define-values (code msgs out)
    (run-cli (lines ".asmp.function f7v abi=aapcs64 export"
                    "f7v:"
                    (rng 20 (lambda (i) (format "  ldr q.a~a, [x0, #~a]" i (* 16 i))))
                    "  add v.s.4s, v.a0.4s, v.a1.4s"
                    (rng 18 (lambda (i) (format "  add v.s.4s, v.s.4s, v.a~a.4s" (+ i 2))))
                    "  str q.s, [x0]"
                    "  ret"
                    ".asmp.end_function")))
  (check-equal? code 0 msgs)
  (check-equal? (for/list ([l (in-list (function-instructions out "f7v"))]
                           #:when (regexp-match? #px"^[a-z0-9.]+ [qv][23][., ]" l))
                  l)
                '()))

(test-case "F7 补集 (对照): 有签名的函数按 out 槽取, x1 照常可分配"
  (define-values (code msgs out)
    (run-cli (lines ".function f7s export (" "  in: x.a," "  out: x.r" ")"
                    "entry:"
                    "  add x.t, x.a, #8"
                    (rng 14 (lambda (i) (format "  add x.t~a, x.t, #~a" i (add1 i))))
                    "  mov x.s, #0"
                    (rng 14 (lambda (i) (format "  add x.s, x.s, x.t~a" i)))
                    "  mov x.r, x.s"
                    "  ret"
                    ".end")))
  (check-equal? code 0 msgs)
  (check-true (pair? (writes-x1 (function-instructions out "f7s"))) (format "~a" out)))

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
  ;; bl 之后没有指令写 x1。第一个操作数是 x1 而不写它的只有存、比较、测位转移; 别的助记符
  ;; (含 bic、bfi、bfxil 等 b 开头的, ldp/ldr) 都算写
  (define x1-first-operand-written-rx
    #px"^(?!(?:stp|str[bh]?|stur[bh]?|cmp|cmn|tst|ccmp|ccmn|cbn?z|tbn?z) )[a-z0-9.]+ [xw]1,")
  (for ([l (in-list '("bic x1, x2, x3" "bfi x1, x2, #0, #8" "bfxil w1, w2, #0, #8" "ldp x1, x2, [sp]"))])
    (check-regexp-match x1-first-operand-written-rx l))
  (for ([l (in-list '("str x1, [sp]" "stp x1, x2, [sp]" "cmp x1, x2" "cbz x1, L" "tbnz w1, #3, L"))])
    (check-false (regexp-match? x1-first-operand-written-rx l) l))
  (check-equal? (for/list ([l (in-list (list-tail ins (add1 call)))]
                           #:when (regexp-match? x1-first-operand-written-rx l))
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

;; 这个输入在不切换模式时落脚在 NEON 寄存器 (下面的对照), 所以切换模式的各种写法都必须报错,
;; 不接受 "汇编通过、没有 fmov" (那是输入没有溢出, 测不到)
(define (check-streaming-switch-rejected on off)
  (define-values (code msgs out) (run-cli (f4-source on off)))
  (check-not-equal? code 0 (format "~a / ~a" on off))
  (check-regexp-match #rx"进出流模式" msgs))

(test-case "F4: 收下的每一种改 PSTATE.SM 的写法都认 (寄存器形式的 msr、按编码写的名字、大小写、内联进来的)"
  (for ([pair (in-list '(("  msr svcr, x.a" "  msr svcr, xzr")
                         ("  msr S3_3_C4_C2_2, x.a" "  msr s3_3_c4_c2_2, xzr")
                         ("  msr SVCRSMZA, #1" "  msr svcrsmza, #0")
                         ("  SMSTART SM" "  SMSTOP")
                         ("  smstart" "  smstop")))])
    (check-streaming-switch-rejected (first pair) (second pair)))
  ;; 模式切换在 .inline 展开进来的函数里
  (define-values (code msgs out)
    (run-cli (lines ".inline-function f4sw ()" "entry:" "  smstart sm" "  smstop sm" ".end"
                    (f4-source "  .inline f4sw ()" '()))))
  (check-not-equal? code 0)
  (check-regexp-match #rx"进出流模式" msgs))

(test-case "F4: 认不出的写法进不了函数体 (按 MSR pstate 编码写的名字、函数代码里的原始指令字)"
  ;; fn-switches-streaming-mode? (rewriter.rkt) 只按助记符与 SVCR 的名字判, 它的完备性靠这两条
  ;; 拒绝: SMSTART/SMSTOP 的编码是 MSR <pstatefield>, #imm (op0=0, op1=3, CRn=4, op2=3,
  ;; 0xd503_4x7f), 写成 S0_3_C4_Cm_3 的通用名或 .inst 的指令字若被收下, 那里就认不出。
  ;; 哪一条开始收下, 这个用例失败, 须先给判定补上按编码的识别
  (for ([line (in-list '("  msr S0_3_C4_C7_3, xzr" "  msr S0_3_C4_C3_3, xzr" "  msr s0_3_c4_c2_3, x0"))])
    (define-values (code msgs out) (run-cli (f4-source line '())))
    (check-not-equal? code 0 line)
    (check-regexp-match #rx"没有 MRS 编码在语法上匹配这一行" msgs))
  (for ([line (in-list '("  .inst 0xd503477f" "  .inst 0xd503467f" "  .word 0xd503477f" "  .long 0xd503477f"
                         "  .4byte 0xd503477f" "  .byte 0x7f, 0x47, 0x03, 0xd5"))])
    (define-values (code msgs out) (run-cli (f4-source line '())))
    (check-not-equal? code 0 line)
    (check-regexp-match #rx"inside a function's code is not supported" msgs)))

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

;; 以下各例里受检的函数没有 import 上下文。import 了的函数里字段寄存器整个不分给虚拟寄存器
;; (interference.rkt; 下面 r14 的各例), 调用、返回处的隐式读在不在, 输出都一样, 测不到它们。
;; 没有 import 的函数里 x9 是照常可分配的寄存器, 保住字段的只有隐式读。受检的函数自己不碰
;; 字段 r (x9): 字段由别的函数写好, 经它带到读它的函数, 或者由它调用的函数写好, 经它带回
;; (它自己写过的话, ret 的读已经让 x9 活到函数末尾, 测不到 bl 与传递; 复审 r13 F6)。
;; 每例带对照: 同一个函数体, 被调方换成不读不写字段的, x9 照常被占用 (输入确实有寄存器压力)
(define ctx-cr ".context cr (scope library) a=x0 r=x9")
(define ctx-leaf (list ".function cleaf (context cr)" "entry:" "  add x.a, x.a, x.r" "  ret" ".end"))
(define ctx-wleaf (list ".function cwleaf (context cr)" "entry:" "  add x.r, x.a, #1000" "  ret" ".end"))
(define ctx-nleaf (list ".function cnleaf (context cr)" "entry:" "  add x.a, x.a, #1" "  ret" ".end"))

;; 没有 import 上下文的调用方。carry-to: 寄存器压力在 bl 之前 (字段要带给被调方);
;; carry-back: 压力在 bl 之后 (被调方写的字段要带回给本函数的调用方)
(define (carry-to name callee)
  (list (format ".function ~a (in: x.p, out: x.q)" name) "entry:" "  .save all"
        (pressure-on "x.p")
        "  mov x0, x.s" (format "  bl ~a" callee) "  mov x.q, x0" "  .restore all" "  ret" ".end"))
(define (carry-back name callee)
  (list (format ".function ~a (in: x.p, out: x.q)" name) "entry:" "  .save all"
        "  mov x0, x.p" (format "  bl ~a" callee)
        (pressure-on "x0")
        "  mov x.q, x.s" "  .restore all" "  ret" ".end"))
;; 族内的中间函数: 调用 / 尾调用 callee
(define (mid-call name callee)
  (list (format ".function ~a (context cr)" name) "entry:" "  .save all" (format "  bl ~a" callee)
        "  .restore all" "  ret" ".end"))
(define (mid-tail name callee)
  (list (format ".function ~a (context cr)" name) "entry:" "  add x.a, x.a, #3" (format "  b ~a" callee) ".end"))

;; 函数 name 的指令里, 下标在 [from, to) 的写 x9 的行
(define (x9-writes ins from to)
  (for/list ([i (in-list (writes-to ins 9))] #:when (and (<= from i) (< i to))) (list-ref ins i)))

;; -> (values 指令行 bl 的下标)
(define (instructions+call out name)
  (define ins (function-instructions out name))
  (define call (index-of-line ins #px"^bl "))
  (check-not-false call (format "~s" ins))
  (values ins call))

;; name 的 bl 之前没有写 x9 的指令; 对照 control 的 bl 之前有
(define (check-x9-kept-before-call out name control)
  (define-values (ins call) (instructions+call out name))
  (check-equal? (x9-writes ins 0 call) '() (format "~s" ins))
  (define-values (cins ccall) (instructions+call out control))
  (check-true (pair? (x9-writes cins 0 ccall)) (format "对照里 x9 没有被占用, 测不到: ~s" cins)))

;; name 的 bl 之后没有写 x9 的指令; 对照 control 的 bl 之后有
(define (check-x9-kept-after-call out name control)
  (define-values (ins call) (instructions+call out name))
  (check-equal? (x9-writes ins (add1 call) (length ins)) '() (format "~s" ins))
  (define-values (cins ccall) (instructions+call out control))
  (check-true (pair? (x9-writes cins (add1 ccall) (length cins)))
              (format "对照里 x9 没有被占用, 测不到: ~s" cins)))

(test-case "上下文: bl 读被调方读的字段 (字段由调用方的调用方写好, 本函数只带过去)"
  (define-values (code msgs out)
    (run-cli (lines ctx-cr ctx-leaf ctx-nleaf (carry-to "cx3" "cleaf") (carry-to "cx3n" "cnleaf"))))
  (check-equal? code 0 msgs)
  (check-x9-kept-before-call out "cx3" "cx3n"))

(test-case "上下文: 被调方只经它调用的函数读的字段, 调用它的 bl 也读 (沿 bl 传递)"
  (define-values (code msgs out)
    (run-cli (lines ctx-cr ctx-leaf ctx-nleaf
                    (mid-call "cx4mid" "cleaf") (mid-call "cx4midn" "cnleaf")
                    (carry-to "cx4" "cx4mid") (carry-to "cx4n" "cx4midn"))))
  (check-equal? code 0 msgs)
  (check-x9-kept-before-call out "cx4" "cx4n"))

(test-case "上下文 (r13 F1): 读的字段沿尾调用传递 (被调方 b 到读字段的函数)"
  (define-values (code msgs out)
    (run-cli (lines ctx-cr ctx-leaf ctx-nleaf
                    (mid-tail "cx6g" "cleaf") (mid-tail "cx6gn" "cnleaf")
                    (carry-to "cx6" "cx6g") (carry-to "cx6n" "cx6gn"))))
  (check-equal? code 0 msgs)
  (check-x9-kept-before-call out "cx6" "cx6n"))

(test-case "上下文: ret 读本函数调用的函数写的字段 (沿 bl 传递)"
  (define-values (code msgs out)
    (run-cli (lines ctx-cr ctx-wleaf ctx-nleaf (carry-back "cx7" "cwleaf") (carry-back "cx7n" "cnleaf"))))
  (check-equal? code 0 msgs)
  (check-x9-kept-after-call out "cx7" "cx7n"))

(test-case "上下文 (r13 F1): 写的字段沿尾调用传递 (被调方 b 到写字段的函数)"
  (define-values (code msgs out)
    (run-cli (lines ctx-cr ctx-wleaf ctx-nleaf
                    (mid-tail "cx8g" "cwleaf") (mid-tail "cx8gn" "cnleaf")
                    (carry-back "cx8" "cx8g") (carry-back "cx8n" "cx8gn"))))
  (check-equal? code 0 msgs)
  (check-x9-kept-after-call out "cx8" "cx8n"))

(test-case "上下文 (r13 F2): 写好字段之后以尾调用离开, 尾调用处读本函数写过的字段"
  ;; cx9 没有 import 上下文, 按物理名字写字段 r (x9); 目标 cx9f 不读它, 读者是 cx9 的调用方
  (define-values (code msgs out)
    (run-cli (lines ctx-cr
                    ".function cx9f (context cr)" "entry:" "  add x.a, x.a, #5" "  ret" ".end"
                    ".asmp.function cx9" "cx9:"
                    "  add x9, x0, #1000"
                    (pressure-on "x0")
                    "  mov x0, x.s" "  b cx9f" ".asmp.end_function")))
  (check-equal? code 0 msgs)
  (define ins (function-instructions out "cx9"))
  (check-equal? (x9-writes ins 0 (length ins)) '("add x9, x0, #1000") (format "~s" ins)))

(test-case "上下文 (r14 R6): 尾调用读目标函数读的字段 (本函数只带过去, 以 b 离开)"
  (define (src name callee)
    (list (format ".asmp.function ~a" name) (format "~a:" name)
          (pressure-on "x0")
          "  mov x0, x.s" (format "  b ~a" callee) ".asmp.end_function"))
  (define-values (code msgs out)
    (run-cli (lines ctx-cr ctx-leaf ctx-nleaf (src "cx12" "cleaf") (src "cx12n" "cnleaf"))))
  (check-equal? code 0 msgs)
  (define ins (function-instructions out "cx12"))
  (check-equal? (x9-writes ins 0 (length ins)) '() (format "~s" ins))
  (define cins (function-instructions out "cx12n"))
  (check-true (pair? (x9-writes cins 0 (length cins))) (format "对照里 x9 没有被占用, 测不到: ~s" cins)))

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
  (define-values (r rcall) (instructions+call out "cx10r"))
  (check-equal? (x9-writes r 0 rcall) '() (format "~s" r))
  (define-values (w wcall) (instructions+call out "cx10w"))
  (check-equal? (x9-writes w (add1 wcall) (length w)) '() (format "~s" w)))

(test-case "上下文 (r13 F4): 被调方写的字段落在 callee-saved 时, 跨 bl 的值不分到它"
  ;; 字段 r=x19; 原先 x.k 分到 x19 (契约 ABI 的改写集里没有), 被 cx11w 的写覆盖
  (define-values (code msgs out)
    (run-cli (lines ".context cs (scope library) a=x0 r=x19"
                    ".function cx11w (context cs)" "entry:" "  add x.r, x.a, #1" "  ret" ".end"
                    ;; x19 只由 cx11w 改写, .save all 不收: 列出来 (原先这里写 .save all, 调用者的 x19 被改)
                    ".function cx11 export (in: x.p, out: x.res)" "entry:" "  .save x19, x20, fp, lr"
                    "  add x.k, x.p, #100" "  mov x0, x.p" "  bl cx11w" "  add x.res, x.k, #0"
                    "  .restore x19, x20, fp, lr" "  ret" ".end")))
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
;; 上下文字段的后续各项 (复审 r14 R4、R9, r15 B2、B3, r16 C2、C3; docs/abi-contract.md 第 6 节)

(define ctx-cs ".context cs (scope library) a=x0 r=x19")

;; 指令行里存 / 取 xN 的 (stp/str、ldp/ldr 的寄存器操作数里有 xN)
(define (stores-of ins n)
  (define rx (pregexp (format "^st[rp] ([xw][0-9]+, )?x~a, " n)))
  (for/list ([l (in-list ins)] #:when (regexp-match? rx l)) l))
(define (loads-of ins n)
  (define rx (pregexp (format "^ld[rp] ([xw][0-9]+, )?x~a, " n)))
  (for/list ([l (in-list ins)] #:when (regexp-match? rx l)) l))

(test-case "上下文 (r14 R4): 显式 .save 列表不要求列出本函数的上下文字段的寄存器"
  ;; N14 的写者改写成显式列表: 写 callee-saved 字段 r (x19) 交给调用方, 不恢复它。
  ;; 原先报 "函数 cx20w 改写了 callee-saved 寄存器 x19, 显式 .save 列表没有包含", 这种函数写不出来
  (define-values (code msgs out)
    (run-cli (lines ctx-cs
                    ".function cx20w (context cs)" "entry:" "  .save x29, x30, x20, x21, x22, x23, x24, x25, x26, x27, x28"
                    "  add x.r, x.a, #1000"
                    (pressure-on "x.a")
                    "  mov x.a, x.s"
                    "  .restore x29, x30, x20, x21, x22, x23, x24, x25, x26, x27, x28" "  ret" ".end"
                    ".function cx20 export (in: x.p, out: x.res, context cs)" "entry:" "  .save all"
                    "  mov x.a, x.p" "  bl cx20w" "  mov x.res, x.r" "  .restore all" "  ret" ".end")))
  (check-equal? code 0 msgs)
  (define w (function-instructions out "cx20w"))
  (check-equal? (map (lambda (i) (list-ref w i)) (writes-to w 19)) '("add x19, x0, #1000") (format "~s" w))
  (check-equal? (append (stores-of w 19) (loads-of w 19)) '() (format "~s" w))
  ;; 导出的函数的 .save all 照旧保存、恢复它自己用到的 x19
  (define top (function-instructions out "cx20"))
  (check-equal? (length (stores-of top 19)) 1 (format "~s" top))
  (check-equal? (length (loads-of top 19)) 1 (format "~s" top)))

(test-case "上下文 (r17 F1-F4、F7): .save all 存取 callee-saved 的字段寄存器与别的寄存器一样 (对照)"
  ;; 写 x19 字段的族内函数带 .save all 时照旧保存并恢复它 (字段值不返回; 文档第 6 节的限制);
  ;; 导出函数的 .save all 不因被调方写字段而多存; 显式列表不因被调方写字段被拒
  (define-values (code msgs out)
    (run-cli (lines ctx-cs
                    ".function cx21w (context cs)" "entry:" "  .save all" "  add x.r, x.a, #1000"
                    "  mov x.a, x.r" "  .restore all" "  ret" ".end"
                    ".function cx21 export (in: x.p, out: x.res)" "entry:" "  .save all"
                    "  mov x0, x.p" "  bl cx21w" "  mov x.res, x0" "  .restore all" "  ret" ".end"
                    ".function cx21e export (in: x.p, out: x.res)" "entry:" "  .save x29, x30"
                    "  mov x0, x.p" "  bl cx21w" "  mov x.res, x0" "  .restore x29, x30" "  ret" ".end")))
  (check-equal? code 0 msgs)
  (define w (function-instructions out "cx21w"))
  (check-equal? (length (stores-of w 19)) 1 (format "~s" w))
  (check-equal? (length (loads-of w 19)) 1 (format "~s" w))
  (for ([name (in-list '("cx21" "cx21e"))])
    (define top (function-instructions out name))
    (check-equal? (append (stores-of top 19) (loads-of top 19)) '() (format "~a: ~s" name top))))

(test-case "上下文 (r14 R9): 没有 import 上下文的函数按物理名字写的字段寄存器到 ret 不被占用"
  ;; cx23w 是族内的 .asmp.function, 按物理名字写字段 r (x9); 原先它自己的字段集为空, ret 不读
  ;; x9, 之后的虚拟寄存器分到 x9 (运行 n12top(1) 得 14, 应为 1001)
  (define-values (code msgs out)
    (run-cli (lines ctx-cr
                    ".asmp.function cx23w" "cx23w:"
                    "  add x9, x0, #1000"
                    (pressure-on "x0")
                    "  mov x0, x.s" "  ret" ".asmp.end_function"
                    ".function cx23 export (in: x.p, out: x.q, context cr)" "entry:" "  .save all"
                    "  mov x.a, x.p" "  bl cx23w" "  mov x.q, x.r" "  .restore all" "  ret" ".end")))
  (check-equal? code 0 msgs)
  (define ins (function-instructions out "cx23w"))
  (check-equal? (x9-writes ins 0 (length ins)) '("add x9, x0, #1000") (format "~s" ins)))

(test-case "上下文 (r15 B2): .call / .inline 绑定的实参里的字段名换成字段的寄存器"
  ;; 原先绑定里的 x.r 仍是虚拟寄存器 r, 被调方的结果不进 x9 (运行 top(1) 得 7, 应为 1001)
  (define-values (code msgs out)
    (run-cli (lines ctx-cr
                    ".function cx24cal (in: x.v, out: x.o)" "entry:" "  add x.o, x.v, #1000" "  ret" ".end"
                    ".inline-function cx24inl (in: x.v, out: x.o)" "entry:" "  add x.o, x.v, #1000" ".end"
                    ".function cx24c (context cr)" "entry:" "  .save all"
                    "  mov x.t, x.a" "  .call cx24cal (x.v=x.t, x.o=x.r)" "  .restore all" "  ret" ".end"
                    ".function cx24i (context cr)" "entry:"
                    "  mov x.t, x.a" "  .inline cx24inl (x.v=x.t, x.o=x.r)" "  ret" ".end"
                    ;; 读方向: 实参是字段 (原先报 "用了却没有定义的虚拟寄存器")
                    ".function cx24r (context cr)" "entry:" "  .save all"
                    "  .call cx24cal (x.v=x.r, x.o=x.a)" "  .restore all" "  ret" ".end")))
  (check-equal? code 0 msgs)
  (define c (function-instructions out "cx24c"))
  (define call (index-of-line c #px"^bl _cx24cal"))
  (check-not-false call (format "~s" c))
  ;; 出参的槽是 x1 (不导出的函数按形参的次序占槽)
  (check-equal? (x9-writes c (add1 call) (length c)) '("mov x9, x1") (format "~s" c))
  (define i (function-instructions out "cx24i"))
  ;; 出参在出口复制回实参 (字段 x9); 字段的寄存器不分给虚拟寄存器, 复制不与形参合并
  (check-equal? (length (x9-writes i 0 (length i))) 1 (format "~s" i))
  (define w (car (x9-writes i 0 (length i))))
  (define m (regexp-match #px"^mov x9, (x[0-9]+)$" w))
  (if m
      (check-not-false (index-of-line i (pregexp (format "^add ~a, x[0-9]+, #1000$" (cadr m)))) (format "~s" i))
      (check-regexp-match #px"^add x9, x[0-9]+, #1000$" w))
  (define r (function-instructions out "cx24r"))
  (check-not-false (index-of-line r #px"^mov x0, x9$") (format "~s" r)))

(test-case "上下文 (r15 B2): .save / .restore 的寄存器表里的字段名换成字段的寄存器"
  ;; 原先表里的 x.r 不算保存了 x19, 报 "export 函数未保存它"
  (define-values (code msgs out)
    (run-cli (lines ctx-cs
                    ".function cx25 export (in: x.p, out: x.res, context cs)" "entry:"
                    "  .save x29, x30, x.r" "  add x.r, x.p, #1000" "  mov x.res, x.r"
                    "  .restore x29, x30, x.r" "  ret" ".end")))
  (check-equal? code 0 msgs)
  (define ins (function-instructions out "cx25"))
  (check-equal? (length (stores-of ins 19)) 1 (format "~s" ins))
  (check-equal? (length (loads-of ins 19)) 1 (format "~s" ins)))

(test-case "上下文 (r15 B2): 签名的形参与 import 的上下文的字段同名时报错"
  ;; 原先照常汇编: out: x.r 返回的是没有定义的虚拟寄存器 r; in: x.a 的参数没有被读
  (define-values (code msgs out)
    (run-cli (lines ctx-cr
                    ".function cx26 export (in: x.p, out: x.r, context cr)" "entry:"
                    "  add x.r, x.p, #1000" "  ret" ".end")))
  (check-equal? code 1 msgs)
  (check-regexp-match #rx"函数 'cx26' 的形参 x.r \\(out:\\) 与它 import 的上下文 'cr' 的字段 'r' \\(x9\\) 同名" msgs)
  (define-values (code2 msgs2 out2)
    (run-cli (lines ".context c1 (scope library) a=x1 r=x9"
                    ".function cx27 export (in: x.a, out: x.o, context c1)" "entry:"
                    "  add x.o, x.a, #1000" "  ret" ".end")))
  (check-equal? code2 1 msgs2)
  (check-regexp-match #rx"形参 x.a \\(in:\\) 与它 import 的上下文 'c1' 的字段 'a' \\(x1\\) 同名" msgs2))

(define ctx-ip ".context cc (scope library) a=x0 r=x16")

(test-case "上下文 (r16 C3): 绑在 x16 的字段跨过到本文件之外的调用还活着时报错"
  ;; 到另一个动态库的 bl 经链接器的 stub (adrp x16; ldr x16; br x16): 原先照常汇编, 运行
  ;; top(1) 得 4374348424, 应为 1001
  (define-values (code msgs out)
    (run-cli (lines ctx-ip ".extern cxfar"
                    ".function cx28 (context cc)" "entry:" "  .save all"
                    "  add x.r, x.a, #1000" "  bl cxfar" "  .restore all" "  ret" ".end")))
  (check-equal? code 1 msgs)
  (check-regexp-match #rx"函数 cx28 的上下文字段 'r' 绑在 x16, 在调用 \\(bl\\) 之后还要读; cxfar 不在本文件里定义" msgs)
  (check-regexp-match #rx"veneer" msgs)
  ;; 尾调用: 本函数写好的字段由 b 带走
  (define-values (code2 msgs2 out2)
    (run-cli (lines ctx-ip ".extern cxfar"
                    ".function cx29 (context cc)" "entry:" "  add x.r, x.a, #1000" "  b cxfar" ".end")))
  (check-equal? code2 1 msgs2)
  (check-regexp-match #rx"函数 cx29 的上下文字段 'r' 绑在 x16, 由尾调用 \\(b\\)" msgs2)
  ;; 条件尾调用
  (define-values (code3 msgs3 out3)
    (run-cli (lines ctx-ip ".extern cxfar"
                    ".function cx30 (context cc)" "entry:" "  add x.r, x.a, #1000"
                    "  cbz x.a, cxfar" "  ret" ".end")))
  (check-equal? code3 1 msgs3)
  (check-regexp-match #rx"函数 cx30 的上下文字段 'r' 绑在 x16, 由尾调用 \\(cbz\\)" msgs3))

(test-case "上下文 (r19 G2): 间接转移 (blr、br) 不经链接器的 stub, 不查 x16/x17 上的字段"
  ;; 第一版把 blr 之后还活着的字段、作 br 跳转寄存器的字段都报了; 旧版照常汇编
  (define-values (code msgs out)
    (run-cli (lines ctx-ip
                    ".function cx38 (in: x.fp, context cc)" "entry:" "  .save all"
                    "  add x.r, x.a, #1000" "  blr x.fp" "  .restore all" "  ret" ".end"
                    ".function cx39 export (context cc)" "entry:" "  ldr x.r, [x.a]" "  br x.r" ".end"
                    ".function cx40 export (context cc)" "entry:" "  mov x.r, #1000" "  ldr x10, [x.a]"
                    "  br x10" ".end")))
  (check-equal? code 0 msgs)
  (check-not-false (index-of-line (function-instructions out "cx39") #px"^br x16$") out))

(test-case "上下文 (r19 G1): 被调方读的 x16 字段经 stub 带过去时报错 (调用方不写它、之后也不读它)"
  ;; 被调方是本文件里导出的弱定义, 读字段 r; cx41m 只是带过去。原先不报: 链接后 bl 经 stub,
  ;; 被调方读到 stub 改过的 x16, top(1) 得 4363715433, 应为 1001
  (define (src attrs)
    (lines ctx-ip
           (format ".function cx41w ~a (context cc)" attrs) "entry:" "  add x.a, x.a, x.r" "  ret" ".end"
           ".function cx41m (context cc)" "entry:" "  stp x29, x30, [sp, #-16]!" "  bl cx41w"
           "  ldp x29, x30, [sp], #16" "  ret" ".end"
           ".function cx41 export (in: x.p, out: x.q, context cc)" "entry:" "  .save all"
           "  mov x.a, x.p" "  mov x.r, #1000" "  bl cx41m" "  mov x.q, x.a" "  .restore all" "  ret" ".end"))
  (define-values (code msgs out) (run-cli (src "export weak")))
  (check-equal? code 1 msgs)
  (check-regexp-match #rx"函数 cx41m 的上下文字段 'r' 绑在 x16, 是被调方读的字段, 由调用 \\(bl\\) 带给它; cx41w " msgs)
  ;; 不弱的被调方直接绑定, 照常汇编
  (define-values (code2 msgs2 out2) (run-cli (src "export")))
  (check-equal? code2 0 msgs2))

(test-case "上下文 (r19 G1, r21 H4/H6): 到文件之外的 bl 之前本函数写过 x16 上的字段时报错"
  ;; 写、bl 外部、重写、不读: 调用之后不活跃, 被调方的读集合不知道, 只有 "调用之前本函数
  ;; 写过" 这一条判据成立
  (define-values (code msgs out)
    (run-cli (lines ctx-ip ".extern cxfar"
                    ".function cx42 (context cc)" "entry:" "  .save all" "  mov x.r, #5"
                    "  bl cxfar" "  mov x.r, #6" "  .restore all" "  ret" ".end")))
  (check-equal? code 1 msgs)
  (check-regexp-match #rx"函数 cx42 的上下文字段 'r' 绑在 x16, 在调用 \\(bl\\) 之前本函数写过它" msgs))

(test-case "上下文 (r21 H4): 文件里有函数读字段不是判据: 调用之后才写字段的照常汇编 (对照)"
  ;; 第三版把 "文件里有函数读它" 也算调用处可能有值, import 该上下文的函数都不能 bl 外部符号;
  ;; 旧版汇编, fam(-5) 得 1005
  (define-values (code msgs out)
    (run-cli (lines ctx-ip ".extern abs"
                    ".function cx43r (context cc)" "entry:" "  add x.a, x.a, x.r" "  ret" ".end"
                    ".function cx43 export (context cc)" "entry:" "  stp x29, x30, [sp, #-16]!"
                    "  bl abs" "  mov x.r, #1000" "  bl cx43r" "  ldp x29, x30, [sp], #16" "  ret" ".end")))
  (check-equal? code 0 msgs)
  (define ins (function-instructions out "cx43"))
  (check-true (< (index-of-line ins #px"^bl _abs") (index-of-line ins #px"^mov x16, #1000")) (format "~s" ins)))

(test-case "上下文 (r19 G3): 显式列表的豁免不绕过导出函数的 L1 检查 (scope library)"
  (define (src scope)
    (lines (format ".context cg (scope ~a) a=x0 r=x19" scope)
           ".function cx44 export (context cg)" "entry:" "  .save x29, x30"
           "  add x.r, x.a, #1000" "  mov x.a, x.r" "  .restore x29, x30" "  ret" ".end"))
  (define-values (code msgs out) (run-cli (src "library")))
  (check-equal? code 1 msgs)
  (check-regexp-match #rx"上下文字段 'r' 落在 callee-saved 寄存器 x19, 但 export 函数 'cx44' 未保存它" msgs)
  ;; scope process / signal: 进程级保留的寄存器, 有意不保存 (原先报 "改写了 callee-saved 寄存器 x19")
  (for ([scope (in-list '("process" "signal"))])
    (define-values (code2 msgs2 out2) (run-cli (src scope)))
    (check-equal? code2 0 (format "~a: ~a" scope msgs2))
    (define ins (function-instructions out2 "cx44"))
    (check-equal? (append (stores-of ins 19) (loads-of ins 19)) '() (format "~s" ins))))

(test-case "上下文 (r16 C3): 被调方在本文件里、字段不在 x16/x17、字段在调用之后不读时照常汇编 (对照)"
  (define-values (code msgs out)
    (run-cli (lines ctx-ip ".extern cxfar"
                    ;; 被调方在本文件里
                    ".function cx31l (context cc)" "entry:" "  add x.a, x.a, #1" "  ret" ".end"
                    ".function cx31 (context cc)" "entry:" "  .save all"
                    "  add x.r, x.a, #1000" "  bl cx31l" "  .restore all" "  ret" ".end"
                    ;; 字段在外部调用之后重新写, 调用处不活跃
                    ".function cx32 (context cc)" "entry:" "  .save all"
                    "  bl cxfar" "  add x.r, x.a, #1000" "  .restore all" "  ret" ".end")))
  (check-equal? code 0 msgs)
  ;; 字段在 x9 的同一写法
  (define-values (code2 msgs2 out2)
    (run-cli (lines ctx-cr ".extern cxfar"
                    ".function cx33 (context cr)" "entry:" "  .save all"
                    "  add x.r, x.a, #1000" "  bl cxfar" "  .restore all" "  ret" ".end")))
  (check-equal? code2 0 msgs2))

(define (weak-callee attrs . flags)
  (apply run-cli
         (lines ctx-ip
                (format ".function cx36w ~a (context cc)" attrs) "entry:" "  add x.a, x.a, #1" "  ret" ".end"
                ".function cx36 export (in: x.p, out: x.q, context cc)" "entry:" "  .save all"
                "  mov x.a, x.p" "  add x.r, x.a, #1000" "  bl cx36w" "  mov x.q, x.r"
                "  .restore all" "  ret" ".end")
         flags))

(test-case "上下文 (r17 F8): 本文件里的弱定义算作文件之外 (bl 经链接器的 stub)"
  ;; 原先照常汇编; 链接成动态库后 bl 经 stub, top(1) 得 4332979048, 应为 1001
  (define-values (code msgs out) (weak-callee "export weak"))
  (check-equal? code 1 msgs)
  (check-regexp-match #rx"函数 cx36 的上下文字段 'r' 绑在 x16, 在调用 \\(bl\\) 之后还要读; cx36w " msgs)
  (check-regexp-match #rx"弱定义" msgs)
  ;; 导出而不弱的定义在 Mach-O 上直接绑定; 不导出的同样
  (define-values (code2 msgs2 out2) (weak-callee "export"))
  (check-equal? code2 0 msgs2)
  (define-values (code3 msgs3 out3) (weak-callee ""))
  (check-equal? code3 0 msgs3))

(test-case "上下文 (r17 F6): bl 到本函数的标号不算到文件之外的调用"
  ;; 原先 (本次改动的第一版) 报 "Lsub 不是本文件里定义的函数"
  (define-values (code msgs out)
    (run-cli (lines ctx-ip
                    ".function cx37 (context cc)" "entry:"
                    "  stp x29, x30, [sp, #-16]!" "  add x.r, x.a, #1000" "  bl Lsub"
                    "  mov x.a, x.r" "  ldp x29, x30, [sp], #16" "  ret"
                    "Lsub:" "  add x.a, x.a, #1" "  ret" ".end")))
  (check-equal? code 0 msgs)
  (check-not-false (index-of-line (function-instructions out "cx37") #px"^bl ") out))

(test-case "上下文 (r15 B3): 编号约束要用的寄存器是字段的寄存器时, 报错说出字段"
  ;; casp 的第二个操作数要在第一个的下一号 (x1), x1 是字段 b; 原先的文本只有溢出临时寄存器 x16
  (define-values (code msgs out)
    (run-cli (lines ".context cc (scope library) a=x0 b=x1"
                    ".function cx34 export (in: x.p, context cc)" "entry:"
                    "  mov x.m, x.p" "  mov x.n0, #1" "  mov x.n1, #2" "  mov x.a, #0" "  mov x.t, #0"
                    "  casp x.a, x.t, x.n0, x.n1, [x.m]" "  mov x.a, x.t" "  ret" ".end")))
  (check-equal? code 1 msgs)
  (check-regexp-match #rx"寄存器编号不合编码的约束: 操作数 x.t 要落在 x1 才合约束, x1 是上下文字段 'b' 的寄存器" msgs))

(test-case "上下文 (r16 C2): x16、x17 都是字段、溢出操作数落在分支上时, 报错说出字段"
  ;; 原先的文本: "溢出操作数超过 x16/x17", 只有一个溢出操作数时也这样报
  (define-values (code msgs out)
    (run-cli (lines (string-append ".context cc (scope library) a=x0 "
                                   (string-join (rng 15 (lambda (i) (format "f~a=x~a" (add1 i) (add1 i)))) " ")
                                   " r=x16 q=x17")
                    ".function cx35 (context cc)" "entry:"
                    "  add x.t, x.a, #5" "  cbz x.t, skip" "  add x.a, x.a, #10"
                    "skip:" "  add x.a, x.a, #1" "  ret" ".end")))
  (check-equal? code 1 msgs)
  (check-regexp-match #rx"x16 是上下文字段 'r', x17 是上下文字段 'q'" msgs)
  (check-regexp-match #rx"把字段绑到 x16、x17 之外的寄存器" msgs))

;; ------------------------------------------------------------
;; F2 (独立复审 r11): 从入口到不了的代码

;; 34 个同时活跃的值 (必须溢出), 之后 b done; b 与 done 之间的代码到不了
(define (f2-source dead)
  (lines ".function f2 export (" "  in: x.a," "  out: x.r" ")"
         "entry:" "  .save all" "  mov fp, sp"
         (rng 34 (lambda (i) (format "  add x.t~a, x.a, #~a" i (add1 i))))
         "  b done"
         dead
         "done:"
         "  mov x.r, x.t0"
         (rng 33 (lambda (i) (format "  add x.r, x.r, x.t~a" (add1 i))))
         "  .restore all" "  ret" ".end"))

(test-case "F2: 到不了的代码里用到被溢出的值时不报错, 这段代码不输出"
  ;; 原先报 "frame-lower: … 溢出的值在帧之外用到", 整个文件不出产物
  (define-values (code msgs out)
    (run-cli (f2-source (rng 33 (lambda (i) (format "  eor x.t~a, x.t~a, x.t~a" i i (add1 i)))))))
  (check-equal? code 0 msgs)
  (define ins (function-instructions out "f2"))
  (check-false (index-of-line ins #px"^eor ") (format "~s" ins))
  ;; 汇合块照常: 33 条 add 求和
  (check-equal? (length (filter (lambda (l) (regexp-match? #px"^add x[0-9]+, x[0-9]+, x[0-9]+$" l)) ins)) 33))

(test-case "F2: 只被到不了的块引用的块一并删掉; 取了地址的块留下"
  (define-values (code msgs out)
    (run-cli (lines ".asmp.function f2b" "f2b:"
                    "  add x0, x0, #1" "  ret"
                    "  b Lonly"                 ; 到不了
                    "Lonly:"                    ; 只被上一条引用 (原先照样输出)
                    "  add x0, x0, #99" "  ret"
                    ".asmp.end_function"
                    ".asmp.function f2c" "f2c:"
                    "  adr x1, Lkeep" "  add x0, x0, #1" "  ret"
                    "Lkeep:"                    ; 取了地址: 留下
                    "  add x0, x0, #77" "  ret"
                    ".asmp.end_function")))
  (check-equal? code 0 msgs)
  (check-false (regexp-match? #rx"#99" out) out)
  (check-true (regexp-match? #rx"#77" out) out))

(test-case "F2 (r17 F9): 只被数据指示引用的块留下"
  ;; 模块级的 .quad Ld 引用函数里的标号, 函数里没有间接跳转: 块从入口到不了, 仍要输出
  ;; (数据里的地址可以被拿去调用)。根集合里去掉取地址的标号时这一块被删
  (define src
    (list ".asmp.function f2d export" "f2d:"
          "  add x0, x0, #1" "  ret"
          "Ld:"
          "  add x0, x0, #77" "  ret"
          ".asmp.end_function"
          ".section __DATA,__const" ".p2align 3" "f2dtab:" "  .quad Ld"))
  (define-values (code msgs out) (run-cli (lines src)))
  (check-equal? code 0 msgs)
  (check-true (regexp-match? #rx"#77" out) out)
  ;; 文件里另有带签名的函数时 cfg 由函数体重建 (inline.rkt expand-inline-cfg), 同样留下
  (define-values (code2 msgs2 out2)
    (run-cli (lines ".function f2dh (in: x.a, out: x.r)" "entry:" "  add x.r, x.a, #1" "  ret" ".end" src)))
  (check-equal? code2 0 msgs2)
  (check-true (regexp-match? #rx"#77" out2) out2))

(test-case "F2 (r17 F9): 只被可达块里不是分支的语句引用的块留下"
  ;; adr 取 Lkeep 的地址交给调用者, 没有别的引用。经两条路留下: 取地址的标号是根, 语句引用的
  ;; 标号算后继; 第二个函数里 adr 在到不了的块里, 它引用的块一并删掉 (对照)
  (define-values (code msgs out)
    (run-cli (lines ".asmp.function f2e" "f2e:"
                    "  adr x1, Lkeep" "  add x0, x0, #1" "  ret"
                    "Lkeep:" "  add x0, x0, #77" "  ret"
                    ".asmp.end_function")))
  (check-equal? code 0 msgs)
  (check-true (regexp-match? #rx"#77" out) out)
  ;; bl 到本函数的标号: 控制流图里没有到子程序的边, 标号也不算取了地址 (bl 是分支),
  ;; 子程序的块只靠 "语句引用的标号算后继" 留下
  (define-values (code2 msgs2 out2)
    (run-cli (lines ".asmp.function f2s" "f2s:"
                    "  stp x29, x30, [sp, #-16]!" "  bl Lsub" "  ldp x29, x30, [sp], #16" "  ret"
                    "Lsub:" "  add x0, x0, #55" "  ret"
                    ".asmp.end_function")))
  (check-equal? code2 0 msgs2)
  (check-true (regexp-match? #rx"#55" out2) out2))

;; ------------------------------------------------------------
;; P1 (复审 r17): 内联展开重建 cfg 之后, 数据跳转表的目标仍是 br 的后继

(define p1-helper
  (list ".function p1h (in: x.a, out: x.r)" "entry:" "  add x.r, x.a, #1" "  ret" ".end"
        ".function p1u export (in: x.a, out: x.r)" "entry:" "  .save all"
        "  .call p1h (x.a=x.a, x.r=x.r)" "  .restore all" "  ret" ".end"))

;; 函数 name 里, 跨 br 活着的值 (x0 的副本; 副本与 x0 合并时就是 x0) 与 br 用的寄存器
(define (check-br-keeps-value out name)
  (define ins (function-instructions out name))
  (define save (for/or ([l (in-list ins)]) (regexp-match #px"^mov (x[0-9]+), x0$" l)))
  (define held (if save (cadr save) "x0"))
  (define br (for/or ([l (in-list ins)]) (regexp-match #px"^br (x[0-9]+)$" l)))
  (check-true (and br #t) (format "~s" ins))
  (check-not-equal? held (cadr br) (format "跨 br 活着的值与跳转地址分到同一个寄存器: ~s" ins))
  ;; 跳转目标里读的是保存值的那个寄存器
  (check-not-false (index-of-line ins (pregexp (format "^add x0, ~a, #" held))) (format "~s" ins)))

(test-case "P1: 文件里有带签名的函数时, 数据 .quad 跳转表的目标仍是 br 的后继"
  ;; 原先重建的 cfg 看不到模块级的 .quad L1, L2: x.v 与 x.t 都分到 x9 (运行 u3(1,1) 得地址值, 应为 23)
  (define-values (code msgs out)
    (run-cli (lines p1-helper
                    ".asmp.function p1j export" "p1j:"
                    "  mov x.v, x0" "  adrp x.t, p1jt@PAGE" "  add x.t, x.t, p1jt@PAGEOFF"
                    "  ldr x.t, [x.t, x1, lsl #3]" "  br x.t"
                    "L1:" "  add x0, x.v, #11" "  ret"
                    "L2:" "  add x0, x.v, #22" "  ret"
                    ".asmp.end_function"
                    ".section __DATA,__const" ".p2align 3" "p1jt:" "  .quad L1, L2")))
  (check-equal? code 0 msgs)
  (check-br-keeps-value out "p1j"))

(test-case "P1: 数据里的指针指向函数内的分支表时同样"
  ;; 运行 u16(1,2) 原先得地址值, 应为 31
  (define-values (code msgs out)
    (run-cli (lines p1-helper
                    ".asmp.function p1k export" "p1k:"
                    "  mov x.v, x0" "  adrp x.t, p1kp@PAGE" "  add x.t, x.t, p1kp@PAGEOFF"
                    "  ldr x.t, [x.t]" "  add x.t, x.t, x1, lsl #2" "  br x.t"
                    "Ltab:" "  b Lc0" "  b Lc1"
                    "Lc0:" "  add x0, x.v, #10" "  ret"
                    "Lc1:" "  add x0, x.v, #20" "  ret"
                    ".asmp.end_function"
                    ".section __DATA,__const" ".p2align 3" "p1kp:" "  .quad Ltab")))
  (check-equal? code 0 msgs)
  (check-br-keeps-value out "p1k"))

;; ------------------------------------------------------------
;; 分支表 (复审 r19 G4-G6): 有取地址的标号的函数按源码顺序留着全部块

(define tabfn-src
  (list ".asmp.function bt1 export" "bt1:"
        "  mov x.v, x0" "  adrp x.t, bt1p@PAGE" "  add x.t, x.t, bt1p@PAGEOFF" "  ldr x.t, [x.t]"
        "  add x.t, x.t, x1, lsl #2" "  mov x0, x.v" "  br x.t"
        ".asmp.end_function"
        ".asmp.function bt1tab export" "bt1tab:"
        "  ret"
        "Ltab:" "  b Lc0" "  b Lc1" "  b Lc2"
        "Lc0:" "  add x0, x0, #10" "  ret"
        "Lc1:" "  add x0, x0, #20" "  ret"
        "Lc2:" "  add x0, x0, #30" "  ret"
        ".asmp.end_function"
        ".section __DATA,__const" ".p2align 3" "bt1p:" "  .quad Ltab"))

(define tabfn-expected
  '("ret" "b Lbt1tab$Lc0" "b Lbt1tab$Lc1" "b Lbt1tab$Lc2"
    "add x0, x0, #10" "ret" "add x0, x0, #20" "ret" "add x0, x0, #30" "ret"))

(test-case "分支表 (r19 G6): 表所在的函数自己没有 br 时表项与目标块都留着, 顺序不变"
  ;; br 在另一个函数, 经数据里的指针取表地址。原先表项 (除第一项外没有标号) 被当成到不了的块
  ;; 删掉, t1(1,1) 得 1, 应为 21
  (define-values (code msgs out) (run-cli (lines tabfn-src)))
  (check-equal? code 0 msgs)
  (check-equal? (function-instructions out "bt1tab") tabfn-expected)
  ;; 文件里另有带签名的函数 (cfg 重建) 时同样
  (define-values (code2 msgs2 out2) (run-cli (lines p1-helper tabfn-src)))
  (check-equal? code2 0 msgs2)
  (check-equal? (function-instructions out2 "bt1tab") tabfn-expected))

(test-case "分支表 (r19 G6): adr + blr 进本函数的表"
  ;; 原先 Ltab 的两条表项被删, t2(1,1) 得 2, 应为 201
  (define-values (code msgs out)
    (run-cli (lines ".asmp.function bt2 export" "bt2:"
                    "  stp x29, x30, [sp, #-32]!" "  mov x29, sp" "  str x19, [sp, #16]" "  mov x19, x0"
                    "  adr x.t, Ltab" "  add x.t, x.t, x1, lsl #2" "  blr x.t"
                    "  add x0, x0, x19" "  ldr x19, [sp, #16]" "  ldp x29, x30, [sp], #32" "  ret"
                    "Ltab:" "  b Ls0" "  b Ls1"
                    "Ls0:" "  mov x0, #100" "  ret"
                    "Ls1:" "  mov x0, #200" "  ret"
                    ".asmp.end_function")))
  (check-equal? code 0 msgs)
  (define ins (function-instructions out "bt2"))
  (define tail (member "b Lbt2$Ls0" ins))
  (check-equal? tail '("b Lbt2$Ls0" "b Lbt2$Ls1" "mov x0, #100" "ret" "mov x0, #200" "ret") (format "~s" ins)))

(define entered-rx #rx"里有只经取了地址的标号进入的代码.*虚拟寄存器 v 是活的")

(test-case "分支表 (r19 G6, r21 H1-H3): 只经取地址的标号进入的代码的入口上不能有活着的虚拟寄存器"
  ;; 表在本函数、br 在别的函数 (经数据里的指针): 进入时 x.v 没有值
  (define (tab-source extra)
    (lines ".asmp.function bt3 export" "bt3:"
           "  stp x29, x30, [sp, #-16]!" "  mov x.v, x0" extra "  add x0, x.v, #1"
           "  ldp x29, x30, [sp], #16" "  ret"
           "Ltab:" "  b Lc0" "  b Lc1"
           "Lc0:" "  add x0, x0, #10" "  ret"
           "Lc1:" "  add x0, x.v, #20" "  ret"      ; 第二个表项 (没有标号的块) 通到的块读 x.v
           ".asmp.end_function"
           ".section __DATA,__const" ".p2align 3" "bt3p:" "  .quad Ltab"))
  (define-values (code msgs out) (run-cli (tab-source '())))
  (check-equal? code 1 msgs)
  (check-regexp-match #rx"函数 bt3 里有只经取了地址的标号进入的代码 \\(标号 Ltab " msgs)
  (check-regexp-match entered-rx msgs)
  ;; H3: 函数里另有一条与表无关的 blr 时同样 (第三版有 blr 就整个不查)
  (define-values (code2 msgs2 out2) (run-cli (tab-source "  blr x1")))
  (check-equal? code2 1 msgs2)
  (check-regexp-match entered-rx msgs2)
  ;; H2: adr + blr 进本函数的表, 表里的代码读调用点之前定义的 x.v。原先不报错: x.v 与表地址
  ;; 分到同一个寄存器, a1(1,1) 得 7, 应为 207
  (define-values (code3 msgs3 out3)
    (run-cli (lines ".asmp.function bt3c export" "bt3c:"
                    "  .save all" "  mov fp, sp" "  mov x.v, x0" "  add x.w, x0, #5"
                    "  adr x.t, Ltab" "  add x.t, x.t, x1, lsl #2" "  blr x.t"
                    "  add x0, x0, x.w" "  .restore all" "  ret"
                    "Ltab:" "  b Ls0" "  b Ls1"
                    "Ls0:" "  add x0, x.v, #100" "  ret"
                    "Ls1:" "  add x0, x.v, #200" "  ret"
                    ".asmp.end_function")))
  (check-equal? code3 1 msgs3)
  (check-regexp-match entered-rx msgs3))

(test-case "分支表 (r21 H1): 不是从取地址的标号到得了的死代码不查 (对照)"
  ;; 第三版把入口到不了的块都算 "从函数之外进入": ret 之后的死代码、内联模板 .return 之后的
  ;; 代码用到虚拟寄存器时被拒; 旧版汇编, a5(1) 得 4, a10(0,5) 得 16
  (define-values (code msgs out)
    (run-cli (lines ".asmp.function bt5 export" "bt5:"
                    "  mov x.v, x0" "  adr x1, Lk" "  add x0, x.v, #1"
                    "Lk:" "  add x0, x0, #2" "  ret"
                    "  mov x0, x.v" "  ret"           ; 死代码, 读 x.v
                    ".asmp.end_function")))
  (check-equal? code 0 msgs)
  (define-values (code2 msgs2 out2)
    (run-cli (lines ".function bt6t (in: x.v, out: x.o)" "entry:"
                    "  cbz x.v, zero" "  add x.o, x.v, #10" "  .return"
                    "zero:" "  mov x.o, #77" "  .return"
                    "  add x.o, x.o, #1000"
                    "join:" "  add x.o, x.o, #2000" ".end"
                    ".asmp.function bt6 export" "bt6:"
                    "  adr x9, Lmark" "  mov x.b, x1" "  .inline bt6t (x.v=x.b, x.o=x.o1)"
                    "Lmark:" "  add x0, x.o1, #1" "  ret"
                    ".asmp.end_function")))
  (check-equal? code2 0 msgs2)
  (check-true (regexp-match? #rx"#77" out2) out2))

(define (jt-source how data?)
  (lines ".function btj (in: x.i, in: x.v, out: x.o)" "entry:"
         (if data?
             (list "  adrp x.t, btjtab@PAGE" "  add x.t, x.t, btjtab@PAGEOFF" "  ldr x.t, [x.t, x.i, lsl #3]" "  br x.t")
             (list "  adr x.t, Ltab" "  add x.t, x.t, x.i, lsl #2" "  br x.t" "Ltab:" "  b La" "  b Lb"))
         "La:" "  add x.o, x.v, #11" "  ret"
         "Lb:" "  add x.o, x.v, #22" "  ret"
         ".end"
         ".function bt4 export (in: x.a, in: x.b, out: x.r)" "entry:" "  .save all"
         (format "  ~a btj (x.i=x.b, x.v=x.a, x.o=x.r)" how)
         "  .restore all" "  ret" ".end"
         (if data? (list ".section __DATA,__const" ".p2align 3" "btjtab:" "  .quad La, Lb") '())))

(test-case "分支表 (r19 G4、G5): 有取地址的标号或间接跳转的函数不能 .inline"
  ;; G5: 原先展开体里的表项被删, t3(1,1) 得 1, 应为 23, 不报错
  (define-values (code msgs out) (run-cli (jt-source ".inline" #f)))
  (check-equal? code 1 msgs)
  (check-regexp-match #rx"函数 btj 不能内联 \\(.inline\\): 它有取地址的标号 \\(Ltab\\) 和间接跳转 \\(br\\).*改用 .call btj" msgs)
  ;; G4: 表在模块数据里 (.quad La, Lb): 第一版汇编成功、输出的数据引用未定义的 La
  (define-values (code2 msgs2 out2) (run-cli (jt-source ".inline" #t)))
  (check-equal? code2 1 msgs2)
  (check-regexp-match #rx"函数 btj 不能内联" msgs2)
  ;; 只有取地址的标号 (没有 br)、只有 br (没有取地址的标号) 各自同样
  (define (one body)
    (run-cli (lines ".function bto (in: x.v, out: x.o)" "entry:" body ".end"
                    ".function bt7 export (in: x.a, out: x.r)" "entry:" "  .save all"
                    "  .inline bto (x.v=x.a, x.o=x.r)" "  .restore all" "  ret" ".end")))
  (define-values (code4 msgs4 out4)
    (one (list "  adr x.o, Lhere" "  add x.o, x.o, x.v" "  ret" "Lhere:" "  ret")))
  (check-equal? code4 1 msgs4)
  (check-regexp-match #rx"函数 bto 不能内联 \\(.inline\\): 它有取地址的标号 \\(Lhere\\)。" msgs4)
  (define-values (code5 msgs5 out5)
    (one (list "  add x.o, x.v, #1" "  br x.v")))
  (check-equal? code5 1 msgs5)
  (check-regexp-match #rx"函数 bto 不能内联 \\(.inline\\): 它有间接跳转 \\(br\\)。" msgs5)
  ;; .call 照常: 被调方里表项与两臂都在
  (define-values (code3 msgs3 out3) (run-cli (jt-source ".call" #f)))
  (check-equal? code3 0 msgs3)
  (define ins (function-instructions out3 "btj"))
  (check-equal? (length (filter (lambda (l) (regexp-match? #px"^b Lbtj[$]L[ab]$" l)) ins)) 2 (format "~s" ins)))

;; ------------------------------------------------------------
;; F9 (独立复审 r11): 被调方写 in: 形参

(test-case "F9: .inline 给被调方写了的 in: 形参做副本, 调用方的实参不变 (与 .call 一致)"
  ;; 原先内联把形参直接换成实参: add x0, x0, #1 改了调用方的 k (运行 .call 之后 k=5, .inline
  ;; 之后 k=6)
  (define-values (code msgs out)
    (run-cli (lines ".function f9t (" "  in: x.v," "  out: x.o" ")"
                    "entry:" "  add x.v, x.v, #1" "  mov x.o, x.v" "  ret" ".end"
                    ".function f9 export (" "  in: x.a," "  out: x.r" ")"
                    "entry:" "  .save all" "  mov fp, sp"
                    "  mov x.k, x.a"
                    "  .inline f9t (x.v=x.k, x.o=x.o)"
                    "  add x.r, x.k, x.o, lsl #32"
                    "  .restore all" "  ret" ".end")))
  (check-equal? code 0 msgs)
  (define ins (function-instructions out "f9"))
  ;; 加 1 的是副本: 它的寄存器与最后一条 add 里作 k 的那个不同
  (define inc (for/or ([l (in-list ins)]) (regexp-match #px"^add (x[0-9]+), (x[0-9]+), #1$" l)))
  (define sum (for/or ([l (in-list ins)]) (regexp-match #px"^add x0, (x[0-9]+), (x[0-9]+), (?i:lsl) #32$" l)))
  (check-true (and inc sum #t) (format "~s" ins))
  (check-equal? (cadr inc) (caddr sum) (format "~s" ins))      ; o = 副本加 1
  (check-not-equal? (cadr sum) (cadr inc) (format "k 被被调方的写改了: ~s" ins)))

(test-case "F9: 没被写的 in: 形参照旧直接换成实参, 不多复制 (对照)"
  (define-values (code msgs out)
    (run-cli (lines ".function f9u (" "  in: x.v," "  out: x.o" ")"
                    "entry:" "  add x.o, x.v, #1" "  ret" ".end"
                    ".function f9n export (" "  in: x.a," "  out: x.r" ")"
                    "entry:"
                    "  .inline f9u (x.v=x.a, x.o=x.r)"
                    "  ret" ".end")))
  (check-equal? code 0 msgs)
  (check-equal? (filter (lambda (l) (not (regexp-match? #px"^ret" l))) (function-instructions out "f9n"))
                '("add x0, x0, #1")))

(test-case "F9 (r17 F5): 同名写成 in: 与 out: 的形参不做副本, 结果回到实参"
  ;; (in: x.v, out: x.v) 与 inout: 同义。第一版给它做了副本, 绑定按名字去掉: .inline 得 1, .call 得 2
  (define (src how)
    (lines ".function f9d (in: x.v, out: x.v)" "entry:" "  add x.v, x.v, #1" "  ret" ".end"
           ".function f9dt export (in: x.a, out: x.r)" "entry:" "  .save all" "  mov fp, sp"
           "  mov x.k, x.a"
           (format "  ~a f9d (x.v=x.k)" how)
           "  mov x.r, x.k"
           "  .restore all" "  ret" ".end"))
  (define-values (code msgs out) (run-cli (src ".inline")))
  (check-equal? code 0 msgs)
  ;; 加 1 直接作用在返回的值上: add x0, x0, #1, 没有另一个寄存器上的副本
  (define ins (function-instructions out "f9dt"))
  (check-equal? (filter (lambda (l) (regexp-match? #px"^add " l)) ins) '("add x0, x0, #1") (format "~s" ins))
  (define-values (code2 msgs2 out2) (run-cli (src ".call")))
  (check-equal? code2 0 msgs2))

(test-case "F9 (r19 G7): 实参同时绑给 in: 与另一个 out: 形参时, in: 形参做副本 (与 .call 一致)"
  ;; 被调方先写 out: 再读 in:。原先内联把两个形参都换成 k: mov k, #40; add k, k, k 得 80, .call 得 41
  (define-values (code msgs out)
    (run-cli (lines ".function f9a (in: x.v, out: x.o)" "entry:" "  mov x.o, #40" "  add x.o, x.o, x.v" "  ret" ".end"
                    ".function f9at export (in: x.a, out: x.r)" "entry:" "  .save all"
                    "  mov x.k, x.a"
                    "  .inline f9a (x.v=x.k, x.o=x.k)"
                    "  mov x.r, x.k"
                    "  .restore all" "  ret" ".end")))
  (check-equal? code 0 msgs)
  (define ins (function-instructions out "f9at"))
  (define add (for/or ([l (in-list ins)]) (regexp-match #px"^add (x[0-9]+), (x[0-9]+), (x[0-9]+)$" l)))
  (check-not-false add (format "~s" ins))
  ;; 加的两个操作数不是同一个寄存器 (原先 add xN, xN, xN)
  (check-not-equal? (caddr add) (cadddr add) (format "~s" ins)))

;; 评审 2026-12-04 H1/M1a: 实参是物理寄存器 (上下文字段替换后的或手写的), 被调方写了这个
;; 寄存器或含调用时, in: 形参做副本。原先 .inline 读到被调方写进去的值 (101), .call 得 p+1
(define (check-inc-not-from out name)
  (define ins (function-instructions out name))
  (define inc (for/or ([l (in-list ins)]) (regexp-match #px"^add (x[0-9]+), (x[0-9]+), #1$" l)))
  (check-not-false inc (format "~s" ins))
  (check-not-equal? (caddr inc) "x9" (format "加 1 读的是被调方写过的 x9: ~s" ins)))

(test-case "F9 (评审 H1): 绑定给 in: 形参的上下文字段被被调方按字段名写时, .inline 与 .call 一致"
  (define (src how)
    (lines ".context cc (scope library) a=x0 r=x9"
           ".function h1t (in: x.v, out: x.o, context cc)" "entry:"
           "  mov x.r, #100" "  add x.o, x.v, #1" "  ret" ".end"
           ".function h1c export (in: x.p, out: x.q, context cc)" "entry:" "  .save all"
           "  mov x.r, x.p"
           (format "  ~a h1t (x.v=x.r, x.o=x.q)" how)
           "  .restore all" "  ret" ".end"))
  (define-values (code msgs out) (run-cli (src ".inline")))
  (check-equal? code 0 msgs)
  (check-inc-not-from out "h1c")
  (define-values (code2 msgs2 out2) (run-cli (src ".call")))
  (check-equal? code2 0 msgs2))

(test-case "F9 (评审 M1a): 绑定给 in: 形参的物理寄存器被被调方写时做副本"
  (define-values (code msgs out)
    (run-cli (lines ".function m1t (in: x.v, out: x.o)" "entry:"
                    "  mov x9, #100" "  add x.o, x.v, #1" "  ret" ".end"
                    ".function m1c export (in: x.a, out: x.r)" "entry:" "  .save all"
                    "  mov x9, x.a"
                    "  .inline m1t (x.v=x9, x.o=x.r)"
                    "  .restore all" "  ret" ".end")))
  (check-equal? code 0 msgs)
  (check-inc-not-from out "m1c"))

(test-case "F9 (评审 H1): 绑定给 in: 形参的调用者保存物理寄存器在被调方的 bl 之后仍读到原值"
  (define-values (code msgs out)
    (run-cli (lines ".function blf export (in: x.a, out: x.b)" "entry:" "  add x.b, x.a, #7" "  ret" ".end"
                    ".function blt (in: x.v, out: x.o)" "entry:"
                    "  mov x.t, x.v"
                    "  .call blf (x.a=x.t, x.b=x.u)"
                    "  add x.o, x.v, x.u" "  ret" ".end"
                    ".function blc export (in: x.a, out: x.r)" "entry:" "  .save all"
                    "  mov x9, x.a"
                    "  .inline blt (x.v=x9, x.o=x.r)"
                    "  .restore all" "  ret" ".end")))
  (check-equal? code 0 msgs)
  (define ins (function-instructions out "blc"))
  (define call (index-of-line ins #rx"^bl _blf"))
  (check-not-false call (format "~s" ins))
  (define after (list-tail ins (add1 call)))
  (define add (for/or ([l (in-list after)]) (regexp-match #px"^add x[0-9]+, (x[0-9]+), (x[0-9]+)$" l)))
  (check-not-false add (format "~s" ins))
  ;; bl 之后读 v 的寄存器不能是调用者保存的 x0-x18
  (define (caller-saved? r) (< (string->number (substring r 1)) 19))
  (check-false (and (caller-saved? (cadr add)) (caller-saved? (caddr add)))
               (format "v 在 bl 之后取自调用者保存的寄存器: ~s" ins)))

(test-case "F9 (复审): svc / hvc 隐式写的物理寄存器作 in: 实参时做副本"
  (define (src insn reg)
    (lines ".function svt (in: x.v, out: x.o)" "entry:"
           (format "  ~a" insn) "  add x.o, x.v, #1" "  ret" ".end"
           ".function svc0 export (in: x.a, out: x.r)" "entry:" "  .save all"
           (format "  mov ~a, x.a" reg)
           (format "  .inline svt (x.v=~a, x.o=x.r)" reg)
           "  .restore all" "  ret" ".end"))
  (for ([c (in-list '(("svc #0x80" "x1") ("hvc #0" "x10")))])
    (define-values (code msgs out) (run-cli (src (car c) (cadr c))))
    (check-equal? code 0 msgs)
    (define ins (function-instructions out "svc0"))
    (define inc (for/or ([l (in-list ins)]) (regexp-match #px"^add x0, (x[0-9]+), #1$" l)))
    (check-not-false inc (format "~s" ins))
    ;; svc 写 x0、x1, hvc 写 x0-x17: 加 1 读的寄存器不在其中
    (define n (string->number (substring (cadr inc) 1)))
    (check-false (if (equal? (car c) "svc #0x80") (<= n 1) (<= n 17))
                 (format "~a 之后读的是它改写过的寄存器: ~s" (car c) ins))))

(test-case "F9 (复审): sp 作 in: 实参、被调方改 sp 时传的是改之前的值"
  (define-values (code msgs out)
    (run-cli (lines ".function spt (in: x.v, out: x.o)" "entry:"
                    "  sub sp, sp, #16" "  add x.o, x.v, #0" "  add sp, sp, #16" "  ret" ".end"
                    ".function spc export (out: x.r)" "entry:"
                    "  .inline spt (x.v=sp, x.o=x.r)"
                    "  ret" ".end")))
  (check-equal? code 0 msgs)
  (define ins (function-instructions out "spc"))
  (define sub (index-of-line ins #rx"^sub sp, sp, #16$"))
  (define copy (index-of-line ins #px"^mov x[0-9]+, sp$"))
  (check-true (and sub copy (< copy sub) #t) (format "sp 的副本须在 sub sp 之前: ~s" ins))
  (check-false (index-of-line ins #rx"^add x[0-9]+, sp, #0$") (format "~s" ins)))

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
