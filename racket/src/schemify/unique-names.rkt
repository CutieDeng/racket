#lang racket/base
(require "wrap.rkt"
         "gensym.rkt")

(provide uniquify-local-names)

;; The rest of schemify keys its tables (`knowns`, `mutated`, `imports`,
;; `exports`, `prim-knowns`) by symbol and does not track scope. That is
;; sound only when every local binding in a linklet body has a name that
;; is different from every other local binding, from every linklet-level
;; definition, import, and export, and from every primitive. The expander
;; produces linklets of that shape, but `compile-linklet` also accepts
;; S-expressions written by hand. Violations there have led to a
;; non-terminating compilation (a `known-copy` of a variable to itself)
;; and to local references compiled as references to a same-named
;; definition.
;;
;; This pass establishes the property: a local binding whose name is
;; already taken gets a fresh name, and references in its scope follow.
;; A body that already has the property is returned as-is (`eq?`).

(define (uniquify-local-names bodys prim-knowns imports exports)
  ;; All names taken so far: linklet-level names, then each local binder
  (define used (make-hasheq))
  (for ([id (in-hash-keys imports)]) (hash-set! used id #t))
  (for ([id (in-hash-keys exports)]) (hash-set! used id #t))
  (let loop ([l bodys])
    (for ([form (in-list l)])
      (define u (unwrap form))
      (when (pair? u)
        (define tl (unwrap (cdr u)))
        (case (unwrap (car u))
          [(define-values)
           (when (pair? tl)
             (for ([id (in-list (unwrap-list (car tl)))])
               (hash-set! used (unwrap id) #t)))]
          [(begin)
           (define forms (unwrap-list tl))
           (when (list? forms) (loop forms))]
          [else (void)]))))

  ;; `env` maps the original name of a renamed binder to its new name,
  ;; and it has no entry for a binder that keeps its name. A binder that
  ;; keeps its name cannot have a same-named renamed binder around it,
  ;; because then its name would already be in `used`.
  ;;
  ;; `seen` lists the names bound so far by the same binding form. A
  ;; name that is repeated within one form is not a case of shadowing;
  ;; the repeat gets the same treatment as the first occurrence, so the
  ;; form is still rejected later as having a duplicate binding.
  (define (bind id env seen)
    (define s (unwrap id))
    (cond
      [(not (symbol? s)) (values id env seen)]
      [(memq s seen)
       (define new-s (hash-ref env s #f))
       (values (if new-s (reannotate id new-s) id) env seen)]
      [(or (hash-ref used s #f)
           (hash-ref prim-knowns s #f))
       (define new-s (deterministic-gensym s))
       (values (reannotate id new-s) (hash-set env s new-s) (cons s seen))]
      [else
       (hash-set! used s #t)
       (values id env (cons s seen))]))

  ;; For lambda formals and for the identifier list of a binding clause
  (define (bind-all ids env seen)
    (define u (unwrap ids))
    (cond
      [(pair? u)
       (define-values (a env1 seen1) (bind (car u) env seen))
       (define-values (d env2 seen2) (bind-all (cdr u) env1 seen1))
       (values (if (and (eq? a (car u)) (eq? d (cdr u)))
                   ids
                   (reannotate ids (cons a d)))
               env2
               seen2)]
      [(null? u) (values ids env seen)]
      [else (bind ids env seen)]))

  (define (rename v env)
    (define u (unwrap v))
    (cond
      [(symbol? u)
       (define new-s (hash-ref env u #f))
       (if new-s (reannotate v new-s) v)]
      [(pair? u)
       (case (unwrap (car u))
         [(quote #%foreign-inline) v]
         [(lambda)
          (define new-clause (rename-lambda-clause (cdr u) env))
          (if (eq? new-clause (cdr u))
              v
              (reannotate v (cons (car u) new-clause)))]
         [(case-lambda)
          (define new-clauses (map-wrapped (lambda (clause) (rename-lambda-clause clause env))
                                           (cdr u)))
          (if (eq? new-clauses (cdr u))
              v
              (reannotate v (cons (car u) new-clauses)))]
         [(let-values) (rename-let v u env #f)]
         [(letrec-values) (rename-let v u env #t)]
         [(if begin begin0 set! with-continuation-mark begin-unsafe
              #%variable-reference define-values)
          ;; As for the forms above, the keyword is recognized by name
          ;; even when a local variable has that name
          (define new-tl (rename-all (cdr u) env))
          (if (eq? new-tl (cdr u))
              v
              (reannotate v (cons (car u) new-tl)))]
         [else (rename-all v env)])]
      [else v]))

  (define (rename-all l env)
    (map-wrapped (lambda (e) (rename e env)) l))

  ;; Applies `f` to each element of a possibly wrapped list, sharing as
  ;; much of the original list as possible
  (define (map-wrapped f l)
    (define u (unwrap l))
    (cond
      [(pair? u)
       (define a (f (car u)))
       (define d (map-wrapped f (cdr u)))
       (if (and (eq? a (car u)) (eq? d (cdr u)))
           l
           (reannotate l (cons a d)))]
      [else l]))

  ;; `clause` is `(formals body ...)`
  (define (rename-lambda-clause clause env)
    (define u (unwrap clause))
    (cond
      [(pair? u)
       (define-values (formals body-env seen) (bind-all (car u) env null))
       (define bodys (rename-all (cdr u) body-env))
       (if (and (eq? formals (car u)) (eq? bodys (cdr u)))
           clause
           (reannotate clause (cons formals bodys)))]
      [else clause]))

  ;; `u` is `(let[rec]-values ([ids rhs] ...) body ...)`, unwrapped
  (define (rename-let v u env rec?)
    (define tl (unwrap (cdr u)))
    (cond
      [(pair? tl)
       (define clauses (car tl))
       ;; Bind in clause order, collecting the new identifier lists
       (define-values (rev-bound body-env)
         (let loop ([clauses clauses] [rev-bound null] [env env] [seen null])
           (define cu (unwrap clauses))
           (cond
             [(pair? cu)
              (define clause (unwrap (car cu)))
              (cond
                [(pair? clause)
                 (define-values (ids new-env new-seen) (bind-all (car clause) env seen))
                 (loop (cdr cu) (cons ids rev-bound) new-env new-seen)]
                [else (loop (cdr cu) (cons #f rev-bound) env seen)])]
             [else (values rev-bound env)])))
       (define rhs-env (if rec? body-env env))
       (define new-clauses
         (let loop ([clauses clauses] [bound (reverse rev-bound)])
           (define cu (unwrap clauses))
           (cond
             [(pair? cu)
              (define clause (car cu))
              (define clu (unwrap clause))
              (define new-clause
                (cond
                  [(and (pair? clu) (pair? (unwrap (cdr clu))))
                   (define ids (car bound))
                   (define rhs-l (unwrap (cdr clu)))
                   (define rhs (rename (car rhs-l) rhs-env))
                   (if (and (eq? ids (car clu)) (eq? rhs (car rhs-l)))
                       clause
                       (reannotate clause (cons ids (reannotate (cdr clu) (cons rhs (cdr rhs-l))))))]
                  [else clause]))
              (define rest (loop (cdr cu) (cdr bound)))
              (if (and (eq? new-clause clause) (eq? rest (cdr cu)))
                  clauses
                  (reannotate clauses (cons new-clause rest)))]
             [else clauses])))
       (define bodys (rename-all (cdr tl) body-env))
       (if (and (eq? new-clauses clauses) (eq? bodys (cdr tl)))
           v
           (reannotate v (cons (car u) (reannotate (cdr u) (cons new-clauses bodys)))))]
      [else v]))

  (define empty-env (hasheq))
  (let loop ([l bodys])
    (cond
      [(null? l) l]
      [else
       (define a (rename (car l) empty-env))
       (define d (loop (cdr l)))
       (if (and (eq? a (car l)) (eq? d (cdr l)))
           l
           (cons a d))])))
