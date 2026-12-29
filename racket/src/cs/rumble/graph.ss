
(define-record placeholder (val))
(define-record-type (pvector-placeholder create-pvector-placeholder pvector-placeholder?)
  (fields (mutable elements)))

(define-record-type (hash-placeholder create-hash-placeholder hash-placeholder?)
  (fields (mutable alist)))
(define-record-type (hasheq-placeholder create-hasheq-placeholder hasheq-placeholder?)
  (parent hash-placeholder)
  (fields))
(define-record-type (hasheqv-placeholder create-hasheqv-placeholder hasheqv-placeholder?)
  (parent hash-placeholder)
  (fields))
(define-record-type (hashalw-placeholder create-hashalw-placeholder hashalw-placeholder?)
  (parent hash-placeholder)
  (fields))

(define/who (placeholder-set! ph datum)
  (check who placeholder? ph)
  (set-placeholder-val! ph datum))

(define/who (placeholder-get ph)
  (check who placeholder? ph)
  (placeholder-val ph))

(define/who (make-pvector-placeholder lst)
  (check who
         :test (list? lst)
         :contract "list?"
         lst)
  (create-pvector-placeholder lst))

(define/who (make-hash-placeholder alst)
  (check who
         :test (and (list? alst)
                    (andmap pair? alst))
         :contract "(listof pair?)"
         alst)
  (create-hash-placeholder alst))

(define/who (make-hasheq-placeholder alst)
  (check who
         :test (and (list? alst)
                    (andmap pair? alst))
         :contract "(listof pair?)"
         alst)
  (create-hasheq-placeholder alst))

(define/who (make-hasheqv-placeholder alst)
  (check who
         :test (and (list? alst)
                    (andmap pair? alst))
         :contract "(listof pair?)"
         alst)
  (create-hasheqv-placeholder alst))

(define/who (make-hashalw-placeholder alst)
  (check who
         :test (and (list? alst)
                    (andmap pair? alst))
         :contract "(listof pair?)"
         alst)
  (create-hashalw-placeholder alst))

(define/who (make-reader-graph orig-v)
  (let ([ht (make-eq-hashtable)]
        ;; results for the nodes of pvectors, which are not values
        [node-ht (make-eq-hashtable)])
    (let loop ([v orig-v])
      (cond
       [(hashtable-ref ht v #f)
        => (lambda (p) p)]
       [(placeholder? v)
        ;; Follow a chain of placeholders; `slow` moves at half the
        ;; speed, so it is reached again if the chain is a cycle
        (let chase ([next (placeholder-val v)] [slow v] [move? #f])
          (cond
           [(not (placeholder? next)) (loop next)]
           [(eq? next slow)
            (raise-arguments-error who
                                   "illegal placeholder cycle in value"
                                   "value" orig-v)]
           [else
            (chase (placeholder-val next)
                   (if move? (placeholder-val slow) slow)
                   (not move?))]))]
       [(pvector-placeholder? v)
        ;; A pvector is immutable, but a graph reference inside its
        ;; elements can refer back to it, so a shell is registered
        ;; before the elements are resolved, as for the other kinds of
        ;; immutable values here. The shell is a pvector of the same
        ;; length, which has the same top-level record type as the
        ;; result; its fields are replaced by the result's at the end.
        (let ([es (pvector-placeholder-elements v)])
          (cond
           [(null? es)
            (let ([p (core-list->pvector '())])
              (hashtable-set! ht v p)
              p)]
           [else
            (let ([shell (core-list->pvector (#%map (lambda (e) #f) es))])
              (hashtable-set! ht v shell)
              (core-pvector-shell-sync!
               shell
               (core-list->pvector
                (let eloop ([es es])
                  (if (null? es)
                      '()
                      (cons (loop (car es)) (eloop (cdr es)))))))
              shell)]))]
       [(core-pvector? v)
        ;; Like an immutable vector, a pvector is copied when an element
        ;; changes, in the same shape. A shell is registered first, as
        ;; for a placeholder above, since a resolved element can refer
        ;; back to it; such an element is changed, so an unchanged
        ;; pvector was not handed out as a shell.
        ;;
        ;; The elements are reached node by node, and a node that is
        ;; shared, in this pvector or with another one in the value, is
        ;; resolved once: a pvector built by appending has a length that
        ;; is exponential in its number of nodes, so its elements cannot
        ;; be listed, and one with nothing to resolve has to be returned
        ;; as it is in time proportional to the nodes. The shell, for the
        ;; same reason, is a copy of the top-level record only.
        (cond
         [(core-pvector-empty? v) v]
         [else
          (let ([shell (core-pvector-shell v)])
            (hashtable-set! ht v shell)
            (let ([new-v (core-pvector-map/shared v loop node-ht)])
              (cond
               [(eq? new-v v)
                (hashtable-set! ht v v)
                v]
               [else
                (core-pvector-shell-sync! shell new-v)
                shell])))])]
       [(core-intmap? v)
        ;; Like a pvector: only values are resolved, since keys are
        ;; integers, and the result has the shape of `v`
        (cond
         [(core-intmap-empty? v) v]
         [else
          (let ([shell (core-intmap-shell v)])
            (hashtable-set! ht v shell)
            (let ([new-v (core-intmap-map-values v loop)])
              (cond
               [(eq? new-v v)
                (hashtable-set! ht v v)
                v]
               [else
                (core-intmap-shell-sync! shell new-v)
                shell])))])]
       [(pair? v)
        (let ([p (cons #f #f)])
          (hashtable-set! ht v p)
          (set-car! p (loop (car v)))
          (set-cdr! p (loop (cdr v)))
          (cond
           [(and (eq? (car p) (car v))
                 (eq? (cdr p) (cdr v)))
            ;; No change, so we don't have to make a copy:
            (hashtable-set! ht v v)
            v]
           [else p]))]
       [(vector? v)
        (let* ([len (vector-length v)]
               [p (#%make-vector len)])
          (hashtable-set! ht v p)
          (let vloop ([i 0] [diff? #f])
            (cond
             [(fx= i len)
              (cond
               [diff?
                (if (mutable-vector? v)
                    p
                    (begin
                      (#%$vector-set-immutable! p)
                      p))]
               [else
                (hashtable-set! ht v v)
                v])]
             [else
              (vector-set! p i (loop (vector-ref v i)))
              (vloop (fx1+ i) (or diff? (not (eq? (vector-ref v i) (vector-ref p i)))))])))]
       [(box? v)
        (let ([p (box #f)])
          (hashtable-set! ht v p)
          (set-box! p (loop (unbox v)))
          (cond
           [(eq? (unbox p) (unbox v))
            (hashtable-set! ht v v)
            v]
           [(mutable-box? v)
            p]
           [else
            ;; FIXME: need a way to change a box to immutable
            p]))]
       [(hash? v)
        (let* ([mutable? (mutable-hash? v)]
               [orig-p (if mutable?
                           (if (hash-weak? v)
                               (cond
                                [(hash-eq? v) (make-weak-hasheq)]
                                [(hash-eqv? v) (make-weak-hasheqv)]
                                [(hash-equal-always? v) (make-weak-hashalw)]
                                [else (make-weak-hash)])
                               (cond
                                [(hash-eq? v) (make-hasheq)]
                                [(hash-eqv? v) (make-hasheqv)]
                                [(hash-equal-always? v) (make-hashalw)]
                                [else (make-hash)]))
                           (cond
                            [(zero? (hash-count v)) v]
                            [else
                             (cond
                              [(hash-eq? v) (make-intmap-shell 'eq)]
                              [(hash-eqv? v) (make-intmap-shell 'eqv)]
                              [(hash-equal-always? v) (make-intmap-shell 'equal-always)]
                              [else (make-intmap-shell 'equal)])]))]
               [p (if mutable?
                      orig-p
                      (cond
                       [(hash-eq? v) empty-hasheq]
                       [(hash-eqv? v) empty-hasheqv]
                       [(hash-equal-always? v) empty-hashalw]
                       [else empty-hash]))])
          (hashtable-set! ht v orig-p)
          (let hloop ([p p] [i (hash-iterate-first v)] [diff? #f])
            (cond
             [(not i)
              (cond
               [diff?
                (cond
                 [mutable? orig-p]
                 [else
                  (unless (zero? (hash-count p))
                    (intmap-shell-sync! orig-p p))
                  orig-p])]
               [else
                (hashtable-set! ht v v)
                v])]
             [else
              (let-values ([(key val) (hash-iterate-key+value v i)])
                (let ([new-key (loop key)]
                      [new-val (loop val)])
                  (hloop (if mutable?
                             (hash-set! orig-p new-key new-val)
                             (hash-set p new-key new-val))
                         (hash-iterate-next v i)
                         (or diff? (not (and (eq? key new-key) (eq? val new-val)))))))])))]
       [(hash-placeholder? v)
        (let ([alst (hash-placeholder-alist v)])
          (cond
           [(null? alst)
            (cond
             [(hasheq-placeholder? v) empty-hasheq]
             [(hasheqv-placeholder? v) empty-hasheqv]
             [(hashalw-placeholder? v) empty-hashalw]
             [else empty-hash])]
           [else
            (let-values ([(orig-p p)
                          (cond
                           [(hasheq-placeholder? v) (values (make-intmap-shell 'eq) empty-hasheq)]
                           [(hasheqv-placeholder? v) (values (make-intmap-shell 'eqv) empty-hasheqv)]
                           [(hashalw-placeholder? v) (values (make-intmap-shell 'equal-always) empty-hashalw)]
                           [else (values (make-intmap-shell 'equal) empty-hash)])])
              (hashtable-set! ht v orig-p)
              (let hloop ([p p] [alst alst])
                (cond
                 [(null? alst)
                  (intmap-shell-sync! orig-p p)
                  orig-p]
                 [else
                  (hloop (hash-set p (loop (caar alst)) (loop (cdar alst)))
                         (cdr alst))])))]))]
       [(prefab-struct-key v)
        => (lambda (key)
             (let ([args (cdr (vector->list (struct->vector v)))])
               (let ([p (apply make-prefab-struct key args)])
                 (hashtable-set! ht v p)
                 (let aloop ([args args] [i 0] [diff? #f])
                   (cond
                    [(null? args)
                     (cond
                      [diff? p]
                      [else
                       (hashtable-set! ht v v)
                       v])]
                    [else
                     (let* ([a (car args)]
                            [new-a (loop a)])
                       (unless (eq? a new-a)
                         (unsafe-struct-set! p i new-a))
                       (aloop (cdr args) (fx1+ i) (or diff? (not (eq? a new-a)))))])))))]
       [else v]))))
