#lang racket
(require "../driver/wiring.rkt")   ; 装配组件的接口 (docs/design-structure.md §5)

;; ============================================================
;; test/example-test.rkt - example 目录编译测试
;; ============================================================
;;
;; 测试 example/*.d 和 example/*.asm 能否成功编译
;;
;; 运行: racket test/example-test.rkt

(require rackunit
         rackunit/text-ui
         racket/file
         (only-in "../assembler/component/assemble.rkt" assemble))

(define here (path-only (syntax-source #'here)))
(define repo-dir (simplify-path (build-path here "..")))
(define example-dir (simplify-path (build-path repo-dir "example")))
(define project-abi-config (simplify-path (build-path repo-dir "config" "abi.rktd")))

;; ============================================================
;; 编译函数
;; ============================================================

;; 编译文件，返回 (values success? error-msg asm-output)。走驱动 (driver/as.rkt assemble):
;; 原先在这里另拼一条流水线 (CFG、IPA、内联、run-pipeline), 少了驱动建的被调方契约表与形参槽
;; (评审 2 A3 之后按平台 ABI 保守读, 043 编译失败), 测的也不是实际的路径
(define (compile-file path)
  (define dir (make-temporary-file "asmp-example-~a" 'directory))
  (dynamic-wind
    void
    (lambda ()
      (define out (build-path dir "out.s"))
      (define err (open-output-string))
      (define code
        (with-handlers ([exn:fail? (lambda (e) (display (exn-message e) err) 1)])
          (parameterize ([current-error-port err] [current-output-port err])
            (assemble (path->string path)
                      #:input-syntax (if (regexp-match? #rx"\\.(asm|s)$" (path->string path)) 'gnu 'sexp)
                      #:output (path->string out)
                      #:abi-config project-abi-config
                      #:default-abi 'aapcs64))))
      (if (and (eqv? code 0) (file-exists? out))
          (values #t #f (file->string out))
          (values #f (get-output-string err) #f)))
    (lambda () (delete-directory/files dir))))

;; ============================================================
;; 发现 example 文件
;; ============================================================

(define (find-example-files)
  (if (directory-exists? example-dir)
      (for/list ([f (in-directory example-dir)]
                 #:when (regexp-match? #rx"\\.(d|asm)$" (path->string f)))
        f)
      '()))

;; ============================================================
;; 动态生成测试
;; ============================================================

(define (make-example-test path)
  (define name (path->string (file-name-from-path path)))
  (test-case
   (format "编译 ~a" name)
   (define-values (ok? err asm) (compile-file path))
   (check-true ok?
               (format "编译失败: ~a\n错误: ~a" name err))
   (check-true (and asm (> (string-length asm) 0))
               (format "~a 编译输出为空" name))))

(define example-tests
  (test-suite
   "example 目录编译测试"
   (for/list ([path (sort (find-example-files) path<?)])
     (make-example-test path))))

;; ============================================================
;; 运行测试
;; ============================================================

(module+ test
  (void (run-tests example-tests)))

(module+ main
  (define verbosity (make-parameter 'normal))

  (command-line
   #:program "example-test"
   #:once-each
   [("-v" "--verbose") "详细输出" (verbosity 'verbose)]
   #:args ()

   (printf "发现 ~a 个 example 文件\n\n" (length (find-example-files)))
   (void (run-tests example-tests (verbosity)))))
