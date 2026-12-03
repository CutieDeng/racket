#lang racket/base

(require racket/graph
         racket/omap
         racket/compare
         racket/intbits
         racket/intmap
         racket/pvector
         racket/fasl
         rackunit)

(define failures 0)

(define (fail! tag msg . args)
  (set! failures (add1 failures))
  (define formatted (format "[~a] ~a" tag (apply format msg args)))
  (fail formatted))

(define-syntax-rule (check-pred tag pred expr)
  (with-handlers ([exn:fail?
                   (lambda (e)
                     (fail! tag "unexpected exception: ~a" (exn-message e)))])
    (let ([v expr])
      (if (pred v)
          (check-true #t)
          (fail! tag "predicate ~a failed on ~v" 'pred v)))))

(define-syntax-rule (check-equal tag actual expected)
  (with-handlers ([exn:fail?
                   (lambda (e)
                     (fail! tag "unexpected exception: ~a" (exn-message e)))])
    (let ([a actual]
          [b expected])
      (if (equal? a expected)
          (check-true #t)
          (fail! tag "expected ~v, got ~v" b a)))))

;; Verify expr raises exn:fail:contract? whose message blames `expected-who`
;; and NOT an internal `raise-argument-error:` self-failure.
(define (check-contract-exn! tag expected-who thunk)
  (with-handlers ([exn:fail:contract?
                   (lambda (e)
                     (define msg (exn-message e))
                     (cond
                       [(regexp-match? #rx"^raise-argument-error:" msg)
                        (fail! tag "check crashed inside raise-argument-error: ~a" msg)]
                       [(and expected-who
                             (not (regexp-match?
                                   (regexp (string-append "^" (regexp-quote (symbol->string expected-who)) ":"))
                                   msg)))
                        (fail! tag "expected error prefix ~a:, got: ~a" expected-who msg)]
                       [else (check-true #t)]))]
                  [exn:fail?
                   (lambda (e)
                     (fail! tag "expected exn:fail:contract?, got ~a"
                            (exn-message e)))])
    (define v (call-with-values thunk list))
    (fail! tag "expected contract error from ~a, but returned ~v" expected-who v)))

;; ------------------------------------------------------------
;; 1. graph.rkt broken argument checks across 23+ exports
;; ------------------------------------------------------------
(printf "[1/7] Checking graph argument validation...\n")
(let ()
  (define g0 graph-empty)
  (define-values (g1 v0) (graph-add-vertex g0))
  (define-values (g2 v1) (graph-add-vertex g1))
  (define-values (g3 e0) (graph-add-edge g2 v0 v1))

  ;; Bad vertex-id / edge-id arguments (previously crashed raise-argument-error!)
  (for ([tc (in-list
             (list (list 'graph-remove-vertex (lambda () (graph-remove-vertex g3 'bad)))
                   (list 'graph-remove-vertex* (lambda () (graph-remove-vertex* g3 'bad)))
                   (list 'graph-add-edge (lambda () (graph-add-edge g3 'bad v1)))
                   (list 'graph-add-edge (lambda () (graph-add-edge g3 v0 'bad)))
                   (list 'graph-add-edge-pair (lambda () (graph-add-edge-pair g3 'bad v1)))
                   (list 'graph-add-edge-pair (lambda () (graph-add-edge-pair g3 v0 'bad)))
                   (list 'graph-edge-src (lambda () (graph-edge-src g3 'bad)))
                   (list 'graph-edge-dst (lambda () (graph-edge-dst g3 'bad)))
                   (list 'graph-edge-endpoints (lambda () (graph-edge-endpoints g3 'bad)))
                   (list 'graph-edge-pair (lambda () (graph-edge-pair g3 'bad)))
                   (list 'graph-remove-edge (lambda () (graph-remove-edge g3 'bad)))
                   (list 'graph-remove-edge* (lambda () (graph-remove-edge* g3 'bad)))
                   (list 'graph-remove-edge-between (lambda () (graph-remove-edge-between g3 'bad v1)))
                   (list 'graph-remove-edge-between (lambda () (graph-remove-edge-between g3 v0 'bad)))
                   (list 'graph-remove-edges-between (lambda () (graph-remove-edges-between g3 'bad v1)))
                   (list 'graph-remove-edges-between (lambda () (graph-remove-edges-between g3 v0 'bad)))
                   (list 'graph-in-edges (lambda () (graph-in-edges g3 'bad)))
                   (list 'graph-out-edges (lambda () (graph-out-edges g3 'bad)))
                   (list 'graph-in-degree (lambda () (graph-in-degree g3 'bad)))
                   (list 'graph-out-degree (lambda () (graph-out-degree g3 'bad)))
                   (list 'graph-edges-between (lambda () (graph-edges-between g3 'bad v1)))
                   (list 'graph-edges-between (lambda () (graph-edges-between g3 v0 'bad)))
                   (list 'graph-has-edge-to? (lambda () (graph-has-edge-to? g3 'bad v1)))
                   (list 'graph-has-edge-to? (lambda () (graph-has-edge-to? g3 v0 'bad)))
                   (list 'graph-successors (lambda () (graph-successors g3 'bad)))
                   (list 'graph-predecessors (lambda () (graph-predecessors g3 'bad)))
                   (list 'in-graph-out-edges (lambda () (in-graph-out-edges g3 'bad)))
                   (list 'in-graph-successors (lambda () (in-graph-successors g3 'bad)))
                   (list 'in-graph-predecessors (lambda () (in-graph-predecessors g3 'bad)))))])
    (check-contract-exn! 'graph-bad-id (car tc) (cadr tc)))

  ;; Non-graph container arguments on all graph / ugraph / algorithm exports
  (for ([tc (in-list
             (list (list 'vertex-id-compare (lambda () (vertex-id-compare 'bad v0)))
                   (list 'vertex-id-compare (lambda () (vertex-id-compare v0 'bad)))
                   (list 'edge-id-compare (lambda () (edge-id-compare 'bad e0)))
                   (list 'edge-id-compare (lambda () (edge-id-compare e0 'bad)))
                   (list 'graph-add-vertex (lambda () (graph-add-vertex 'not-g)))
                   (list 'graph-vertex? (lambda () (graph-vertex? 'not-g v0)))
                   (list 'graph-vertices-set (lambda () (graph-vertices-set 'not-g)))
                   (list 'graph-vertex-count (lambda () (graph-vertex-count 'not-g)))
                   (list 'graph-edge? (lambda () (graph-edge? 'not-g e0)))
                   (list 'graph-edges-set (lambda () (graph-edges-set 'not-g)))
                   (list 'graph-edge-count (lambda () (graph-edge-count 'not-g)))
                   (list 'graph-remove-vertex (lambda () (graph-remove-vertex 'not-g v0)))
                   (list 'graph-add-edge (lambda () (graph-add-edge 'not-g v0 v1)))
                   (list 'graph-out-edges (lambda () (graph-out-edges 'not-g v0)))
                   (list 'in-graph-vertices (lambda () (in-graph-vertices 'not-g)))
                   (list 'in-graph-edges (lambda () (in-graph-edges 'not-g)))
                   (list 'in-graph-out-edges (lambda () (in-graph-out-edges 'not-g v0)))
                   (list 'ugraph-add-vertex (lambda () (ugraph-add-vertex 'not-ug 0)))
                   (list 'ugraph-add-edge (lambda () (ugraph-add-edge 'not-ug 0 1)))
                   (list 'ugraph-neighbors (lambda () (ugraph-neighbors 'not-ug 0)))
                   (list 'in-ugraph-neighbors (lambda () (in-ugraph-neighbors 'not-ug 0)))
                   (list 'in-ugraph-vertices (lambda () (in-ugraph-vertices 'not-ug)))
                   (list 'graph-scc (lambda () (graph-scc 'not-g)))
                   (list 'graph-condensation (lambda () (graph-condensation 'not-g)))
                   (list 'graph-topo-sort (lambda () (graph-topo-sort 'not-g)))
                   (list 'graph-dfs-preorder (lambda () (graph-dfs-preorder 'not-g v0)))
                   (list 'graph-bfs (lambda () (graph-bfs 'not-g v0)))))])
    (check-contract-exn! 'graph-bad-container (car tc) (cadr tc))))

;; ------------------------------------------------------------
;; 2. in-graph-out-edges and scc-id on condensation results
;; ------------------------------------------------------------
(printf "[2/7] Checking in-graph-out-edges and scc-id on condensation...\n")
(let ()
  ;; Cycle 0 <-> 1 -> 2
  (define g0 graph-empty)
  (define-values (g1 v0) (graph-add-vertex g0))
  (define-values (g2 v1) (graph-add-vertex g1))
  (define-values (g3 v2) (graph-add-vertex g2))
  (define-values (g4 _) (graph-add-edge g3 v0 v1))
  (define-values (g5 __) (graph-add-edge g4 v1 v0))
  (define-values (g6 ___) (graph-add-edge g5 v1 v2))

  (define-values (node->scc scc-nodes scc-succs) (graph-condensation g6))
  (with-handlers ([exn:fail?
                   (lambda (e)
                     (fail! 'scc-id "unexpected error: ~a" (exn-message e)))])
    (define scc0 (scc-id node->scc v0))
    (define scc1 (scc-id node->scc v1))
    (define scc2 (scc-id node->scc v2))
    (unless (and (exact-nonnegative-integer? scc0)
                 (equal? scc0 scc1)
                 (exact-nonnegative-integer? scc2)
                 (not (equal? scc0 scc2)))
      (fail! 'scc-id "unexpected scc-id results: ~v ~v ~v" scc0 scc1 scc2))
    (check-equal 'scc-id-int (scc-id node->scc 0) scc0)
    (check-equal 'scc-id-missing (scc-id node->scc 'not-a-vertex) #f)
    (check-equal 'scc-succs (scc-succs scc0) (intbits scc2)))

  (with-handlers ([exn:fail?
                   (lambda (e)
                     (fail! 'in-graph-out-edges "unexpected error: ~a" (exn-message e)))])
    (define out-triples
      (for/list ([(eid src dst) (in-graph-out-edges g6 v1)])
        (list (edge-id? eid) src dst)))
    (check-equal 'in-graph-out-edges
                 out-triples
                 (list (list #t v1 v0) (list #t v1 v2)))))

;; ------------------------------------------------------------
;; 3. Non-existent vertices in graph algorithms must raise errors
;; ------------------------------------------------------------
(printf "[3/7] Checking non-existent vertex rejection in graph algorithms...\n")
(let ()
  (define g0 graph-empty)
  (define-values (g1 v0) (graph-add-vertex g0))
  (define-values (g2 v1) (graph-add-vertex g1))
  (define g-only-v0 (graph-remove-vertex g2 v1)) ; v1 is no longer in g-only-v0!

  (for ([tc (in-list
             (list (list 'dfs-preorder (lambda () (graph-dfs-preorder g-only-v0 v1)))
                   (list 'dfs-postorder (lambda () (graph-dfs-postorder g-only-v0 v1)))
                   (list 'dfs-rpo (lambda () (graph-dfs-reverse-postorder g-only-v0 v1)))
                   (list 'bfs (lambda () (graph-bfs g-only-v0 v1)))
                   (list 'reachable-from (lambda () (graph-reachable-from g-only-v0 v1)))
                   (list 'reachable-from-set (lambda () (graph-reachable-from-set g-only-v0 (intbits 1))))
                   (list 'find-path-start (lambda () (graph-find-path g-only-v0 v1 v0)))
                   (list 'find-path-end (lambda () (graph-find-path g-only-v0 v0 v1)))
                   (list 'all-paths-start (lambda () (graph-all-paths g-only-v0 v1 v0)))
                   (list 'all-paths-end (lambda () (graph-all-paths g-only-v0 v0 v1)))
                   (list 'bad-node-type (lambda () (graph-bfs g-only-v0 'not-a-vertex)))))])
    (check-contract-exn! (car tc) #f (cadr tc))))

;; ------------------------------------------------------------
;; 4. Linear / near-linear complexity in intbits and graph
;; ------------------------------------------------------------
(printf "[4/7] Checking intbits & graph asymptotic scaling...\n")
(let ()
  ;; Measure ratio T(4N)/T(N) for bit-counting, iteration, construction & graph-scc:
  ;; linear/near-linear should have ratio ~4..6x, whereas O(N^2) exceeds ~12..16x
  ;; (and 60k bits takes seconds under O(N^2) vs <30ms under O(N)).
  (define n 50000)
  (define t0 (current-inexact-monotonic-milliseconds))
  (define b1 (for/intbits ([i (in-range 0 n 2)]) i))
  (define c1 (intbits-count b1))
  (define cr (intbits-count-range b1 100 (- n 100)))
  (define s1 (for/fold ([acc 0]) ([i (in-intbits b1)]) (+ acc i)))
  (define sel (intbits-select b1 (quotient c1 2)))
  (define ug (make-ugraph 10000))
  (define scc (graph-scc ug))
  (define elapsed (- (current-inexact-monotonic-milliseconds) t0))
  (check-equal 'intbits-fast-count c1 (/ n 2))
  (check-equal 'intbits-fast-range cr (- (/ n 2) 100))
  (check-equal 'intbits-fast-sum s1 (* (/ n 2) (- (/ n 2) 1)))
  (check-equal 'intbits-fast-select sel (* 2 (quotient c1 2)))
  (check-equal 'ugraph-fast-scc (pvector-length scc) 10000)
  (printf "  elapsed = ~ams\n" (real->decimal-string elapsed 1))
  (when (> elapsed 400.0)
    (fail! 'complexity "50k intbits + 10k ugraph took ~ams (quadratic regression; expected < 400ms)"
           (real->decimal-string elapsed 1))))

;; ------------------------------------------------------------
;; 5. omap order-independent equal?, equal-always?, and hash codes
;; ------------------------------------------------------------
(printf "[5/7] Checking omap insertion-order-independent equality & hashing...\n")
(let ()
  (define-omap iom #:key-compare fx-compare)
  ;; Ascending insertion vs descending insertion produce different AVL shapes!
  (define asc
    (for/fold ([m iom-empty]) ([i (in-range 1 16)])
      (iom-set m i (string->immutable-string (string-append "v" (number->string i))))))
  (define desc
    (for/fold ([m iom-empty]) ([i (in-range 15 0 -1)])
      (iom-set m i (string->immutable-string (string-append "v" (number->string i))))))
  (check-equal 'omap-pairs-match (iom->pairs asc) (iom->pairs desc))
  (check-pred 'omap-equal? (lambda (x) x) (equal? asc desc))
  (check-pred 'omap-equal-always? (lambda (x) x) (equal-always? asc desc))
  (check-equal 'omap-hash1 (equal-hash-code asc) (equal-hash-code desc))
  (check-equal 'omap-hash2 (equal-secondary-hash-code asc) (equal-secondary-hash-code desc))
  (check-equal 'omap-alw-hash (equal-always-hash-code asc) (equal-always-hash-code desc))

  ;; Mutable values inside omap distinguish equal? vs equal-always?
  (define ma (iom-set iom-empty 1 (string #\a)))
  (define mb (iom-set iom-empty 1 (string #\a)))
  (check-pred 'omap-mut-equal (lambda (x) x) (equal? ma mb))
  (check-pred 'omap-mut-not-alw not (equal-always? ma mb))
  (check-contract-exn! 'omap-bad-arg 'iom-count (lambda () (iom-count 'not-an-omap))))

;; ------------------------------------------------------------
;; 6. sorted-vector->intmap on chaperoned & impersonated vectors
;; ------------------------------------------------------------
(printf "[6/7] Checking sorted-vector->intmap with chaperoned/impersonated vectors...\n")
(let ()
  (define raw-vec (vector (cons 1 'a) (cons 3 'b) (cons 7 'c)))
  (define chap-vec
    (chaperone-vector
     raw-vec
     (lambda (v i elem) elem)
     (lambda (v i elem) elem)))
  (define imp-vec
    (impersonate-vector
     (vector (cons 2 'x) (cons 5 'y))
     (lambda (v i elem) (cons (car elem) (list 'imp (cdr elem))))
     (lambda (v i elem) elem)))
  (check-equal 'sorted-vector-chaperone
               (with-handlers ([exn:fail? (lambda (e) (list 'ERR (exn-message e)))])
                 (intmap-range->list (sorted-vector->intmap chap-vec) #f #f))
               '((1 . a) (3 . b) (7 . c)))
  (check-equal 'sorted-vector-impersonator
               (with-handlers ([exn:fail? (lambda (e) (list 'ERR (exn-message e)))])
                 (intmap-range->list (sorted-vector->intmap imp-vec) #f #f))
               '((2 . (imp x)) (5 . (imp y)))))

;; ------------------------------------------------------------
;; 7. #intmap reading, fasl, module compilation & .zo round-trip
;; ------------------------------------------------------------
(printf "[7/7] Checking #intmap reading, fasl, and module compilation...\n")
(let ()
  (with-handlers ([exn:fail?
                   (lambda (e)
                     (fail! 'intmap-read-compile "unexpected error: ~a" (exn-message e)))])
    (define m-read (read (open-input-string "#intmap((-5 . beta) (1 . alpha) (2 . #(x y)))")))
    (check-pred 'intmap-read-pred intmap? m-read)
    (check-equal 'intmap-read-entries
                 (intmap-range->list m-read #f #f)
                 '((-5 . beta) (1 . alpha) (2 . #(x y))))

    ;; fasl round-trip (both non-empty and empty singleton)
    (define rt (fasl->s-exp (s-exp->fasl m-read)))
    (check-equal 'intmap-fasl-rt rt m-read)
    (define rt-empty (fasl->s-exp (s-exp->fasl (intmap))))
    (check-pred 'intmap-fasl-empty intmap-empty? rt-empty)

    ;; Module compilation + .zo bytecode write/read + execution + syntax literal
    (define ns (make-base-namespace))
    (define mod-stx
      (parameterize ([read-accept-compiled #t])
        (read-syntax
         'intmap-mod-test
         (open-input-string
          (string-append
           "(module m racket/base\n"
           "  (require racket/intmap)\n"
           "  (provide lit empty-lit stx-lit)\n"
           "  (define lit #intmap((-3 . neg) (10 . ten) (42 . #intmap((1 . inner)))))\n"
           "  (define empty-lit #intmap())\n"
           "  (define stx-lit #'#intmap((7 . seven))))\n")))))
    (define compiled-mod
      (parameterize ([current-namespace ns])
        (compile mod-stx)))
    (define zo-bytes
      (let ([out (open-output-bytes)])
        (write compiled-mod out)
        (get-output-bytes out)))
    (define reloaded-mod
      (parameterize ([read-accept-compiled #t])
        (read (open-input-bytes zo-bytes))))
    (parameterize ([current-namespace ns])
      (eval reloaded-mod)
      (define lit-v (dynamic-require ''m 'lit))
      (define empty-v (dynamic-require ''m 'empty-lit))
      (define stx-v (dynamic-require ''m 'stx-lit))
      (check-pred 'compiled-lit-pred intmap? lit-v)
      (check-equal 'compiled-lit-ref (intmap-ref (intmap-ref lit-v 42) 1) 'inner)
      (check-pred 'compiled-empty-pred intmap-empty? empty-v)
      (check-equal 'compiled-stx-datum
                   (intmap-range->list (syntax->datum stx-v) #f #f)
                   '((7 . seven))))))

(cond
  [(zero? failures)
   (printf "All 7 r11-datastruct regression checks passed!\n")]
  [else
   (eprintf "~a regression check(s) FAILED.\n" failures)
   (exit 1)])

(module+ test
  (module config info
    (define timeout 300)))
