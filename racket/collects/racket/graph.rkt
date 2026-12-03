#lang racket/base

;; ============================================================
;; racket/graph — 持久化 MultiGraph + 图算法
;; ============================================================

(require racket/match
         racket/dict
         racket/fixnum
         racket/generic
         racket/sequence
         racket/pvector
         racket/intbits
         racket/intmap)

;; ============================================================
;; gen:graph-view — 图算法的通用遍历接口
;; ============================================================

(define-generics graph-view
  (graph-view-vertex-bits graph-view)     ; -> intbits: 全部顶点 id
  (graph-view-succ-bits graph-view id)    ; -> intbits: id 的后继
  (graph-view-pred-bits graph-view id)    ; -> intbits: id 的前驱
  (graph-view-node->id graph-view node)   ; 输入节点 -> 整数 id
  (graph-view-directed? graph-view)
  (graph-view-multi? graph-view)
  (graph-view-edge-labeled? graph-view))

;; ugraph 全顶点位集 (id 0..nv-1): O(N) 单次区间掩码
(define (ugraph-vertex-bits g)
  (intbits-range-mask 0 (ugraph-nv g)))

;; 任何图表示 (graph / ugraph / 外部实现 gen:graph-view)
(define (graph-object? x)
  (or (graph? x) (ugraph? x) (graph-view? x)))

(define (check-graph-object who g pos all-args)
  (unless (graph-object? g)
    (apply raise-argument-error who "graph-object?" pos all-args)))

;; 能力位公开别名
(define (graph-directed? g)
  (check-graph-object 'graph-directed? g 0 (list g))
  (graph-view-directed? g))

(define (graph-multi? g)
  (check-graph-object 'graph-multi? g 0 (list g))
  (graph-view-multi? g))

(define (graph-edge-labeled? g)
  (check-graph-object 'graph-edge-labeled? g 0 (list g))
  (graph-view-edge-labeled? g))

(provide gen:graph-view graph-view?
         graph-view-vertex-bits graph-view-succ-bits graph-view-pred-bits
         graph-view-node->id
         graph-view-directed? graph-view-multi? graph-view-edge-labeled?
         graph-object?
         graph-directed? graph-multi? graph-edge-labeled?)

;; ========================================
;; 内部工具：O(N) intbits 降序迭代
;; ========================================

(define hex-char->nibble-table
  (let ([tbl (make-bytes 128 0)])
    (for ([i (in-range 10)])
      (bytes-set! tbl (+ (char->integer #\0) i) i))
    (for ([i (in-range 6)])
      (bytes-set! tbl (+ (char->integer #\a) i) (+ 10 i))
      (bytes-set! tbl (+ (char->integer #\A) i) (+ 10 i)))
    tbl))

(define-syntax-rule (hex-char->nibble ch)
  (bytes-ref hex-char->nibble-table (char->integer ch)))

(struct desc-hex-state (pos hex j nib nib-base) #:authentic)

(define (advance-desc-hex hex len j nib nib-base)
  (cond
    [(not (fx= nib 0))
     (define b (fx- (integer-length nib) 1))
     (desc-hex-state (+ nib-base b)
                     hex
                     j
                     (fxand nib (fxnot (fxlshift 1 b)))
                     nib-base)]
    [else
     (let loop ([j* (fx+ j 1)] [nb (- nib-base 4)])
       (if (fx>= j* len)
           #f
           (let ([m (hex-char->nibble (string-ref hex j*))])
             (if (fx= m 0)
                 (loop (fx+ j* 1) (- nb 4))
                 (let ([b (fx- (integer-length m) 1)])
                   (desc-hex-state (+ nb b)
                                   hex
                                   j*
                                   (fxand m (fxnot (fxlshift 1 b)))
                                   nb))))))]))

;; 降序迭代 = vendor in-bitset/reverse (O(N) 线性复杂度，无大整数逐位复制)
(define (in-intbits/descending bs)
  (check-finite-intbits-internal 'in-intbits/descending bs)
  (make-do-sequence
   (lambda ()
     (cond
       [(eqv? bs 0)
        (values values values #f (lambda (_) #f) #f #f)]
       [(fixnum? bs)
        (define (fx-desc-state f)
          (and (not (fx= f 0))
               (let ([b (fx- (integer-length f) 1)])
                 (cons b (fxand f (fxnot (fxlshift 1 b)))))))
        (values car
                (lambda (st) (fx-desc-state (cdr st)))
                (fx-desc-state bs)
                pair?
                #f
                #f)]
       [else
        (define hex (number->string bs 16))
        (define len (string-length hex))
        (define m0 (hex-char->nibble (string-ref hex 0)))
        (define base0 (* (fx- len 1) 4))
        (values desc-hex-state-pos
                (lambda (st)
                  (advance-desc-hex (desc-hex-state-hex st)
                                    len
                                    (desc-hex-state-j st)
                                    (desc-hex-state-nib st)
                                    (desc-hex-state-nib-base st)))
                (advance-desc-hex hex len 0 m0 base0)
                desc-hex-state?
                #f
                #f)]))))

(define (check-finite-intbits-internal who bs)
  (unless (intbits-finite? bs)
    (raise-argument-error who "intbits-finite?" bs)))

;; ========================================
;; ID 类型（构造器不导出）
;; ========================================

(struct vertex-id (val) #:transparent)
(struct edge-id (val) #:transparent)

(define (vertex-id-compare a b)
  (unless (vertex-id? a)
    (raise-argument-error 'vertex-id-compare "vertex-id?" 0 a b))
  (unless (vertex-id? b)
    (raise-argument-error 'vertex-id-compare "vertex-id?" 1 a b))
  (let ([av (vertex-id-val a)] [bv (vertex-id-val b)])
    (cond [(< av bv) '<] [(= av bv) '=] [else '>])))

(define (edge-id-compare a b)
  (unless (edge-id? a)
    (raise-argument-error 'edge-id-compare "edge-id?" 0 a b))
  (unless (edge-id? b)
    (raise-argument-error 'edge-id-compare "edge-id?" 1 a b))
  (let ([av (edge-id-val a)] [bv (edge-id-val b)])
    (cond [(< av bv) '<] [(= av bv) '=] [else '>])))

;; ============================================================
;; 底层实现
;; ============================================================

(struct graph
  (
    next-vertex-id    ; integer: 下一个新顶点 ID
    next-edge-id      ; integer: 下一个新边 ID
    vertices          ; intbits: 活跃顶点 ID 值
    edges             ; intbits: 活跃边 ID 值
    vertex-count*     ; integer
    edge-count*       ; integer
    edge-src*         ; intmap: edge-val → vertex-val
    edge-dst*         ; intmap: edge-val → vertex-val
    edge-pair*        ; intmap: edge-val → edge-val
    in-edges*         ; intmap: vertex-val → intbits
    out-edges*        ; intmap: vertex-val → intbits
    adjacency         ; intmap: vertex-val → intmap → intbits
  )
  #:transparent
  #:methods gen:graph-view
  [(define (graph-view-vertex-bits g) (graph-vertices-set-impl g))
   (define (graph-view-succ-bits g id) (graph-successors-impl g id))
   (define (graph-view-pred-bits g id) (graph-predecessors-impl g id))
   (define (graph-view-node->id g node)
     (unless (vertex-id? node)
       (raise-argument-error 'graph-view-node->id "vertex-id?" 1 g node))
     (define vid (vertex-id-val node))
     (unless (graph-vertex?-impl g vid)
       (raise-arguments-error 'graph-view-node->id
                              "vertex does not exist in graph"
                              "vertex" node))
     vid)
   (define (graph-view-directed? g) #t)
   (define (graph-view-multi? g) #t)
   (define (graph-view-edge-labeled? g) #t)])

(define graph-empty
  (graph
    0
    0
    intbits-empty
    intbits-empty
    0
    0
    intmap-empty
    intmap-empty
    intmap-empty
    intmap-empty
    intmap-empty
    intmap-empty))

;; ---- ID 分配 ----

(define (alloc-vertex-id g)
  (match-define (graph next-v next-e verts edges
                       v-cnt e-cnt e-src e-dst e-pair
                       in-e out-e adj) g)
  (values (graph (add1 next-v) next-e
                 verts edges v-cnt e-cnt e-src e-dst e-pair
                 in-e out-e adj)
          next-v))

(define (alloc-edge-id g)
  (match-define (graph next-v next-e verts edges
                       v-cnt e-cnt e-src e-dst e-pair
                       in-e out-e adj) g)
  (values (graph next-v (add1 next-e)
                 verts edges v-cnt e-cnt e-src e-dst e-pair
                 in-e out-e adj)
          next-e))

;; ---- 顶点操作 (impl) ----

(define (graph-add-vertex-impl g)
  (define-values (g1 vid) (alloc-vertex-id g))
  (match-define (graph next-v next-e verts edges
                       v-cnt e-cnt e-src e-dst e-pair
                       in-e out-e adj) g1)
  (values
    (graph next-v next-e
           (intbits-set verts vid)
           edges
           (add1 v-cnt)
           e-cnt
           e-src e-dst e-pair
           (intmap-set in-e vid intbits-empty)
           (intmap-set out-e vid intbits-empty)
           (intmap-set adj vid intmap-empty))
    vid))

(define (graph-vertex?-impl g vid)
  (intbits-ref (graph-vertices g) vid))

(define (graph-vertices-set-impl g)
  (graph-vertices g))

(define (graph-vertex-count-impl g)
  (graph-vertex-count* g))

(define (graph-remove-vertex-impl g vid)
  (match-define (graph next-v next-e verts edges
                       v-cnt e-cnt e-src e-dst e-pair
                       in-e-map out-e-map adj) g)
  (graph next-v next-e
         (intbits-clear verts vid)
         edges
         (sub1 v-cnt)
         e-cnt
         e-src e-dst e-pair
         (intmap-remove in-e-map vid)
         (intmap-remove out-e-map vid)
         (intmap-remove adj vid)))

;; ---- 边操作 (impl) ----

(define (graph-add-edge-impl g src-v dst-v)
  (define-values (g1 eid) (alloc-edge-id g))
  (match-define (graph next-v next-e verts edges
                       v-cnt e-cnt e-src e-dst e-pair
                       in-e out-e adj) g1)

  (define new-e-src (intmap-set e-src eid src-v))
  (define new-e-dst (intmap-set e-dst eid dst-v))

  (define src-out (intmap-ref out-e src-v intbits-empty))
  (define dst-in (intmap-ref in-e dst-v intbits-empty))
  (define new-out-e (intmap-set out-e src-v (intbits-set src-out eid)))
  (define new-in-e (intmap-set in-e dst-v (intbits-set dst-in eid)))

  (define src-adj (intmap-ref adj src-v intmap-empty))
  (define src-dst-edges (intmap-ref src-adj dst-v intbits-empty))
  (define new-src-adj (intmap-set src-adj dst-v (intbits-set src-dst-edges eid)))
  (define new-adj (intmap-set adj src-v new-src-adj))

  (values
    (graph next-v next-e
           verts
           (intbits-set edges eid)
           v-cnt
           (add1 e-cnt)
           new-e-src new-e-dst e-pair
           new-in-e new-out-e new-adj)
    eid))

(define (graph-add-edge-pair-impl g v1 v2)
  (define-values (g1 e1) (graph-add-edge-impl g v1 v2))
  (define-values (g2 e2) (graph-add-edge-impl g1 v2 v1))
  (match-define (graph next-v next-e verts edges
                       v-cnt e-cnt e-src e-dst e-pair
                       in-e out-e adj) g2)
  (define new-e-pair
    (intmap-set (intmap-set e-pair e1 e2) e2 e1))
  (values
    (graph next-v next-e verts edges
           v-cnt e-cnt e-src e-dst new-e-pair
           in-e out-e adj)
    e1 e2))

(define (graph-edge?-impl g eid)
  (intbits-ref (graph-edges g) eid))

(define (graph-edges-set-impl g)
  (graph-edges g))

(define (graph-edge-count-impl g)
  (graph-edge-count* g))

(define (graph-edge-src-impl g eid)
  (intmap-ref (graph-edge-src* g) eid #f))

(define (graph-edge-dst-impl g eid)
  (intmap-ref (graph-edge-dst* g) eid #f))

(define (graph-edge-endpoints-impl g eid)
  (values (graph-edge-src-impl g eid) (graph-edge-dst-impl g eid)))

(define (graph-edge-pair-impl g eid)
  (intmap-ref (graph-edge-pair* g) eid #f))

(define (graph-remove-edge-impl g eid)
  (define src-v (graph-edge-src-impl g eid))
  (define dst-v (graph-edge-dst-impl g eid))
  (define paired (graph-edge-pair-impl g eid))

  (match-define (graph next-v next-e verts edges
                       v-cnt e-cnt e-src e-dst e-pair
                       in-e out-e adj) g)

  (define new-e-src (intmap-remove e-src eid))
  (define new-e-dst (intmap-remove e-dst eid))

  (define new-e-pair
    (if paired
        (intmap-remove (intmap-remove e-pair eid) paired)
        (intmap-remove e-pair eid)))

  (define src-out (intmap-ref out-e src-v intbits-empty))
  (define new-out-e (intmap-set out-e src-v (intbits-clear src-out eid)))

  (define dst-in (intmap-ref in-e dst-v intbits-empty))
  (define new-in-e (intmap-set in-e dst-v (intbits-clear dst-in eid)))

  (define src-adj (intmap-ref adj src-v intmap-empty))
  (define src-dst-edges (intmap-ref src-adj dst-v intbits-empty))
  (define new-src-dst-edges (intbits-clear src-dst-edges eid))
  (define new-src-adj
    (if (intbits-empty? new-src-dst-edges)
        (intmap-remove src-adj dst-v)
        (intmap-set src-adj dst-v new-src-dst-edges)))
  (define new-adj (intmap-set adj src-v new-src-adj))

  (graph next-v next-e
         verts
         (intbits-clear edges eid)
         v-cnt
         (sub1 e-cnt)
         new-e-src new-e-dst new-e-pair
         new-in-e new-out-e new-adj))

(define (graph-remove-edge*-impl g eid)
  (define paired (graph-edge-pair-impl g eid))
  (define g1 (graph-remove-edge-impl g eid))
  (if (and paired (graph-edge?-impl g1 paired))
      (graph-remove-edge-impl g1 paired)
      g1))

;; ---- 邻接查询 (impl) ----

(define (graph-in-edges-impl g vid)
  (intmap-ref (graph-in-edges* g) vid intbits-empty))

(define (graph-out-edges-impl g vid)
  (intmap-ref (graph-out-edges* g) vid intbits-empty))

(define (graph-in-degree-impl g vid)
  (intbits-count (graph-in-edges-impl g vid)))

(define (graph-out-degree-impl g vid)
  (intbits-count (graph-out-edges-impl g vid)))

(define (graph-edges-between-impl g src-v dst-v)
  (define src-adj (intmap-ref (graph-adjacency g) src-v #f))
  (if src-adj
      (intmap-ref src-adj dst-v intbits-empty)
      intbits-empty))

(define (graph-has-edge-to?-impl g src-v dst-v)
  (not (intbits-empty? (graph-edges-between-impl g src-v dst-v))))

(define (graph-successors-impl g vid)
  (define v-adj (intmap-ref (graph-adjacency g) vid #f))
  (if v-adj
      (for/intbits ([kv (in-intmap-pairs v-adj)])
        (car kv))
      intbits-empty))

(define (graph-predecessors-impl g vid)
  (define in-e (graph-in-edges-impl g vid))
  (for/intbits ([eid (in-intbits in-e)])
    (graph-edge-src-impl g eid)))

;; ============================================================
;; 安全 API
;; ============================================================

(define (check-graph who g all-args)
  (unless (graph? g)
    (apply raise-argument-error who "graph?" 0 all-args)))

(define (check-vertex-id who g v pos all-args)
  (unless (vertex-id? v)
    (apply raise-argument-error who "vertex-id?" pos all-args))
  (unless (graph-vertex?-impl g (vertex-id-val v))
    (raise-arguments-error who
                           "vertex does not exist in graph"
                           "vertex" v)))

(define (check-edge-id who g e pos all-args)
  (unless (edge-id? e)
    (apply raise-argument-error who "edge-id?" pos all-args))
  (unless (graph-edge?-impl g (edge-id-val e))
    (raise-arguments-error who
                           "edge does not exist in graph"
                           "edge" e)))

;; ---- 顶点操作 ----

(define (graph-add-vertex g)
  (check-graph 'graph-add-vertex g (list g))
  (define-values (g* vid) (graph-add-vertex-impl g))
  (values g* (vertex-id vid)))

(define (graph-vertex? g v)
  (check-graph 'graph-vertex? g (list g v))
  (if (vertex-id? v)
      (graph-vertex?-impl g (vertex-id-val v))
      #f))

(define (graph-vertices-set g)
  (check-graph 'graph-vertices-set g (list g))
  (for/pvector ([v (in-intbits (graph-vertices-set-impl g))])
    (vertex-id v)))

(define (graph-vertex-count g)
  (check-graph 'graph-vertex-count g (list g))
  (graph-vertex-count-impl g))

(define (graph-remove-vertex g v)
  (define args (list g v))
  (check-graph 'graph-remove-vertex g args)
  (check-vertex-id 'graph-remove-vertex g v 1 args)
  (define vid (vertex-id-val v))
  (define in-e (graph-in-edges-impl g vid))
  (define out-e (graph-out-edges-impl g vid))
  (unless (intbits-empty? in-e)
    (raise-arguments-error 'graph-remove-vertex
                           "vertex has in-edges"
                           "vertex" v))
  (unless (intbits-empty? out-e)
    (raise-arguments-error 'graph-remove-vertex
                           "vertex has out-edges"
                           "vertex" v))
  (graph-remove-vertex-impl g vid))

(define (graph-remove-vertex* g v)
  (define args (list g v))
  (check-graph 'graph-remove-vertex* g args)
  (check-vertex-id 'graph-remove-vertex* g v 1 args)
  (define vid (vertex-id-val v))
  (define in-e (graph-in-edges-impl g vid))
  (define out-e (graph-out-edges-impl g vid))
  (define all-edges (intbits-union in-e out-e))
  (define g1
    (for/fold ([g g])
              ([eid (in-intbits all-edges)])
      (if (graph-edge?-impl g eid)
          (graph-remove-edge-impl g eid)
          g)))
  (graph-remove-vertex-impl g1 vid))

;; ---- 边操作 ----

(define (graph-add-edge g src dst)
  (define args (list g src dst))
  (check-graph 'graph-add-edge g args)
  (check-vertex-id 'graph-add-edge g src 1 args)
  (check-vertex-id 'graph-add-edge g dst 2 args)
  (define-values (g* eid)
    (graph-add-edge-impl g (vertex-id-val src) (vertex-id-val dst)))
  (values g* (edge-id eid)))

(define (graph-add-edge-pair g v1 v2)
  (define args (list g v1 v2))
  (check-graph 'graph-add-edge-pair g args)
  (check-vertex-id 'graph-add-edge-pair g v1 1 args)
  (check-vertex-id 'graph-add-edge-pair g v2 2 args)
  (define-values (g* e1 e2)
    (graph-add-edge-pair-impl g (vertex-id-val v1) (vertex-id-val v2)))
  (values g* (edge-id e1) (edge-id e2)))

(define (graph-edge? g e)
  (check-graph 'graph-edge? g (list g e))
  (if (edge-id? e)
      (graph-edge?-impl g (edge-id-val e))
      #f))

(define (graph-edges-set g)
  (check-graph 'graph-edges-set g (list g))
  (for/pvector ([e (in-intbits (graph-edges-set-impl g))])
    (edge-id e)))

(define (graph-edge-count g)
  (check-graph 'graph-edge-count g (list g))
  (graph-edge-count-impl g))

(define (graph-edge-src g e)
  (define args (list g e))
  (check-graph 'graph-edge-src g args)
  (check-edge-id 'graph-edge-src g e 1 args)
  (vertex-id (graph-edge-src-impl g (edge-id-val e))))

(define (graph-edge-dst g e)
  (define args (list g e))
  (check-graph 'graph-edge-dst g args)
  (check-edge-id 'graph-edge-dst g e 1 args)
  (vertex-id (graph-edge-dst-impl g (edge-id-val e))))

(define (graph-edge-endpoints g e)
  (define args (list g e))
  (check-graph 'graph-edge-endpoints g args)
  (check-edge-id 'graph-edge-endpoints g e 1 args)
  (define-values (src dst) (graph-edge-endpoints-impl g (edge-id-val e)))
  (values (vertex-id src) (vertex-id dst)))

(define (graph-edge-pair g e)
  (define args (list g e))
  (check-graph 'graph-edge-pair g args)
  (check-edge-id 'graph-edge-pair g e 1 args)
  (define paired (graph-edge-pair-impl g (edge-id-val e)))
  (and paired (edge-id paired)))

(define (graph-remove-edge g e)
  (define args (list g e))
  (check-graph 'graph-remove-edge g args)
  (check-edge-id 'graph-remove-edge g e 1 args)
  (graph-remove-edge-impl g (edge-id-val e)))

(define (graph-remove-edge* g e)
  (define args (list g e))
  (check-graph 'graph-remove-edge* g args)
  (check-edge-id 'graph-remove-edge* g e 1 args)
  (graph-remove-edge*-impl g (edge-id-val e)))

(define (graph-remove-edge-between g src dst)
  (define args (list g src dst))
  (check-graph 'graph-remove-edge-between g args)
  (check-vertex-id 'graph-remove-edge-between g src 1 args)
  (check-vertex-id 'graph-remove-edge-between g dst 2 args)
  (define edges
    (graph-edges-between-impl g (vertex-id-val src) (vertex-id-val dst)))
  (cond
    [(intbits-empty? edges)
     (raise-arguments-error 'graph-remove-edge-between
                            "no edge between vertices"
                            "src" src
                            "dst" dst)]
    [(> (intbits-count edges) 1)
     (raise-arguments-error 'graph-remove-edge-between
                            "multiple edges between vertices; use graph-remove-edges-between"
                            "src" src
                            "dst" dst)]
    [else
     (graph-remove-edge-impl g (intbits-first edges))]))

(define (graph-remove-edges-between g src dst)
  (define args (list g src dst))
  (check-graph 'graph-remove-edges-between g args)
  (check-vertex-id 'graph-remove-edges-between g src 1 args)
  (check-vertex-id 'graph-remove-edges-between g dst 2 args)
  (define edges
    (graph-edges-between-impl g (vertex-id-val src) (vertex-id-val dst)))
  (for/fold ([g g])
            ([eid (in-intbits edges)])
    (graph-remove-edge-impl g eid)))

;; ---- 邻接查询 ----

(define (graph-in-edges g v)
  (define args (list g v))
  (check-graph 'graph-in-edges g args)
  (check-vertex-id 'graph-in-edges g v 1 args)
  (for/pvector ([e (in-intbits (graph-in-edges-impl g (vertex-id-val v)))])
    (edge-id e)))

(define (graph-out-edges g v)
  (define args (list g v))
  (check-graph 'graph-out-edges g args)
  (check-vertex-id 'graph-out-edges g v 1 args)
  (for/pvector ([e (in-intbits (graph-out-edges-impl g (vertex-id-val v)))])
    (edge-id e)))

(define (graph-in-degree g v)
  (define args (list g v))
  (check-graph 'graph-in-degree g args)
  (check-vertex-id 'graph-in-degree g v 1 args)
  (graph-in-degree-impl g (vertex-id-val v)))

(define (graph-out-degree g v)
  (define args (list g v))
  (check-graph 'graph-out-degree g args)
  (check-vertex-id 'graph-out-degree g v 1 args)
  (graph-out-degree-impl g (vertex-id-val v)))

(define (graph-edges-between g src dst)
  (define args (list g src dst))
  (check-graph 'graph-edges-between g args)
  (check-vertex-id 'graph-edges-between g src 1 args)
  (check-vertex-id 'graph-edges-between g dst 2 args)
  (for/pvector ([e (in-intbits (graph-edges-between-impl
                                g (vertex-id-val src) (vertex-id-val dst)))])
    (edge-id e)))

(define (graph-has-edge-to? g src dst)
  (define args (list g src dst))
  (check-graph 'graph-has-edge-to? g args)
  (check-vertex-id 'graph-has-edge-to? g src 1 args)
  (check-vertex-id 'graph-has-edge-to? g dst 2 args)
  (graph-has-edge-to?-impl g (vertex-id-val src) (vertex-id-val dst)))

(define (graph-successors g v)
  (define args (list g v))
  (check-graph 'graph-successors g args)
  (check-vertex-id 'graph-successors g v 1 args)
  (for/pvector ([vid (in-intbits (graph-successors-impl g (vertex-id-val v)))])
    (vertex-id vid)))

(define (graph-predecessors g v)
  (define args (list g v))
  (check-graph 'graph-predecessors g args)
  (check-vertex-id 'graph-predecessors g v 1 args)
  (for/pvector ([vid (in-intbits (graph-predecessors-impl g (vertex-id-val v)))])
    (vertex-id vid)))

;; ---- 迭代 ----

(define (in-graph-vertices g)
  (check-graph 'in-graph-vertices g (list g))
  (sequence-map vertex-id (in-intbits (graph-vertices-set-impl g))))

(define (in-graph-edges g)
  (check-graph 'in-graph-edges g (list g))
  (sequence-map edge-id (in-intbits (graph-edges-set-impl g))))

;; Three-valued sequence yielding (values edge-id src-vertex-id dst-vertex-id)
(define (in-graph-out-edges g v)
  (define args (list g v))
  (check-graph 'in-graph-out-edges g args)
  (check-vertex-id 'in-graph-out-edges g v 1 args)
  (define vid (vertex-id-val v))
  (define out-eids (intbits->list (graph-out-edges-impl g vid)))
  (make-do-sequence
   (lambda ()
     (values
      (lambda (st)
        (define eid (car st))
        (define-values (src dst) (graph-edge-endpoints-impl g eid))
        (values (edge-id eid) (vertex-id src) (vertex-id dst)))
      cdr
      out-eids
      pair?
      #f
      #f))))

(define (in-graph-successors g v)
  (define args (list g v))
  (check-graph 'in-graph-successors g args)
  (check-vertex-id 'in-graph-successors g v 1 args)
  (sequence-map vertex-id (in-intbits (graph-successors-impl g (vertex-id-val v)))))

(define (in-graph-predecessors g v)
  (define args (list g v))
  (check-graph 'in-graph-predecessors g args)
  (check-vertex-id 'in-graph-predecessors g v 1 args)
  (sequence-map vertex-id (in-intbits (graph-predecessors-impl g (vertex-id-val v)))))

;; ============================================================
;; 节点解析与参数化校验辅助
;; ============================================================

(define (resolve-view-node-id who g pos all-args node)
  (cond
    [(graph? g)
     (check-vertex-id who g node pos all-args)
     (vertex-id-val node)]
    [(ugraph? g)
     (or (ugraph-vertex->id g node)
         (raise-arguments-error who
                                "vertex does not exist in graph"
                                "vertex" node))]
    [else
     (define id (graph-view-node->id g node))
     (unless (and (exact-nonnegative-integer? id)
                  (intbits-ref (graph-view-vertex-bits g) id))
       (raise-arguments-error who
                              "vertex does not exist in graph"
                              "vertex" node))
     id]))

(define (check-pvector-arg who pv pos all-args)
  (unless (pvector? pv)
    (apply raise-argument-error who "pvector?" pos all-args)))

(define (check-proc1-arg who proc pos all-args)
  (unless (and (procedure? proc) (procedure-arity-includes? proc 1))
    (apply raise-argument-error who "(procedure-arity-includes/c 1)" pos all-args)))

;; ============================================================
;; SCC 算法
;; ============================================================

(define (graph-scc g)
  (check-graph-object 'graph-scc g 0 (list g))
  (define vertices (graph-view-vertex-bits g))

  (define index-counter 0)
  (define index intmap-empty)
  (define lowlink intmap-empty)
  (define on-stack intbits-empty)
  (define stack (pvector-empty))
  (define sccs (pvector-empty))

  (define (strongconnect v)
    (set! index (intmap-set index v index-counter))
    (set! lowlink (intmap-set lowlink v index-counter))
    (set! index-counter (add1 index-counter))

    (set! stack (pvector-cons-right stack v))
    (set! on-stack (intbits-set on-stack v))

    (define succs (graph-view-succ-bits g v))
    (for ([w (in-intbits/descending succs)])
      (cond
        [(not (intmap-has-key? index w))
         (strongconnect w)
         (define new-low (min (intmap-ref lowlink v 0) (intmap-ref lowlink w 0)))
         (set! lowlink (intmap-set lowlink v new-low))]
        [(intbits-ref on-stack w)
         (define new-low (min (intmap-ref lowlink v 0) (intmap-ref index w 0)))
         (set! lowlink (intmap-set lowlink v new-low))]))

    (when (= (intmap-ref lowlink v 0) (intmap-ref index v 0))
      (define-values (members new-stack)
        (let loop ([acc null] [stk stack])
          (define-values (top stk*) (pvector-pop-right stk))
          (set! on-stack (intbits-clear on-stack top))
          (define acc* (cons top acc))
          (if (= top v)
              (values acc* stk*)
              (loop acc* stk*))))
      (set! stack new-stack)
      (set! sccs (pvector-cons-right sccs (list->intbits members)))))

  (for ([v (in-intbits/descending vertices)])
    (unless (intmap-has-key? index v)
      (strongconnect v)))

  sccs)

(define (graph-condensation g)
  (check-graph-object 'graph-condensation g 0 (list g))
  (define sccs (graph-scc g))

  (define node->scc
    (for/fold ([m intmap-empty])
              ([scc (in-pvector sccs)]
               [id (in-naturals)])
      (for/fold ([m* m]) ([v (in-intbits/descending scc)])
        (intmap-set m* v id))))

  (define vertices (graph-view-vertex-bits g))
  (define scc-adj
    (for/fold ([adj intmap-empty])
              ([v (in-intbits/descending vertices)])
      (define src-scc (intmap-ref node->scc v 0))
      (define succs (graph-view-succ-bits g v))
      (for/fold ([adj* adj])
                ([w (in-intbits/descending succs)])
        (define dst-scc (intmap-ref node->scc w 0))
        (if (= src-scc dst-scc)
            adj*
            (let ([existing (intmap-ref adj* src-scc intbits-empty)])
              (intmap-set adj* src-scc (intbits-set existing dst-scc)))))))

  (define (scc-successors scc-idx)
    (unless (exact-nonnegative-integer? scc-idx)
      (raise-argument-error 'scc-successors "exact-nonnegative-integer?" scc-idx))
    (intmap-ref scc-adj scc-idx intbits-empty))

  (values node->scc sccs scc-successors))

;; ---- 参数化 SCC ----

(define (scc-tarjan node-compare nodes get-successors)
  (define args (list node-compare nodes get-successors))
  (check-pvector-arg 'scc-tarjan nodes 1 args)
  (check-proc1-arg 'scc-tarjan get-successors 2 args)
  (define index-counter 0)
  (define index (hash))
  (define lowlink (hash))
  (define on-stack (hash))
  (define stack (pvector-empty))
  (define sccs (pvector-empty))

  (define (strongconnect node)
    (set! index (hash-set index node index-counter))
    (set! lowlink (hash-set lowlink node index-counter))
    (set! index-counter (+ index-counter 1))

    (set! stack (pvector-cons-right stack node))
    (set! on-stack (hash-set on-stack node #t))

    (for ([succ (in-pvector (get-successors node))])
      (cond
        [(not (hash-has-key? index succ))
         (strongconnect succ)
         (define new-low (min (hash-ref lowlink node 0) (hash-ref lowlink succ 0)))
         (set! lowlink (hash-set lowlink node new-low))]
        [(hash-has-key? on-stack succ)
         (define new-low (min (hash-ref lowlink node 0) (hash-ref index succ 0)))
         (set! lowlink (hash-set lowlink node new-low))]))

    (when (= (hash-ref lowlink node 0) (hash-ref index node 0))
      (define-values (scc new-stack)
        (let loop ([component (pvector-empty)] [stk stack])
          (define-values (top stk*) (pvector-pop-right stk))
          (set! on-stack (hash-remove on-stack top))
          (define new-component (pvector-cons-left component top))
          (if (equal? top node)
              (values new-component stk*)
              (loop new-component stk*))))
      (set! stack new-stack)
      (set! sccs (pvector-cons-right sccs scc))))

  (for ([node (in-pvector nodes)])
    (unless (hash-has-key? index node)
      (strongconnect node)))

  sccs)

(define (scc-kosaraju node-compare nodes get-successors get-predecessors)
  (define args (list node-compare nodes get-successors get-predecessors))
  (check-pvector-arg 'scc-kosaraju nodes 1 args)
  (check-proc1-arg 'scc-kosaraju get-successors 2 args)
  (check-proc1-arg 'scc-kosaraju get-predecessors 3 args)
  (define visited (hash))
  (define finish-order (pvector-empty))

  (define (dfs1 node)
    (unless (hash-has-key? visited node)
      (set! visited (hash-set visited node #t))
      (for ([succ (in-pvector (get-successors node))])
        (dfs1 succ))
      (set! finish-order (pvector-cons-right finish-order node))))

  (for ([node (in-pvector nodes)])
    (dfs1 node))

  (set! visited (hash))
  (define sccs (pvector-empty))

  (define (dfs2 node component)
    (cond
      [(hash-has-key? visited node) component]
      [else
       (set! visited (hash-set visited node #t))
       (define new-component (pvector-cons-right component node))
       (for/fold ([comp new-component])
                 ([pred (in-pvector (get-predecessors node))])
         (dfs2 pred comp))]))

  (for ([node (in-pvector (pvector-reverse finish-order))])
    (unless (hash-has-key? visited node)
      (set! sccs (pvector-cons-right sccs (dfs2 node (pvector-empty))))))

  sccs)

(define (condensation-graph node-compare nodes get-successors)
  (define args (list node-compare nodes get-successors))
  (check-pvector-arg 'condensation-graph nodes 1 args)
  (check-proc1-arg 'condensation-graph get-successors 2 args)
  (define sccs (scc-tarjan node-compare nodes get-successors))

  (define node->scc-id
    (for/fold ([m (hash)])
              ([scc (in-pvector sccs)]
               [id (in-naturals)])
      (for/fold ([m* m])
                ([node (in-pvector scc)])
        (hash-set m* node id))))

  (define scc-adj
    (for/fold ([adj intmap-empty])
              ([node (in-pvector nodes)])
      (define src-scc (hash-ref node->scc-id node 0))
      (for/fold ([adj* adj])
                ([succ (in-pvector (get-successors node))])
        (define dst-scc (hash-ref node->scc-id succ 0))
        (if (= src-scc dst-scc)
            adj*
            (let ([existing (intmap-ref adj* src-scc intmap-empty)])
              (intmap-set adj* src-scc (intmap-set existing dst-scc #t)))))))

  (define (scc-successors scc-idx)
    (unless (exact-nonnegative-integer? scc-idx)
      (raise-argument-error 'scc-successors "exact-nonnegative-integer?" scc-idx))
    (define adj-map (intmap-ref scc-adj scc-idx intmap-empty))
    (list->pvector
     (for/list ([k (in-intmap-keys adj-map)]) k)))

  (values node->scc-id sccs scc-successors))

;; scc-id: supports both intmap (returned by graph-condensation) and dict (returned by condensation-graph)
(define (scc-id node->scc-id node)
  (cond
    [(intmap? node->scc-id)
     (cond
       [(vertex-id? node) (intmap-ref node->scc-id (vertex-id-val node) #f)]
       [(exact-integer? node) (intmap-ref node->scc-id node #f)]
       [else #f])]
    [(dict? node->scc-id)
     (dict-ref node->scc-id node #f)]
    [else
     (raise-argument-error 'scc-id "(or/c intmap? dict?)" 0 node->scc-id node)]))

(define (scc-members scc-nodes scc-id)
  (unless (pvector? scc-nodes)
    (raise-argument-error 'scc-members "pvector?" 0 scc-nodes scc-id))
  (unless (exact-nonnegative-integer? scc-id)
    (raise-argument-error 'scc-members "exact-nonnegative-integer?" 1 scc-nodes scc-id))
  (pvector-ref scc-nodes scc-id))

;; ============================================================
;; 遍历算法
;; ============================================================

(define (graph-dfs-preorder g start)
  (define args (list g start))
  (check-graph-object 'graph-dfs-preorder g 0 args)
  (define start-val (resolve-view-node-id 'graph-dfs-preorder g 1 args start))
  (define visited intbits-empty)

  (define (visit v result)
    (cond
      [(intbits-ref visited v) result]
      [else
       (set! visited (intbits-set visited v))
       (define result* (pvector-cons-right result v))
       (for/fold ([r result*])
                 ([succ (in-intbits/descending (graph-view-succ-bits g v))])
         (visit succ r))]))

  (visit start-val (pvector-empty)))

(define (graph-dfs-postorder g start)
  (define args (list g start))
  (check-graph-object 'graph-dfs-postorder g 0 args)
  (define start-val (resolve-view-node-id 'graph-dfs-postorder g 1 args start))
  (define visited intbits-empty)

  (define (visit v result)
    (cond
      [(intbits-ref visited v) result]
      [else
       (set! visited (intbits-set visited v))
       (define result*
         (for/fold ([r result])
                   ([succ (in-intbits/descending (graph-view-succ-bits g v))])
           (visit succ r)))
       (pvector-cons-right result* v)]))

  (visit start-val (pvector-empty)))

(define (graph-dfs-reverse-postorder g start)
  (define args (list g start))
  (check-graph-object 'graph-dfs-reverse-postorder g 0 args)
  (define start-val (resolve-view-node-id 'graph-dfs-reverse-postorder g 1 args start))
  (define visited intbits-empty)

  (define (visit v result)
    (cond
      [(intbits-ref visited v) result]
      [else
       (set! visited (intbits-set visited v))
       (define result*
         (for/fold ([r result])
                   ([succ (in-intbits/descending (graph-view-succ-bits g v))])
           (visit succ r)))
       (pvector-cons-right result* v)]))

  (pvector-reverse (visit start-val (pvector-empty))))

(define (graph-bfs g start)
  (define args (list g start))
  (check-graph-object 'graph-bfs g 0 args)
  (define start-val (resolve-view-node-id 'graph-bfs g 1 args start))
  (define visited (intbits-set intbits-empty start-val))

  (let loop ([queue (pvector-cons-right (pvector-empty) start-val)]
             [result (pvector-empty)])
    (cond
      [(pvector-empty? queue) result]
      [else
       (define-values (v queue*) (pvector-pop-left queue))
       (define result* (pvector-cons-right result v))
       (define-values (new-queue new-visited)
         (for/fold ([q queue*] [vis visited])
                   ([succ (in-intbits/descending (graph-view-succ-bits g v))])
           (if (intbits-ref vis succ)
               (values q vis)
               (values (pvector-cons-right q succ)
                       (intbits-set vis succ)))))
       (set! visited new-visited)
       (loop new-queue result*)])))

(define (graph-topo-sort g)
  (check-graph-object 'graph-topo-sort g 0 (list g))
  (define vertices (graph-view-vertex-bits g))
  (define in-degree
    (for/fold ([m intmap-empty])
              ([v (in-intbits/descending vertices)])
      (intmap-set m v (intbits-count (graph-view-pred-bits g v)))))

  (define initial-queue
    (for/fold ([q (pvector-empty)])
              ([v (in-intbits/descending vertices)])
      (if (= (intmap-ref in-degree v 0) 0)
          (pvector-cons-right q v)
          q)))

  (define vertex-count (intbits-count vertices))

  (let loop ([queue initial-queue]
             [result (pvector-empty)]
             [degrees in-degree])
    (cond
      [(pvector-empty? queue)
       (if (= (pvector-length result) vertex-count)
           result
           #f)]
      [else
       (define-values (v queue*) (pvector-pop-left queue))
       (define result* (pvector-cons-right result v))
       (define-values (new-queue new-degrees)
         (for/fold ([q queue*] [d degrees])
                   ([succ (in-intbits/descending (graph-view-succ-bits g v))])
           (define new-deg (- (intmap-ref d succ 0) 1))
           (define d* (intmap-set d succ new-deg))
           (if (= new-deg 0)
               (values (pvector-cons-right q succ) d*)
               (values q d*))))
       (loop new-queue result* new-degrees)])))

;; ---- 参数化遍历 ----

(define (dfs-preorder node-compare get-successors start)
  (check-proc1-arg 'dfs-preorder get-successors 1 (list node-compare get-successors start))
  (define visited (hash))

  (define (visit node result)
    (cond
      [(hash-has-key? visited node) result]
      [else
       (set! visited (hash-set visited node #t))
       (define result* (pvector-cons-right result node))
       (for/fold ([r result*])
                 ([succ (in-pvector (get-successors node))])
         (visit succ r))]))

  (visit start (pvector-empty)))

(define (dfs-postorder node-compare get-successors start)
  (check-proc1-arg 'dfs-postorder get-successors 1 (list node-compare get-successors start))
  (define visited (hash))

  (define (visit node result)
    (cond
      [(hash-has-key? visited node) result]
      [else
       (set! visited (hash-set visited node #t))
       (define result*
         (for/fold ([r result])
                   ([succ (in-pvector (get-successors node))])
           (visit succ r)))
       (pvector-cons-right result* node)]))

  (visit start (pvector-empty)))

(define (dfs-reverse-postorder node-compare get-successors start)
  (check-proc1-arg 'dfs-reverse-postorder get-successors 1 (list node-compare get-successors start))
  (pvector-reverse (dfs-postorder node-compare get-successors start)))

(define (bfs node-compare get-successors start)
  (check-proc1-arg 'bfs get-successors 1 (list node-compare get-successors start))
  (define visited (hash-set (hash) start #t))

  (let loop ([queue (pvector-cons-right (pvector-empty) start)]
             [result (pvector-empty)])
    (cond
      [(pvector-empty? queue) result]
      [else
       (define-values (node queue*) (pvector-pop-left queue))
       (define result* (pvector-cons-right result node))
       (define-values (new-queue new-visited)
         (for/fold ([q queue*] [v visited])
                   ([succ (in-pvector (get-successors node))])
           (if (hash-has-key? v succ)
               (values q v)
               (values (pvector-cons-right q succ)
                       (hash-set v succ #t)))))
       (set! visited new-visited)
       (loop new-queue result*)])))

(define (topology-sort node-compare nodes get-successors get-predecessors)
  (define args (list node-compare nodes get-successors get-predecessors))
  (check-pvector-arg 'topology-sort nodes 1 args)
  (check-proc1-arg 'topology-sort get-successors 2 args)
  (check-proc1-arg 'topology-sort get-predecessors 3 args)
  (define in-degree
    (for/fold ([m (hash)])
              ([node (in-pvector nodes)])
      (hash-set m node (pvector-length (get-predecessors node)))))

  (define initial-queue
    (for/fold ([q (pvector-empty)])
              ([node (in-pvector nodes)])
      (if (= (hash-ref in-degree node 0) 0)
          (pvector-cons-right q node)
          q)))

  (let loop ([queue initial-queue]
             [result (pvector-empty)]
             [degrees in-degree])
    (cond
      [(pvector-empty? queue)
       (if (= (pvector-length result) (pvector-length nodes))
           result
           #f)]
      [else
       (define-values (node queue*) (pvector-pop-left queue))
       (define result* (pvector-cons-right result node))
       (define-values (new-queue new-degrees)
         (for/fold ([q queue*] [d degrees])
                   ([succ (in-pvector (get-successors node))])
           (define new-deg (- (hash-ref d succ 0) 1))
           (define d* (hash-set d succ new-deg))
           (if (= new-deg 0)
               (values (pvector-cons-right q succ) d*)
               (values q d*))))
       (loop new-queue result* new-degrees)])))

;; ============================================================
;; 可达性 / 路径算法
;; ============================================================

(define (graph-reachable-from g start)
  (define args (list g start))
  (check-graph-object 'graph-reachable-from g 0 args)
  (define start-val (resolve-view-node-id 'graph-reachable-from g 1 args start))
  (define visited intbits-empty)

  (define (visit v)
    (unless (intbits-ref visited v)
      (set! visited (intbits-set visited v))
      (for ([succ (in-intbits/descending (graph-view-succ-bits g v))])
        (visit succ))))

  (visit start-val)
  visited)

(define (graph-reachable-from-set g starts)
  (define args (list g starts))
  (check-graph-object 'graph-reachable-from-set g 0 args)
  (unless (intbits-finite? starts)
    (raise-argument-error 'graph-reachable-from-set "intbits-finite?" 1 g starts))
  (define valid-verts (graph-view-vertex-bits g))
  (unless (intbits-subset? starts valid-verts)
    (raise-arguments-error 'graph-reachable-from-set
                           "starting vertex set contains vertex not in graph"
                           "invalid vertex bits" (intbits-subtract starts valid-verts)))
  (define visited intbits-empty)

  (define (visit v)
    (unless (intbits-ref visited v)
      (set! visited (intbits-set visited v))
      (for ([succ (in-intbits/descending (graph-view-succ-bits g v))])
        (visit succ))))

  (for ([start (in-intbits/descending starts)])
    (visit start))
  visited)

(define (graph-find-path g start end)
  (define args (list g start end))
  (check-graph-object 'graph-find-path g 0 args)
  (define start-val (resolve-view-node-id 'graph-find-path g 1 args start))
  (define end-val (resolve-view-node-id 'graph-find-path g 2 args end))
  (define visited intbits-empty)

  (define (search v path)
    (cond
      [(= v end-val)
       (pvector-cons-right path v)]
      [(intbits-ref visited v) #f]
      [else
       (set! visited (intbits-set visited v))
       (define path* (pvector-cons-right path v))
       (for/or ([succ (in-intbits/descending (graph-view-succ-bits g v))])
         (search succ path*))]))

  (search start-val (pvector-empty)))

(define (graph-all-paths g start end)
  (define args (list g start end))
  (check-graph-object 'graph-all-paths g 0 args)
  (define start-val (resolve-view-node-id 'graph-all-paths g 1 args start))
  (define end-val (resolve-view-node-id 'graph-all-paths g 2 args end))

  (define (search v path visited)
    (cond
      [(= v end-val)
       (pvector-cons-right (pvector-empty) (pvector-cons-right path v))]
      [(intbits-ref visited v) (pvector-empty)]
      [else
       (define new-visited (intbits-set visited v))
       (define path* (pvector-cons-right path v))
       (for/fold ([paths (pvector-empty)])
                 ([succ (in-intbits/descending (graph-view-succ-bits g v))])
         (pvector-append paths (search succ path* new-visited)))]))

  (search start-val (pvector-empty) intbits-empty))

;; ---- 参数化可达性 ----

(define (reachable-from node-compare get-successors start)
  (check-proc1-arg 'reachable-from get-successors 1 (list node-compare get-successors start))
  (define visited (hash))

  (define (visit node result)
    (cond
      [(hash-has-key? visited node) result]
      [else
       (set! visited (hash-set visited node #t))
       (define result* (pvector-cons-right result node))
       (for/fold ([r result*])
                 ([succ (in-pvector (get-successors node))])
         (visit succ r))]))

  (visit start (pvector-empty)))

(define (reachable-from-set node-compare get-successors starts)
  (define args (list node-compare get-successors starts))
  (check-proc1-arg 'reachable-from-set get-successors 1 args)
  (check-pvector-arg 'reachable-from-set starts 2 args)
  (define visited (hash))

  (define (visit node)
    (unless (hash-has-key? visited node)
      (set! visited (hash-set visited node #t))
      (for ([succ (in-pvector (get-successors node))])
        (visit succ))))

  (for ([start (in-pvector starts)])
    (visit start))
  visited)

(define (find-path node-compare get-successors start end)
  (check-proc1-arg 'find-path get-successors 1 (list node-compare get-successors start end))
  (define visited (hash))

  (define (search node path)
    (cond
      [(equal? node end)
       (pvector-cons-right path node)]
      [(hash-has-key? visited node) #f]
      [else
       (set! visited (hash-set visited node #t))
       (define path* (pvector-cons-right path node))
       (for/or ([succ (in-pvector (get-successors node))])
         (search succ path*))]))

  (search start (pvector-empty)))

(define (all-paths node-compare get-successors start end)
  (check-proc1-arg 'all-paths get-successors 1 (list node-compare get-successors start end))
  (define (search node path visited)
    (cond
      [(equal? node end)
       (pvector-cons-right (pvector-empty) (pvector-cons-right path node))]
      [(hash-has-key? visited node) (pvector-empty)]
      [else
       (define new-visited (hash-set visited node #t))
       (define path* (pvector-cons-right path node))
       (for/fold ([paths (pvector-empty)])
                 ([succ (in-pvector (get-successors node))])
         (pvector-append paths (search succ path* new-visited)))]))

  (search start (pvector-empty) (hash)))

;; ============================================================
;; Exports
;; ============================================================

(provide vertex-id? vertex-id-val)
(provide edge-id? edge-id-val)
(provide vertex-id-compare edge-id-compare)

(provide graph graph? graph-empty)

(provide graph-add-vertex)
(provide graph-remove-vertex graph-remove-vertex*)
(provide graph-vertex? graph-vertices-set graph-vertex-count)

(provide graph-add-edge graph-add-edge-pair)
(provide graph-remove-edge graph-remove-edge*)
(provide graph-remove-edge-between graph-remove-edges-between)
(provide graph-edge? graph-edges-set graph-edge-count)
(provide graph-edge-src graph-edge-dst graph-edge-endpoints)
(provide graph-edge-pair)

(provide graph-in-edges graph-out-edges)
(provide graph-in-degree graph-out-degree)
(provide graph-edges-between graph-has-edge-to?)
(provide graph-successors graph-predecessors)

(provide in-graph-vertices in-graph-edges)
(provide in-graph-out-edges)
(provide in-graph-successors in-graph-predecessors)

(provide graph-scc graph-condensation)
(provide scc-tarjan scc-kosaraju condensation-graph)
(provide scc-id scc-members)

(provide graph-dfs-preorder graph-dfs-postorder graph-dfs-reverse-postorder)
(provide graph-bfs graph-topo-sort)
(provide dfs-preorder dfs-postorder dfs-reverse-postorder bfs topology-sort)

(provide graph-reachable-from graph-reachable-from-set)
(provide graph-find-path graph-all-paths)
(provide reachable-from reachable-from-set find-path all-paths)

;; ============================================================
;; ugraph — 无向紧凑图 (undirected graph)
;; ============================================================

(struct ugraph (vtoi itov adj nv ne)
  #:property prop:custom-write
  (lambda (g port mode)
    (fprintf port "#<ugraph: ~a vertices, ~a edges>" (ugraph-nv g) (ugraph-ne g)))
  #:methods gen:graph-view
  [(define (graph-view-vertex-bits g) (ugraph-vertex-bits g))
   (define (graph-view-succ-bits g id) (pvector-ref (ugraph-adj g) id))
   (define (graph-view-pred-bits g id) (pvector-ref (ugraph-adj g) id))
   (define (graph-view-node->id g node)
     (or (ugraph-vertex->id g node)
         (raise-arguments-error 'graph-view-node->id
                                "vertex not in graph"
                                "vertex" node)))
   (define (graph-view-directed? g) #f)
   (define (graph-view-multi? g) #f)
   (define (graph-view-edge-labeled? g) #f)])

(define (check-ugraph who g all-args)
  (unless (ugraph? g)
    (apply raise-argument-error who "ugraph?" 0 all-args)))

(define make-ugraph
  (case-lambda
    [() (ugraph (hash) (pvector-empty) (pvector-empty) 0 0)]
    [(n)
     (unless (exact-nonnegative-integer? n)
       (raise-argument-error 'make-ugraph "exact-nonnegative-integer?" n))
     (ugraph #f #f (make-pvector n intbits-empty) n 0)]))

(define (ugraph-vertex->id g v)
  (cond
    [(ugraph-vtoi g) (hash-ref (ugraph-vtoi g) v #f)]
    [(and (exact-nonnegative-integer? v) (< v (ugraph-nv g))) v]
    [else #f]))

(define (ugraph-intern who g v)
  (define vtoi (ugraph-vtoi g))
  (cond
    [vtoi
     (define existing (hash-ref vtoi v #f))
     (cond
       [existing (values existing g)]
       [else
        (define id (ugraph-nv g))
        (values id
                (ugraph (hash-set vtoi v id)
                        (pvector-cons-right (ugraph-itov g) v)
                        (pvector-cons-right (ugraph-adj g) intbits-empty)
                        (add1 id) (ugraph-ne g)))])]
    [(and (exact-nonnegative-integer? v) (< v (ugraph-nv g)))
     (values v g)]
    [else
     (raise-arguments-error who
                            "vertex out of range for integer-vertex graph"
                            "vertex" v
                            "size" (ugraph-nv g))]))

(define (ugraph-id->vertex g id)
  (if (ugraph-itov g) (pvector-ref (ugraph-itov g) id) id))

(define (ugraph-add-vertex g v)
  (check-ugraph 'ugraph-add-vertex g (list g v))
  (define-values (_id g*) (ugraph-intern 'ugraph-add-vertex g v))
  g*)

(define (ugraph-add-edge g v1 v2)
  (check-ugraph 'ugraph-add-edge g (list g v1 v2))
  (define-values (id1 g1) (ugraph-intern 'ugraph-add-edge g v1))
  (define-values (id2 g2) (ugraph-intern 'ugraph-add-edge g1 v2))
  (define adj (ugraph-adj g2))
  (cond
    [(intbits-ref (pvector-ref adj id1) id2) g2]
    [else
     (define adj1 (pvector-set adj  id1 (intbits-set (pvector-ref adj  id1) id2)))
     (define adj2 (pvector-set adj1 id2 (intbits-set (pvector-ref adj1 id2) id1)))
     (ugraph (ugraph-vtoi g2) (ugraph-itov g2) adj2 (ugraph-nv g2)
             (add1 (ugraph-ne g2)))]))

(define (ugraph-has-vertex? g v)
  (check-ugraph 'ugraph-has-vertex? g (list g v))
  (and (ugraph-vertex->id g v) #t))

(define (ugraph-has-edge? g v1 v2)
  (check-ugraph 'ugraph-has-edge? g (list g v1 v2))
  (define id1 (ugraph-vertex->id g v1))
  (define id2 (ugraph-vertex->id g v2))
  (and id1 id2 (intbits-ref (pvector-ref (ugraph-adj g) id1) id2) #t))

(define (ugraph-neighbors g v)
  (check-ugraph 'ugraph-neighbors g (list g v))
  (define id (ugraph-vertex->id g v))
  (if id (pvector-ref (ugraph-adj g) id) intbits-empty))

(define (ugraph-degree g v)
  (check-ugraph 'ugraph-degree g (list g v))
  (intbits-count (ugraph-neighbors g v)))

(define (ugraph-vertex-count g)
  (check-ugraph 'ugraph-vertex-count g (list g))
  (ugraph-nv g))

(define (ugraph-edge-count g)
  (check-ugraph 'ugraph-edge-count g (list g))
  (ugraph-ne g))

(define (in-ugraph-neighbors g v)
  (check-ugraph 'in-ugraph-neighbors g (list g v))
  (define bits (ugraph-neighbors g v))
  (if (ugraph-itov g)
      (sequence-map (lambda (nid) (ugraph-id->vertex g nid)) (in-intbits bits))
      (in-intbits bits)))

(define (ugraph-adjacent g v)
  (check-ugraph 'ugraph-adjacent g (list g v))
  (for/list ([nv (in-ugraph-neighbors g v)]) nv))

(define (in-ugraph-vertices g)
  (check-ugraph 'in-ugraph-vertices g (list g))
  (if (ugraph-itov g) (in-pvector (ugraph-itov g)) (in-range (ugraph-nv g))))

(define (ugraph-vertices g)
  (check-ugraph 'ugraph-vertices g (list g))
  (for/list ([v (in-ugraph-vertices g)]) v))

(provide make-ugraph ugraph?
         ugraph-add-vertex ugraph-add-edge
         ugraph-has-vertex? ugraph-has-edge?
         ugraph-neighbors ugraph-degree
         ugraph-vertex-count ugraph-edge-count
         ugraph-vertices ugraph-adjacent
         in-ugraph-neighbors in-ugraph-vertices)
