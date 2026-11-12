#lang racket
(require "../driver/wiring.rkt")   ; 装配组件的接口 (docs/design-structure.md §5)

;; ============================================================
;; 参考汇编器不认识的指令写成 .inst: 判定与编码对拍 (评审 2 V-11)
;; ============================================================
;; 数据 test/fixtures/encode-oracle.tsv: syntax/data/reference-unknown.rktd 里各编码在 LLVM
;; test/MC/AArch64 语料里的全部行 (rktasm 校验通过、clang 21 或 llvm 23 收的), 每行
;;   clang 21 的判定 (known 收 / unknown 拒)、参考编码 (llvm 23.1.5 -show-encoding)、GNU as 2.47
;;   的判定 (ok / lacks 缺特性 / reject)、rktasm 应有的结果:
;;     inst    clang 21 拒, llvm 23 收且 GNU as 2.47 收或缺特性 (同验收规则): 写成 .inst 该编码
;;     text    clang 21 收: 原样输出
;;     reject  新版两者没有都收的写法 (GIC CDEOI), 或 clang 21 只拒那种写法 (ld64b x2, [x13, #0] 的 #0): 校验拒
;; 另测驱动: 输出里换成 .inst、照常输出的不动、--unknown-instructions error/text、带标号的报错。

(require rackunit
         rackunit/text-ui
         racket/runtime-path
         "../grammar/util/reference.rkt"   ; 接口的转发函数
         "../parser/component/frontend.rkt"
         (only-in "../assembler/component/assemble.rkt" assemble as-options default-as-options))

(define-runtime-path oracle "fixtures/encode-oracle.tsv")

(define rows
  (for/list ([l (file->lines oracle)] #:unless (string-prefix? l "#"))
    (string-split l "\t")))

(define (hex8 w) (string-upcase (~r w #:base 16 #:min-width 8 #:pad-string "0")))

(define (assemble-text src #:mode [mode 'inst])
  (define dir (make-temporary-file "asmp-inst-~a" 'directory))
  (dynamic-wind
    void
    (lambda ()
      (define in (build-path dir "f.asm"))
      (define out (build-path dir "f.s"))
      (call-with-output-file in (lambda (o) (display src o)))
      (define err (open-output-string))
      (define code
        (parameterize ([current-error-port err])
          (assemble (path->string in) #:output (path->string out)
                    #:options (struct-copy as-options default-as-options [unknown-instructions mode]))))
      (if (and (eqv? code 0) (file-exists? out))
          (file->string out)
          (list 'error (get-output-string err))))
    (lambda () (delete-directory/files dir))))

(define encode-oracle-tests
  (test-suite
   "参考汇编器不认识的指令写成 .inst"

   (test-case "判定与编码逐行同参考"
     (check-true (> (length rows) 400))
     (define (validates? line)
       (zero? (parse-results-error-count
               (parse-string (string-append ".asmp.function f export\n  " line "\n  ret\n.asmp.end_function\n")
                             #:syntax 'gnu #:validate? #t))))
     (define bad
       (for/list ([r (in-list rows)]
                  #:unless
                  (match r
                    [(list line _ expected _ "inst")
                     (equal? (reference-inst-word line) (cons 'ok (string->number expected 16)))]
                    [(list line _ _ _ "text") (and (validates? line) (not (reference-inst-word line)))]
                    [(list line _ _ _ "reject") (not (validates? line))]))
         (list (car r) (reference-inst-word (car r)) (list-ref r 4))))
     (check-equal? bad '()))

   (test-case "驱动: 不认识的写成 .inst, 认识的照常"
     (define out (assemble-text ".text\n.globl f\nf:\n    luti6 z0.b, { z2.b, z3.b }, z4\n    prfm ir, [x2, #800]\n    prfm pldl1keep, [x2]\n    bti r\n    bti c\n    plbi alle3\n    ret\n"))
     (check-pred string? out)
     (for ([l (list ".inst 0x4524ac40 // luti6 z0.b, { z2.b, z3.b }, z4"
                    ".inst 0xf9819058 // prfm ir, [x2, #800]"
                    "prfm pldl1keep, [x2]"
                    ".inst 0xd503241f // bti r"
                    "bti c"
                    ".inst 0xd50ea71f // plbi alle3")])
       (check-true (string-contains? out l) l)))

   (test-case "--unknown-instructions text / error"
     (define src ".text\n.globl f\nf:\n    bti r\n    ret\n")
     (check-true (regexp-match? #px"\n\\s+bti r\n" (assemble-text src #:mode 'text)))
     (check-match (assemble-text src #:mode 'error) (list 'error (regexp #rx"都不认识"))))

   (test-case "带标号的写不成 .inst: 报错"
     (check-match (assemble-text ".text\n.globl f\nf:\n    cbne x5, #31, l\nl:\n    ret\n")
                  (or (list 'error (regexp #rx"标号|不认识")) (? string?))))))

(module+ test
  (run-tests encode-oracle-tests))
