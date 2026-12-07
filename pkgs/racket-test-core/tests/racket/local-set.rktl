
(load-relative "loadtest.rktl")

(Section 'local-set)

;; Tests for compiler conversion of local `set!`s into rebinding.
;; A converted variable gets a new binding at each assignment instead
;; of one shared location, and that difference is observable only
;; when a continuation is captured while the variable is live and
;; then re-entered. The tests here check that results stay the same
;; as with a shared location, especially in the re-entry cases where
;; the conversion must not apply.
;;
;; The conversion is on only when `PLT_LINKLET_LOCAL_SET` is set;
;; "local-set-enabled.rkt" in racket-test runs this file with it on.

(require racket/flonum
         racket/unsafe/ops
         (only-in (quote #%paramz) break-enabled-key)
         (only-in racket/linklet
                  compile-linklet instantiate-linklet instance-variable-value
                  make-instance))

(define ls-trace '())
(define ls-ks '())
(define ls-fuel 0)
(define (ls-out v) (set! ls-trace (cons v ls-trace)))
(define (ls-out2 a b c) (set! ls-trace (list* c a ls-trace)))
(define (ls-cap!)
  (when (positive? ls-fuel)
    (set! ls-fuel (sub1 ls-fuel))
    (call/cc (lambda (k) (set! ls-ks (cons k ls-ks)))))
  (void))

;; Runs `thunk`, then re-enters each continuation captured by
;; `ls-cap!` during that first run, and finally re-enters the first
;; one again; returns everything that was recorded
(define (ls-run thunk)
  (set! ls-trace '())
  (set! ls-ks '())
  (set! ls-fuel 4)
  (call-with-continuation-prompt (lambda () (ls-out (thunk))))
  (let ([snapshot (reverse ls-ks)])
    (set! ls-fuel 0)
    (for ([k (in-list snapshot)])
      (ls-out 'reenter)
      (call-with-continuation-prompt (lambda () (k (void)))))
    (when (pair? snapshot)
      (ls-out 'reenter-again)
      (call-with-continuation-prompt (lambda () ((car snapshot) (void))))))
  (reverse ls-trace))

;; ----------------------------------------
;; Straight-line assignment

(define (ls-line init)
  (let ([x init])
    (set! x (fl+ x 1.0))
    (set! x (fl* x 2.0))
    x))
(test '(8.0) ls-run (lambda () (ls-line 3.0)))

;; capture while the variable is live: each re-entry sees the
;; previous increment
(define (ls-capture-live)
  (let ([x 0.0])
    (ls-cap!)
    (set! x (fl+ x 1.0))
    x))
(test '(1.0 reenter 2.0 reenter-again 3.0) ls-run ls-capture-live)

(define (ls-capture-between)
  (let ([x 0.0])
    (set! x 1.0)
    (ls-cap!)
    (set! x (fl+ x 1.0))
    x))
(test '(2.0 reenter 3.0 reenter-again 4.0) ls-run ls-capture-between)

;; capture after the variable is dead
(define (ls-capture-dead)
  (let ([x 0.0])
    (set! x (fl+ x 1.0))
    (ls-out x)
    (ls-cap!)
    'done))
(test '(1.0 done reenter done reenter-again done) ls-run ls-capture-dead)

;; assignment in only one branch
(define (ls-join c)
  (let ([x 0.0])
    (when c (set! x 5.0))
    (fl+ x 1.0)))
(test '((6.0 1.0)) ls-run (lambda () (list (ls-join #t) (ls-join #f))))

;; assignment as an argument
(define (ls-arg-dead)
  (car (let ([y 7])
         (list y (set! y 5)))))
(test '(7) ls-run ls-arg-dead)
(define (ls-arg-live)
  (let ([y 7])
    (list (set! y 5) y)))
(test (list (list (void) 5)) ls-run ls-arg-live)
(define (ls-begin0)
  (let ([y 7])
    (begin0 y (set! y 5))))
(test '(7) ls-run ls-begin0)

;; an assigned procedure keeps the variable's name
(define (ls-name)
  (let ([f #f])
    (set! f (lambda (x) x))
    (object-name f)))
(test '(f) ls-run ls-name)

;; ----------------------------------------
;; Variables bound outside a loop and assigned inside

(define (ls-loop-temps xs n)
  (let ([dx 0.0] [dy 0.0] [e 0.0])
    (for ([i (in-range n)])
      (set! dx (fl- (flvector-ref xs i) (flvector-ref xs 0)))
      (set! dy (fl* dx 0.5))
      (set! e (fl+ e (flsqrt (fl+ (fl* dx dx) (fl* dy dy))))))
    e))
(test '(29.068883707497264) ls-run (lambda () (ls-loop-temps (flvector 1.0 4.0 9.0 16.0) 4)))

;; capture between assignment and use inside the loop: a re-entered
;; early iteration sees the value assigned by the last iteration
(define (ls-loop-capture-live n)
  (let ([t 0.0] [acc '()])
    (for ([i (in-range n)])
      (set! t (fl+ 1.0 (->fl i)))
      (ls-cap!)
      (set! acc (cons t acc)))
    acc))
(test '((3.0 2.0 1.0)
        reenter (3.0 2.0 3.0 3.0 2.0 1.0)
        reenter (3.0 3.0 3.0 2.0 3.0 3.0 2.0 1.0)
        reenter (3.0 3.0 3.0 3.0 2.0 3.0 3.0 2.0 1.0)
        reenter-again (3.0 2.0 3.0 3.0 3.0 3.0 3.0 2.0 3.0 3.0 2.0 1.0))
      ls-run (lambda () (ls-loop-capture-live 3)))

(define (ls-loop-capture-dead n)
  (let ([t 0.0])
    (for ([i (in-range n)])
      (set! t (fl* 2.0 (->fl i)))
      (ls-out t)
      (ls-cap!))
    'done))
(test '(0.0 2.0 4.0 done
            reenter 2.0 4.0 done
            reenter 4.0 done
            reenter done
            reenter-again 2.0 4.0 done)
      ls-run (lambda () (ls-loop-capture-dead 3)))

;; a non-tail call of the loop, where the caller reads a value
;; assigned by the callee
(define (ls-loop-non-tail n)
  (let ([t 0])
    (let loop ([i 0])
      (if (< i n)
          (begin
            (set! t i)
            (+ (loop (add1 i)) t))
          0))))
(test '(20) ls-run (lambda () (ls-loop-non-tail 5)))

(define (ls-loop-squares n)
  (let ([s '()] [tmp #f])
    (let loop ([i 0])
      (when (< i n)
        (set! tmp (* i i))
        (set! s (cons tmp s))
        (loop (add1 i))))
    s))
(test '((16 9 4 1 0)) ls-run (lambda () (ls-loop-squares 5)))

;; ----------------------------------------
;; Interposition on a vector can capture a continuation

(define ls-imp-vec
  (impersonate-vector (vector 1 2 3)
                      (lambda (v i e) (ls-cap!) e)
                      (lambda (v i e) e)))
(define (ls-impersonated v)
  (let ([x 0.0])
    (set! x 1.0)
    (vector-ref v 0)
    (set! x (fl+ x 1.0))
    x))
(test '(2.0 reenter 3.0 reenter-again 4.0) ls-run (lambda () (ls-impersonated ls-imp-vec)))

;; ----------------------------------------
;; Random programs: each program is compiled once with assigned local
;; variables and once with every variable kept in an explicit box,
;; which gives one shared location per variable by construction. The
;; two must record the same values, including across re-entry.

(define (ls-random-programs n seed)
  (define counter 0)
  (define (fresh base)
    (set! counter (add1 counter))
    (string->symbol (format "~a_~a" base counter)))
  (define (pick l) (list-ref l (random (length l))))
  (define (gen-expr vars depth)
    (define r (random 10))
    (cond
      [(or (zero? depth) (< r 3))
       (if (and (pair? vars) (< (random 4) 3))
           (pick vars)
           (pick '(1.0 2.0 0.5)))]
      [(< r 8) `(fl+ ,(gen-expr vars (sub1 depth)) ,(gen-expr vars (sub1 depth)))]
      [else `(fl* ,(gen-expr vars (sub1 depth)) 0.5)]))
  (define (gen-stmts vars depth n)
    (for/list ([i (in-range n)])
      (gen-stmt vars depth)))
  (define (gen-stmt vars depth)
    (define r (random 100))
    (cond
      [(and (pair? vars) (< r 30))
       `(set! ,(pick vars) ,(gen-expr vars 2))]
      [(and (pair? vars) (< r 36))
       `(ls-out (begin0 ,(gen-expr vars 1) (set! ,(pick vars) ,(gen-expr vars 1))))]
      [(and (pair? vars) (< r 39))
       `(ls-out2 ,(gen-expr vars 1) (set! ,(pick vars) ,(gen-expr vars 1)) ,(gen-expr vars 1))]
      [(< r 45) `(ls-out ,(gen-expr vars 2))]
      [(< r 55) '(ls-cap!)]
      [(zero? depth) `(ls-out ,(gen-expr vars 1))]
      [(< r 68)
       `(if (fl< ,(gen-expr vars 1) 1.5)
            (begin ,@(gen-stmts vars (sub1 depth) (add1 (random 3))))
            (begin ,@(gen-stmts vars (sub1 depth) (add1 (random 3)))))]
      [(< r 80)
       (let ([x (fresh 'v)])
         `(let-values ([(,x) ,(gen-expr vars 1)])
            ,@(gen-stmts (cons x vars) (sub1 depth) (add1 (random 4)))))]
      [(< r 93)
       (let ([lp (fresh 'lp)]
             [i (fresh 'i)])
         `((letrec-values ([(,lp) (lambda (,i)
                                    (if (< ,i ,(add1 (random 3)))
                                        (begin
                                          ,@(gen-stmts vars (sub1 depth) (add1 (random 4)))
                                          ,(if (zero? (random 5))
                                               `(begin (,lp (+ ,i 1)) ,@(gen-stmts vars 0 1))
                                               `(,lp (+ ,i 1))))
                                        (values)))])
             ,lp)
           0))]
      [else `(begin ,@(gen-stmts vars (sub1 depth) (add1 (random 3))))]))
  (define (gen-program)
    (set! counter 0)
    (define x (fresh 'v))
    (define y (fresh 'v))
    `(lambda ()
       (let-values ([(,x) 0.0] [(,y) 1.0])
         ,@(gen-stmts (list x y) 3 (+ 2 (random 5)))
         ,(gen-expr (list x y) 1))))
  ;; Variables to box are exactly the ones named `v_<n>`
  (define (var? s)
    (and (symbol? s)
         (let ([str (symbol->string s)])
           (and (> (string-length str) 2)
                (string=? "v_" (substring str 0 2))))))
  (define (boxed e)
    (cond
      [(var? e) `(unbox ,e)]
      [(pair? e)
       (case (car e)
         [(set!) `(set-box! ,(cadr e) ,(boxed (caddr e)))]
         [(let-values)
          `(let-values ,(for/list ([clause (in-list (cadr e))])
                          `[,(car clause) (box ,(boxed (cadr clause)))])
             ,@(map boxed (cddr e)))]
         [(letrec-values)
          `(letrec-values ,(for/list ([clause (in-list (cadr e))])
                             `[,(car clause) ,(boxed (cadr clause))])
             ,@(map boxed (cddr e)))]
         [(lambda) `(lambda ,(cadr e) ,@(map boxed (cddr e)))]
         [else (map boxed e)])]
      [else e]))
  (parameterize ([current-pseudo-random-generator (make-pseudo-random-generator)])
    (random-seed seed)
    (for/fold ([mismatches '()]) ([i (in-range n)])
      (define p (gen-program))
      (define assigned-trace (ls-run (eval p)))
      (define boxed-trace (ls-run (eval (boxed p))))
      (if (equal? assigned-trace boxed-trace)
          mismatches
          (cons p mismatches)))))

(test '() ls-random-programs 400 1)
(test '() ls-random-programs 400 2)

;; A primitive that compares with `equal?` can call an `equal+hash`
;; procedure, which can capture a continuation, so a direct call to it
;; is a capture point. The variable `x` is live across the call;
;; re-entering the captured continuation must see the shared location's
;; latest value, as without the conversion.
(when (eq? 'chez-scheme (system-type 'vm))
  (eval
   '(module ls-intmap-equal racket/base
      (require (only-in '#%kernel
                        core-intmap-remove/equal
                        core-intmap-replace/equal
                        core-intmap-set
                        core-intmap-empty))
      (provide run)
      (define k #f)
      (struct s (v)
        #:property prop:equal+hash
        (list (lambda (a b rec)
                (call/cc (lambda (kk) (unless k (set! k kk))))
                #f)
              (lambda (a rec) 1)
              (lambda (a rec) 1)))
      (define im (core-intmap-set (core-intmap-empty) 1 (s 1)))
      (define (f-remove im)
        (let ([x 0])
          (set! x 1)
          (core-intmap-remove/equal im 1 (s 2))
          (set! x (+ x 10))
          x))
      (define (f-replace im)
        (let ([x 0])
          (set! x 1)
          (core-intmap-replace/equal im 1 (s 2) 'new)
          (set! x (+ x 10))
          x))
      (define (run which)
        (set! k #f)
        (define f (if (eq? which 'remove) f-remove f-replace))
        (define results '())
        (call-with-continuation-prompt
         (lambda () (set! results (cons (f im) results))))
        (let loop ()
          (when (and k (< (length results) 3))
            (call-with-continuation-prompt (lambda () (k #t)))
            (loop)))
        (reverse results))))
  (test '(11 21 31) (dynamic-require ''ls-intmap-equal 'run) 'remove)
  (test '(11 21 31) (dynamic-require ''ls-intmap-equal 'run) 'replace))

;; The same for the `equal-always?`-based table constructors, which hash
;; the keys of an initial association list and so can call the keys'
;; `equal+hash` procedures when two keys collide.
(eval
 '(module ls-hashalw racket/base
    (provide run)
    (define k #f)
    (struct s (v)
      #:property prop:equal+hash
      (list (lambda (a b rec)
              (call/cc (lambda (kk) (unless k (set! k kk))))
              #f)
            (lambda (a rec) 1)
            (lambda (a rec) 1)))
    (define al (list (cons (s 1) 1) (cons (s 2) 2)))
    (define (f-immutable al) (let ([x 0]) (set! x 1) (make-immutable-hashalw al) (set! x (+ x 10)) x))
    (define (f-mutable al) (let ([x 0]) (set! x 1) (make-hashalw al) (set! x (+ x 10)) x))
    (define (f-weak al) (let ([x 0]) (set! x 1) (make-weak-hashalw al) (set! x (+ x 10)) x))
    (define (f-ephemeron al) (let ([x 0]) (set! x 1) (make-ephemeron-hashalw al) (set! x (+ x 10)) x))
    (define (run which)
      (set! k #f)
      (define f (case which
                  [(immutable) f-immutable]
                  [(mutable) f-mutable]
                  [(weak) f-weak]
                  [(ephemeron) f-ephemeron]))
      (define results '())
      (call-with-continuation-prompt
       (lambda () (set! results (cons (f al) results))))
      (let loop ()
        (when (and k (< (length results) 3))
          (call-with-continuation-prompt (lambda () (k #t)))
          (loop)))
      (reverse results))))
(for ([which '(immutable mutable weak ephemeron)])
  (test '(11 21 31) (dynamic-require ''ls-hashalw 'run) which))

;; A converted assignment keeps the single-value check of `set!` and
;; `let`: a right-hand side that returns two values is still an error,
;; also when the assignment is the last of a sequence, outside a
;; sequence, or the initial value of a variable that the conversion
;; rebinds in a loop
(let ()
  (define (two) (values 1 2))
  (define (f n)
    (let ([x n])
      (set! x (two))
      'ok))
  (define (g n)
    (let ([x n])
      (ls-out x)
      (set! x (two))))
  (define (h n)
    (let ([x (two)])
      (letrec ([loop (lambda (i) (set! x i) (if (zero? i) x (loop (sub1 i))))])
        (loop n))))
  (define (i n)
    (let ([x n])
      (ls-out x)
      (if (zero? n) (set! x (two)) (set! x 1))
      'ok))
  (for ([p (list f g h i)])
    (err/rt-test (p (random 1)) exn:fail:contract:arity?)))

;; Some primitives and forms run other code without an application
;; of an unknown function: a security guard, the interposition
;; procedures of an impersonated continuation-mark key, or a procedure
;; argument. A continuation captured there while the variable is live
;; must see one shared location, the same as for `ls-capture-between`.
(let ()
  (define armed? #f)
  (define (cap-once!)
    (when armed?
      (set! armed? #f)
      (ls-cap!)))
  (define (run-armed thunk)
    (ls-run (lambda () (set! armed? #t) (thunk))))
  (define shared '(2 reenter 3 reenter-again 4))

  (define set-key (chaperone-continuation-mark-key
                   (make-continuation-mark-key)
                   (lambda (v) v)
                   (lambda (v) (cap-once!) v)))
  (define (in-wcm)
    (let ([x 0])
      (set! x 1)
      (with-continuation-mark set-key 'v
        (begin
          (set! x (+ x 1))
          (car (list x))))))
  (test shared run-armed in-wcm)

  (define get-key (chaperone-continuation-mark-key
                   (make-continuation-mark-key)
                   (lambda (v) (cap-once!) v)
                   (lambda (v) v)))
  (define (in-mark-first)
    (let ([x 0])
      (set! x 1)
      (continuation-mark-set-first #f get-key #f)
      (set! x (+ x 1))
      x))
  (test shared run-armed (lambda ()
                           (with-continuation-mark get-key 'v
                             (car (list (in-mark-first))))))

  (define guard (make-security-guard (current-security-guard)
                                     (lambda (who path modes) (cap-once!))
                                     void))
  (when (eq? 'chez-scheme (system-type 'vm))
    (define (in-file-exists)
      (let ([x 0])
        (set! x 1)
        (file-exists? "no-such-file-for-local-set-test")
        (set! x (+ x 1))
        x))
    (test shared run-armed (lambda ()
                             (parameterize ([current-security-guard guard])
                               (in-file-exists))))

    (define (in-byte-regexp)
      (let ([x 0])
        (set! x 1)
        (byte-regexp #"(" (lambda (msg) (cap-once!) #f))
        (set! x (+ x 1))
        x))
    (test shared run-armed in-byte-regexp))

  ;; unsafe operations that still interpose for an impersonator
  (struct s (a) #:mutable)
  (define chap-s (chaperone-struct (s 1) s-a (lambda (self v) (cap-once!) v)))
  (define (in-struct-ref o)
    (let ([x 0])
      (set! x 1)
      (unsafe-struct-ref o 0)
      (set! x (+ x 1))
      x))
  (test shared run-armed (lambda () (car (list (in-struct-ref chap-s)))))

  (define chap-vec (chaperone-vector (vector 1)
                                     (lambda (vec i v) (cap-once!) v)
                                     (lambda (vec i v) v)))
  (define (in-vector-copy vec)
    (let ([x 0])
      (set! x 1)
      (unsafe-vector-copy vec 0 1)
      (set! x (+ x 1))
      x))
  (test shared run-armed (lambda () (car (list (in-vector-copy chap-vec)))))

  ;; CS-specific capture-point cases (chaperone interposition on
  ;; `unsafe-immutable-hash-iterate-key` / `procedure-arity?`,
  ;; schemify raw linklet forms, and security-guard re-entry):
  (when (eq? 'chez-scheme (system-type 'vm))
    (define chap-ht (chaperone-hash (hasheq 'k 1)
                                    (lambda (ht k) (values k (lambda (ht k v) v)))
                                    (lambda (ht k v) (values k v))
                                    (lambda (ht k) k)
                                    (lambda (ht k) (cap-once!) k)))
    (define (in-hash-iterate ht)
      (let ([x 0])
        (set! x 1)
        (unsafe-immutable-hash-iterate-key ht (unsafe-immutable-hash-iterate-first ht))
        (set! x (+ x 1))
        x))
    (test shared run-armed (lambda () (car (list (in-hash-iterate chap-ht)))))
    (let* ([lk (compile-linklet
                '(linklet ((cap!)) (f)
                   (define-values (car) (lambda (p) (cap!)))
                   (define-values (f)
                     (lambda (p)
                       (let-values ([(x) 0])
                         (begin
                           (set! x 1)
                           (car p)
                           (set! x (+ x 1))
                           x))))))]
           [imports (make-instance 'imports #f 'constant 'cap! cap-once!)]
           [f (instance-variable-value (instantiate-linklet lk (list imports)) 'f)])
      (test shared run-armed (lambda () (car (list (f '(1)))))))

    (define (run-linklet-f linklet-s)
      (let* ([lk (compile-linklet linklet-s)]
             [imports (make-instance 'imports #f 'constant 'cap! cap-once!)]
             [f (instance-variable-value (instantiate-linklet lk (list imports)) 'f)])
        (run-armed (lambda () (car (list (f '(1))))))))
    (test shared run-linklet-f
          '(linklet ((cap!)) (f)
             (define-values (vector) (lambda (p) (cap!)))
             (define-values (g) vector)
             (define-values (f)
               (lambda (p)
                 (let-values ([(x) 0])
                   (begin
                     (set! x 1)
                     (g p)
                     (set! x (+ x 1))
                     x))))))
    (test shared run-linklet-f
          '(linklet ((cap!)) (f)
             (begin
               (define-values (vector) (lambda (p) (cap!))))
             (define-values (f)
               (lambda (p)
                 (let-values ([(x) 0])
                   (begin
                     (set! x 1)
                     (vector p)
                     (set! x (+ x 1))
                     x))))))

    ;; primitive parameters that are derived run a security guard when
    ;; read, and a predicate can run a structure interposition procedure
    (define (in-current-directory)
      (let ([x 0])
        (set! x 1)
        (current-directory)
        (set! x (+ x 1))
        x))
    (test shared run-armed (lambda ()
                             (parameterize ([current-security-guard guard])
                               (in-current-directory))))
    (define chap-arity (chaperone-struct (arity-at-least 1)
                                         arity-at-least-value
                                         (lambda (self v) (cap-once!) v)))
    (define (in-procedure-arity? a)
      (let ([x 0])
        (set! x 1)
        (procedure-arity? a)
        (set! x (+ x 1))
        x))
    (test shared run-armed (lambda () (car (list (in-procedure-arity? chap-arity))))))

  ;; a literal key and a primitive that runs no other code leave the
  ;; result alone, converted or not
  (define (in-plain n lst)
    (let ([x n])
      (set! x (+ x 1))
      (with-continuation-mark 'key 'v
        (begin
          (car lst)
          (set! x (+ x (car lst)))
          (car (list x))))))
  (test '(12) ls-run (lambda () (in-plain 1 '(10)))))

;; The same when the definition is inside `begin` (CS schemify only)
(when (eq? 'chez-scheme (system-type 'vm))
  (define lk
    (compile-linklet
     '(linklet () (g f h)
        (begin
          (define-values (y) 0))
        (define-values (h) (lambda () y))
        (define-values (g f)
          (values (lambda (v) (set! y v))
                  (lambda (n) (let-values ([(y) n]) (begin (set! y (+ y 1)) y))))))))
  (define inst (instantiate-linklet lk '()))
  ((instance-variable-value inst 'g) 42)
  (test 42 (instance-variable-value inst 'h)))

;; In direct linklet input, a local variable can have the name of a
;; definition; an assignment to the definition is not rewritten
(let ()
  (define lk
    (compile-linklet
     '(linklet () (x g f)
        (define-values (x) 0)
        (define-values (g f)
          (values (lambda (v) (set! x v))
                  (lambda (n) (let-values ([(x) n]) (begin (set! x (+ x 1)) x))))))))
  (define inst (instantiate-linklet lk '()))
  ((instance-variable-value inst 'g) 42)
  (test 42 instance-variable-value inst 'x))

;; A quoted mark key is an impersonated key object when the code is
;; compiled without being serialized; installing the mark runs the
;; key's interposition procedure while the variable is live. CS only:
;; the BC JIT installs a mark with a quoted key without running the
;; key's interposition procedure (so the expected re-entries do not
;; happen; the same with BC before these tests were added), and BC has
;; no local `set!` conversion to check.
(when (eq? 'chez-scheme (system-type 'vm))
  (define armed? #f)
  (define key (chaperone-continuation-mark-key
               (make-continuation-mark-key)
               (lambda (v) v)
               (lambda (v) (when armed? (set! armed? #f) (ls-cap!)) v)))
  (define f
    (eval `(lambda ()
             (let ([x 0])
               (set! x 1)
               (with-continuation-mark (quote ,key) 'v
                 (begin
                   (set! x (+ x 1))
                   (car (list x))))))))
  (test '(2 reenter 3 reenter-again 4) ls-run (lambda () (set! armed? #t) (f))))

;; A loop-local variable (mode B) and a closure that calls the loop
;; function: a break handler runs in the interrupted thread, possibly
;; inside `length`, and it can call the closure and then resume. The
;; loop body must then read the value that the handler's call assigned.
;; Where the break lands depends on timing, so the test checks only
;; that no run shows the handler's assignment being lost.
(let ()
  (define big (let loop ([i 0] [l '()]) (if (= i 1000000) l (loop (add1 i) (cons i l)))))
  (define seen #f)
  (define (f b)
    (let ([x 0])
      (letrec ([lp (lambda (i)
                     (set! x i)
                     (unsafe-set-box*! b 'mid)
                     (length big)
                     (unsafe-set-box*! b 'after)
                     x)])
        (call-with-exception-handler
         (lambda (e)
           (cond
             [(exn:break? e)
              (let ([s (unsafe-unbox* b)])
                (set! seen s)
                (lp 0)
                ((exn:break-continuation e)))]
             [else e]))
         (lambda () (parameterize-break #t (lp 1)))))))
  (define lost 0)
  (define hits 0)
  (define stop? #f)
  (define t
    (thread
     (lambda ()
       (parameterize-break #f
         (let loop ([n 0])
           (when (and (< n 400) (< hits 3))
             (set! seen #f)
             (let ([r (f (box 'before))])
               (when (memq seen '(mid after))
                 (set! hits (add1 hits))
                 (unless (eqv? r 0) (set! lost (add1 lost)))))
             (loop (add1 n))))
         (set! stop? #t)))))
  (let loop ()
    (unless (or stop? (thread-dead? t))
      (sleep 0.002)
      (unless seen (break-thread t))
      (loop)))
  (test 0 values lost))

;; A continuation captured in the scope of the variable while the
;; variable is dead, and before an assignment, can be run a second
;; time while the first run is between that assignment and a read:
;; here by a break handler, which runs in the interrupted thread
;; during the `length` calls and then resumes it. The first run must
;; then read the value that the second run assigned. The break is
;; pending when the function is called, and the function enables
;; breaks with a mark; when the break is delivered elsewhere, the
;; handler finds no continuation and the test checks nothing.
(let ()
  (define big (let loop ([i 0] [l '()]) (if (= i 3000000) l (loop (add1 i) (cons i l)))))
  (define tag (make-continuation-prompt-tag 'local-set))
  (define kc #f)
  (define (save! k) (set! kc k))
  (define inner #f)
  (define (f v cell)
    (let ([x 0])
      (let ([n (call-with-composable-continuation (lambda (k) (save! k) 1) tag)])
        (set! x n)
        (with-continuation-mark break-enabled-key cell
          (begin
            (length v) (length v) (length v) (length v) (length v) (length v) (length v) (length v)
            (length v) (length v) (length v) (length v) (length v) (length v) (length v) (length v)
            (length v) (length v) (length v) (length v) (length v) (length v) (length v) (length v)))
        x)))
  (define r
    (call-with-continuation-prompt
     (lambda ()
       (call-with-exception-handler
        (lambda (e)
          (cond
            [(exn:break? e)
             (let ([k kc])
               (set! kc #f)
               (when k (set! inner (k 99))))
             ((exn:break-continuation e))]
            [else e]))
        (lambda ()
          (parameterize-break #f
            (break-thread (current-thread))
            (begin0
              (car (list (f big (make-thread-cell #t))))
              (with-handlers ([exn:break? void])
                (parameterize-break #t (sync/timeout 0 always-evt))))))))
     tag))
  (test #t 'second-run-assignment-seen (or (not inner) (eqv? r 99))))

;; A function of the same module that calls its argument is not
;; capture-free, so a call of it with the variable in scope keeps the
;; shared location; a function that only computes does not matter
(let ()
  (eval `(module local-set-calls racket/base
           (provide f g)
           (define (call-it p) (p))
           (define (sq v) (* v v))
           (define (f p)
             (let ([x 0])
               (set! x 1)
               (call-it p)
               (set! x (+ x 1))
               x))
           (define (g v)
             (let ([x v])
               (set! x (sq x))
               (set! x (+ (sq x) 1))
               x))))
  (define f (dynamic-require ''local-set-calls 'f))
  (define g (dynamic-require ''local-set-calls 'g))
  (test '(2 reenter 3 reenter-again 4) ls-run (lambda () (f ls-cap!)))
  (test 82 g 3))

;; An error-raising primitive counts as running no other code, because
;; control cannot come back from it: a handler that returns a value
;; has that value raised, and a continuation captured by a handler
;; cannot be applied afterward
(let ()
  (define after 0)
  (define (f)
    (raise-argument-error 'f "real?" 'x)
    (set! after (add1 after)))
  (test 'handler-value 'handler-returns
        (with-handlers ([(lambda (e) #t) (lambda (e) e)])
          (call-with-exception-handler (lambda (e) 'handler-value) f)))
  (define (reenter-handler-continuation)
    (define k #f)
    (define tries 0)
    (let ([r (call/cc
              (lambda (esc)
                (call-with-exception-handler
                 (lambda (e) (call/cc (lambda (c) (set! k c) (esc 'escaped))))
                 f)))])
      (set! tries (add1 tries))
      (when (< tries 2) (k 'again))
      r))
  (err/rt-test (reenter-handler-continuation) exn:fail:contract:continuation?)
  (test 0 values after))

;; The conversion inserts calls of `void`; in direct linklet input, an
;; import can have that name
(let ()
  (define lk
    (compile-linklet
     '(linklet ((void)) (f)
        (define-values (f)
          (lambda (a) (let-values ([(x) a]) (list (set! x 2) (void))))))))
  (define inst (instantiate-linklet
                lk
                (list (make-instance 'in #f 'constant 'void (lambda () 'mine)))))
  (test (list (void) 'mine) (instance-variable-value inst 'f) 1))

(report-errs)
