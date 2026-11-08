#lang racket

;; 命令行选项的端到端测试: 以子进程运行 cli/as.rkt (与用户的调用相同), 检查退出码与输出
;;   --no-spill   寄存器够用时照常汇编; 需要溢出时报「溢出被禁止」, 不是 Racket 内部错误
;;   --stop-after regalloc --dump interference   打印各函数的干涉图后退出 0

(require rackunit
         racket/file
         racket/runtime-path)

(define-runtime-path rktasm-root "..")
(define racket-exe (find-system-path 'exec-file))

(define (lines . xs) (string-append (string-join (flatten xs) "\n") "\n"))
(define (rng n f) (for/list ([i (in-range n)]) (f i)))

;; 在临时目录写入 source, 以 rktasm 目录为 cwd (config/abi.rktd 按 cwd 读) 运行
;; cli/as.rkt --gnu-input --apple --allow-sp-writes args... -o out.s in.asm
;; -> (values 退出码 标准输出与标准错误的文本 out.s 的内容或 #f)
(define (run-cli source . args)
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
