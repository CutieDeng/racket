#lang racket/base

;; The prop:equal+hash hash procedures of a swisstable, shared by the
;; core backend (attached in racket/swisstable) and the pure-Racket
;; backend (private/swisstable).
;;
;; A swisstable is hashed the way the runtime system hashes a built-in
;; hash table.  The hash code must not depend on the order in which
;; the entries are visited: two tables with the same entries are
;; equal? whatever order they were filled in.  The `recur` argument
;; of a hash procedure carries the budget that bounds the work for
;; nested and cyclic values, and its calls with one argument draw on
;; one budget together, so a value hashed after the budget ran out
;; would contribute nothing, and which values those are would depend
;; on the order.  Called with a true second argument, `recur` hashes
;; its argument as an entry of a table: with the same budget for
;; every such call, which is twice the budget that the content of
;; the table was reached with.  The keys of an equal?-based table and
;; all values are hashed that way.
;;
;; A key of an eq?- or eqv?-based table is hashed the way the table
;; compares it, so changing an object that is such a key does not
;; change the hash code of the table.
;;
;; The module keeps no state between calls, so the hash code of a
;; table does not depend on what else is being hashed.

(require '#%flfxnum
         (only-in "swisstable-traverse.rkt" gone
         ) ; end only-in
) ; end require

(provide make-swisstable-hash-procs
) ; end provide

;; Spreads the bits of a fixnum, the way the runtime system does when
;; it combines hash codes.
(define-syntax-rule (mix hc-expr
                    ) ; end mix
  (let ([hc hc-expr
        ] ; end hc
       ) ; end let args
    (let ([hc2 (fx+/wraparound hc
                               (fxlshift/wraparound (fx+/wraparound hc 1
                                                    ) ; end fx+/wraparound
                                                    10
                               ) ; end fxlshift/wraparound
               ) ; end fx+/wraparound
          ] ; end hc2
         ) ; end let args
      (fxxor hc2
             (fxrshift/logical hc2 6
             ) ; end fxrshift/logical
      ) ; end fxxor
    ) ; end let
  ) ; end let
) ; end define-syntax-rule

;; The contribution of an entry, from the fixnum hash codes a and b of
;; its key and its value.  The contributions of the entries are
;; added, so that the result does not depend on their order.  This is
;; the combination that Racket CS uses for an entry of a built-in
;; mutable hash table: every bit of both codes takes part, and the
;; result is not a sum of the two, so tables whose keys and values
;; are small numbers, or the same numbers paired differently, get
;; different sums.  The combination is not symmetric; the secondary
;; hash code swaps the two codes, so that it is not a function of the
;; primary one for tables whose keys and values hash the same way in
;; both.
(define-syntax-rule (entry-code a-expr b-expr
                    ) ; end entry-code
  (let ([ma (mix a-expr
            ) ; end mix
        ] ; end ma
       ) ; end let args
    (fx+/wraparound ma
                    (mix (fx+/wraparound ma b-expr
                         ) ; end fx+/wraparound
                    ) ; end mix
    ) ; end fx+/wraparound
  ) ; end let
) ; end define-syntax-rule

;; A hash code as a fixnum.
(define (->fx v
        ) ; end ->fx
  (if (fixnum? v
      ) ; end fixnum?
      v
      (bitwise-and v (most-positive-fixnum
                     ) ; end most-positive-fixnum
      ) ; end bitwise-and
  ) ; end if
) ; end define

;; kind-of: table -> 'eq, 'eqv or 'equal
;; count-of: table -> exact nonnegative integer
;; first-of: table -> position or #f
;; next-of: table position -> position or #f
;; key+value-of: table position v -> (values key value), or (values v v)
;; for a position without an entry, which the hash code leaves out (a
;; collection can remove an entry of a weak table at any time)
;; Returns the primary and the secondary hash procedure, each taking
;; the table and the `recur` argument.
(define (make-swisstable-hash-procs kind-of count-of first-of next-of key+value-of
        ) ; end make-swisstable-hash-procs
  (define (hash-entries a recur seed
          ) ; end hash-entries
    (define primary? (eq? seed 0
                     ) ; end eq?
    ) ; end define
    (define kind (kind-of a
                 ) ; end kind-of
    ) ; end define
    (define base (mix (fx+/wraparound (fx+/wraparound seed
                                                      (->fx (count-of a
                                                            ) ; end count-of
                                                      ) ; end ->fx
                                      ) ; end fx+/wraparound
                                      (case kind
                                        [(eq) #x10000
                                        ] ; end clause
                                        [(eqv) #x20000
                                        ] ; end clause
                                        [else #x30000
                                        ] ; end clause
                                      ) ; end case
                      ) ; end fx+/wraparound
                 ) ; end mix
    ) ; end define
    ;; #f for an equal?-based table, whose keys are hashed by `recur`
    (define key-code (case kind
                       [(eq) eq-hash-code
                       ] ; end clause
                       [(eqv) eqv-hash-code
                       ] ; end clause
                       [else #f
                       ] ; end clause
                     ) ; end case
    ) ; end define
    ;; The procedure that the runtime system passes as `recur` returns
    ;; a fixnum, also when it goes through a procedure given to
    ;; `equal-hash-code/recur`, so the results are used as they are.
    (let loop ([i (first-of a
                  ) ; end first-of
               ] ; end i
               [acc base
               ] ; end acc
              ) ; end loop args
      (if i
          (let-values ([(k v) (key+value-of a i gone
                              ) ; end key+value-of
                       ] ; end k v
                      ) ; end let-values args
            (if (eq? k gone
                ) ; end eq?
                (loop (next-of a i
                      ) ; end next-of
                      acc
                ) ; end loop
                (let ([hk (if key-code
                              (key-code k
                              ) ; end key-code
                              (recur k #t
                              ) ; end recur
                          ) ; end if
                      ] ; end hk
                      [hv (recur v #t
                          ) ; end recur
                      ] ; end hv
                     ) ; end let args
                  (loop (next-of a i
                        ) ; end next-of
                        (fx+/wraparound acc
                                        (if primary?
                                            (entry-code hk hv
                                            ) ; end entry-code
                                            (entry-code hv hk
                                            ) ; end entry-code
                                        ) ; end if
                        ) ; end fx+/wraparound
                  ) ; end loop
                ) ; end let
            ) ; end if
          ) ; end let-values
          acc
      ) ; end if
    ) ; end let
  ) ; end define
  (values (lambda (a recur
                  ) ; end lambda args
            (hash-entries a recur 0
            ) ; end hash-entries
          ) ; end lambda
          (lambda (a recur
                  ) ; end lambda args
            (hash-entries a recur 43
            ) ; end hash-entries
          ) ; end lambda
  ) ; end values
) ; end define
