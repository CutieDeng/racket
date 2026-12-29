
(load-relative "loadtest.rktl")

(Section 'linklet)

(require racket/linklet
         racket/unsafe/ops)

;; ;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;

(let ()
  (define l (compile-linklet '(linklet
                                  ()
                                  ()
                                4)))
  (test #t linklet? l)
  (test #t instance? (instantiate-linklet l '()))
  (test 4 instantiate-linklet l '() (make-instance 'l))

  (err/rt-test (instantiate-linklet l) exn:fail:contract:arity?)
  (err/rt-test (instantiate-linklet l '#()))
  (err/rt-test (instantiate-linklet l (list 5)))
  (err/rt-test (instantiate-linklet l '() 5)))

(parameterize ([current-compile-target-machine #f])
  (define c (compile '(module m '#%kernel
                        (#%provide b)
                        (define-values (b) (+ 1 2)))))
  (test #t 'bundle? (linklet-bundle? c))
  (define l (hash-ref (linklet-bundle->hash c) 0))
  (test #t 'linklet? (linklet? l))
  (test '(linklet ((.get-syntax-literal!) (.set-transformer!))
             (b)
           (void)
           (define-values (b) (+ 1 2)) (void))
        'decompile (decompile-linklet l)))

(parameterize ([current-compile-target-machine #f])
  (define c (compile '(module m '#%kernel
                        (#%provide b)
                        (define-values (b) (+ 1 2))
                        (module sub '#%kernel))))
  (test #t 'directory? (linklet-directory? c))
  (define l (hash-ref (linklet-bundle->hash (hash-ref (linklet-directory->hash c) #f)) 0))
  (test #t 'linklet? (linklet? l))
  (test '(linklet ((.get-syntax-literal!) (.set-transformer!))
             (b)
           (void)
           (define-values (b) (+ 1 2)) (void))
        'decompile (decompile-linklet l)))

;; ;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;

(let ([inst (make-instance 'mutable)])
  (instance-set-variable-value! inst 'x 10)
  (instance-set-variable-value! inst 'y 20)
  (instance-set-variable-value! inst 'x 15)
  (test '(x y) sort (instance-variable-names inst) symbol<?)
  (instance-unset-variable! inst 'y)
  (define names (instance-variable-names inst))
  (test 15 instance-variable-value inst 'x)
  (test 'missing instance-variable-value inst 'y (lambda () 'missing))
  (test '(x) values names))

;; ;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;

(let ([c (datum->correlated 'foo)])
  (define bad (gensym))
  (define c2
    (correlated-property
     (correlated-property
      (correlated-property c 123 'number)
      'good
      'GOOD)
     bad
     'BAD))
  (test 'GOOD correlated-property c2 'good)
  (test 'BAD correlated-property c2 bad)
  (test 'number correlated-property c2 123)
  (test '() correlated-property-symbol-keys c)
  (test '(good) correlated-property-symbol-keys c2))

;; ;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;

(let ([x (datum->correlated 'x)])
  (struct thing (a b) #:prefab)
  (define c (datum->correlated (list x
                                     (vector x 'y)
                                     (box x) (box 'y)
                                     (hash 'x x 'y x 'z 'z)
                                     (hashalw 'x x)
                                     (thing 1 x))))
  (test '(x
          #(x y)
          #&x #&y
          #hash((x . x) (y . x) (z . z))
          #hashalw((x . x))
          #s(thing 1 x))
        correlated->datum
        c)
  (define (check-c->d-eq v)
    (test #t eq? v (correlated->datum (datum->correlated v)))
    (test #t eq? v (correlated->datum v)))
  (check-c->d-eq (cons 'x 'y))
  (check-c->d-eq (box 'x))
  (check-c->d-eq (vector 'x 'y))
  (check-c->d-eq (hash 'x 'y))
  (check-c->d-eq (thing 'x 'y)))

;; ;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;

(let ()
  (define l
    (compile-linklet
     '(linklet () (vr)
        (define-values (vr) (#%variable-reference)))))
  
  (define inst (instantiate-linklet l '()))
  (define vr (instance-variable-value inst 'vr))
  
  (err/rt-test (variable-reference->module-path-index vr))
  (err/rt-test (variable-reference->resolved-module-path vr))
  (err/rt-test (variable-reference->module-source vr)))

;; ;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;
;; Compiled code carries the version that wrote it. The compiled format
;; can change between X.Y.Z releases of this runtime, so only code
;; stamped with the exact version, or with the plain series version X.Y
;; (upstream release builds), is accepted.

(let ()
  (define bstr (let ([o (open-output-bytes)])
                 (write (parameterize ([current-namespace (make-base-namespace)])
                          (compile '(module m '#%kernel)))
                        o)
                 (get-output-bytes o)))
  (define vers (version))
  (define vlen (bytes-ref bstr 2))
  (test (string->bytes/utf-8 vers) subbytes bstr 3 (+ 3 vlen))
  (define (restamp new-vers)
    (define nb (string->bytes/utf-8 new-vers))
    (bytes-append #"#~" (bytes (bytes-length nb)) nb (subbytes bstr (+ 3 vlen))))
  (define (read-it b)
    (parameterize ([read-accept-compiled #t])
      (read (open-input-bytes b))))
  (define m (regexp-match #rx"^([0-9]+)[.]([0-9]+)(.*)$" vers))
  (define series (string-append (cadr m) "." (caddr m)))
  (define other (string-append series (if (equal? (cadddr m) ".99") ".98" ".99")))
  (test #t compiled-module-expression? (read-it (restamp vers)))
  (test #t compiled-module-expression? (read-it (restamp series)))
  (err/rt-test (compiled-module-expression? (read-it (restamp other)))
               (lambda (e) (and (exn:fail:read? e)
                                (regexp-match? #rx"version mismatch" (exn-message e))))))

;; ;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;
;; A linklet S-expression that does not come from the expander can
;; reuse a name: a local variable that shadows another local variable,
;; or one with the name of a definition, import, export, or primitive.
;; Compilation runs under a memory limit and a deadline, because one
;; of these shapes used to make the compiler allocate without bound.

(let ()
  (define (run sexp proc . import-vals)
    (define c (make-custodian))
    (custodian-limit-memory c (* 256 1024 1024))
    (define result 'did-not-finish)
    (define t
      (parameterize ([current-custodian c])
        (thread
         (lambda ()
           (with-handlers ([exn:fail? (lambda (exn) (set! result 'raised))])
             (define i (instantiate-linklet
                        (compile-linklet sexp)
                        (if (null? import-vals)
                            '()
                            (list (apply make-instance 'in #f 'constant import-vals)))))
             (set! result (proc (lambda (name) (instance-variable-value i name)))))))))
    (sync/timeout 60 t)
    (custodian-shutdown-all c)
    result)

  ;; local shadows a local, `let-values` in `let-values`
  (test 5 run
        '(linklet () (f)
           (define-values (f)
             (lambda (a) (let-values ([(v) a]) (let-values ([(v) v]) v)))))
        (lambda (ref) ((ref 'f) 5)))
  ;; local shadows a local, `let-values` in `lambda`
  (test '(5 6) run
        '(linklet () (f)
           (define-values (f)
             (lambda (v) ((lambda (v) (let-values ([(v) v]) (list v (add1 v)))) v))))
        (lambda (ref) ((ref 'f) 5)))
  ;; `letrec-values` shadows a formal argument
  (test '(3 2 1 0) run
        '(linklet () (f)
           (define-values (f)
             (lambda (loop)
               (letrec-values ([(loop) (lambda (n) (if (eq? n 0) (list 0) (cons n (loop (sub1 n)))))])
                 (loop 3)))))
        (lambda (ref) ((ref 'f) 'unused)))
  ;; local has the name of an assigned definition
  (test '(2 42) run
        '(linklet () (g f h)
           (define-values (x) 0)
           (define-values (h) (lambda () x))
           (define-values (g f)
             (values (lambda (v) (set! x v))
                     (lambda (n) (let-values ([(x) n]) (begin (set! x (+ x 1)) x))))))
        (lambda (ref) ((ref 'g) 42) (list ((ref 'f) 1) ((ref 'h)))))
  ;; the same, with the definition after the use and nested in `begin`;
  ;; skipped on BC (which allows `define-values` only at linklet top level)
  ;; and in CS JIT mode, where an assignment to a definition nested in
  ;; `begin` is not seen by other references, whatever the local's name
  (when (and (eq? 'chez-scheme (system-type 'vm))
             (not (getenv "PLT_CS_JIT")))
   (test '(2 42) run
        '(linklet () (g f h)
           (define-values (f)
             (lambda (n) (let-values ([(x) n]) (begin (set! x (+ x 1)) x))))
           (begin (define-values (x) 0))
           (define-values (h) (lambda () x))
           (define-values (g) (lambda (v) (set! x v))))
        (lambda (ref) ((ref 'g) 42) (list ((ref 'f) 1) ((ref 'h))))))
  ;; local has the name of an exported and assigned definition
  (test '(2 42 42) run
        '(linklet () (x g f)
           (define-values (x) 0)
           (define-values (g) (lambda (v) (set! x v)))
           (define-values (f)
             (lambda (n) (let-values ([(x) n]) (begin (set! x (+ x 1)) x)))))
        (lambda (ref) ((ref 'g) 42) (list ((ref 'f) 1) (ref 'x) (ref 'x))))
  ;; local has the name of an import
  (test '(11 10) run
        '(linklet ((i)) (f)
           (define-values (f)
             (lambda () (list (let-values ([(i) (add1 i)]) i) i))))
        (lambda (ref) ((ref 'f)))
        'i 10)
  ;; local has the name of a primitive
  (test '(8 1) run
        '(linklet () (f)
           (define-values (f)
             (lambda (car p) (list (car 7) ((lambda (cdr) (cdr p)) (lambda (p) 1))))))
        (lambda (ref) ((ref 'f) add1 '(1 2))))
  ;; locals in separate scopes have the same name, one of them assigned
  (test '(2 1) run
        '(linklet () (f)
           (define-values (f)
             (lambda (n)
               (list (let-values ([(t) n]) (begin (set! t (+ t 1)) t))
                     (let-values ([(t) n]) t)))))
        (lambda (ref) ((ref 'f) 1)))
  ;; a renamed variable in `#%variable-reference` and under `quote`
  (test '(#t v) run
        '(linklet () (f)
           (define-values (f)
             (lambda (v)
               (let-values ([(v) v])
                 (list (variable-reference-constant? (#%variable-reference v)) (quote v))))))
        (lambda (ref) ((ref 'f) 1)))
  ;; rest arguments and `case-lambda` clauses
  (test '(1 ((2 3)) (1) (1 2)) run
        '(linklet () (f)
           (define-values (f)
             (lambda (v . r)
               (append ((lambda (r . v) (list r v)) v r)
                       (list ((case-lambda [(v) (list v)] [(v r) (list v r)]) v)
                             ((case-lambda [(v) (list v)] [(v r) (list v r)]) v 2))))))
        (lambda (ref) ((ref 'f) 1 2 3)))
  ;; `begin0` and `with-continuation-mark` in the scope of a renamed variable
  (test '(6 7) run
        '(linklet () (f)
           (define-values (f)
             (lambda (v)
               (let-values ([(v) (add1 v)])
                 (list (begin0 v (set! v (add1 v)))
                       (with-continuation-mark 'key v
                         (continuation-mark-set-first #f 'key)))))))
        (lambda (ref) ((ref 'f) 5)))
  ;; Checked only for machine-code compilation, because the interpreter
  ;; modes do not detect a repeated name
  (when (and (eq? 'chez-scheme (system-type 'vm))
             (not (getenv "PLT_CS_INTERP"))
             (not (getenv "PLT_CS_JIT"))
             (not (getenv "PLT_LINKLET_COMPILE_QUICK")))
    ;; a name repeated within one binding form is still an error
    (test 'raised run
          '(linklet () (f) (define-values (f) (lambda (v v) v)))
          (lambda (ref) ((ref 'f) 1 2)))
    (test 'raised run
          '(linklet () (f) (define-values (f) (lambda (car car) car)))
          (lambda (ref) ((ref 'f) 1 2)))
    (test 'raised run
          '(linklet () (f)
             (define-values (f)
               (lambda () (letrec-values ([(x) (lambda () 1)] [(x) (lambda () 2)]) (x)))))
          (lambda (ref) ((ref 'f))))
    ;; a form keyword stays a keyword when a local variable has its name
    (test 2 run
          '(linklet () (f)
             (define-values (f) (lambda (if) ((lambda (if) (if 1 2 3)) if))))
          (lambda (ref) ((ref 'f) list)))))

;; ;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;

(report-errs)
