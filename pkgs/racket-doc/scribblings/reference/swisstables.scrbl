#lang scribble/doc
@(require "mz.rkt"
          (for-label racket/swisstable
                     racket/dict))

@(define swiss-eval (make-base-eval))
@(swiss-eval '(require racket/swisstable))

@title[#:tag "swisstables"]{Swisstables}

A @deftech{swisstable} is a mutable hash table with an open-addressing
``SwissTable'' representation: a flat control-byte array plus a flat
slot array, probed in small groups. Compared to the standard mutable
@tech{hash tables}, a swisstable stores all entries in two flat
arrays, so lookups avoid pointer chasing, and a one-byte hash
fragment per slot filters out almost all non-matching keys before any
full key comparison happens. The representation particularly benefits
tables with @racket[equal?]-based keys whose comparison is expensive
(strings, lists, nested data), and read-heavy workloads.

A swisstable holds its keys and values strongly by default; weak and
@tech{ephemeron} variants are also available. A weak swisstable
refers to its keys weakly while holding values strongly, so a value
that refers back to its key retains the entry; an ephemeron
swisstable additionally drops the value as soon as the key becomes
unreachable, so key-to-value reference cycles do not prevent
collection. An entry whose key has been collected is not included in
a count that starts later, and a traversal skips an entry whose key is
collected before the traversal reaches it. The value of such an entry
in a weak swisstable stays reachable until the entry is removed from
the table, which the next counting operation does. On the CS runtime,
the first mutating or iteration-starting operation after the
collection also does so, unless the collection happens during a sweep
of the table, which only another OS thread (such as a place or
a parallel thread) can trigger; on other runtimes, the next
iteration-starting operation also does so, and a mutating operation
does so only when it rebuilds the table. Keys are
compared with @racket[equal?], @racket[eqv?], or @racket[eq?],
depending on the constructor used.
A swisstable can be used directly as a two-valued @tech{sequence}
(or via @racket[in-swisstable]), where each iteration produces a key
and a value. Two swisstables are @racket[equal?] when they have the
same key-comparison mode, the same key-retention mode, and
@racket[equal?] keys mapped to @racket[equal?] values; swisstables
are hashable accordingly, so they can serve as keys of
@racket[equal?]-based tables. The hash code of a swisstable does not
depend on the order in which its entries were added. It is computed
the way the hash code of a @tech{hash table} is: from the hash codes
of its keys and values, each of which gets the same budget for
nested data, so a value that is nested deeply enough in other tables
does not contribute. As for a hash table, the work to hash a table
that holds itself grows fast with the number of times that it does. A swisstable is
not a @tech{hash
table} in the sense of @racket[hash?], and it cannot be used with
@racketidfont{hash-} operations.

Swisstables are @emph{not} safe for concurrent access from multiple
@tech{threads}: concurrent reads are harmless, but a mutation that is
interleaved with other operations on the same table can leave the
table in an inconsistent (though still memory-safe) state. Guard
shared tables with a @tech{semaphore} when needed. Iteration order is
unspecified and can change after any insertion or removal.

A swisstable is a @tech{dictionary}: it supports the operations of
@racketmodname[racket/dict] that a mutable hash table supports
(@racket[dict-ref], @racket[dict-set!], @racket[in-dict],
@racket[dict-map], @racket[dict-copy], and so on), so it can be
dropped into dict-generic code as a faster alternative to a mutable
hash table. Generic @racketidfont{dict-} operations
dispatch dynamically; performance-sensitive code should prefer the
direct @racketidfont{swisstable-} operations. As for a hash table with
weakly held keys, iteration with @racket[in-dict] and
@racket[dict-iterate-key] raises @racket[exn:fail:contract] if an
entry is collected after the iteration has settled on its position;
@racket[in-swisstable], @racket[dict-map], and @racket[dict-for-each]
do not have that limitation.

On the CS runtime, swisstables are implemented by runtime-core
primitives; on other runtimes, a functionally identical pure-Racket
implementation is used. See
@racket[swisstable-runtime-adapter-backend]. The standard mutable
@tech{hash tables} keep their own implementation, so using this
library never changes the performance characteristics of existing
code.

@note-lib[racket/swisstable #:use-sources (racket/swisstable)]

@examples[
#:eval swiss-eval
(define st (make-swisstable))
(swisstable-set! st "apple" 1)
(swisstable-set! st (list 1 2 3) 'listy)
(swisstable-ref st "apple")
(swisstable-ref st (list 1 2 3))
(swisstable-count st)
(swisstable-remove! st "apple")
(for/list ([(k v) (in-swisstable st)]) (cons k v))
]

@defproc[(make-swisstable [expected-count exact-nonnegative-integer? 0])
         swisstable?]{

Creates an empty swisstable that compares keys with @racket[equal?].
When @racket[expected-count] is positive, the table is pre-sized so
that @racket[expected-count] insertions do not force a resize. If
@racket[expected-count] is larger than the number of entries that a
swisstable can hold, the @exnraise[exn:fail:contract].}

@defproc[(make-swisstable-eqv [expected-count exact-nonnegative-integer? 0])
         swisstable?]{

Like @racket[make-swisstable], but compares keys with @racket[eqv?].}

@defproc[(make-swisstable-eq [expected-count exact-nonnegative-integer? 0])
         swisstable?]{

Like @racket[make-swisstable], but compares keys with @racket[eq?].}

@deftogether[(
@defproc[(make-swisstable-weak [expected-count exact-nonnegative-integer? 0])
         swisstable?]
@defproc[(make-swisstable-weak-eqv [expected-count exact-nonnegative-integer? 0])
         swisstable?]
@defproc[(make-swisstable-weak-eq [expected-count exact-nonnegative-integer? 0])
         swisstable?]
)]{

Like the corresponding strong constructors, but the table refers to
its keys weakly: an entry whose key becomes otherwise unreachable is
removed. Values are held strongly until the entry is removed, so a
value that refers to its own key keeps the entry alive; use an
ephemeron swisstable to avoid that. Weak references to values that
are not allocated objects (fixnums, characters) never go away.}

@deftogether[(
@defproc[(make-swisstable-ephemeron [expected-count exact-nonnegative-integer? 0])
         swisstable?]
@defproc[(make-swisstable-ephemeron-eqv [expected-count exact-nonnegative-integer? 0])
         swisstable?]
@defproc[(make-swisstable-ephemeron-eq [expected-count exact-nonnegative-integer? 0])
         swisstable?]
)]{

Like the weak constructors, but the value of an entry is retained
only while its key is reachable, so key-to-value reference cycles do
not prevent collection and values are released promptly when their
keys die.}

@defparam[current-swisstable-collector-count on? any/c #:value #f]{

A @tech{parameter} that determines how a weak or @tech{ephemeron}
swisstable that is created on the CS runtime counts its entries. The
value is read when a table is created, also by
@racket[swisstable-copy] and @racket[hash->swisstable], and it stays
with the table. A value
other than @racket[#f] is converted to @racket[#t].

@itemlist[

 @item{@racket[#f] (the default): the table has no extra object per
 entry, and @racket[swisstable-count] sweeps the table after each
 garbage collection to count its entries, as described there. This is
 the better choice for a table that is filled and looked up but
 seldom counted, which is why it is the default.}

 @item{@racket[#t]: the garbage collector maintains the count of the
 table, so @racket[swisstable-count] takes constant time when no
 entry has died since the table was last swept. The table has one
 more object per entry, of four words, which the collector visits:
 the table uses 32 more bytes per entry, an insertion allocates more
 and takes longer, and a garbage collection that covers the entries
 takes longer. Choose it for a table that is counted, printed, or
 asked whether it is empty often enough for a sweep per garbage
 collection to cost more than that.}

]

Both settings give the same results for every operation; only time and
memory use differ. The parameter has no effect on a table that holds
its keys strongly and no effect on other runtimes, where a weak or
ephemeron table always counts by sweeping.

@history[#:added "9.3.42"]}

@defproc[(swisstable-weakness [st swisstable?])
         (or/c 'strong 'weak 'ephemeron)]{

Reports the key-retention mode of @racket[st].}

@defproc[(swisstable? [v any/c]) boolean?]{

Returns @racket[#t] if @racket[v] is a swisstable, @racket[#f]
otherwise.}

@defproc[(swisstable-kind [st swisstable?]) (or/c 'equal 'eqv 'eq)]{

Reports the key-comparison mode of @racket[st].}

@defproc[(swisstable-count [st swisstable?]) exact-nonnegative-integer?]{

Returns the number of entries in @racket[st]: the entries that have
not been removed and whose keys had not been collected by the end of
the most recent garbage collection. This operation takes
constant time for a table that holds its keys strongly. For a weak or
@tech{ephemeron} table, it can take time proportional to the
@emph{capacity} of the table (its slot count, which removing entries
does not reduce), because it sweeps the table to remove the entries
whose keys were collected. When it does so depends on the runtime and
on @racket[current-swisstable-collector-count]:

@itemlist[

 @item{On the CS runtime, for a table that was created with
 @racket[current-swisstable-collector-count] as @racket[#t], the
 garbage collector maintains the count. The operation
 sweeps once after a garbage collection that collected a key of the
 table, which also releases the values of those entries, and
 otherwise takes constant time, whether or not another OS thread
 (such as a place or a parallel thread) allocates at the same time.
 There is one more case: a collection that is local to a @tech{memory
 region} does not report the keys that it collects to tables outside
 of that region, so the first count after such a collection sweeps,
 too.}

 @item{On the CS runtime, for a table that was created with the
 parameter as @racket[#f] (the default), the operation sweeps once after each
 garbage collection, except that a collection during the sweep of the
 table makes the next count sweep again, so while another OS thread
 allocates fast enough for a collection to happen during every sweep,
 every call sweeps.}

 @item{On other runtimes, every call sweeps.}

]

All of these return the same count. The operations that report the
count have the same cost: @racket[swisstable-stats],
@racket[dict-count], and printing the table.

@history[#:changed "9.3.42" @elem{On the CS runtime, the garbage
collector maintains the count of a weak or ephemeron table when
@racket[current-swisstable-collector-count] is @racket[#t].}]}

@defproc[(swisstable-empty? [st swisstable?]) boolean?]{

Equivalent to @racket[(zero? (swisstable-count st))]. On the CS
runtime, for a weak or @tech{ephemeron} table whose count the garbage
collector maintains, it takes as long as @racket[swisstable-count];
for one that was created with
@racket[current-swisstable-collector-count] as @racket[#f], it
removes entries whose keys were collected as an iteration-starting
operation does, and it takes constant time unless a garbage
collection has happened since a sweep of the table last began; on
other runtimes, it takes as long as @racket[swisstable-count].}

@defproc[(swisstable-ref [st swisstable?]
                         [key any/c]
                         [failure-result failure-result/c
                                         (lambda ()
                                           (raise
                                            (exn:fail:contract ....)))])
         any]{

Returns the value mapped to @racket[key] in @racket[st]. If no such
entry exists, then @racket[failure-result] determines the result: if
it is a procedure of no arguments, it is called and its result
returned, otherwise @racket[failure-result] itself is returned. When
@racket[failure-result] is not supplied, an absent key raises
@racket[exn:fail:contract].}

@defproc[(swisstable-ref! [st swisstable?]
                          [key any/c]
                          [to-set failure-result/c])
         any]{

Like @racket[swisstable-ref], but when no entry exists for
@racket[key], the value produced by @racket[to-set] is first installed
in @racket[st] and then returned.}

@defproc[(swisstable-has-key? [st swisstable?] [key any/c]) boolean?]{

Returns @racket[#t] if @racket[st] has an entry for @racket[key],
@racket[#f] otherwise.}

@defproc[(swisstable-set! [st swisstable?] [key any/c] [v any/c]) void?]{

Maps @racket[key] to @racket[v] in @racket[st], replacing any existing
mapping for @racket[key].}

@defproc[(swisstable-remove! [st swisstable?] [key any/c]) boolean?]{

Removes the entry for @racket[key] in @racket[st]. Returns
@racket[#t] when an entry was removed, @racket[#f] when @racket[st]
had no entry for @racket[key].}

@defproc[(swisstable-update! [st swisstable?]
                             [key any/c]
                             [updater (any/c . -> . any/c)]
                             [failure-result failure-result/c
                                             (lambda ()
                                               (raise
                                                (exn:fail:contract ....)))])
         void?]{

Composes @racket[swisstable-ref] and @racket[swisstable-set!]:
applies @racket[updater] to the current value for @racket[key] (or to
the value that @racket[failure-result] determines, when no entry
exists) and installs the result.}

@defproc[(swisstable-clear! [st swisstable?]) void?]{

Removes all entries from @racket[st], keeping its current capacity.
On the CS runtime, a break or a kill of the thread that arrives
during this operation, during @racket[swisstable-set!], or during
@racket[swisstable-remove!] takes effect before or after the change
to the table, so the table's count stays the number of its entries.}

@defproc[(swisstable-copy [st swisstable?]) swisstable?]{

Returns a new swisstable with the same key-comparison mode and the
same entries as @racket[st].}

@deftogether[(
@defproc[(swisstable->list [st swisstable?]) (listof pair?)]
@defproc[(swisstable-keys [st swisstable?]) list?]
@defproc[(swisstable-values [st swisstable?]) list?]
)]{

Return the entries of @racket[st] as a list of key--value pairs, the
keys, or the values, respectively, in an unspecified order.}

@deftogether[(
@defproc[(swisstable-for-each [st swisstable?]
                              [proc (any/c any/c . -> . any)])
         void?]
@defproc[(swisstable-map [st swisstable?]
                         [proc (any/c any/c . -> . any/c)])
         list?]
)]{

Apply @racket[proc] to each key and value of @racket[st], in an
unspecified order. @racket[swisstable-map] returns the list of
results. If @racket[proc] removes an entry that has not been reached,
the entry is skipped; if @racket[proc] adds an entry, arbitrary
entries can be skipped or visited twice.}

@deftogether[(
@defproc[(in-swisstable [st swisstable?]) sequence?]
@defproc[(in-swisstable-keys [st swisstable?]) sequence?]
@defproc[(in-swisstable-values [st swisstable?]) sequence?]
)]{

Return a sequence over the entries of @racket[st]:
@racket[in-swisstable] produces a key and a value per iteration, the
other two produce keys or values only. The table must not be mutated
while the sequence is being traversed; otherwise elements may be
skipped or visited twice. The garbage collection of a key in a weak or
@tech{ephemeron} table is not such a mutation: an entry that is
collected before the sequence reaches it is skipped.}

@deftogether[(
@defform[(for/swisstable (for-clause ...) body-or-break ... body)]
@defform[(for*/swisstable (for-clause ...) body-or-break ... body)]
)]{

Like @racket[for/hash] and @racket[for*/hash], but produce a mutable
swisstable with @racket[equal?]-based keys: the last @racket[body]
must produce two values, a key and a value.}

@defproc[(swisstable->hash [st swisstable?]) hash?]{

Returns a new mutable @tech{hash table} with the same key-comparison
mode, key-retention mode, and entries as @racket[st].}

@defproc[(hash->swisstable [h hash?]) swisstable?]{

Returns a new swisstable with the same key-comparison mode,
key-retention mode, and entries as @racket[h]. Immutable hash tables
convert to strong swisstables. An @racket[equal-always?]-based hash
table is not supported and triggers an @racket[exn:fail:contract]
error.}

@deftogether[(
@defproc[(swisstable-iterate-first [st swisstable?])
         (or/c exact-nonnegative-integer? #f)]
@defproc[(swisstable-iterate-next [st swisstable?]
                                  [pos exact-nonnegative-integer?])
         (or/c exact-nonnegative-integer? #f)]
@defproc[(swisstable-iterate-key [st swisstable?]
                                 [pos exact-nonnegative-integer?])
         any/c]
@defproc[#:link-target? #f
         (swisstable-iterate-key [st swisstable?]
                                 [pos exact-nonnegative-integer?]
                                 [bad-index-v any/c])
         any/c]
@defproc[(swisstable-iterate-value [st swisstable?]
                                   [pos exact-nonnegative-integer?])
         any/c]
@defproc[#:link-target? #f
         (swisstable-iterate-value [st swisstable?]
                                   [pos exact-nonnegative-integer?]
                                   [bad-index-v any/c])
         any/c]
@defproc[(swisstable-iterate-key+value [st swisstable?]
                                       [pos exact-nonnegative-integer?])
         (values any/c any/c)]
@defproc[#:link-target? #f
         (swisstable-iterate-key+value [st swisstable?]
                                       [pos exact-nonnegative-integer?]
                                       [bad-index-v any/c])
         (values any/c any/c)]
)]{

Low-level iteration over @racket[st], analogous to
@racket[hash-iterate-first] and company. A position is an index into
the table's slot array; any insertion or removal can invalidate
positions. When @racket[pos] does not refer to an occupied slot, the
@racketidfont{-key}, @racketidfont{-value}, and
@racketidfont{-key+value} accessors return @racket[bad-index-v] (for
both results, in the case of @racket[swisstable-iterate-key+value]) if
it is provided, otherwise they raise @racket[exn:fail:contract].

In a weak or ephemeron table, the garbage collector can empty the slot
at @racket[pos] at any time, even just after
@racket[swisstable-iterate-first] or @racket[swisstable-iterate-next]
has returned @racket[pos], so provide @racket[bad-index-v] when
iterating over such a table.

@history[#:changed "9.3.42" @elem{Added the optional @racket[bad-index-v] argument.}]}

@defproc[(swisstable-stats [st swisstable?])
         (vector/c (or/c 'equal 'eqv 'eq)
                   exact-nonnegative-integer?
                   exact-nonnegative-integer?
                   exact-nonnegative-integer?
                   (or/c 'strong 'weak 'ephemeron))]{

Returns implementation statistics for @racket[st] as a vector of the
key-comparison mode, the current slot capacity, the entry count, the
current number of tombstone slots, and the key-retention mode.
Intended for testing and performance analysis; the precise values
are implementation-specific.}

@deftogether[(
@defproc[(swisstable-runtime-adapter-backend) (or/c 'cs-core 'racket)]
@defproc[(swisstable-runtime-adapter-core-available?) boolean?]
)]{

Report which backend implements swisstables in the running runtime:
@racket['cs-core] when the CS runtime-core primitives are available,
@racket['racket] for the portable pure-Racket implementation.}

@section[#:tag "swisstable-implementation"]{Implementation Notes}

A swisstable stores one control byte per slot: @racketvalfont{#xFF}
for an empty slot, @racketvalfont{#x80} for a tombstone, and
otherwise the low 7 bits of the key's mixed hash code (``H2''). A
lookup first locates a 16-byte aligned group of control bytes from
the high hash bits and matches all sixteen bytes against H2 at once,
so a full key comparison runs only on slots whose H2 byte already
agrees --- about a 1/128 false-positive rate.

On the CS runtime, all control-byte scanning happens in runtime-kernel
C probe loops that use SSE2 or NEON group matching where available.
For @racket[eq?]-based tables (and fixnum or character keys in
@racket[eqv?]-based tables, where @racket[eqv?] coincides with
@racket[eq?]), the entire probe including key comparison is a single
C call. For @racket[equal?]-based tables and other @racket[eqv?]
keys, a C candidate iterator yields H2-matching slots in probe order
while the (possibly user-defined) comparison runs in Racket between
steps; the iterator's resume state is a single immediate value, so a
comparison that touches the same table cannot corrupt an ongoing
scan. The C loops perform no allocation and cannot trigger a garbage
collection mid-probe. This state encoding bounds a table's capacity
to @racket[(expt 2 28)] slots.

Groups are probed in a triangular sequence, capacity is a power of
two, and the load factor is bounded by 7/8 counting tombstones;
removing an entry whose group still has an empty slot reverts the
slot to empty instead of leaving a tombstone.

Because Racket hash codes are stable across garbage collections, the
table layout never depends on object addresses, and a swisstable is
never rehashed by the collector; for a strong table, the two flat
arrays also present only two objects to the garbage collector
regardless of entry count.

A weak or ephemeron swisstable stores one collector-managed pair per
entry in the key slot --- a weak pair or an ephemeron pair carrying
the value --- and the collector clears a dead entry by rewriting the
pair contents, never the control bytes, so all probing machinery is
unaffected. When the table was created with
@racket[current-swisstable-collector-count] as @racket[#t], the value
slot of such an entry holds a second collector-managed object that
refers to the table's count of entries whose keys have been
reclaimed; it is the kind of object that the built-in
@racket[eq?]-based tables use for an entry, and after a collection the
collector adds to that count for each one whose key it has reclaimed,
so an insertion here writes no count at all. Dead
entries are reclaimed lazily: tables sweep when a counting,
iteration-starting, or mutating operation first runs after
a collection and the count says that an entry has died. A table that
was created with the parameter as @racket[#f] (the default) and a
table on a runtime other than CS have no such object; they sweep to
count. Note that for keys that are not fixnums, symbols,
characters, or numbers, @racket[eq?]-based hashing consults a global
registry, which can dominate lookup cost regardless of table
representation.}
