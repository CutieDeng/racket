#lang racket/base
(require rackunit
         racket/pvector
         racket/stream
         racket/port
         racket/list
         racket/file
         (only-in '#%linklet primitive-table))

;; Primitives that skip argument checks, transfer ownership of their
;; argument, or change the shared record types of the core data
;; structures must be in the protected '#%unsafe table, not in
;; '#%kernel; the library modules that re-export them must use
;; `protect-out`. The remaining core primitives in '#%kernel must check
;; their arguments.

(define cs? (eq? (system-type 'vm) 'chez-scheme))

;; names that exist on both VMs
(define unsafe-names/both
  '(core-unsafe-pvector-length
    core-unsafe-pvector-ref
    core-unsafe-pvector-view-left
    core-unsafe-pvector-view-right
    core-unsafe-pvector-first
    core-unsafe-pvector-last
    core-unsafe-pvector-for-each
    core-unsafe-pvector-fold-left
    core-fresh-vector->pvector
    core-immutable-vector->pvector
    core-pvector-install-struct-property!
    core-intmap-install-struct-property!))

;; BC has no core sek or swisstable, and no pvector literal emitter
(define unsafe-names/cs
  '(core-pvector-literal-emit!
    core-sek-install-struct-property!
    core-mutable-sek-install-struct-property!
    core-swisstable-install-struct-property!))

(define unsafe-names
  (append unsafe-names/both (if cs? unsafe-names/cs '())))

(define kernel (primitive-table '#%kernel))
(define unsafe (primitive-table '#%unsafe))

(for ([name (in-list (append unsafe-names/both unsafe-names/cs))])
  (check-false (hash-ref kernel name #f) (format "~a in #%kernel" name)))
(for ([name (in-list unsafe-names)])
  (check-pred procedure? (hash-ref unsafe name #f) (format "~a in #%unsafe" name)))

;; ----------------------------------------
;; code under a weaker code inspector cannot reach the unchecked
;; operations, but can still use the checked API

(define-namespace-anchor anchor)

(define attached-modules
  '(racket/pvector
    (submod racket/pvector unsafe)
    racket/stream
    racket/private/pvector-runtime-adapter
    racket/private/pvector-walk
    racket/private/intmap-runtime-adapter
    racket/private/swisstable-runtime-adapter))

(define (weak-eval form)
  (define src (namespace-anchor->empty-namespace anchor))
  (define ns (parameterize ([current-namespace src]) (make-base-namespace)))
  (for ([mod (in-list attached-modules)])
    ;; declare each one here, with the original inspector, before
    ;; attaching it; `namespace-attach-module` does not bring submodules
    (parameterize ([current-namespace src]) (dynamic-require mod #f))
    (namespace-attach-module src mod ns))
  (parameterize ([current-namespace ns]
                 [current-code-inspector (make-inspector (current-code-inspector))])
    (eval form)))

(define (protected-ref mod name)
  `(let () (local-require (only-in ,mod ,name)) ,name))

(define protected-refs
  (append
   (for/list ([name (in-list unsafe-names)])
     (protected-ref ''#%unsafe name))
   (for/list ([name (in-list '(pvector-length/fast
                               pvector-ref/fast
                               pvector-set/fast
                               pvector-view-left/fast
                               pvector-view-right/fast
                               pvector-cursor-start/fast
                               pvector-cursor-value/fast
                               pvector-cursor-next/fast
                               pvector-cursor-value+next/fast
                               fresh-vector->pvector
                               small-immutable-vector->pvector
                               pvector-literal-emit!
                               pvector-install-struct-property!))])
     (protected-ref 'racket/private/pvector-runtime-adapter name))
   ;; the walk of a pvector sequence does not check its arguments
   (list (protected-ref 'racket/private/pvector-walk 'make-pvector-walk)
         '(let ()
            (local-require (only-in racket/private/pvector-walk pvector-walk-ref))
            (pvector-walk-ref 0 #f 0 #f))
         '(let ()
            (local-require (only-in racket/private/pvector-walk pvector-walk-length?))
            (pvector-walk-length? 100)))
   (list (protected-ref 'racket/private/intmap-runtime-adapter 'intmap-install-struct-property!)
         (protected-ref 'racket/private/swisstable-runtime-adapter 'swisstable-install-struct-property!))
   (for/list ([name (in-list '(unsafe-pvector-ref unsafe-pvector-length unsafe-in-pvector))])
     (protected-ref '(submod racket/pvector unsafe) name))))

(for ([form (in-list protected-refs)])
  (check-exn #rx"protected" (lambda () (weak-eval form)) (format "~s" form)))

;; a loop over a pvector still works in code that has the weaker
;; inspector: the references to the protected operations come from
;; the expansion of the sequence forms
(for ([form (in-list
             '((for/list ([x (in-pvector (for/pvector ([i (in-range 100)]) i))] [i (in-naturals)]) (+ x i))
               (for/list ([x (in-pvector-reverse (for/pvector ([i (in-range 100)]) i))] [i (in-naturals)]) (+ x i))
               (for/list ([x (for/pvector ([i (in-range 100)]) i)]) x)
               (for/fold ([a 0] [b 0]) ([x (in-pvector (for/pvector ([i (in-range 100)]) i))]) (values (+ a x) (add1 b)))))])
  (check-equal? (call-with-values (lambda () (weak-eval `(let () (local-require racket/pvector) ,form))) list)
                (call-with-values (lambda ()
                                    (eval `(let () (local-require racket/pvector) ,form)
                                          (namespace-anchor->namespace anchor)))
                                  list)
                (format "~s" form)))

;; `racket/unsafe/ops` re-exports '#%unsafe, but not its core internals
(let-values ([(vars stxes) (module->exports 'racket/unsafe/ops)])
  (for* ([phase+names (in-list (append vars stxes))]
         [name+info (in-list (cdr phase+names))])
    (check-false (regexp-match? #rx"^core-" (symbol->string (car name+info)))
                 (format "racket/unsafe/ops exports ~a" (car name+info)))))

(check-equal? (weak-eval '(let ()
                            (local-require racket/pvector)
                            (pvector-ref (pvector 1 2 3 4 5 6) 4)))
              5)
;; `for` over a pvector expands to unchecked operations
(check-equal? (weak-eval '(let ()
                            (local-require racket/pvector)
                            (for/fold ([acc 0]) ([x (in-pvector (list->pvector '(1 2 3 4)))])
                              (+ acc x))))
              10)
(check-equal? (weak-eval '(let ()
                            (local-require racket/pvector)
                            (for/list ([x (list->pvector '(a b c))]) x)))
              '(a b c))

;; stream operations on a pvector use core operations directly; they
;; must not resolve or load modules through the caller's parameters,
;; where a weaker caller could supply its own `racket/pvector`. An
;; implementation that loaded and cached those operations on first use
;; would pass this check if an earlier test had already used a stream
;; on a pvector, so nothing above this point does.
(let ([dir (make-temporary-directory)])
  (dynamic-wind
   void
   (lambda ()
     (make-directory* (build-path dir "racket"))
     (call-with-output-file (build-path dir "racket" "pvector.rkt")
       (lambda (o)
         (write '(module pvector '#%kernel
                   (#%provide pvector-ref)
                   (define-values (pvector-ref) 'substituted))
                o)))
     (check-equal?
      (weak-eval
       `(let ()
          (local-require racket/pvector racket/stream)
          (define pv (list->pvector '(1 2 3 4 5 6)))
          (define fresh (make-base-empty-namespace))
          (parameterize ([current-namespace fresh]
                         [current-library-collection-paths (list ,dir)]
                         [current-library-collection-links (list #f)]
                         [use-compiled-file-paths '()])
            (list (stream->list (stream-take pv 3))
                  (stream->list (stream-tail pv 4))
                  (module-declared? 'racket/pvector #f)))))
      '((1 2 3) (5 6) #f)))
   (lambda ()
     (delete-directory/files dir))))

;; ----------------------------------------
;; checked '#%kernel primitives: each call runs in its own process, since
;; an unchecked primitive can crash it

(define racket-exe (find-system-path 'exec-file))

;; exit 0: exn:fail:contract from an argument check; 3: returned;
;; 4: other exception, including a contract exception from an invalid
;; memory reference
(define (call-in-subprocess name args)
  (define prog
    (format "(let ([f (hash-ref (primitive-table '#%kernel) '~a #f)]) (unless f (exit 5)) (with-handlers ([(lambda (e) (and (exn:fail:contract? e) (not (regexp-match? #rx\"invalid memory\" (exn-message e))))) (lambda (e) (exit 0))] [(lambda (e) #t) (lambda (e) (exit 4))]) (apply f (list ~a)) (exit 3)))"
            name
            (apply string-append (add-between (map (lambda (a) (format "(quote ~s)" a)) args) " "))))
  (define-values (p out in err)
    (parameterize ([current-subprocess-custodian-mode 'kill])
      (subprocess #f #f #f racket-exe "-l" "racket/base" "-l" "racket/linklet"
                  "-e" "(require (only-in '#%linklet primitive-table))" "-e" prog)))
  (close-output-port in)
  (define errs (thread (lambda () (port->string err))))
  (define outs (thread (lambda () (port->string out))))
  (unless (sync/timeout 60 p)
    (subprocess-kill p #t))
  (sync p)
  (thread-wait errs)
  (thread-wait outs)
  (close-input-port out)
  (close-input-port err)
  (subprocess-status p))

(define (check-rejects name . args)
  (define status (call-in-subprocess name args))
  (unless (eqv? status 5)
    (check-equal? status 0 (format "~s" (cons name args)))))

(define garbage (list 42 'sym "str" (cons 1 2) #f))

(for ([v (in-list garbage)])
  ;; without a check, the second word of a pair or symbol is read as a
  ;; vector length, and copying that many words can use all memory
  (unless (or (pair? v) (symbol? v))
    (check-rejects 'core-vector->pvector v))
  (check-rejects 'core-list->pvector v)
  (check-rejects 'core-pvector-cursor-value v)
  (check-rejects 'core-pvector-cursor-next v)
  (check-rejects 'core-pvector-cursor-value+next v))
(check-rejects 'core-list->pvector '(1 2 3 4 5 6 . 7))
(check-rejects 'core-make-pvector (expt 2 60) 0)
(check-rejects 'core-make-pvector (expt 2 70) 0)
(check-rejects 'core-make-pvector -1 0)
(check-rejects 'core-make-pvector 'x 0)

;; ----------------------------------------
;; a node from the '#%pvector-structure table is not an element

(let* ([structure (primitive-table '#%pvector-structure)]
       [make-leaf (and structure (hash-ref structure 'make-pvector-leaf-node #f))])
  (when make-leaf
    (define leaf (make-leaf 'a 'b 'c))
    (check-exn exn:fail:contract? (lambda () (make-leaf leaf 'b)))
    (check-exn exn:fail:contract? (lambda () (make-leaf 'a 'b leaf)))))
