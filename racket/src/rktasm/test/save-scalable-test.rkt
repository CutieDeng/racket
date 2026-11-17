#lang racket
(require "../driver/wiring.rkt")   ; 装配组件的接口 (docs/design-structure.md §5)

;; ============================================================
;; .save/.restore 的 z 与谓词寄存器
;; ============================================================
;; 评审 1 R3-7 (.save pn8 存成 x8) 之后查到的三处:
;;   - 只存 z/谓词时整个被丢掉 (流水线只看定长区大小)
;;   - 同时存 GPR/FPR 时 sub 之后 addvl 再按 [sp, #off] 存 GPR, 落进可伸缩区, 与谓词槽
;;     重叠, 恢复时又从定长区读
;;   - 谓词槽与 z 槽共用以 VL 计的序号, 而谓词的 mul vl 以 PL = VL/8 计, 谓词槽落进 z 槽
;; 现在可伸缩区在定长区之上 (pipeline/util/regalloc/save-load.rkt generate-save-code)。
;; 本机无 SVE, 只查输出与 clang 能否汇编。

(require "support/clang.rkt")   ; clang-accepts? (评审 2 S-6/S-14)
(require rackunit
         rackunit/text-ui
         racket/runtime-path
         racket/file)

(require (only-in "../assembler/component/assemble.rkt" assemble))   ; in-process 汇编
(define-runtime-path rktasm-root "..")

;; 汇编; 失败时返回报错文本
(define (assemble-gnu src #:abi-config [abi-config #f])
  (define dir (make-temporary-file "asmp-save-sve-~a" 'directory))
  (dynamic-wind
    void
    (lambda ()
      (define in-path (build-path dir "in.asm"))
      (define out-path (build-path dir "out.S"))
      (call-with-output-file in-path #:exists 'truncate/replace
        (lambda (o) (display src o)))
      (define err (open-output-string))
      (define code
        (parameterize ([current-directory rktasm-root]
                       [current-error-port err])
          (with-handlers ([exn:fail? (lambda (e) (display (exn-message e) err) 1)])
            (assemble (path->string in-path) #:input-syntax 'gnu #:output (path->string out-path)
                      #:abi-config abi-config))))
      (if (zero? code)
          (file->string out-path)
          (list 'error (get-output-string err))))
    (lambda () (delete-directory/files dir))))

(define (lines asm)
  (for/list ([l (in-list (string-split asm "\n"))]
             #:when (regexp-match? #px"^\\s+[a-z]" l))
    (string-downcase (string-trim l))))

(define (function . body)
  (string-append ".extern ext\n.asmp.function f export\n" (string-join body "\n") "\n  ret\n.asmp.end_function\n"))

(define save-scalable-tests
  (test-suite
   ".save/.restore 的 z 与谓词"

   (test-case "只存谓词: 按 PL 存在 addvl 预留的区里 (pn8 即 p8)"
     (for ([r '("p8" "pn8")])
       (define asm (assemble-gnu (function (format "  .save ~a" r) "  ptrue p8.b" (format "  .restore ~a" r))))
       (check-equal? (lines asm)
                     '("addvl sp, sp, #-1" "str p8, [sp, #0, mul vl]" "ptrue p8.b"
                       "ldr p8, [sp, #0, mul vl]" "addvl sp, sp, #1" "ret")
                     r)))

   (test-case "与 GPR 同存: 可伸缩区在定长区之上, 先 addvl 再 sub, 恢复反序"
     (define asm (assemble-gnu (function "  .save x19, p8" "  ptrue p8.b" "  mov x19, #1" "  .restore x19, p8")))
     (check-equal? (lines asm)
                   '("addvl sp, sp, #-1" "str p8, [sp, #0, mul vl]" "sub sp, sp, #16" "str x19, [sp, #0]"
                     "ptrue p8.b" "mov x19, #1"
                     "ldr x19, [sp, #0]" "add sp, sp, #16" "ldr p8, [sp, #0, mul vl]" "addvl sp, sp, #1" "ret")))

   (test-case "z 槽以 VL 计, 谓词槽以 PL 计排在 z 槽之后; .frame 的 x29 是定长区底"
     (define asm (assemble-gnu (function "  .save x29, x30, x19, z8, z9, p4, p5" "  .frame"
                                         "  ptrue p4.b" "  ptrue p5.s" "  mov x19, #2" "  add z8.d, z8.d, z9.d"
                                         "  .restore x29, x30, x19, z8, z9, p4, p5")))
     (define ls (lines asm))
     (check-equal? (take ls 8)
                   '("addvl sp, sp, #-3" "str z8, [sp, #0, mul vl]" "str z9, [sp, #1, mul vl]"
                     "str p4, [sp, #16, mul vl]" "str p5, [sp, #17, mul vl]"
                     "stp x29, x30, [sp, #-32]!" "str x19, [sp, #16]" "add x29, sp, #0"))
     (check-equal? (take-right ls 8)
                   '("ldr x19, [sp, #16]" "ldp x29, x30, [sp], #32"
                     "ldr p5, [sp, #17, mul vl]" "ldr p4, [sp, #16, mul vl]"
                     "ldr z9, [sp, #1, mul vl]" "ldr z8, [sp, #0, mul vl]" "addvl sp, sp, #3" "ret"))
     (check-true (clang-accepts? asm)))

   ;; .frame 在保存之后建立帧 (add x29, sp, #0), 与 mov fp, sp 一样能放按 x29 寻址的溢出区;
   ;; 原先只认 mov fp, sp, 要溢出 z/谓词时报 "须先建立帧"。lan-150 (SVE, VL 128/256) 上
   ;; 跑过同样的写法, 结果与保存的寄存器都对
   (test-case ".frame 之后可以溢出 z: 溢出区在帧的最上面, 可伸缩保存区在它之下"
     (define asm (assemble-gnu
                  (string-append
                   ".asmp.function f export\n  .save x29, x30, x19, z8, z9, z10, z11, z12, z13, z14, z15, p4\n  .frame\n  ptrue p.all.d\n  mov x.p, x0\n"
                   (string-append* (for/list ([i 40]) (format "  ld1d {z.v~a.d}, p.all/z, [x.p]\n  incb x.p\n" i)))
                   "  mov z.s.d, z.v0.d\n"
                   (string-append* (for/list ([i (in-range 1 40)]) (format "  add z.s.d, z.s.d, z.v~a.d\n" i)))
                   "  st1d {z.s.d}, p.all, [x1]\n  .restore x29, x30, x19, z8, z9, z10, z11, z12, z13, z14, z15, p4\n  ret\n.asmp.end_function\n")))
     (check-pred string? asm)
     (define ls (lines asm))
     (define (at prefix) (index-where ls (lambda (l) (string-prefix? l prefix))))
     ;; 溢出区在帧的最上面 (docs/frame-ir-design.md 4.2): 第一条 addvl 是溢出区, 第二条是可伸缩保存区,
     ;; 都在 .frame 之前; 建帧之后没有再调整 sp。槽的地址先算进一个 GPR (x29 加定长的保存区,
     ;; 再 addvl 越过可伸缩保存区), 再按 [xT, #j, mul vl] 存取。
     ;; 40 个 z 值用到 z9-z15, 它们的低 64 位是 callee-saved 的 d9-d15, 显式列表要列上 (评审 2
     ;; U-4: 覆盖不了分配结果就报错)
     (define frame-at (at "add x29, sp, #0"))
     (check-equal? (length (filter (lambda (l) (string-prefix? l "addvl sp, sp, #-")) (take ls frame-at))) 2
                   (string-join ls "\n"))
     (check-false (string-prefix? (list-ref ls (add1 frame-at)) "addvl sp, sp, #-") (string-join ls "\n"))
     (check-true (for/or ([l ls]) (regexp-match? #px"^add x[0-9]+, x29, #[0-9]+$" l)) (string-join ls "\n"))
     (check-true (for/or ([l ls]) (regexp-match? #px"^addvl x[0-9]+, x[0-9]+, #[0-9]+$" l)) (string-join ls "\n"))
     (check-true (for/or ([l ls]) (regexp-match? #px"^str z[0-9]+, \\[x[0-9]+, #[0-9]+, mul vl\\]$" l))
                 (string-join ls "\n"))
     (check-false (for/or ([l ls]) (regexp-match? #px"\\[x29, #-[0-9]+, mul vl\\]" l)) (string-join ls "\n"))
     (check-true (clang-accepts? asm)))

   ;; 中间那条原先是 bl ext: 改写 x30 而列表没有存它 (返回地址丢了), 评审 2 R-16 之后按契约报错
   (test-case "中途的 .restore/.save 只存谓词时可以, 同时存了 GPR 时报错"
     (define ok (assemble-gnu (function "  .save p8" "  ptrue p8.b" "  .restore p8" "  nop"
                                        "  .save p8" "  ptrue p8.s" "  .restore p8")))
     (check-equal? (filter (lambda (l) (regexp-match? #rx"p8, \\[sp" l)) (lines ok))
                   '("str p8, [sp, #0, mul vl]" "ldr p8, [sp, #0, mul vl]"
                     "str p8, [sp, #0, mul vl]" "ldr p8, [sp, #0, mul vl]"))
     (define bad (assemble-gnu (function "  .save x19, p8" "  ptrue p8.b" "  .restore p8" "  nop"
                                         "  .save p8" "  ptrue p8.s" "  .restore x19, p8")))
     (check-match bad (list 'error (regexp #rx"不能恢复 z/谓词"))))

   (test-case "可伸缩保存区超过 31 个 VL: addvl 拆成几条 (立即数 [-32, 31])"
     ;; 30 个 z + 16 个谓词 = 32 个 VL; 原先还回写成 addvl sp, sp, #32, 两个汇编器都拒
     (define regs (string-join (append (for/list ([i 30]) (format "z~a" i)) (for/list ([i 16]) (format "p~a" i))) ", "))
     (define asm (assemble-gnu (function (format "  .save ~a" regs) "  mov z29.d, #1" "  pfalse p15.b"
                                         (format "  .restore ~a" regs))))
     (define adj (for/list ([l (lines asm)] #:when (regexp-match? #px"^addvl sp, sp, #" l))
                   (string->number (cadr (regexp-match #px"#(-?[0-9]+)$" l)))))
     (check-equal? adj '(-32 31 1))
     (check-true (clang-accepts? asm)))

   ;; 评审 2 S-7: 契约保整个 z8-z23 (fpr saved-width vl) 与 p4-p15 时, .save all 原先存 q9
   ;; (VL 大于 128 时 z9 的高位丢)、不存 p5 (谓词只在 save-load-config 开了 SVE 时收, 流水线
   ;; 不开); 显式列表的检查不查谓词, 列表写 v9 也算存了 z9
   (test-case "契约保整个 z 与谓词: .save all 存 z 与 p, 显式列表要写 z 与 p"
     (define abi-file (make-temporary-file "asmp-svepcs-~a.rktd"))
     (dynamic-wind
       void
       (lambda ()
         (call-with-output-file abi-file #:exists 'truncate/replace
           (lambda (o)
             (display (string-append
                       "(svepcs\n"
                       "  (gpr (num-regs 31) (banned #x70000) (preserved #x7FF80000) (args 0 1 2 3 4 5 6 7) (return 0))\n"
                       "  (fpr (num-regs 32) (banned #x0) (preserved #xFFFF00) (saved-width vl) (args 0 1 2 3 4 5 6 7) (return 0 1))\n"
                       "  (pred (num-regs 16) (banned #x0) (preserved #xFFF0) (args 0 1 2 3) (return 0 1 2 3)))\n")
                      o)))
         (define (sve-function save restore)
           (string-append ".asmp.function f abi=svepcs export\nf:\n"
                          (format "  .save ~a\n" save)
                          "  mov z9.d, z0.d\n  ptrue p5.b\n  add z0.d, p5/m, z0.d, z9.d\n"
                          (format "  .restore ~a\n" restore)
                          "  ret\n.asmp.end_function\n"))
         (define all (assemble-gnu (sve-function "all" "all") #:abi-config abi-file))
         (check-equal? (filter (lambda (l) (regexp-match? #px"^(str|ldr) [zpq]" l)) (lines all))
                       '("str z9, [sp, #0, mul vl]" "str p5, [sp, #8, mul vl]"
                         "ldr p5, [sp, #8, mul vl]" "ldr z9, [sp, #0, mul vl]"))
         (check-true (clang-accepts? all))
         (check-match (assemble-gnu (sve-function "fp, lr, v9" "fp, lr, v9") #:abi-config abi-file)
                      (list 'error (regexp #rx"改写了 callee-saved 寄存器 p5, z9, 显式 .save 列表没有包含")))
         (check-pred string? (assemble-gnu (sve-function "fp, lr, z9, p5" "fp, lr, z9, p5") #:abi-config abi-file))
         ;; 评审 3 R-13: 跨 svepcs 调用的谓词值原先按宽度 vl 查默认 64 的 saved-width, 当被改写, 溢出到
         ;; [x29, #-1, mul vl]; 被调方保住 p4-p15, 现在分到其中之一, 由 .save all 整存
         (define across (assemble-gnu (string-append ".asmp.extern g abi=svepcs\n.asmp.function f abi=svepcs export\nf:\n"
                                                     "  .save all\n  mov fp, sp\n  ptrue p.k.s\n  bl g\n"
                                                     "  mov z0.s, p.k/m, #1\n  .restore all\n  ret\n.asmp.end_function\n")
                                      #:abi-config abi-file))
         (check-pred string? across)
         (check-false (regexp-match? #rx"str p[0-9]+, \\[x29" across) across)
         (check-true (regexp-match? #rx"ptrue p([4-9]|1[0-5])[.]s" across) across)
         (check-true (clang-accepts? across)))
       (lambda () (delete-file abi-file))))))

(module+ test
  (void (run-tests save-scalable-tests)))
