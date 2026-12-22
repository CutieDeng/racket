#lang racket/base

;; ============================================================
;; test/support/native.rkt - 本机运行的测试共用的辅助
;; ============================================================
;;
;; 评审 3 S-8/S-10: 原先 9 个测试文件各写一份 native-macos-aarch64?、run-command、
;; call-with-temp-dir、write-text (只差报错名与临时目录前缀); 跑不了时打印 skip 后
;; (check-true #t), 记作通过, 看不出没跑 (评审 2 S-12 只改了 sve-runtime-test)。
;;
;;   (native-macos-aarch64?)          本机是 macOS/aarch64
;;   (native-linux-aarch64?)          本机是 Linux/aarch64
;;   (native-aarch64?)                上面两者之一: 汇编输出可交本机 clang 链接并运行
;;   native-asm-syntax                本机汇编器收的输出语法: macOS 'apple, 其余 'gnu
;;   native-asm-syntax-flag           同上, cli/as.rkt 的选项: "--apple" / "--gnu"
;;   (native-c-symbol name)           C 名字在汇编里的写法: Mach-O 加前缀 _, ELF 不加
;;   (native-asm-text text)           测试里手写的 Apple 写法汇编 (.s 或 C 的 __asm__ 串)
;;                                    改成本机写法; macOS 上原样返回
;;   (linux-hwcap? cap)               Linux: 内核经 auxv 报的 HWCAP/HWCAP2 里有没有 cap
;;                                    ('lse 'paca 'sve 'sve2 'sme); 不是 Linux 时 #f
;;   native-asm-arch-args             交给本机 clang 的选项: 让汇编器收 .s 里超出默认基线的指令
;;   (native-missing-caps asm-text)   asm-text 用到而本机 CPU 没有的能力 (名字的表); 空表可运行
;;   (skip-native why)                打印 "SKIP (未运行): why"; 设了 ASMP_REQUIRE_NATIVE 时算失败
;;   (run-command exe arg ...)        运行, 失败报错; 成功返回 #t
;;   (call-with-temp-dir proc)        建临时目录交给 proc, 结束后删掉
;;   (write-text path content)        写文件 (覆盖)
;;   (ensure-cli-compiled!)           以子进程运行 cli/as.rkt 之前调用: 每个测试进程
;;                                    第一次调用时用 `raco make` 编译 CLI 及其全部依赖

(require racket/file
         racket/system
         racket/runtime-path
         rackunit)

(provide native-macos-aarch64?
         native-linux-aarch64?
         native-aarch64?
         native-asm-syntax
         native-asm-syntax-flag
         native-c-symbol
         native-asm-text
         linux-hwcap?
         native-asm-arch-args
         native-missing-caps
         skip-native
         run-command
         call-with-temp-dir
         write-text
         ensure-cli-compiled!)

;; rktasm 不是 collection, `raco setup` 不编译它。以子进程运行 cli/as.rkt 时若没有
;; .zo, 每个子进程都要从源码编译整个汇编器 (单次 `--help` 约 5 s, 编译后约 0.2 s),
;; 在全新的树里会让调用几十次 CLI 的测试超时。在测试进程里用 `managed-compile-zo`
;; 只能编到测试模块尚未载入的那部分依赖 (已经 require 的模块不再经过编译管理器),
;; 所以用子进程 `raco make`。.zo 写在源码树的 compiled/ 下 (.gitignore 已忽略);
;; 每次测试运行都重新 `raco make`, 它会检查整条依赖链, 测试不会用到过期的 .zo。
(define-runtime-path cli-source "../../cli/as.rkt")
(define cli-compiled? #f)
(define (ensure-cli-compiled!)
  (unless cli-compiled?
    (unless (system* (find-system-path 'exec-file) "-l-" "raco" "make"
                     (path->string cli-source))
      (error 'ensure-cli-compiled! "raco make ~a failed" cli-source))
    (set! cli-compiled? #t)))

(define (native-macos-aarch64?)
  (and (eq? (system-type 'os) 'macosx)
       (eq? (system-type 'arch) 'aarch64)))

;; aarch64 Linux: 输出用 GNU 语法 (ELF), 符号不加前缀。原先本机用例只认 macOS/aarch64,
;; 在 aarch64 Linux 上全部跳过。
(define (native-linux-aarch64?)
  (and (eq? (system-type 'os) 'unix)
       (eq? (system-type 'arch) 'aarch64)
       (file-exists? "/proc/self/auxv")))

(define (native-aarch64?)
  (or (native-macos-aarch64?) (native-linux-aarch64?)))

(define native-asm-syntax (if (eq? (system-type 'os) 'macosx) 'apple 'gnu))
(define native-asm-syntax-flag (if (eq? (system-type 'os) 'macosx) "--apple" "--gnu"))

(define (native-c-symbol name)
  (if (eq? (system-type 'os) 'macosx) (string-append "_" name) name))

;; 测试里手写的汇编 (现成的 .s, 或 C 源码里 __asm__ 的串) 按 Mach-O 写: 符号带 _,
;; 取地址用 @PAGE/@PAGEOFF。ELF 上去掉前缀, 取地址改成 adrp sym / :lo12:sym。只认这几种
;; 位置的 _name: bl/b/.globl 的操作数、行首 (或 C 串里 \n 之后) 的标号、@PAGE/@PAGEOFF 之前。
(define (native-asm-text text)
  (cond
    [(eq? (system-type 'os) 'macosx) text]
    [else
     (let* ([t (regexp-replace* #px"\\b_([A-Za-z0-9_]+)@PAGEOFF" text ":lo12:\\1")]
            [t (regexp-replace* #px"\\b_([A-Za-z0-9_]+)@PAGE" t "\\1")]
            [t (regexp-replace* #px"((?:\\b(?:bl|b)|\\.globl)[ \t]+)_([A-Za-z0-9_]+)" t "\\1\\2")]
            [t (regexp-replace* #px"(^|\n|\\\\n)_([A-Za-z0-9_]+):" t "\\1\\2:")])
       t)]))

;; /proc/self/auxv: (类型 . 值) 对, 各 8 字节小端。AT_HWCAP = 16, AT_HWCAP2 = 26;
;; 位号取自 Linux arch/arm64/include/uapi/asm/hwcap.h。
(define hwcap-bits
  (hasheq 'lse  '(16 . 8)      ; HWCAP_ATOMICS
          'paca '(16 . 30)     ; HWCAP_PACA
          'sve  '(16 . 22)     ; HWCAP_SVE
          'sve2 '(26 . 1)      ; HWCAP2_SVE2
          'sme  '(26 . 23)))   ; HWCAP2_SME
(define (linux-hwcap? cap)
  (define at+bit (hash-ref hwcap-bits cap (lambda () (error 'linux-hwcap? "unknown capability: ~a" cap))))
  (and (native-linux-aarch64?)
       (let ([auxv (file->bytes "/proc/self/auxv")])
         (for/or ([i (in-range 0 (- (bytes-length auxv) 15) 16)])
           (and (= (integer-bytes->integer auxv #f #f i (+ i 8)) (car at+bit))
                (bitwise-bit-set? (integer-bytes->integer auxv #f #f (+ i 8) (+ i 16)) (cdr at+bit)))))))

;; Linux 的 clang 默认按 armv8-a 基线汇编, 拒 casp (lse)、xpaci (pauth) 等; macOS 的默认
;; 目标 CPU 已含这些。-Wa,-march 只作用于 .s 输入, C 驱动程序仍按默认基线编译。
(define native-asm-arch-args
  (if (eq? (system-type 'os) 'macosx) '() '("-Wa,-march=armv8.5-a+lse")))

;; 汇编器收了不等于 CPU 能执行: 测试源码里用到、要查本机能力的指令。Linux 上按 HWCAP 查;
;; macOS/aarch64 (Apple 芯片) 都有, 返回空表。
(define cap-instructions
  (list (cons #px"\\bcasp\\b" 'lse)
        (cons #px"\\b(?:xpac[id]|reta[ab])\\b" 'paca)))
(define (native-missing-caps asm-text)
  (if (native-linux-aarch64?)
      (for/list ([p (in-list cap-instructions)]
                 #:when (regexp-match? (car p) asm-text)
                 #:unless (linux-hwcap? (cdr p)))
        (format "HWCAP ~a" (cdr p)))
      '()))

(define (skip-native why)
  (printf "SKIP (未运行): ~a\n" why)
  (when (getenv "ASMP_REQUIRE_NATIVE")
    (fail (format "ASMP_REQUIRE_NATIVE 已设, 但这个本机测试跑不了: ~a" why))))

(define (run-command exe . args)
  (unless (apply system* exe args)
    (error 'run-command "command failed: ~a ~a" exe args))
  #t)

(define (call-with-temp-dir proc)
  (define dir (make-temporary-file "asmp-native-test-~a" 'directory))
  (dynamic-wind void (lambda () (proc dir)) (lambda () (delete-directory/files dir))))

(define (write-text path content)
  (call-with-output-file path #:exists 'truncate/replace
    (lambda (out) (display content out))))
