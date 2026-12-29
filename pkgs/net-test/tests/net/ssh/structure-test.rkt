#lang racket/base
;; The structure of net/ssh (README §1), checked by machine:
;;  - net/ssh holds README.md and module directories; each module directory holds only util/ and
;;    component/, and those only .rkt files;
;;  - util modules are pure: in their fully expanded code no reference to time, randomness, the
;;    environment, threads and synchronization, files, the network, processes, logging, printing or
;;    the FFI, and no set! on a module-level variable;
;;  - util modules require no component; a component requires no component of another module directory
;;    (those meet only through interface values that the application or net/ssh.rkt passes in), but it may use
;;    those of its own, as the client and the server use the connection;
;;  - neither util nor component modules read environment variables.
;; Bindings are judged by where they come from (identifier-binding), so a local variable that happens
;; to be called `random` is not taken for the procedure.

(require rackunit
         racket/list
         racket/path
         racket/string
         racket/file
         syntax/modread)

(define ssh-dir (path-only (collection-file-path "README.md" "net/ssh")))

(define module-dirs
  (for/list ([p (in-list (directory-list ssh-dir #:build? #t))] #:when (directory-exists? p)) p))

(define (rkt-files dir)
  (if (directory-exists? dir)
      (for/list ([p (in-list (directory-list dir #:build? #t))] #:when (regexp-match? #rx"[.]rkt$" (path->string p))) p)
      '()))

(define util-files (append* (for/list ([d module-dirs]) (rkt-files (build-path d "util")))))
(define component-files (append* (for/list ([d module-dirs]) (rkt-files (build-path d "component")))))

;; ---- layout

(test-case "layout: README.md and module directories; util/ and component/ only"
  (for ([p (in-list (directory-list ssh-dir))])
    (check-true (or (equal? (path->string p) "README.md") (directory-exists? (build-path ssh-dir p)))
                (format "unexpected ~a in net/ssh" p)))
  (check-true (>= (length module-dirs) 8))
  (for ([d module-dirs])
    (for ([p (in-list (directory-list d))])
      (check-not-false (member (path->string p) '("util" "component" "compiled")) (format "~a/~a" (file-name-from-path d) p)))
    (for ([sub '("util" "component")])
      (define sd (build-path d sub))
      (when (directory-exists? sd)
        (for ([p (in-list (directory-list sd))] #:unless (equal? (path->string p) "compiled"))
          (check-true (regexp-match? #rx"[.]rkt$" (path->string p)) (format "~a/~a/~a" (file-name-from-path d) sub p)))))))

;; ---- reading and expanding a module

(define (expand-file f)
  (define stx (with-module-reading-parameterization
                (lambda () (call-with-input-file f (lambda (in) (port-count-lines! in) (read-syntax f in))))))
  (parameterize ([current-namespace (make-base-namespace)]
                 [current-load-relative-directory (path-only f)])
    (expand stx)))

;; every identifier in a syntax object, except those quoted as syntax (a struct's field names are) and quoted data
(define (identifiers stx)
  (let loop ([x stx] [acc '()])
    (cond
      [(and (syntax? x) (pair? (syntax-e x)) (identifier? (car (syntax-e x)))
            (or (free-identifier=? (car (syntax-e x)) #'quote-syntax) (free-identifier=? (car (syntax-e x)) #'quote)))
       acc]
      [(identifier? x) (cons x acc)]
      [(syntax? x) (loop (syntax-e x) acc)]
      [(pair? x) (loop (cdr x) (loop (car x) acc))]
      [(vector? x) (for/fold ([acc acc]) ([y (in-vector x)]) (loop y acc))]
      [else acc])))

(define (self-mpi? mpi)
  (define-values (name base) (module-path-index-split mpi))
  (and (not name) (not base)))

;; (values module-name name) where an identifier's binding comes from, or (values #f #f) for local
;; and own-module bindings. name: the name it was imported under (racket/base's `random` is
;; defined as `-random`)
(define (binding-source id)
  (define b (identifier-binding id))
  (cond
    [(and (list? b) (not (self-mpi? (car b))))
     (values (module-path-index-resolve (car b)) (cadddr b))]
    [else (values #f #f)]))

(define (module-name->string r)
  (define n (resolved-module-path-name r))
  (format "~a" (if (pair? n) (car n) n)))

;; ---- what util code may not touch

(define impure-names
  '(;; time
    current-seconds current-milliseconds current-inexact-milliseconds current-inexact-monotonic-milliseconds
    current-gc-milliseconds current-process-milliseconds alarm-evt sleep
    ;; randomness
    random random-seed make-pseudo-random-generator current-pseudo-random-generator crypto-random-bytes
    ;; the environment
    getenv putenv current-environment-variables environment-variables-ref environment-variables-set!
    ;; threads and synchronization
    thread thread-wait kill-thread sync sync/timeout make-semaphore semaphore-post semaphore-wait
    make-channel channel-put channel-get make-parameter
    ;; files
    open-input-file open-output-file call-with-input-file call-with-output-file with-input-from-file
    with-output-to-file file-exists? directory-exists? directory-list delete-file current-directory
    ;; the network and processes
    tcp-connect tcp-listen tcp-accept udp-open-socket subprocess system process
    ;; logging and printing
    log-message current-logger make-logger printf eprintf display displayln write writeln print newline
    current-output-port current-error-port))

(define (ffi-module? r)
  (define s (module-name->string r))
  ;; not #%unsafe: keyword procedures expand to its unsafe-undefined
  (regexp-match? #rx"#%foreign|/ffi/" s))

(define (impure-references stx)
  (remove-duplicates
   (for*/list ([id (in-list (identifiers stx))]
               [src (in-value (call-with-values (lambda () (binding-source id)) cons))]
               #:when (car src)
               #:when (or (memq (cdr src) impure-names) (ffi-module? (car src))))
     (format "~a (from ~a)" (cdr src) (module-name->string (car src))))))

;; set! on a variable defined at module level in the module itself
(define (module-level-set!s stx)
  (let loop ([x stx] [acc '()])
    (cond
      [(syntax? x)
       (define e (syntax-e x))
       (cond
         [(and (pair? e) (identifier? (car e)) (free-identifier=? (car e) #'set!)
               (pair? (cdr e)) (identifier? (syntax-e* (cadr e))))
          (define id (syntax-e* (cadr e)))
          (define b (identifier-binding id))
          (loop (cdr e) (if (and (list? b) (self-mpi? (car b))) (cons (format "~a" (syntax-e id)) acc) acc))]
         [else (loop e acc)])]
      [(pair? x) (loop (cdr x) (loop (car x) acc))]
      [else acc])))
(define (syntax-e* x) (if (syntax? x) x (datum->syntax #f x)))

(test-case "util modules are pure"
  (for ([f util-files])
    (define stx (expand-file f))
    (check-equal? (impure-references stx) '() (format "~a refers to" (find-relative-path ssh-dir f)))
    (check-equal? (module-level-set!s stx) '() (format "~a sets module-level variables" (find-relative-path ssh-dir f)))))

(test-case "util and component modules do not read the environment"
  (for ([f (append util-files component-files)])
    (define stx (expand-file f))
    (define env (filter (lambda (s) (regexp-match? #rx"^(getenv|putenv|current-environment-variables|environment-variables-ref)" s))
                        (impure-references stx)))
    ;; this one sets the parameter for the program that it starts, and reads nothing from it
    (define sets (if (equal? (path->string (find-relative-path ssh-dir f)) "program/component/pipes.rkt") '("current-environment-variables (from #%runtime)") '()))
    (check-equal? env sets (format "~a" (find-relative-path ssh-dir f)))))

;; ---- requires (read from the source: the library requires its own modules by relative path)

(define (direct-requires f)
  (define stx (with-module-reading-parameterization
                (lambda () (call-with-input-file f (lambda (in) (read-syntax f in))))))
  (define body
    (syntax-case stx ()
      [(module name lang (mb body ...)) (syntax->datum #'(body ...))]
      [(module name lang body ...) (syntax->datum #'(body ...))]))
  (for*/list ([form (in-list body)]
              #:when (and (pair? form) (eq? (car form) 'require))
              [spec (in-list (cdr form))]
              [p (in-list (require-spec-paths spec))])
    (if (string? p) (simplify-path (build-path (path-only f) p)) (format "~a" p))))

;; the strings and module paths in a require spec
(define (require-spec-paths spec)
  (cond
    [(string? spec) (list spec)]
    [(symbol? spec) (list spec)]
    [(and (pair? spec) (memq (car spec) '(rename-in only-in except-in prefix-in for-syntax for-label for-template
                                                    for-meta submod combine-in)))
     (append* (map require-spec-paths (filter (lambda (x) (or (string? x) (symbol? x) (pair? x))) (cdr spec))))]
    [else '()]))

(define (component-path? p) (regexp-match? #rx"/component/" (if (path? p) (path->string p) p)))

(test-case "util requires no component; components require none of another module directory"
  (for ([f util-files])
    (define comps (filter component-path? (direct-requires f)))
    (check-equal? comps '() (format "~a requires" (find-relative-path ssh-dir f))))
  (for ([f component-files])
    (define comps (filter (lambda (p) (and (component-path? p) (not (and (path? p) (equal? (path-only p) (path-only (simplify-path f))))))) (direct-requires f)))
    (check-equal? comps '() (format "~a requires" (find-relative-path ssh-dir f)))))

(test-case "the checks see what they look for"
  ;; a util module with each kind of impurity is caught (the checks above are not vacuous)
  (define dir (make-temporary-file "ssh-structure-~a" 'directory))
  (define f (build-path dir "bad.rkt"))
  (call-with-output-file f
    (lambda (o)
      (write-string "#lang racket/base\n(define counter 0)\n(define (tick) (set! counter (add1 counter)) (random 10))\n(define (t) (current-inexact-milliseconds))\n(define (e) (getenv \"HOME\"))\n(define (l random) (random 1))\n(require ffi/unsafe)\n(define (m) (malloc 10))\n(struct s (sync))\n" o)))
  (define stx (expand-file f))
  (define refs (impure-references stx))
  (check-not-false (findf (lambda (s) (regexp-match? #rx"^random " s)) refs))
  (check-not-false (findf (lambda (s) (regexp-match? #rx"^current-inexact-milliseconds" s)) refs))
  (check-not-false (findf (lambda (s) (regexp-match? #rx"^getenv" s)) refs))
  (check-not-false (findf (lambda (s) (regexp-match? #rx"^malloc" s)) refs) "the FFI")
  (check-false (findf (lambda (s) (regexp-match? #rx"^random .*from.*bad" s)) refs) "the local `random` is not the procedure")
  (check-false (findf (lambda (s) (regexp-match? #rx"^sync " s)) refs) "a field's name is not the procedure")
  (check-equal? (module-level-set!s stx) '("counter"))
  (delete-file f)
  (delete-directory dir))
