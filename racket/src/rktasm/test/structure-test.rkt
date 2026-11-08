#lang racket/base
;; test/structure-test.rkt — 三层结构 (docs/design-structure.md) 的机器检查:
;;   模块 = util + component (+ data/、README.md); driver 只在顶层 driver/, 谁都不 require 它
;;   (入口垫片 cli/as.rkt 只转发; 结构外的文件只可 require driver/wiring.rkt); util 纯; util 只 require util; 组件之间不 require (经
;;   接口, docs/system-design.md; driver/wiring.rkt 组装系统; 每个接口都装了)。
;; docs/system-design.md §3 的四条: util 与组件不读环境变量; 组件不用 define-runtime-path 定位
;; 数据; 接口只用 define-interface 声明, current-system 只在 driver/wiring.rkt 设默认值、别处只经
;; call-with-system; 至少一个测试在同一进程里组装两个不同配置的系统 (test/system-test.rkt)。

(require rackunit racket/runtime-path racket/list racket/string racket/path racket/file)

(define-runtime-path ROOT "..")
(define MODULES '("assembler" "codegen" "encode" "grammar" "operand" "parser" "pipeline" "semantic" "syntax" "system" "tool" "x86"))
(define OUTSIDE '("benchmark" "config" "data" "docs" "example" "lib" "research" "test"))
(define ENTRY-SHIMS '("cli/as.rkt"))

(define (rkt-files dir)
  (if (directory-exists? dir)
      (for/list ([f (in-directory dir (lambda (d) (not (regexp-match? #rx"compiled$" (path->string d)))))]
                 #:when (regexp-match? #rx"[.]rkt$" (path->string f)))
        f)
      '()))
(define (rel p) (path->string (find-relative-path (simplify-path ROOT) (simplify-path p))))
(define (local-requires f)
  (define dir (let-values ([(d _n _x) (split-path f)]) d))
  (remove-duplicates
   (for/list ([s (regexp-match* #px"\"([A-Za-z0-9/._-]+\\.rkt)\"" (strip-comments (file->string f)) #:match-select cadr)]
              #:when (file-exists? (build-path dir s)))
     (rel (build-path dir s)))))
(define (layer p) (cond [(regexp-match #rx"^[a-z0-9-]+/(util|component)/" p) => cadr] [else #f]))

;; 去掉字符串字面量以外的注释 (; 到行尾); 字符串里的 ; 不算
(define (strip-comments text)
  (string-join (for/list ([l (string-split text "\n" #:trim? #f)])
                 (let loop ([i 0] [in-str? #f])
                   (cond [(>= i (string-length l)) l]
                         [(and (not in-str?) (char=? (string-ref l i) #\;)) (substring l 0 i)]
                         [(char=? (string-ref l i) #\\) (loop (+ i 2) in-str?)]
                         [(char=? (string-ref l i) #\") (loop (add1 i) (not in-str?))]
                         [else (loop (add1 i) in-str?)])))
               "\n"))

(test-case "the rktasm root holds the modules, driver/, the entry shim directory and the non-structure directories"
  (define dirs (for/list ([p (directory-list ROOT)]
                          #:when (directory-exists? (build-path ROOT p))
                          #:unless (regexp-match? #rx"^[.]|^compiled$" (path->string p)))
                 (path->string p)))
  (check-equal? (sort dirs string<?) (sort (append MODULES OUTSIDE '("cli" "driver")) string<?))
  (check-equal? (map rel (rkt-files (build-path ROOT "cli"))) ENTRY-SHIMS))

(test-case "a module holds only util/, component/, data/ (no .rkt) and README.md"
  (for ([m (in-list MODULES)])
    (for ([p (in-list (directory-list (build-path ROOT m)))]
          #:unless (regexp-match? #rx"^compiled$" (path->string p)))
      (define s (path->string p))
      (check-not-false (member s '("util" "component" "data" "README.md")) (format "~a/~a" m s)))
    (check-equal? (rkt-files (build-path ROOT m "data")) '() (format "~a/data has .rkt files" m))))

;; util -> component 与 component -> component 的 require (同一模块里的也算)
(define (module-files) (append* (for/list ([m (in-list MODULES)]) (rkt-files (build-path ROOT m)))))

(test-case "util requires no component"
  (for* ([f (in-list (module-files))] #:when (equal? (layer (rel f)) "util")
         [t (in-list (local-requires f))])
    (check-false (equal? (layer t) "component") (format "~a requires ~a (go through its interface)" (rel f) t))))

(test-case "components do not require each other (interface parameters, wired by driver/wiring.rkt)"
  (for* ([f (in-list (module-files))] #:when (equal? (layer (rel f)) "component")
         [t (in-list (local-requires f))])
    (check-false (equal? (layer t) "component") (format "~a requires ~a (go through its interface)" (rel f) t))))

(test-case "every interface declared with define-interface is assembled by driver/wiring.rkt"
  (define wiring (strip-comments (file->string (build-path ROOT "driver" "wiring.rkt"))))
  (for* ([f (in-list (module-files))] #:when (equal? (layer (rel f)) "util")
         [n (in-list (regexp-match* #px"(?m:^\\(define-interface ([A-Za-z0-9-]+))" (strip-comments (file->string f)) #:match-select cadr))])
    (check-true (regexp-match? (pregexp (string-append "'" (regexp-quote n) "\\s")) wiring)
                (format "interface ~a (~a) is not assembled by driver/wiring.rkt" n (rel f)))))

(test-case "nothing outside driver/ requires a driver, except the entry shim; the shim only forwards"
  (for* ([f (in-list (module-files))] [t (in-list (local-requires f))])
    (check-false (regexp-match? #rx"^driver/" t) (format "~a requires the driver ~a" (rel f) t)))
  (for ([s (in-list ENTRY-SHIMS)])
    (define form (parameterize ([read-accept-reader #t] [read-accept-lang #t]) (with-input-from-file (build-path ROOT s) read)))
    (define body (let ([b (cdddr form)]) (if (and (= 1 (length b)) (pair? (car b)) (eq? (caar b) '#%module-begin)) (cdar b) b)))
    (for ([e (in-list body)])
      (check-not-false (and (pair? e) (memq (car e) '(require provide module+))) (format "~a: not a forwarding form: ~s" s e)))))

;; driver/ 只被 driver/ 与 cli/ require; 结构外的文件 (test/、research/、lib/、benchmark/ 等) 也一样,
;; 只有装配接口的 driver/wiring.rkt 例外 (§5: 用到组件的测试、基准与脚本 require 它)
(test-case "no file outside driver/ and cli/ requires a driver module other than driver/wiring.rkt"
  (check-equal? (for*/list ([f (in-list (rkt-files ROOT))]
                            #:unless (regexp-match? #rx"^(driver|cli)/" (rel f))
                            [t (in-list (local-requires f))]
                            #:when (regexp-match? #rx"^driver/" t)
                            #:unless (equal? t "driver/wiring.rkt"))
                  (format "~a requires ~a" (rel f) t))
                '()))

;; util 的「纯」(docs/design-structure.md §0; 同 pi2): 可读参数、current-directory,
;; 函数内局部可变 (含写字符串端口); 不许文件系统 / 进程 / 网络 / 线程与同步 / 时钟与随机 /
;; 日志与标准输出, 不许模块级可变状态
(define UTIL-FORBIDDEN
  (pregexp (string-append
            "\\((open-input-file|open-output-file|call-with-input-file|call-with-output-file|with-input-from-file|with-output-to-file"
            "|file->[a-z-]*|display-to-file|write-to-file|display-lines-to-file|delete-file|delete-directory|make-directory[*]?|directory-list"
            "|rename-file-or-directory|copy-file|file-exists[?]|directory-exists[?]|link-exists[?]|file-size|file-or-directory-[a-z-]*|in-directory"
            "|subprocess|system[*]?|process[*]?|tcp-[a-z-]*"
            "|thread|make-channel|make-async-channel|make-semaphore|semaphore-[a-z-]*|sync|sync/timeout|kill-thread|dynamic-place"
            "|current-inexact-milliseconds|current-milliseconds|current-seconds|current-process-milliseconds|random"
            "|printf|eprintf|log-warning|log-error|log-info|log-debug|log-fatal|current-output-port|current-error-port|exit)[ )]")))
(define MUTABLE-CTORS '(box make-hash make-hasheq make-hasheqv make-weak-hash make-weak-hasheq make-vector make-channel make-semaphore make-custodian))

(define (strip-strings+comments text)
  (strip-comments (regexp-replace* #px"\"(?:[^\"\\\\]|\\\\.)*\"" text "\"\"")))

(test-case "util is pure: no IO, processes, threads, clock, output, define-runtime-path or module-level mutable state"
  (for* ([m (in-list MODULES)] [f (in-list (rkt-files (build-path ROOT m "util")))])
    (define text (strip-strings+comments (file->string f)))
    (define hit (regexp-match UTIL-FORBIDDEN text))
    (check-false hit (format "~a uses ~a" (rel f) (and hit (car hit))))
    (check-false (regexp-match? #rx"define-runtime-path" text) (format "~a loads files (define-runtime-path)" (rel f)))
    (define form (parameterize ([read-accept-reader #t] [read-accept-lang #t]) (with-input-from-file f read)))
    (define body (let ([b (cdddr form)]) (if (and (= 1 (length b)) (pair? (car b)) (eq? (caar b) '#%module-begin)) (cdar b) b)))
    (define defined (for/list ([e (in-list body)] #:when (and (pair? e) (eq? (car e) 'define) (pair? (cdr e)) (symbol? (cadr e)))) (cadr e)))
    (for ([e (in-list body)])
      (when (and (pair? e) (eq? (car e) 'define) (= (length e) 3) (symbol? (cadr e)) (pair? (caddr e)) (memq (car (caddr e)) MUTABLE-CTORS))
        (fail (format "~a: module-level mutable state ~a" (rel f) (cadr e)))))
    (for ([d (in-list defined)])
      (when (regexp-match? (pregexp (string-append "\\(set! " (regexp-quote (symbol->string d)) "[ )]")) text)
        (fail (format "~a: module-level variable ~a is set!" (rel f) d))))))

;; docs/system-design.md §3
(test-case "rule 1: util and component files do not read environment variables"
  (for ([f (in-list (module-files))] #:when (layer (rel f)))
    (check-false (regexp-match? #px"\\(getenv[ )]" (strip-strings+comments (file->string f)))
                 (format "~a reads an environment variable (read it in driver/wiring.rkt)" (rel f)))))

(test-case "rule 2: component files do not locate data with define-runtime-path"
  (for ([f (in-list (module-files))] #:when (equal? (layer (rel f)) "component"))
    (check-false (regexp-match? #px"define-runtime-path" (strip-strings+comments (file->string f)))
                 (format "~a uses define-runtime-path (data paths come from its config section)" (rel f)))))

(test-case "rule 3: interfaces only by define-interface; current-system set only by driver/wiring.rkt"
  (for ([f (in-list (module-files))])
    (define text (strip-strings+comments (file->string f)))
    (check-false (regexp-match? #px"\\(struct [A-Za-z0-9-]+-impl[ )]|-impl \\(make-parameter" text)
                 (format "~a declares an interface by hand (use define-interface)" (rel f))))
  ;; 设置 current-system: 带参数调用 (current-system v), 或 parameterize 的绑定 [current-system v]
  (define allowed '("driver/wiring.rkt" "system/util/system.rkt"))
  (check-equal? (for/list ([f (in-list (rkt-files ROOT))]
                           #:unless (member (rel f) allowed)
                           #:when (regexp-match? #px"\\(current-system\\s+[^)\\s]|\\[current-system\\s"
                                                 (strip-strings+comments (file->string f))))
                  (rel f))
                '()
                "current-system is set outside driver/wiring.rkt (use call-with-system)"))

(test-case "rule 4: a test assembles two systems with different configurations in one process"
  (check-not-false
   (for/or ([f (in-list (rkt-files (build-path ROOT "test")))])
     (define text (strip-strings+comments (file->string f)))
     (and (>= (length (regexp-match* #px"\\(make-system " text)) 2)
          (regexp-match? #px"\\(call-with-system " text)
          (rel f)))
   "no test builds two systems with make-system and runs under call-with-system"))
