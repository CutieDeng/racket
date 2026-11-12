#lang racket/base
;; test/structure-test.rkt — 三层结构 (docs/design-structure.md) 的机器检查:
;;   模块 = util + component (+ data/、README.md); driver 只在顶层 driver/, 谁都不 require 它
;;   (入口垫片 cli/as.rkt 只转发; 结构外的文件只可 require driver/wiring.rkt); util 纯; util 只 require util; 组件之间不 require (经
;;   接口, docs/system-design.md; driver/wiring.rkt 组装系统; 每个接口都装了)。
;; docs/system-design.md §3 的四条: util 与组件不读环境变量; 组件不用 define-runtime-path 定位
;; 数据; 接口只用 define-interface 声明, current-system 只在 driver/wiring.rkt 设默认值、别处只经
;; call-with-system; 至少一个测试在同一进程里组装两个不同配置的系统 (test/system-test.rkt)。

(require rackunit racket/runtime-path racket/list racket/string racket/path racket/file racket/match racket/set
         "purity-analysis.rkt")

;; 每个检查收集全部违规后一次比对 (评审 2 S-13: 原先 for 里逐个 check, 第一个违规就停了)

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
              ;; 绝对路径另由 "no module requires an absolute path" 报 (评审 3 S-5: 原先 build-path 抛错,
              ;; 两个检查以 ERROR 结束、不报违规)
              #:unless (absolute-path? s)
              #:when (file-exists? (build-path dir s)))
     (rel (build-path dir s)))))

;; 文件里 require 的绝对路径 ((file "/...") 一类)
(define (absolute-requires f)
  (for/list ([s (regexp-match* #px"\"(/[^\"]+\\.rkt)\"" (strip-comments (file->string f)) #:match-select cadr)])
    s))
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

;; 再去掉字符串字面量的内容 (正则查调用形式时, 字符串与注释里的不算)
(define (strip-strings+comments text)
  (strip-comments (regexp-replace* #px"\"(?:[^\"\\\\]|\\\\.)*\"" text "\"\"")))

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

;; define-interface 按读出的形式认, 换行写的同样查 (评审 3 S-5: 原先按一行写法的正则找, 换行写的
;; 不受检查、没装也不报)
(define (declared-interfaces forms)
  (for/list ([d (in-list forms)]
             #:when (match d
                      [(list 'define-interface (? symbol?) _ ...) #t]
                      [_ #f]))
    (symbol->string (cadr d))))

(test-case "every interface declared with define-interface is assembled by driver/wiring.rkt or driver/wiring-x86.rkt"
  (define wiring (string-append (strip-comments (file->string (build-path ROOT "driver" "wiring.rkt")))
                                (strip-comments (file->string (build-path ROOT "driver" "wiring-x86.rkt")))))
  (define declared
    (for*/list ([f (in-list (module-files))] #:when (equal? (layer (rel f)) "util")
                [n (in-list (declared-interfaces (read-module-body f)))])
      (cons n f)))
  (check-true (> (length declared) 10))
  (check-equal? (for/list ([nf (in-list declared)]
                           #:unless (regexp-match? (pregexp (string-append "'" (regexp-quote (car nf)) "\\s")) wiring))
                  (format "interface ~a (~a) is not assembled by driver/wiring.rkt or driver/wiring-x86.rkt" (car nf) (rel (cdr nf))))
                '()))

;; x86 的入口与 AArch64 的组件互不装载 (评审 1 R4-2)
(test-case "driver/wiring.rkt installs no x86 component and driver/wiring-x86.rkt only x86 ones"
  (check-equal? (for/list ([t (in-list (local-requires (build-path ROOT "driver" "wiring.rkt")))]
                           #:when (regexp-match? #rx"^x86/" t))
                  (format "driver/wiring.rkt requires ~a" t))
                '())
  (check-equal? (for/list ([t (in-list (local-requires (build-path ROOT "driver" "wiring-x86.rkt")))]
                           #:unless (regexp-match? #rx"^(x86|system)/" t))
                  (format "driver/wiring-x86.rkt requires ~a" t))
                '()))

(test-case "the interface check reads forms, not lines"
  (define (names text) (declared-interfaces (read (open-input-string (format "(~a)" text)))))
  (check-equal? (names "(define-interface a (f x))") '("a"))
  (check-equal? (names "(define-interface b\n  (f x))") '("b"))
  (check-equal? (names "(define a (f x))") '()))

(test-case "no module requires an absolute path"
  (check-equal? (for*/list ([f (in-list (module-files))] [a (in-list (absolute-requires f))])
                  (format "~a requires ~a" (rel f) a))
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

;; driver/ 只被 driver/ 与 cli/ require; 结构外的文件 (test/、research/、lib/、benchmark/ 等) 也一样,
;; 只有装配接口的 driver/wiring.rkt 与 driver/wiring-x86.rkt 例外 (§5: 用到组件的测试、基准与脚本
;; require 它)
(test-case "no file outside driver/ and cli/ requires a driver module other than the wiring"
  (check-equal? (for*/list ([f (in-list (rkt-files ROOT))]
                            #:unless (regexp-match? #rx"^(driver|cli)/" (rel f))
                            [t (in-list (local-requires f))]
                            #:when (regexp-match? #rx"^driver/" t)
                            #:unless (member t '("driver/wiring.rkt" "driver/wiring-x86.rkt")))
                  (format "~a requires ~a" (rel f) t))
                '()))

;; util 的「纯」(docs/design-structure.md §0; 同 pi2): 可读参数、current-directory,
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
    "(require racket/runtime-path) (define-runtime-path here \".\")"
    ;; 评审 3 S-3: 闭包里 set! 的状态、宏引入的可变表、经 let/内部 define 返回 make-hash、给参数赋值、
    ;; 不带端口的 write-byte/read-byte/port->string/flush-output、文件系统/custodian/future/FFI/输出
    ;; 处理器、vector-map 一类构造、编译期 IO (评审员的探测 36 条, 原先漏 32 条)
    "(define next-id! (let ([n 0]) (lambda () (set! n (add1 n)) n)))"
    "(define get (let ([c #f]) (lambda () (unless c (set! c (list 1))) c)))"
    "(define (mk) (let ([h (make-hash)]) h)) (define t (mk))"
    "(define (mk) (define h (make-hash)) h) (define t (mk))"
    "(define-syntax-rule (define-memo (f x) body) (begin (define tbl (make-hash)) (define (f x) (hash-ref! tbl x (lambda () body))))) (define-memo (sq x) (* x x))"
    "(define p (make-parameter #f)) (define (f v) (p v))"
    "(require racket/vector) (define v (vector-map add1 #(1 2)))"
    "(require racket/vector) (define v (vector-append #(1) #(2)))"
    "(define s (build-string 3 (lambda (i) #\\a)))"
    "(define s (string #\\a #\\b))"
    "(require racket/flonum) (define v (make-flvector 3))"
    "(define (f) (write-byte 65))"
    "(define (f) (read-byte))"
    "(require racket/port) (define (f) (port->string))"
    "(define (f) (flush-output))"
    "(require racket/port) (define (f in) (copy-port in (current-output-port)))"
    "(require (for-syntax racket/base)) (begin-for-syntax (displayln 1))"
    "(require (for-syntax racket/base)) (define-syntax (m stx) (with-input-from-file \"x\" read) #'1)"
    "(define (f) (current-directory \"/\"))"
    "(define (f) (parameterize ([current-output-port (current-output-port)]) (displayln 1)))"
    "(define (f) (custodian-shutdown-all (current-custodian)))"
    "(require racket/future) (define (f) (touch (future (lambda () 1))))"
    "(require ffi/unsafe) (define (f) (ffi-lib #f))"
    "(define (f) (file-or-directory-type \"x\"))"
    "(define (f) (resolve-path \"x\"))"
    "(define (f) (open-input-output-file \"x\"))"
    "(require racket/file) (define (f) (get-preference 'x))"
    "(require racket/file) (define (f) (call-with-atomic-output-file \"x\" void))"
    "(define (f) (current-command-line-arguments (vector)))"
    "(define (f) ((current-print) 1))"
    "(define (f e) ((error-display-handler) \"x\" e))"
    "(define v (vector-immutable 1)) (define w (make-vector 1)) (define (f) (vector-set! w 0 1))"
    "(define p (make-parameter (make-hash)))"
    "(require racket/promise) (define t (delay (make-hash)))"
    "(define c (make-thread-cell 0)) (define (f) (thread-cell-set! c 1))"
    "(define (f) (current-thread))"))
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
    "(define (f x) (case x [(a b c d e f g h i j k l m n o p q) 1] [else 2]))"
    ;; 评审 3 S-3 的误报 (只作 with-output-to-string thunk 的函数、apply 带端口) 与几种允许的写法
    "(require racket/port) (define (g) (displayln 1)) (define (f) (with-output-to-string g))"
    "(define s (string-append \"a\" \"b\"))"
    "(define s (format \"~a\" 1))"
    "(define (f out) (apply display (list 1 out)))"
    "(define (f out) (fprintf out \"x\"))"
    "#| (displayln 1) |# (define x 1)"
    "(define (f k #:x [x 1]) (list k x)) (define (g) (f 1))"))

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
;; 不纯 = 直接用到上面规则禁的、被 set! 的模块级变量、或引用这些的 (不动点); 接口实现的构造函数
;; (make-*-implementation, driver/wiring.rkt 调用) 与宏引入的定义除外
(define (component-pure-definitions f)
  (define es (analyze-file f))
  (define imp (impure-names es))
  (for*/list ([e (in-list es)]
              #:when (memq (entry-kind e) '(function value))
              #:when (entry-original? e)
              #:unless (for/or ([n (in-list (entry-names e))]) (set-member? imp n))
              [n (in-list (entry-names e))]
              #:unless (regexp-match? #rx"^make-.*-implementation$" (symbol->string n)))
    (format "~a: ~a" (rel f) n)))

(test-case "components hold no pure top-level definitions (they belong in util)"
  (check-equal? (append* (for*/list ([m (in-list MODULES)] [f (in-list (rkt-files (build-path ROOT m "component")))])
                           (component-pure-definitions f)))
                '()))

;; 评审 3 S-3: 闭包里的计数器、记忆化宏的表、被赋值的参数原先判为纯 ("应移到 util")
(test-case "the component check judges closure state, memo tables and assigned parameters impure"
  (define dir (make-temporary-directory "structure-comp-~a"))
  (define (pure-in body)
    (define f (build-path dir (format "c~a.rkt" (equal-hash-code body))))
    (with-output-to-file f #:exists 'truncate (lambda () (printf "#lang racket/base\n~a\n" body)))
    (component-pure-definitions f))
  (dynamic-wind
    void
    (lambda ()
      (for ([b (in-list '("(define-syntax-rule (define-memo (f x) body) (begin (define tbl (make-hash)) (define (f x) (hash-ref! tbl x (lambda () body))))) (define-memo (sq x) (* x x))"
                          "(define next-id! (let ([n 0]) (lambda () (set! n (add1 n)) n)))"
                          "(define tbl (make-hash)) (define (put! k v) (hash-set! tbl k v)) (define (get k) (hash-ref tbl k #f))"
                          "(define p (make-parameter #f)) (define (f v) (p v))"))])
        (check-equal? (pure-in b) '() b))
      ;; 纯的仍报出
      (check-equal? (length (pure-in "(define (sq x) (* x x))")) 1))
    (lambda () (delete-directory/files dir))))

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
      (check-equal? (pure-defs "(struct x-impl (f)) (define (make-x-implementation) (x-impl (lambda () 1)))") '())
      ;; 只豁免构造函数 (合并 v9.3-dev 时收紧: 原先 -implementation 结尾的纯值也放过)
      (check-equal? (pure-defs "(define x-implementation (list 1 2))") '("x-implementation")))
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
;; 评审 3 S-4: 原先只认键名含 kind、列了至少 2 个种类、带静默 else 的 case。另认: 键名不含 kind 但列了
;; 只能是寄存器种类的名字 (x w v pn; b h s d q 也是元素大小, z 与 m 是谓词的清零与合并, 单列它们的不算); 只列 1 个种类; cond 里
;; (memq k '(...))/(eq? k 'x) 的写法; 没有 else 的 case (别的种类落空成 void)
(define REGISTER-ONLY-KINDS '(x w v pn))
(define (kind-dispatch? key kinds)
  (or (kind-key? key) (ormap (lambda (k) (memq k REGISTER-ONLY-KINDS)) kinds)))
(define (cond-test-kinds test)
  (match test
    [(list (or 'memq 'memv 'member) key (list 'quote (? list? ds))) (values key ds)]
    [(list (or 'eq? 'eqv? 'equal?) key (list 'quote (? symbol? d))) (values key (list d))]
    [_ (values #f '())]))
(define (silent-kind-cases forms)
  (define (report what key kinds clauses)
    (define has-else (for/or ([c (in-list clauses)]) (eq? (car c) 'else)))
    (define silent-else (for/or ([c (in-list clauses)]) (and (eq? (car c) 'else) (not (raising? (cdr c))))))
    (if (and (pair? kinds) (kind-dispatch? key kinds) (< (length kinds) (length REGISTER-KINDS))
             (or silent-else (not has-else)))
        (list (format "~a ~s 只列了 ~a, ~a" what key kinds (if has-else "else 兜底" "没有 else")))
        '()))
  (let walk ([x forms])
    (cond
      [(and (pair? x) (eq? (car x) 'case) (list? x) (>= (length x) 3))
       (define clauses (filter pair? (cddr x)))
       (define kinds (remove-duplicates
                      (for*/list ([c (in-list clauses)] #:when (list? (car c)) [d (in-list (car c))] #:when (memq d REGISTER-KINDS)) d)))
       (append (report "case" (cadr x) kinds clauses) (append-map walk (cddr x)))]
      [(and (pair? x) (eq? (car x) 'cond) (list? x))
       (define clauses (filter pair? (cdr x)))
       (define-values (key kinds)
         (for/fold ([key #f] [kinds '()]) ([c (in-list clauses)] #:unless (eq? (car c) 'else))
           (define-values (k ds) (cond-test-kinds (car c)))
           (values (or key k) (append kinds (filter (lambda (d) (memq d REGISTER-KINDS)) ds)))))
       ;; cond 只在每个非 else 子句都按同一个键查种类时算种类表
       (define all-kind-tests?
         (for/and ([c (in-list clauses)] #:unless (eq? (car c) 'else))
           (define-values (k ds) (cond-test-kinds (car c)))
           (and k (equal? k key) (pair? ds))))
       (append (if (and key all-kind-tests? (>= (length clauses) 2))
                   (report "cond" key (remove-duplicates kinds) clauses)
                   '())
               (append-map walk (cdr x)))]
      [(pair? x) (append (walk (car x)) (walk (cdr x)))]
      [else '()])))

(test-case "register-kind case tables list every kind or raise in else"
  ;; x86/ 的 b/w/d/q 是 x86 的寄存器视图, 不是 AArch64 的种类
  (check-equal? (for*/list ([f (in-list (module-files))]
                            #:unless (regexp-match? #rx"^x86/" (rel f))
                            [v (in-list (silent-kind-cases (read-module-body f)))])
                  (format "~a: ~a" (rel f) v))
                '()))

(test-case "the kind-table check reports a silent else and allows the others"
  (define (reported body) (silent-kind-cases (read (open-input-string (format "(~a)" body)))))
  (check-equal? (length (reported "(define (f kind) (case kind [(x w) 8] [(d) 4] [else 8]))")) 1)
  (check-equal? (length (reported "(define (f r) (case (ast-reg-kind r) [(x w) \"Rn\"] [(v) \"Vn\"] [else \"Rn\"]))")) 1)
  (check-equal? (reported "(define (f kind) (case kind [(x w) 8] [(v q d s h b z p pn) 4] [else 0]))") '())
  (check-equal? (reported "(define (f kind) (case kind [(x w) 8] [(d) 4] [else (error 'f \"bad\")]))") '())
  (check-equal? (reported "(define (f e) (case e [(b h) 1] [(s d) 4] [else #f]))") '())
  ;; 评审 3 S-4 的四种写法
  (check-equal? (length (reported "(define (f k) (case k [(x w) 8] [(v) 16] [else 0]))")) 1)
  (check-equal? (length (reported "(define (f kind) (case kind [(x) 8] [else 0]))")) 1)
  (check-equal? (length (reported "(define (f kind) (cond [(memq kind '(x w)) 8] [(eq? kind 'v) 16] [else 0]))")) 1)
  (check-equal? (length (reported "(define (f kind) (case kind [(x w) 8] [(v q) 16]))")) 1)
  (check-equal? (reported "(define (f kind) (cond [(memq kind '(x w)) 8] [else (error 'f \"bad\")]))") '())
  (check-equal? (reported "(define (f k) (cond [(memq k '(x w)) 8] [(zero? k) 1] [else 0]))") '()))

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
  (define allowed '("driver/wiring.rkt" "driver/wiring-x86.rkt" "system/util/system.rkt"))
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
