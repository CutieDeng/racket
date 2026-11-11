#lang racket/base
;; test/structure-test.rkt — 三层结构 (docs/design-structure.md) 的机器检查:
;;   模块 = util + component (+ data/、README.md); driver 只在顶层 driver/, 谁都不 require 它
;;   (入口垫片 cli/as.rkt 只转发); util 纯; util 只 require util; 组件之间不 require (经
;;   接口参数, driver/wiring.rkt 装上; 每个接口参数都装了)。

(require rackunit racket/runtime-path racket/list racket/string racket/path racket/file racket/match racket/set
         "purity-analysis.rkt")

;; 每个检查收集全部违规后一次比对 (评审 2 S-13: 原先 for 里逐个 check, 第一个违规就停了)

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

;; 模块体的顶层形式 (读取, 不展开)
(define (read-module-body f)
  (define form (parameterize ([read-accept-reader #t] [read-accept-lang #t]) (with-input-from-file f read)))
  (let ([b (cdddr form)]) (if (and (= 1 (length b)) (pair? (car b)) (eq? (caar b) '#%module-begin)) (cdar b) b)))

(test-case "the rktasm root holds the modules, driver/, the entry shim directory and the non-structure directories"
  (define dirs (for/list ([p (directory-list ROOT)]
                          #:when (directory-exists? (build-path ROOT p))
                          #:unless (regexp-match? #rx"^[.]|^compiled$" (path->string p)))
                 (path->string p)))
  (check-equal? (sort dirs string<?) (sort (append MODULES OUTSIDE '("cli" "driver")) string<?))
  (check-equal? (map rel (rkt-files (build-path ROOT "cli"))) ENTRY-SHIMS))

(test-case "a module holds only util/, component/, data/ (no .rkt) and README.md"
  (check-equal? (for*/list ([m (in-list MODULES)]
                            [p (in-list (directory-list (build-path ROOT m)))]
                            #:unless (regexp-match? #rx"^compiled$" (path->string p))
                            #:unless (member (path->string p) '("util" "component" "data" "README.md")))
                  (format "~a/~a" m p))
                '())
  (check-equal? (append* (for/list ([m (in-list MODULES)]) (map rel (rkt-files (build-path ROOT m "data"))))) '()))

;; util -> component 与 component -> component 的 require (同一模块里的也算)
(define (module-files) (append* (for/list ([m (in-list MODULES)]) (rkt-files (build-path ROOT m)))))

(test-case "util requires no component"
  (check-equal? (for*/list ([f (in-list (module-files))] #:when (equal? (layer (rel f)) "util")
                            [t (in-list (local-requires f))] #:when (equal? (layer t) "component"))
                  (format "~a requires ~a (go through its interface)" (rel f) t))
                '()))

(test-case "components do not require each other (interface parameters, wired by driver/wiring.rkt)"
  (check-equal? (for*/list ([f (in-list (module-files))] #:when (equal? (layer (rel f)) "component")
                            [t (in-list (local-requires f))] #:when (equal? (layer t) "component"))
                  (format "~a requires ~a (go through its interface)" (rel f) t))
                '()))

(test-case "every interface parameter defined in a util is installed by driver/wiring.rkt or driver/wiring-x86.rkt"
  (define wiring (string-append (strip-comments (file->string (build-path ROOT "driver" "wiring.rkt")))
                                (strip-comments (file->string (build-path ROOT "driver" "wiring-x86.rkt")))))
  (check-equal? (for*/list ([f (in-list (module-files))] #:when (equal? (layer (rel f)) "util")
                            [p (in-list (regexp-match* #px"\\(define (current-[A-Za-z0-9-]+-impl) \\(make-parameter #f\\)\\)"
                                                       (file->string f) #:match-select cadr))]
                            #:unless (regexp-match? (pregexp (string-append "\\(" (regexp-quote p) " ")) wiring))
                  (format "~a (~a) is not installed by driver/wiring.rkt or driver/wiring-x86.rkt" p (rel f)))
                '()))

;; x86 的入口与 AArch64 的组件互不装载 (评审 1 R4-2)
(test-case "driver/wiring.rkt installs no x86 component and driver/wiring-x86.rkt only x86 ones"
  (check-equal? (for/list ([t (in-list (local-requires (build-path ROOT "driver" "wiring.rkt")))]
                           #:when (regexp-match? #rx"^x86/" t))
                  (format "driver/wiring.rkt requires ~a" t))
                '())
  (check-equal? (for/list ([t (in-list (local-requires (build-path ROOT "driver" "wiring-x86.rkt")))]
                           #:unless (regexp-match? #rx"^x86/" t))
                  (format "driver/wiring-x86.rkt requires ~a" t))
                '()))

(test-case "nothing outside driver/ requires a driver, except the entry shim; the shim only forwards"
  (check-equal? (for*/list ([f (in-list (module-files))] [t (in-list (local-requires f))]
                            #:when (regexp-match? #rx"^driver/" t))
                  (format "~a requires the driver ~a" (rel f) t))
                '())
  (check-equal? (for*/list ([s (in-list ENTRY-SHIMS)]
                            [e (in-list (read-module-body (build-path ROOT s)))]
                            #:unless (and (pair? e) (memq (car e) '(require provide module+))))
                  (format "~a: not a forwarding form: ~s" s e))
                '()))

;; util 的「纯」(docs/design-structure.md §0; 同 pi2): 可读参数、current-directory、getenv,
;; 函数内局部可变 (含写字符串端口); 不许文件系统 / 进程 / 网络 / 线程与同步 / 时钟与随机 /
;; 日志与标准输入输出, 不许模块级可变状态。按完全展开后的代码判定 (test/purity-analysis.rkt;
;; 评审 2 S-3: 原先按源文本正则, 29 种违规写法漏 28 种)
(define (util-violations f)
  (for/list ([e (in-list (analyze-file f))] #:when (pair? (entry-reasons e)))
    (format "~a: ~a ~a" (rel f) (if (null? (entry-names e)) (entry-kind e) (entry-names e))
            (remove-duplicates (entry-reasons e)))))

(define (util-files)
  (for*/list ([m (in-list MODULES)] [f (in-list (rkt-files (build-path ROOT m "util")))]) f))

(test-case "util is pure (expanded code): no IO, processes, threads, clock, stdio, runtime paths or module-level state"
  (check-equal? (append-map util-violations (util-files)) '()))

;; 上面检查自身: 评审 1 R4-3 与评审 2 S-3 列的写法都要报出, 允许的写法不报
(define VIOLATING
  '("(displayln \"x\")"
    "(define t (let ([h (make-hash)]) h))"
    "(define p (make-parameter (make-hash)))"
    "(define v (vector 1 2))"
    "(define-values (a b) (values (box 1) 2))"
    "(define (f) (dynamic-require 'x 'y))"
    "(define (g x) (displayln x))"
    "(define (mk) (make-hash)) (define t (mk))"
    "(define v (for/vector ([i 3]) i))"
    "(define h (hash-copy (hash)))"
    "(struct p (x) #:mutable) (define q (p 1))"
    "(require racket/set) (define s (mutable-set))"
    "(define c 0) (define-syntax-rule (inc! v) (set! v (add1 v))) (define (bump) (inc! c))"
    "(define a 0) (define b 0) (define (f) (set!-values (a b) (values 1 2)))"
    "(define (f) (write-string \"x\"))"
    "(define (f) (apply printf '(\"x\")))"
    "(define (f xs) (for-each displayln xs))"
    "(module+ main (displayln 1))"
    "(define (f) (sleep 1))"
    "(define (f) (current-inexact-monotonic-milliseconds))"
    "(define (f) (random-seed 1))"
    "(define (f) (log-message (current-logger) 'info \"x\" #f))"
    "(define-logger foo) (define (f) (log-foo-info \"x\"))"
    "(require racket/file) (define (f) (delete-directory/files \"x\"))"
    "(require racket/system) (define (f) (system/exit-code \"x\"))"
    "(require racket/file) (define (f) (make-temporary-file))"
    "(define (f) (read-line))"
    "(define (f) (putenv \"A\" \"B\"))"
    "(define (f) (exit-handler))"
    "(define (f) (eval 1))"
    "(define (f) (printf \"x\"))"
    "(define (f [out (current-output-port)]) (display 1 out))"
    "(require racket/runtime-path) (define-runtime-path here \".\")"))
(define ALLOWED
  '("(define (f) (make-hash))"
    "(define (g x out) (displayln x out))"
    "(define t (for/hasheq ([i 3]) (values i i)))"
    "(define current-x-impl (make-parameter #f))"
    "(define ((h a) b) (vector a b))"
    "(require racket/port) (define (f) (with-output-to-string (lambda () (display 1) (printf \"x\"))))"
    "(define (f) (let ([o (open-output-string)]) (parameterize ([current-output-port o]) (display 1)) (get-output-string o)))"
    "(define (f) (let ([h (make-hash)]) (hash-set! h 1 2) (hash->list h)))"
    "(define (f) (getenv \"HOME\"))"
    "(define (f s) (read-line (open-input-string s)))"
    "(struct p (x) #:transparent) (define q (p 1))"
    "(define (f x) (case x [(a b c d e f g h i j k l m n o p q) 1] [else 2]))"))

(test-case "the util purity check reports the patterns of review 1 R4-3 and review 2 S-3, and allows the others"
  (define dir (make-temporary-directory "structure-probe-~a"))
  (define (violations body)
    (define f (build-path dir (format "p~a.rkt" (equal-hash-code body))))
    (with-output-to-file f #:exists 'truncate (lambda () (printf "#lang racket/base\n~a\n" body)))
    (util-violations f))
  (dynamic-wind
    void
    (lambda ()
      (check-equal? (for/list ([b (in-list VIOLATING)] #:when (null? (violations b))) b) '())
      (check-equal? (for*/list ([b (in-list ALLOWED)] [v (in-value (violations b))] #:unless (null? v)) v) '()))
    (lambda () (delete-directory/files dir))))

;; 组件只留不纯的定义 (P2b: 纯的顶层定义属于 util; 评审 2 S-5: 原先不查, 组件里留着 96 个纯定义)。
;; 不纯 = 直接用到上面规则禁的、被 set! 的模块级变量、或引用这些的 (不动点); 接口的实现实例
;; (*-implementation, 交给 driver/wiring.rkt 装) 与宏引入的定义除外
(define (component-pure-definitions f)
  (define es (analyze-file f))
  (define imp (impure-names es))
  (for*/list ([e (in-list es)]
              #:when (memq (entry-kind e) '(function value))
              #:when (entry-original? e)
              #:unless (for/or ([n (in-list (entry-names e))]) (set-member? imp n))
              [n (in-list (entry-names e))]
              #:unless (regexp-match? #rx"-implementation$" (symbol->string n)))
    (format "~a: ~a" (rel f) n)))

(test-case "components hold no pure top-level definitions (they belong in util)"
  (check-equal? (append* (for*/list ([m (in-list MODULES)] [f (in-list (rkt-files (build-path ROOT m "component")))])
                           (component-pure-definitions f)))
                '()))

(test-case "the component check reports a pure helper and keeps impure ones"
  (define dir (make-temporary-directory "structure-probe-~a"))
  (define (pure-defs body)
    (define f (build-path dir (format "c~a.rkt" (equal-hash-code body))))
    (with-output-to-file f #:exists 'truncate (lambda () (printf "#lang racket/base\n~a\n" body)))
    (map (lambda (x) (cadr (regexp-match #rx": (.*)$" x))) (component-pure-definitions f)))
  (dynamic-wind
    void
    (lambda ()
      (check-equal? (pure-defs "(define (f x) (add1 x)) (define (g) (printf \"~a\" (f 1)))") '("f"))
      (check-equal? (pure-defs "(define n 0) (define (bump) (set! n (add1 n))) (define (h) (+ n 1))") '())
      (check-equal? (pure-defs "(struct x-impl (f)) (define (f) (displayln 1)) (define x-implementation (x-impl f))") '()))
    (lambda () (delete-directory/files dir))))

;; 按寄存器种类分派的 case 不以 else 兜底 (评审 1 D 组: 十几份种类表以 else 兜底, pn 落进 GPR;
;; 评审 2 S-7: 校验的字段名表 else "Rn"、调试字节数 else 8, 没有机器检查)。种类与寄存器堆的事实
;; 在 parser/util/ast.rkt (register-kind-file、register-kind-bytes、register-file-*), 别处的种类表
;; 要么列全 11 个种类, 要么 else 报错。键是名字含 kind 的变量或调用 (kind、(ast-reg-kind r)、
;; (reg-ref-kind r) 一类); 按元素后缀 (b h s d) 分派的不算
(define REGISTER-KINDS '(x w v q d s h b z p pn))
(define (kind-key? k)
  (define (kind-name? x) (and (symbol? x) (regexp-match? #rx"kind" (symbol->string x))))
  (or (kind-name? k) (and (pair? k) (kind-name? (car k)))))
(define (raising? body)
  (and (pair? body) (pair? (car body)) (memq (caar body) '(error raise raise-argument-error raise-arguments-error))))
(define (silent-kind-cases forms)
  (let walk ([x forms])
    (cond
      [(and (pair? x) (eq? (car x) 'case) (list? x) (>= (length x) 3) (kind-key? (cadr x)))
       (define clauses (filter pair? (cddr x)))
       (define kinds (remove-duplicates
                      (for*/list ([c (in-list clauses)] #:when (list? (car c)) [d (in-list (car c))] #:when (memq d REGISTER-KINDS)) d)))
       (define silent-else (for/or ([c (in-list clauses)]) (and (eq? (car c) 'else) (not (raising? (cdr c))))))
       (append (if (and (>= (length kinds) 2) silent-else (< (length kinds) (length REGISTER-KINDS)))
                   (list (format "case ~s 只列了 ~a, else 兜底" (cadr x) kinds))
                   '())
               (append-map walk (cddr x)))]
      [(pair? x) (append (walk (car x)) (walk (cdr x)))]
      [else '()])))

(test-case "register-kind case tables list every kind or raise in else"
  (check-equal? (for*/list ([f (in-list (module-files))] [v (in-list (silent-kind-cases (read-module-body f)))])
                  (format "~a: ~a" (rel f) v))
                '()))

(test-case "the kind-table check reports a silent else and allows the others"
  (define (reported body) (silent-kind-cases (read (open-input-string (format "(~a)" body)))))
  (check-equal? (length (reported "(define (f kind) (case kind [(x w) 8] [(d) 4] [else 8]))")) 1)
  (check-equal? (length (reported "(define (f r) (case (ast-reg-kind r) [(x w) \"Rn\"] [(v) \"Vn\"] [else \"Rn\"]))")) 1)
  (check-equal? (reported "(define (f kind) (case kind [(x w) 8] [(v q d s h b z p pn) 4] [else 0]))") '())
  (check-equal? (reported "(define (f kind) (case kind [(x w) 8] [(d) 4] [else (error 'f \"bad\")]))") '())
  (check-equal? (reported "(define (f e) (case e [(b h) 1] [(s d) 4] [else #f]))") '()))

;; 模块里的 module+ test 要装配组件才能跑, 而模块不许 require driver/wiring.rkt
;; (评审 1 R4-1: 原有 6 个跑不起来); 测试放 test/
(test-case "no module+ test inside the modules (tests live in test/)"
  (check-equal? (for/list ([f (in-list (module-files))]
                           #:when (regexp-match? #px"\\(module[+*]\\s+test\\b" (strip-comments (file->string f))))
                  (format "~a has a test submodule" (rel f)))
                '()))

(test-case "components do not dynamic-require other components"
  (check-equal? (for/list ([f (in-list (module-files))]
                           #:when (equal? (layer (rel f)) "component")
                           #:when (regexp-match? #px"\\(dynamic-require[^)]*component/" (strip-comments (file->string f))))
                  (format "~a dynamic-requires a component" (rel f)))
                '()))
