#lang racket/base
;; test/support/clang.rkt — 测试共用: 输出交 clang 汇编成目标文件, 收则 #t。
;; 评审 2 S-6/S-14: 原先 4 个测试各写一份, 找不到 clang 时 (or (not clang) …) 一律算收, -march
;; 各不相同 (armv9-a+sve2、armv9.4-a+sve2+sme2、不写)。现在找不到 clang 报错; -march 取各测试
;; 用到的扩展的并集。

(require racket/system
         racket/file
         racket/port)

(provide clang-accepts?)

(define march "-march=armv9.4-a+sve2+sme2")

(define (clang-accepts? asm #:apple? [apple? #f])
  (define clang
    (or (find-executable-path "clang")
        (error 'clang-accepts? "PATH 里没有 clang, 判定不了输出能否汇编")))
  (define dir (make-temporary-file "asmp-clang-~a" 'directory))
  (dynamic-wind
    void
    (lambda ()
      (define f (build-path dir "t.s"))
      (call-with-output-file f (lambda (o) (display asm o)))
      (parameterize ([current-error-port (open-output-nowhere)])
        (system* clang "-c" (if apple? "--target=arm64-apple-macos11" "--target=aarch64-linux-gnu") march
                 (path->string f) "-o" (path->string (build-path dir "t.o")))))
    (lambda () (delete-directory/files dir))))
