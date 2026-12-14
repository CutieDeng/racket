#lang racket

;; 命令行选项的端到端测试: 以子进程运行 cli/as.rkt (与用户的调用相同), 检查退出码与输出
;;   --no-spill   寄存器够用时照常汇编; 需要溢出时报「溢出被禁止」, 不是 Racket 内部错误
;;   --stop-after regalloc --dump interference   打印各函数的干涉图后退出 0
;;   函数入口处的标签 (有无 --merge-labels): 输出里引用的局部标签都有定义, clang 能汇编

(require rackunit
         racket/file
         racket/runtime-path
         (only-in "support/native.rkt" ensure-cli-compiled!))

(define-runtime-path rktasm-root "..")
(define racket-exe (find-system-path 'exec-file))

(define (lines . xs) (string-append (string-join (flatten xs) "\n") "\n"))
(define (rng n f) (for/list ([i (in-range n)]) (f i)))

;; 在临时目录写入 source, 以 rktasm 目录为 cwd (config/abi.rktd 按 cwd 读) 运行
;; cli/as.rkt --gnu-input --apple --allow-sp-writes args... -o out.s in.asm
;; -> (values 退出码 标准输出与标准错误的文本 out.s 的内容或 #f)
(define (run-cli source . args)
  (ensure-cli-compiled!)
  (define dir (make-temporary-file "rktasm-cli-~a" 'directory))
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

;; 两个值, 寄存器足够
(define small-source
  (lines ".text"
         ".asmp.function small abi=aapcs64 export"
         "small:"
         "  add x.t, x0, x1"
         "  eor x0, x.t, x1"
         "  ret"
         ".asmp.end_function"))

;; 30 个同时活跃的 GPR 值加 acc: 超过可分配的 GPR 数, 必须溢出 (带帧指针, 默认可溢出)
(define press-source
  (lines ".text"
         ".asmp.function press abi=aapcs64 export"
         "press:"
         "  .save all"
         "  mov x29, sp"
         (rng 30 (lambda (i) (format "  add x.v~a, x0, #~a" i (add1 i))))
         (rng 30 (lambda (i) (format "  eor x.v~a, x.v~a, x1" i i)))
         "  mov x.acc, #0"
         (rng 30 (lambda (i) (format "  add x.acc, x.acc, x.v~a" i)))
         "  mov x0, x.acc"
         "  .restore all"
         "  ret"
         ".asmp.end_function"))

(test-case "--no-spill: a function that fits in registers assembles"
  (define-values (code msgs asm) (run-cli small-source "--no-spill"))
  (check-equal? code 0 msgs)
  (check-false (regexp-match? #rx"arity mismatch|编译器错误" msgs) msgs)
  (check-true (and asm (regexp-match? #rx"(?m:^_small:)" asm)) (format "~a" asm)))

(test-case "--no-spill: a function that needs spilling stops with the allocation error"
  ;; 对照: 不带 --no-spill 时同一输入能汇编 (溢出), 说明失败只来自 --no-spill
  (define-values (code0 msgs0 asm0) (run-cli press-source))
  (check-equal? code0 0 msgs0)
  (define-values (code msgs asm) (run-cli press-source "--no-spill"))
  (check-equal? code 1 msgs)
  (check-true (regexp-match? #rx"分配失败：需要溢出 [0-9]+ 个寄存器，但溢出被禁止" msgs) msgs)
  (check-false (regexp-match? #rx"arity mismatch|编译器错误" msgs) msgs))

(test-case "--stop-after regalloc --dump interference prints the graph and exits 0"
  (define-values (code msgs asm) (run-cli small-source "--stop-after" "regalloc" "--dump" "interference"))
  (check-equal? code 0 msgs)
  (check-false (regexp-match? #rx"内部错误|编译器错误" msgs) msgs)
  ;; 段首尾、函数名、GPR 图的统计与 x.t 的顶点行 (x.t 与 x1 干涉: add 定义 x.t 时 x1 仍活跃, eor 还要读)
  (for ([rx (in-list (list #rx"(?m:^;; === Interference Graph Dump ===$)"
                           #rx"(?m:^;; Function: small$)"
                           #rx"(?m:^;;   === gpr 干涉图 ===$)"
                           #rx"(?m:^;;   顶点数: [0-9]+$)"
                           #rx"(?m:^;;   边数: [0-9]+$)"
                           #rx"(?m:^;;     x[.]t: [[]度数=1[]] -> { x1 }$)"
                           #rx"(?m:^;; === End Interference ===$)"))])
    (check-true (regexp-match? rx msgs) (format "~a\n~a" rx msgs))))

;; 函数入口处 (紧跟函数名标签) 的用户标签。原先块的主标签按名字取最小, 函数名排在用户标签
;; 之前时 (a < b_loop、m < m_loop) 主标签是函数名, 引用输出成从不定义的 La$a / Lm$m,
;; clang 报 "assembler local symbol 'La$a' not defined"; 用户标签排前时 (b_loop < z) 才正常。
;; 函数里直接引用函数名 (b.ne s) 也落到未定义的 Ls$s 上。
(define entry-label-source
  (lines ".text"
         ;; 函数名排在用户标签前; 向后跳与 adr 都引用入口标签
         ".asmp.function a abi=naked export"
         "a:"
         "b_loop:"
         "  subs x0, x0, #1"
         "  b.ne b_loop"
         "  adr x2, b_loop"
         "  ret"
         ".asmp.end_function"
         ;; 用户标签排在函数名前 (对照)
         ".asmp.function z abi=naked export"
         "z:"
         "b_loop:"
         "  subs x0, x0, #1"
         "  b.ne b_loop"
         "  adr x2, b_loop"
         "  ret"
         ".asmp.end_function"
         ;; 函数名是用户标签的前缀; 入口标签被两处向后跳引用,
         ;; m_done 既被向前跳 (cbz) 又被向后跳 (b.ne) 引用
         ".asmp.function m abi=naked export"
         "m:"
         "m_loop:"
         "  cbz x0, m_done"
         "  subs x0, x0, #1"
         "  b.ne m_loop"
         "m_done:"
         "  subs x1, x1, #1"
         "  b.hi m_loop"
         "  b.ne m_done"
         "  ret"
         ".asmp.end_function"
         ;; 入口只有函数名标签, 函数内直接引用函数名
         ".asmp.function s abi=naked export"
         "s:"
         "  subs x0, x0, #1"
         "  b.ne s"
         "  adr x2, s"
         "  ret"
         ".asmp.end_function"))

;; 指令行里引用的 L 开头局部标签, 不在行首定义 (L...:) 的那些
(define (undefined-local-labels asm)
  (define defined
    (for/set ([m (in-list (regexp-match* #px"(?m:^(L[^:\\s]+):)" asm #:match-select cadr))]) m))
  (remove-duplicates
   (for*/list ([line (in-list (string-split asm "\n"))]
               #:when (regexp-match? #px"^\\s" line)
               [ref (in-list (regexp-match* #px"\\bL[A-Za-z0-9_$.]+" line))]
               #:unless (set-member? defined ref))
     ref)))

;; 用 clang 汇编 Apple 语法输出 -> (values 成功? 诊断); 没有 clang 时 (values #t "")。
;; 只汇编不链接, 所以不限主机: macOS 上用 -arch arm64, 别的主机上按 Mach-O 目标交叉汇编
;; (原先只在 macOS 上做, 别的主机上这项判定直接算过)
(define clang-target-args
  (if (eq? (system-type 'os) 'macosx) (list "-arch" "arm64") (list "--target=arm64-apple-macos11")))
(define (clang-assembles? asm)
  (define clang (find-executable-path "clang"))
  (cond
    [(not clang) (values #t "")]
    [else
     (define dir (make-temporary-file "rktasm-entry-~a" 'directory))
     (dynamic-wind
      void
      (lambda ()
        (define s (build-path dir "out.s"))
        (display-to-file asm s)
        (define msgs (open-output-string))
        (define ok?
          (parameterize ([current-output-port msgs] [current-error-port msgs])
            (apply system* clang (append clang-target-args
                                         (list "-c" (path->string s)
                                               "-o" (path->string (build-path dir "out.o")))))))
        (values ok? (get-output-string msgs)))
      (lambda () (delete-directory/files dir)))]))

(for ([merge? (in-list '(#f #t))])
  (test-case (format "labels at the function entry are defined~a"
                     (if merge? " (--merge-labels)" ""))
    (define-values (code msgs asm)
      (apply run-cli entry-label-source (if merge? '("--merge-labels") '())))
    (check-equal? code 0 msgs)
    (check-equal? (undefined-local-labels asm) '() asm)
    (define-values (ok? diag) (clang-assembles? asm))
    (check-true ok? diag)
    ;; 引用函数名本身: 两种模式都输出函数符号
    (check-true (regexp-match? #rx"b[.]ne _s\n" asm) asm)
    (check-true (regexp-match? #rx"adr x2, _s\n" asm) asm)
    ;; 合并: 入口用户标签不输出, 引用改成函数符号; 不合并: 入口用户标签作局部标签输出,
    ;; 引用指向它。两种模式都与名字顺序无关
    (for ([fn (in-list '("a" "z" "m"))]
          [label (in-list '("b_loop" "b_loop" "m_loop"))])
      (define local (format "L~a$~a" fn label))
      (define target (if merge? (format "_~a" fn) local))
      (check-equal? (string-contains? asm (format "\n~a:\n" local)) (not merge?) asm)
      (check-true (regexp-match? (regexp (format "b[.](ne|hi) ~a\n" (regexp-quote target))) asm)
                  asm))
    ;; adr 引用入口标签
    (check-true (string-contains? asm (if merge? "adr x2, _a\n" "adr x2, La$b_loop\n")) asm)
    (check-true (string-contains? asm (if merge? "adr x2, _z\n" "adr x2, Lz$b_loop\n")) asm)))
