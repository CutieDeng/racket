#lang racket
(require "../driver/wiring.rkt")   ; 装配组件的接口 (docs/design-structure.md §5)

;; ============================================================
;; test/text-section-test.rkt - 代码段与 ELF 函数符号
;; ============================================================
;;
;; 评审 3 F-14: .text.hot 一类代码段里的函数原先报不支持 (更早当数据段, 报 "指令在函数定义外");
;; 现在 ELF 输出在函数前换段、函数后切回 .text, -g 时 CU 用 DW_AT_ranges 列各段。Apple 的
;; .text.* 都是 __TEXT,__text。
;; 评审 3 F-20: ELF 输出原先没有 .type/.size (函数符号是 NOTYPE、大小 0), 本函数标号写成 Lf$x
;; (进符号表); 现在写 .type f, %function、.size f, .-f, 标号写成 .Lf$x。
;;
;; 判据: clang 汇编成 ELF 目标文件后, objdump 看段与符号, llvm-dwarfdump (macOS 上 dwarfdump)
;; 校验调试信息; 本机链接运行 (macOS 跑 Apple 输出, Linux/aarch64 跑 ELF 输出)。

(require rackunit
         rackunit/text-ui
         racket/runtime-path
         racket/file
         racket/system
         racket/port
         "support/native.rkt"
         "support/clang.rkt"
         (only-in "../assembler/component/assemble.rkt" assemble as-options default-as-options))

(define-runtime-path rktasm-root "..")

;; 汇编; 成功返回输出文本, 失败返回 (list 'error 报错文本)
(define (assemble-text src #:apple? [apple? #f] #:debug? [debug? #f])
  (call-with-temp-dir
   (lambda (dir)
     (define in (build-path dir "in.s"))
     (define out (build-path dir "out.s"))
     (write-text in src)
     (define err (open-output-string))
     (define code
       (parameterize ([current-directory rktasm-root] [current-error-port err] [current-output-port err])
         (with-handlers ([exn:fail? (lambda (e) (display (exn-message e) err) 1)])
           (assemble (path->string in) #:input-syntax 'gnu #:asm-syntax (if apple? 'apple 'gnu)
                     #:output (path->string out)
                     #:options (struct-copy as-options default-as-options [emit-debug-lines? debug?])))))
     (if (zero? code) (file->string out) (list 'error (get-output-string err))))))

(define (error-of src)
  (define r (assemble-text src))
  (if (pair? r) (cadr r) (format "没有报错:\n~a" r)))

(define (tool name)
  (or (find-executable-path name)
      (error 'text-section-test "PATH 里没有 ~a" name)))

;; DWARF 转储: llvm-dwarfdump; macOS 自带的 dwarfdump 即 llvm-dwarfdump (Linux 上同名的是 libdwarf
;; 的工具, 选项不同, 不用)。没有时 #f
(define (dwarf-dumper)
  (or (find-executable-path "llvm-dwarfdump")
      (and (eq? (system-type 'os) 'macosx) (find-executable-path "dwarfdump"))))

(define (native-linux-aarch64?)
  (and (eq? (system-type 'os) 'unix) (eq? (system-type 'arch) 'aarch64)))

;; 运行, 返回标准输出 (失败报错)
(define (output-of exe . args)
  (define out (open-output-string))
  (define ok? (parameterize ([current-output-port out] [current-error-port out])
                (apply system* exe args)))
  (unless ok?
    (error 'output-of "~a ~a 失败:\n~a" exe args (get-output-string out)))
  (get-output-string out))

;; ELF 输出交 clang 汇编, 对目标文件调 (proc 目标文件路径)。没有 clang 或 objdump 时
;; 这些对目标文件的检查做不了: skip-native (打印 SKIP; 设了 ASMP_REQUIRE_NATIVE 时算失败),
;; 不调 proc
(define (call-with-elf-object asm proc)
  (cond
    [(not (and (find-executable-path "clang") (find-executable-path "objdump")))
     (skip-native "PATH 里没有 clang 或 objdump, 目标文件的段与符号检查未运行")]
    [else (call-with-elf-object* asm proc)]))
(define (call-with-elf-object* asm proc)
  (call-with-temp-dir
   (lambda (dir)
     (define s (build-path dir "t.s"))
     (define o (build-path dir "t.o"))
     (write-text s asm)
     (output-of (tool "clang") "-c" "--target=aarch64-linux-gnu" (path->string s) "-o" (path->string o))
     (proc (path->string o)))))

;; objdump -t 的函数符号: 名字 -> (list 段 大小)
(define (function-symbols obj)
  (for*/hash ([l (in-list (string-split (output-of (tool "objdump") "-t" obj) "\n"))]
              [m (in-value (regexp-match #px"^[0-9a-f]+ g\\s+F (\\S+)\\s+([0-9a-f]+) (\\S+)$" l))]
              #:when m)
    (values (list-ref m 3) (list (list-ref m 1) (string->number (list-ref m 2) 16)))))

;; objdump -t 的全部符号名
(define (symbol-names obj)
  (for*/list ([l (in-list (string-split (output-of (tool "objdump") "-t" obj) "\n"))]
              [m (in-value (regexp-match #px"^[0-9a-f]+ .* (\\S+)$" l))]
              #:when m)
    (cadr m)))

;; g 在 .text, f 在 .text.hot, h 在 .text 调 f
(define (three-functions #:size-g? [size-g? #t])
  (string-append
   ".text\n.globl g\n.type g, %function\ng:\n  mov x0, #1\n  ret\n"
   (if size-g? ".size g, .-g\n" "")
   "\n.section .text.hot,\"ax\",%progbits\n.globl f\n.type f, %function\nf:\n  mov x0, #42\n  ret\n.size f, .-f\n"
   "\n.text\n.globl h\n.type h, %function\nh:\n  stp x29, x30, [sp, #-16]!\n  bl f\n  add x0, x0, #1\n"
   "  ldp x29, x30, [sp], #16\n  ret\n.size h, .-h\n"))

(define text-section-tests
  (test-suite
   "代码段与 ELF 函数符号"

   (test-case "F-14: .text.hot 里的函数, ELF 换段输出"
     (define asm (assemble-text (three-functions)))
     (check-pred string? asm (format "~s" asm))
     (check-regexp-match #px"(?m:^\\.section \\.text\\.hot,\"ax\",%progbits\n\\.p2align 2\n\\.type f, %function\nf:$)" asm)
     (check-regexp-match #px"(?m:^\\.size f, \\.-f\n\\.text$)" asm)
     (call-with-elf-object
      asm
      (lambda (o)
        (define syms (function-symbols o))
        (check-equal? (hash-ref syms "g" #f) '(".text" 8))
        (check-equal? (hash-ref syms "f" #f) '(".text.hot" 8))
        (check-equal? (hash-ref syms "h" #f) '(".text" 20)))))

   (test-case "F-14: 标号开始的函数 (没有 .size) 在换代码段时结束"
     (define asm (assemble-text (three-functions #:size-g? #f)))
     (check-pred string? asm (format "~s" asm))
     (call-with-elf-object
      asm
      (lambda (o)
        (define syms (function-symbols o))
        (check-equal? (hash-ref syms "g" #f) '(".text" 8))
        (check-equal? (hash-ref syms "f" #f) '(".text.hot" 8)))))

   (test-case "F-14: 函数中途的数据段可以回到函数自己的代码段"
     (define asm (assemble-text (string-append
                                 ".section .text.hot,\"ax\",%progbits\n.globl f\n.type f, %function\nf:\n"
                                 "  adrp x0, t\n  ldr x0, [x0, :lo12:t]\n"
                                 ".section .rodata\nt: .quad 7\n"
                                 ".section .text.hot,\"ax\",%progbits\n  ret\n.size f, .-f\n")))
     (check-pred string? asm (format "~s" asm))
     (call-with-elf-object
      asm
      (lambda (o) (check-equal? (hash-ref (function-symbols o) "f" #f) '(".text.hot" 12)))))

   (test-case "F-14: 函数的代码不能分在两个代码段"
     ;; .asmp.function 中途换段: CFG 报
     (check-regexp-match #rx"中途换到另一个代码段"
                         (error-of ".asmp.function g export\n  mov x0, #1\n.section .text.hot,\"ax\",%progbits\n  ret\n.asmp.end_function\n"))
     ;; 标号开始的函数换段时结束, 之后的指令在函数外: 报错说明原因
     (check-regexp-match #rx"函数 g 在第 9 行换到代码段 .text.hot.* 时结束"
                         (error-of (string-append ".text\n.globl g\n.type g, %function\ng:\n  mov x0, #1\n  ret\n"
                                                  ".section .rodata\nt: .quad 1\n"
                                                  ".section .text.hot,\"ax\",%progbits\n  nop\n.size g, .-g\n"))))

   (test-case "F-14: -g 时 CU 用 DW_AT_ranges 列各代码段"
     (define dd (dwarf-dumper))
     (define (cu-ranges src)
       (define asm (assemble-text src #:debug? #t))
       (check-pred string? asm (format "~s" asm))
       (call-with-elf-object
        asm
        (lambda (o)
          (check-regexp-match #rx"No errors" (output-of dd "--verify" o))
          (define info (output-of dd "--debug-info" o))
          (define cu (car (regexp-split #rx"DW_TAG_base_type" info)))
          (cond
            [(regexp-match #px"DW_AT_ranges\\s*\\(0x[0-9a-f]+((?:\\s*\\[0x[0-9a-f]+, 0x[0-9a-f]+\\))*)\\)" cu)
             => (lambda (m)
                  (for/list ([r (in-list (regexp-match* #px"\\[0x([0-9a-f]+), 0x([0-9a-f]+)\\)" (cadr m)
                                                        #:match-select cdr))])
                    (map (lambda (x) (string->number x 16)) r)))]
            [(regexp-match? #rx"DW_AT_high_pc" cu) 'low-high]
            [else (list 'no-range cu)]))))
     (cond
       [(not dd) (skip-native "PATH 里没有 llvm-dwarfdump, 校验不了 -g 的输出")]
       [else
        ;; .text 与 .text.hot
        (check-equal? (cu-ranges (three-functions)) '((0 28) (0 8)))
        ;; 函数都在 .text.hot: 不列空的 .text (空段的 (0, 0) 与表尾记号相同)
        (check-equal? (cu-ranges ".section .text.hot,\"ax\",%progbits\n.globl f\n.type f, %function\nf:\n  mov x0, #42\n  ret\n.size f, .-f\n")
                      '((0 8)))
        ;; 只有 .text: 仍是 DW_AT_low_pc/DW_AT_high_pc
        (check-equal? (cu-ranges ".text\n.globl g\n.type g, %function\ng:\n  mov x0, #1\n  ret\n.size g, .-g\n")
                      'low-high)]))

   (test-case "F-20: ELF 函数符号带类型与大小, 本函数标号不进符号表"
     (define asm (assemble-text (string-append
                                 ".asmp.function f export\n  mov x0, #3\nloop:\n  subs x0, x0, #1\n  b.ne loop\n"
                                 "  ret\n.asmp.end_function\n")))
     (check-pred string? asm (format "~s" asm))
     (check-regexp-match #px"(?m:^\\.type f, %function$)" asm)
     (check-regexp-match #px"(?m:^\\.size f, \\.-f$)" asm)
     (check-regexp-match #px"(?m:^\\.Lf\\$loop:$)" asm)
     (call-with-elf-object
      asm
      (lambda (o)
        (check-equal? (hash-ref (function-symbols o) "f" #f) '(".text" 16))
        ;; ($x 是 AArch64 的映射符号)
        (check-false (for/or ([n (in-list (symbol-names o))]) (regexp-match? #rx"L.*[$]" n))
                     (format "~a" (symbol-names o))))))

   (test-case "Apple: .text.* 都是 __TEXT,__text"
     (define asm (assemble-text (three-functions) #:apple? #t))
     (check-pred string? asm (format "~s" asm))
     (check-false (regexp-match? #rx"[.]text[.]hot|[.]type|[.]size" asm) asm)
     (check-true (clang-accepts? asm #:apple? #t)))

   (test-case "本机链接运行: macOS 跑 Apple 输出, Linux/aarch64 跑 ELF 输出"
     (define (run asm)
       (call-with-temp-dir
        (lambda (dir)
          (define s (build-path dir "t.s"))
          (define c (build-path dir "main.c"))
          (define exe (build-path dir "t"))
          (write-text s asm)
          (write-text c "#include <stdio.h>\nlong f(void); long g(void); long h(void);\nint main(void) { printf(\"%ld %ld %ld\\n\", f(), g(), h()); return 0; }\n")
          (check-true (run-command (tool "clang") (path->string c) (path->string s) "-o" (path->string exe)))
          (check-equal? (output-of (path->string exe)) "42 1 43\n"))))
     (cond
       [(not (find-executable-path "clang")) (skip-native "PATH 里没有 clang, 链接运行未做")]
       [(native-macos-aarch64?) (run (assemble-text (three-functions) #:apple? #t))]
       [(native-linux-aarch64?) (run (assemble-text (three-functions)))]
       [else (skip-native "要 macOS/aarch64 或 Linux/aarch64")]))))

(module+ test
  (void (run-tests text-section-tests)))
