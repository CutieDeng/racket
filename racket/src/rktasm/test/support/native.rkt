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
