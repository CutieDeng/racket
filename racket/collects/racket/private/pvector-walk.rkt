(module pvector-walk '#%kernel

  ;; Stepping through a kernel pvector for `for` loops and sequences,
  ;; shared by racket/private/for, racket/pvector and
  ;; racket/private/pvector-runtime-adapter.
  ;;
  ;; The position of a sequence must be a value.  A continuation
  ;; captured in a loop body and entered again goes on from the
  ;; position it captured, and `sequence-generate*` hands the same
  ;; position out more than once.  A kernel cursor is changed by
  ;; every step, so it cannot be the position.
  ;;
  ;; Here the position is the element index.  A "walk" beside it makes
  ;; getting the element at an index take constant time when the
  ;; indices are asked for in order.  A walk is a box that holds a
  ;; chunk: a vector
  ;;
  ;;   #(base elements rest edge)
  ;;
  ;; where `elements` is a vector with the elements of the pvector
  ;; from index `base` on, and `rest` is the part of the pvector that
  ;; the walk has not reached, or #f if there is none: going up, the
  ;; elements from index `edge` on, and going down, the elements below
  ;; index `edge`.  A chunk is never changed, and neither is a pvector,
  ;; so a walk needs no synchronization when it is reached from more
  ;; than one thread: a thread sees the chunk that it took out of the
  ;; box, whatever another thread puts there.
  ;;
  ;; An index outside the chunk gets a new chunk, made by splitting
  ;; `rest` when the index is at its near end, and by splitting the
  ;; pvector at the index otherwise.  A split takes logarithmic time,
  ;; so the chunks grow with the distance walked: the splits add a
  ;; constant to the time for an element, and a loop that stops early
  ;; has copied at most a few times the elements that it used.  For
  ;; the same reason, the first few elements of a walk are looked up
  ;; by their index, which is fast at either end of a pvector, and no
  ;; chunk is made for them.  A loop that stops soon after the first
  ;; split still pays for that split: it takes about as long as 25
  ;; steps of a kernel cursor.
  ;;
  ;; `pvector-walk-ref` does not check its arguments, so the exports
  ;; are protected, like the operations of '#%unsafe.

  (#%require "core-syntax.rkt"
             "misc.rkt"
             '#%unsafe
  ) ; end #%require

  (#%provide (protect make-pvector-walk
                      pvector-walk-ref
                      pvector-walk-length?
             ) ; end protect
  ) ; end #%provide

  ;; Whether to use a walk for a pvector of length len instead of
  ;; getting each element by its index.  On Racket CS, a step of a
  ;; walk is faster once the pvector has more than a few elements.  On
  ;; Racket BC, getting an element by its index is one primitive call
  ;; and takes less time than the operations of a step.
  ;;
  ;; The virtual machine is asked for here and not once in a
  ;; module-level variable: the Racket CS compiler replaces the call
  ;; with its result, and the layers that are built with a copy of
  ;; this module get no definition that they do not use.
  (define-syntax-rule (pvector-walk-length? len-expr
                      ) ; end pvector-walk-length?
    (if (eq? (system-type 'vm
             ) ; end system-type
             'chez-scheme
        ) ; end eq?
        (unsafe-fx> len-expr 32
        ) ; end unsafe-fx>
        #f
    ) ; end if
  ) ; end define-syntax-rule

  ;; The number of elements at the start of a walk that are looked up
  ;; by their index.  Up to here, the lookups together take no longer
  ;; than the steps of a kernel cursor; a lookup takes longer the
  ;; farther its index is from the end of the pvector.
  (define direct-count 16
  ) ; end define

  ;; The sizes of the smallest and the largest chunk that a split
  ;; makes.
  (define min-chunk-size 32
  ) ; end define

  (define max-chunk-size 2048
  ) ; end define

  ;; A part of the pvector with at most this many elements is copied
  ;; whole instead of being split: the copy takes no longer than a
  ;; split.
  (define min-whole-size 128
  ) ; end define

  ;; The chunk of a walk that has not started.
  (define no-chunk (vector 0
                           (vector
                           ) ; end vector
                           #f
                           0
                   ) ; end vector
  ) ; end define

  (define (make-pvector-walk
          ) ; end make-pvector-walk
    (box no-chunk
    ) ; end box
  ) ; end define

  ;; The number of elements to copy for a chunk that is `distance`
  ;; elements away from the end of the pvector where the walk starts:
  ;; twice the distance, so that the number of splits grows with the
  ;; logarithm of the distance walked.  A walk that stops has copied
  ;; at most about five times the elements that it used, or
  ;; `min-whole-size` elements if that is more.
  (define (chunk-size distance
          ) ; end chunk-size
    (let ([size (unsafe-fx* 2 distance
                ) ; end unsafe-fx*
          ] ; end size
         ) ; end let args
      (if (unsafe-fx< size min-chunk-size
          ) ; end unsafe-fx<
          min-chunk-size
          (if (unsafe-fx< size max-chunk-size
              ) ; end unsafe-fx<
              size
              max-chunk-size
          ) ; end if
      ) ; end if
    ) ; end let
  ) ; end define

  ;; Whether a part with src-len elements is copied whole when `want`
  ;; of them are wanted.
  (define (copy-whole? src-len want
          ) ; end copy-whole?
    (if (unsafe-fx<= src-len min-whole-size
        ) ; end unsafe-fx<=
        #t
        (unsafe-fx<= src-len (unsafe-fx* 2 want
                             ) ; end unsafe-fx*
        ) ; end unsafe-fx<=
    ) ; end if
  ) ; end define

  ;; A chunk for a walk that goes up, with the element at index i of
  ;; pv, which has len elements; `chunk` is the one in the walk.
  (define (chunk-above chunk pv i len
          ) ; end chunk-above
    (let ([rest (unsafe-vector*-ref chunk 2
                ) ; end unsafe-vector*-ref
          ] ; end rest
          [edge (unsafe-vector*-ref chunk 3
                ) ; end unsafe-vector*-ref
          ] ; end edge
         ) ; end let args
      ;; src has the elements from index src-start on; copying up to
      ;; min-chunk-size elements before i takes less time than
      ;; another split to drop them
      (let-values ([(src src-start)
                    (if (if rest
                            (if (unsafe-fx>= i edge
                                ) ; end unsafe-fx>=
                                (unsafe-fx< (unsafe-fx- i edge
                                            ) ; end unsafe-fx-
                                            min-chunk-size
                                ) ; end unsafe-fx<
                                #f
                            ) ; end if
                            #f
                        ) ; end if
                        (values rest edge
                        ) ; end values
                        (if (unsafe-fx< i min-chunk-size
                            ) ; end unsafe-fx<
                            (values pv 0
                            ) ; end values
                            (values (core-pvector-drop pv i
                                    ) ; end core-pvector-drop
                                    i
                            ) ; end values
                        ) ; end if
                    ) ; end if
                   ] ; end src src-start
                  ) ; end let-values args
        (let ([src-len (unsafe-fx- len src-start
                       ) ; end unsafe-fx-
              ] ; end src-len
              [want (unsafe-fx+ (unsafe-fx- i src-start
                                ) ; end unsafe-fx-
                                (chunk-size i
                                ) ; end chunk-size
                    ) ; end unsafe-fx+
              ] ; end want
             ) ; end let args
          (if (copy-whole? src-len want
              ) ; end copy-whole?
              (vector src-start
                      (core-pvector->vector src
                      ) ; end core-pvector->vector
                      #f
                      len
              ) ; end vector
              (let-values ([(head tail) (core-pvector-split-at src want
                                        ) ; end core-pvector-split-at
                           ] ; end head tail
                          ) ; end let-values args
                (vector src-start
                        (core-pvector->vector head
                        ) ; end core-pvector->vector
                        tail
                        (unsafe-fx+ src-start want
                        ) ; end unsafe-fx+
                ) ; end vector
              ) ; end let-values
          ) ; end if
        ) ; end let
      ) ; end let-values
    ) ; end let
  ) ; end define

  ;; A chunk for a walk that goes down, with the element at index i of
  ;; pv, which has len elements; `chunk` is the one in the walk.
  (define (chunk-below chunk pv i len
          ) ; end chunk-below
    (let ([rest (unsafe-vector*-ref chunk 2
                ) ; end unsafe-vector*-ref
          ] ; end rest
          [edge (unsafe-vector*-ref chunk 3
                ) ; end unsafe-vector*-ref
          ] ; end edge
         ) ; end let args
      ;; src has the elements below index src-len, which is above i
      (let-values ([(src src-len)
                    (if (if rest
                            (if (unsafe-fx< i edge
                                ) ; end unsafe-fx<
                                (unsafe-fx<= (unsafe-fx- edge i
                                             ) ; end unsafe-fx-
                                             min-chunk-size
                                ) ; end unsafe-fx<=
                                #f
                            ) ; end if
                            #f
                        ) ; end if
                        (values rest edge
                        ) ; end values
                        (if (unsafe-fx<= (unsafe-fx- len i
                                         ) ; end unsafe-fx-
                                         min-chunk-size
                            ) ; end unsafe-fx<=
                            (values pv len
                            ) ; end values
                            (values (core-pvector-take pv (unsafe-fx+ i 1
                                                          ) ; end unsafe-fx+
                                    ) ; end core-pvector-take
                                    (unsafe-fx+ i 1
                                    ) ; end unsafe-fx+
                            ) ; end values
                        ) ; end if
                    ) ; end if
                   ] ; end src src-len
                  ) ; end let-values args
        (let ([want (unsafe-fx+ (unsafe-fx- (unsafe-fx- src-len 1
                                            ) ; end unsafe-fx-
                                            i
                                ) ; end unsafe-fx-
                                (chunk-size (unsafe-fx- (unsafe-fx- len 1
                                                        ) ; end unsafe-fx-
                                                        i
                                            ) ; end unsafe-fx-
                                ) ; end chunk-size
                    ) ; end unsafe-fx+
              ] ; end want
             ) ; end let args
          (if (copy-whole? src-len want
              ) ; end copy-whole?
              (vector 0
                      (core-pvector->vector src
                      ) ; end core-pvector->vector
                      #f
                      0
              ) ; end vector
              ;; the last `want` elements, then the ones below them
              (let-values ([(tail head) (core-pvector-split-at-right src want
                                        ) ; end core-pvector-split-at-right
                           ] ; end tail head
                          ) ; end let-values args
                (let ([base (unsafe-fx- src-len want
                            ) ; end unsafe-fx-
                      ] ; end base
                     ) ; end let args
                  (vector base
                          (core-pvector->vector tail
                          ) ; end core-pvector->vector
                          head
                          base
                  ) ; end vector
                ) ; end let
              ) ; end let-values
          ) ; end if
        ) ; end let
      ) ; end let-values
    ) ; end let
  ) ; end define

  ;; The element at index i of pv, which must be an index of pv, when
  ;; the chunk of the walk does not have it.
  (define (pvector-walk-ref/fill walk pv i reverse?
          ) ; end pvector-walk-ref/fill
    (let ([chunk (unsafe-unbox* walk
                 ) ; end unsafe-unbox*
          ] ; end chunk
          [len (core-unsafe-pvector-length pv
               ) ; end core-unsafe-pvector-length
          ] ; end len
         ) ; end let args
      (if (if (eq? chunk no-chunk
              ) ; end eq?
              (unsafe-fx< (if reverse?
                              (unsafe-fx- (unsafe-fx- len 1
                                          ) ; end unsafe-fx-
                                          i
                              ) ; end unsafe-fx-
                              i
                          ) ; end if
                          direct-count
              ) ; end unsafe-fx<
              #f
          ) ; end if
          (core-unsafe-pvector-ref pv i
          ) ; end core-unsafe-pvector-ref
          (let ([new-chunk (if reverse?
                               (chunk-below chunk pv i len
                               ) ; end chunk-below
                               (chunk-above chunk pv i len
                               ) ; end chunk-above
                           ) ; end if
                ] ; end new-chunk
               ) ; end let args
            (unsafe-set-box*! walk new-chunk
            ) ; end unsafe-set-box*!
            (unsafe-vector*-ref (unsafe-vector*-ref new-chunk 1
                                ) ; end unsafe-vector*-ref
                                (unsafe-fx- i (unsafe-vector*-ref new-chunk 0
                                              ) ; end unsafe-vector*-ref
                                ) ; end unsafe-fx-
            ) ; end unsafe-vector*-ref
          ) ; end let
      ) ; end if
    ) ; end let
  ) ; end define

  ;; (pvector-walk-ref walk pv i reverse?) is the element at index i
  ;; of the kernel pvector pv; i must be an index of pv.  A walk is
  ;; used with one pvector and one direction: reverse? is true when
  ;; the indices are asked for from the last one down.
  (define-syntax-rule (pvector-walk-ref walk-expr pv-expr i-expr reverse?-expr
                      ) ; end pvector-walk-ref
    (let ([walk walk-expr
          ] ; end walk
          [i i-expr
          ] ; end i
         ) ; end let args
      (let ([chunk (unsafe-unbox* walk
                   ) ; end unsafe-unbox*
            ] ; end chunk
           ) ; end let args
        (let ([elements (unsafe-vector*-ref chunk 1
                        ) ; end unsafe-vector*-ref
              ] ; end elements
              [k (unsafe-fx- i (unsafe-vector*-ref chunk 0
                               ) ; end unsafe-vector*-ref
                 ) ; end unsafe-fx-
              ] ; end k
             ) ; end let args
          (if (if (unsafe-fx>= k 0
                  ) ; end unsafe-fx>=
                  (unsafe-fx< k (unsafe-vector*-length elements
                                ) ; end unsafe-vector*-length
                  ) ; end unsafe-fx<
                  #f
              ) ; end if
              (unsafe-vector*-ref elements k
              ) ; end unsafe-vector*-ref
              (pvector-walk-ref/fill walk pv-expr i reverse?-expr
              ) ; end pvector-walk-ref/fill
          ) ; end if
        ) ; end let
      ) ; end let
    ) ; end let
  ) ; end define-syntax-rule
) ; end module
