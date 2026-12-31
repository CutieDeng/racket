#lang racket/base

;; Traversals of a swisstable, shared by racket/swisstable and the
;; pure-Racket backend (private/swisstable).
;;
;; A position that a table has just returned may have no entry by the
;; time its key is fetched: the user code that a traversal calls can
;; remove entries, and in a weak or ephemeron table an entry can
;; disappear between any two steps, because a garbage collection can
;; happen there.  So, a traversal fetches through an accessor that
;; returns `gone` for a position without an entry, and then goes on
;; with the next position; and it asks for the next position after the
;; user code for the current entry has run, not before.
;;
;; The arguments of the makers below are operations of one backend:
;;
;;   first-of: table -> position or #f
;;   next-of: table position -> position or #f
;;   key+value-of: table position v -> (values key value), or
;;                 (values v v) when the position has no entry

(provide gone
         raise-no-element
         make-swisstable-fold
         make-swisstable-sequence
         position-key
         position-value
         position-key+value
         make-swisstable-equal
) ; end provide

;; Never a key or a value of a table.
(define gone (gensym 'swisstable-gone
             ) ; end gensym
) ; end define

(define (raise-no-element who st i
        ) ; end raise-no-element
  (raise-arguments-error who "no element at index"
                         "index" i
                         "table" st
  ) ; end raise-arguments-error
) ; end define

;; Returns a procedure that calls `f` with the key and value of each
;; entry and an accumulator.
(define (make-swisstable-fold first-of next-of key+value-of
        ) ; end make-swisstable-fold
  (lambda (st f init)
    (let loop ([i (first-of st
                  ) ; end first-of
               ] ; end i
               [acc init
               ] ; end acc
              ) ; end loop args
      (if i
          (let-values ([(k v) (key+value-of st i gone
                              ) ; end key+value-of
                       ] ; end k v
                      ) ; end let-values args
            (let ([new-acc (if (eq? k gone
                               ) ; end eq?
                               acc
                               (f k v acc
                               ) ; end f
                           ) ; end if
                  ] ; end new-acc
                 ) ; end let args
              (loop (next-of st i
                    ) ; end next-of
                    new-acc
              ) ; end loop
            ) ; end let
          ) ; end let-values
          acc
      ) ; end if
    ) ; end let
  ) ; end lambda
) ; end define

;; A position of a sequence over a weak or ephemeron table, with the
;; entry that was found there.
(struct position (index key value
                 ) ; end index
  #:authentic
) ; end struct

(define (position-key+value p
        ) ; end position-key+value
  (values (position-key p
          ) ; end position-key
          (position-value p
          ) ; end position-value
  ) ; end values
) ; end define

;; Returns a procedure that makes a sequence over a table.  In a strong
;; table, the elements are fetched with `index->element`.  In a weak
;; or ephemeron table, an entry can disappear after the sequence has
;; settled on its position, and a sequence cannot take that back, so
;; the position holds the key and the value, and the elements are
;; fetched from it with `position->element`.  A position is reduced to
;; its index before the element is used, so that the sequence does not
;; retain an entry while it is being processed.
(define (make-swisstable-sequence weakness-of first-of next-of key+value-of
        ) ; end make-swisstable-sequence
  (define (position-from st i
          ) ; end position-from
    (and i
         (let-values ([(k v) (key+value-of st i gone
                             ) ; end key+value-of
                      ] ; end k v
                     ) ; end let-values args
           (if (eq? k gone
               ) ; end eq?
               (position-from st (next-of st i
                                 ) ; end next-of
               ) ; end position-from
               (position i k v
               ) ; end position
           ) ; end if
         ) ; end let-values
    ) ; end and
  ) ; end define
  (lambda (st index->element position->element)
    (make-do-sequence
     (lambda ()
       (define i (first-of st
                 ) ; end first-of
       ) ; end define
       (if (eq? (weakness-of st
                ) ; end weakness-of
                'strong
           ) ; end eq?
           (values index->element
                   #f
                   (lambda (i) (next-of st i
                               ) ; end next-of
                   ) ; end lambda
                   i
                   values
                   #f
                   #f
           ) ; end values
           (values position->element
                   position-index
                   (lambda (i) (position-from st (next-of st i
                                                 ) ; end next-of
                               ) ; end position-from
                   ) ; end lambda
                   (position-from st i
                   ) ; end position-from
                   values
                   #f
                   #f
           ) ; end values
       ) ; end if
     ) ; end lambda
    ) ; end make-do-sequence
  ) ; end lambda
) ; end define

;; Returns the equality procedure for prop:equal+hash: two tables are
;; equal when they have the same kind and weakness and the same entries.
;;
;; The entries of a weak or ephemeron table can disappear at any point,
;; so a count says nothing about a later moment by itself.  Two counts
;; that differ show that the tables differ when a second count of `a`
;; gives the first result again: then, `a` had no other entries when `b`
;; was counted.  Two counts that are the same show that the tables have
;; the same number of entries when that many entries of `a` are found
;; afterwards, since then none had disappeared.  In all other cases, the
;; counts are ignored, and the entries of each table are looked up in
;; the other one; a traversal holds the key that it looks up.
(define (make-swisstable-equal table? kind-of weakness-of count-of
                               first-of next-of key+value-of ref-of
        ) ; end make-swisstable-equal
  ;; the number of entries of `a` that were found if each has a
  ;; `same-value?` entry in `b`, otherwise #f
  (define (entries-in a b same-value?
          ) ; end entries-in
    (let loop ([i (first-of a
                  ) ; end first-of
               ] ; end i
               [found 0
               ] ; end found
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
                      found
                ) ; end loop
                (let ([bv (ref-of b k gone
                          ) ; end ref-of
                      ] ; end bv
                     ) ; end let args
                  (and (not (eq? bv gone
                            ) ; end eq?
                       ) ; end not
                       (same-value? v bv
                       ) ; end same-value?
                       (loop (next-of a i
                             ) ; end next-of
                             (add1 found
                             ) ; end add1
                       ) ; end loop
                  ) ; end and
                ) ; end let
            ) ; end if
          ) ; end let-values
          found
      ) ; end if
    ) ; end let
  ) ; end define
  (lambda (a b recur)
    (and (table? b
         ) ; end table?
         (eq? (kind-of a
              ) ; end kind-of
              (kind-of b
              ) ; end kind-of
         ) ; end eq?
         (eq? (weakness-of a
              ) ; end weakness-of
              (weakness-of b
              ) ; end weakness-of
         ) ; end eq?
         (let* ([a-count (count-of a
                         ) ; end count-of
                ] ; end a-count
                [b-count (count-of b
                         ) ; end count-of
                ] ; end b-count
               ) ; end let* args
           (and (or (= a-count b-count
                    ) ; end =
                    (not (= a-count (count-of a
                                    ) ; end count-of
                         ) ; end =
                    ) ; end not
                ) ; end or
                (let ([found (entries-in a b recur
                             ) ; end entries-in
                      ] ; end found
                     ) ; end let args
                  (and found
                       (or (= found a-count b-count
                           ) ; end =
                           (entries-in b a (lambda (v av) #t)
                           ) ; end entries-in
                       ) ; end or
                       #t
                  ) ; end and
                ) ; end let
           ) ; end and
         ) ; end let*
    ) ; end and
  ) ; end lambda
) ; end define
