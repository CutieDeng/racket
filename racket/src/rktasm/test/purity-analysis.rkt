#lang racket/base

;; ============================================================
;; test/purity-analysis.rkt - 三层结构的纯度判定: 按完全展开后的代码 (structure-test 用)
;; ============================================================
;;
;; 评审 2 S-3: 原先按源文本正则查 util 的纯度, 29 种违规写法漏 28 种 (辅助函数返回 make-hash、
;; for/vector、#:mutable 结构、宏展开出的 set!、set!-values、write-string、(apply printf ...)、
;; module+ main 的输出、sleep、单调时钟、random-seed、log-message、delete-directory/files、
;; system/exit-code、make-temporary-file、read-line、putenv、exit-handler、eval ...)。这里把模块
;; 完全展开, 按绑定 (源模块 + 名字) 判断引用的是哪个原语, 宏与改名都看得见。
;;
;; 规则 (docs/design-structure.md §0):
;;   forbidden     文件系统、进程、网络、线程与同步、时钟与随机、环境变量写、日志、eval/
;;                 dynamic-require/load、exit、标准错误
;;   stdio         不带端口读写标准输入输出 (printf、一个实参的 display、read-line ...); 写到
;;                 with-output-to-string 的 thunk 里与 parameterize current-output-port 之内的不算
;;   runtime-path  define-runtime-path (按模块位置取文件)
;;   module-set!   给本模块的顶层变量赋值 (任何位置)
;;   mutable       值定义 (求值一次) 时构造可变数据: make-hash、vector、box、for/vector、hash-copy、
;;                 mutable-set、可变结构的实例, 或调用尾位置返回这些的本模块函数; 宏引入的定义
;;                 (case 的 lifted 常量表) 不算
;;   expression    模块级表达式
;; 子模块 (module+ main ...) 按同样规则查; #lang 自动加的 configure-runtime 不查。
;;
;; analyze-file: 路径 -> (listof entry); entry = (vector 名字表 种类 理由表 引用的本模块名字表 源码定义?),
;;   种类 'function | 'value | 'syntax | 'expr | 'submodule
;; impure-names: 条目表 -> 不纯的名字集 (直接有理由的, 被 set! 的, 及引用它们的, 不动点)

(require racket/list racket/set racket/match syntax/modresolve)

(provide analyze-file impure-names entry-names entry-kind entry-reasons entry-refs entry-original?)

(define (entry-names e) (vector-ref e 0))
(define (entry-kind e) (vector-ref e 1))
(define (entry-reasons e) (vector-ref e 2))
(define (entry-refs e) (vector-ref e 3))
(define (entry-original? e) (vector-ref e 4))   ; 源码里写的 (不是宏引入的)

;; ------------------------------------------------------------
;; 参照绑定: 名字在 racket 里的绑定 -> 键 (模块名 . 源名字)
(define ref-ns (make-base-namespace))
(parameterize ([current-namespace ref-ns])
  (namespace-require 'racket)
  (namespace-require 'racket/system)
  (namespace-require 'racket/file)
  (namespace-require 'racket/pretty)
  (namespace-require 'racket/port)
  (namespace-require 'racket/vector)
  (namespace-require 'racket/flonum)
  (namespace-require 'racket/fixnum)
  (namespace-require 'racket/future)
  (namespace-require 'racket/promise)
  (namespace-require 'ffi/unsafe)
  (namespace-require ''#%paramz))

(define (binding-key id [phase 0])
  (define b (identifier-binding id phase))
  (and (list? b)
       (let ([mpi (car b)])
         ;; 源模块 + 名义名字 (关键字过程在应用位置的源名字带后缀, 名义名字不变)
         (cons (resolved-module-path-name (module-path-index-resolve mpi)) (cadddr b)))))

(define (keys-of syms)
  (for*/set ([s (in-list syms)]
             [k (in-value (parameterize ([current-namespace ref-ns])
                            (with-handlers ([exn:fail? (lambda (e) #f)])
                              (binding-key (namespace-symbol->identifier s)))))]
             #:when k)
    k))

(define FORBIDDEN-SYMS
  '(open-input-file open-output-file call-with-input-file call-with-output-file with-input-from-file with-output-to-file
    call-with-input-file* call-with-output-file* file->string file->bytes file->lines file->value file->list file->bytes-lines
    display-to-file write-to-file display-lines-to-file delete-file delete-directory delete-directory/files
    make-directory make-directory* make-parent-directory* directory-list rename-file-or-directory copy-file copy-directory/files
    file-exists? directory-exists? link-exists? file-size file-or-directory-modify-seconds file-or-directory-permissions
    file-or-directory-identity file-or-directory-stat in-directory find-files make-temporary-file make-temporary-directory
    subprocess system system* process process* system/exit-code system*/exit-code
    tcp-connect tcp-listen tcp-accept udp-open-socket
    thread make-channel make-async-channel make-semaphore semaphore-post semaphore-wait sync sync/timeout kill-thread
    dynamic-place sleep thread-wait
    current-inexact-milliseconds current-inexact-monotonic-milliseconds current-milliseconds current-seconds
    current-process-milliseconds current-gc-milliseconds random random-seed make-pseudo-random-generator
    putenv environment-variables-set! log-message eval dynamic-require namespace-require load exit exit-handler
    current-error-port eprintf
    ;; 评审 3 S-3 (6): 文件系统、custodian、future、FFI、输出处理器、线程
    file-or-directory-type resolve-path open-input-output-file call-with-atomic-output-file
    get-preference put-preferences custodian-shutdown-all make-custodian future touch ffi-lib get-ffi-obj
    current-print error-display-handler current-thread))
(define OUTPUT-SYMS   ; 名字 -> 带端口时的最少实参数 (#f: 总写当前端口)
  '((printf . #f) (display . 2) (write . 2) (print . 2) (displayln . 2) (writeln . 2) (println . 2)
    (newline . 1) (write-string . 2) (write-bytes . 2) (write-char . 2) (pretty-print . 2) (pretty-write . 2)
    (pretty-display . 2) (current-output-port . #f)
    ;; 评审 3 S-3 (5)
    (write-byte . 2) (flush-output . 1)))
(define INPUT-SYMS '((read-line . 1) (read . 1) (read-char . 1) (read-bytes . 2) (peek-char . 1) (read-string . 2)
                     (read-byte . 1) (port->string . 1) (port->bytes . 1) (port->lines . 1)))
(define MUTABLE-SYMS
  '(box make-hash make-hasheq make-hasheqv make-weak-hash make-weak-hasheq make-weak-hasheqv
    make-ephemeron-hash make-ephemeron-hasheq make-ephemeron-hasheqv hash-copy
    make-vector vector build-vector vector-copy list->vector make-string string-copy make-bytes bytes-copy
    mcons make-thread-cell open-output-string open-output-bytes make-pipe
    mutable-set mutable-seteq mutable-seteqv list->mutable-set
    ;; 评审 3 S-3 (7)
    vector-map vector-append vector-take vector-drop vector-filter vector-sort build-string string
    make-flvector flvector make-fxvector fxvector))

(define forbidden-keys (keys-of FORBIDDEN-SYMS))
(define output-table (for*/hash ([p (in-list (append OUTPUT-SYMS INPUT-SYMS))]
                                 [k (in-set (keys-of (list (car p))))])
                       (values k p)))
(define mutable-keys (keys-of MUTABLE-SYMS))
(define with-output-to-keys (keys-of '(with-output-to-string with-output-to-bytes)))
(define current-output-port-key (set-first (keys-of '(current-output-port))))
(define extend-parameterization-keys (keys-of '(extend-parameterization)))
;; apply 是宏 (关键字版), 不带关键字时展开成核心的 apply ('#%runtime)
(define apply-keys (set-add (keys-of '(apply)) (cons '#%runtime 'apply)))
(define promise-keys (keys-of '(delay lazy delay/sync delay/thread delay/idle delay/name)))
(define make-parameter-keys (keys-of '(make-parameter)))
(define make-struct-type-keys (keys-of '(make-struct-type)))
;; racket 里绑定到参数的名字: 带实参调用是赋值 (评审 3 S-3 (4): (current-directory "/"))
(define parameter-key?
  (let ([cache (make-hash)])
    (lambda (k)
      (hash-ref! cache k
                 (lambda ()
                   (parameterize ([current-namespace ref-ns])
                     (with-handlers ([exn:fail? (lambda (e) #f)])
                       (parameter? (namespace-variable-value (cdr k) #t)))))))))

(define current-phase (make-parameter 0))
(define (key-of id) (with-handlers ([exn:fail? (lambda (e) #f)]) (binding-key id (current-phase))))

;; ------------------------------------------------------------
;; 展开
(define expand-ns (make-base-namespace))

(define (expand-file path)
  (define-values (dir _n _d) (split-path (simplify-path (path->complete-path path))))
  (parameterize ([current-namespace expand-ns]
                 [current-load-relative-directory dir]
                 [read-accept-reader #t]
                 [read-accept-lang #t])
    (define stx (with-input-from-file path
                  (lambda () (port-count-lines! (current-input-port)) (read-syntax path))))
    (expand stx)))

;; ------------------------------------------------------------
;; 遍历: 收集理由. module-vars: 本模块顶层变量的标识符表
(define (walk-expr stx module-vars mutable-ctors #:eager? eager? #:output-ok? [output-ok? #f]
                   #:module-params [module-params '()])
  (define reasons '())
  (define refs '())
  (define thunk-refs '())   ; 直接作 with-output-to-string 一类 thunk 的本模块名字
  ;; 求值一次 (不在 lambda 里) 的 let 绑定的变量: lambda 里 set! 它们是闭包里的模块级状态
  ;; (评审 3 S-3 (1): (define next-id! (let ([n 0]) (lambda () (set! n (add1 n)) n))))
  (define eager-bound '())
  (define (add! r) (set! reasons (cons r reasons)))
  (define (module-var? id) (for/or ([m (in-list module-vars)]) (free-identifier=? id m)))
  (define (eager-bound? id) (for/or ([m (in-list eager-bound)]) (free-identifier=? id m)))
  (define (module-param? id) (for/or ([m (in-list module-params)]) (free-identifier=? id m)))
  (define (check-ref id ok? args-count eager?)
    (when (module-var? id) (set! refs (cons (syntax-e id) refs)))
    (define k (key-of id))
    (cond
      [(not k) (void)]
      [(set-member? forbidden-keys k) (add! (list 'forbidden (syntax-e id)))]
      ;; FFI: ffi-lib 一类展开成 ffi/unsafe 内部的过程 (get-ffi-lib), 按来源模块认 (评审 3 S-3 (6))
      [(and (path? (car k)) (regexp-match? #rx"ffi[/\\\\]unsafe" (path->string (car k))))
       (add! (list 'forbidden (syntax-e id)))]
      ;; define-runtime-path 的展开: 按模块位置取文件 (util 不许)
      [(and (path? (car k)) (regexp-match? #rx"runtime-path" (path->string (car k))))
       (add! (list 'runtime-path (syntax-e id)))]
      [(hash-ref output-table k #f)
       => (lambda (p)
            (unless ok?
              (define need (cdr p))
              (unless (and need args-count (>= args-count need))
                (add! (list 'stdio (syntax-e id))))))]
      [(and eager? (set-member? mutable-keys k)) (add! (list 'mutable (syntax-e id)))]
      [(and eager? (memq (syntax-e id) mutable-ctors) (module-var? id))
       (add! (list 'mutable (syntax-e id)))]))
  (let loop ([s stx] [ok? output-ok?] [eager? eager?])
    (define l (syntax->list s))
    (define head (and l (pair? l) (identifier? (car l)) (syntax-e (car l))))
    (cond
      [(identifier? s) (check-ref s ok? #f eager?)]
      [(not l) (void)]
      [else
       (case head
         [(quote quote-syntax #%top #%variable-reference) (void)]
         [(set!)
          (when (module-var? (cadr l)) (add! (list 'module-set! (syntax-e (cadr l)))))
          (when (and (not eager?) (eager-bound? (cadr l))) (add! (list 'captured-set! (syntax-e (cadr l)))))
          (loop (caddr l) ok? eager?)]
         [(#%app #%plain-app)
          (define f (cadr l))
          (define args (cddr l))
          (define fk (and (identifier? f) (key-of f)))
          ;; 带实参调用参数是赋值: 本模块的 (make-parameter ...) 与 racket 的参数 (评审 3 S-3 (4))
          (when (and (identifier? f) (pair? args)
                     (or (module-param? f) (and fk (not (module-var? f)) (parameter-key? fk))))
            (unless (and fk (equal? fk current-output-port-key) ok?)
              (add! (list 'parameter-set! (syntax-e f)))))
          (cond
            ;; (with-output-to-string (lambda () ...)): thunk 里写的是字符串端口; thunk 是本模块的
            ;; 函数名时记下 (只这样用的函数, 它的标准输出不算; 评审 3 S-3 误报)
            [(and fk (set-member? with-output-to-keys fk))
             (for ([a (in-list args)])
               (if (and (identifier? a) (module-var? a))
                   (set! thunk-refs (cons (syntax-e a) thunk-refs))
                   (loop a #t eager?)))]
            ;; (apply display (list 1 out)): 实参数按固定实参加 list 的长度算 (评审 3 S-3 误报)
            [(and fk (set-member? apply-keys fk) (pair? args) (identifier? (car args))
                  (list-call-length (last args)))
             (define listed (list-call-length (last args)))
             (check-ref (car args) ok? (+ (- (length args) 2) listed) eager?)
             (for ([a (in-list (cdr args))]) (loop a ok? eager?))]
            ;; (delay (lambda () body)): promise 只求值一次, body 按值定义查 (评审 3 S-3: (delay (make-hash)))
            [(and fk (set-member? promise-keys fk) eager?)
             (for ([a (in-list args)])
               (define al (syntax->list a))
               (if (and al (pair? al) (identifier? (car al)) (memq (syntax-e (car al)) '(lambda #%plain-lambda)))
                   (for ([b (in-list (cddr al))]) (loop b ok? #t))
                   (loop a ok? eager?)))]
            [else
             ;; 关键字过程直接调用时展开成核心过程, 省略的可选实参写成 unsafe-undefined: 有它时按端口
             ;; 没给算 ((port->string) 展开成 (port->string #f unsafe-undefined); 评审 3 S-3 (5))
             (define given (if (for/or ([a (in-list args)])
                                 (and (identifier? a) (eq? (syntax-e a) 'unsafe-undefined)))
                               0
                               (length args)))
             (if (identifier? f) (check-ref f ok? given eager?) (loop f ok? eager?))
             (for ([a (in-list args)]) (loop a ok? eager?))])]
         ;; parameterize ([current-output-port p]) 展开成 with-continuation-mark + extend-parameterization
         [(with-continuation-mark)
          (define redirect? (parameterizes-output? (caddr l)))
          (loop (cadr l) ok? eager?)
          (loop (caddr l) (or ok? redirect?) eager?)
          (loop (cadddr l) (or ok? redirect?) eager?)]
         [(lambda #%plain-lambda) (for ([b (in-list (cddr l))]) (loop b ok? #f))]
         [(case-lambda)
          (for* ([clause (in-list (cdr l))] [b (in-list (cdr (syntax->list clause)))]) (loop b ok? #f))]
         [(let-values letrec-values)
          (when eager?
            (for* ([binding (in-list (syntax->list (cadr l)))] [id (in-list (syntax->list (car (syntax->list binding))))])
              (set! eager-bound (cons id eager-bound))))
          (for ([binding (in-list (syntax->list (cadr l)))]) (loop (cadr (syntax->list binding)) ok? eager?))
          (for ([b (in-list (cddr l))]) (loop b ok? eager?))]
         [(if begin begin0 #%expression) (for ([x (in-list (cdr l))]) (loop x ok? eager?))]
         [else (for ([x (in-list l)]) (loop x ok? eager?))])]))
  (values (reverse reasons) (remove-duplicates refs) (remove-duplicates thunk-refs)))

;; (#%app list a ...) 或 (list a ...) 的实参数, 不是时 #f
(define (list-call-length stx)
  (define l (syntax->list stx))
  (define l* (if (and l (pair? l) (identifier? (car l)) (memq (syntax-e (car l)) '(#%app #%plain-app))) (cdr l) l))
  (and l* (pair? l*) (identifier? (car l*)) (equal? (key-of (car l*)) (key-of #'list))
       (length (cdr l*))))

(define (parameterizes-output? v)
  ;; (#%app extend-parameterization (#%app continuation-mark-set-first ...) param val ...)
  (define l (syntax->list v))
  (and l (>= (length l) 2) (identifier? (cadr l))
       (set-member? extend-parameterization-keys (key-of (cadr l)))
       (let loop ([as (if (>= (length l) 3) (cdddr l) '())])   ; (#%app extend-parameterization paramz p v ...)
         (cond
           [(or (null? as) (null? (cdr as))) #f]
           [(and (identifier? (car as)) (equal? (key-of (car as)) current-output-port-key))
            ;; 值是 (current-output-port) 时仍写标准输出 (评审 3 S-3: 原先当换了端口)
            (define v (syntax->list (cadr as)))
            (not (and v (= 2 (length v)) (identifier? (cadr v)) (equal? (key-of (cadr v)) current-output-port-key)))]
           [else (loop (cddr as))]))))

(define (function-rhs? rhs)
  (define l (syntax->list rhs))
  (and l (pair? l) (identifier? (car l)) (memq (syntax-e (car l)) '(lambda #%plain-lambda case-lambda)) #t))

;; 函数体尾位置调用的函数 (标识符)。尾位置是 let/letrec (含内部 define) 绑定的变量时按它的右侧
;; (评审 3 S-3 (3): (define (mk) (let ([h (make-hash)]) h)) 原先不认)
(define (tail-calls rhs)
  (define out '())
  (let tail ([s rhs] [in-fn? #f] [env '()])
    (define l (syntax->list s))
    (define head (and l (pair? l) (identifier? (car l)) (syntax-e (car l))))
    (cond
      [(and in-fn? (identifier? s))
       (define b (for/first ([e (in-list env)] #:when (free-identifier=? (car e) s)) (cdr e)))
       (when b (tail b #t env))]
      [else
    (case head
      [(lambda #%plain-lambda) (unless in-fn? (when (pair? (cddr l)) (tail (last l) #t env)))]
      [(case-lambda) (unless in-fn? (for ([c (in-list (cdr l))]) (tail (last (syntax->list c)) #t env)))]
      [(let-values letrec-values)
       (when in-fn?
         (define env*
           (append (for*/list ([binding (in-list (syntax->list (cadr l)))]
                               [ids (in-value (syntax->list (car (syntax->list binding))))]
                               #:when (= 1 (length ids)))
                     (cons (car ids) (cadr (syntax->list binding))))
                   env))
         (tail (last l) #t env*))]
      [(begin) (when in-fn? (tail (last l) #t env))]
      [(begin0) (when in-fn? (tail (cadr l) #t env))]
      [(if) (when in-fn? (tail (caddr l) #t env) (tail (cadddr l) #t env))]
      [(with-continuation-mark) (when in-fn? (tail (cadddr l) #t env))]
      [(#%app #%plain-app)
       (when (and in-fn? (identifier? (cadr l)))
         (set! out (cons (cadr l) out)))]
      [else (void)])]))
  out)

;; ------------------------------------------------------------
(define (analyze-module-body forms)
  (define defs
    (for/list ([f (in-list forms)])
      (define l (syntax->list f))
      (define head (and l (pair? l) (identifier? (car l)) (syntax-e (car l))))
      (case head
        [(define-values) (list 'define (syntax->list (cadr l)) (caddr l))]
        ;; 编译期代码按 phase 1 查 (评审 3 S-3 (8): 原先不查, begin-for-syntax 里的输出、宏体里读文件)
        [(define-syntaxes) (list 'syntax (list (caddr l)))]
        [(begin-for-syntax) (list 'syntax (cdr l))]
        [(#%require #%provide #%declare) (list 'decl)]
        [(module module*) (list 'submodule (cadr l) (cdddr l))]
        [else (list 'expr f)])))
  (define module-vars (append* (for/list ([d defs] #:when (eq? (car d) 'define)) (cadr d))))
  ;; 本模块用 make-parameter 定义的参数 (带实参调用是赋值)
  (define module-params
    (for*/list ([d defs] #:when (eq? (car d) 'define) #:when (= 1 (length (cadr d)))
                [r (in-value (syntax->list (caddr d)))]
                #:when (and r (>= (length r) 2) (memq (syntax-e (car r)) '(#%app #%plain-app))
                            (identifier? (cadr r)) (set-member? make-parameter-keys (or (key-of (cadr r)) '||))))
      (car (cadr d))))
  ;; 可变结构: 同一组定义里有 set-...! 时, 构造器 (第 2 个名字) 可变
  (define mutable-ctors
    (for*/list ([d defs] #:when (eq? (car d) 'define)
                [names (in-value (map syntax-e (cadr d)))]
                #:when (and (>= (length names) 2)
                            (regexp-match? #rx"^struct:" (symbol->string (car names)))
                            (ormap (lambda (n) (regexp-match? #rx"^set-.*!$" (symbol->string n))) names)))
      (cadr names)))
  ;; 返回可变值的本模块函数 (不动点)
  (define fn-tails
    (for*/list ([d defs] #:when (eq? (car d) 'define)
                #:when (and (= 1 (length (cadr d))) (function-rhs? (caddr d))))
      (cons (car (cadr d)) (tail-calls (caddr d)))))
  (define (mutable-call? id returns)
    (or (set-member? mutable-keys (or (key-of id) '||))
        (and (memq (syntax-e id) mutable-ctors) (member id module-vars free-identifier=?) #t)
        (for/or ([r (in-list returns)]) (free-identifier=? id r))))
  (define returns-mutable
    (let loop ([acc '()])
      (define next
        (for/list ([ft (in-list fn-tails)]
                   #:when (or (member (car ft) acc free-identifier=?)
                              (for/or ([c (in-list (cdr ft))]) (mutable-call? c acc))))
          (car ft)))
      (if (= (length next) (length acc)) acc (loop next))))
  (define (eager-calls rhs)   ; 求值时 (不进 lambda) 调用的标识符
    (let walk ([s rhs])
      (define l (syntax->list s))
      (define head (and l (pair? l) (identifier? (car l)) (syntax-e (car l))))
      (case head
        [(lambda #%plain-lambda case-lambda quote quote-syntax) '()]
        [(#%app #%plain-app) (append (if (identifier? (cadr l)) (list (cadr l)) '()) (append-map walk (cdr l)))]
        [else (if l (append-map walk l) '())])))
  ;; 只作 with-output-to-string 一类 thunk 的本模块函数: 它的标准输出写的是字符串端口
  (define all-thunk-refs '())
  (define all-refs '())
  (define entries
   (append*
   (for/list ([d defs])
     (match d
       [(list 'define ids rhs)
        (define fn? (function-rhs? rhs))
        (define-values (rs0 refs thunks) (walk-expr rhs module-vars mutable-ctors #:eager? (not fn?)
                                                    #:module-params module-params))
        (set! all-thunk-refs (append thunks all-thunk-refs))
        (set! all-refs (append refs all-refs))
        (define macro-introduced? (not (ormap syntax-original? ids)))
        ;; 宏引入的定义只放过结构类型 (带关键字参数的 define 提升出的 make-struct-type, 属性值里有
        ;; vector)。评审 3 S-3 (2): 原先宏引入的定义一律不查可变构造, 记忆化宏的 (make-hash) 漏报;
        ;; 注释说的 "case 的 lifted 常量表" 实际不存在 (case 用带引号的不可变表)
        (define struct-type?
          (let ([r (syntax->list rhs)])
            (and r (>= (length r) 2) (memq (syntax-e (car r)) '(#%app #%plain-app)) (identifier? (cadr r))
                 (set-member? make-struct-type-keys (or (key-of (cadr r)) '||)))))
        (define rs (cond
                     [(and macro-introduced? struct-type?) '()]
                     [fn? rs0]
                     [else (append rs0 (for/list ([c (in-list (eager-calls rhs))]
                                                  #:when (member c returns-mutable free-identifier=?))
                                         (list 'mutable (syntax-e c))))]))
        (list (vector (map syntax-e ids) (if fn? 'function 'value) rs refs (not macro-introduced?)))]
       [(list 'syntax bodies)
        (define rs (parameterize ([current-phase 1])
                     (append* (for/list ([b (in-list bodies)])
                                (define-values (r _refs _thunks) (walk-expr b '() '() #:eager? #f))
                                r))))
        (list (vector '() 'syntax (map (lambda (r) (cons 'compile-time r)) rs) '() #t))]
       [(list 'decl) '()]
       [(list 'expr f)
        (define-values (rs refs thunks) (walk-expr f module-vars mutable-ctors #:eager? #t
                                                   #:module-params module-params))
        (set! all-thunk-refs (append thunks all-thunk-refs))
        (set! all-refs (append refs all-refs))
        (list (vector '() 'expr (cons (list 'expression) rs) refs #t))]
       [(list 'submodule name body)
        #:when (eq? (syntax-e name) 'configure-runtime)   ; #lang 自动加的
        '()]
       [(list 'submodule name body)
        (define inner (analyze-module-body
                       (let ([b body])
                         (if (and (= 1 (length b)) (syntax->list (car b))
                                  (memq (syntax-e (car (syntax->list (car b)))) '(#%module-begin #%plain-module-begin)))
                             (cdr (syntax->list (car b)))
                             b))))
        (list (vector (list (syntax-e name)) 'submodule
                      (append* (map entry-reasons inner)) '() #t))]))))
  (for/list ([e (in-list entries)])
    (define names (entry-names e))
    (if (and (eq? (entry-kind e) 'function)
             (for/or ([n (in-list names)]) (memq n all-thunk-refs))
             (not (for/or ([n (in-list names)]) (memq n all-refs))))
        (vector names (entry-kind e) (filter (lambda (r) (not (eq? (car r) 'stdio))) (entry-reasons e))
                (entry-refs e) (entry-original? e))
        e)))

(define (analyze-file path)
  (define stx (expand-file path))
  (define l (syntax->list stx))
  (analyze-module-body (cdr (syntax->list (cadddr l)))))

;; 不纯的顶层名字 (不动点: 被 set! 的变量与引用不纯定义的定义也不纯)
(define (impure-names entries)
  ;; 状态: 被 set! 的模块级变量, 与被带实参调用的本模块参数 (评审 3 S-3: 原先组件里被赋值的参数判为纯)
  (define state (for*/seteq ([e entries] [r (entry-reasons e)] #:when (memq (car r) '(module-set! parameter-set!))) (cadr r)))
  (let loop ([impure (for*/seteq ([e entries]
                                  #:when (or (pair? (entry-reasons e))
                                             (for/or ([n (entry-names e)]) (set-member? state n)))
                                  [n (entry-names e)])
                       n)])
    (define next
      (for*/fold ([s impure]) ([e entries]
                               #:unless (for/or ([n (entry-names e)]) (set-member? s n))
                               #:when (for/or ([r (entry-refs e)]) (set-member? s r))
                               [n (entry-names e)])
        (set-add s n)))
    (if (= (set-count next) (set-count impure)) impure (loop next))))
