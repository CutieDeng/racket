#lang racket/base
;; test/structure-test.rkt — 三层结构 (docs/design-structure.md) 的机器检查:
;;   模块 = util + component (+ data/、README.md); driver 只在顶层 driver/, 谁都不 require 它
;;   (入口垫片 cli/as.rkt 只转发); util 纯; util 只 require util; 组件之间不 require (经
;;   接口参数, driver/wiring.rkt 装上; 每个接口参数都装了)。

(require rackunit racket/runtime-path racket/list racket/string racket/path racket/file racket/match)

(define-runtime-path ROOT "..")
(define MODULES '("codegen" "encode" "grammar" "operand" "parser" "pipeline" "semantic" "syntax" "tool" "x86"))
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

(test-case "every interface parameter defined in a util is installed by driver/wiring.rkt or driver/wiring-x86.rkt"
  (define wiring (string-append (strip-comments (file->string (build-path ROOT "driver" "wiring.rkt")))
                                (strip-comments (file->string (build-path ROOT "driver" "wiring-x86.rkt")))))
  (for* ([f (in-list (module-files))] #:when (equal? (layer (rel f)) "util")
         [p (in-list (regexp-match* #px"\\(define (current-[A-Za-z0-9-]+-impl) \\(make-parameter #f\\)\\)"
                                    (file->string f) #:match-select cadr))])
    (check-true (regexp-match? (pregexp (string-append "\\(" (regexp-quote p) " ")) wiring)
                (format "~a (~a) is not installed by driver/wiring.rkt or driver/wiring-x86.rkt" p (rel f)))))

;; x86 的入口与 AArch64 的组件互不装载 (评审 1 R4-2)
(test-case "driver/wiring.rkt installs no x86 component and driver/wiring-x86.rkt only x86 ones"
  (for ([t (in-list (local-requires (build-path ROOT "driver" "wiring.rkt")))])
    (check-false (regexp-match? #rx"^x86/" t) (format "driver/wiring.rkt requires ~a" t)))
  (for ([t (in-list (local-requires (build-path ROOT "driver" "wiring-x86.rkt")))])
    (check-true (regexp-match? #rx"^x86/" t) (format "driver/wiring-x86.rkt requires ~a" t))))

(test-case "nothing outside driver/ requires a driver, except the entry shim; the shim only forwards"
  (for* ([f (in-list (module-files))] [t (in-list (local-requires f))])
    (check-false (regexp-match? #rx"^driver/" t) (format "~a requires the driver ~a" (rel f) t)))
  (for ([s (in-list ENTRY-SHIMS)])
    (define form (parameterize ([read-accept-reader #t] [read-accept-lang #t]) (with-input-from-file (build-path ROOT s) read)))
    (define body (let ([b (cdddr form)]) (if (and (= 1 (length b)) (pair? (car b)) (eq? (caar b) '#%module-begin)) (cdar b) b)))
    (for ([e (in-list body)])
      (check-not-false (and (pair? e) (memq (car e) '(require provide module+))) (format "~a: not a forwarding form: ~s" s e)))))

;; util 的「纯」(docs/design-structure.md §0; 同 pi2): 可读参数、current-directory、getenv,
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

;; 模块里的 module+ test 要装配组件才能跑, 而模块不许 require driver/wiring.rkt
;; (评审 1 R4-1: 原有 6 个跑不起来); 测试放 test/
(test-case "no module+ test inside the modules (tests live in test/)"
  (for ([f (in-list (module-files))])
    (check-false (regexp-match? #px"\\(module[+*]\\s+test\\b" (strip-comments (file->string f)))
                 (format "~a has a test submodule" (rel f)))))

;; util 的模块体: 只有声明与定义; 值定义 (求值一次) 的右侧在 lambda 体之外不许有可变构造;
;; 不许不带端口写标准输出; 不许 dynamic-require (评审 1 R4-3: 模块体 displayln、let 包的
;; make-hash、make-parameter 的可变初值、vector、define-values + box、dynamic-require 原先都能过)
(define EAGER-MUTABLE
  '(box make-hash make-hasheq make-hasheqv make-weak-hash make-weak-hasheq make-weak-hasheqv
    make-ephemeron-hash make-ephemeron-hasheq make-ephemeron-hasheqv
    make-vector vector build-vector vector-copy list->vector make-string string-copy make-bytes bytes-copy
    mcons make-channel make-semaphore make-custodian make-thread-cell make-will-executor
    open-output-string open-output-bytes make-pipe))
(define DECLARATION-HEADS
  '(require provide struct define-syntax define-syntax-rule define-syntaxes begin-for-syntax
    module module+ module* define-struct define-for-syntax #%declare define-match-expander
    define-omap))   ; racket/omap: 展开成一组单态的纯函数
(define STDOUT-WRITERS '((display . 1) (displayln . 1) (write . 1) (writeln . 1) (print . 1)
                         (println . 1) (pretty-print . 1) (pretty-write . 1) (newline . 0)))

(define (read-module-body f)
  (define form (parameterize ([read-accept-reader #t] [read-accept-lang #t]) (with-input-from-file f read)))
  (let ([b (cdddr form)]) (if (and (= 1 (length b)) (pair? (car b)) (eq? (caar b) '#%module-begin)) (cdar b) b)))

;; e 求值时 (不进 lambda 体、quote) 调用到的可变构造
(define (eager-mutable-calls e)
  (let walk ([e e])
    (cond
      [(not (pair? e)) '()]
      [(memq (car e) '(lambda λ case-lambda quote quasiquote syntax quasisyntax)) '()]
      [(and (eq? (car e) 'define) (pair? (cdr e)) (pair? (cadr e))) '()]
      [(memq (car e) EAGER-MUTABLE) (cons (car e) (append-map walk (if (list? e) (cdr e) '())))]
      [(list? e) (append-map walk e)]
      [else (append (walk (car e)) (walk (cdr e)))])))

;; 任何位置不带端口写标准输出的调用
(define (stdout-calls e)
  (let walk ([e e])
    (cond
      [(not (pair? e)) '()]
      [(memq (car e) '(quote quasiquote syntax quasisyntax)) '()]
      [(and (list? e) (assq (car e) STDOUT-WRITERS))
       => (lambda (p) (append (if (= (length (cdr e)) (cdr p)) (list (car e)) '()) (append-map walk (cdr e))))]
      [(list? e) (append-map walk e)]
      [else (append (walk (car e)) (walk (cdr e)))])))

(define (util-body-violations f)
  (define body (read-module-body f))
  (append
   (append*
    (for/list ([e (in-list body)])
      (match e
        [(cons (? (lambda (h) (memq h DECLARATION-HEADS))) _) '()]
        [(list 'define (? symbol?) (list 'make-parameter #f)) '()]   ; 接口参数
        [(list 'define (? symbol? x) rhs)
         (define hits (eager-mutable-calls rhs))
         (if (null? hits) '() (list (format "~a: ~a holds mutable state ~a" (rel f) x hits)))]
        [(list* 'define (? pair?) _) '()]                               ; 函数定义 (含柯里化)
        [(list 'define-values xs rhs)
         (define hits (eager-mutable-calls rhs))
         (if (null? hits) '() (list (format "~a: ~a hold mutable state ~a" (rel f) xs hits)))]
        [_ (list (format "~a: module-level expression ~s" (rel f) (if (pair? e) (car e) e)))])))
   (let ([w (stdout-calls body)])
     (if (null? w) '() (list (format "~a writes to standard output ~a" (rel f) w))))
   (if (regexp-match? #px"\\(dynamic-require\\b" (strip-strings+comments (file->string f)))
       (list (format "~a uses dynamic-require" (rel f)))
       '())))

(test-case "util module bodies hold only declarations and definitions without mutable state"
  (check-equal? (append* (for*/list ([m (in-list MODULES)] [f (in-list (rkt-files (build-path ROOT m "util")))])
                           (util-body-violations f)))
                '()))

(test-case "components do not dynamic-require other components"
  (for* ([f (in-list (module-files))] #:when (equal? (layer (rel f)) "component"))
    (check-false (regexp-match? #px"\\(dynamic-require[^)]*component/" (strip-comments (file->string f)))
                 (format "~a dynamic-requires a component" (rel f)))))

;; 上面检查自身: 评审 1 R4-3 列的写法都要报出, 允许的写法不报
(test-case "the util purity check reports the patterns of review 1 R4-3"
  (define (violations body)
    (define f (make-temporary-file "structure-probe-~a.rkt"))
    (dynamic-wind
      void
      (lambda ()
        (with-output-to-file f #:exists 'truncate
          (lambda () (printf "#lang racket/base\n~a\n" body)))
        (util-body-violations f))
      (lambda () (delete-file f))))
  (for ([body (list "(displayln \"x\")"
                    "(define t (let ([h (make-hash)]) h))"
                    "(define p (make-parameter (make-hash)))"
                    "(define v (vector 1 2))"
                    "(define-values (a b) (values (box 1) 2))"
                    "(define (f) (dynamic-require 'x 'y))"
                    "(define (g x) (displayln x))")])
    (check-not-equal? (violations body) '() body))
  (for ([body (list "(define (f) (make-hash))"
                    "(define (g x out) (displayln x out))"
                    "(define t (for/hasheq ([i 3]) (values i i)))"
                    "(define current-x-impl (make-parameter #f))"
                    "(define ((h a) b) (vector a b))")])
    (check-equal? (violations body) '() body)))
