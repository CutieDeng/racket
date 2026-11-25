#lang racket/base
(require "wrap.rkt"
         "match.rkt"
         "known.rkt"
         "find-known.rkt"
         "gensym.rkt")

(provide eliminate-local-set!)

;; Rewrites `set!`s on some local variables into fresh `let-values`
;; bindings, so that the variable is not treated as mutable (which
;; would force it into a heap-allocated box and block flonum unboxing).
;; The pass works on a linklet body form before it is schemified.
;;
;; The one rewriting rule is
;;
;;    (begin e ... (set! x rhs) s ...)
;;    => (begin e ... (let-values ([(x2) rhs]) s* ...))
;;
;; where `s*` is `s` with `x` renamed to `x2`. A `set!` whose value is
;; never read afterward --- which is the only kind allowed outside of
;; a sequence --- turns into `rhs` followed by `(void)`.
;;
;; A variable `x` is converted only when all of the following hold:
;;
;;  * `x` is bound by a single-identifier `let-values` clause, its
;;    name is bound only once in the form, and neither its initial
;;    value nor any assigned value is an immediate `lambda`;
;;
;;  * for every `set!` of `x`, either `x` is dead afterward, or the
;;    `set!` is an element of a sequence (a `begin`, a body, or the
;;    tail of a `begin0`) and `x` is dead when that sequence
;;    completes --- so no join of definitions is needed;
;;
;;  * `x` is not used with `#%variable-reference`;
;;
;;  * no application in the scope of `x` (the body of its binding
;;    form, including nested functions) might call arbitrary code,
;;    other than a call of the mode-B loop function described below
;;    --- because arbitrary code can capture a continuation, and
;;    running that continuation more than once would expose the
;;    difference between one shared location and per-assignment
;;    bindings. It is not enough for `x` to be dead after such an
;;    application: a continuation captured while `x` is dead and
;;    before an assignment can be applied by another thread, or by
;;    a break handler that then resumes the interrupted computation,
;;    while the first run is between that assignment and a read of
;;    `x`; with one shared location, the first run then reads the
;;    value that the second run assigned. A continuation captured
;;    before the binding form is entered is no problem, since each
;;    run of the binding form gets a location of its own;
;;
;;  * either (mode A) no `lambda` refers to `x`, or (mode B) all
;;    references and assignments are immediately in the body of one
;;    `letrec-values`-bound `lambda` that is used only in application
;;    position, and only in its own body or directly in the function
;;    that creates it, that is created in the same function as `x`,
;;    and that always assigns `x` before reading it. In mode B, the
;;    outer binding of `x` is dropped. A call of the loop function
;;    from any other `lambda` disqualifies it, even though that is
;;    not a use as a value: such a closure can be called while the
;;    loop body is between an assignment and a read, without any
;;    application in the loop body calling it. A break handler runs
;;    in the interrupted thread at a point inside a primitive and
;;    can resume it; another thread can run at any point.
;;
;; "Might call arbitrary code" is decided by default-deny: an
;; application is safe only in these cases:
;;
;;  * the function is a primitive listed in `safe-primitives`;
;;
;;  * the function is a primitive whose shape is folding (but not
;;    pure-and-folding), an unsafe folding operation, or one with an
;;    unsafe variant --- the members of those shapes are number and
;;    character operations and operations that reject impersonators;
;;
;;  * the function is defined or imported as a structure constructor
;;    or predicate, or as an accessor or mutator of an authentic
;;    structure type.
;;
;; No other shape of a primitive qualifies, because the primitive
;; table's shapes do not promise that no other code runs: there are
;; `known-procedure/no-prompt` primitives that run a security guard, a
;; procedure argument, or a continuation-mark-key interposition
;; procedure; `known-procedure/succeeds` primitives that run a
;; structure, vector, or hash-table interposition procedure;
;; `known-procedure/pure/folding` primitives that run a structure
;; interposition or property procedure; and primitive parameters that
;; run a security guard when read. A `with-continuation-mark` form
;; counts as a call when its key is not known to be authentic, since
;; installing a mark with an impersonated key runs an interposition
;; procedure. A quoted key is not enough: code that is compiled
;; without being serialized can have an impersonated key object as
;; the quoted value.

;; Primitives outside the accepted shapes that run no code other than
;; their own: no procedure arguments, no guards, no ports or paths, no
;; continuation marks, and no interposition for an impersonator
;; argument
(define safe-primitives
  (for/hasheq ([s (in-list '(car cdr caar cadr cdar cddr
                             caaar caadr cadar caddr cdaar cdadr cddar cdddr
                             cadddr cddddr
                             length list-ref list-tail append reverse assq assv
                             values quotient/remainder integer-sqrt/remainder
                             vector-length make-vector
                             flvector-ref flvector-set! make-flvector
                             fxvector-ref fxvector-set! make-fxvector
                             string-length string-ref string-set! make-string
                             substring string-append string-copy
                             string=? string<? string<=? string>? string>=?
                             make-bytes subbytes bytes-append bytes-copy
                             bytes=? bytes<? bytes>?
                             symbol->string string->symbol
                             eq-hash-code eqv-hash-code
                             current-milliseconds current-seconds
                             current-inexact-milliseconds
                             current-inexact-monotonic-milliseconds
                             current-gc-milliseconds
                             current-process-milliseconds
                             unsafe-car unsafe-cdr unsafe-list-ref unsafe-list-tail
                             unsafe-mcar unsafe-mcdr unsafe-set-mcar! unsafe-set-mcdr!
                             unsafe-vector*-length unsafe-vector*-ref unsafe-vector*-set!
                             unsafe-unbox* unsafe-set-box*!
                             unsafe-string-length unsafe-string-ref unsafe-string-set!
                             unsafe-bytes-length unsafe-bytes-ref unsafe-bytes-set!
                             unsafe-flvector-ref unsafe-flvector-set!
                             unsafe-f64vector-ref unsafe-f64vector-set!
                             unsafe-struct*-ref unsafe-struct*-set!
                             cons list list* vector vector-immutable
                             box box-immutable mcons void
                             not eq? eqv? null? pair? mpair? list-pair?
                             vector? box? symbol? keyword? string? bytes? char?
                             boolean? void? procedure? eof-object?
                             number? real? rational? integer? exact-integer?
                             exact-nonnegative-integer? exact-positive-integer?
                             fixnum? flonum? single-flonum? inexact-real?
                             flvector? fxvector?))])
    (values s #t)))

;; Bound on the number of variables converted per form, since the
;; liveness check is run once per candidate variable
(define MAX-CANDIDATES 16)

(struct cand (id
              bind-lam               ; token for enclosing function at the binding
              bodys                  ; body of the binding `let-values`
              [set!ed? #:mutable]
              [bad? #:mutable]
              [occ-lam #:mutable]    ; 'none, token for enclosing function, or 'multi
              [mode #:mutable]       ; #f, 'a, or 'b
              [loop #:mutable]))     ; in mode 'b, a `loop`

(struct loop (id
              bodys                  ; body of the `lambda`
              parent-lam             ; token for function enclosing the `letrec-values`
              [escapes? #:mutable]))

;; `top-names` holds the linklet's imported, exported and defined
;; names: a local binding with one of those names is not a candidate,
;; since variables are identified by symbol here (names from the
;; expander are distinct, but direct linklet input need not be)
(define (eliminate-local-set! v prim-knowns knowns imports mutated top-names)
  (eliminate v prim-knowns knowns imports mutated (or top-names (hasheq))))

(define (eliminate v prim-knowns knowns imports mutated top-names)
  (cond
    [(not (has-set!? v)) v]
    ;; The rewrite inserts calls of `void`, which must be the primitive
    [(hash-ref top-names 'void #f) v]
    [else
     (define cands (make-hasheq))     ; symbol -> cand
     (define order (box null))        ; candidate symbols, latest first
     (define loops (make-hasheq))     ; symbol -> loop
     (define lam->loop (make-hasheq)) ; lambda form -> loop
     (define bound (make-hasheq))     ; symbol -> #t, for every local binding
     (define dups (make-hasheq))      ; symbol -> #t, when bound more than once
     (collect! v cands order loops lam->loop bound dups top-names)
     ;; Candidates in source order, so that the ones taken when there are
     ;; more than `MAX-CANDIDATES` do not depend on hashing of (uninterned)
     ;; symbols, which follows object addresses
     (define accepted
       (for/fold ([accepted (hasheq)]) ([id (in-list (reverse (unbox order)))]
                                        #:when (< (hash-count accepted) MAX-CANDIDATES))
         (define c (hash-ref cands id))
         (cond
           [(and (cand-set!ed? c)
                 (not (cand-bad? c))
                 (not (hash-ref dups id #f))
                 (select-mode! c lam->loop dups)
                 (live-ok? c bound top-names prim-knowns knowns imports mutated))
            (hash-set accepted id c)]
           [else accepted])))
     (cond
       [(zero? (hash-count accepted)) v]
       [(hash-ref bound 'void #f) v]
       [else (rewrite v accepted)])]))

;; ----------------------------------------

(define (has-set!? v)
  (define (any? l) (for/or ([e (in-list l)]) (has-set!? e)))
  (match v
    [`(define-values ,_ ,rhs) (has-set!? rhs)]
    [`(lambda ,_ ,body ...) (any? body)]
    [`(case-lambda [,_ ,bodys ...] ...) (for/or ([body (in-list bodys)]) (any? body))]
    [`(quote ,_) #f]
    [`(let-values ([,_ ,rhss] ...) ,bodys ...) (or (any? rhss) (any? bodys))]
    [`(letrec-values ([,_ ,rhss] ...) ,bodys ...) (or (any? rhss) (any? bodys))]
    [`(if ,tst ,thn ,els) (or (has-set!? tst) (has-set!? thn) (has-set!? els))]
    [`(with-continuation-mark ,key ,val ,body) (or (has-set!? key) (has-set!? val) (has-set!? body))]
    [`(begin ,exps ...) (any? exps)]
    [`(begin-unsafe ,exps ...) (any? exps)]
    [`(begin0 ,exps ...) (any? exps)]
    [`(set! ,_ ,_) #t]
    [`(#%variable-reference . ,_) #f]
    [`(#%foreign-inline . ,_) #f]
    [`(,rator ,exps ...) (or (has-set!? rator) (any? exps))]
    [`,_ #f]))

(define (immediate-lambda? v)
  (match v
    [`(lambda . ,_) #t]
    [`(case-lambda . ,_) #t]
    [`,_ #f]))

;; ----------------------------------------
;; Collect candidate variables and loops

(define (collect! top-v cands order loops lam->loop bound dups top-names)
  (define (bind! id)
    (define s (unwrap id))
    (when (or (hash-ref bound s #f)
              (hash-ref top-names s #f))
      (hash-set! dups s #t))
    (hash-set! bound s #t))
  (define (bind-formals! formals)
    (let loop ([f formals])
      (let ([f (unwrap f)])
        (cond
          [(pair? f) (bind! (car f)) (loop (cdr f))]
          [(null? f) (void)]
          [else (bind! f)]))))
  (define (note-occurrence! c lam)
    (define occ (cand-occ-lam c))
    (set-cand-occ-lam! c (cond
                           [(eq? occ 'none) lam]
                           [(eq? occ lam) lam]
                           [else 'multi])))
  ;; `lam` is a token for the enclosing function, and `rator?` indicates
  ;; that the result is immediately applied
  (define (walk-seq es lam rator?)
    (let loop ([es es])
      (cond
        [(null? es) (void)]
        [(null? (cdr es)) (walk (car es) lam rator?)]
        [else
         (walk (car es) lam #f)
         (loop (cdr es))])))
  (define (walk v lam rator?)
    (match v
      [`(lambda ,formals ,body ...)
       (bind-formals! formals)
       (walk-seq body v #f)]
      [`(case-lambda [,formalss ,bodys ...] ...)
       (for ([formals (in-list formalss)]
             [body (in-list bodys)])
         (bind-formals! formals)
         (walk-seq body v #f))]
      [`(quote ,_) (void)]
      [`(let-values ([,idss ,rhss] ...) ,bodys ...)
       (for ([rhs (in-list rhss)])
         (walk rhs lam #f))
       (for ([ids (in-list idss)]
             [rhs (in-list rhss)])
         (define l (unwrap-list ids))
         (for ([id (in-list l)])
           (bind! id))
         (when (and (pair? l) (null? (cdr l)))
           (define s (unwrap (car l)))
           (unless (hash-ref cands s #f)
             (set-box! order (cons s (unbox order))))
           (hash-set! cands s (cand s lam bodys #f (immediate-lambda? rhs) 'none #f #f))))
       (walk-seq bodys lam rator?)]
      [`(letrec-values ([,idss ,rhss] ...) ,bodys ...)
       (for ([ids (in-list idss)]
             [rhs (in-list rhss)])
         (define l (unwrap-list ids))
         (for ([id (in-list l)])
           (bind! id))
         (when (and (pair? l) (null? (cdr l)))
           (match rhs
             [`(lambda ,_ ,body ...)
              (define s (unwrap (car l)))
              (define lp (loop s body lam #f))
              (hash-set! loops s lp)
              (hash-set! lam->loop rhs lp)]
             [`,_ (void)])))
       (for ([rhs (in-list rhss)])
         (walk rhs lam #f))
       (walk-seq bodys lam rator?)]
      [`(if ,tst ,thn ,els)
       (walk tst lam #f)
       (walk thn lam #f)
       (walk els lam #f)]
      [`(with-continuation-mark ,key ,val ,body)
       (walk key lam #f)
       (walk val lam #f)
       (walk body lam #f)]
      [`(begin ,exps ...)
       (walk-seq exps lam rator?)]
      [`(begin-unsafe ,exps ...)
       (walk-seq exps lam rator?)]
      [`(begin0 ,exp ,exps ...)
       (walk exp lam #f)
       (walk-seq exps lam #f)]
      [`(set! ,id ,rhs)
       (define s (unwrap id))
       (define c (hash-ref cands s #f))
       (when c
         (set-cand-set!ed?! c #t)
         (note-occurrence! c lam)
         (when (immediate-lambda? rhs)
           (set-cand-bad?! c #t)))
       (define lp (hash-ref loops s #f))
       (when lp (set-loop-escapes?! lp #t))
       (walk rhs lam #f)]
      [`(#%variable-reference . ,rest)
       (define r (unwrap rest))
       (when (pair? r)
         (define s (unwrap (car r)))
         (define c (hash-ref cands s #f))
         (when c (set-cand-bad?! c #t))
         (define lp (hash-ref loops s #f))
         (when lp (set-loop-escapes?! lp #t)))]
      [`(#%foreign-inline . ,_) (void)]
      [`(,rator ,exps ...)
       (walk rator lam #t)
       (for ([exp (in-list exps)])
         (walk exp lam #f))]
      [`,_
       (define s (unwrap v))
       (when (symbol? s)
         (define c (hash-ref cands s #f))
         (when c (note-occurrence! c lam))
         (define lp (hash-ref loops s #f))
         (when lp
           ;; Allowed only as a call from the loop's own body or from
           ;; the function that creates the loop
           (unless (and rator?
                        (or (eq? lam (loop-parent-lam lp))
                            (eq? (hash-ref lam->loop lam #f) lp)))
             (set-loop-escapes?! lp #t))))]))
  (match top-v
    [`(define-values ,_ ,rhs) (walk rhs 'top #f)]
    [`,_ (walk top-v 'top #f)]))

;; Sets the candidate's mode and returns #t if it has one
(define (select-mode! c lam->loop dups)
  (define occ (cand-occ-lam c))
  (cond
    [(eq? occ (cand-bind-lam c))
     (set-cand-mode! c 'a)
     #t]
    [(hash-ref lam->loop occ #f)
     => (lambda (lp)
          (cond
            [(and (not (loop-escapes? lp))
                  (not (hash-ref dups (loop-id lp) #f))
                  (eq? (loop-parent-lam lp) (cand-bind-lam c)))
             (set-cand-mode! c 'b)
             (set-cand-loop! c lp)
             #t]
            [else #f]))]
    [else #f]))

;; ----------------------------------------
;; Liveness check for one candidate

(define (live-ok? c bound top-names prim-knowns knowns imports mutated)
  (define id (cand-id c))
  (define ok? #t)
  (define (fail!) (set! ok? #f))
  ;; A primitive, as long as no local variable or linklet-level
  ;; name shadows it
  (define (primitive-known u)
    (and (not (hash-ref bound u #f))
         (not (hash-ref top-names u #f))
         (hash-ref prim-knowns u #f)))
  (define (capture-point? rator n-args)
    (define u (unwrap rator))
    (not (and (symbol? u)
              (not (hash-ref bound u #f))
              (not (and (hash-ref top-names u #f)
                        (hash-ref prim-knowns u #f)))
              (let ([pk (primitive-known u)])
                (cond
                  [pk
                   (or (hash-ref safe-primitives u #f)
                       (known-procedure/folding? pk)
                       (known-procedure/then-pure/folding-unsafe? pk)
                       (known-procedure/has-unsafe? pk))]
                  [else
                   ;; `find-known` follows a copy of a primitive to the
                   ;; primitive table, but no primitive has one of the
                   ;; shapes accepted here
                   (let ([k (find-known u prim-knowns knowns imports mutated)])
                     (or (known-constructor? k)
                         (known-predicate? k)
                         (and (known-field-accessor? k)
                              (known-field-accessor-authentic? k))
                         (and (known-field-mutator? k)
                              (known-field-mutator-authentic? k))))])))))
  ;; A key that is a symbol, number, or similar datum, or a primitive
  ;; key such as `parameterization-key`, cannot be impersonated
  (define (plain-datum? d)
    (or (symbol? d) (number? d) (char? d) (string? d) (bytes? d)
        (boolean? d) (keyword? d) (null? d)))
  (define (authentic-mark-key? key)
    (match key
      [`(quote ,d) (plain-datum? (unwrap d))]
      [`,_ (let ([u (unwrap key)])
             (cond
               [(symbol? u) (known-authentic? (primitive-known u))]
               [else (plain-datum? u)]))]))
  (define (set!-of-id? e)
    (match e
      [`(set! ,sid ,_) (eq? (unwrap sid) id)]
      [`,_ #f]))
  ;; Each function takes whether `id` is live afterward and returns
  ;; whether `id` is live before
  (define (live-list es after)
    (cond
      [(null? es) after]
      [else (live (car es) (live-list (cdr es) after))]))
  (define (live-seq es after)
    (when (and after
               (for/or ([e (in-list es)]) (set!-of-id? e)))
      ;; would need a join after the sequence
      (fail!))
    (let loop ([es es])
      (cond
        [(null? es) after]
        [(set!-of-id? (car es))
         ;; a statement: later elements will see a new binding
         (let ([rest-live (loop (cdr es))])
           (match (car es)
             [`(set! ,_ ,rhs) (live rhs #f)]))]
        [else (live (car es) (loop (cdr es)))])))
  (define (live v after)
    (match v
      [`(lambda . ,_) after]
      [`(case-lambda . ,_) after]
      [`(quote ,_) after]
      [`(let-values ([,_ ,rhss] ...) ,bodys ...)
       (live-list rhss (live-seq bodys after))]
      [`(letrec-values ([,_ ,rhss] ...) ,bodys ...)
       (live-list rhss (live-seq bodys after))]
      [`(if ,tst ,thn ,els)
       (let ([thn-live (live thn after)]
             [els-live (live els after)])
         (live tst (or thn-live els-live)))]
      [`(with-continuation-mark ,key ,val ,body)
       (let ([body-live (live body after)])
         ;; installing the mark can run an interposition procedure
         ;; after `key` and `val` are evaluated and before `body`
         (when (and body-live (not (authentic-mark-key? key)))
           (fail!))
         (live key (live val body-live)))]
      [`(begin ,exps ...)
       (live-seq exps after)]
      [`(begin-unsafe ,exps ...)
       (live-seq exps after)]
      [`(begin0 ,exp ,exps ...)
       (live exp (live-seq exps after))]
      [`(set! ,sid ,rhs)
       (cond
         [(eq? (unwrap sid) id)
          ;; not a statement, so the assigned value must never be read
          (when after (fail!))
          (live rhs #f)]
         [else (live rhs after)])]
      [`(#%variable-reference . ,_) after]
      [`(#%foreign-inline . ,_) after]
      [`(,rator ,exps ...)
       (when (and after (capture-point? rator (length exps)))
         (fail!))
       (live rator (live-list exps after))]
      [`,_
       (if (eq? (unwrap v) id)
           #t
           after)]))
  ;; Checks that nothing in the scope of the variable can capture a
  ;; continuation. Nested functions are included without regard to
  ;; where they are called.
  (define lp-id (and (cand-loop c) (loop-id (cand-loop c))))
  (define (capture-free? v)
    (match v
      [`(lambda ,_ ,body ...) (capture-free-list? body)]
      [`(case-lambda [,_ ,bodys ...] ...)
       (for/and ([body (in-list bodys)])
         (capture-free-list? body))]
      [`(quote ,_) #t]
      [`(let-values ([,_ ,rhss] ...) ,bodys ...)
       (and (capture-free-list? rhss) (capture-free-list? bodys))]
      [`(letrec-values ([,_ ,rhss] ...) ,bodys ...)
       (and (capture-free-list? rhss) (capture-free-list? bodys))]
      [`(if ,tst ,thn ,els)
       (and (capture-free? tst) (capture-free? thn) (capture-free? els))]
      [`(with-continuation-mark ,key ,val ,body)
       (and (authentic-mark-key? key)
            (capture-free? key) (capture-free? val) (capture-free? body))]
      [`(begin ,exps ...) (capture-free-list? exps)]
      [`(begin-unsafe ,exps ...) (capture-free-list? exps)]
      [`(begin0 ,exps ...) (capture-free-list? exps)]
      [`(set! ,_ ,rhs) (capture-free? rhs)]
      [`(#%variable-reference . ,_) #t]
      [`(#%foreign-inline . ,_) #f]
      [`(,rator ,exps ...)
       (and (or (and lp-id (loop-rator? rator))
                (not (capture-point? rator (length exps))))
            (capture-free? rator)
            (capture-free-list? exps))]
      [`,_ #t]))
  ;; The loop function as an operator: its name, or a binding form or
  ;; sequence that ends with its name, as in the expansion of a named
  ;; `let`, `((letrec-values ([(loop) (lambda ....)]) loop) arg ...)`
  (define (loop-rator? rator)
    (match rator
      [`(letrec-values ,_ ,bodys ...) (loop-rator? (last-of bodys))]
      [`(let-values ,_ ,bodys ...) (loop-rator? (last-of bodys))]
      [`(begin ,exps ...) (loop-rator? (last-of exps))]
      [`,_ (eq? (unwrap rator) lp-id)]))
  (define (last-of es)
    (if (null? (cdr es)) (car es) (last-of (cdr es))))
  (define (capture-free-list? es)
    (for/and ([e (in-list es)])
      (capture-free? e)))
  (unless (capture-free-list? (cand-bodys c))
    (fail!))
  (case (cand-mode c)
    [(a)
     (live-seq (cand-bodys c) #f)
     ok?]
    [else
     ;; must be dead on entry to the loop body
     (define entry-live (live-seq (loop-bodys (cand-loop c)) #f))
     (and ok? (not entry-live))]))

;; ----------------------------------------
;; Rewrite

(define (rewrite top-v accepted)
  (define ok? #t) ; set to #f for an unexpected shape, which abandons the rewrite
  ;; `env` has a key for each accepted variable that is in scope, and
  ;; the value is #f until an assignment in a loop provides a binding;
  ;; an assignment out of scope is to some other variable with the
  ;; same name, which the collection pass should have ruled out
  (define (accepted-set! e env)
    (match e
      [`(set! ,id ,_) (let ([s (unwrap id)])
                        (and (hash-ref accepted s #f)
                             (cond
                               [(hash-has-key? env s) s]
                               [else
                                (set! ok? #f)
                                #f])))]
      [`,_ #f]))
  (define (set!-rhs e)
    (match e
      [`(set! ,_ ,rhs) rhs]))
  (define (rw-list es env)
    (cond
      [(null? es) es]
      [else
       (define a (rw (car es) env))
       (define d (rw-list (cdr es) env))
       (if (and (eq? a (car es)) (eq? d (cdr es)))
           es
           (cons a d))]))
  (define (rw-seq es env)
    (cond
      [(null? es) es]
      [(accepted-set! (car es) env)
       => (lambda (s)
            (define e (car es))
            (define new-rhs (rw (set!-rhs e) env))
            (cond
              [(null? (cdr es))
               ;; bound to an unused variable, not just evaluated, so that
               ;; a right-hand side with other than one value is still an
               ;; error
               (list (reannotate
                      e
                      `(let-values ([(,(deterministic-gensym s)) ,new-rhs])
                         (void))))]
              [else
               (define new-id (deterministic-gensym s))
               (list (reannotate
                      e
                      `(let-values ([(,new-id) ,new-rhs])
                         ,@(rw-seq (cdr es) (hash-set env s new-id)))))]))]
      [else
       (define a (rw (car es) env))
       (define d (rw-seq (cdr es) env))
       (if (and (eq? a (car es)) (eq? d (cdr es)))
           es
           (cons a d))]))
  (define (rw v env)
    (match v
      [`(lambda ,formals ,body ...)
       (define new-body (rw-seq body env))
       (if (eq? new-body body)
           v
           (reannotate v `(lambda ,formals ,@new-body)))]
      [`(case-lambda [,formalss ,bodys ...] ...)
       (define new-bodys (for/list ([body (in-list bodys)])
                           (rw-seq body env)))
       (if (for/and ([new-body (in-list new-bodys)]
                     [body (in-list bodys)])
             (eq? new-body body))
           v
           (reannotate v `(case-lambda ,@(for/list ([formals (in-list formalss)]
                                                    [new-body (in-list new-bodys)])
                                           `[,formals ,@new-body]))))]
      [`(quote ,_) v]
      [`(let-values ([,idss ,rhss] ...) ,bodys ...)
       (define new-rhss (rw-list rhss env))
       (define-values (rev-clauses new-env changed?)
         (for/fold ([rev-clauses null] [new-env env] [changed? #f]) ([ids (in-list idss)]
                                                                      [rhs (in-list rhss)]
                                                                      [new-rhs (in-list new-rhss)])
           (define l (unwrap-list ids))
           (define s (and (pair? l) (null? (cdr l)) (unwrap (car l))))
           (define c (and s (hash-ref accepted s #f)))
           (cond
             [(not c)
              (values (cons `[,ids ,new-rhs] rev-clauses) new-env changed?)]
             [(eq? (cand-mode c) 'a)
              (define new-id (deterministic-gensym s))
              (values (cons `[(,new-id) ,new-rhs] rev-clauses)
                      (hash-set new-env s new-id)
                      #t)]
             [(trivial? rhs)
              (values rev-clauses (hash-set new-env s #f) #t)]
             [else
              ;; keep the single-value check of the binding
              (values (cons `[(,(deterministic-gensym s)) ,new-rhs] rev-clauses)
                      (hash-set new-env s #f)
                      #t)])))
       (define new-bodys (rw-seq bodys new-env))
       (if (and (not changed?)
                (eq? new-rhss rhss)
                (eq? new-bodys bodys))
           v
           (reannotate v `(let-values ,(reverse rev-clauses) ,@new-bodys)))]
      [`(letrec-values ([,idss ,rhss] ...) ,bodys ...)
       (define new-rhss (rw-list rhss env))
       (define new-bodys (rw-seq bodys env))
       (if (and (eq? new-rhss rhss)
                (eq? new-bodys bodys))
           v
           (reannotate v `(letrec-values ,(for/list ([ids (in-list idss)]
                                                     [new-rhs (in-list new-rhss)])
                                            `[,ids ,new-rhs])
                            ,@new-bodys)))]
      [`(if ,tst ,thn ,els)
       (define new-tst (rw tst env))
       (define new-thn (rw thn env))
       (define new-els (rw els env))
       (if (and (eq? new-tst tst) (eq? new-thn thn) (eq? new-els els))
           v
           (reannotate v `(if ,new-tst ,new-thn ,new-els)))]
      [`(with-continuation-mark ,key ,val ,body)
       (define new-key (rw key env))
       (define new-val (rw val env))
       (define new-body (rw body env))
       (if (and (eq? new-key key) (eq? new-val val) (eq? new-body body))
           v
           (reannotate v `(with-continuation-mark ,new-key ,new-val ,new-body)))]
      [`(begin ,exps ...)
       (define new-exps (rw-seq exps env))
       (if (eq? new-exps exps)
           v
           (reannotate v `(begin ,@new-exps)))]
      [`(begin-unsafe ,exps ...)
       (define new-exps (rw-seq exps env))
       (if (eq? new-exps exps)
           v
           (reannotate v `(begin-unsafe ,@new-exps)))]
      [`(begin0 ,exp ,exps ...)
       (define new-exp (rw exp env))
       (define new-exps (rw-seq exps env))
       (if (and (eq? new-exp exp) (eq? new-exps exps))
           v
           (reannotate v `(begin0 ,new-exp ,@new-exps)))]
      [`(set! ,id ,rhs)
       (define new-rhs (rw rhs env))
       (cond
         [(and (hash-ref accepted (unwrap id) #f)
               (not (hash-has-key? env (unwrap id))))
          ;; out of scope: some other variable with the same name
          (set! ok? #f)
          v]
         [(hash-ref accepted (unwrap id) #f)
          ;; not in a sequence, so the liveness check has established
          ;; that the assigned value is never read; bound to an unused
          ;; variable to keep the single-value check of `set!`
          (reannotate v `(let-values ([(,(deterministic-gensym (unwrap id))) ,new-rhs])
                           (void)))]
         [(eq? new-rhs rhs) v]
         [else (reannotate v `(set! ,id ,new-rhs))])]
      [`(#%variable-reference . ,_) v]
      [`(#%foreign-inline . ,_) v]
      [`(,rator ,exps ...)
       (define new-rator (rw rator env))
       (define new-exps (rw-list exps env))
       (if (and (eq? new-rator rator) (eq? new-exps exps))
           v
           (reannotate v `(,new-rator ,@new-exps)))]
      [`,_
       (define s (unwrap v))
       (cond
         [(and (symbol? s) (hash-ref accepted s #f))
          (define new-id (hash-ref env s #f))
          (cond
            [new-id (reannotate v new-id)]
            [else
             ;; a read that no assignment dominates; the liveness
             ;; check should have rejected it
             (set! ok? #f)
             v])]
         [else v])]))
  (define new-v
    (match top-v
      [`(define-values ,ids ,rhs)
       (define new-rhs (rw rhs (hasheq)))
       (if (eq? new-rhs rhs)
           top-v
           (reannotate top-v `(define-values ,ids ,new-rhs)))]
      [`,_ (rw top-v (hasheq))]))
  (if ok?
      new-v
      top-v))

;; An expression that has no effect and can be dropped
(define (trivial? v)
  (match v
    [`(quote ,_) #t]
    [`,_ (let ([u (unwrap v)])
           (not (or (pair? u) (symbol? u))))]))
