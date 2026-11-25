#lang racket/base
;; test/support/clang.rkt — 测试共用: 输出交 clang 汇编成目标文件, 收则 #t。
;; 评审 2 S-6/S-14: 原先 4 个测试各写一份, 找不到 clang 时 (or (not clang) …) 一律算收, -march
;; 各不相同 (armv9-a+sve2、armv9.4-a+sve2+sme2、不写)。-march 取各测试用到的扩展的并集。
;;
;; 找不到 clang 时这项判定做不了: 走 skip-native —— 每个测试进程打印一次
;; "SKIP (未运行)", 返回 #t; 设了 ASMP_REQUIRE_NATIVE 时算失败。调用处都是
;; (check-true (clang-accepts? …))。原先是直接报错, 没有 clang 的机器上 6 个测试
;; 文件共 34 处 ERROR, 与真正的失败分不开。

(require racket/system
         racket/file
         racket/port
         "native.rkt")

(provide clang-accepts?)

;; +lse 要显式写: openEuler 的 clang 17.0.6 在 -march=armv8.1-a 及以上仍拒绝 casp
;; (instruction requires: lse), 2026-11-25 在 lan-150 上 register-class-matrix-test 因此失败。
(define march "-march=armv9.4-a+sve2+sme2+lse")

(define skip-reported? #f)
(define (clang-accepts? asm #:apple? [apple? #f])
  (define clang (find-executable-path "clang"))
  (cond
    [(not clang)
     (unless skip-reported?
       (set! skip-reported? #t)
       (skip-native "PATH 里没有 clang, 判定不了输出能否汇编 (这个进程里的 clang-accepts? 都未运行)"))
     #t]
    [else
     (define dir (make-temporary-file "asmp-clang-~a" 'directory))
     (dynamic-wind
       void
       (lambda ()
         (define f (build-path dir "t.s"))
         (call-with-output-file f (lambda (o) (display asm o)))
         (parameterize ([current-error-port (open-output-nowhere)])
           (system* clang "-c" (if apple? "--target=arm64-apple-macos11" "--target=aarch64-linux-gnu") march
                    (path->string f) "-o" (path->string (build-path dir "t.o")))))
       (lambda () (delete-directory/files dir)))]))
