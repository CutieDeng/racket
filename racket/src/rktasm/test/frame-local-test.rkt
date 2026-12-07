#lang racket

;; 局部槽的端到端测试 (docs/frame-ir-design.md 4.7): 以子进程运行 cli/as.rkt
;;   .local 名字, 字节数 [, 对齐]   在 .frame 的局部区里按声明顺序排槽
;;   [local.名字]、[local.名字, #k]、[local, #k]、add xN, local.名字, #k
;; 局部区在保存区之上, 引用换成 x29 + 保存区大小 + 槽偏移 + k; 保存区变大时偏移跟着变

(require rackunit
         racket/file
         racket/runtime-path
         (only-in "support/native.rkt" ensure-cli-compiled!))

(define-runtime-path rktasm-root "..")
(define racket-exe (find-system-path 'exec-file))

(define (lines . xs) (string-append (string-join (flatten xs) "\n") "\n"))
(define (rng n f) (for/list ([i (in-range n)]) (f i)))

;; -> (values 退出码 标准输出与标准错误的文本 out.s 的内容或 #f)
(define (run-cli source #:sexp? [sexp? #f] . args)
  (ensure-cli-compiled!)
  (define dir (make-temporary-file "rktasm-local-~a" 'directory))
  (dynamic-wind
   void
   (lambda ()
     (define in (build-path dir (if sexp? "in.d" "in.asm")))
     (define out (build-path dir "out.s"))
     (display-to-file source in)
     (define msgs (open-output-string))
     (define code
       (parameterize ([current-directory rktasm-root]
                      [current-output-port msgs]
                      [current-error-port msgs])
         (apply system*/exit-code racket-exe "cli/as.rkt"
                (if sexp? "--sexp-input" "--gnu-input") "--apple" "--allow-sp-writes"
                (append args (list "-o" (path->string out) (path->string in))))))
     (values code
             (get-output-string msgs)
             (and (file-exists? out) (file->string out))))
   (lambda () (delete-directory/files dir))))

(define internal-rx #rx"arity mismatch|内部错误|match: no matching|match-define")

(define (fn-source attrs . body)
  (lines ".text"
         (format ".asmp.function f abi=aapcs64 export~a" attrs)
         "f:"
         body
         ".asmp.end_function"))

;; 输出里的指令行 (去掉前后空白)
(define (ins-lines asm)
  (for/list ([l (in-list (string-split asm "\n"))]
             #:when (regexp-match? #px"^\\s+[a-z]" l))
    (string-trim l)))

(define (has-line? asm text) (and asm (member text (ins-lines asm)) #t))

(test-case "slots are laid out in declaration order above the save area"
  ;; .save x29, x30, x19: 保存区 32 字节 (x19 一槽加补齐); rp 0、np 8、n0 16、tbl 对齐到 16 -> 32
  (define-values (code msgs asm)
    (run-cli (fn-source ""
                        "  .save x29, x30, x19" "  .frame"
                        "  .local rp, 8" "  .local np, 8" "  .local n0, 8" "  .local tbl, 64, 16"
                        "  mov x19, x0"
                        "  stp x0, x1, [local.rp]"
                        "  str x2, [local.n0]"
                        "  ldp x3, x4, [local.np]"
                        "  ldr x5, [local.rp]"
                        "  add x6, local.tbl, #8"
                        "  str w7, [local.tbl, #60]"
                        "  .restore x29, x30, x19" "  ret")))
  (check-equal? code 0 msgs)
  (for ([text '("stp x29, x30, [sp, #-128]!"       ; 32 保存区 + 96 局部区
                "stp x0, x1, [x29, #32]"
                "str x2, [x29, #48]"
                "ldp x3, x4, [x29, #40]"
                "ldr x5, [x29, #32]"
                "add x6, x29, #72"
                "str w7, [x29, #124]")])
    (check-true (has-line? asm text) (format "~a\n~a" text asm))))

(test-case "the offset follows the save area: a larger save list moves the slots"
  (define (src saves)
    (fn-source "" (format "  .save ~a" saves) "  .frame" "  .local a, 8"
               "  str x0, [local.a]" (format "  .restore ~a" saves) "  ret"))
  (define-values (c0 m0 a0) (run-cli (src "x29, x30")))
  (define-values (c1 m1 a1) (run-cli (src "x29, x30, x19, x20, x21, x22")))
  (check-equal? (list c0 c1) '(0 0) (string-append m0 m1))
  (check-true (has-line? a0 "str x0, [x29, #16]") (format "~a" a0))
  (check-true (has-line? a1 "str x0, [x29, #48]") (format "~a" a1)))

(test-case ".frame N keeps its meaning: the anonymous area follows the named slots"
  (define-values (code msgs asm)
    (run-cli (fn-source "" "  .save x29, x30" "  .frame 32" "  .local a, 8"
                        "  str x0, [local.a]" "  str x1, [local, #0]" "  str x2, [local, #24]"
                        "  str x3, [x29, #32]"          ; 老写法: 保存区 16 + 具名槽占的 16
                        "  .restore x29, x30" "  ret")))
  (check-equal? code 0 msgs)
  (check-true (has-line? asm "stp x29, x30, [sp, #-64]!") (format "~a" asm))
  (check-true (has-line? asm "str x0, [x29, #16]") (format "~a" asm))
  (check-true (has-line? asm "str x1, [x29, #32]") (format "~a" asm))
  (check-true (has-line? asm "str x2, [x29, #56]") (format "~a" asm)))

(test-case "local slots work in a function that spills"
  (define-values (code msgs asm)
    (run-cli (fn-source "" "  .save all" "  .frame" "  .local keep, 8"
                        "  str x1, [local.keep]"
                        (rng 30 (lambda (i) (format "  add x.v~a, x0, #~a" i (add1 i))))
                        (rng 30 (lambda (i) (format "  eor x.v~a, x.v~a, x1" i i)))
                        "  ldr x.acc, [local.keep]"
                        (rng 30 (lambda (i) (format "  add x.acc, x.acc, x.v~a" i)))
                        "  mov x0, x.acc" "  .restore all" "  ret")))
  (check-equal? code 0 msgs)
  ;; .save all 且溢出: 保存区 96 字节 (x29, x30, x19-x28), 槽在 [x29, #96]
  (check-true (has-line? asm "str x1, [x29, #96]") (format "~a" asm))
  (check-true (and asm (regexp-match? #rx"sub[ \t]+sp, sp, #" asm)) "有溢出区"))

(define (check-rejected name rx . body)
  (test-case name
    (define-values (code msgs asm) (run-cli (apply fn-source "" body)))
    (check-not-equal? code 0 msgs)
    (check-true (regexp-match? rx msgs) msgs)
    (check-false (regexp-match? internal-rx msgs) msgs)))

(check-rejected "an undeclared slot is rejected" #rx"local[.]nope 没有声明"
                "  .save all" "  .frame" "  .local a, 8" "  str x0, [local.nope]" "  .restore all" "  ret")
(check-rejected "a duplicate slot is rejected" #rx"[.]local a 重复声明"
                "  .save all" "  .frame" "  .local a, 8" "  .local a, 8" "  .restore all" "  ret")
(check-rejected ".local without .frame is rejected" #rx"需要函数里有 [.]frame"
                "  .save all" "  mov x29, sp" "  .local a, 8" "  str x0, [local.a]" "  .restore all" "  ret")
(check-rejected "a bad alignment is rejected" #rx"对齐须为"
                "  .save all" "  .frame" "  .local a, 8, 3" "  .restore all" "  ret")
(check-rejected "an access past the end of the local area is rejected" #rx"越出局部区"
                "  .save all" "  .frame" "  .local a, 8" "  .local b, 8"
                "  stp x0, x1, [local.b]" "  .restore all" "  ret")
(check-rejected "the anonymous area needs .frame N" #rx"匿名区"
                "  .save all" "  .frame" "  .local a, 8" "  str x0, [local, #0]" "  .restore all" "  ret")
(check-rejected "an offset that does not encode is rejected" #rx"编码不了"
                "  .save all" "  .frame" "  .local pad, 600" "  .local a, 16"
                "  stp x0, x1, [local.a]" "  .restore all" "  ret")
(check-rejected "an unsupported instruction form is rejected" #rx"local 引用只能作"
                "  .save all" "  .frame" "  .local a, 8" "  mov x0, local.a" "  .restore all" "  ret")
(check-rejected "a local reference before the frame is set up is rejected" #rx"local 引用处没有建帧"
                "  str x0, [local.a]" "  .save all" "  .frame" "  .local a, 8" "  .restore all" "  ret")
(check-rejected "a pre-indexed access through a local slot is rejected" #rx"不带写回"
                "  .save all" "  .frame" "  .local a, 16" "  str x0, [local.a, #8]!" "  .restore all" "  ret")

(test-case "frame=raw cannot use local slots"
  (define-values (code msgs asm)
    (run-cli (fn-source " frame=raw" "  .save all" "  .frame" "  .local a, 8"
                        "  str x0, [local.a]" "  .restore all" "  ret")))
  (check-not-equal? code 0 msgs)
  (check-true (regexp-match? #rx"frame=raw.*不能用局部槽" msgs) msgs))

(test-case "a function body with local slots cannot be inlined"
  (define src
    (lines ".text"
           ".function callee (" "  inout: x.value" ")" "entry:"
           "  .save all" "  .frame" "  .local a, 8" "  str x.value, [local.a]" "  .restore all" "  ret" ".end"
           ".function app.main export ()" "entry:"
           "  mov x20, #41" "  .inline callee (x.value=x20)" "  ret" ".end"))
  (define-values (code msgs asm) (run-cli src))
  (check-not-equal? code 0 msgs)
  ;; 用了局部槽的函数体都在 .save/.frame 之后, 内联先因 .save 拒绝 (inline.rkt check-inline-body)
  (check-true (regexp-match? #rx"不能用局部槽|内联体没有自己的帧" msgs) msgs))

(test-case "a label or symbol may still be called local_x; local.x is a slot"
  (define-values (code msgs asm)
    (run-cli (fn-source "" "  cbz x0, local_done" "  add x0, x0, #1" "local_done:" "  ret")))
  (check-equal? code 0 msgs))

;; ---- 复审 (2026-11-17) 查出的 ----

;; 调度器在换成 x29 偏移之前运行: 两个槽的引用此刻都像 [x29, #0], 实际同址的存取不能重排
(test-case "--sched keeps a store and a load of the same slot address in order"
  (define src
    (fn-source "" "  .save x29, x30" "  .frame" "  .local a, 8" "  .local b, 8"
               "  str xzr, [local.b]"
               "  mul x9, x0, x1" "  mul x9, x9, x1" "  udiv x9, x9, x1"
               "  str x9, [local.a, #8]"            ; 与 local.b 同址
               "  ldr x2, [local.b]"
               "  mul x3, x2, x2" "  mul x3, x3, x2" "  add x0, x3, #1"
               "  .restore x29, x30" "  ret"))
  (define-values (code msgs asm) (run-cli src "--sched"))
  (check-equal? code 0 msgs)
  (define ls (ins-lines asm))
  (define store (index-of ls "str x9, [x29, #24]"))
  (define load (index-of ls "ldr x2, [x29, #24]"))
  (check-true (and store load (< store load)) (format "~a" asm)))

(check-rejected "a second frame setup below the first is rejected" #rx"又建了一次帧"
                "  .save all" "  mov x29, sp" "  sub sp, sp, #32" "  .frame" "  .local a, 8"
                "  str x1, [local.a]" "  add sp, sp, #32" "  .restore all" "  ret")
(check-rejected "local in a directive's register position is rejected" #rx"不能写在指示的寄存器位置上"
                "  .save all" "  .frame" "  .local a, 8" "  .alloca local.a" "  .restore all" "  ret")
(check-rejected "local in a .save list is rejected" #rx"不能写在指示的寄存器位置上"
                "  .save local, x30" "  .frame" "  .restore local, x30" "  ret")
(check-rejected "a z register access through a local slot is rejected" #rx"z、p 寄存器的访存不支持局部槽"
                "  .save all" "  .frame" "  .local a, 64" "  ldr z0, [local.a]" "  .restore all" "  ret")
(check-rejected "writing sp from a local slot address is rejected" #rx"local 引用只能作"
                "  .save all" "  .frame" "  .local a, 8" "  add sp, local.a, #0" "  .restore all" "  ret")

(test-case "an error about a slot reference carries file and line"
  (define-values (code msgs asm)
    (run-cli (fn-source "" "  .save all" "  .frame" "  .local a, 8" "  str x0, [local.nope]" "  .restore all" "  ret")))
  (check-true (regexp-match? #rx"in[.]asm:7: local[.]nope 没有声明" msgs) msgs))

(test-case "the address one past the end of the local area can be taken"
  (define-values (code msgs asm)
    (run-cli (fn-source "" "  .save x29, x30" "  .frame" "  .local a, 8"
                        "  add x0, local.a, #8" "  .restore x29, x30" "  ret")))
  (check-equal? code 0 msgs)
  (check-true (has-line? asm "add x0, x29, #24") (format "~a" asm)))

(test-case "only lower-case local is a slot reference; LOCAL is an ordinary label"
  (define-values (code msgs asm)
    (run-cli (fn-source "" "  cbz x0, LOCAL" "  add x0, x0, #1" "LOCAL:" "  ret")))
  (check-equal? code 0 msgs))
