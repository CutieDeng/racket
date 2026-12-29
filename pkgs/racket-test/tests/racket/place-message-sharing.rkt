#lang racket/base
(require racket/place
         racket/pvector)

;; Place messages keep sharing and cycles: a value that occurs more
;; than once in a message arrives once, whether an occurrence is
;; inside or outside a pvector; a hash table that occurs more than
;; once or that reaches itself arrives with its content; and the
;; pvector rule (only immutable content) holds wherever the content
;; was reached first.

(module+ test
  ;; without OS-level places a message is not copied
  (when (place-enabled?)
    (go)))

(define (go)
  (define fails 0)
  (define (check label ok?) (unless ok? (set! fails (add1 fails)) (printf "FAIL ~a\n" label)))
  (define-values (a b) (place-channel))
  (define (rt v) (place-channel-put a v) (place-channel-get b))
  (define (refused? v) (and (not (place-message-allowed? v))
                            (with-handlers ([exn:fail? (lambda (e) #t)]) (place-channel-put a v) (place-channel-get b) #f)))
  (define (graph mk) (let ([ph (make-placeholder #f)]) (placeholder-set! ph (mk ph)) (make-reader-graph ph)))
  (define iv (vector->immutable-vector (vector 1 2)))
  (define pr '(1 2))
  (define q (pvector 7 8))
  ;; sharing, every order
  (for ([v (list iv pr q (box-immutable 1) (hash 1 2) "lit")])
    (let ([r (rt (list v (pvector v)))]) (check (list 'out-in v) (eq? (car r) (pvector-ref (cadr r) 0))))
    (let ([r (rt (list (pvector v) v))]) (check (list 'in-out v) (eq? (cadr r) (pvector-ref (car r) 0))))
    (let ([r (rt (pvector v v))]) (check (list 'in-in v) (eq? (pvector-ref r 0) (pvector-ref r 1))))
    (let ([r (rt (list v (pvector (list v)) v (pvector (pvector v))))])
      (check (list 'deep v) (and (eq? (car r) (car (pvector-ref (cadr r) 0)))
                                 (eq? (car r) (caddr r))
                                 (eq? (car r) (pvector-ref (pvector-ref (cadddr r) 0) 0))))))
  (let* ([inner (list iv)] [r (rt (list inner (pvector inner) (pvector inner)))])
    (check 'shared-substructure (and (eq? (car r) (pvector-ref (cadr r) 0)) (eq? (car r) (pvector-ref (caddr r) 0))
                                     (equal? (car r) (list (vector-immutable 1 2))))))
  ;; content round trip
  (check 'content (equal? (rt (list iv (pvector iv pr q))) (list iv (pvector iv pr q))))
  ;; refusal: a mutable value outside is fine, the same value inside a pvector is refused
  (define ms (string-copy "mutable"))
  (define mv (vector 1))
  (check 'mutable-outside-ok (equal? (rt (list ms mv)) (list "mutable" (vector 1))))
  (check 'refuse-out-in-string (refused? (list ms (pvector ms))))
  (check 'refuse-in-out-string (refused? (list (pvector ms) ms)))
  (check 'refuse-out-in-vector (refused? (list mv (pvector mv))))
  (check 'refuse-nested (refused? (list (list mv) (pvector 1 (pvector (list mv))))))
  (check 'refuse-deep-list (refused? (pvector (list 1 2 (list 3 ms)))))
  (check 'refuse-proc (refused? (pvector (lambda () 1))))
  (check 'allowed-after-refusal (equal? (rt (pvector 1 2)) (pvector 1 2)))
  (check 'allowed?-out-in (not (place-message-allowed? (list ms (pvector ms)))))
  (check 'allowed?-ok (place-message-allowed? (list iv (pvector iv))))
  ;; large message (over the small-message path)
  (let* ([big (for/list ([i 3000]) (if (even? i) iv i))] [r (rt (list big (pvector big iv)))])
    (check 'large (and (eq? (car r) (pvector-ref (cadr r) 0)) (eq? (car (car r)) (pvector-ref (cadr r) 1)) (equal? (car r) big))))
  ;; cyclic immutable data
  (let* ([cyc (graph (lambda (ph) (cons 1 ph)))] [r (rt (list cyc (pvector cyc)))])
    (check 'cdr-cycle (and (eq? (car r) (cdr (car r))) (eq? (car r) (pvector-ref (cadr r) 0)))))
  (for ([mk (list make-hash-placeholder make-hasheq-placeholder make-hasheqv-placeholder make-hashalw-placeholder)]
        [pred (list hash-equal? hash-eq? hash-eqv? hash-equal-always?)])
    (let* ([h (graph (lambda (ph) (mk (list (cons 1 ph) (cons 2 'x)))))])
      (check (list 'cyc-hash-allowed mk) (place-message-allowed? h))
      (let ([r (rt h)])
        (check (list 'cyc-hash mk) (and (hash? r) (immutable? r) (pred r) (= 2 (hash-count r)) (eq? r (hash-ref r 1)) (eq? 'x (hash-ref r 2)))))
      (let ([r (rt (list h (pvector h) h))])
        (check (list 'cyc-hash-shared mk) (and (eq? (car r) (caddr r)) (eq? (car r) (pvector-ref (cadr r) 0)) (eq? (car r) (hash-ref (car r) 1)))))))
  (let* ([h2 (graph (lambda (ph) (make-hash-placeholder (list (cons 'k (vector-immutable ph ph))))))] [r (rt h2)])
    (check 'cyc-hash-via-vector (and (eq? r (vector-ref (hash-ref r 'k) 0)) (eq? r (vector-ref (hash-ref r 'k) 1)))))
  (let* ([hm (graph (lambda (ph) (make-hash-placeholder (list (cons 1 ph) (cons 2 mv)))))])
    (check 'cyc-hash-mutable-elem-outside-ok (let ([r (rt hm)]) (and (eq? r (hash-ref r 1)) (equal? (hash-ref r 2) (vector 1)))))
    (check 'cyc-hash-mutable-elem-in-pvector-refused (refused? (pvector hm))))
  (check 'acyclic-hash (equal? (rt (hash 1 (hash 2 3))) (hash 1 (hash 2 3))))
  ;; a table that occurs more than once
  (let* ([h (hash 1 2)] [r (rt (list h h (vector-immutable h)))])
    (check 'hash-twice (and (equal? r (list h h (vector-immutable h))) (eq? (car r) (cadr r)) (eq? (car r) (vector-ref (caddr r) 0)))))
  (let* ([m (make-hash (list (cons 1 2)))] [r (rt (list m m))])
    (check 'mutable-hash-twice (and (equal? (hash-ref (car r) 1) 2) (equal? (hash-ref (cadr r) 1) 2)))
    (void))
  (for ([mk (list make-hasheq make-hasheqv make-hashalw)])
    (let* ([m (mk)]) (hash-set! m 1 2) (hash-set! m 3 (list 4))
      (let ([r (rt (vector m m))]) (check (list 'mutable-kinds mk) (and (= 2 (hash-count (vector-ref r 0))) (= 2 (hash-count (vector-ref r 1))) (equal? (hash-ref (vector-ref r 1) 3) '(4)))))))
  ;; a mutable table that reaches itself
  (let* ([m (make-hash)]) (hash-set! m 'self m) (hash-set! m 'x 1)
    (let ([r (rt m)]) (check 'cyclic-mutable-hash (and (hash? r) (eq? r (hash-ref r 'self)) (eqv? 1 (hash-ref r 'x))))))
  ;; a cyclic immutable table together with a chaperone round-trips cleanly
  (let* ([h (graph (lambda (ph) (make-hash-placeholder (list (cons 1 ph) (cons 2 'ok)))))]
         [cv (chaperone-vector (vector-immutable 1 2) (lambda (v i x) x) (lambda (v i x) x))])
    (check 'cyclic-hash+chaperone-allowed (place-message-allowed? (list h cv)))
    (let ([r (rt (list h cv))])
      (check 'cyclic-hash+chaperone-rt
             (and (hash? (car r))
                  (immutable? (car r))
                  (eq? (car r) (hash-ref (car r) 1))
                  (eq? 'ok (hash-ref (car r) 2))
                  (vector? (cadr r))
                  (immutable? (cadr r))
                  (not (impersonator? (cadr r)))
                  (equal? (cadr r) (vector-immutable 1 2))))))
  ;; chaperone-box and impersonate-box (top-level, nested, layered, and pvector boundary)
  (struct pnode (self val) #:prefab)
  (struct mpnode (val) #:prefab #:mutable)
  (struct priv (val))
  (let* ([ib (box-immutable 7)]
         [cb-imm (chaperone-box ib (lambda (b v) v) (lambda (b v) v))]
         [mb (box 10)]
         [ib-mut (impersonate-box mb (lambda (b v) (+ v 5)) (lambda (b v) v))]
         [cb-layered (chaperone-box ib-mut (lambda (b v) v) (lambda (b v) v))])
    (check 'chaperone-box-imm-allowed (place-message-allowed? cb-imm))
    (check 'impersonate-box-mut-allowed (place-message-allowed? ib-mut))
    (check 'chaperone-box-layered-allowed (place-message-allowed? cb-layered))
    (let ([r (rt (list cb-imm ib-mut cb-layered (box cb-imm) (box-immutable ib-mut) (pnode #f cb-imm)))])
      (check 'chaperone-box-rt
             (and (for/and ([x (in-list r)] [_ (in-range 5)])
                    (and (box? x) (immutable? x) (not (impersonator? x))))
                  (equal? (unbox (list-ref r 0)) 7)
                  (equal? (unbox (list-ref r 1)) 15)
                  (equal? (unbox (list-ref r 2)) 15)
                  (and (box? (unbox (list-ref r 3)))
                       (not (impersonator? (unbox (list-ref r 3))))
                       (equal? (unbox (unbox (list-ref r 3))) 7))
                  (and (box? (unbox (list-ref r 4)))
                       (not (impersonator? (unbox (list-ref r 4))))
                       (equal? (unbox (unbox (list-ref r 4))) 15))
                  (equal? (pnode-val (list-ref r 5)) (box-immutable 7))
                  (not (impersonator? (pnode-val (list-ref r 5)))))))
    (check 'chaperone-box-pvector-refused (refused? (pvector cb-imm)))
    (check 'chaperone-box-out-in-refused (refused? (list cb-imm (pvector cb-imm))))
    (check 'chaperone-box-in-out-refused (refused? (list (pvector cb-imm) cb-imm)))
    (let ([r (rt (list cb-imm (pvector ib)))])
      (check 'chaperone-box-outside-unwrapped-inside
             (and (equal? (car r) (box-immutable 7))
                  (not (impersonator? (car r)))
                  (equal? (pvector-ref (cadr r) 0) (box-immutable 7)))))
    ;; disallowed structs after a valid chaperone still get refused cleanly
    (check 'chaperone-then-mutable-prefab-refused (refused? (list cb-imm (mpnode 1))))
    (check 'chaperone-then-non-prefab-refused (refused? (list cb-imm (priv 1))))
    (check 'chaperone-non-prefab-refused
           (refused? (chaperone-struct (priv 1) priv-val (lambda (s v) v)))))
  ;; cycles combined with chaperones across pairs, boxes, vectors, prefabs, and hashes
  (let* ([cb (chaperone-box (box-immutable 42) (lambda (b v) v) (lambda (b v) v))]
         [cyc-pair (graph (lambda (ph) (cons cb ph)))])
    (check 'cyc-pair+chap-allowed (place-message-allowed? cyc-pair))
    (let ([r (rt cyc-pair)])
      (check 'cyc-pair+chap-rt
             (and (pair? r)
                  (eq? r (cdr r))
                  (box? (car r))
                  (not (impersonator? (car r)))
                  (= 42 (unbox (car r))))))
    (check 'cyc-pair+chap-refused (refused? (list cyc-pair (pvector cb)))))
  (let* ([b1 (box #f)]
         [cb1 (chaperone-box b1 (lambda (b v) v) (lambda (b v) v))]
         [_ (set-box! b1 cb1)]
         [b2 (box #f)]
         [_ (set-box! b2 b2)]
         [cb2 (chaperone-box b2 (lambda (b v) v) (lambda (b v) v))])
    (check 'cyc-chap-box-self-allowed (place-message-allowed? cb1))
    (check 'cyc-box-wrapped-allowed (place-message-allowed? cb2))
    (let ([r1 (rt cb1)]
          [r2 (rt cb2)])
      (check 'cyc-chap-box-self-rt
             (and (box? r1) (not (impersonator? r1)) (eq? r1 (unbox r1))))
      (check 'cyc-box-wrapped-rt
             (and (box? r2) (not (impersonator? r2))
                  (box? (unbox r2)) (not (impersonator? (unbox r2)))
                  (eq? (unbox r2) (unbox (unbox r2))))))
    (check 'cyc-chap-box-refused (refused? (list cb1 (pvector cb1)))))
  (let* ([mv1 (vector #f 20)]
         [iv1 (impersonate-vector mv1
                                  (lambda (v i x) (if (= i 1) (+ x 2) x))
                                  (lambda (v i x) x))]
         [_ (vector-set! mv1 0 iv1)])
    (check 'cyc-imp-vec-allowed (place-message-allowed? iv1))
    (let ([r (rt iv1)])
      (check 'cyc-imp-vec-rt
             (and (vector? r) (immutable? r) (not (impersonator? r))
                  (eq? r (vector-ref r 0))
                  (= 22 (vector-ref r 1)))))
    (check 'cyc-imp-vec-refused (refused? (list iv1 (pvector iv1)))))
  (let* ([cb (chaperone-box (box-immutable 'leaf) (lambda (b v) v) (lambda (b v) v))]
         [cyc-pn (graph (lambda (ph) (pnode ph cb)))]
         [chap-pn (chaperone-struct cyc-pn pnode-val (lambda (s v) v))])
    (check 'cyc-prefab+chap-allowed (place-message-allowed? chap-pn))
    (let ([r (rt chap-pn)])
      (check 'cyc-prefab+chap-rt
             (and (pnode? r) (not (impersonator? r))
                  (pnode? (pnode-self r))
                  (eq? (pnode-self r) (pnode-self (pnode-self r)))
                  (equal? (pnode-val r) (box-immutable 'leaf))
                  (not (impersonator? (pnode-val r))))))
    (check 'cyc-prefab+chap-refused (refused? (list chap-pn (pvector cb)))))
  (for ([mk (list make-hash make-hasheq make-hasheqv make-hashalw)]
        [pred (list hash-equal? hash-eq? hash-eqv? hash-equal-always?)])
    (let* ([m (mk)]
           [cb (chaperone-box (box-immutable 9) (lambda (b v) v) (lambda (b v) v))])
      (hash-set! m 'self m)
      (hash-set! m 'box cb)
      (define im
        (impersonate-hash m
                          (lambda (h k) (values k (lambda (h k v) v)))
                          (lambda (h k v) (values k v))
                          (lambda (h k) k)
                          (lambda (h k) k)))
      (check (list 'cyc-mut-hash+imp-allowed mk) (place-message-allowed? im))
      (let ([r (rt im)])
        (check (list 'cyc-mut-hash+imp-rt mk)
               (and (hash? r) (immutable? r) (not (impersonator? r)) (pred r)
                    (hash? (hash-ref r 'self))
                    (eq? (hash-ref r 'self) (hash-ref (hash-ref r 'self) 'self))
                    (equal? (hash-ref r 'box) (box-immutable 9))
                    (not (impersonator? (hash-ref r 'box))))))
      (check (list 'cyc-mut-hash+imp-refused mk) (refused? (list im (pvector cb))))))
  (for ([mk (list make-hash-placeholder make-hasheq-placeholder make-hasheqv-placeholder make-hashalw-placeholder)]
        [pred (list hash-equal? hash-eq? hash-eqv? hash-equal-always?)])
    (let* ([cb (chaperone-box (box-immutable 3) (lambda (b v) v) (lambda (b v) v))]
           [h (graph (lambda (ph) (mk (list (cons 'self ph) (cons 'b cb)))))]
           [ch (chaperone-hash h
                               (lambda (h k) (values k (lambda (h k v) v)))
                               (lambda (h k v) (values k v))
                               (lambda (h k) k)
                               (lambda (h k) k))])
      (check (list 'cyc-imm-hash+chap-allowed mk) (place-message-allowed? ch))
      (let ([r (rt ch)])
        (check (list 'cyc-imm-hash+chap-rt mk)
               (and (hash? r) (immutable? r) (not (impersonator? r)) (pred r)
                    (hash? (hash-ref r 'self))
                    (eq? (hash-ref r 'self) (hash-ref (hash-ref r 'self) 'self))
                    (equal? (hash-ref r 'b) (box-immutable 3))
                    (not (impersonator? (hash-ref r 'b))))))
      (check (list 'cyc-imm-hash+chap-refused mk) (refused? (pvector ch)))))
  (when (eq? 'racket (system-type 'vm))
    (let* ([shared (vector-immutable 1 2)]
           [cb (chaperone-box (box-immutable 8) (lambda (b v) v) (lambda (b v) v))]
           [r (rt (list shared shared cb))])
      (check 'bc-strip-preserves-sibling-sharing (eq? (car r) (cadr r)))))
  ;; a port before a refused pvector: the put is refused
  (let ([in (open-input-bytes #"abc")])
    (check 'port-then-refused (with-handlers ([exn:fail? (lambda (e) #t)]) (rt (list in (pvector mv))) #f)))
  ;; many pvectors that share their content
  (let* ([shared (for/list ([i 3000]) (vector-immutable i))]
         [msg (for/list ([i 3000]) (pvector shared i))]
         [t0 (current-inexact-milliseconds)]
         [r (rt msg)]
         [dt (- (current-inexact-milliseconds) t0)])
    (check 'siblings-share (and (eq? (pvector-ref (car r) 0) (pvector-ref (cadr r) 0)) (equal? (pvector-ref (car r) 0) shared)))
    (check 'siblings-time (< dt 30000)))
  ;; an immutable table that reaches itself through mutable data, entered at the table
  (let* ([bx (box #f)] [t (hash 'k bx 'n 1)]) (set-box! bx t)
    (let ([r (rt t)]) (check 'hash-via-box (and (eq? r (unbox (hash-ref r 'k))) (eqv? 1 (hash-ref r 'n)) (= 2 (hash-count r))))))
  (let* ([vc (vector #f 5)] [t (hasheq 'k vc)]) (vector-set! vc 0 t)
    (let ([r (rt t)]) (check 'hash-via-vector (and (eq? r (vector-ref (hash-ref r 'k) 0)) (eqv? 5 (vector-ref (hash-ref r 'k) 1))))))
  (let* ([m (make-hash)] [t (hash 'k m)]) (hash-set! m 'back t)
    (let ([r (rt t)]) (check 'hash-via-mutable-hash (eq? r (hash-ref (hash-ref r 'k) 'back)))))
  ;; Racket CS does not keep this sharing when the box is reached first
  (when (eq? 'racket (system-type 'vm))
    (let* ([bx (box #f)] [t (hash 'k bx)]) (set-box! bx t)
      (let ([r (rt (list bx t t))]) (check 'hash-via-box-entered-at-box (and (eq? (cadr r) (caddr r)) (eq? (cadr r) (unbox (hash-ref (cadr r) 'k))))))))
  ;; nested tables without cycles keep their content
  (let* ([inner (hash 'a 1)] [t (hash 'x inner 'y inner 'z (hash 'p inner))] [r (rt t)])
    (check 'nested-tables (and (equal? r t) (eq? (hash-ref r 'x) (hash-ref r 'y)) (eq? (hash-ref r 'x) (hash-ref (hash-ref r 'z) 'p)))))
  ;; a pvector that reaches itself
  (let* ([rd (lambda (s) (parameterize ([read-accept-graph #t]) (read (open-input-string s))))]
         [c (rd "#0=#pvector(1 (#0#) 3)")])
    (check 'cyclic-pvector-allowed (place-message-allowed? c))
    (let ([r (rt c)])
      (check 'cyclic-pvector (and (pvector? r) (= 3 (pvector-length r)) (eq? r (car (pvector-ref r 1))) (eqv? 3 (pvector-ref r 2)))))
    (let* ([d (rd "#0=#pvector(1 #0#)")] [r (rt (pvector 'o d d))] [e (pvector-ref r 1)])
      (check 'cyclic-pvector-nested (and (pvector? e) (eq? e (pvector-ref e 1)) (eq? e (pvector-ref r 2))))))
  ;; A key that refers back to its table has a copy that is not complete
  ;; while the table is copied; it must not be merged with another key
  ;; (the copy would have fewer entries than the original). Racket BC
  ;; refuses such a message. (On Racket CS, `equal-hash` of such a key
  ;; does not return, so the table cannot be built in the first place.)
  (when (eq? 'racket (system-type 'vm))
    (define (refused-or-complete v count-of)
      (with-handlers ([exn:fail:contract? (lambda (e) 'refused)])
        (define r (rt v))
        (if (= (count-of r) (count-of v)) 'complete 'lost)))
    (let ([h (make-hash)])
      (hash-set! h (list h) 1)
      (hash-set! h (list (hash)) 2)
      (check 'key-refers-to-table (not (eq? 'lost (refused-or-complete h hash-count))))
      (let ([ch (chaperone-hash h
                               (lambda (t k) (values k (lambda (t k v) v)))
                               (lambda (t k v) (values k v))
                               (lambda (t k) k)
                               (lambda (t k) k))])
        (check 'key-refers-to-chaperoned-table
               (not (eq? 'lost (refused-or-complete ch hash-count))))))
    (let* ([h (make-hash)] [p2 (cons h 2)] [p1 (cons p2 1)])
      (hash-set! h p1 'a)
      (hash-set! h p2 'b)
      (check 'key-refers-to-table-through-pair
             (not (eq? 'lost (refused-or-complete p1 (lambda (p) (hash-count (car (car p))))))))))
  (unless (zero? fails)
    (error 'place-message-sharing "~a checks failed" fails)))
