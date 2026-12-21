#lang racket/base
;; racket/graph against a naive model (lists of vertices and edges), and its growth with the size of
;; sparse graphs: memory and time are proportional to the number of edges
(require racket/graph
         racket/intbits
         racket/list
         racket/pvector
         rackunit)

;; ---- model: vertices and edges as ascending lists of ids; an edge is (list id src dst pair)

(struct model (vertices edges))
(define edge-src cadr)
(define edge-dst caddr)

(define (model-successors m v)          ; descending, the order in which the algorithms visit
  (sort (remove-duplicates (for/list ([e (in-list (model-edges m))] #:when (= v (edge-src e))) (edge-dst e))) >))
(define (model-predecessors m v)
  (sort (remove-duplicates (for/list ([e (in-list (model-edges m))] #:when (= v (edge-dst e))) (edge-src e))) >))

(define (model-dfs m start)             ; values: preorder, postorder
  (define seen (make-hasheqv))
  (define pre '())
  (define post '())
  (let visit ([v start])
    (unless (hash-ref seen v #f)
      (hash-set! seen v #t)
      (set! pre (cons v pre))
      (for-each visit (model-successors m v))
      (set! post (cons v post))))
  (values (reverse pre) (reverse post)))

(define (model-bfs m start)
  (let loop ([queue (list start)] [seen (list start)])
    (cond
      [(null? queue) (reverse seen)]
      [else
       (define new (filter (lambda (w) (not (memv w seen))) (model-successors m (car queue))))
       (loop (append (cdr queue) new) (append (reverse new) seen))])))

(define (reaches? m v w)
  (define-values (pre post) (model-dfs m v))
  (and (memv w pre) #t))

(define (model-sccs m)                  ; a set of ascending lists
  (define todo (model-vertices m))
  (let loop ([todo todo] [acc '()])
    (cond
      [(null? todo) acc]
      [else
       (define scc (filter (lambda (w) (and (reaches? m (car todo) w) (reaches? m w (car todo)))) todo))
       (loop (remove* scc todo) (cons scc acc))])))

;; ---- comparison

(define (vertex-ids pv) (for/list ([v (in-pvector pv)]) (vertex-id-val v)))
(define (edge-ids pv) (for/list ([e (in-pvector pv)]) (edge-id-val e)))

(define (check-graph g m vs es)
  (define edges (model-edges m))
  (check-equal? (vertex-ids (graph-vertices-set g)) (model-vertices m))
  (check-equal? (for/list ([v (in-graph-vertices g)]) (vertex-id-val v)) (model-vertices m))
  (check-equal? (graph-vertex-count g) (length (model-vertices m)))
  (check-equal? (edge-ids (graph-edges-set g)) (map car edges))
  (check-equal? (for/list ([e (in-graph-edges g)]) (edge-id-val e)) (map car edges))
  (check-equal? (graph-edge-count g) (length edges))
  (for ([(id e) (in-hash es)])
    (define me (assv id edges))
    (check-equal? (graph-edge? g e) (and me #t))
    (when me
      (define-values (s d) (graph-edge-endpoints g e))
      (check-equal? (list (vertex-id-val s) (vertex-id-val d)) (list (edge-src me) (edge-dst me)))
      (define p (graph-edge-pair g e))
      (check-equal? (and p (edge-id-val p)) (cadddr me))))
  (for ([(id v) (in-hash vs)])
    (define in? (and (memv id (model-vertices m)) #t))
    (check-equal? (graph-vertex? g v) in?)
    (when in?
      (define out-edges (filter (lambda (e) (= id (edge-src e))) edges))
      (define in-edges (filter (lambda (e) (= id (edge-dst e))) edges))
      (define succs (model-successors m id))
      (define preds (model-predecessors m id))
      (check-equal? (edge-ids (graph-out-edges g v)) (map car out-edges))
      (check-equal? (edge-ids (graph-in-edges g v)) (map car in-edges))
      (check-equal? (graph-out-degree g v) (length out-edges))
      (check-equal? (graph-in-degree g v) (length in-edges))
      (check-equal? (for/list ([(e s d) (in-graph-out-edges g v)])
                      (list (edge-id-val e) (vertex-id-val s) (vertex-id-val d)))
                    (map (lambda (e) (take e 3)) out-edges))
      (check-equal? (vertex-ids (graph-successors g v)) (reverse succs))
      (check-equal? (vertex-ids (graph-predecessors g v)) (reverse preds))
      (check-equal? (for/list ([w (in-graph-successors g v)]) (vertex-id-val w)) (reverse succs))
      (check-equal? (for/list ([w (in-graph-predecessors g v)]) (vertex-id-val w)) (reverse preds))
      (check-equal? (graph-view-succ-bits g id) (list->intbits succs))
      (check-equal? (graph-view-pred-bits g id) (list->intbits preds))
      (check-equal? (graph-view-succ-ids g id) succs)
      (check-equal? (graph-view-pred-ids g id) preds)
      (define-values (pre post) (model-dfs m id))
      (check-equal? (pvector->list (graph-dfs-preorder g v)) pre)
      (check-equal? (pvector->list (graph-dfs-postorder g v)) post)
      (check-equal? (pvector->list (graph-dfs-reverse-postorder g v)) (reverse post))
      (check-equal? (pvector->list (graph-bfs g v)) (model-bfs m id))
      (check-equal? (graph-reachable-from g v) (list->intbits pre))
      (for ([(id2 w) (in-hash vs)] #:when (graph-vertex? g w))
        (define between (filter (lambda (e) (= id2 (edge-dst e))) out-edges))
        (check-equal? (edge-ids (graph-edges-between g v w)) (map car between))
        (check-equal? (graph-has-edge-to? g v w) (pair? between))
        (define path (graph-find-path g v w))
        (check-equal? (and path #t) (and (memv id2 pre) #t))
        (when path
          (define l (pvector->list path))
          (check-equal? (list (first l) (last l)) (list id id2))
          (for ([a (in-list l)] [b (in-list (cdr l))])
            (check-not-false (memv b (model-successors m a))))))))
  (check-equal? (graph-view-vertex-bits g) (list->intbits (model-vertices m)))
  (check-equal? (graph-view-vertex-ids g) (reverse (model-vertices m)))
  (define sccs (for/list ([bits (in-pvector (graph-scc g))]) (intbits->list bits)))
  (check-equal? (sort sccs < #:key car) (sort (model-sccs m) < #:key car))
  (define-values (node->scc members successors) (graph-condensation g))
  (check-equal? (for/list ([bits (in-pvector members)]) (intbits->list bits)) sccs)
  (for ([scc (in-list sccs)] [i (in-naturals)])
    (for ([v (in-list scc)]) (check-equal? (scc-id node->scc v) i))
    (check-equal? (successors i)
                  (list->intbits (for*/list ([v (in-list scc)] [w (in-list (model-successors m v))]
                                             #:unless (memv w scc))
                                   (index-where sccs (lambda (s) (memv w s)))))))
  (define topo (graph-topo-sort g))
  (check-equal? (and topo #t)
                (and (andmap (lambda (scc) (null? (cdr scc))) sccs)
                     (not (ormap (lambda (e) (= (edge-src e) (edge-dst e))) edges))))
  (when topo
    (define l (pvector->list topo))
    (check-equal? (sort l <) (model-vertices m))
    (for ([e (in-list edges)])
      (check-true (< (index-of l (edge-src e)) (index-of l (edge-dst e)))))))

(define (random-round seed)
  (random-seed seed)
  (define vs (make-hasheqv))
  (define es (make-hasheqv))
  (define acyclic? (zero? (random 3)))
  (define (remove-edges m gone?)
    (define gone (map car (filter gone? (model-edges m))))
    (model (model-vertices m)
           (for/list ([e (in-list (model-edges m))] #:unless (memv (car e) gone))
             (if (memv (cadddr e) gone) (list (first e) (second e) (third e) #f) e))))
  (define (add-edge m id s d [pair #f])
    (model (model-vertices m) (append (model-edges m) (list (list id s d pair)))))
  (define-values (g m)
    (for/fold ([g graph-empty] [m (model '() '())]) ([i (in-range (random 1 60))])
      (define live (model-vertices m))
      (define (pick l) (list-ref l (random (length l))))
      (define p (random 100))
      (cond
        [(or (null? live) (< p 35))
         (define-values (g2 v) (graph-add-vertex g))
         (hash-set! vs (vertex-id-val v) v)
         (values g2 (model (append live (list (vertex-id-val v))) (model-edges m)))]
        [(< p 80)
         (define-values (a b) (values (pick live) (pick live)))
         (define-values (s d) (if (and acyclic? (> a b)) (values b a) (values a b)))
         (cond
           [(and acyclic? (= s d)) (values g m)]
           [(or acyclic? (< p 72))
            (define-values (g2 e) (graph-add-edge g (hash-ref vs s) (hash-ref vs d)))
            (hash-set! es (edge-id-val e) e)
            (values g2 (add-edge m (edge-id-val e) s d))]
           [else
            (define-values (g2 e1 e2) (graph-add-edge-pair g (hash-ref vs s) (hash-ref vs d)))
            (define-values (i1 i2) (values (edge-id-val e1) (edge-id-val e2)))
            (hash-set! es i1 e1)
            (hash-set! es i2 e2)
            (values g2 (add-edge (add-edge m i1 s d i2) i2 d s i1))])]
        [(< p 85)
         (define v (pick live))
         (values (graph-remove-vertex* g (hash-ref vs v))
                 (let ([m (remove-edges m (lambda (e) (or (= v (edge-src e)) (= v (edge-dst e)))))])
                   (model (remv v live) (model-edges m))))]
        [(null? (model-edges m)) (values g m)]
        [else
         (define e (pick (model-edges m)))
         (define-values (id s d pair) (apply values e))
         (case (random 3)
           [(0) (values (graph-remove-edge g (hash-ref es id)) (remove-edges m (lambda (x) (= id (car x)))))]
           [(1) (values (graph-remove-edge* g (hash-ref es id)) (remove-edges m (lambda (x) (or (= id (car x)) (eqv? pair (car x))))))]
           [else (values (graph-remove-edges-between g (hash-ref vs s) (hash-ref vs d))
                         (remove-edges m (lambda (x) (and (= s (edge-src x)) (= d (edge-dst x))))))])])))
  (check-graph g m vs es))

(for ([seed (in-range 1 81)])
  (test-case (format "random graph, seed ~a" seed) (random-round seed)))

(test-case "graphs with the same vertices and edges are equal"
  (define (make back?)
    (define-values (g1 a) (graph-add-vertex graph-empty))
    (define-values (g2 b) (graph-add-vertex g1))
    (define-values (g3 e1) (graph-add-edge g2 a b))
    (define-values (g4 e2) (graph-add-edge g3 b a))
    (if back? g3 (graph-remove-edge g4 e2)))
  (check-equal? (graph-edges-set (make #t)) (graph-edges-set (make #f)))
  (check-equal? (make #f) (make #f))
  (check-equal? (equal-hash-code (make #f)) (equal-hash-code (make #f))))

;; ---- a view that gives only bit sets

(struct bit-view (succs)
  #:methods gen:graph-view
  [(define (graph-view-vertex-bits g) (intbits-range-mask 0 (vector-length (bit-view-succs g))))
   (define (graph-view-succ-bits g id) (vector-ref (bit-view-succs g) id))
   (define (graph-view-pred-bits g id)
     (for/intbits ([bits (in-vector (bit-view-succs g))] [v (in-naturals)] #:when (intbits-ref bits id)) v))
   (define (graph-view-node->id g node) node)
   (define (graph-view-directed? g) #t)
   (define (graph-view-multi? g) #f)
   (define (graph-view-edge-labeled? g) #f)])

(test-case "an implementation of gen:graph-view with bit sets only"
  (define g (bit-view (vector (intbits 1 70) (intbits 2) intbits-empty)))
  (check-equal? (graph-view-vertex-ids g) '(2 1 0))
  (check-equal? (graph-view-succ-ids g 0) '(70 1))
  (define g2 (bit-view (vector (intbits 1 2) (intbits 2) intbits-empty)))
  (check-equal? (pvector->list (graph-topo-sort g2)) '(0 1 2))
  (check-equal? (pvector->list (graph-dfs-preorder g2 0)) '(0 2 1))
  (check-equal? (pvector-length (graph-scc g2)) 3))

;; vertices is a bit set, as in a view that hides some vertices of another one
(struct masked-view (vertices succs)
  #:methods gen:graph-view
  [(define (graph-view-vertex-bits g) (masked-view-vertices g))
   (define (graph-view-succ-bits g id) (vector-ref (masked-view-succs g) id))
   (define (graph-view-pred-bits g id)
     (for/intbits ([bits (in-vector (masked-view-succs g))] [v (in-naturals)] #:when (intbits-ref bits id)) v))
   (define (graph-view-node->id g node) node)
   (define (graph-view-directed? g) #t)
   (define (graph-view-multi? g) #f)
   (define (graph-view-edge-labeled? g) #f)])

(test-case "successors outside the vertex set do not take part in a topological sort"
  (define (topo vertices . succs)
    (define r (graph-topo-sort (masked-view vertices (list->vector succs))))
    (and r (pvector->list r)))
  (check-equal? (topo (intbits 0) (intbits 1) intbits-empty) '(0))
  (check-equal? (topo (intbits 0 1) (intbits 1 5) (intbits 5)) '(0 1))
  (check-equal? (topo (intbits 0) (intbits 1) (intbits 2) intbits-empty) '(0))
  ;; a predecessor outside the vertex set never comes out
  (check-equal? (topo (intbits 1) (intbits 1) intbits-empty) #f))

(test-case "undirected graphs"
  (define g (for/fold ([g (make-ugraph 100)]) ([e (in-list '((0 1) (1 99) (99 0) (5 6)))])
              (ugraph-add-edge g (car e) (cadr e))))
  (check-equal? (pvector->list (graph-dfs-preorder g 0)) '(0 99 1))
  (check-equal? (pvector->list (graph-bfs g 1)) '(1 99 0))
  (check-equal? (graph-reachable-from g 6) (intbits 5 6))
  (check-equal? (pvector-length (graph-scc g)) 97))

;; ---- growth

(define (path-graph n)
  (define-values (g vs)
    (for/fold ([g graph-empty] [vs '()]) ([i (in-range n)])
      (define-values (g2 v) (graph-add-vertex g))
      (values g2 (cons v vs))))
  (values (for/fold ([g g]) ([d (in-list vs)] [s (in-list (cdr vs))])
            (define-values (g2 e) (graph-add-edge g s d))
            g2)
          (last vs)))

(define (retained n)
  (collect-garbage)
  (define before (current-memory-use))
  (define-values (g start) (path-graph n))
  (collect-garbage)
  (define after (current-memory-use))
  (check-equal? (graph-edge-count g) (sub1 n)) ; keeps g until here
  (- after before))

;; processor time of `repeat` runs, so that other processes matter little
(define (best-time repeat thunk)
  (for/fold ([best +inf.0]) ([i (in-range 5)])
    (collect-garbage)
    (define t (current-process-milliseconds))
    (for ([j (in-range repeat)]) (thunk))
    (min best (- (current-process-milliseconds) t))))

;; 8 times the size: 8 times the memory when linear, 64 when quadratic. For time, the small graph is
;; traversed 8 times as often as the large one: 1 to 2 times the time when linear, 8 when quadratic
(test-case "a sparse graph takes memory in proportion to its edges"
  (define-values (small large) (values (retained 4000) (retained 32000)))
  (check-true (< (/ large small) 16) (format "~a and ~a bytes" small large)))

(test-case "traversals of a sparse graph take time in proportion to its edges"
  (define-values (small small-start) (path-graph 4000))
  (define-values (large large-start) (path-graph 32000))
  (for ([name '(dfs bfs topo reachable)]
        [run (list graph-dfs-preorder graph-bfs (lambda (g start) (graph-topo-sort g)) graph-reachable-from)])
    (define-values (t1 t2) (values (best-time 32 (lambda () (run small small-start)))
                               (best-time 4 (lambda () (run large large-start)))))
    (check-true (< t2 (* 4 (max t1 1))) (format "~a: ~a and ~a ms" name t1 t2))))

(module+ test
  (module config info
    (define timeout 300)))
