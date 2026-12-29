#lang racket/base
(require "wrap.rkt"
         "match.rkt"
         "known.rkt"
         "import.rkt"
         "find-known.rkt"
         "mutated-state.rkt")

(provide make-capture-checker
         call-may-capture?
         application-may-capture?
         authentic-mark-key?
         capture-free-forms?
         infer-capture-free-definitions)

;; "Capture-free" analysis, used by the local `set!` conversion in
;; "local-set.rkt".
;;
;; A call is capture-free when no continuation that is captured during
;; the call can later make the call return: nothing that the call runs
;; can capture a continuation and keep it, or else the call never
;; returns. Code that contains only capture-free calls cannot be
;; re-entered or run a second time from the middle.
;;
;; A call is capture-free only in these cases:
;;
;;  * the function is a primitive listed in `safe-primitives`;
;;
;;  * the function is a primitive whose shape is folding (but not
;;    pure-and-folding), an unsafe folding operation, or one with an
;;    unsafe variant --- the members of those shapes are number and
;;    character operations and operations that reject impersonators;
;;
;;  * the function is a primitive listed in `no-return-primitives`:
;;    it raises an exception with `raise` in barrier mode. A handler
;;    cannot return to the call; when it returns a value, that value
;;    is raised in turn. A continuation captured by a handler cannot
;;    be applied later, and a composable one cannot be captured there.
;;    Code that such a primitive runs before raising (to print a
;;    value, say) can capture a continuation, but running that
;;    continuation ends in the same `raise`;
;;
;;  * the function is defined in the enclosing linklet by a `lambda`
;;    or `case-lambda` whose body contains only capture-free calls,
;;    and the definition is never assigned, as determined by
;;    `infer-capture-free-definitions`;
;;
;;  * the function is imported with a `known-procedure/capture-free`
;;    record, which the exporting linklet provides for a definition
;;    of the previous kind;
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
                             list? length list-ref list-tail append reverse assq assv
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
                             flvector? fxvector?
                             variable-reference-from-unsafe?))])
    (values s #t)))

;; Primitives that always raise an exception through `raise` in
;; barrier mode; the primitive's shape must also be
;; `known-procedure/no-return`
(define no-return-primitives
  (for/hasheq ([s (in-list '(error
                             raise-argument-error raise-argument-error*
                             raise-arguments-error raise-arguments-error*
                             raise-range-error raise-range-error*
                             raise-type-error raise-mismatch-error
                             raise-result-error raise-result-error*))])
    (values s #t)))

;; `local?` : symbol -> boolean, for a name with a local binding
;; `top-names` : symbol -> #t, for each imported, exported or defined name
;; `defn-ok?` : symbol -> boolean, for a definition of the enclosing
;;   linklet that is capture-free
(struct capture-checker (local? top-names prim-knowns knowns imports mutated defn-ok?)
  #:authentic)

(define (make-capture-checker local? top-names prim-knowns knowns imports mutated defn-ok?)
  (capture-checker local? top-names prim-knowns knowns imports mutated defn-ok?))

;; A primitive, as long as no local variable or linklet-level name
;; shadows it
(define (primitive-known ck u)
  (and (not ((capture-checker-local? ck) u))
       (not (hash-ref (capture-checker-top-names ck) u #f))
       (hash-ref (capture-checker-prim-knowns ck) u #f)))

;; Reports whether an application of `rator` might not be capture-free
(define (call-may-capture? ck rator)
  (define u (unwrap rator))
  (not (and (symbol? u)
            (not ((capture-checker-local? ck) u))
            (let ([pk (hash-ref (capture-checker-prim-knowns ck) u #f)]
                  [top? (hash-ref (capture-checker-top-names ck) u #f)])
              (cond
                [(and pk top?)
                 ;; a linklet-level name that is also a primitive's
                 ;; name: the tables do not say which one is meant
                 #f]
                [pk
                 (or (hash-ref safe-primitives u #f)
                     (and (hash-ref no-return-primitives u #f)
                          (known-procedure/no-return? pk))
                     (known-procedure/folding? pk)
                     (known-procedure/then-pure/folding-unsafe? pk)
                     (known-procedure/has-unsafe? pk))]
                [else
                 (define imports (capture-checker-imports ck))
                 (define mutated (capture-checker-mutated ck))
                 (or ((capture-checker-defn-ok? ck) u)
                     (let ([im (hash-ref imports u #f)])
                       (and im
                            (simple-mutated-state? (hash-ref mutated u #f))
                            (import-capture-free? im)))
                     ;; `find-known` follows a copy of a primitive to the
                     ;; primitive table, but no primitive has one of the
                     ;; shapes accepted here
                     (let ([k (find-known u
                                          (capture-checker-prim-knowns ck)
                                          (capture-checker-knowns ck)
                                          imports
                                          mutated)])
                       (struct-operation-known? k)))])))))

;; A constructor without a guard, a predicate, or an accessor or
;; mutator that rejects an impersonator
(define (struct-operation-known? k)
  (or (known-constructor? k)
      (known-predicate? k)
      (and (known-field-accessor? k)
           (known-field-accessor-authentic? k))
      (and (known-field-mutator? k)
           (known-field-mutator-authentic? k))))

;; Like `call-may-capture?`, but for an application with arguments
;; `exps`, so that `(apply f arg ...)` counts as a call of `f` only
(define (application-may-capture? ck rator exps)
  (and (call-may-capture? ck rator)
       (not (and (eq? (unwrap rator) 'apply)
                 (primitive-known ck 'apply)
                 (pair? exps)
                 (not (call-may-capture? ck (car exps)))))))

;; A key that is a symbol, number, or similar datum, or a primitive
;; key such as `parameterization-key`, cannot be impersonated
(define (plain-datum? d)
  (or (symbol? d) (number? d) (char? d) (string? d) (bytes? d)
      (boolean? d) (keyword? d) (null? d)))

(define (authentic-mark-key? ck key)
  (match key
    [`(quote ,d) (plain-datum? (unwrap d))]
    [`,_ (let ([u (unwrap key)])
           (cond
             [(symbol? u) (known-authentic? (primitive-known ck u))]
             [else (plain-datum? u)]))]))

;; Checks that every application in `es` is capture-free. Nested
;; functions are included without regard to where they are called.
;; When `loop-id` is a symbol, an application of that name is allowed,
;; and so is an application of a binding form or sequence that ends
;; with it, as in the expansion of a named `let`:
;;  ((letrec-values ([(loop) (lambda ....)]) loop) arg ...)
(define (capture-free-forms? ck es loop-id)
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
       (and (authentic-mark-key? ck key)
            (capture-free? key) (capture-free? val) (capture-free? body))]
      [`(begin ,exps ...) (capture-free-list? exps)]
      [`(begin-unsafe ,exps ...) (capture-free-list? exps)]
      [`(begin0 ,exps ...) (capture-free-list? exps)]
      [`(set! ,_ ,rhs) (capture-free? rhs)]
      [`(#%variable-reference . ,_) #t]
      [`(#%foreign-inline . ,_) #f]
      [`(,rator ,exps ...)
       (and (or (and loop-id (loop-rator? rator))
                (not (application-may-capture? ck rator exps)))
            (capture-free? rator)
            (capture-free-list? exps))]
      [`,_ #t]))
  (define (loop-rator? rator)
    (match rator
      [`(letrec-values ,_ ,bodys ...) (loop-rator? (last-of bodys))]
      [`(let-values ,_ ,bodys ...) (loop-rator? (last-of bodys))]
      [`(begin ,exps ...) (loop-rator? (last-of exps))]
      [`,_ (eq? (unwrap rator) loop-id)]))
  (define (last-of es)
    (if (null? (cdr es)) (car es) (last-of (cdr es))))
  (define (capture-free-list? es)
    (for/and ([e (in-list es)])
      (capture-free? e)))
  (capture-free-list? es))

;; ----------------------------------------

;; Returns a table with a symbol key for each definition in the
;; linklet body `l` that has the form
;;   (define-values (id) (lambda ....))  or  (.... (case-lambda ....))
;; where `id` is never assigned and the function's body contains only
;; capture-free calls. Definitions can refer to each other in any
;; order: all candidates are assumed to qualify at first, and a
;; candidate is removed when it calls one that does not.
;;
;; The result is meaningful only when a definition cannot change
;; other than by `set!` in the linklet, so the caller must not use
;; this function for a linklet whose definitions are not constant.
;;
;; `knowns` has the information from `find-definitions` for the whole
;; body. It is consulted directly for structure operations, instead
;; of through `find-known`, because the mutated state of a definition
;; is not settled yet at this point; an assigned name is skipped.
(define (infer-capture-free-definitions l top-names prim-knowns knowns imports mutated)
  (define cands (make-hasheq)) ; id -> rhs
  ;; Only definitions directly in the body, which are the ones that
  ;; `find-definitions` and the mutation analysis look at
  (for ([form (in-list l)])
    (match form
      [`(define-values (,id) ,rhs)
       (when (lambda-form? rhs)
         (hash-set! cands (unwrap id) rhs))]
      [`,_ (void)]))
  (cond
    [(zero? (hash-count cands)) cands]
    [else
     (define assigned (make-hasheq))
     (for ([form (in-list l)])
       (collect-assigned! form assigned))
     (define (candidate? u)
       (and (hash-ref cands u #f)
            (not (hash-ref assigned u #f))))
     ;; First round: a candidate stays when each call is capture-free
     ;; or is a call of a candidate; record the latter as dependencies
     (define deps (make-hasheq)) ; id -> list of ids
     (for ([(id rhs) (in-hash cands)])
       (when (candidate? id)
         (define locals (make-hasheq))
         (collect-binders! rhs locals)
         (define called null)
         (define ck
           (make-capture-checker (lambda (u) (hash-ref locals u #f))
                                 top-names prim-knowns #hasheq() imports mutated
                                 (lambda (u)
                                   (or (and (candidate? u)
                                            (begin
                                              (set! called (cons u called))
                                              #t))
                                       (and (not (hash-ref assigned u #f))
                                            (struct-operation-known? (hash-ref knowns u #f)))))))
         (when (capture-free-forms? ck (list rhs) #f)
           (hash-set! deps id called))))
     ;; Remove each candidate that calls a removed one, following the
     ;; calls backward from the candidates that did not stay
     (define callers (make-hasheq)) ; id -> list of ids whose bodies call it
     (for ([(id called) (in-hash deps)])
       (for ([c (in-list called)])
         (hash-set! callers c (cons id (hash-ref callers c null)))))
     (let loop ([removed (for/list ([id (in-hash-keys cands)]
                                    #:unless (hash-ref deps id #f))
                           id)])
       (unless (null? removed)
         (loop (for/fold ([removed (cdr removed)]) ([caller (in-list (hash-ref callers (car removed) null))])
                 (cond
                   [(hash-ref deps caller #f)
                    (hash-remove! deps caller)
                    (cons caller removed)]
                   [else removed])))))
     (define result (make-hasheq))
     (for ([id (in-hash-keys deps)])
       (hash-set! result id #t))
     result]))

(define (lambda-form? v)
  (match v
    [`(lambda . ,_) #t]
    [`(case-lambda . ,_) #t]
    [`,_ #f]))

;; Records every name that is the target of a `set!`, without regard
;; to scope
(define (collect-assigned! v assigned)
  (let loop ([v v])
    (define u (unwrap v))
    (when (pair? u)
      (define hd (unwrap (car u)))
      (cond
        [(eq? hd 'quote) (void)]
        [else
         (when (eq? hd 'set!)
           (define tl (unwrap (cdr u)))
           (when (pair? tl)
             (define id (unwrap (car tl)))
             (when (symbol? id)
               (hash-set! assigned id #t))))
         (let tail-loop ([u u])
           (cond
             [(pair? u)
              (loop (car u))
              (tail-loop (unwrap (cdr u)))]
             [else (void)]))]))))

;; Records every name that has a local binding in `v`
(define (collect-binders! v locals)
  (define (bind-formals! formals)
    (let loop ([f formals])
      (define u (unwrap f))
      (cond
        [(pair? u)
         (bind! (car u))
         (loop (cdr u))]
        [(null? u) (void)]
        [else (bind! f)])))
  (define (bind! id)
    (define s (unwrap id))
    (when (symbol? s)
      (hash-set! locals s #t)))
  (define (walk-all es)
    (for ([e (in-list es)])
      (walk e)))
  (define (walk v)
    (match v
      [`(lambda ,formals ,body ...)
       (bind-formals! formals)
       (walk-all body)]
      [`(case-lambda [,formalss ,bodys ...] ...)
       (for ([formals (in-list formalss)]
             [body (in-list bodys)])
         (bind-formals! formals)
         (walk-all body))]
      [`(quote ,_) (void)]
      [`(let-values ([,idss ,rhss] ...) ,bodys ...)
       (for ([ids (in-list idss)])
         (bind-formals! ids))
       (walk-all rhss)
       (walk-all bodys)]
      [`(letrec-values ([,idss ,rhss] ...) ,bodys ...)
       (for ([ids (in-list idss)])
         (bind-formals! ids))
       (walk-all rhss)
       (walk-all bodys)]
      [`(#%variable-reference . ,_) (void)]
      [`(#%foreign-inline . ,_) (void)]
      [`(,rator ,exps ...)
       ;; covers `if`, `begin`, `set!`, and the other forms without
       ;; bindings: each subform is walked, and a keyword is not a
       ;; binding form
       (walk rator)
       (walk-all exps)]
      [`,_ (void)]))
  (walk v))
