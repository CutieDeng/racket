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
  ;; a cyclic immutable table together with a chaperone must end, with either answer
  (let* ([h (graph (lambda (ph) (make-hash-placeholder (list (cons 1 ph)))))]
         [cv (chaperone-vector (vector-immutable 1 2) (lambda (v i x) x) (lambda (v i x) x))])
    (check 'cyclic-hash+chaperone-ends (boolean? (place-message-allowed? (list h cv))))
    (check 'cyclic-hash+chaperone-put-ends (with-handlers ([exn:fail? (lambda (e) #t)]) (rt (list h cv)) #t)))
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
  (unless (zero? fails)
    (error 'place-message-sharing "~a checks failed" fails)))
