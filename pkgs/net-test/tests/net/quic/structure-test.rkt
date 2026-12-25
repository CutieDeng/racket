#lang racket/base
;; The structure of net/quic (README §1), checked by machine:
;;  - net/quic holds README.md and module directories; each module directory holds only util/ and
;;    component/, and those only .rkt files;
;;  - util modules are pure (purity.rkt): they require only racket/base, racket/list and other util
;;    modules, use only bindings known to be pure (so no time, randomness, environment, threads,
;;    files, network, processes, logging, printing or FFI), and hold no state at module level;
;;  - util modules require no component; a component requires no other component (components meet
;;    only through interface values the application passes in, so there is no driver in the library);
;;  - neither util nor component modules read environment variables.

(require rackunit
         racket/list
         racket/path
         racket/file
         syntax/modread
         "purity.rkt")

(define quic-dir (path-only (collection-file-path "README.md" "net/quic")))

(define module-dirs
  (for/list ([p (in-list (directory-list quic-dir #:build? #t))] #:when (directory-exists? p)) p))

(define (rkt-files dir)
  (if (directory-exists? dir)
      (for/list ([p (in-list (directory-list dir #:build? #t))] #:when (regexp-match? #rx"[.]rkt$" (path->string p))) p)
      '()))

(define util-files (append* (for/list ([d module-dirs]) (rkt-files (build-path d "util")))))
(define component-files (append* (for/list ([d module-dirs]) (rkt-files (build-path d "component")))))

;; ---- layout

(test-case "layout: README.md and module directories; util/ and component/ only"
  (for ([p (in-list (directory-list quic-dir))])
    (check-true (or (equal? (path->string p) "README.md") (directory-exists? (build-path quic-dir p)))
                (format "unexpected ~a in net/quic" p)))
  (check-true (>= (length module-dirs) 8))
  (for ([d module-dirs])
    (for ([p (in-list (directory-list d))])
      (check-not-false (member (path->string p) '("util" "component" "compiled")) (format "~a/~a" (file-name-from-path d) p)))
    (for ([sub '("util" "component")])
      (define sd (build-path d sub))
      (when (directory-exists? sd)
        (for ([p (in-list (directory-list sd))] #:unless (equal? (path->string p) "compiled"))
          (check-true (regexp-match? #rx"[.]rkt$" (path->string p)) (format "~a/~a/~a" (file-name-from-path d) sub p)))))))

;; ---- purity (purity.rkt: whatever is not known to be pure is reported)

;; a module of some util/ of net/quic
(define (util-module? p)
  (define rel (path->string (find-relative-path (simplify-path quic-dir) p)))
  (regexp-match? #rx"^[^/\\\\]+[/\\\\]util[/\\\\][^/\\\\]+[.]rkt$" rel))

(define (check-pure f [name (find-relative-path quic-dir f)])
  (define stx (expand-file f))
  (check-equal? (impure-requires stx f util-module?) '() (format "~a requires" name))
  (check-equal? (impure-references stx f util-module?) '() (format "~a refers to" name))
  (check-equal? (module-state stx f) '() (format "~a holds state" name))
  (check-equal? (mutable-values f) '() (format "~a has module-level variables with mutable values" name)))

(test-case "util modules are pure"
  (for ([f util-files]) (check-pure f)))

(define environment-names
  '(getenv putenv current-environment-variables environment-variables-ref environment-variables-set!
    environment-variables-names environment-variables-copy))

(test-case "util and component modules do not read the environment"
  (for ([f (append util-files component-files)])
    (check-equal? (references-to (expand-file f) f environment-names) '() (format "~a" (find-relative-path quic-dir f)))))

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

(test-case "util requires no component; components require no other component"
  (for ([f util-files])
    (define comps (filter component-path? (direct-requires f)))
    (check-equal? comps '() (format "~a requires" (find-relative-path quic-dir f))))
  (for ([f component-files])
    (define comps (filter (lambda (p) (and (component-path? p) (not (equal? p (simplify-path f))))) (direct-requires f)))
    (check-equal? comps '() (format "~a requires" (find-relative-path quic-dir f)))))

;; ---- the checks find what they look for

;; writes the lines as a module in a temporary directory and calls (proc file)
(define (with-module lines proc)
  (define dir (make-temporary-file "quic-structure-~a" 'directory))
  (define f (build-path dir "bad.rkt"))
  (call-with-output-file f
    (lambda (o) (for ([l (in-list (cons "#lang racket/base" lines))]) (write-string l o) (newline o))))
  (begin0 (proc f)
          (delete-file f)
          (delete-directory dir)))

;; what the four checks report, as one list of strings
(define (reports f)
  (define stx (expand-file f))
  (append (map (lambda (s) (string-append "require " s)) (impure-requires stx f util-module?))
          (impure-references stx f util-module?)
          (module-state stx f)
          (map (lambda (s) (string-append "value " s)) (mutable-values f))))

(define-check (check-reports lines rxs)
  (define r (with-module lines reports))
  (for ([rx (in-list rxs)])
    (unless (findf (lambda (s) (regexp-match? rx s)) r)
      (with-check-info (['missing rx] ['reported r]) (fail-check)))))

(test-case "the checks find time, randomness, the environment, files, threads and the FFI"
  (define lines
    '("(define counter 0)" "(define (tick) (set! counter (add1 counter)) (random 10))"
      "(define (t) (current-inexact-milliseconds))" "(define (e) (getenv \"HOME\"))"
      "(define (l random) (random 1))" "(require ffi/unsafe)" "(define (m) (malloc 10))"))
  (check-reports lines '(#rx"^-?random " #rx"^current-inexact-milliseconds" #rx"^getenv" #rx"^malloc" #rx"^set! counter" #rx"^require ffi/unsafe"))
  (define r (with-module lines (lambda (f) (references-to (expand-file f) f environment-names))))
  (check-equal? (length r) 1)
  (check-regexp-match #rx"^getenv" (car r))
  (check-equal? (with-module '("(define (l random) (random 1))") reports) '() "a local `random` is not the procedure"))

(test-case "the checks find C called through another module's bindings"
  (check-reports '("(require openssl/private/rkttls-ffi)" "(define (f t) (rkttls_quic_start t))")
                 '(#rx"^require openssl/private/rkttls-ffi" #rx"^rkttls_quic_start")))

(test-case "the checks find module-level state without a set!"
  (check-reports '("(define cache (make-hash))" "(define counter (box 0))"
                   "(define (f k) (hash-set! cache k #t) (set-box! counter (add1 (unbox counter))) (hash-count cache))")
                 '(#rx"^make-hash at" #rx"^box at" #rx"^value cache" #rx"^value counter"))
  (check-reports '("(define (make) (make-hasheq))" "(define cache (make))") '(#rx"^value cache"))
  (check-reports '("(struct s (n) #:mutable)" "(define state (s 0))" "(define both (list 1 (s 0)))") '(#rx"^value state" #rx"^value both"))
  (check-reports '("(define next (let ([n 0]) (lambda () (set! n (add1 n)) n)))") '(#rx"^set! n"))
  (check-reports '("(define f (let ([seen (make-vector 1 #f)]) (lambda (x) (vector-set! seen 0 x))))") '(#rx"^make-vector at"))
  (check-reports '("(define table (for/vector ([i 10]) i))") '(#rx"^value table"))
  (check-equal? (with-module '("(struct s (n) #:mutable)" "(struct c (n))" "(define k (c 1))" "(define table #(1 2 3))"
                               "(define (g #:n [n 0]) (define v (make-vector 3 0)) (set! n 1) (s (list n v)))")
                  reports)
                '() "state made by a call is no state of the module"))

(test-case "the checks find input and output on the current ports"
  (check-reports '("(define (f) (write-string \"x\") (write-bytes #\"x\") (write-byte 1))" "(define (g) (read-byte) (read-bytes 3))")
                 '(#rx"^write-string" #rx"^write-bytes" #rx"^write-byte " #rx"^read-byte " #rx"^read-bytes"))
  (check-reports '("(define (f l) (for-each write-byte l))") '(#rx"^write-byte "))
  (check-reports '("(define (f b) (apply write-bytes (list b)))") '(#rx"^write-bytes "))
  (check-reports '("(define (f b) (write-bytes b (current-output-port)))") '(#rx"^current-output-port "))
  (check-equal? (with-module '("(define (f b out) (write-byte 1 out) (write-bytes b out) (write-bytes b out 0 1))"
                               "(define (g) (define o (open-output-bytes)) (f #\"ab\" o) (get-output-bytes o))")
                  reports)
                '() "a port the caller names"))

(test-case "the checks find effects under names they do not know"
  (check-reports '("(require racket/list racket/date racket/file racket/future)"
                   "(define (f l) (shuffle l))" "(define (g) (current-date))" "(define (h p) (file->bytes p))"
                   "(define (k p) (display-to-file \"x\" p #:exists 'replace))"
                   "(define (j) (call-in-nested-thread (lambda () 1)))" "(define (q) (future (lambda () 1)))")
                 '(#rx"^require racket/date" #rx"^require racket/file" #rx"^require racket/future"
                   #rx"^shuffle" #rx"racket/date.rkt" #rx"^file->bytes" #rx"^display-to-file" #rx"^call-in-nested-thread" #rx"^future")))
