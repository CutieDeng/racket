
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
         (only-in racket/linklet
                  compile-linklet instantiate-linklet instance-variable-value))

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

(report-errs)
