#lang racket/base
;; Whether a module is pure, for structure-test. Everything not known to be pure is reported:
;;  - a module it requires (at run time) that is neither in `allowed-modules` nor accepted by own?;
;;  - a reference to a binding from another module whose name is not in `pure-names` (bindings of
;;    modules that own? accepts are fine: those modules are checked themselves), and any use of
;;    write-byte and write-bytes but a call that names a port (`port-writers`);
;;  - state at module level: set! on a module-level variable or on a variable of a `let` around a
;;    module-level value, a constructor of mutable data in an expression that runs when the
;;    module is instantiated (static, module-state), and a module-level value that is or contains
;;    mutable data (dynamic, mutable-values).
;; Judged is the fully expanded code, by where a binding comes from, so neither another name for a
;; procedure nor a local variable named like one makes a difference. Code that only runs at expansion
;; time is not looked at. Not found: state in a closure that a function called at module level
;; returns.

(require racket/list
         racket/path
         syntax/kerncase
         syntax/id-set
         syntax/modread)
(provide expand-file
         impure-requires
         impure-references
         references-to
         module-state
         mutable-values)

;; what pure code may require besides its own family of modules
(define allowed-modules '(racket/base racket/list racket/runtime-config))

;; where the names below may come from: primitives, what racket/base is made of, racket/list,
;; and racket/runtime-config, which the configure-runtime submodule of every module calls
(define (allowed-source? name)
  (if (symbol? name)
      (memq name '(#%core #%runtime #%unsafe #%paramz #%read))
      (and (path? name)
           (let ([rel (path->string (find-relative-path racket-dir (simplify-path name)))])
             (regexp-match? #rx"^(private/[^/]*|list|runtime-config)[.]rkt$" rel)))))
(define racket-dir (path-only (collection-file-path "base.rkt" "racket")))

;; Reviewed: the result depends on the arguments only; the only effect, if any, is on an argument
;; (hash-set!, bytes-copy!) or an exception.
(define pure-names
  (for/hasheq
      ([n (in-list
           '(;; core forms
             #%app #%module-begin #%variable-reference begin begin0 case-lambda define-values if lambda
             let-values letrec-values module set! quote quote-syntax #%expression #%datum
             with-continuation-mark #%top #%declare
             ;; numbers
             * + - / < <= = > >= abs add1 sub1 max min quotient remainder modulo expt exp log sqrt floor ceiling round
             truncate number? integer? exact-integer? exact-positive-integer? exact-nonnegative-integer? fixnum? real? rational?
             positive? negative? zero? even? odd? inexact->exact exact->inexact real->double-flonum
             arithmetic-shift bitwise-and bitwise-ior bitwise-xor bitwise-not bitwise-bit-set? bitwise-bit-field integer-length
             integer->integer-bytes integer-bytes->integer number->string string->number
             ;; data
             append apply assoc assq assv boolean? bytes bytes=? bytes<? bytes? bytes-append bytes-copy bytes-copy! bytes-fill! bytes-length
             bytes-ref bytes-set! subbytes bytes->list list->bytes bytes->immutable-bytes box box? unbox set-box! car cdr caar cadr cddr caddr cadddr cons char? char->integer
             integer->char eq? equal? eqv? length list list* list? list-ref list-tail make-bytes make-vector member memq memv
             not null null? pair? reverse alt-reverse string? string=? string-append string-length string-ref substring
             string->bytes/utf-8 bytes->string/utf-8 string->symbol symbol->string symbol? values void void? vector vector? vector-copy vector-copy! vector-fill!
             vector-length vector-ref vector-set! vector->list list->vector vector->immutable-vector format procedure?
             hash hasheq hasheqv make-hash make-hasheq make-hasheqv make-immutable-hash make-immutable-hasheqv hash? hash-clear! hash-count hash-has-key?
             hash-iterate-first hash-iterate-next hash-iterate-key hash-iterate-value hash-iterate-key+value hash-keys hash-values hash-ref hash-ref! hash-remove
             hash-remove! hash-set hash-set! hash-update hash-update! hash-for-each hash-map
             map for-each andmap ormap filter findf remove remq remv sort build-list assf foldl foldr
             ;; string and byte-string ports made by the code itself
             open-output-bytes open-input-bytes open-output-string get-output-bytes get-output-string eof-object?
             ;; racket/list
             first second third last take drop take-right drop-right split-at takef dropf argmin argmax partition append* append-map
             filter-map count range remove-duplicates index-of last-pair empty? empty
             ;; exceptions; the parts with-handlers, struct, for and keyword procedures expand to
             ;; (current-inspector: read once, when a struct type is made)
             raise raise-argument-error raise-arguments-error raise-range-error error exn-message exn? exn:fail? exn:fail:contract?
             struct:exn:fail struct:exn make-exn:fail current-continuation-marks continuation-mark-set-first break-enabled-key
             call-handled-body select-handler/no-breaks select-handler/breaks-as-is
             current-inspector make-struct-type make-struct-type-property make-struct-field-accessor make-struct-field-mutator
             prop:procedure prop:equal+hash
             variable-reference-constant? variable-reference-from-unsafe?
             check-bytes check-in-hash check-in-hash-keys check-in-hash-values check-list check-naturals check-range check-vector grow-vector shrink-vector
             make-sequence checked-procedure-check-and-extract keyword-procedure-extract make-optional-keyword-procedure
             make-required-keyword-procedure missing-kw prop:named-keyword-procedure struct:keyword-procedure
             struct:keyword-procedure/arity-error subsets?
             unsafe-bytes-length unsafe-bytes-ref unsafe-car unsafe-cdr unsafe-fx+ unsafe-fx- unsafe-fx< unsafe-fx= unsafe-fx>= unsafe-fx>
             unsafe-fx<= unsafe-undefined unsafe-vector*-length unsafe-vector*-ref unsafe-vector*-set! unsafe-vector-length unsafe-vector-ref
             ;; the module's runtime-config submodule
             configure))])
    (values n #t)))

;; Write to the current output port unless a port is given: allowed only when called directly with at
;; least this many arguments (bytes and port), not as a value.
(define port-writers (hasheq 'write-byte 2 'write-bytes 2))

;; constructors of mutable data; not to be used (or named) in what runs when the module is instantiated
(define mutable-constructors
  '(make-hash make-hasheq make-hasheqv make-hashalw make-weak-hash make-weak-hasheq make-weak-hasheqv make-ephemeron-hash
    make-ephemeron-hasheq make-ephemeron-hasheqv box box-cas! make-weak-box vector make-vector vector-copy list->vector
    build-vector bytes make-bytes bytes-copy bytes-append list->bytes make-string string-copy mcons
    open-output-bytes open-output-string open-input-bytes open-input-string make-parameter make-semaphore make-channel make-thread-cell))

;; ---- reading and expanding a module

(define (call-with-module-namespace f proc)
  (parameterize ([current-namespace (make-base-namespace)]
                 [current-load-relative-directory (path-only f)]
                 [current-module-declare-name (make-resolved-module-path (simplify-path f))])
    (proc)))

(define (expand-file f)
  (define stx (with-module-reading-parameterization
                (lambda () (call-with-input-file f (lambda (in) (port-count-lines! in) (read-syntax f in))))))
  (call-with-module-namespace f (lambda () (expand stx))))

;; ---- walking expanded code

(define (self-mpi? mpi)
  (define-values (name base) (module-path-index-split mpi))
  (and (not name) (not base)))

(define (own-module-binding? id)
  (define b (identifier-binding id))
  (and (list? b) (self-mpi? (car b))))

;; (cons source-name name) where an identifier's binding comes from, or #f for local and own-module
;; bindings. name: the name it was defined or exported under (racket/base's `random` is `-random`).
;; f: the module, to which relative paths refer
(define (binding-source id f)
  (define b (identifier-binding id))
  (cond
    [(not (list? b)) #f]
    [(self-mpi? (car b)) #f]
    [else (cons (mpi-name (car b) f) (cadddr b))]))

(define (mpi-name mpi f)
  (define n (resolved-module-path-name
             (parameterize ([current-load-relative-directory (path-only f)]) (module-path-index-resolve mpi))))
  (define top (if (pair? n) (car n) n))
  (if (path? top) (simplify-path top) top))

;; calls (visit form) on each core form at run time (phase 0); visit returns #t to go into it
(define (walk stx visit)
  (let loop ([x stx])
    (cond
      [(syntax? x)
       (define e (syntax-e x))
       (cond
         [(and (pair? e) (identifier? (car e))
               (ormap (lambda (k) (free-identifier=? (car e) k))
                      (list #'define-syntaxes #'begin-for-syntax #'quote #'quote-syntax #'#%provide)))
          (void)]
         [(visit x) (loop e)])]
      [(pair? x) (loop (car x)) (loop (cdr x))]
      [else (void)])))

(define (form? x kind)
  (define e (syntax-e x))
  (and (pair? e) (identifier? (car e)) (free-identifier=? (car e) kind)))

;; the identifiers referenced at run time; without the procedure of a call for which
;; (skip-call? procedure-id number-of-arguments)
(define (identifiers stx [skip-call? (lambda (id n) #f)])
  (define acc '())
  (define (visit x)
    (define call (and (form? x #'#%plain-app) (syntax->list x)))
    (cond
      [(identifier? x) (set! acc (cons x acc)) #f]
      [(form? x #'#%require) #f]
      [(and call (pair? (cdr call)) (identifier? (cadr call)) (skip-call? (cadr call) (length (cddr call))))
       (walk (cddr call) visit)
       #f]
      [else #t]))
  (walk stx visit)
  (reverse acc))

;; ---- the checks; each returns a list of strings

;; own?: (path -> any) whether a module belongs to the family that is checked itself
(define (impure-requires stx f own?)
  (define bad '())
  (define (module! mp)   ; a raw module path, as datum
    (define name (mpi-name (module-path-index-join mp #f) f))
    (unless (or (memq mp allowed-modules) (and (path? name) (own? name)))
      (set! bad (cons (format "~s" mp) bad))))
  (define (spec! s)
    (cond
      [(not (pair? s)) (module! s)]
      [else
       (case (car s)
         [(only prefix all-except prefix-all-except rename)
          (module! (if (memq (car s) '(prefix prefix-all-except)) (caddr s) (cadr s)))]
         [(just-meta) (when (eqv? (cadr s) 0) (for-each spec! (cddr s)))]
         [(for-meta) (when (eqv? (cadr s) 0) (for-each spec! (cddr s)))]
         [(just-space for-space) (for-each spec! (cddr s))]
         [(for-syntax for-label for-template) (void)]
         [else (module! s)])]))   ; quote, lib, file, planet, submod
  (walk stx (lambda (x)
              (cond
                [(form? x #'#%require) (for-each spec! (cdr (syntax->datum x))) #f]
                [else #t])))
  (remove-duplicates (reverse bad)))

(define (impure-references stx f own?)
  (define (writes-to-given-port? id n)
    (define src (binding-source id f))
    (define least (and src (allowed-source? (car src)) (hash-ref port-writers (cdr src) #f)))
    (and least (>= n least)))
  (remove-duplicates
   (for*/list ([id (in-list (identifiers stx writes-to-given-port?))]
               [src (in-value (binding-source id f))]
               #:when src
               #:unless (and (path? (car src)) (own? (car src)))
               #:unless (and (allowed-source? (car src)) (hash-ref pure-names (cdr src) #f)))
     (format "~a (from ~a)" (cdr src) (car src)))))

;; references to the given names, from any module
(define (references-to stx f names)
  (remove-duplicates
   (for*/list ([id (in-list (identifiers stx))]
               [src (in-value (binding-source id f))]
               #:when (and src (memq (cdr src) names)))
     (format "~a (from ~a)" (cdr src) (car src)))))

(define (module-state stx f)
  (define bad '())
  (define (bad! fmt . args) (set! bad (cons (apply format fmt args) bad)))
  ;; variables bound outside any lambda, so once per instance of the module
  (define once (mutable-free-id-set))
  (define (bind! ids) (for ([id (in-list (syntax->list ids))]) (free-id-set-add! once id)))
  (define (clauses! cls)
    (for ([c (in-list (syntax->list cls))]) (bind! (car (syntax-e c)))))
  ;; e runs when the module is instantiated
  (define (init! e)
    (walk e (lambda (x)
              (cond
                [(or (form? x #'#%plain-lambda) (form? x #'case-lambda)) #f]
                [(or (form? x #'let-values) (form? x #'letrec-values)) (clauses! (cadr (syntax->list x))) #t]
                [(identifier? x)
                 (define src (binding-source x f))
                 (when (and src (memq (cdr src) mutable-constructors) (not (from-kw? x))) (bad! "~a at module level" (cdr src)))
                 #t]
                [else #t]))))
  (walk stx (lambda (x)
              (cond
                [(form? x #'define-values) (init! (caddr (syntax->list x))) #f]
                [(or (form? x #'module) (form? x #'module*) (form? x #'#%plain-module-begin) (form? x #'begin)
                     (form? x #'#%declare) (form? x #'#%require)) (not (form? x #'#%require))]
                [(identifier? x) #f]
                [(pair? (syntax-e x)) (init! x) #f]
                [else #f])))
  (walk stx (lambda (x)
              (when (form? x #'set!)
                (define id (cadr (syntax->list x)))
                (when (or (own-module-binding? id) (free-id-set-member? once id)) (bad! "set! ~a" (syntax-e id))))
              #t))
  (remove-duplicates (reverse bad)))

;; a keyword procedure's definition expands to a vector with its name and arity, which kw.rkt keeps
;; to itself
(define (from-kw? id) (equal? (syntax-source id) kw-path))
(define kw-path (build-path racket-dir "private" "kw.rkt"))

;; Instantiates module f; the module-level variables whose value is or contains mutable data. Struct
;; types made on the way are open to this module's inspector.
(define (mutable-values f)
  (define below (current-inspector))
  (define seen (make-hasheq))
  (define (mutable? v)
    (cond
      [(hash-ref seen v #f) #f]
      [else
       (hash-set! seen v #t)
       (cond
         [(or (bytes? v) (string? v) (vector? v) (box? v) (hash? v))
          (or (and (not (immutable? v)) (not (zero-length? v)))
              (cond
                [(vector? v) (for/or ([x (in-vector v)]) (mutable? x))]
                [(box? v) (mutable? (unbox v))]
                [(hash? v) (for/or ([(k x) (in-hash v)]) (or (mutable? k) (mutable? x)))]
                [else #f]))]
         [(pair? v) (or (mutable? (car v)) (mutable? (cdr v)))]
         [(or (mpair? v) (weak-box? v) (parameter? v) (semaphore? v) (channel? v) (port? v) (thread-cell? v)) #t]
         [(procedure? v) #f]
         [(struct-type? v) #f]
         [(struct? v)
          (define-values (type skipped?) (struct-info v))
          (or (let loop ([t type])
                (and t
                     (let-values ([(name inits autos ref set imm super skipped?) (struct-type-info t)])
                       (or (< (length imm) (+ inits autos)) (loop super)))))
              (for/or ([x (in-vector (struct->vector v))]) (mutable? x)))]
         [else #f])]))
  (define variables   ; (cons name value) for each variable the module defines
    (parameterize ([current-inspector (make-inspector below)])
      (call-with-module-namespace
       f
       (lambda ()
         ;; from the source, so that it is this inspector the struct types get
         (define stx (with-module-reading-parameterization
                       (lambda () (call-with-input-file f (lambda (in) (read-syntax f in))))))
         (parameterize ([compile-enforce-module-constants #f]) (eval (namespace-syntax-introduce stx)))
         (parameterize ([current-module-declare-name #f])
           (dynamic-require (simplify-path f) #f)
           (define ns (module->namespace (simplify-path f)))
           (parameterize ([current-namespace ns])
             (for*/list ([s (in-list (namespace-mapped-symbols ns))]
                         #:when (own? (identifier-binding (namespace-symbol->identifier s)) f)
                         [v (in-value (namespace-variable-value s #t (lambda () #f)))])
               (cons (symbol->string s) v))))))))
  (sort (for/list ([v (in-list variables)] #:when (mutable? (cdr v))) (car v)) string<?))

(define (own? binding f)
  (and (list? binding)
       (or (self-mpi? (car binding))
           (equal? (resolved-module-path-name (module-path-index-resolve (car binding))) (simplify-path f)))))

(define (zero-length? v)
  (or (and (bytes? v) (zero? (bytes-length v))) (and (string? v) (zero? (string-length v))) (and (vector? v) (zero? (vector-length v)))))
