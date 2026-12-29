#lang racket
(require "../driver/wiring.rkt")   ; 装配组件的接口 (docs/design-structure.md §5)

;; ============================================================
;; 重定位修饰的位置与加数: 按汇编器 (与链接器) 的实测结果
;; ============================================================
;; 数据在 test/fixtures/relocation-oracle-{elf,apple}.tsv, 每行一条输入与参考工具的判定:
;;   ELF   clang 21 (llvm-mc -filetype=obj; 不生成目标文件看不到 fixup 错误) 与 GNU as 2.42
;;         都收 <=> rktasm 校验收 (grammar/util/check.rkt relocation-positions)
;;   Apple clang 21 汇编且 Xcode ld 链接都过 <=> rktasm --apple 输出 (codegen/util/emit.rkt
;;         apple-relocation-violation)
;; 评审 2 V-6 (GOT/TLS 的 lo12 放到了全部访问宽度)、V-13 (MOV 别名继承 MOVZ 的位置)、
;; V-14 (两个汇编器都不认识的 :lo12_nc: 一类当别名收)、V-22 (字面量只认 64 位 LDR)、
;; F-4 (Apple 负加数 ld 拒)、F-8 (Apple @GOTPAGE 写进字面量 LDR/CBZ)。父提交上 ELF 195 行、
;; Apple 50 行不一致。

(require rackunit
         rackunit/text-ui
         racket/runtime-path
         "../parser/component/frontend.rkt")

(require (only-in "../assembler/component/assemble.rkt" assemble))   ; in-process 汇编
(define-runtime-path rktasm-root "..")
(define-runtime-path elf-oracle "fixtures/relocation-oracle-elf.tsv")
(define-runtime-path apple-oracle "fixtures/relocation-oracle-apple.tsv")

;; 有意与参考工具不同的 (docs/gnu-frontend-syntax.md):
;;   :pg_hi21: 是 GNU as 的写法 (clang 不收), 输出时 ADRP 的页重定位不写修饰, 两者都收
(define elf-exceptions '("adrp x0, :pg_hi21:sym"))
;;   b/bl 带 @PAGE 一类: Mach-O 的 clang 忽略修饰照收, 没有意义, rktasm 拒
(define (apple-exception? line)
  (regexp-match? #px"^bl? sym@" line))

(define (read-oracle path)
  (for/list ([l (in-list (file->lines path))]
             #:unless (or (string=? l "") (string-prefix? l "#")))
    (string-split l "\t")))

(define (validates? line)
  (define p (parse-string (string-append ".asmp.function f export\n  " line "\n  ret\n.asmp.end_function\n")
                          #:syntax 'gnu #:validate? #t))
  (zero? (parse-results-error-count p)))

(define (apple-accepts? line)
  (define dir (make-temporary-file "asmp-reloc-~a" 'directory))
  (dynamic-wind
    void
    (lambda ()
      (define in (build-path dir "in.asm"))
      (define out (build-path dir "out.s"))
      (call-with-output-file in
        (lambda (o) (fprintf o ".extern sym\n.asmp.function f export\nf:\n  ~a\n  ret\n.asmp.end_function\n" line)))
      (define err (open-output-string))
      (define code
        (parameterize ([current-directory rktasm-root] [current-error-port err] [current-output-port err])
          (with-handlers ([exn:fail? (lambda (e) 1)])
            (assemble (path->string in) #:input-syntax 'gnu #:asm-syntax 'apple
                      #:output (path->string out)))))
      (zero? code))
    (lambda () (delete-directory/files dir))))

(define (mismatches rows expected accepts?)
  (for/list ([r (in-list rows)]
             #:unless (eq? (and (expected r) #t) (and (accepts? (car r)) #t)))
    (car r)))

(define relocation-oracle-tests
  (test-suite
   "重定位修饰的位置与加数"

   (test-case "ELF: rktasm 收 <=> clang 与 GNU as 都收"
     (define rows (read-oracle elf-oracle))
     (check-true (> (length rows) 2000))
     (check-equal? (mismatches rows
                               (lambda (r) (or (member (car r) elf-exceptions)
                                               (and (equal? (cadr r) "ok") (equal? (caddr r) "ok"))))
                               (lambda (l) (and (validates? l) #t)))
                   '()))

   (test-case "Apple: rktasm --apple 收 <=> clang 汇编且 ld 链接都过"
     (define rows (read-oracle apple-oracle))
     (check-true (> (length rows) 150))
     (check-equal? (mismatches rows
                               (lambda (r) (and (not (apple-exception? (car r)))
                                                (equal? (caddr r) "ok")))
                               apple-accepts?)
                   '()))))

(module+ test
  (run-tests relocation-oracle-tests))
