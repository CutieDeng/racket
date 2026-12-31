;; Mutable SwissTable-style hash table with strong, weak, and
;; ephemeron variants.
;;
;; Layout per design.md: a flat control-byte bytevector plus a flat
;; slot vector (key at 2i, value at 2i+1).  Groups are 16 bytes wide
;; and group-aligned; all control-byte scanning happens in kernel C
;; probe loops (ChezScheme/c/prim5.c) using SSE2/NEON group matching
;; with an exact bytewise fallback:
;;
;;   - eq tables (and fixnum/char keys of eqv tables, where eqv? is
;;     eq?) run the entire probe, including key comparison, in one C
;;     call;
;;   - equal tables and non-immediate eqv keys use the kind-agnostic
;;     C candidate iterator (swiss_scan) and apply equal?/eqv? here,
;;     so arbitrary Scheme comparison code never runs inside C; the
;;     scan's resume state is packed into a fixnum, which bounds the
;;     capacity to 2^28 slots (enforced below);
;;   - narrow-fixnum platforms (30-bit) cannot hold that state
;;     encoding, so they keep portable bytewise Scheme loops.
;;
;; Weakness (see swisstable-weak-design.md): a strong table stores
;; the key and value directly in the flat slots.  A weak or ephemeron
;; table stores one GC-managed cell per entry in the key slot --- a
;; weak pair (weak-cons key val) or an ephemeron pair
;; (ephemeron-cons key val) --- with the value in the cell's cdr, and
;; in the flat value slot a tlc that lets the collector keep the
;; table's live count (see `swisstable-retire!`), unless the table
;; was created without one (`collector-count?` as #f), in which case
;; the flat value slot is unused.  The GC clears a
;; dead entry by rewriting the pair contents to #!bwp and never touches
;; control bytes, so the probe-termination invariant and the SIMD
;; prefilter are unaffected; dead entries look like candidates whose
;; key comparison fails.  Reclamation is lazy: a global GC epoch bumps
;; in the collect handler (rumble/memory.ss), and tables sweep when a
;; counting, iteration-starting, or mutating operation observes a
;; stale epoch and the live count says that an entry is dead (without
;; a live count: whenever it observes a stale epoch).  Read operations
;; never write, so concurrent reads stay harmless.
;;
;; Control byte encoding (hashbrown encoding):
;;   #xFF        EMPTY
;;   #x80        DELETED (tombstone)
;;   #x00..#x7F  full slot storing H2 (low 7 bits of the mixed hash)
;;
;; Invariants:
;;   - capacity is a power of two, >= 16, a multiple of the group size
;;   - count + deleted <= capacity * 7/8 (load factor; for weak
;;     tables `count` includes dead entries until the next sweep or
;;     rebuild)
;;   - group probing is triangular over group indexes, so every group
;;     is visited exactly once before the sequence repeats
;;   - removed/empty slots hold a private hole record, never user data,
;;     so the GC drops references promptly
;;
;; Tables are not safe for concurrent mutation from multiple Racket
;; threads, and mutating a table from within a user hash/equality
;; callback on the same table is unspecified (though memory-safe);
;; callers must serialize access themselves.

(define swisstable-group-size 16
) ; end define
(define swisstable-ctrl-empty #xFF
) ; end define
(define swisstable-ctrl-deleted #x80
) ; end define
(define swisstable-min-capacity 16
) ; end define
;; capacity bound imposed by the fixnum-packed scan state (g << 28),
;; and by the slot-vector length 2 * capacity, which has to be a
;; fixnum when fixnums have only 30 bits
(define swisstable-max-capacity (fxsll 1 (fxmin 28 (fx- (fixnum-width
                                                        ) ; end fixnum-width
                                                        3
                                                   ) ; end fx-
                                         ) ; end fxmin
                                ) ; end fxsll
) ; end define

;; The number of non-empty slots that the 7/8 load factor allows.
;; `cap` is a multiple of 8, so this is exact, and unlike a comparison
;; of 8 * n with 7 * cap it cannot overflow.
(define-syntax swisstable-max-load
  (syntax-rules (
                ) ; end literals
    [(_ cap
     ) ; end pattern
     (fx- cap (fxsrl cap 3
              ) ; end fxsrl
     ) ; end fx-
    ] ; end clause
  ) ; end syntax-rules
) ; end define-syntax

;; Bumped by the collect handler in "rumble/memory.ss" after every
;; collection; weak and ephemeron tables compare their cleared-epoch
;; against this to decide whether a sweep that releases dead entries
;; is due (see `swisstable-sweep-after-gc!`).
(define swisstable-gc-epoch 0
) ; end define

;; Bumped by the collect handler after a collection that does not
;; report every reclaimed key to its table (see the live count,
;; below); weak and ephemeron tables compare their swept-epoch against
;; this to decide whether the live count needs a sweep to be exact.
(define swisstable-miscount-epoch 0
) ; end define

(define (swisstable-note-miscounting-gc!
        ) ; end swisstable-note-miscounting-gc!
  (set! swisstable-miscount-epoch (fx1+ swisstable-miscount-epoch
                                  ) ; end fx1+
  ) ; end set!
) ; end define

(define (swisstable-note-gc!
        ) ; end swisstable-note-gc!
  (set! swisstable-gc-epoch (fx1+ swisstable-gc-epoch
                            ) ; end fx1+
  ) ; end set!
) ; end define

(define-record-type swisstable-hole-record
  [fields
  ] ; end fields
  [nongenerative #{swisstable-hole-record cutie-swisstable-runtime-0}
  ] ; end nongenerative
  [sealed #t
  ] ; end sealed
  [opaque #t
  ] ; end opaque
) ; end define-record-type

(define swisstable-hole (make-swisstable-hole-record
                        ) ; end make-swisstable-hole-record
) ; end define

;; kind codes: 0 = eq, 1 = eqv, 2 = equal
;; weakness codes: 0 = strong, 1 = weak, 2 = ephemeron
;;
;; The record type is declared with `define-racket-record-type`,
;; because structure-type properties are installed on it.  The accessors
;; are renamed below; the field that `swisstable-count` reads is called
;; `live-count` so that its accessor does not take the name of the
;; exported procedure `core-swisstable-count`.
(define-racket-record-type core-swisstable
  [fields (mutable ctrl
          ) ; end mutable
          (mutable slots
          ) ; end mutable
          ;; the number of full control bytes; for a weak or ephemeron
          ;; table that includes entries whose keys are reclaimed and
          ;; that no sweep has dropped yet, so this is the number for
          ;; the load factor, and `live` is the one to report
          (mutable live-count
          ) ; end mutable
          (mutable deleted
          ) ; end mutable
          (mutable capacity
          ) ; end mutable
          (immutable kind-code
          ) ; end immutable
          (immutable weakness-code
          ) ; end immutable
          (mutable swept-epoch
          ) ; end mutable
          ;; #f, or an eq-hashtable mapping stored keys to the pairs
          ;; of the current iteration snapshot (built-in mutable-hash
          ;; backend only); lets set!/remove! keep snapshot pairs
          ;; live-cell-accurate without rehashing any key
          (mutable snapshot
          ) ; end mutable
          ;; counts changes of the slot layout (an insert, a cleared
          ;; slot, a rehash, a sweep, `clear!`); a lookup whose key
          ;; comparisons ran user code checks it to know whether the
          ;; slot index it found still belongs to the current layout
          (mutable stamp
          ) ; end mutable
          ;; the epoch at the end of the last sweep; `swept-epoch` is
          ;; the one at its start; see `swisstable-sweep-after-gc!`
          (mutable cleared-epoch
          ) ; end mutable
          ;; a slot index where `empty?` last found a live entry; only
          ;; a place to look first
          (mutable live-hint
          ) ; end mutable
          ;; #f for a table that holds its keys strongly; otherwise a
          ;; box with the number of entries that are still in the
          ;; table and whose keys the collector has reclaimed, which
          ;; the collector maintains; the number to report is `count`
          ;; minus it; see `swisstable-place-cell!`
          (mutable dead
          ) ; end mutable
  ] ; end fields
  [nongenerative #{core-swisstable cutie-swisstable-runtime-6}
  ] ; end nongenerative
  [sealed #t
  ] ; end sealed
) ; end define-racket-record-type

(define swisstable-ctrl core-swisstable-ctrl
) ; end define
(define swisstable-ctrl-set! set-core-swisstable-ctrl!
) ; end define
(define swisstable-slots core-swisstable-slots
) ; end define
(define swisstable-slots-set! set-core-swisstable-slots!
) ; end define
(define swisstable-count core-swisstable-live-count
) ; end define
(define swisstable-count-set! set-core-swisstable-live-count!
) ; end define
(define swisstable-deleted core-swisstable-deleted
) ; end define
(define swisstable-deleted-set! set-core-swisstable-deleted!
) ; end define
(define swisstable-capacity core-swisstable-capacity
) ; end define
(define swisstable-capacity-set! set-core-swisstable-capacity!
) ; end define
(define swisstable-kind-code core-swisstable-kind-code
) ; end define
(define swisstable-weakness-code core-swisstable-weakness-code
) ; end define
(define swisstable-swept-epoch core-swisstable-swept-epoch
) ; end define
(define swisstable-swept-epoch-set! set-core-swisstable-swept-epoch!
) ; end define
(define swisstable-snapshot core-swisstable-snapshot
) ; end define
(define swisstable-snapshot-set! set-core-swisstable-snapshot!
) ; end define
(define swisstable-stamp core-swisstable-stamp
) ; end define
(define swisstable-stamp-set! set-core-swisstable-stamp!
) ; end define
(define swisstable-cleared-epoch core-swisstable-cleared-epoch
) ; end define
(define swisstable-cleared-epoch-set! set-core-swisstable-cleared-epoch!
) ; end define
(define swisstable-live-hint core-swisstable-live-hint
) ; end define
(define swisstable-live-hint-set! set-core-swisstable-live-hint!
) ; end define
(define swisstable-dead core-swisstable-dead
) ; end define
(define swisstable-dead-set! set-core-swisstable-dead!
) ; end define

;; Kernel C probe loops (ChezScheme/c/prim5.c).  They do group
;; scanning in one C call each: no allocation and no Scheme
;; callbacks, so the GC cannot move the arrays mid-probe.  The -ind
;; variants dereference the per-entry cell of weak/ephemeron tables
;; before comparing.
(define swisstable-c-ref-eq/raw
  (foreign-procedure "(cs)swiss_ref_eq" (ptr ptr ptr uptr uptr ptr ptr) ptr
  ) ; end foreign-procedure
) ; end define
(define-syntax swisstable-c-ref-eq
  (syntax-rules (
                ) ; end literals
    [(_ ctrl slots key h cap default
     ) ; end pattern
     (let ([v (swisstable-c-ref-eq/raw ctrl slots key h cap default swisstable-corrupt-mark
              ) ; end swisstable-c-ref-eq/raw
           ] ; end v
          ) ; end let args
       (if (eq? v swisstable-corrupt-mark
           ) ; end eq?
           (swisstable-concurrent-modification
           ) ; end swisstable-concurrent-modification
           v
       ) ; end if
     ) ; end let
    ] ; end clause
  ) ; end syntax-rules
) ; end define-syntax
(define swisstable-c-locate-eq
  (foreign-procedure "(cs)swiss_locate_eq" (ptr ptr ptr uptr uptr) iptr
  ) ; end foreign-procedure
) ; end define
(define swisstable-c-probe-eq
  (foreign-procedure "(cs)swiss_probe_eq" (ptr ptr ptr uptr uptr) iptr
  ) ; end foreign-procedure
) ; end define
(define swisstable-c-locate-eq-ind
  (foreign-procedure "(cs)swiss_locate_eq_ind" (ptr ptr ptr uptr uptr) iptr
  ) ; end foreign-procedure
) ; end define
(define swisstable-c-probe-eq-ind
  (foreign-procedure "(cs)swiss_probe_eq_ind" (ptr ptr ptr uptr uptr) iptr
  ) ; end foreign-procedure
) ; end define
(define swisstable-c-scan
  (foreign-procedure "(cs)swiss_scan" (ptr uptr uptr iptr) iptr
  ) ; end foreign-procedure
) ; end define
(define swisstable-c-find-slot
  (foreign-procedure "(cs)swiss_find_slot" (ptr uptr uptr) iptr
  ) ; end foreign-procedure
) ; end define

(define (core-check-swisstable who st
        ) ; end core-check-swisstable
  (unless (core-swisstable? st
          ) ; end core-swisstable?
    (raise-argument-error who "swisstable?" st
    ) ; end raise-argument-error
  ) ; end unless
) ; end define

;; Unsynchronized use of one table from several OS threads (futures,
;; parallel threads) is a usage error.  It must not break memory
;; safety or hang the VM, though, and it is detected rather than
;; prevented: no lock is taken.  Every operation reads `ctrl` and
;; `slots` once and checks that they belong together (a rehash in
;; another thread publishes the two fields one at a time), sizes its
;; loops by the arrays it read rather than by the `capacity` field,
;; checks a slot index obtained earlier against the array it indexes,
;; and bounds every probe by the group count (prim5.c explains why
;; that bound is never reached in a consistent table).  A failed check
;; raises the error below.  Such use can still lose or duplicate
;; entries, or raise the error, without being detected; it cannot
;; read or write outside the arrays.
(define (swisstable-concurrent-modification
        ) ; end swisstable-concurrent-modification
  (raise-arguments-error 'swisstable
                         "concurrent modification detected;\n the table was changed by another thread without synchronization"
  ) ; end raise-arguments-error
) ; end define

;; Returned by the C `ref` probe for a failed check; never stored.
(define swisstable-corrupt-mark (box 'swisstable-corrupt
                                ) ; end box
) ; end define

;; Encodings of a failed check in the C probe results (prim5.c):
;; locate and scan use -1 for absence, probe and find_slot never
;; return -1.
(define-syntax swisstable-corrupt-locate
  (identifier-syntax -2
  ) ; end identifier-syntax
) ; end define-syntax
(define-syntax swisstable-corrupt-probe
  (identifier-syntax -1
  ) ; end identifier-syntax
) ; end define-syntax

;; The result of a C `probe` or `find_slot` call, after checking that
;; it is not the failed-check encoding.
(define-syntax swisstable-check-probe
  (syntax-rules (
                ) ; end literals
    [(_ e
     ) ; end pattern
     (let ([r e
           ] ; end r
          ) ; end let args
       (if (fx= r swisstable-corrupt-probe
           ) ; end fx=
           (swisstable-concurrent-modification
           ) ; end swisstable-concurrent-modification
           r
       ) ; end if
     ) ; end let
    ] ; end clause
  ) ; end syntax-rules
) ; end define-syntax

;; The capacity of `ctrl` (one read of the field), after checking that
;; `slots` (one read of the field) belongs to it.
(define-syntax swisstable-checked-capacity
  (syntax-rules (
                ) ; end literals
    [(_ ctrl slots
     ) ; end pattern
     (let ([cap (#3%bytevector-length ctrl
                ) ; end bytevector-length
           ] ; end cap
          ) ; end let args
       (unless (fx= (#3%vector-length slots
                    ) ; end vector-length
                    (fxsll cap 1
                    ) ; end fxsll
               ) ; end fx=
         (swisstable-concurrent-modification
         ) ; end swisstable-concurrent-modification
       ) ; end unless
       cap
     ) ; end let
    ] ; end clause
  ) ; end syntax-rules
) ; end define-syntax

;; Bind `ctrl` and `slots` to one read of each field and `cap` to the
;; capacity they have, after checking that they belong together.
(define-syntax swisstable-let-arrays
  (syntax-rules (
                ) ; end literals
    [(_ st (ctrl slots cap
           ) ; end bindings
        body ...
     ) ; end pattern
     (let* ([ctrl (swisstable-ctrl st
                  ) ; end swisstable-ctrl
            ] ; end ctrl
            [slots (swisstable-slots st
                   ) ; end swisstable-slots
            ] ; end slots
            [cap (swisstable-checked-capacity ctrl slots
                 ) ; end swisstable-checked-capacity
            ] ; end cap
           ) ; end let* args
       body ...
     ) ; end let*
    ] ; end clause
  ) ; end syntax-rules
) ; end define-syntax

;; One read of the `slots` field, checked to hold slot index `i` (an
;; index found by an earlier probe, possibly of other arrays).
(define-syntax swisstable-slots-for
  (syntax-rules (
                ) ; end literals
    [(_ st i
     ) ; end pattern
     (let ([slots (swisstable-slots st
                  ) ; end swisstable-slots
           ] ; end slots
          ) ; end let args
       (unless (#%$fxu< i (fxsrl (#3%vector-length slots
                                 ) ; end vector-length
                                 1
                          ) ; end fxsrl
               ) ; end $fxu<
         (swisstable-concurrent-modification
         ) ; end swisstable-concurrent-modification
       ) ; end unless
       slots
     ) ; end let
    ] ; end clause
  ) ; end syntax-rules
) ; end define-syntax

;; The same for an index into `ctrl` and `slots` together.
(define-syntax swisstable-let-arrays-for
  (syntax-rules (
                ) ; end literals
    [(_ st i (ctrl slots
             ) ; end bindings
        body ...
     ) ; end pattern
     (swisstable-let-arrays st (ctrl slots cap
                               ) ; end bindings
       (unless (#%$fxu< i cap
               ) ; end $fxu<
         (swisstable-concurrent-modification
         ) ; end swisstable-concurrent-modification
       ) ; end unless
       body ...
     ) ; end swisstable-let-arrays
    ] ; end clause
  ) ; end syntax-rules
) ; end define-syntax

(define swisstable-wide-fixnum? (fx>= (fixnum-width) 56
                                ) ; end fx>=
) ; end define

;; Hashing.  Racket hash codes are stable across GC (see design.md),
;; but they are not group-ready: the SwissTable split sends the low 7
;; bits to H2 and the next bits to the group index, so an
;; identity-style code (fixnums, the counter-based eq registry) would
;; cram 128 consecutive keys into one group.  A cheap multiplicative
;; mixer decorrelates the two.  The same mixed value feeds both the
;; Scheme paths and the kernel C probes, so all paths agree on
;; placement.  The eq/eqv registry is itself key-weak, so hashing
;; never retains a weak table's keys.  All arithmetic stays within
;; fixnum range; the wide path needs >= 56-bit fixnums, the narrow
;; path only 30-bit.  The inline fixnum tests below skip the
;; hash-code call on the hot fixnum path.

(define (swisstable-mix h0
        ) ; end swisstable-mix
  (if swisstable-wide-fixnum?
      (let* ([h (fxand h0 #x3FFFFFFFFFFF)
             ] ; end h
             [h (fxxor h (fxsrl h 23
                         ) ; end fxsrl
                ) ; end fxxor
             ] ; end h
             [lo (fxand h #x3FFFFFF)
             ] ; end lo
             [hi (fxsrl h 26
                 ) ; end fxsrl
             ] ; end hi
             [h (fxxor (fx* lo 99990001
                       ) ; end fx*
                       (fx* hi 67867967
                       ) ; end fx*
                ) ; end fxxor
             ] ; end h
            ) ; end let* args
        (fxxor h (fxsrl h 13
                 ) ; end fxsrl
        ) ; end fxxor
      ) ; end let*
      (let* ([h (fxand h0 #xFFFFFFF)
             ] ; end h
             [h (fxxor h (fxsrl h 15
                         ) ; end fxsrl
                ) ; end fxxor
             ] ; end h
             [lo (fxand h #x3FFF)
             ] ; end lo
             [hi (fxsrl h 14
                 ) ; end fxsrl
             ] ; end hi
             [h (fxxor (fx* lo 24593
                       ) ; end fx*
                       (fx* hi 12289
                       ) ; end fx*
                ) ; end fxxor
             ] ; end h
            ) ; end let* args
        (fxxor h (fxsrl h 9
                 ) ; end fxsrl
        ) ; end fxxor
      ) ; end let*
  ) ; end if
) ; end define

(define-syntax swisstable-eq-hash
  (syntax-rules (
                ) ; end literals
    [(_ key) (swisstable-mix (if (fixnum? key
                                 ) ; end fixnum?
                                 key
                                 (eq-hash-code key
                                 ) ; end eq-hash-code
                             ) ; end if
             ) ; end swisstable-mix
    ] ; end clause
  ) ; end syntax-rules
) ; end define-syntax

(define-syntax swisstable-eqv-hash
  (syntax-rules (
                ) ; end literals
    [(_ key) (swisstable-mix (if (fixnum? key
                                 ) ; end fixnum?
                                 key
                                 (eqv-hash-code key
                                 ) ; end eqv-hash-code
                             ) ; end if
             ) ; end swisstable-mix
    ] ; end clause
  ) ; end syntax-rules
) ; end define-syntax

(define-syntax swisstable-equal-hash
  (syntax-rules (
                ) ; end literals
    [(_ key) (swisstable-mix (equal-hash-code key
                             ) ; end equal-hash-code
             ) ; end swisstable-mix
    ] ; end clause
  ) ; end syntax-rules
) ; end define-syntax

;; Kinds 3 and 4 serve as the backend for Racket's built-in mutable
;; hash tables (rumble/hash.ss): they use the key-equal-* functions,
;; which honor the equality-wrap redirection that hash impersonators
;; install via continuation marks.
(define-syntax swisstable-keyequal-hash
  (syntax-rules (
                ) ; end literals
    [(_ key) (swisstable-mix (key-equal-hash-code key
                             ) ; end key-equal-hash-code
             ) ; end swisstable-mix
    ] ; end clause
  ) ; end syntax-rules
) ; end define-syntax

(define-syntax swisstable-keyalw-hash
  (syntax-rules (
                ) ; end literals
    [(_ key) (swisstable-mix (key-equal-always-hash-code key
                             ) ; end key-equal-always-hash-code
             ) ; end swisstable-mix
    ] ; end clause
  ) ; end syntax-rules
) ; end define-syntax

(define-syntax swisstable-keyequal-same?
  (syntax-rules (
                ) ; end literals
    [(_ a b) (key-equal? a b
             ) ; end key-equal?
    ] ; end clause
  ) ; end syntax-rules
) ; end define-syntax

(define-syntax swisstable-keyalw-same?
  (syntax-rules (
                ) ; end literals
    [(_ a b) (key-equal-always? a b
             ) ; end key-equal-always?
    ] ; end clause
  ) ; end syntax-rules
) ; end define-syntax

;; Comparison macros for the locate loops.  The plain variants
;; compare the slot content directly (strong tables); the -cell
;; variants dereference the weak/ephemeron pair, where a bwp'd car
;; fails the comparison and a hole record fails the pair check.
(define-syntax swisstable-eqv-same?
  (syntax-rules (
                ) ; end literals
    [(_ a b) (eqv? a b
             ) ; end eqv?
    ] ; end clause
  ) ; end syntax-rules
) ; end define-syntax

(define-syntax swisstable-equal-same?
  (syntax-rules (
                ) ; end literals
    [(_ a b) (equal? a b
             ) ; end equal?
    ] ; end clause
  ) ; end syntax-rules
) ; end define-syntax

(define-syntax swisstable-eqv-cell-same?
  (syntax-rules (
                ) ; end literals
    [(_ cell b) (and (pair? cell
                     ) ; end pair?
                     (eqv? (car cell
                           ) ; end car
                           b
                     ) ; end eqv?
                ) ; end and
    ] ; end clause
  ) ; end syntax-rules
) ; end define-syntax

(define-syntax swisstable-equal-cell-same?
  (syntax-rules (
                ) ; end literals
    [(_ cell b) (and (pair? cell
                     ) ; end pair?
                     (let ([k (car cell
                              ) ; end car
                           ] ; end k
                          ) ; end let args
                       (and (not (bwp-object? k
                                 ) ; end bwp-object?
                            ) ; end not
                            (equal? k b
                            ) ; end equal?
                       ) ; end and
                     ) ; end let
                ) ; end and
    ] ; end clause
  ) ; end syntax-rules
) ; end define-syntax

(define-syntax swisstable-keyequal-cell-same?
  (syntax-rules (
                ) ; end literals
    [(_ cell b) (and (pair? cell
                     ) ; end pair?
                     (let ([k (car cell
                              ) ; end car
                           ] ; end k
                          ) ; end let args
                       (and (not (bwp-object? k
                                 ) ; end bwp-object?
                            ) ; end not
                            (key-equal? k b
                            ) ; end key-equal?
                       ) ; end and
                     ) ; end let
                ) ; end and
    ] ; end clause
  ) ; end syntax-rules
) ; end define-syntax

(define-syntax swisstable-keyalw-cell-same?
  (syntax-rules (
                ) ; end literals
    [(_ cell b) (and (pair? cell
                     ) ; end pair?
                     (let ([k (car cell
                              ) ; end car
                           ] ; end k
                          ) ; end let args
                       (and (not (bwp-object? k
                                 ) ; end bwp-object?
                            ) ; end not
                            (key-equal-always? k b
                            ) ; end key-equal-always?
                       ) ; end and
                     ) ; end let
                ) ; end and
    ] ; end clause
  ) ; end syntax-rules
) ; end define-syntax

(define-syntax swisstable-eqv-immediate?
  (syntax-rules (
                ) ; end literals
    [(_ key) (or (fixnum? key
                 ) ; end fixnum?
                 (char? key
                 ) ; end char?
             ) ; end or
    ] ; end clause
  ) ; end syntax-rules
) ; end define-syntax

;; kind codes: 0 = eq, 1 = eqv, 2 = equal (plain), 3 = key-equal,
;; 4 = key-equal-always (3 and 4 are the built-in mutable-hash
;; backend kinds)
(define (swisstable-hash-for st key
        ) ; end swisstable-hash-for
  (let ([kind (swisstable-kind-code st
              ) ; end swisstable-kind-code
        ] ; end kind
       ) ; end let args
    (cond
      [(fx= kind 0) (swisstable-eq-hash key
                    ) ; end swisstable-eq-hash
      ] ; end clause
      [(fx= kind 1) (swisstable-eqv-hash key
                    ) ; end swisstable-eqv-hash
      ] ; end clause
      [(fx= kind 2) (swisstable-equal-hash key
                    ) ; end swisstable-equal-hash
      ] ; end clause
      [(fx= kind 3) (swisstable-keyequal-hash key
                    ) ; end swisstable-keyequal-hash
      ] ; end clause
      [else (swisstable-keyalw-hash key
            ) ; end swisstable-keyalw-hash
      ] ; end else
    ) ; end cond
  ) ; end let
) ; end define

;; Fresh cell for a weak (code 1), ephemeron (code 2), or strong-cell
;; (code 3, the built-in mutable-hash backend) entry; the value lives
;; in the cdr in all cases.  Strong cells are ordinary pairs, so they
;; behave like Chez hashtable cells: set-cdr! updates the mapped
;; value through any iteration snapshot that holds the cell.
(define (swisstable-make-cell weakness key val
        ) ; end swisstable-make-cell
  (cond
    [(fx= weakness 1
     ) ; end fx=
     (weak-cons key val
     ) ; end weak-cons
    ] ; end clause
    [(fx= weakness 2
     ) ; end fx=
     (ephemeron-cons key val
     ) ; end ephemeron-cons
    ] ; end clause
    [else (cons key val
          ) ; end cons
    ] ; end else
  ) ; end cond
) ; end define

(define (swisstable-cell-dead? cell
        ) ; end swisstable-cell-dead?
  (or (not (pair? cell
           ) ; end pair?
      ) ; end not
      (bwp-object? (car cell
                   ) ; end car
      ) ; end bwp-object?
  ) ; end or
) ; end define

;; The key of the weak/ephemeron entry whose slot content is `cell`, or
;; #!bwp when there is no live entry.  The collector can clear a cell
;; wherever interrupts are enabled, so a key that passed a check must
;; not be read from the cell again: use the result of one call.
(define-syntax swisstable-cell-key
  (syntax-rules ()
    [(_ cell)
     (if (pair? cell
         ) ; end pair?
         (car cell
         ) ; end car
         #!bwp
     ) ; end if
    ] ; end clause
  ) ; end syntax-rules
) ; end define-syntax

;; The live count of a weak or ephemeron table.
;;
;; Each entry has, next to its cell in the key slot, a tlc in the value
;; slot: the object that Chez Scheme's eq hashtables use for an entry,
;; with the cell as its keyval, the table's dead box in place of the
;; hashtable, and 0 as its next field.  When the collector copies or
;; marks a tlc whose next field is not #f and whose keyval is in the
;; generations being collected, it looks at the tlc again after the
;; collection; for a tlc with a box and a reclaimed key (see the loop
;; over `tlcs_to_rehash` in "ChezScheme/c/gc.c"), it sets the next
;; field to #f and increments the box.  The collector never looks for
;; the slot: the control byte stays full, and the entry goes away in
;; the next sweep or rebuild.
;;
;; The box counts the dead rather than the live, so that an insert
;; writes no count at all: it stores the cell and the tlc and adds to
;; `count`, which only this side writes.  The number to report is
;; `count` minus the box.  Reading the two is exact without a lock:
;; `count` does not change while this thread reads, and the collector
;; only ever adds to the box, so the difference is the count as of
;; whichever of the two reads came last.
;;
;; Invariant: the box holds the number of tlcs created for it that
;; are still in the table, whose next field the collector cleared.
;; The field is cleared by the collector for a reclaimed key, with
;; the increment, and by `swisstable-retire!` here when an entry
;; leaves the table, whichever comes first; `swisstable-retire!`
;; takes the increment back instead when the collector was first.
;; Interrupts are disabled around that test-and-update, so no
;; collection happens in the middle of one.  A tlc refers to the box
;; and not to the table because `clear!` installs a new box: tlcs of
;; the old content that are still reachable (through arrays that a
;; suspended operation holds) then cannot change the new count.  That
;; is still required, not just tidy: with the old box kept, such a
;; tlc would add to a box whose `count` is 0 and make the reported
;; count negative.
;;
;; The box is exact as of the last collection, with one exception: a
;; collection that sweeps a tlc in place without copying or marking it
;; (a region-local collection, for a tlc outside the region) clears the
;; key without the increment.  The collect handler reports those
;; through `swisstable-note-miscounting-gc!`, and a sweep then repairs
;; the count, because `swisstable-retire!` also runs for an entry that
;; is dropped as dead.

;; The number of entries to report; see above.  `count` is read
;; before the box so that a collection between the two reads can only
;; make the answer older, never larger than the truth.
(define-syntax swisstable-live-count
  (syntax-rules ()
    [(_ st)
     (let ([b (swisstable-dead st
              ) ; end swisstable-dead
           ] ; end b
          ) ; end let args
       (if b
           (let ([full (swisstable-count st
                       ) ; end swisstable-count
                 ] ; end full
                ) ; end let args
             (#3%fx- full (#3%unbox b
                          ) ; end unbox
             ) ; end fx-
           ) ; end let
           (swisstable-count st
           ) ; end swisstable-count
       ) ; end if
     ) ; end let
    ] ; end clause
  ) ; end syntax-rules
) ; end define-syntax

;; Store a fresh cell for `key` and `val` in the key slot of entry `i`
;; and, for a weak or ephemeron table, its tlc in the value slot.  The
;; entry is counted by the caller's `count`; the box is not touched,
;; so an insert needs no interrupts-disabled region of its own.  A
;; collection between the two stores is harmless: the tlc it would
;; have to look at does not exist yet, and the cell's key is still
;; held by the caller.
(define-syntax swisstable-place-cell!
  (syntax-rules ()
    [(_ st slots i weakness key val)
     (let ([cell (swisstable-make-cell weakness key val
                 ) ; end swisstable-make-cell
           ] ; end cell
           [dead (swisstable-dead st
                 ) ; end swisstable-dead
           ] ; end dead
          ) ; end let args
       (#3%vector-set! slots (fxsll i 1
                             ) ; end fxsll
                       cell
       ) ; end vector-set!
       (when dead
         (#3%vector-set! slots (fx+ (fxsll i 1
                                    ) ; end fxsll
                                    1
                               ) ; end fx+
                         (#3%$make-tlc dead cell 0
                         ) ; end $make-tlc
         ) ; end vector-set!
       ) ; end when
     ) ; end let
    ] ; end clause
  ) ; end syntax-rules
) ; end define-syntax

;; Entry `i` of `slots` is about to leave its table, by removal or
;; because its key is reclaimed, and the caller takes it out of
;; `count`: if the collector has not counted it dead yet, keep the
;; collector from counting it later by clearing the next field;
;; otherwise take the collector's increment back, since `count` is
;; losing the entry that it stands for.  Exactly one of the two
;; happens, which is why the test and the update are one
;; interrupts-disabled step.  The box is the one of the tlc, which is
;; not the table's after a `clear!`.
;;
;; This runs exactly once per entry, and only where the entry really
;; does leave `count`: the caller either subtracts 1 from `count`
;; (`remove!`) or recomputes it without the entry (the sweep), and
;; `swisstable-clear-slot!`, the only caller, writes the hole over
;; both slots, so the tlc is out of reach of a second call.  It is not
;; idempotent, unlike the form that counted the live: a second call
;; for the same entry would take the collector's increment back twice.
;; Where an entry may stay in the table, use `swisstable-note-dead!`.
(define-syntax swisstable-retire!
  (syntax-rules ()
    [(_ slots i)
     (let ([t (#3%vector-ref slots (fx+ (fxsll i 1
                                        ) ; end fxsll
                                        1
                                   ) ; end fx+
              ) ; end vector-ref
           ] ; end t
          ) ; end let args
       (when (#3%$tlc? t
             ) ; end $tlc?
         (disable-interrupts
         ) ; end disable-interrupts
         (if (#3%$tlc-next t
             ) ; end $tlc-next
             (#3%$set-tlc-next! t #f
             ) ; end $set-tlc-next!
             (let ([b (#3%$tlc-ht t
                      ) ; end $tlc-ht
                   ] ; end b
                  ) ; end let args
               (#3%set-box! b (#3%fx- (#3%unbox b
                                      ) ; end unbox
                                      1
                              ) ; end fx-
               ) ; end set-box!
             ) ; end let
         ) ; end if
         (enable-interrupts
         ) ; end enable-interrupts
       ) ; end when
     ) ; end let
    ] ; end clause
  ) ; end syntax-rules
) ; end define-syntax

;; The collector's own step, for an entry whose key it cleared without
;; counting it (a region-local collection does that for a tlc outside
;; the region): count it dead now.  Unlike `swisstable-retire!` this
;; is idempotent and leaves the reported count alone, so it is the one
;; to use where the entry may or may not be leaving the table --- the
;; rebuild loop, which gives up without undoing what it has done.
(define-syntax swisstable-note-dead!
  (syntax-rules ()
    [(_ slots i)
     (let ([t (#3%vector-ref slots (fx+ (fxsll i 1
                                        ) ; end fxsll
                                        1
                                   ) ; end fx+
              ) ; end vector-ref
           ] ; end t
          ) ; end let args
       (when (#3%$tlc? t
             ) ; end $tlc?
         (disable-interrupts
         ) ; end disable-interrupts
         (when (#3%$tlc-next t
               ) ; end $tlc-next
           (#3%$set-tlc-next! t #f
           ) ; end $set-tlc-next!
           (let ([b (#3%$tlc-ht t
                    ) ; end $tlc-ht
                 ] ; end b
                ) ; end let args
             (#3%set-box! b (#3%fx+ (#3%unbox b
                                    ) ; end unbox
                                    1
                            ) ; end fx+
             ) ; end set-box!
           ) ; end let
         ) ; end when
         (enable-interrupts
         ) ; end enable-interrupts
       ) ; end when
     ) ; end let
    ] ; end clause
  ) ; end syntax-rules
) ; end define-syntax

(define (swisstable-make-dead weakness-code collector-count?
        ) ; end swisstable-make-dead
  (and collector-count?
       (or (fx= weakness-code 1
           ) ; end fx=
           (fx= weakness-code 2
           ) ; end fx=
       ) ; end or
       (box 0
       ) ; end box
  ) ; end and
) ; end define

;; The epoch that `swept-epoch` is compared to: with a live count,
;; only a miscounting collection makes a sweep necessary for an exact
;; count; a weak or ephemeron table that was created without one
;; (`collector-count?` as #f) counts by sweeping, so every collection
;; does.
(define-syntax swisstable-count-epoch
  (syntax-rules ()
    [(_ st)
     (if (swisstable-dead st
         ) ; end swisstable-dead
         swisstable-miscount-epoch
         swisstable-gc-epoch
     ) ; end if
    ] ; end clause
  ) ; end syntax-rules
) ; end define-syntax

;; The writes that take a table from one consistent state to the next
;; (control byte, slots, `count`, `deleted`, the live count) run with
;; interrupts disabled, so a break or a kill of the thread, which
;; arrive through the timer interrupt, cannot land between them and
;; leave counts that no later operation corrects.  The body must not
;; raise and must not call user code.
;;
;; Keep the body O(1): with interrupts disabled another OS thread that
;; wants to collect has to wait for it.  A long step that only has to
;; keep a break or a kill out, such as the array filling of `clear!`,
;; belongs in `swisstable-uninterrupted` instead, with just the field
;; writes here.
(define-syntax swisstable-commit
  (syntax-rules ()
    [(_ body ...)
     (begin
       (disable-interrupts
       ) ; end disable-interrupts
       (let ([r (begin body ...
                ) ; end begin
             ] ; end r
            ) ; end let args
         (enable-interrupts
         ) ; end enable-interrupts
         r
       ) ; end let
     ) ; end begin
    ] ; end clause
  ) ; end syntax-rules
) ; end define-syntax

;; Defers the timer callback, which is what delivers a break and what
;; swaps to the thread that performs a kill, until the body is over,
;; and leaves the Chez interrupt count alone, so a collection, and
;; therefore another OS thread that asks for one, is not held up.  Use
;; it for a step that has to be atomic with respect to break and kill
;; but not with respect to collection.  The body must not raise, must
;; not call user code and must not block; `who` is a quoted symbol.
(define-syntax swisstable-uninterrupted
  (syntax-rules ()
    [(_ who body ...)
     (if (current-in-engine-uninterrupted
         ) ; end current-in-engine-uninterrupted
         (begin body ...
         ) ; end begin
         (begin
           (start-engine-uninterrupted who
           ) ; end start-engine-uninterrupted
           (let ([r (begin body ...
                    ) ; end begin
                 ] ; end r
                ) ; end let args
             (end-engine-uninterrupted who
             ) ; end end-engine-uninterrupted
             r
           ) ; end let
         ) ; end begin
     ) ; end if
    ] ; end clause
  ) ; end syntax-rules
) ; end define-syntax

;; `hint` is an exact nonnegative integer, possibly a bignum
(define (swisstable-capacity-for-hint hint
        ) ; end swisstable-capacity-for-hint
  (unless (and (fixnum? hint
               ) ; end fixnum?
               (fx<= hint (swisstable-max-load swisstable-max-capacity
                          ) ; end swisstable-max-load
               ) ; end fx<=
          ) ; end and
    (raise-arguments-error 'make-swisstable "requested capacity is too large"
                           "expected-count" hint
    ) ; end raise-arguments-error
  ) ; end unless
  (let loop ([cap swisstable-min-capacity
             ] ; end cap
            ) ; end loop args
    (cond
      [(fx> hint (swisstable-max-load cap
                 ) ; end swisstable-max-load
       ) ; end fx>
       (loop (fxsll cap 1
             ) ; end fxsll
       ) ; end loop
      ] ; end clause
      [else cap
      ] ; end else
    ) ; end cond
  ) ; end let
) ; end define

(define (swisstable-make-ctrl cap
        ) ; end swisstable-make-ctrl
  (make-bytevector cap swisstable-ctrl-empty
  ) ; end make-bytevector
) ; end define

(define (swisstable-make-slots cap
        ) ; end swisstable-make-slots
  (make-vector (fxsll cap 1
               ) ; end fxsll
               swisstable-hole
  ) ; end make-vector
) ; end define

(define core-make-swisstable
  (case-lambda
    [(kind weakness hint
     ) ; end args
     ;; the default matches `current-swisstable-collector-count`
     (core-make-swisstable kind weakness hint #f
     ) ; end core-make-swisstable
    ] ; end clause
    [(kind weakness hint collector-count?
     ) ; end args
     (do-core-make-swisstable kind weakness hint collector-count?
     ) ; end do-core-make-swisstable
    ] ; end clause
  ) ; end case-lambda
) ; end define

;; `collector-count?`: whether a weak or ephemeron table gets a live
;; count that the collector maintains (see `swisstable-retire!`);
;; without one, it counts by sweeping.  No effect for a strong table.
(define (do-core-make-swisstable kind weakness hint collector-count?
        ) ; end do-core-make-swisstable
  (let ([kind-code (case kind
                     [(eq) 0
                     ] ; end clause
                     [(eqv) 1
                     ] ; end clause
                     [(equal) 2
                     ] ; end clause
                     [else (raise-argument-error 'make-swisstable
                                                 "(or/c 'eq 'eqv 'equal)"
                                                 kind
                           ) ; end raise-argument-error
                     ] ; end else
                   ) ; end case
        ] ; end kind-code
        [weakness-code (case weakness
                         [(strong) 0
                         ] ; end clause
                         [(weak) 1
                         ] ; end clause
                         [(ephemeron) 2
                         ] ; end clause
                         [else (raise-argument-error 'make-swisstable
                                                     "(or/c 'strong 'weak 'ephemeron)"
                                                     weakness
                               ) ; end raise-argument-error
                         ] ; end else
                       ) ; end case
        ] ; end weakness-code
       ) ; end let args
    (unless (or (and (fixnum? hint
                     ) ; end fixnum?
                     (fx>= hint 0
                     ) ; end fx>=
                ) ; end and
                (and (bignum? hint
                     ) ; end bignum?
                     (positive? hint
                     ) ; end positive?
                ) ; end and
            ) ; end or
      (raise-argument-error 'make-swisstable "exact-nonnegative-integer?" hint
      ) ; end raise-argument-error
    ) ; end unless
    (let ([cap (swisstable-capacity-for-hint hint
               ) ; end swisstable-capacity-for-hint
          ] ; end cap
          [dead (swisstable-make-dead weakness-code collector-count?
                ) ; end swisstable-make-dead
          ] ; end dead
         ) ; end let args
      (make-core-swisstable (swisstable-make-ctrl cap
                            ) ; end swisstable-make-ctrl
                            (swisstable-make-slots cap
                            ) ; end swisstable-make-slots
                            0
                            0
                            cap
                            kind-code
                            weakness-code
                            (if dead
                                swisstable-miscount-epoch
                                swisstable-gc-epoch
                            ) ; end if
                            #f
                            0
                            swisstable-gc-epoch
                            0
                            dead
      ) ; end make-core-swisstable
    ) ; end let
  ) ; end let
) ; end define

;; Locate via the C candidate iterator: C yields H2-matching slot
;; indexes in probe order, the comparison macro runs here.  The scan
;; state lives in locals, so a comparison callback that re-enters
;; this table cannot corrupt an ongoing scan.  Returns the slot
;; index, or -1 when absent.
(define-syntax swisstable-define-scan-locate
  (syntax-rules (
                ) ; end literals
    [(_ name key-same?
     ) ; end pattern
     (define (name st key h
             ) ; end name
       (swisstable-let-arrays st (ctrl slots cap
                                 ) ; end bindings
         (let loop ([state -1
                    ] ; end state
                   ) ; end loop args
           (let ([r (swisstable-c-scan ctrl cap h state
                    ) ; end swisstable-c-scan
                 ] ; end r
                ) ; end let args
             (if (fx< r 0
                 ) ; end fx<
                 (if (fx= r swisstable-corrupt-locate
                     ) ; end fx=
                     (swisstable-concurrent-modification
                     ) ; end swisstable-concurrent-modification
                     -1
                 ) ; end if
                 (let ([i (fx+ (fxsll (fxsrl r 28
                                      ) ; end fxsrl
                                      4
                               ) ; end fxsll
                               (fxand r 15
                               ) ; end fxand
                          ) ; end fx+
                       ] ; end i
                      ) ; end let args
                   (if (key-same? (#3%vector-ref slots (fxsll i 1
                                                       ) ; end fxsll
                                  ) ; end vector-ref
                                  key
                       ) ; end key-same?
                       i
                       (loop r
                       ) ; end loop
                   ) ; end if
                 ) ; end let
             ) ; end if
           ) ; end let
         ) ; end let
       ) ; end swisstable-let-arrays
     ) ; end define
    ] ; end clause
  ) ; end syntax-rules
) ; end define-syntax

(swisstable-define-scan-locate swisstable-scan-locate-eqv swisstable-eqv-same?
) ; end swisstable-define-scan-locate
(swisstable-define-scan-locate swisstable-scan-locate-equal swisstable-equal-same?
) ; end swisstable-define-scan-locate
(swisstable-define-scan-locate swisstable-scan-locate-eqv/cell swisstable-eqv-cell-same?
) ; end swisstable-define-scan-locate
(swisstable-define-scan-locate swisstable-scan-locate-equal/cell swisstable-equal-cell-same?
) ; end swisstable-define-scan-locate
(swisstable-define-scan-locate swisstable-scan-locate-keyequal swisstable-keyequal-same?
) ; end swisstable-define-scan-locate
(swisstable-define-scan-locate swisstable-scan-locate-keyalw swisstable-keyalw-same?
) ; end swisstable-define-scan-locate
(swisstable-define-scan-locate swisstable-scan-locate-keyequal/cell swisstable-keyequal-cell-same?
) ; end swisstable-define-scan-locate
(swisstable-define-scan-locate swisstable-scan-locate-keyalw/cell swisstable-keyalw-cell-same?
) ; end swisstable-define-scan-locate

;; Portable bytewise locate for narrow-fixnum platforms, where the
;; packed C scan state does not fit a fixnum.
(define-syntax swisstable-define-bytewise-locate
  (syntax-rules (
                ) ; end literals
    [(_ name key-same?
     ) ; end pattern
     (define (name st key h
             ) ; end name
       (swisstable-let-arrays st (ctrl slots cap
                                 ) ; end bindings
       (let* ([ngroups (fxsrl cap 4
                       ) ; end fxsrl
              ] ; end ngroups
              [gmask (fx- ngroups 1
                     ) ; end fx-
              ] ; end gmask
              [h2 (fxand h #x7F)
              ] ; end h2
             ) ; end let* args
         (let loop ([g (fxand (fxsrl h 7
                              ) ; end fxsrl
                              gmask
                       ) ; end fxand
                    ] ; end g
                    [step 1
                    ] ; end step
                   ) ; end loop args
           (let ([base (fxsll g 4
                       ) ; end fxsll
                 ] ; end base
                ) ; end let args
             (let scan ([j 0] [saw-empty? #f
                              ] ; end saw-empty?
                       ) ; end scan args
               (cond
                 [(fx= j swisstable-group-size
                  ) ; end fx=
                  (cond
                    [saw-empty? -1
                    ] ; end clause
                    [(fx>= step ngroups
                     ) ; end fx>=
                     (swisstable-concurrent-modification
                     ) ; end swisstable-concurrent-modification
                    ] ; end clause
                    [else
                     (loop (fxand (fx+ g step
                                  ) ; end fx+
                                  gmask
                           ) ; end fxand
                           (fx+ step 1
                           ) ; end fx+
                     ) ; end loop
                    ] ; end else
                  ) ; end cond
                 ] ; end clause
                 [else
                  (let* ([i (fx+ base j
                            ) ; end fx+
                         ] ; end i
                         [b (#3%bytevector-u8-ref ctrl i
                            ) ; end bytevector-u8-ref
                         ] ; end b
                        ) ; end let* args
                    (cond
                      [(and (fx= b h2
                            ) ; end fx=
                            (key-same? (#3%vector-ref slots (fxsll i 1
                                                            ) ; end fxsll
                                       ) ; end vector-ref
                                       key
                            ) ; end key-same?
                       ) ; end and
                       i
                      ] ; end clause
                      [(fx= b swisstable-ctrl-empty
                       ) ; end fx=
                       (scan (fx+ j 1
                             ) ; end fx+
                             #t
                       ) ; end scan
                      ] ; end clause
                      [else (scan (fx+ j 1
                                  ) ; end fx+
                                  saw-empty?
                            ) ; end scan
                      ] ; end else
                    ) ; end cond
                  ) ; end let*
                 ] ; end else
               ) ; end cond
             ) ; end let
           ) ; end let
         ) ; end let
       ) ; end let*
       ) ; end swisstable-let-arrays
     ) ; end define
    ] ; end clause
  ) ; end syntax-rules
) ; end define-syntax

(swisstable-define-bytewise-locate swisstable-bytewise-locate-eqv swisstable-eqv-same?
) ; end swisstable-define-bytewise-locate
(swisstable-define-bytewise-locate swisstable-bytewise-locate-equal swisstable-equal-same?
) ; end swisstable-define-bytewise-locate
(swisstable-define-bytewise-locate swisstable-bytewise-locate-eqv/cell swisstable-eqv-cell-same?
) ; end swisstable-define-bytewise-locate
(swisstable-define-bytewise-locate swisstable-bytewise-locate-equal/cell swisstable-equal-cell-same?
) ; end swisstable-define-bytewise-locate
(swisstable-define-bytewise-locate swisstable-bytewise-locate-keyequal swisstable-keyequal-same?
) ; end swisstable-define-bytewise-locate
(swisstable-define-bytewise-locate swisstable-bytewise-locate-keyalw swisstable-keyalw-same?
) ; end swisstable-define-bytewise-locate
(swisstable-define-bytewise-locate swisstable-bytewise-locate-keyequal/cell swisstable-keyequal-cell-same?
) ; end swisstable-define-bytewise-locate
(swisstable-define-bytewise-locate swisstable-bytewise-locate-keyalw/cell swisstable-keyalw-cell-same?
) ; end swisstable-define-bytewise-locate

;; A change of the slot layout; see the `stamp` field
(define-syntax swisstable-bump!
  (syntax-rules (
                ) ; end literals
    [(_ st
     ) ; end pattern
     (swisstable-stamp-set! st (fx+/wraparound (swisstable-stamp st
                                               ) ; end swisstable-stamp
                                               1
                               ) ; end fx+/wraparound
     ) ; end swisstable-stamp-set!
    ] ; end clause
  ) ; end syntax-rules
) ; end define-syntax

;; A locate that calls user comparisons: a comparison can change this
;; table (insert, remove, clear), and then the index found belongs to
;; the old layout, so the locate runs again until no comparison changed
;; the layout. A comparison that changes the table every time loops,
;; as a callback that keeps updating a table loops elsewhere.
(define-syntax swisstable-stable-locate
  (syntax-rules (
                ) ; end literals
    [(_ st locate-expr
     ) ; end pattern
     (let retry (
                ) ; end retry args
       (let* ([s0 (swisstable-stamp st
                  ) ; end swisstable-stamp
              ] ; end s0
              [i locate-expr
              ] ; end i
             ) ; end let* args
         (if (fx= s0 (swisstable-stamp st
                     ) ; end swisstable-stamp
             ) ; end fx=
             i
             (retry
             ) ; end retry
         ) ; end if
       ) ; end let*
     ) ; end let
    ] ; end clause
  ) ; end syntax-rules
) ; end define-syntax

;; For eq keys (and eqv immediates) the pointer comparison happens
;; entirely in C: direct slots for strong tables, cell dereference
;; for weak/ephemeron tables.
;; The C probes check the geometry of the arrays they are given, so the
;; three fields can be passed as read.
(define (swisstable-locate-eq-like st key h
        ) ; end swisstable-locate-eq-like
  (let ([r (if (fx= (swisstable-weakness-code st
                    ) ; end swisstable-weakness-code
                    0
               ) ; end fx=
               (swisstable-c-locate-eq (swisstable-ctrl st
                                       ) ; end swisstable-ctrl
                                       (swisstable-slots st
                                       ) ; end swisstable-slots
                                       key
                                       h
                                       (swisstable-capacity st
                                       ) ; end swisstable-capacity
               ) ; end swisstable-c-locate-eq
               (swisstable-c-locate-eq-ind (swisstable-ctrl st
                                           ) ; end swisstable-ctrl
                                           (swisstable-slots st
                                           ) ; end swisstable-slots
                                           key
                                           h
                                           (swisstable-capacity st
                                           ) ; end swisstable-capacity
               ) ; end swisstable-c-locate-eq-ind
           ) ; end if
        ] ; end r
       ) ; end let args
    (if (fx= r swisstable-corrupt-locate
        ) ; end fx=
        (swisstable-concurrent-modification
        ) ; end swisstable-concurrent-modification
        r
    ) ; end if
  ) ; end let
) ; end define

(define (swisstable-locate-eqv-slow st key h
        ) ; end swisstable-locate-eqv-slow
  (swisstable-stable-locate st (swisstable-locate-eqv-slow/unstable st key h
                               ) ; end swisstable-locate-eqv-slow/unstable
  ) ; end swisstable-stable-locate
) ; end define

(define (swisstable-locate-eqv-slow/unstable st key h
        ) ; end swisstable-locate-eqv-slow/unstable
  (if (fx= (swisstable-weakness-code st
           ) ; end swisstable-weakness-code
           0
      ) ; end fx=
      (if swisstable-wide-fixnum?
          (swisstable-scan-locate-eqv st key h
          ) ; end swisstable-scan-locate-eqv
          (swisstable-bytewise-locate-eqv st key h
          ) ; end swisstable-bytewise-locate-eqv
      ) ; end if
      (if swisstable-wide-fixnum?
          (swisstable-scan-locate-eqv/cell st key h
          ) ; end swisstable-scan-locate-eqv/cell
          (swisstable-bytewise-locate-eqv/cell st key h
          ) ; end swisstable-bytewise-locate-eqv/cell
      ) ; end if
  ) ; end if
) ; end define

(define (swisstable-locate-equal-slow st key h
        ) ; end swisstable-locate-equal-slow
  (swisstable-stable-locate st (swisstable-locate-equal-slow/unstable st key h
                               ) ; end swisstable-locate-equal-slow/unstable
  ) ; end swisstable-stable-locate
) ; end define

(define (swisstable-locate-equal-slow/unstable st key h
        ) ; end swisstable-locate-equal-slow/unstable
  (if (fx= (swisstable-weakness-code st
           ) ; end swisstable-weakness-code
           0
      ) ; end fx=
      (if swisstable-wide-fixnum?
          (swisstable-scan-locate-equal st key h
          ) ; end swisstable-scan-locate-equal
          (swisstable-bytewise-locate-equal st key h
          ) ; end swisstable-bytewise-locate-equal
      ) ; end if
      (if swisstable-wide-fixnum?
          (swisstable-scan-locate-equal/cell st key h
          ) ; end swisstable-scan-locate-equal/cell
          (swisstable-bytewise-locate-equal/cell st key h
          ) ; end swisstable-bytewise-locate-equal/cell
      ) ; end if
  ) ; end if
) ; end define

(define (swisstable-locate-keyequal-slow st key h
        ) ; end swisstable-locate-keyequal-slow
  (swisstable-stable-locate st (swisstable-locate-keyequal-slow/unstable st key h
                               ) ; end swisstable-locate-keyequal-slow/unstable
  ) ; end swisstable-stable-locate
) ; end define

(define (swisstable-locate-keyequal-slow/unstable st key h
        ) ; end swisstable-locate-keyequal-slow/unstable
  (if (fx= (swisstable-weakness-code st
           ) ; end swisstable-weakness-code
           0
      ) ; end fx=
      (if swisstable-wide-fixnum?
          (swisstable-scan-locate-keyequal st key h
          ) ; end swisstable-scan-locate-keyequal
          (swisstable-bytewise-locate-keyequal st key h
          ) ; end swisstable-bytewise-locate-keyequal
      ) ; end if
      (if swisstable-wide-fixnum?
          (swisstable-scan-locate-keyequal/cell st key h
          ) ; end swisstable-scan-locate-keyequal/cell
          (swisstable-bytewise-locate-keyequal/cell st key h
          ) ; end swisstable-bytewise-locate-keyequal/cell
      ) ; end if
  ) ; end if
) ; end define

(define (swisstable-locate-keyalw-slow st key h
        ) ; end swisstable-locate-keyalw-slow
  (swisstable-stable-locate st (swisstable-locate-keyalw-slow/unstable st key h
                               ) ; end swisstable-locate-keyalw-slow/unstable
  ) ; end swisstable-stable-locate
) ; end define

(define (swisstable-locate-keyalw-slow/unstable st key h
        ) ; end swisstable-locate-keyalw-slow/unstable
  (if (fx= (swisstable-weakness-code st
           ) ; end swisstable-weakness-code
           0
      ) ; end fx=
      (if swisstable-wide-fixnum?
          (swisstable-scan-locate-keyalw st key h
          ) ; end swisstable-scan-locate-keyalw
          (swisstable-bytewise-locate-keyalw st key h
          ) ; end swisstable-bytewise-locate-keyalw
      ) ; end if
      (if swisstable-wide-fixnum?
          (swisstable-scan-locate-keyalw/cell st key h
          ) ; end swisstable-scan-locate-keyalw/cell
          (swisstable-bytewise-locate-keyalw/cell st key h
          ) ; end swisstable-bytewise-locate-keyalw/cell
      ) ; end if
  ) ; end if
) ; end define

(define (swisstable-locate st key
        ) ; end swisstable-locate
  (let ([kind (swisstable-kind-code st
              ) ; end swisstable-kind-code
        ] ; end kind
       ) ; end let args
    (cond
      [(fx= kind 0)
       (swisstable-locate-eq-like st key (swisstable-eq-hash key
                                         ) ; end swisstable-eq-hash
       ) ; end swisstable-locate-eq-like
      ] ; end clause
      [(fx= kind 1)
       (let ([h (swisstable-eqv-hash key
                ) ; end swisstable-eqv-hash
             ] ; end h
            ) ; end let args
         (if (swisstable-eqv-immediate? key
             ) ; end swisstable-eqv-immediate?
             (swisstable-locate-eq-like st key h
             ) ; end swisstable-locate-eq-like
             (swisstable-locate-eqv-slow st key h
             ) ; end swisstable-locate-eqv-slow
         ) ; end if
       ) ; end let
      ] ; end clause
      [(fx= kind 2)
       (swisstable-locate-equal-slow st key (swisstable-equal-hash key
                                            ) ; end swisstable-equal-hash
       ) ; end swisstable-locate-equal-slow
      ] ; end clause
      [(fx= kind 3)
       (swisstable-locate-keyequal-slow st key (swisstable-keyequal-hash key
                                               ) ; end swisstable-keyequal-hash
       ) ; end swisstable-locate-keyequal-slow
      ] ; end clause
      [else
       (swisstable-locate-keyalw-slow st key (swisstable-keyalw-hash key
                                             ) ; end swisstable-keyalw-hash
       ) ; end swisstable-locate-keyalw-slow
      ] ; end else
    ) ; end cond
  ) ; end let
) ; end define

;; Value of the (known-full) slot i, or `default` when the entry died
;; between location and fetch (possible for ephemerons when user
;; comparison code allowed an interrupt-driven collection).
;; `slots` is one read of the field, checked to hold slot `i`.
(define (swisstable-slot-value/slots st slots i default
        ) ; end swisstable-slot-value/slots
  (if (fx= (swisstable-weakness-code st
           ) ; end swisstable-weakness-code
           0
      ) ; end fx=
      (#3%vector-ref slots
                     (fx+ (fxsll i 1
                          ) ; end fxsll
                          1
                     ) ; end fx+
      ) ; end vector-ref
      (let ([cell (#3%vector-ref slots
                                 (fxsll i 1
                                 ) ; end fxsll
                  ) ; end vector-ref
            ] ; end cell
           ) ; end let args
        (if (pair? cell
            ) ; end pair?
            (let ([v (cdr cell
                     ) ; end cdr
                  ] ; end v
                 ) ; end let args
              (if (bwp-object? v
                  ) ; end bwp-object?
                  default
                  v
              ) ; end if
            ) ; end let
            default
        ) ; end if
      ) ; end let
  ) ; end if
) ; end define

(define (swisstable-slot-value st i default
        ) ; end swisstable-slot-value
  (swisstable-slot-value/slots st
                               (swisstable-slots-for st i
                               ) ; end swisstable-slots-for
                               i default
  ) ; end swisstable-slot-value/slots
) ; end define

;; Insert a key known to be absent into fresh arrays (no tombstones,
;; no duplicate check); used by rehashing.  key-slot/val-slot are the
;; raw slot contents (cell + tlc for weak tables).  On wide
;; platforms the C probe finds the slot (always the odd/empty
;; encoding on a fresh table); narrow platforms scan bytewise.
(define (swisstable-insert-fresh! ctrl slots cap key-slot val-slot h
        ) ; end swisstable-insert-fresh!
  (define (place i
          ) ; end place
    (#3%bytevector-u8-set! ctrl i (fxand h #x7F
                                  ) ; end fxand
    ) ; end bytevector-u8-set!
    (#3%vector-set! slots (fxsll i 1
                          ) ; end fxsll
                    key-slot
    ) ; end vector-set!
    (#3%vector-set! slots (fx+ (fxsll i 1
                               ) ; end fxsll
                               1
                    ) ; end fx+
                    val-slot
    ) ; end vector-set!
  ) ; end define
  (if swisstable-wide-fixnum?
      ;; the new arrays are private, but the entries copied into them
      ;; come from arrays that another thread may be filling, so they
      ;; can run out of EMPTY bytes
      (let ([r (swisstable-c-find-slot ctrl cap h
               ) ; end swisstable-c-find-slot
            ] ; end r
           ) ; end let args
        (when (fx= r swisstable-corrupt-probe
              ) ; end fx=
          (swisstable-concurrent-modification
          ) ; end swisstable-concurrent-modification
        ) ; end when
        (place (fxsrl (fx- (fx- r
                           ) ; end fx-
                           3
                      ) ; end fx-
                      1
               ) ; end fxsrl
        ) ; end place
      ) ; end let
      (let* ([ngroups (fxsrl cap 4
                      ) ; end fxsrl
             ] ; end ngroups
             [gmask (fx- ngroups 1
                    ) ; end fx-
             ] ; end gmask
            ) ; end let* args
        (let loop ([g (fxand (fxsrl h 7
                             ) ; end fxsrl
                             gmask
                      ) ; end fxand
                   ] ; end g
                   [step 1
                   ] ; end step
                  ) ; end loop args
          (let ([base (fxsll g 4
                      ) ; end fxsll
                ] ; end base
               ) ; end let args
            (let scan ([j 0
                       ] ; end j
                      ) ; end scan args
              (cond
                [(fx= j swisstable-group-size
                 ) ; end fx=
                 (when (fx>= step ngroups
                       ) ; end fx>=
                   (swisstable-concurrent-modification
                   ) ; end swisstable-concurrent-modification
                 ) ; end when
                 (loop (fxand (fx+ g step
                              ) ; end fx+
                              gmask
                       ) ; end fxand
                       (fx+ step 1
                       ) ; end fx+
                 ) ; end loop
                ] ; end clause
                [(fx= (#3%bytevector-u8-ref ctrl (fx+ base j
                                             ) ; end fx+
                      ) ; end bytevector-u8-ref
                      swisstable-ctrl-empty
                 ) ; end fx=
                 (place (fx+ base j
                        ) ; end fx+
                 ) ; end place
                ] ; end clause
                [else (scan (fx+ j 1
                            ) ; end fx+
                      ) ; end scan
                ] ; end else
              ) ; end cond
            ) ; end let
          ) ; end let
        ) ; end let
      ) ; end let*
  ) ; end if
) ; end define

;; Rebuild: grow when at least half full, otherwise purge tombstones
;; at the same capacity.  A weak table is swept first, so that its dead
;; entries do not make it grow.  Entries that die later are dropped by
;; the copy (a rehash is a full sweep), and surviving cells are
;; preserved, so entry identity and GC registration carry over.  The old arrays
;; stay intact until the rebuild completes, so an escape from a user
;; hash procedure cannot corrupt the table.
;;
;; The hash procedure of an equal-based table is user code, and it can
;; change this table (insert, remove, clear).  A change made while
;; entries are being copied would be overwritten when the new arrays
;; are installed, so for those kinds all hash codes are computed first,
;; under the same stamp check that a locate uses, and the copy that
;; follows runs no user code.  When a hash procedure did change the
;; table, nothing is rebuilt and the result is #f: the table may no
;; longer need a rebuild, and the key being inserted may now be
;; present, so the caller has to start over from its locate.  The
;; result is #t when the table was rebuilt.  The eq and eqv hash
;; functions run no user code, so those kinds hash while copying.
;;
;; A plain equal table (kind 2) usually holds only keys whose
;; `equal-hash-code` runs no user code either (see
;; `swisstable-plain-hash-key?`), so it first tries to hash while
;; copying, too; the copy gives up at the first other key, having
;; changed nothing in the table, and the two steps above take over.
;; Kinds 3 and 4 always take the two steps: `key-equal-hash-code`
;; honors an equality-wrap redirection, which can run user code for any
;; key.
(define (swisstable-rehash! st
        ) ; end swisstable-rehash!
  ;; without a live count, `count` decides about growth, and it is
  ;; exact only after a sweep
  (unless (swisstable-dead st
          ) ; end swisstable-dead
    (swisstable-maybe-sweep! st
    ) ; end swisstable-maybe-sweep!
  ) ; end unless
  (let ([kind (swisstable-kind-code st
              ) ; end swisstable-kind-code
        ] ; end kind
       ) ; end let args
    (cond
      [(fx< kind 2
       ) ; end fx<
       (swisstable-rehash-copy! st #f #f
       ) ; end swisstable-rehash-copy!
      ] ; end clause
      [(and (fx= kind 2
            ) ; end fx=
            (swisstable-rehash-copy! st #f #t
            ) ; end swisstable-rehash-copy!
       ) ; end and
       #t
      ] ; end clause
      [else
       (let* ([s0 (swisstable-stamp st
                  ) ; end swisstable-stamp
              ] ; end s0
              [hashes (swisstable-rehash-hashes st s0
                      ) ; end swisstable-rehash-hashes
              ] ; end hashes
             ) ; end let* args
         (and hashes
              (swisstable-rehash-copy! st hashes #f
              ) ; end swisstable-rehash-copy!
         ) ; end and
       ) ; end let*
      ] ; end else
    ) ; end cond
  ) ; end let
) ; end define

;; Keys for which `equal-hash-code` runs no user code: each of these
;; types is hashed by `equal-hash-loop` or `number-hash` in
;; "hash-code.ss" with arithmetic and Chez Scheme primitives only (a
;; keyword through `eq-hash-code`).  Complex numbers and the container
;; types are left out, as is anything that could be a struct or an
;; impersonator.
(define-syntax swisstable-plain-hash-key?
  (syntax-rules (
                ) ; end literals
    [(_ key
     ) ; end pattern
     (or (fixnum? key
         ) ; end fixnum?
         (string? key
         ) ; end string?
         (symbol? key
         ) ; end symbol?
         (flonum? key
         ) ; end flonum?
         (char? key
         ) ; end char?
         (bytevector? key
         ) ; end bytevector?
         (bignum? key
         ) ; end bignum?
         (ratnum? key
         ) ; end ratnum?
         (boolean? key
         ) ; end boolean?
         (null? key
         ) ; end null?
         (keyword? key
         ) ; end keyword?
     ) ; end or
    ] ; end clause
  ) ; end syntax-rules
) ; end define-syntax

;; The hash code for the key of slot `i` during the copy of a rebuild,
;; or #f when the copy has to give up: only plain keys are allowed and
;; this one is not.  For a fixnum and for a string, the plain keys that
;; matter most, the code is computed by the function that
;; `equal-hash-loop` in "hash-code.ss" uses for the type, which gives
;; the result of `equal-hash-code` without its dispatch; the two have
;; to stay in step.
(define-syntax swisstable-rehash-key-hash
  (syntax-rules (
                ) ; end literals
    [(_ st hashes plain-only? i key
     ) ; end pattern
     (cond
       [hashes (#3%fxvector-ref hashes i
               ) ; end fxvector-ref
       ] ; end clause
       [(not plain-only?
        ) ; end not
        (swisstable-hash-for st key
        ) ; end swisstable-hash-for
       ] ; end clause
       [(fixnum? key
        ) ; end fixnum?
        (swisstable-mix (number-hash key
                        ) ; end number-hash
        ) ; end swisstable-mix
       ] ; end clause
       [(string? key
        ) ; end string?
        (swisstable-mix (string-hash key
                        ) ; end string-hash
        ) ; end swisstable-mix
       ] ; end clause
       [(swisstable-plain-hash-key? key
        ) ; end swisstable-plain-hash-key?
        (swisstable-equal-hash key
        ) ; end swisstable-equal-hash
       ] ; end clause
       [else #f
       ] ; end else
     ) ; end cond
    ] ; end clause
  ) ; end syntax-rules
) ; end define-syntax

;; Hash codes of the live entries, indexed by slot, or #f as soon as a
;; hash procedure has changed the layout (the stamp is no longer `s0`).
;; The arrays read here are the ones current at entry; they stay valid
;; objects even when a hash procedure replaces them.
(define (swisstable-rehash-hashes st s0
        ) ; end swisstable-rehash-hashes
  (let* ([ctrl (swisstable-ctrl st
               ) ; end swisstable-ctrl
         ] ; end ctrl
         [slots (swisstable-slots st
                ) ; end swisstable-slots
         ] ; end slots
         [cap (swisstable-checked-capacity ctrl slots
              ) ; end swisstable-checked-capacity
         ] ; end cap
         [weakness (swisstable-weakness-code st
                   ) ; end swisstable-weakness-code
         ] ; end weakness
         [hashes (make-fxvector cap 0
                 ) ; end make-fxvector
         ] ; end hashes
        ) ; end let* args
    (let loop ([i 0
               ] ; end i
              ) ; end loop args
      (cond
        [(fx= i cap
         ) ; end fx=
         hashes
        ] ; end clause
        [(fx>= (#3%bytevector-u8-ref ctrl i
               ) ; end bytevector-u8-ref
               #x80
         ) ; end fx>=
         (loop (fx+ i 1
               ) ; end fx+
         ) ; end loop
        ] ; end clause
        [else
         (let ([content (#3%vector-ref slots (fxsll i 1
                                             ) ; end fxsll
                        ) ; end vector-ref
               ] ; end content
              ) ; end let args
           (cond
             [(fx= weakness 0
              ) ; end fx=
              (#3%fxvector-set! hashes i (swisstable-hash-for st content
                                         ) ; end swisstable-hash-for
              ) ; end fxvector-set!
             ] ; end clause
             [else
              (let ([key (swisstable-cell-key content
                         ) ; end swisstable-cell-key
                    ] ; end key
                   ) ; end let args
                (unless (bwp-object? key
                        ) ; end bwp-object?
                  (#3%fxvector-set! hashes i (swisstable-hash-for st key
                                             ) ; end swisstable-hash-for
                  ) ; end fxvector-set!
                ) ; end unless
              ) ; end let
             ] ; end else
           ) ; end cond
           (and (fx= s0 (swisstable-stamp st
                        ) ; end swisstable-stamp
                ) ; end fx=
                (loop (fx+ i 1
                      ) ; end fx+
                ) ; end loop
           ) ; end and
         ) ; end let
        ] ; end else
      ) ; end cond
    ) ; end let
  ) ; end let*
) ; end define

;; The copy of a rebuild.  `hashes` is the result of
;; `swisstable-rehash-hashes` for the current layout, or #f to hash
;; while copying: every key when `plain-only?` is #f (a kind whose hash
;; function runs no user code), and otherwise only as long as the keys
;; are plain ones.  The result is #t when the table was rebuilt and #f
;; when the copy gave up.  The table is not changed in any way, the
;; stamp and the count included, before the new arrays are complete, so
;; giving up leaves no trace; that holds for a weak table, too, where a
;; collection during the copy only clears cells that the old arrays
;; still hold.
(define (swisstable-rehash-copy! st hashes plain-only?
        ) ; end swisstable-rehash-copy!
  (let* ([epoch (swisstable-count-epoch st
                ) ; end swisstable-count-epoch
                ;; read first: the copy repairs the live count like a
                ;; sweep and, without a live count, a collection
                ;; during the copy makes a sweep due
         ] ; end epoch
         [old-ctrl (swisstable-ctrl st
                   ) ; end swisstable-ctrl
         ] ; end old-ctrl
         [old-slots (swisstable-slots st
                    ) ; end swisstable-slots
         ] ; end old-slots
         [old-cap (swisstable-checked-capacity old-ctrl old-slots
                  ) ; end swisstable-checked-capacity
         ] ; end old-cap
         [weakness (swisstable-weakness-code st
                   ) ; end swisstable-weakness-code
         ] ; end weakness
         ;; the live count, which a collection keeps current, decides
         ;; about growth, so a table full of dead entries is rebuilt in
         ;; place without a sweep first
         [count (swisstable-live-count st
                ) ; end swisstable-live-count
         ] ; end count
         [new-cap (if (fx>= (fxsll count 1
                            ) ; end fxsll
                            old-cap
                      ) ; end fx>=
                      (fxsll old-cap 1
                      ) ; end fxsll
                      old-cap
                  ) ; end if
         ] ; end new-cap
        ) ; end let* args
    ;; `hashes` was computed from the arrays current then; another
    ;; thread may have installed other arrays since, and the copy
    ;; indexes `hashes` by slot without checks
    (when (and hashes
               (not (fx= (#3%fxvector-length hashes
                         ) ; end fxvector-length
                         old-cap
                    ) ; end fx=
               ) ; end not
          ) ; end and
      (swisstable-concurrent-modification
      ) ; end swisstable-concurrent-modification
    ) ; end when
    (when (fx> new-cap swisstable-max-capacity
          ) ; end fx>
      (raise-arguments-error 'swisstable "table is too large to grow"
                             "count" count
      ) ; end raise-arguments-error
    ) ; end when
    (let ([new-ctrl (swisstable-make-ctrl new-cap
                    ) ; end swisstable-make-ctrl
          ] ; end new-ctrl
          [new-slots (swisstable-make-slots new-cap
                     ) ; end swisstable-make-slots
          ] ; end new-slots
         ) ; end let args
      ;; `dropped` is the number of dead entries the loop leaves
      ;; behind; each of them is counted in the dead box by then (see
      ;; `swisstable-note-dead!`), and the commit takes all of them
      ;; out of the box in one step, together with the new `count`.
      ;; Giving up does neither, which is why the loop must not touch
      ;; the box itself.
      (let ([dropped 0
            ] ; end dropped
           ) ; end let args
      ;; the number of entries copied, or #f for giving up
      (let ([live
             (let loop ([i 0
                        ] ; end i
                        [live 0
                        ] ; end live
                       ) ; end loop args
               (cond
                 [(fx= i old-cap
                  ) ; end fx=
                  live
                 ] ; end clause
                 [(fx>= (#3%bytevector-u8-ref old-ctrl i
                        ) ; end bytevector-u8-ref
                        #x80
                  ) ; end fx>=
                  (loop (fx+ i 1
                        ) ; end fx+
                        live
                  ) ; end loop
                 ] ; end clause
                 [(fx= weakness 0
                  ) ; end fx=
                  (let* ([key (#3%vector-ref old-slots (fxsll i 1
                                                       ) ; end fxsll
                              ) ; end vector-ref
                         ] ; end key
                         [h (swisstable-rehash-key-hash st hashes plain-only? i key
                            ) ; end swisstable-rehash-key-hash
                         ] ; end h
                        ) ; end let* args
                    (and h
                         (begin
                           (swisstable-insert-fresh! new-ctrl
                                                     new-slots
                                                     new-cap
                                                     key
                                                     (#3%vector-ref old-slots (fx+ (fxsll i 1
                                                                                   ) ; end fxsll
                                                                                   1
                                                                              ) ; end fx+
                                                     ) ; end vector-ref
                                                     h
                           ) ; end swisstable-insert-fresh!
                           (loop (fx+ i 1
                                 ) ; end fx+
                                 (fx+ live 1
                                 ) ; end fx+
                           ) ; end loop
                         ) ; end begin
                    ) ; end and
                  ) ; end let*
                 ] ; end clause
                 [else
                  (let* ([cell (#3%vector-ref old-slots (fxsll i 1
                                                        ) ; end fxsll
                               ) ; end vector-ref
                         ] ; end cell
                         [key (swisstable-cell-key cell
                              ) ; end swisstable-cell-key
                         ] ; end key
                        ) ; end let* args
                    (if (bwp-object? key
                        ) ; end bwp-object?
                        (begin
                          ;; dropped; this is not a change that giving
                          ;; up would have to undo: the entry is dead
                          ;; in the old arrays, too, and counting it
                          ;; dead is what the collector would have
                          ;; done anyway
                          (swisstable-note-dead! old-slots i
                          ) ; end swisstable-note-dead!
                          (set! dropped (fx+ dropped 1
                                        ) ; end fx+
                          ) ; end set!
                          (loop (fx+ i 1
                                ) ; end fx+
                                live
                          ) ; end loop
                        ) ; end begin
                        (let ([h (swisstable-rehash-key-hash st hashes plain-only? i key
                                 ) ; end swisstable-rehash-key-hash
                              ] ; end h
                             ) ; end let args
                          (and h
                               (begin
                                 (swisstable-insert-fresh! new-ctrl
                                                           new-slots
                                                           new-cap
                                                           cell
                                                           ;; the tlc, if any
                                                           (#3%vector-ref old-slots
                                                                          (fx+ (fxsll i 1
                                                                               ) ; end fxsll
                                                                               1
                                                                          ) ; end fx+
                                                           ) ; end vector-ref
                                                           h
                                 ) ; end swisstable-insert-fresh!
                                 (loop (fx+ i 1
                                       ) ; end fx+
                                       (fx+ live 1
                                       ) ; end fx+
                                 ) ; end loop
                               ) ; end begin
                          ) ; end and
                        ) ; end let
                    ) ; end if
                  ) ; end let*
                 ] ; end else
               ) ; end cond
             ) ; end let
            ] ; end live
           ) ; end let args
        (and live
             (swisstable-commit
               (swisstable-bump! st
               ) ; end swisstable-bump!
               (swisstable-count-set! st live
               ) ; end swisstable-count-set!
               (let ([b (swisstable-dead st
                        ) ; end swisstable-dead
                     ] ; end b
                    ) ; end let args
                 (when (and b
                            (fx> dropped 0
                            ) ; end fx>
                       ) ; end and
                   (#3%set-box! b (#3%fx- (#3%unbox b
                                          ) ; end unbox
                                          dropped
                                  ) ; end fx-
                   ) ; end set-box!
                 ) ; end when
               ) ; end let
               (swisstable-ctrl-set! st new-ctrl
               ) ; end swisstable-ctrl-set!
               (swisstable-slots-set! st new-slots
               ) ; end swisstable-slots-set!
               (swisstable-capacity-set! st new-cap
               ) ; end swisstable-capacity-set!
               (swisstable-deleted-set! st 0
               ) ; end swisstable-deleted-set!
               (swisstable-swept-epoch-set! st epoch
               ) ; end swisstable-swept-epoch-set!
               (swisstable-cleared-epoch-set! st swisstable-gc-epoch
               ) ; end swisstable-cleared-epoch-set!
               #t
             ) ; end swisstable-commit
        ) ; end and
      ) ; end let
      ) ; end let
    ) ; end let
  ) ; end let*
) ; end define

;; Clear one full slot: EMPTY-revert when the group still has an
;; EMPTY byte (see the invariant argument at remove!), otherwise a
;; tombstone.  Updates `deleted` and the live count, but not `count`.
(define (swisstable-clear-slot! st ctrl slots i
        ) ; end swisstable-clear-slot!
  (swisstable-bump! st
  ) ; end swisstable-bump!
  (when (swisstable-dead st
        ) ; end swisstable-dead
    (swisstable-retire! slots i
    ) ; end swisstable-retire!
  ) ; end when
  (let ([base (fxand i (fxnot 15
                       ) ; end fxnot
              ) ; end fxand
        ] ; end base
       ) ; end let args
    (let scan ([j 0
               ] ; end j
              ) ; end scan args
      (cond
        [(fx= j swisstable-group-size
         ) ; end fx=
         (bytevector-u8-set! ctrl i swisstable-ctrl-deleted
         ) ; end bytevector-u8-set!
         (swisstable-deleted-set! st (fx+ (swisstable-deleted st
                                          ) ; end swisstable-deleted
                                          1
                                     ) ; end fx+
         ) ; end swisstable-deleted-set!
        ] ; end clause
        [(fx= (#3%bytevector-u8-ref ctrl (fx+ base j
                                     ) ; end fx+
              ) ; end bytevector-u8-ref
              swisstable-ctrl-empty
         ) ; end fx=
         (bytevector-u8-set! ctrl i swisstable-ctrl-empty
         ) ; end bytevector-u8-set!
        ] ; end clause
        [else (scan (fx+ j 1
                    ) ; end fx+
              ) ; end scan
        ] ; end else
      ) ; end cond
    ) ; end let
  ) ; end let
  (vector-set! slots (fxsll i 1
                     ) ; end fxsll
               swisstable-hole
  ) ; end vector-set!
  (vector-set! slots (fx+ (fxsll i 1
                          ) ; end fxsll
                          1
               ) ; end fx+
               swisstable-hole
  ) ; end vector-set!
) ; end define

;; Full sweep of a weak/ephemeron table: drop entries whose keys the
;; GC has cleared, and recompute `count`.  The dead count is not
;; recomputed: dropping an entry retires it (`swisstable-retire!`),
;; which is all the repair that the count can need, and a collection
;; during the sweep updates the count itself.  `count` is written only
;; at the end, so during the loop `count` minus the box is too high by
;; the number of entries dropped so far; the loop neither allocates
;; nor calls user code and thread swaps are deferred, so nothing in
;; this place can read it then.  Only a miscounting
;; collection during the sweep can leave the count too high for
;; entries that were already examined, so `swept-epoch` is the
;; miscount epoch read before the first entry is examined, and the
;; next count then sweeps again; `cleared-epoch` is the GC epoch read
;; at the end.  Thread swaps are
;; deferred during the sweep: the loop neither allocates nor calls user
;; code, so then only another OS thread (a place, a parallel thread, a
;; future) can start a collection in the middle.
(define (swisstable-sweep! st
        ) ; end swisstable-sweep!
  (let ([epoch (swisstable-count-epoch st
               ) ; end swisstable-count-epoch
        ] ; end epoch
       ) ; end let args
    (unless (if (current-in-engine-uninterrupted
                ) ; end current-in-engine-uninterrupted
                (swisstable-sweep-slots! st epoch
                ) ; end swisstable-sweep-slots!
                (begin
                  (start-engine-uninterrupted 'swisstable-sweep
                  ) ; end start-engine-uninterrupted
                  (let ([ok? (swisstable-sweep-slots! st epoch
                             ) ; end swisstable-sweep-slots!
                        ] ; end ok?
                       ) ; end let args
                    (end-engine-uninterrupted 'swisstable-sweep
                    ) ; end end-engine-uninterrupted
                    ok?
                  ) ; end let
                ) ; end begin
            ) ; end if
      (swisstable-concurrent-modification
      ) ; end swisstable-concurrent-modification
    ) ; end unless
  ) ; end let
) ; end define

;; The loop of `swisstable-sweep!`; returns #f instead of raising when
;; the arrays do not match, since thread swaps can be deferred.
(define (swisstable-sweep-slots! st epoch
        ) ; end swisstable-sweep-slots!
  ;; a sweep changes the layout only by clearing slots, which bumps the
  ;; stamp; one that clears nothing must not, or a comparison that reads
  ;; a weak table (whose reads sweep it) would make its lookup repeat
  (let* ([ctrl (swisstable-ctrl st
               ) ; end swisstable-ctrl
         ] ; end ctrl
         [slots (swisstable-slots st
                ) ; end swisstable-slots
         ] ; end slots
         [cap (#3%bytevector-length ctrl
              ) ; end bytevector-length
         ] ; end cap
        ) ; end let* args
    ;; the check of `swisstable-checked-capacity`
    (and (fx= (#3%vector-length slots
              ) ; end vector-length
              (fxsll cap 1
              ) ; end fxsll
         ) ; end fx=
         (let loop ([i 0
                    ] ; end i
                    [live 0
                    ] ; end live
                   ) ; end loop args
           (cond
             [(fx= i cap
              ) ; end fx=
              (swisstable-count-set! st live
              ) ; end swisstable-count-set!
              (swisstable-swept-epoch-set! st epoch
              ) ; end swisstable-swept-epoch-set!
              (swisstable-cleared-epoch-set! st swisstable-gc-epoch
              ) ; end swisstable-cleared-epoch-set!
              #t
             ] ; end clause
             [(fx>= (#3%bytevector-u8-ref ctrl i
                    ) ; end bytevector-u8-ref
                    #x80
              ) ; end fx>=
              (loop (fx+ i 1
                    ) ; end fx+
                    live
              ) ; end loop
             ] ; end clause
             [(swisstable-cell-dead? (#3%vector-ref slots (fxsll i 1
                                                          ) ; end fxsll
                                     ) ; end vector-ref
              ) ; end swisstable-cell-dead?
              (swisstable-clear-slot! st ctrl slots i
              ) ; end swisstable-clear-slot!
              (loop (fx+ i 1
                    ) ; end fx+
                    live
              ) ; end loop
             ] ; end clause
             [else (loop (fx+ i 1
                         ) ; end fx+
                         (fx+ live 1
                         ) ; end fx+
                   ) ; end loop
             ] ; end else
           ) ; end cond
         ) ; end let
    ) ; end and
  ) ; end let*
) ; end define

(define (swisstable-maybe-sweep! st
        ) ; end swisstable-maybe-sweep!
  (let ([w (swisstable-weakness-code st
           ) ; end swisstable-weakness-code
        ] ; end w
       ) ; end let args
    ;; strong-cell tables (code 3) hold their keys strongly, so
    ;; nothing ever dies and no sweep is needed
    (when (and (or (fx= w 1
                   ) ; end fx=
                   (fx= w 2
                   ) ; end fx=
               ) ; end or
               (not (fx= (swisstable-swept-epoch st
                         ) ; end swisstable-swept-epoch
                         (swisstable-count-epoch st
                         ) ; end swisstable-count-epoch
                    ) ; end fx=
               ) ; end not
          ) ; end and
      (swisstable-sweep! st
      ) ; end swisstable-sweep!
    ) ; end when
  ) ; end let
) ; end define

;; What an operation that reports the count does first: the sweep
;; that an exact count needs, if any, and the one that releases dead
;; entries, as for `set!`.
(define (swisstable-sweep-for-count! st
        ) ; end swisstable-sweep-for-count!
  (swisstable-maybe-sweep! st
  ) ; end swisstable-maybe-sweep!
  (swisstable-sweep-after-gc! st
  ) ; end swisstable-sweep-after-gc!
) ; end define

;; With a live count: the operations that report the count (`count`,
;; `stats`, `empty?`) read it, and the collector keeps it current, so
;; the answer needs no sweep and does not depend on a sweep finishing
;; before the next collection.  For an exact answer they sweep
;; (`swisstable-maybe-sweep!`) only after a collection that
;; miscounts, which happens only for region-local collections; a
;; rehash never sweeps first.  Other operations work without a sweep,
;; too: dead entries are skipped by comparison and by iteration.  A
;; sweep releases the slots of dead entries and the values that dead
;; entries of a weak table retain, though, so every operation that
;; reports the count, `set!`, `remove!`, and `iterate-first` sweep
;; when a collection has happened since the last sweep ended and the
;; table has a dead entry: when the dead box is not 0.
;; A collection during a sweep (started by another OS thread) does
;; not make the next of these operations sweep again; otherwise, with
;; frequent collections, each of them would sweep a large table.  An
;; entry that it reclaimed behind the sweep goes away after the next
;; collection.
;;
;; Without a live count (`collector-count?` as #f): the operations
;; that report the count and a rehash, whose growth depends on the
;; count, sweep when a collection has happened since the last sweep
;; began (`swisstable-maybe-sweep!`); `set!`, `remove!`, and
;; `iterate-first` sweep when one has happened since the last sweep
;; ended.  A collection during a sweep thus makes the next count
;; sweep again, but not the next of the other operations.
(define (swisstable-sweep-after-gc! st
        ) ; end swisstable-sweep-after-gc!
  (let ([w (swisstable-weakness-code st
           ) ; end swisstable-weakness-code
        ] ; end w
       ) ; end let args
    (when (and (or (fx= w 1
                   ) ; end fx=
                   (fx= w 2
                   ) ; end fx=
               ) ; end or
               (not (fx= (swisstable-cleared-epoch st
                         ) ; end swisstable-cleared-epoch
                         swisstable-gc-epoch
                    ) ; end fx=
               ) ; end not
          ) ; end and
      (let ([epoch swisstable-gc-epoch ; read before the counts
            ] ; end epoch
           ) ; end let args
        (if (let ([b (swisstable-dead st
                     ) ; end swisstable-dead
                  ] ; end b
                 ) ; end let args
              (and b
                   (fx= (#3%unbox b
                        ) ; end unbox
                        0
                   ) ; end fx=
                   (fx= (swisstable-swept-epoch st
                        ) ; end swisstable-swept-epoch
                        swisstable-miscount-epoch
                   ) ; end fx=
              ) ; end and
            ) ; end let
            ;; every full slot is a live entry: nothing to release
            (swisstable-cleared-epoch-set! st epoch
            ) ; end swisstable-cleared-epoch-set!
            (swisstable-sweep! st
            ) ; end swisstable-sweep!
        ) ; end if
      ) ; end let
    ) ; end when
  ) ; end let
) ; end define

;; Place a key known to be absent: one C probe finds a reusable
;; tombstone or the target empty slot (see prim5.c for the return
;; encoding); the load-factor check runs before an empty slot is
;; consumed.  The result is #t when the key was placed, or #f when a
;; rebuild was needed and a hash procedure changed the table instead
;; (see `swisstable-rehash!`): the key may then be present, so the
;; caller must locate it again.
(define (swisstable-insert-absent! st key val h
        ) ; end swisstable-insert-absent!
  (let retry (
             ) ; end retry args
    (let* ([ctrl (swisstable-ctrl st
                 ) ; end swisstable-ctrl
           ] ; end ctrl
           [slots (swisstable-slots st
                  ) ; end swisstable-slots
           ] ; end slots
           [cap (swisstable-checked-capacity ctrl slots
                ) ; end swisstable-checked-capacity
           ] ; end cap
           [r (if swisstable-wide-fixnum?
                  (swisstable-check-probe (swisstable-c-find-slot ctrl cap h
                                          ) ; end swisstable-c-find-slot
                  ) ; end swisstable-check-probe
                  (swisstable-narrow-find-slot ctrl cap h
                  ) ; end swisstable-narrow-find-slot
              ) ; end if
           ] ; end r
          ) ; end let* args
      (define (place! i reuse-tomb?
              ) ; end place!
        (let ([weakness (swisstable-weakness-code st
                        ) ; end swisstable-weakness-code
              ] ; end weakness
             ) ; end let args
         (swisstable-commit
          (swisstable-bump! st
          ) ; end swisstable-bump!
          (#3%bytevector-u8-set! ctrl i (fxand h #x7F
                                        ) ; end fxand
          ) ; end bytevector-u8-set!
          (if (fx= weakness 0
              ) ; end fx=
              (begin
                (#3%vector-set! slots (fxsll i 1
                                      ) ; end fxsll
                                key
                ) ; end vector-set!
                (#3%vector-set! slots (fx+ (fxsll i 1
                                           ) ; end fxsll
                                           1
                                ) ; end fx+
                                val
                ) ; end vector-set!
              ) ; end begin
              (swisstable-place-cell! st slots i weakness key val
              ) ; end swisstable-place-cell!
          ) ; end if
          (swisstable-count-set! st (fx+ (swisstable-count st
                                         ) ; end swisstable-count
                                         1
                                    ) ; end fx+
          ) ; end swisstable-count-set!
          (when reuse-tomb?
            (swisstable-deleted-set! st (fx- (swisstable-deleted st
                                             ) ; end swisstable-deleted
                                             1
                                        ) ; end fx-
            ) ; end swisstable-deleted-set!
          ) ; end when
         ) ; end swisstable-commit
        ) ; end let
      ) ; end define
      (cond
        [(fxodd? r
         ) ; end fxodd?
         (if (fx> (fx+ (swisstable-count st
                       ) ; end swisstable-count
                       (swisstable-deleted st
                       ) ; end swisstable-deleted
                       1
                  ) ; end fx+
                  (swisstable-max-load cap
                  ) ; end swisstable-max-load
             ) ; end fx>
             (and (swisstable-rehash! st
                  ) ; end swisstable-rehash!
                  (retry
                  ) ; end retry
             ) ; end and
             (begin
               (place! (fxsrl (fx- (fx- r
                                   ) ; end fx-
                                   3
                              ) ; end fx-
                              1
                       ) ; end fxsrl
                       #f
               ) ; end place!
               #t
             ) ; end begin
         ) ; end if
        ] ; end clause
        [else
         (place! (fxsrl (fx- (fx- r
                             ) ; end fx-
                             2
                        ) ; end fx-
                        1
                 ) ; end fxsrl
                 #t
         ) ; end place!
         #t
        ] ; end else
      ) ; end cond
    ) ; end let*
  ) ; end let
) ; end define

;; Narrow-platform substitute for the C find-slot probe's negative
;; encoding: first tombstone in probe order, else the first empty
;; byte of the terminating group.
(define (swisstable-narrow-find-slot ctrl cap h
        ) ; end swisstable-narrow-find-slot
  (let ([gmask (fx- (fxsrl cap 4
                    ) ; end fxsrl
                    1
               ) ; end fx-
        ] ; end gmask
       ) ; end let args
    (let loop ([g (fxand (fxsrl h 7
                         ) ; end fxsrl
                         gmask
                  ) ; end fxand
               ] ; end g
               [step 1
               ] ; end step
               [tomb -1
               ] ; end tomb
              ) ; end loop args
      (let ([base (fxsll g 4
                  ) ; end fxsll
            ] ; end base
           ) ; end let args
        (let scan ([j 0] [tomb tomb] [empty-i -1
                                     ] ; end empty-i
                  ) ; end scan args
          (cond
            [(fx= j swisstable-group-size
             ) ; end fx=
             (cond
               [(fx>= empty-i 0
                ) ; end fx>=
                (if (fx>= tomb 0
                    ) ; end fx>=
                    (fx- -2 (fxsll tomb 1
                            ) ; end fxsll
                    ) ; end fx-
                    (fx- -3 (fxsll empty-i 1
                            ) ; end fxsll
                    ) ; end fx-
                ) ; end if
               ] ; end clause
               [(fx>= step (fxsrl cap 4
                           ) ; end fxsrl
                ) ; end fx>=
                (swisstable-concurrent-modification
                ) ; end swisstable-concurrent-modification
               ] ; end clause
               [else (loop (fxand (fx+ g step
                                  ) ; end fx+
                                  gmask
                           ) ; end fxand
                           (fx+ step 1
                           ) ; end fx+
                           tomb
                     ) ; end loop
               ] ; end else
             ) ; end cond
            ] ; end clause
            [else
             (let ([b (#3%bytevector-u8-ref ctrl (fx+ base j
                                            ) ; end fx+
                      ) ; end bytevector-u8-ref
                   ] ; end b
                  ) ; end let args
               (cond
                 [(and (fx= b swisstable-ctrl-deleted
                       ) ; end fx=
                       (fx< tomb 0
                       ) ; end fx<
                  ) ; end and
                  (scan (fx+ j 1
                        ) ; end fx+
                        (fx+ base j
                        ) ; end fx+
                        empty-i
                  ) ; end scan
                 ] ; end clause
                 [(and (fx= b swisstable-ctrl-empty
                       ) ; end fx=
                       (fx< empty-i 0
                       ) ; end fx<
                  ) ; end and
                  (scan (fx+ j 1
                        ) ; end fx+
                        tomb
                        (fx+ base j
                        ) ; end fx+
                  ) ; end scan
                 ] ; end clause
                 [else (scan (fx+ j 1
                             ) ; end fx+
                             tomb
                             empty-i
                       ) ; end scan
                 ] ; end else
               ) ; end cond
             ) ; end let
            ] ; end else
          ) ; end cond
        ) ; end let
      ) ; end let
    ) ; end let
  ) ; end let
) ; end define

;; Overwrite the value of the existing entry at slot i.
(define (swisstable-overwrite! st i val
        ) ; end swisstable-overwrite!
  (if (fx= (swisstable-weakness-code st
           ) ; end swisstable-weakness-code
           0
      ) ; end fx=
      (#3%vector-set! (swisstable-slots-for st i
                      ) ; end swisstable-slots-for
                      (fx+ (fxsll i 1
                           ) ; end fxsll
                           1
                      ) ; end fx+
                      val
      ) ; end vector-set!
      (let ([cell (#3%vector-ref (swisstable-slots-for st i
                                 ) ; end swisstable-slots-for
                                 (fxsll i 1
                                 ) ; end fxsll
                  ) ; end vector-ref
            ] ; end cell
           ) ; end let args
        ;; `i` comes from a locate whose layout was checked; a slot
        ;; that is not an entry means that another thread changed the
        ;; layout since, and the unchecked `set-cdr!` would write into
        ;; another object
        (unless (pair? cell
                ) ; end pair?
          (swisstable-concurrent-modification
          ) ; end swisstable-concurrent-modification
        ) ; end unless
        (set-cdr! cell val
        ) ; end set-cdr!
      ) ; end let
  ) ; end if
) ; end define

;; Insert via the kernel C eq probes: one C call finds the existing
;; slot, a reusable tombstone, or the target empty slot.
(define (swisstable-eq-like-set! st key val h
        ) ; end swisstable-eq-like-set!
  (let retry (
             ) ; end retry args
    (let* ([ctrl (swisstable-ctrl st
                 ) ; end swisstable-ctrl
           ] ; end ctrl
           [slots (swisstable-slots st
                  ) ; end swisstable-slots
           ] ; end slots
           [cap (swisstable-checked-capacity ctrl slots
                ) ; end swisstable-checked-capacity
           ] ; end cap
           [weakness (swisstable-weakness-code st
                     ) ; end swisstable-weakness-code
           ] ; end weakness
           [r (swisstable-check-probe
               (if (fx= weakness 0
                   ) ; end fx=
                   (swisstable-c-probe-eq ctrl slots key h cap
                   ) ; end swisstable-c-probe-eq
                   (swisstable-c-probe-eq-ind ctrl slots key h cap
                   ) ; end swisstable-c-probe-eq-ind
               ) ; end if
              ) ; end swisstable-check-probe
           ] ; end r
          ) ; end let* args
      (define (place! i reuse-tomb?
              ) ; end place!
       (swisstable-commit
        (swisstable-bump! st
        ) ; end swisstable-bump!
        (#3%bytevector-u8-set! ctrl i (fxand h #x7F
                                      ) ; end fxand
        ) ; end bytevector-u8-set!
        (if (fx= weakness 0
            ) ; end fx=
            (begin
              (#3%vector-set! slots (fxsll i 1
                                    ) ; end fxsll
                              key
              ) ; end vector-set!
              (#3%vector-set! slots (fx+ (fxsll i 1
                                         ) ; end fxsll
                                         1
                              ) ; end fx+
                              val
              ) ; end vector-set!
            ) ; end begin
            (swisstable-place-cell! st slots i weakness key val
            ) ; end swisstable-place-cell!
        ) ; end if
        (swisstable-count-set! st (fx+ (swisstable-count st
                                       ) ; end swisstable-count
                                       1
                                  ) ; end fx+
        ) ; end swisstable-count-set!
        (when reuse-tomb?
          (swisstable-deleted-set! st (fx- (swisstable-deleted st
                                           ) ; end swisstable-deleted
                                           1
                                      ) ; end fx-
          ) ; end swisstable-deleted-set!
        ) ; end when
       ) ; end swisstable-commit
      ) ; end define
      (cond
        [(fx>= r 0
         ) ; end fx>=
         (swisstable-overwrite! st r val
         ) ; end swisstable-overwrite!
         r
        ] ; end clause
        [(fxodd? r
         ) ; end fxodd?
         (if (fx> (fx+ (swisstable-count st
                       ) ; end swisstable-count
                       (swisstable-deleted st
                       ) ; end swisstable-deleted
                       1
                  ) ; end fx+
                  (swisstable-max-load cap
                  ) ; end swisstable-max-load
             ) ; end fx>
             (begin
               ;; the result is always #t here: this path serves the
               ;; eq and eqv kinds, whose rebuild runs no user code;
               ;; the retry probes the new arrays for the key again
               (swisstable-rehash! st
               ) ; end swisstable-rehash!
               (retry
               ) ; end retry
             ) ; end begin
             (begin
               (place! (fxsrl (fx- (fx- r
                                   ) ; end fx-
                                   3
                              ) ; end fx-
                              1
                       ) ; end fxsrl
                       #f
               ) ; end place!
               -1
             ) ; end begin
         ) ; end if
        ] ; end clause
        [else
         (place! (fxsrl (fx- (fx- r
                             ) ; end fx-
                             2
                        ) ; end fx-
                        1
                 ) ; end fxsrl
                 #t
         ) ; end place!
         -1
        ] ; end else
      ) ; end cond
    ) ; end let*
  ) ; end let
) ; end define

;; Insert for equal tables and non-immediate eqv keys: the locate
;; step (with user-level comparisons) establishes presence/absence,
;; then absent keys are placed without further comparisons.  When the
;; placement needed a rebuild and a hash procedure changed the table,
;; absence is no longer established, so the locate runs again; as with
;; a locate, a hash procedure that changes the table every time loops.
(define-syntax swisstable-compare-set!
  (syntax-rules (
                ) ; end literals
    [(_ st key val h locate
     ) ; end pattern
     (let retry (
                ) ; end retry args
       (let ([i (locate st key h
                ) ; end locate
             ] ; end i
            ) ; end let args
         (cond
           [(fx>= i 0
            ) ; end fx>=
            (swisstable-overwrite! st i val
            ) ; end swisstable-overwrite!
            i
           ] ; end clause
           [(swisstable-insert-absent! st key val h
            ) ; end swisstable-insert-absent!
            -1
           ] ; end clause
           [else (retry
                 ) ; end retry
           ] ; end else
         ) ; end cond
       ) ; end let
     ) ; end let
    ] ; end clause
  ) ; end syntax-rules
) ; end define-syntax

(define (swisstable-do-set! st key val
        ) ; end swisstable-do-set!
  (let ([kind (swisstable-kind-code st
              ) ; end swisstable-kind-code
        ] ; end kind
       ) ; end let args
    (cond
      [(fx= kind 0)
       (swisstable-eq-like-set! st key val (swisstable-eq-hash key
                                           ) ; end swisstable-eq-hash
       ) ; end swisstable-eq-like-set!
      ] ; end clause
      [(fx= kind 1)
       (let ([h (swisstable-eqv-hash key
                ) ; end swisstable-eqv-hash
             ] ; end h
            ) ; end let args
         (if (swisstable-eqv-immediate? key
             ) ; end swisstable-eqv-immediate?
             (swisstable-eq-like-set! st key val h
             ) ; end swisstable-eq-like-set!
             (swisstable-compare-set! st key val h swisstable-locate-eqv-slow
             ) ; end swisstable-compare-set!
         ) ; end if
       ) ; end let
      ] ; end clause
      [(fx= kind 2)
       (let ([h (swisstable-equal-hash key
                ) ; end swisstable-equal-hash
             ] ; end h
            ) ; end let args
         (swisstable-compare-set! st key val h swisstable-locate-equal-slow
         ) ; end swisstable-compare-set!
       ) ; end let
      ] ; end clause
      [(fx= kind 3)
       (let ([h (swisstable-keyequal-hash key
                ) ; end swisstable-keyequal-hash
             ] ; end h
            ) ; end let args
         (swisstable-compare-set! st key val h swisstable-locate-keyequal-slow
         ) ; end swisstable-compare-set!
       ) ; end let
      ] ; end clause
      [else
       (let ([h (swisstable-keyalw-hash key
                ) ; end swisstable-keyalw-hash
             ] ; end h
            ) ; end let args
         (swisstable-compare-set! st key val h swisstable-locate-keyalw-slow
         ) ; end swisstable-compare-set!
       ) ; end let
      ] ; end else
    ) ; end cond
  ) ; end let
) ; end define

(define (core-swisstable-set! st key val
        ) ; end core-swisstable-set!
  (core-check-swisstable 'swisstable-set! st
  ) ; end core-check-swisstable
  (swisstable-sweep-after-gc! st
  ) ; end swisstable-sweep-after-gc!
  (swisstable-do-set! st key val
  ) ; end swisstable-do-set!
  (void
  ) ; end void
) ; end define

;; Like set!, but reports the outcome: -1 when a new key was added
;; (the built-in mutable-hash layer then flushes any iteration
;; snapshot), otherwise the slot index of the overwritten entry.
(define (swisstable-table-set!* st key val
        ) ; end swisstable-table-set!*
  (swisstable-do-set! st key val
  ) ; end swisstable-do-set!
) ; end define

;; Propagate an overwritten value into the snapshot pair for slot i,
;; if a snapshot is active, so (cdr pair) readers stay accurate.
(define (swisstable-snapshot-update! st i val
        ) ; end swisstable-snapshot-update!
  (let ([reg (swisstable-snapshot st
             ) ; end swisstable-snapshot
        ] ; end reg
       ) ; end let args
    (when reg
      (let ([pair (eq-hashtable-ref reg
                                    (#3%vector-ref (swisstable-slots-for st i
                                                   ) ; end swisstable-slots-for
                                                   (fxsll i 1
                                                   ) ; end fxsll
                                    ) ; end vector-ref
                                    #f
                  ) ; end eq-hashtable-ref
            ] ; end pair
           ) ; end let args
        (when pair
          (set-cdr! pair val
          ) ; end set-cdr!
        ) ; end when
      ) ; end let
    ) ; end when
  ) ; end let
  (void
  ) ; end void
) ; end define

(define (swisstable-drop-snapshot! st
        ) ; end swisstable-drop-snapshot!
  (swisstable-snapshot-set! st #f
  ) ; end swisstable-snapshot-set!
) ; end define

(define (core-swisstable-ref st key default
        ) ; end core-swisstable-ref
  (core-check-swisstable 'swisstable-ref st
  ) ; end core-check-swisstable
  (let ([kind (swisstable-kind-code st
              ) ; end swisstable-kind-code
        ] ; end kind
       ) ; end let args
    (cond
      [(and (fx= kind 0
            ) ; end fx=
            (fx= (swisstable-weakness-code st
                 ) ; end swisstable-weakness-code
                 0
            ) ; end fx=
       ) ; end and
       (swisstable-c-ref-eq (swisstable-ctrl st
                            ) ; end swisstable-ctrl
                            (swisstable-slots st
                            ) ; end swisstable-slots
                            key
                            (swisstable-eq-hash key
                            ) ; end swisstable-eq-hash
                            (swisstable-capacity st
                            ) ; end swisstable-capacity
                            default
       ) ; end swisstable-c-ref-eq
      ] ; end clause
      [(and (fx= kind 1
            ) ; end fx=
            (fx= (swisstable-weakness-code st
                 ) ; end swisstable-weakness-code
                 0
            ) ; end fx=
            (swisstable-eqv-immediate? key
            ) ; end swisstable-eqv-immediate?
       ) ; end and
       (swisstable-c-ref-eq (swisstable-ctrl st
                            ) ; end swisstable-ctrl
                            (swisstable-slots st
                            ) ; end swisstable-slots
                            key
                            (swisstable-eqv-hash key
                            ) ; end swisstable-eqv-hash
                            (swisstable-capacity st
                            ) ; end swisstable-capacity
                            default
       ) ; end swisstable-c-ref-eq
      ] ; end clause
      [else
       (let ([i (swisstable-locate st key
                ) ; end swisstable-locate
             ] ; end i
            ) ; end let args
         (if (fx< i 0
             ) ; end fx<
             default
             (swisstable-slot-value st i default
             ) ; end swisstable-slot-value
         ) ; end if
       ) ; end let
      ] ; end else
    ) ; end cond
  ) ; end let
) ; end define

(define (core-swisstable-has-key? st key
        ) ; end core-swisstable-has-key?
  (core-check-swisstable 'swisstable-has-key? st
  ) ; end core-check-swisstable
  (fx>= (swisstable-locate st key
        ) ; end swisstable-locate
        0
  ) ; end fx>=
) ; end define

(define (core-swisstable-remove! st key
        ) ; end core-swisstable-remove!
  (core-check-swisstable 'swisstable-remove! st
  ) ; end core-check-swisstable
  (swisstable-sweep-after-gc! st
  ) ; end swisstable-sweep-after-gc!
  (let ([i (swisstable-locate st key
           ) ; end swisstable-locate
        ] ; end i
       ) ; end let args
    (cond
      [(fx< i 0
       ) ; end fx<
       #f
      ] ; end clause
      [else
       ;; the arrays are checked first, and then nothing below raises
       (swisstable-let-arrays-for st i (ctrl slots
                                       ) ; end bindings
        (swisstable-commit
       (cond
         [(fx> (swisstable-weakness-code st
               ) ; end swisstable-weakness-code
               0
          ) ; end fx>
          ;; the entry cell doubles as the iteration snapshot cell,
          ;; so clear it directly, mirroring the Chez backend
          (let ([cell (#3%vector-ref slots
                                     (fxsll i 1
                                     ) ; end fxsll
                      ) ; end vector-ref
                ] ; end cell
               ) ; end let args
            (when (pair? cell
                  ) ; end pair?
              (set-car! cell #!bwp
              ) ; end set-car!
              (set-cdr! cell #!bwp
              ) ; end set-cdr!
            ) ; end when
          ) ; end let
         ] ; end clause
         [else
          (let ([reg (swisstable-snapshot st
                     ) ; end swisstable-snapshot
                ] ; end reg
               ) ; end let args
            (when reg
              ;; invalidate the snapshot pair, mirroring the Chez
              ;; backend's cell clearing on removal
              (let* ([sk (#3%vector-ref slots
                                        (fxsll i 1
                                        ) ; end fxsll
                         ) ; end vector-ref
                     ] ; end sk
                     [pair (eq-hashtable-ref reg sk #f
                           ) ; end eq-hashtable-ref
                     ] ; end pair
                    ) ; end let* args
                (when pair
                  (set-car! pair #!bwp
                  ) ; end set-car!
                  (set-cdr! pair #!bwp
                  ) ; end set-cdr!
                  (eq-hashtable-delete! reg sk
                  ) ; end eq-hashtable-delete!
                ) ; end when
              ) ; end let*
            ) ; end when
          ) ; end let
         ] ; end else
       ) ; end cond
       (swisstable-clear-slot! st ctrl slots i
       ) ; end swisstable-clear-slot!
       (swisstable-count-set! st (fx- (swisstable-count st
                                      ) ; end swisstable-count
                                      1
                                 ) ; end fx-
       ) ; end swisstable-count-set!
       #t
        ) ; end swisstable-commit
       ) ; end swisstable-let-arrays-for
      ] ; end else
    ) ; end cond
  ) ; end let
) ; end define

(define (core-swisstable-clear! st
        ) ; end core-swisstable-clear!
  (core-check-swisstable 'swisstable-clear! st
  ) ; end core-check-swisstable
  ;; after unsynchronized use from several threads, the two arrays
  ;; (and the capacity field) may not belong together; `clear!` is the
  ;; way to make such a table usable again, so it reallocates them
  (let* ([ctrl (swisstable-ctrl st
               ) ; end swisstable-ctrl
         ] ; end ctrl
         [slots (swisstable-slots st
                ) ; end swisstable-slots
         ] ; end slots
         [cap (#3%bytevector-length ctrl
              ) ; end bytevector-length
         ] ; end cap
         [match? (fx= (#3%vector-length slots
                      ) ; end vector-length
                      (fxsll cap 1
                      ) ; end fxsll
                 ) ; end fx=
         ] ; end match?
         [new-ctrl (if match?
                       ctrl
                       (swisstable-make-ctrl cap
                       ) ; end swisstable-make-ctrl
                   ) ; end if
         ] ; end new-ctrl
         [new-slots (if match?
                        slots
                        (swisstable-make-slots cap
                        ) ; end swisstable-make-slots
                    ) ; end if
         ] ; end new-slots
         ;; a new box, not a reset of the old one: see
         ;; `swisstable-retire!`
         [new-dead (and (swisstable-dead st
                        ) ; end swisstable-dead
                        (box 0
                        ) ; end box
                   ) ; end and
         ] ; end new-dead
        ) ; end let* args
    ;; Emptying the arrays makes their tlcs unreachable, and then
    ;; nothing can correct the old live count, so the arrays and the
    ;; counts have to change together with respect to a break or a
    ;; kill: `swisstable-uninterrupted` covers the filling and the
    ;; writes both.  A collection in the middle of the filling is
    ;; harmless, so the filling, which is O(capacity), stays out of
    ;; the interrupts-disabled region that the field writes need:
    ;; the only thing that a collection changes here is the old box,
    ;; which it increments for a tlc that is still in the part of
    ;; `slots` that the fill has not reached yet, and that box is
    ;; replaced by `new-dead` below and then referred to only by tlcs
    ;; that no longer belong to a table.  Nothing else reads a table
    ;; during a collection: the collector reaches a tlc only through
    ;; the box and the entry cell, never through the record or the
    ;; arrays, and the collect handler only notes a miscounting
    ;; collection, which `swept-epoch` picks up below because it is
    ;; read after the filling.  A strong table has no box, but its
    ;; `count` field and its arrays still have to change together,
    ;; which is why it takes this path too.
    (swisstable-uninterrupted 'swisstable-clear!
      (swisstable-bump! st
      ) ; end swisstable-bump!
      (when match?
        (#3%bytevector-fill! ctrl swisstable-ctrl-empty
        ) ; end bytevector-fill!
        (#3%vector-fill! slots swisstable-hole
        ) ; end vector-fill!
      ) ; end when
      (swisstable-commit
        (swisstable-ctrl-set! st new-ctrl
        ) ; end swisstable-ctrl-set!
        (swisstable-slots-set! st new-slots
        ) ; end swisstable-slots-set!
        (swisstable-capacity-set! st cap
        ) ; end swisstable-capacity-set!
        (swisstable-count-set! st 0
        ) ; end swisstable-count-set!
        (swisstable-dead-set! st new-dead
        ) ; end swisstable-dead-set!
        (swisstable-deleted-set! st 0
        ) ; end swisstable-deleted-set!
        (swisstable-swept-epoch-set! st (swisstable-count-epoch st
                                        ) ; end swisstable-count-epoch
        ) ; end swisstable-swept-epoch-set!
        (swisstable-cleared-epoch-set! st swisstable-gc-epoch
        ) ; end swisstable-cleared-epoch-set!
        (swisstable-snapshot-set! st #f
        ) ; end swisstable-snapshot-set!
      ) ; end swisstable-commit
    ) ; end swisstable-uninterrupted
  ) ; end let*
  (void
  ) ; end void
) ; end define

(define (core-swisstable-count st
        ) ; end core-swisstable-count
  (core-check-swisstable 'swisstable-count st
  ) ; end core-check-swisstable
  (swisstable-sweep-for-count! st
  ) ; end swisstable-sweep-for-count!
  (swisstable-live-count st
  ) ; end swisstable-live-count
) ; end define

(define (core-swisstable-kind st
        ) ; end core-swisstable-kind
  (core-check-swisstable 'swisstable-kind st
  ) ; end core-check-swisstable
  (let ([kind (swisstable-kind-code st
              ) ; end swisstable-kind-code
        ] ; end kind
       ) ; end let args
    (cond
      [(fx= kind 0) 'eq
      ] ; end clause
      [(fx= kind 1) 'eqv
      ] ; end clause
      [(fx= kind 4) 'equal-always
      ] ; end clause
      [else 'equal
      ] ; end else
    ) ; end cond
  ) ; end let
) ; end define

(define (core-swisstable-weakness st
        ) ; end core-swisstable-weakness
  (core-check-swisstable 'swisstable-weakness st
  ) ; end core-check-swisstable
  (let ([w (swisstable-weakness-code st
           ) ; end swisstable-weakness-code
        ] ; end w
       ) ; end let args
    (cond
      [(fx= w 0) 'strong
      ] ; end clause
      [(fx= w 1) 'weak
      ] ; end clause
      [else 'ephemeron
      ] ; end else
    ) ; end cond
  ) ; end let
) ; end define

(define (core-swisstable-stats st
        ) ; end core-swisstable-stats
  (core-check-swisstable 'swisstable-stats st
  ) ; end core-check-swisstable
  (swisstable-sweep-for-count! st
  ) ; end swisstable-sweep-for-count!
  (vector (core-swisstable-kind st
          ) ; end core-swisstable-kind
          (swisstable-capacity st
          ) ; end swisstable-capacity
          (swisstable-live-count st
          ) ; end swisstable-live-count
          (swisstable-deleted st
          ) ; end swisstable-deleted
          (core-swisstable-weakness st
          ) ; end core-swisstable-weakness
  ) ; end vector
) ; end define

;; Iteration positions are slot indexes; full slots whose entry died
;; (weak tables, before the next sweep) are skipped.
(define (swisstable-live-index? st i
        ) ; end swisstable-live-index?
  (or (fx= (swisstable-weakness-code st
           ) ; end swisstable-weakness-code
           0
      ) ; end fx=
      (not (swisstable-cell-dead? (#3%vector-ref (swisstable-slots-for st i
                                                 ) ; end swisstable-slots-for
                                                 (fxsll i 1
                                                 ) ; end fxsll
                                  ) ; end vector-ref
           ) ; end swisstable-cell-dead?
      ) ; end not
  ) ; end or
) ; end define

(define (swisstable-next-full st i
        ) ; end swisstable-next-full
  (let* ([ctrl (swisstable-ctrl st
               ) ; end swisstable-ctrl
         ] ; end ctrl
         [cap (#3%bytevector-length ctrl
              ) ; end bytevector-length
         ] ; end cap
        ) ; end let* args
    (let loop ([i i
               ] ; end i
              ) ; end loop args
      (cond
        [(fx>= i cap
         ) ; end fx>=
         #f
        ] ; end clause
        [(and (fx< (#3%bytevector-u8-ref ctrl i
                   ) ; end bytevector-u8-ref
                   #x80
              ) ; end fx<
              (swisstable-live-index? st i
              ) ; end swisstable-live-index?
         ) ; end and
         i
        ] ; end clause
        [else (loop (fx+ i 1
                    ) ; end fx+
              ) ; end loop
        ] ; end else
      ) ; end cond
    ) ; end let
  ) ; end let*
) ; end define

(define (core-swisstable-iterate-first st
        ) ; end core-swisstable-iterate-first
  (core-check-swisstable 'swisstable-iterate-first st
  ) ; end core-check-swisstable
  (swisstable-sweep-after-gc! st
  ) ; end swisstable-sweep-after-gc!
  ;; the live count is never below the number of live entries, and a
  ;; table emptied by removals or by the collector keeps its capacity
  (and (fx> (swisstable-live-count st
            ) ; end swisstable-live-count
            0
       ) ; end fx>
       (swisstable-next-full st 0
       ) ; end swisstable-next-full
  ) ; end and
) ; end define

;; With a live count, as `count`.  Otherwise: `count` is never below
;; the number of live entries, and it is exact when the table holds
;; its keys strongly or when no collection has happened since the
;; last sweep began; only otherwise does the answer need a live entry,
;; which is looked for first where the last one was found: a table
;; emptied by removals keeps its capacity, and while another OS thread
;; allocates, a collection can happen during every sweep.  The sweep
;; is the one of `iterate-first`, so values are released as there.
;; (A sweep sets `cleared-epoch` after `swept-epoch`, so when the
;; latter is current, no sweep is due.)
(define (core-swisstable-empty? st
        ) ; end core-swisstable-empty?
  (core-check-swisstable 'swisstable-empty? st
  ) ; end core-check-swisstable
  (cond
    [(swisstable-dead st
     ) ; end swisstable-dead
     (swisstable-sweep-for-count! st
     ) ; end swisstable-sweep-for-count!
     (fx= (swisstable-live-count st
          ) ; end swisstable-live-count
          0
     ) ; end fx=
    ] ; end clause
    [(fx= (swisstable-count st
          ) ; end swisstable-count
          0
     ) ; end fx=
     #t
    ] ; end clause
    [(let ([w (swisstable-weakness-code st
              ) ; end swisstable-weakness-code
           ] ; end w
          ) ; end let args
       (not (or (fx= w 1
                ) ; end fx=
                (fx= w 2
                ) ; end fx=
            ) ; end or
       ) ; end not
     ) ; end let
     #f
    ] ; end clause
    [(fx= (swisstable-swept-epoch st
          ) ; end swisstable-swept-epoch
          swisstable-gc-epoch
     ) ; end fx=
     #f
    ] ; end clause
    [else
     (swisstable-sweep-after-gc! st
     ) ; end swisstable-sweep-after-gc!
     (cond
       [(fx= (swisstable-count st
             ) ; end swisstable-count
             0
        ) ; end fx=
        #t
       ] ; end clause
       [(fx= (swisstable-swept-epoch st
             ) ; end swisstable-swept-epoch
             swisstable-gc-epoch
        ) ; end fx=
        #f
       ] ; end clause
       [(let ([h (swisstable-live-hint st
                 ) ; end swisstable-live-hint
              ] ; end h
             ) ; end let args
          (and (swisstable-full-index? st h
               ) ; end swisstable-full-index?
               (swisstable-live-index? st h
               ) ; end swisstable-live-index?
          ) ; end and
        ) ; end let
        #f
       ] ; end clause
       [else
        (let ([i (swisstable-next-full st 0
                 ) ; end swisstable-next-full
              ] ; end i
             ) ; end let args
          (cond
            [i (swisstable-live-hint-set! st i
               ) ; end swisstable-live-hint-set!
               #f
            ] ; end clause
            [else #t
            ] ; end else
          ) ; end cond
        ) ; end let
       ] ; end else
     ) ; end cond
    ] ; end else
  ) ; end cond
) ; end define

(define (core-swisstable-iterate-next st i
        ) ; end core-swisstable-iterate-next
  (core-check-swisstable 'swisstable-iterate-next st
  ) ; end core-check-swisstable
  (unless (and (fixnum? i
               ) ; end fixnum?
               (fx>= i 0
               ) ; end fx>=
          ) ; end and
    (raise-argument-error 'swisstable-iterate-next "exact-nonnegative-integer?" i
    ) ; end raise-argument-error
  ) ; end unless
  ;; no table has (most-positive-fixnum) slots, and `fx+` would wrap
  ;; around to a negative index in this unsafe-compiled code
  (if (fx= i (most-positive-fixnum
             ) ; end most-positive-fixnum
      ) ; end fx=
      #f
      (swisstable-next-full st (fx+ i 1
                               ) ; end fx+
      ) ; end swisstable-next-full
  ) ; end if
) ; end define

;; Whether the control byte of position `i` says that the slot is full;
;; the entry of a weak or ephemeron table can still be dead.
(define (swisstable-full-index? st i
        ) ; end swisstable-full-index?
  (and (fixnum? i
       ) ; end fixnum?
       (fx>= i 0
       ) ; end fx>=
       (let ([ctrl (swisstable-ctrl st
                   ) ; end swisstable-ctrl
             ] ; end ctrl
            ) ; end let args
         (and (fx< i (#3%bytevector-length ctrl
                     ) ; end bytevector-length
              ) ; end fx<
              (fx< (#3%bytevector-u8-ref ctrl i
                   ) ; end bytevector-u8-ref
                   #x80
              ) ; end fx<
         ) ; end and
       ) ; end let
  ) ; end and
) ; end define

;; Checking that an entry is live and fetching its key or value is one
;; step here: a check that reads the cell separately says nothing about
;; a later read, because a collection can come between the two.
(define (core-swisstable-iterate-key st i fail
        ) ; end core-swisstable-iterate-key
  (core-check-swisstable 'swisstable-iterate-key st
  ) ; end core-check-swisstable
  (if (swisstable-full-index? st i
      ) ; end swisstable-full-index?
      (let ([content (#3%vector-ref (swisstable-slots-for st i
                                    ) ; end swisstable-slots-for
                                    (fxsll i 1
                                    ) ; end fxsll
                     ) ; end vector-ref
            ] ; end content
           ) ; end let args
        (if (fx= (swisstable-weakness-code st
                 ) ; end swisstable-weakness-code
                 0
            ) ; end fx=
            content
            (let ([k (swisstable-cell-key content
                     ) ; end swisstable-cell-key
                  ] ; end k
                 ) ; end let args
              (if (bwp-object? k
                  ) ; end bwp-object?
                  fail
                  k
              ) ; end if
            ) ; end let
        ) ; end if
      ) ; end let
      fail
  ) ; end if
) ; end define

(define (core-swisstable-iterate-value st i fail
        ) ; end core-swisstable-iterate-value
  (let-values ([(k v) (swisstable-index-key+value 'swisstable-iterate-value st i fail
                      ) ; end swisstable-index-key+value
               ] ; end k v
              ) ; end let-values args
    v
  ) ; end let-values
) ; end define

(define (core-swisstable-iterate-key+value st i fail
        ) ; end core-swisstable-iterate-key+value
  (swisstable-index-key+value 'swisstable-iterate-key+value st i fail
  ) ; end swisstable-index-key+value
) ; end define

;; Both results are `fail` when position `i` has no live entry.
(define (swisstable-index-key+value who st i fail
        ) ; end swisstable-index-key+value
  (core-check-swisstable who st
  ) ; end core-check-swisstable
  (if (swisstable-full-index? st i
      ) ; end swisstable-full-index?
      (let* ([slots (swisstable-slots-for st i
                    ) ; end swisstable-slots-for
             ] ; end slots
             [content (#3%vector-ref slots
                                     (fxsll i 1
                                     ) ; end fxsll
                      ) ; end vector-ref
             ] ; end content
            ) ; end let* args
        (if (fx= (swisstable-weakness-code st
                 ) ; end swisstable-weakness-code
                 0
            ) ; end fx=
            (values content
                    (#3%vector-ref slots
                                   (fx+ (fxsll i 1
                                        ) ; end fxsll
                                        1
                                   ) ; end fx+
                    ) ; end vector-ref
            ) ; end values
            (let ([k (swisstable-cell-key content
                     ) ; end swisstable-cell-key
                  ] ; end k
                 ) ; end let args
              (if (bwp-object? k
                  ) ; end bwp-object?
                  (values fail fail
                  ) ; end values
                  ;; when only the value is wanted, nothing here keeps
                  ;; the key, and an ephemeron pair loses its value
                  ;; with its key
                  (let ([v (cdr content
                           ) ; end cdr
                        ] ; end v
                       ) ; end let args
                    (if (bwp-object? v
                        ) ; end bwp-object?
                        (values fail fail
                        ) ; end values
                        (values k v
                        ) ; end values
                    ) ; end if
                  ) ; end let
              ) ; end if
            ) ; end let
        ) ; end if
      ) ; end let*
      (values fail fail
      ) ; end values
  ) ; end if
) ; end define

;; --------------------------------------------------------------------
;; Backend operations for Racket's built-in mutable hash tables
;; (rumble/hash.ss).  Backend tables run in plain strong (direct)
;; mode, so lookups and updates get the full flat-slot speed.
;; Iteration snapshots are materialized as fresh (key . value) pairs
;; by swisstable-table-cells; the readers in hash.ss re-consult the
;; table by key, so value updates stay visible and removed keys
;; disappear, matching the live-cell behavior of the Chez backend.

(define swisstable-make-hash-backend
  (case-lambda
    [(kind-code weakness-code
     ) ; end args
     ;; the default matches `current-swisstable-collector-count`
     (swisstable-make-hash-backend kind-code weakness-code #f
     ) ; end swisstable-make-hash-backend
    ] ; end clause
    [(kind-code weakness-code collector-count?
     ) ; end args
     (let ([dead (swisstable-make-dead weakness-code collector-count?
                 ) ; end swisstable-make-dead
           ] ; end dead
          ) ; end let args
       (make-core-swisstable (swisstable-make-ctrl swisstable-min-capacity
                             ) ; end swisstable-make-ctrl
                             (swisstable-make-slots swisstable-min-capacity
                             ) ; end swisstable-make-slots
                             0
                             0
                             swisstable-min-capacity
                             kind-code
                             weakness-code
                             (if dead
                                 swisstable-miscount-epoch
                                 swisstable-gc-epoch
                             ) ; end if
                             #f
                             0
                             swisstable-gc-epoch
                             0
                             dead
       ) ; end make-core-swisstable
     ) ; end let
    ] ; end clause
  ) ; end case-lambda
) ; end define

;; Stored key for `key`, or `none-v` when absent; used by
;; hash-ref-key.
(define (swisstable-table-ref-key st key none-v
        ) ; end swisstable-table-ref-key
  (let ([i (swisstable-locate st key
           ) ; end swisstable-locate
        ] ; end i
       ) ; end let args
    (if (fx>= i 0
        ) ; end fx>=
        (let ([content (#3%vector-ref (swisstable-slots-for st i
                                      ) ; end swisstable-slots-for
                                      (fxsll i 1
                                      ) ; end fxsll
                       ) ; end vector-ref
              ] ; end content
             ) ; end let args
          (if (fx= (swisstable-weakness-code st
                   ) ; end swisstable-weakness-code
                   0
              ) ; end fx=
              content
              ;; weak/ephemeron entries store a cell; return its key,
              ;; guarding against a collection racing the lookup (and
              ;; against another thread having cleared the slot)
              (let ([k (if (pair? content
                           ) ; end pair?
                           (car content
                           ) ; end car
                           #!bwp
                       ) ; end if
                    ] ; end k
                   ) ; end let args
                (if (bwp-object? k
                    ) ; end bwp-object?
                    none-v
                    k
                ) ; end if
              ) ; end let
          ) ; end if
        ) ; end let
        none-v
    ) ; end if
  ) ; end let
) ; end define

;; Full iteration snapshot: a vector of freshly allocated
;; (key . value) pairs for every current entry, in slot order.  The
;; result is complete, so hash.ss never needs to re-fetch or merge
;; snapshots for this backend.
(define (swisstable-table-cells st n
        ) ; end swisstable-table-cells
  (if (fx> (swisstable-weakness-code st
           ) ; end swisstable-weakness-code
           0
      ) ; end fx>
      (swisstable-weak-table-cells st
      ) ; end swisstable-weak-table-cells
      (swisstable-strong-table-cells st
      ) ; end swisstable-strong-table-cells
  ) ; end if
) ; end define

(define (swisstable-strong-table-cells st
        ) ; end swisstable-strong-table-cells
  (let* ([ctrl (swisstable-ctrl st
               ) ; end swisstable-ctrl
         ] ; end ctrl
         [slots (swisstable-slots st
                ) ; end swisstable-slots
         ] ; end slots
         [cap (swisstable-checked-capacity ctrl slots
              ) ; end swisstable-checked-capacity
         ] ; end cap
         [want (swisstable-count st
               ) ; end swisstable-count
         ] ; end want
         [vec (#%make-vector want
              ) ; end make-vector
         ] ; end vec
         [reg (make-eq-hashtable
              ) ; end make-eq-hashtable
         ] ; end reg
        ) ; end let* args
    (let loop ([i 0] [j 0
                     ] ; end j
              ) ; end loop args
      (cond
        [(or (fx= j want
             ) ; end fx=
             (fx= i cap
             ) ; end fx=
         ) ; end or
         (swisstable-snapshot-set! st reg
         ) ; end swisstable-snapshot-set!
         vec
        ] ; end clause
        [(fx< (#3%bytevector-u8-ref ctrl i
              ) ; end bytevector-u8-ref
              #x80
         ) ; end fx<
         (let* ([key (#3%vector-ref slots (fxsll i 1
                                          ) ; end fxsll
                     ) ; end vector-ref
                ] ; end key
                [pair (cons key (#3%vector-ref slots (fx+ (fxsll i 1
                                                          ) ; end fxsll
                                                          1
                                                     ) ; end fx+
                                ) ; end vector-ref
                      ) ; end cons
                ] ; end pair
               ) ; end let* args
           (#%vector-set! vec j pair
           ) ; end vector-set!
           (eq-hashtable-set! reg key pair
           ) ; end eq-hashtable-set!
         ) ; end let*
         (loop (fx+ i 1
               ) ; end fx+
               (fx+ j 1
               ) ; end fx+
         ) ; end loop
        ] ; end clause
        [else (loop (fx+ i 1
                    ) ; end fx+
                    j
              ) ; end loop
        ] ; end else
      ) ; end cond
    ) ; end let
  ) ; end let*
) ; end define

;; Weak/ephemeron entries are GC-managed pairs with the value in the
;; cdr, so they double as live iteration cells: value overwrites go
;; through set-cdr!, explicit removal and dead keys show up as bwp,
;; exactly like Chez hashtable cells.  No snapshot registry needed.
(define (swisstable-weak-table-cells st
        ) ; end swisstable-weak-table-cells
  (swisstable-maybe-sweep! st
  ) ; end swisstable-maybe-sweep!
  (let* ([ctrl (swisstable-ctrl st
               ) ; end swisstable-ctrl
         ] ; end ctrl
         [slots (swisstable-slots st
                ) ; end swisstable-slots
         ] ; end slots
         [cap (swisstable-checked-capacity ctrl slots
              ) ; end swisstable-checked-capacity
         ] ; end cap
         [want (swisstable-live-count st
               ) ; end swisstable-live-count
         ] ; end want
         [vec (#%make-vector want '(#!bwp . #!bwp)
              ) ; end make-vector
         ] ; end vec
        ) ; end let* args
    (let loop ([i 0] [j 0
                     ] ; end j
              ) ; end loop args
      (cond
        [(or (fx= j want
             ) ; end fx=
             (fx= i cap
             ) ; end fx=
         ) ; end or
         vec
        ] ; end clause
        [(and (fx< (#3%bytevector-u8-ref ctrl i
                   ) ; end bytevector-u8-ref
                   #x80
              ) ; end fx<
              (not (swisstable-cell-dead? (#3%vector-ref slots (fxsll i 1
                                                               ) ; end fxsll
                                          ) ; end vector-ref
                   ) ; end swisstable-cell-dead?
              ) ; end not
         ) ; end and
         (#%vector-set! vec j (#3%vector-ref slots (fxsll i 1
                                                   ) ; end fxsll
                              ) ; end vector-ref
         ) ; end vector-set!
         (loop (fx+ i 1
               ) ; end fx+
               (fx+ j 1
               ) ; end fx+
         ) ; end loop
        ] ; end clause
        [else (loop (fx+ i 1
                    ) ; end fx+
                    j
              ) ; end loop
        ] ; end else
      ) ; end cond
    ) ; end let
  ) ; end let*
) ; end define

;; Fresh backend table with the same kind and copies of all entries.
;; The result of `swisstable-insert-absent!` is ignored: it is #f only
;; when a hash procedure changed the table being filled, and the new
;; table is not reachable by user code before it is returned, so its
;; stamp changes only here.
(define (swisstable-table-copy st
        ) ; end swisstable-table-copy
  (let* ([new-st (swisstable-make-hash-backend (swisstable-kind-code st
                                              ) ; end swisstable-kind-code
                                              (swisstable-weakness-code st
                                              ) ; end swisstable-weakness-code
                                              ;; the same way to count
                                              (and (swisstable-dead st
                                                   ) ; end swisstable-dead
                                                   #t
                                              ) ; end and
                ) ; end swisstable-make-hash-backend
        ] ; end new-st
        [weakness (swisstable-weakness-code st
                  ) ; end swisstable-weakness-code
        ] ; end weakness
        [ctrl (swisstable-ctrl st
              ) ; end swisstable-ctrl
        ] ; end ctrl
        [slots (swisstable-slots st
               ) ; end swisstable-slots
        ] ; end slots
        [cap (swisstable-checked-capacity ctrl slots
             ) ; end swisstable-checked-capacity
        ] ; end cap
       ) ; end let args
    (let loop ([i 0
               ] ; end i
              ) ; end loop args
      (unless (fx= i cap
              ) ; end fx=
        (when (fx< (#3%bytevector-u8-ref ctrl i
                   ) ; end bytevector-u8-ref
                   #x80
              ) ; end fx<
          (if (fx= weakness 0
              ) ; end fx=
              (let ([key (#3%vector-ref slots (fxsll i 1
                                              ) ; end fxsll
                         ) ; end vector-ref
                    ] ; end key
                   ) ; end let args
                (swisstable-insert-absent! new-st
                                           key
                                           (#3%vector-ref slots (fx+ (fxsll i 1
                                                                     ) ; end fxsll
                                                                     1
                                                                ) ; end fx+
                                           ) ; end vector-ref
                                           (swisstable-hash-for new-st key
                                           ) ; end swisstable-hash-for
                ) ; end swisstable-insert-absent!
              ) ; end let
              (let* ([cell (#3%vector-ref slots (fxsll i 1
                                                ) ; end fxsll
                           ) ; end vector-ref
                     ] ; end cell
                     [key (swisstable-cell-key cell
                          ) ; end swisstable-cell-key
                     ] ; end key
                    ) ; end let* args
                (unless (bwp-object? key
                        ) ; end bwp-object?
                  ;; `key` is still used below, so an ephemeron pair
                  ;; keeps its value until then
                  (swisstable-insert-absent! new-st
                                             key
                                             (cdr cell
                                             ) ; end cdr
                                             (swisstable-hash-for new-st key
                                             ) ; end swisstable-hash-for
                  ) ; end swisstable-insert-absent!
                ) ; end unless
              ) ; end let*
          ) ; end if
        ) ; end when
        (loop (fx+ i 1
              ) ; end fx+
        ) ; end loop
      ) ; end unless
    ) ; end let
    new-st
  ) ; end let
) ; end define

;; Lets the Racket layer attach struct properties (custom-write and
;; friends) to the core record type, following the intmap pattern.
(define (core-swisstable-install-struct-property! prop value
        ) ; end core-swisstable-install-struct-property!
  (let ([rtd rtd:core-swisstable
        ] ; end rtd
       ) ; end let args
    (unless (struct-property-ref prop rtd #f
            ) ; end struct-property-ref
      (struct-property-set! prop rtd value
      ) ; end struct-property-set!
    ) ; end unless
  ) ; end let
  (void
  ) ; end void
) ; end define
