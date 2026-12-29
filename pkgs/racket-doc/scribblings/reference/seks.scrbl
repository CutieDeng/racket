#lang scribble/doc
@(require "mz.rkt"
          (for-label racket/sek
                     racket/mutable-treelist
                     racket/serialize
                     racket/stream))

@(define sek-eval (make-base-eval))
@(sek-eval '(require racket/sek racket/stream))

@title[#:tag "sek"]{Seks: Transient Sequences}

A @deftech{sek} is a sequence of elements that supports efficient
access and update at either end, efficient random access by index,
and efficient concatenation and splitting. Seks are implemented as
transient chunked sequences @cite["Chargueraud26"]: elements are
stored in fixed-capacity chunks, the chunks near the two ends of the
sequence are kept at the root of a tree, and every chunk carries an
ownership tag that lets a mutable sek update it in place when no other
sequence can observe the chunk.

Seks come in two forms. An immutable @tech{sek}, provided by
@racketmodname[racket/sek], is a value: an operation such as
@racket[sek-push-back] returns a new sek while the old one remains
intact. A @deftech{mutable sek} is updated in place. The two forms
convert into each other in @math{O(1)} time for sequences longer than
a small threshold: @racket[mutable-sek-snapshot] freezes the current
contents of a mutable sek into an immutable sek, and
@racket[sek->mutable-sek] produces a mutable sek that starts out
sharing all of its storage with the immutable sek and copies a chunk
only when it is first written. This makes seks suitable as a
one-size-fits-all sequence: build or edit a sequence through its
mutable form at the speed of a mutable deque, then take snapshots
whenever a persistent value is needed.

Unless otherwise specified, the costs below are for a sek of length
@math{N} with chunk capacity @math{K} (128 elements at the leaves and
16 entries at inner levels), so @math{log_K N} is at most 5 for any
sequence that fits in memory:

@itemlist[

 @item{Pushing or popping at either end takes @math{O(1)} time when the
       operation touches only the chunk at that end, which is the
       common case, and @math{O(K log_K N)} in the worst case. A series
       of pushes and pops on a mutable sek takes amortized
       @math{O(log_K N)} time per operation.}

 @item{Accessing an element by index takes @math{O(log_K N)} time for a
       sek built without concatenation and @math{O(K log_K N)} time in
       general. Replacing an element in an immutable sek copies one
       chunk per level and takes @math{O(K log_K N)} time; replacing an
       element in a mutable sek takes @math{O(log_K N)} time once the
       chunks on the path are owned by that mutable sek.}

 @item{Concatenation and splitting take @math{O(K log_K N + log_K^2 N)}
       time.}

 @item{Traversal takes @math{O(N)} time, with a constant factor close to
       that of a vector, because elements are stored contiguously inside
       chunks.}

]

An immutable or mutable sek can be used as a single-valued
@tech{sequence} (see @secref["sequences"]); see also @racket[in-sek]
and @racket[in-mutable-sek]. An immutable sek can also be used as a
@tech{stream}. Two immutable seks are @racket[equal?] when they have
@racket[equal?] elements in the same order, and the same holds for two
mutable seks. An immutable sek is @tech{serializable} (see
@racketmodname[racket/serialize]) when its elements are serializable;
the serialized form records only the elements, it is the same on every
Racket runtime, and it is decoded by the deserializer in
@racket[(submod racket/sek deserialize)]. A mutable sek is not
serializable.

Immutable seks are safe to share between threads. Pushing onto a
shared chunk writes into an unused slot of that chunk when the slot is
free, and that claim is made with an atomic compare-and-set, so
concurrent pushes onto the same immutable sek from several threads are
safe. A mutable sek is not thread-safe: concurrent operations on the
same mutable sek must be synchronized by the program, as for any other
mutable data structure.

Unsynchronized concurrent operations on one mutable sek, whether the
threads run as coroutines or in parallel, never access memory outside
the sek's own objects, but their results are
unspecified: an operation can return a wrong element or a wrong length,
lose or duplicate elements, or raise @racket[exn:fail:contract] with a
message reporting that a concurrent modification was detected. Such a
race can also change the elements of other seks that share chunks with
the mutable sek: an immutable sek returned earlier by
@racket[mutable-sek-snapshot], the immutable sek that the mutable sek
was created from by @racket[sek->mutable-sek], and a mutable sek made
by @racket[mutable-sek-copy]. A sek that shares no chunk with the
mutable sek is not affected.

Operations that modify a mutable sek are not atomic with respect to
termination and breaks. If a thread is terminated (as with
@racket[kill-thread] or @racket[custodian-shutdown-all]) or a
@tech{break} exception is raised in it while it modifies a mutable sek,
the modification can remain partially done: the length and the elements
of the mutable sek are then unspecified, and the length can differ from
the number of elements that a traversal or
@racket[mutable-sek->list] produces. As in the case of concurrent
operations, only memory safety is guaranteed: later operations on the
mutable sek do not access memory outside the sek's own objects, and they
return an unspecified result or raise @racket[exn:fail:contract]. Seks
that share chunks with the mutable sek can be affected in the same way
as by concurrent operations. After @racket[mutable-sek-clear!], the
mutable sek is empty and can be used normally. A program that needs a
consistent sequence after a thread is terminated can keep an immutable
sek and replace it as a whole (for example, with @racket[set-box!])
after each change.

Because seks share chunks, an element can remain reachable from a sek
after it has been removed from that sek:

@itemlist[

 @item{Popping from a mutable sek clears the vacated slot only when the
       chunk at that end is owned exclusively by the mutable sek. After
       @racket[mutable-sek-snapshot] or @racket[sek->mutable-sek], the
       chunk at each end is shared, and a popped element stays
       reachable through the shared chunk until the next write to that
       end of the mutable sek copies the chunk.}

 @item{An immutable sek used as a FIFO queue, through
       @racket[sek-push-back] and @racket[sek-pop-front], keeps
       already-popped elements reachable in the chunks that successive
       versions share. The retained storage is bounded by a small
       multiple of the live size (4 to 6 times, measured). A
       @tech{mutable sek} used as a queue retains nothing that has been
       popped from it.}

 @item{@racket[sek-split] and @racket[mutable-sek-split!] produce views
       that share chunks with the original sequence, as in the
       underlying design @cite["Chargueraud26"]. Discarding one half of
       a split therefore does not release its storage until the kept
       half has copied or consumed the shared chunks; splitting a
       2000-element sequence and dropping one half keeps 96% of the
       dropped half reachable (measured). Use @racket[sek->vector] or
       @racket[sek->list] on the kept half when the discarded half must
       be released promptly.}

]

On Racket CS, the operations of @racketmodname[racket/sek] are
implemented in the runtime kernel; on other Racket runtimes, the same
operations are provided by a pure-Racket implementation with the same
observable behavior. Setting the @envvar{PLT_SEK_FALLBACK} environment
variable to a non-empty value before @racketmodname[racket/sek] is
instantiated forces the pure-Racket implementation on Racket CS as
well, which is intended for testing.

@note-lib[racket/sek #:use-sources (racket/sek)]

@history[#:added "9.3.19"]

@examples[
#:eval sek-eval
(define s (sek 1 2 3))
(sek-push-front s 0)
(sek-append s (sek 4 5))
(sek-split (sek-append s s) 4)
(for/list ([x (in-sek s)]) (* x 10))
(define m (sek->mutable-sek s))
(mutable-sek-push-back! m 4)
(mutable-sek-set! m 0 'one)
(values s m (mutable-sek-snapshot m))
]

@section[#:tag "sek-immutable"]{Immutable Seks}

@defproc[(sek? [v any/c]) boolean?]{

Returns @racket[#t] if @racket[v] is an immutable @tech{sek},
@racket[#f] otherwise.}

@defproc[(sek [v any/c] ...) sek?]{

Returns a sek whose elements are the @racket[v]s in order. This
operation takes @math{O(N)} time.}

@defthing[empty-sek sek?]{

The empty sek.}

@defproc[(sek-empty? [s sek?]) boolean?]{

Returns @racket[#t] if @racket[s] has no elements, @racket[#f]
otherwise.}

@defproc[(sek-length [s sek?]) exact-nonnegative-integer?]{

Returns the number of elements in @racket[s] in @math{O(1)} time.}

@defproc[(sek-ref [s sek?] [pos exact-nonnegative-integer?]) any/c]{

Returns the element of @racket[s] at index @racket[pos], counting
from 0. The @exnraise[exn:fail:contract] if @racket[pos] is not less
than the length of @racket[s].

@examples[
#:eval sek-eval
(sek-ref (sek 'a 'b 'c) 1)
]}

@defproc[(sek-set [s sek?] [pos exact-nonnegative-integer?] [v any/c]) sek?]{

Returns a sek like @racket[s] but with @racket[v] at index
@racket[pos].

@examples[
#:eval sek-eval
(sek-set (sek 'a 'b 'c) 1 'x)
]}

@deftogether[(
@defproc[(sek-first [s sek?]) any/c]
@defproc[(sek-last [s sek?]) any/c]
)]{

Returns the first or last element of @racket[s], which must be
non-empty.}

@defproc[(sek-rest [s sek?]) sek?]{

Returns a sek with all but the first element of @racket[s], which
must be non-empty.}

@deftogether[(
@defproc[(sek-push-front [s sek?] [v any/c]) sek?]
@defproc[(sek-push-back [s sek?] [v any/c]) sek?]
)]{

Returns a sek like @racket[s] but with @racket[v] added at the front
or at the back.

@examples[
#:eval sek-eval
(sek-push-front (sek 2 3) 1)
(sek-push-back (sek 2 3) 4)
]}

@deftogether[(
@defproc[(sek-pop-front [s sek?]) (values any/c sek?)]
@defproc[(sek-pop-back [s sek?]) (values any/c sek?)]
)]{

Returns the first or last element of @racket[s] together with a sek
containing the remaining elements. The sek @racket[s] must be
non-empty.

@examples[
#:eval sek-eval
(sek-pop-front (sek 1 2 3))
(sek-pop-back (sek 1 2 3))
]}

@defproc[(sek-append [s sek?] ...) sek?]{

Returns a sek with the elements of the @racket[s]s in order.

@examples[
#:eval sek-eval
(sek-append (sek 1 2) (sek 3) (sek 4 5))
]}

@defproc[(sek-split [s sek?] [pos exact-nonnegative-integer?])
         (values sek? sek?)]{

Returns two seks: the first @racket[pos] elements of @racket[s] and
the remaining elements. The index @racket[pos] must be no greater than
the length of @racket[s].

@examples[
#:eval sek-eval
(sek-split (sek 1 2 3 4) 1)
]}

@deftogether[(
@defproc[(sek-take [s sek?] [n exact-nonnegative-integer?]) sek?]
@defproc[(sek-drop [s sek?] [n exact-nonnegative-integer?]) sek?]
@defproc[(sek-take-right [s sek?] [n exact-nonnegative-integer?]) sek?]
@defproc[(sek-drop-right [s sek?] [n exact-nonnegative-integer?]) sek?]
@defproc[(sek-sublist [s sek?]
                      [start exact-nonnegative-integer?]
                      [end exact-nonnegative-integer?])
         sek?]
)]{

Returns a sek like @racket[s] but with only the first @racket[n]
elements, without the first @racket[n] elements, with only the last
@racket[n] elements, without the last @racket[n] elements, or with
only the elements from index @racket[start] (inclusive) to index
@racket[end] (exclusive), respectively. The @exnraise[exn:fail:contract]
if @racket[n] is greater than the length of @racket[s], or if
@racket[start] is greater than @racket[end] or @racket[end] is greater
than the length of @racket[s].

@examples[
#:eval sek-eval
(sek-take (sek 1 2 3 4) 3)
(sek-drop (sek 1 2 3 4) 3)
(sek-take-right (sek 1 2 3 4) 3)
(sek-drop-right (sek 1 2 3 4) 3)
(sek-sublist (sek 1 2 3 4) 1 3)
]}

@deftogether[(
@defproc[(sek-insert [s sek?] [pos exact-nonnegative-integer?] [v any/c]) sek?]
@defproc[(sek-delete [s sek?] [pos exact-nonnegative-integer?]) sek?]
)]{

Returns a sek like @racket[s] but with @racket[v] inserted before
index @racket[pos], or with the element at index @racket[pos]
removed. These operations are implemented with a split and a
concatenation.

@examples[
#:eval sek-eval
(sek-insert (sek 1 3) 1 2)
(sek-delete (sek 1 2 3) 1)
]}

@deftogether[(
@defproc[(sek-map [s sek?] [proc (any/c . -> . any/c)]) sek?]
@defproc[(sek-for-each [s sek?] [proc (any/c . -> . any)]) void?]
@defproc[(sek-fold [s sek?] [proc (any/c any/c . -> . any/c)] [init any/c]) any/c]
@defproc[(sek-filter [s sek?] [pred (any/c . -> . any/c)]) sek?]
@defproc[(sek-reverse [s sek?]) sek?]
)]{

Traversal operations over the elements of @racket[s] in order, each
taking @math{O(N)} time. The procedure @racket[sek-fold] calls
@racket[proc] with an element and the accumulated value so far,
starting from @racket[init].

@examples[
#:eval sek-eval
(sek-map (sek 1 2 3) add1)
(sek-fold (sek 1 2 3) cons '())
(sek-filter (sek 1 2 3 4) even?)
(sek-reverse (sek 1 2 3))
]}

@deftogether[(
@defproc[(sek-member? [s sek?] [v any/c] [eql? (any/c any/c . -> . any/c) equal?]) boolean?]
@defproc[(sek-index-of [s sek?] [v any/c] [eql? (any/c any/c . -> . any/c) equal?])
         (or/c exact-nonnegative-integer? #f)]
)]{

Checks each element of @racket[s] with @racket[eql?] and @racket[v]
(with @racket[v] the second argument) until the result is a true
value. The procedure @racket[sek-member?] then returns @racket[#t],
and @racket[sek-index-of] returns the index of that element. If no
such element is found, the result is @racket[#f]. The @racket[eql?]
argument must be a procedure that accepts two arguments. For a
constant-time @racket[eql?], these operations take @math{O(N)} time.

@examples[
#:eval sek-eval
(define items (sek 1 "a" 'apple))
(sek-member? items "a")
(sek-member? items 1.0 =)
(sek-index-of items 'apple)
(sek-index-of items 'unicorn)
]}

@defproc[(sek-find [s sek?] [pred (any/c . -> . any/c)]) any/c]{

Checks each element of @racket[s] with @racket[pred] until the result
is a true value, and then returns that element. If no such element is
found, the result is @racket[#f]. For a constant-time @racket[pred],
this operation takes @math{O(N)} time.

@examples[
#:eval sek-eval
(sek-find (sek 1 "a" 'apple) string?)
(sek-find (sek 1 "a" 'apple) vector?)
]}

@defproc[(sek-sort [s sek?]
                   [less-than? (any/c any/c . -> . any/c)]
                   [#:key key (or/c #f (any/c . -> . any/c)) #f]
                   [#:cache-keys? cache-keys? boolean? #f])
         sek?]{

Like @racket[sort], but operates on a @tech{sek} to produce a sorted
sek. Sorting takes @math{O(N log N)} time.

@examples[
#:eval sek-eval
(sek-sort (sek "x" "a" "q") string<?)
(sek-sort (sek 3 1 2) < #:key -)
]}

@deftogether[(
@defproc[(list->sek [lst list?]) sek?]
@defproc[(vector->sek [vec vector?]) sek?]
@defproc[(sequence->sek [seq sequence?]) sek?]
@defproc[(sek->list [s sek?]) list?]
@defproc[(sek->vector [s sek?]) vector?]
)]{

Conversions between seks and lists, vectors, or arbitrary
@tech{sequences}, each taking @math{O(N)} time.}

@defproc[(in-sek [s sek?]) sequence?]{

Returns a @tech{sequence} that produces the elements of @racket[s] in
order. An @racket[in-sek] application can provide better performance
for sek iteration when it appears directly in a @racket[for] clause,
where the iteration walks the chunks of @racket[s] without allocating
per element.

@examples[
#:eval sek-eval
(for/list ([x (in-sek (sek 1 2 3))]) (* x x))
]}

@deftogether[(
@defform[(for/sek (for-clause ...) body-or-break ... body)]
@defform[(for*/sek (for-clause ...) body-or-break ... body)]
)]{

Like @racket[for/list] and @racket[for*/list], but the result is a
sek. The sek is built through a @tech{mutable sek} and frozen with
@racket[mutable-sek-snapshot] at the end, so building a sek of
@math{N} elements takes @math{O(N)} time.

@examples[
#:eval sek-eval
(for/sek ([i 5]) (* i i))
]}

@section[#:tag "sek-mutable"]{Mutable Seks}

@defproc[(mutable-sek? [v any/c]) boolean?]{

Returns @racket[#t] if @racket[v] is a @tech{mutable sek},
@racket[#f] otherwise.}

@deftogether[(
@defproc[(mutable-sek [v any/c] ...) mutable-sek?]
@defproc[(make-mutable-sek [n exact-nonnegative-integer?] [v any/c #f]) mutable-sek?]
)]{

Returns a fresh mutable sek whose elements are the @racket[v]s in
order, or @racket[n] copies of @racket[v].

@examples[
#:eval sek-eval
(mutable-sek 1 2 3)
(make-mutable-sek 3)
(make-mutable-sek 2 'x)
]}

@deftogether[(
@defproc[(mutable-sek-empty? [m mutable-sek?]) boolean?]
@defproc[(mutable-sek-length [m mutable-sek?]) exact-nonnegative-integer?]
@defproc[(mutable-sek-ref [m mutable-sek?] [pos exact-nonnegative-integer?]) any/c]
@defproc[(mutable-sek-first [m mutable-sek?]) any/c]
@defproc[(mutable-sek-last [m mutable-sek?]) any/c]
)]{

Like @racket[sek-empty?], @racket[sek-length], @racket[sek-ref],
@racket[sek-first], and @racket[sek-last], but for a mutable sek.}

@defproc[(mutable-sek-set! [m mutable-sek?] [pos exact-nonnegative-integer?] [v any/c]) void?]{

Replaces the element of @racket[m] at index @racket[pos] with
@racket[v]. The chunk holding the element is updated in place when it
is owned by @racket[m], and copied first otherwise; after the copy,
further updates to the same chunk are in place.}

@deftogether[(
@defproc[(mutable-sek-push-front! [m mutable-sek?] [v any/c]) void?]
@defproc[(mutable-sek-push-back! [m mutable-sek?] [v any/c]) void?]
@defproc[(mutable-sek-pop-front! [m mutable-sek?]) any/c]
@defproc[(mutable-sek-pop-back! [m mutable-sek?]) any/c]
)]{

Adds @racket[v] at the front or back of @racket[m], or removes and
returns the first or last element of @racket[m], which must be
non-empty. When the chunk at that end is owned exclusively by
@racket[m], the popped slot is cleared, so the removed element is no
longer reachable from @racket[m]; when the chunk is shared with a
snapshot or with the immutable sek that @racket[m] was created from,
the element stays reachable through the shared chunk until the next
write to that end of @racket[m]; see the discussion of memory
behavior in @secref["sek"].

@examples[
#:eval sek-eval
(define q (mutable-sek))
(mutable-sek-push-back! q 'a)
(mutable-sek-push-back! q 'b)
(mutable-sek-push-front! q 'z)
q
(mutable-sek-pop-front! q)
(mutable-sek-pop-back! q)
q
]}

@defproc[(mutable-sek-append! [m mutable-sek?] [src mutable-sek?]) void?]{

Moves all elements of @racket[src] to the end of @racket[m], leaving
@racket[src] empty. Emptying @racket[src] is what makes the move
sound: afterwards, no chunk can be updated in place through both
@racket[m] and @racket[src]. When @racket[src] and @racket[m] are the
same mutable sek, a copy of its elements is appended instead, so the
sequence is doubled, consistent with
@racket[mutable-treelist-append!].

@examples[
#:eval sek-eval
(define a (mutable-sek 1 2))
(define b (mutable-sek 3 4))
(mutable-sek-append! a b)
(values a b)
(mutable-sek-append! a a)
a
]}

@defproc[(mutable-sek-split! [m mutable-sek?] [pos exact-nonnegative-integer?]) mutable-sek?]{

Removes the elements of @racket[m] from index @racket[pos] onward and
returns them as a fresh mutable sek, leaving the first @racket[pos]
elements in @racket[m].

@examples[
#:eval sek-eval
(define c (mutable-sek 1 2 3 4))
(define d (mutable-sek-split! c 1))
(values c d)
]}

@defproc[(mutable-sek-clear! [m mutable-sek?]) void?]{

Removes all elements from @racket[m].}

@deftogether[(
@defproc[(mutable-sek-for-each [m mutable-sek?] [proc (any/c . -> . any)]) void?]
@defproc[(mutable-sek-fold [m mutable-sek?] [proc (any/c any/c . -> . any/c)] [init any/c]) any/c]
@defproc[(list->mutable-sek [lst list?]) mutable-sek?]
@defproc[(vector->mutable-sek [vec vector?]) mutable-sek?]
@defproc[(sequence->mutable-sek [seq sequence?]) mutable-sek?]
@defproc[(mutable-sek->list [m mutable-sek?]) list?]
@defproc[(mutable-sek->vector [m mutable-sek?]) vector?]
@defproc[(in-mutable-sek [m mutable-sek?]) sequence?]
@defform[(for/mutable-sek (for-clause ...) body-or-break ... body)]
@defform[(for*/mutable-sek (for-clause ...) body-or-break ... body)]
)]{

Like @racket[sek-for-each], @racket[sek-fold], @racket[list->sek],
@racket[vector->sek], @racket[sequence->sek], @racket[sek->list],
@racket[sek->vector], @racket[in-sek], @racket[for/sek], and
@racket[for*/sek], but for mutable seks. The sequence produced by
@racket[in-mutable-sek] must not be used after @racket[m] is
modified.}

@section[#:tag "sek-transient"]{Converting Between Immutable and Mutable Seks}

@defproc[(sek->mutable-sek [s sek?]) mutable-sek?]{

Returns a fresh mutable sek with the elements of @racket[s]. The
result shares all of its chunks with @racket[s], so this operation
takes @math{O(1)} time for a long sek and @math{O(N)} time for a short
one; each shared chunk is copied the first time the mutable sek writes
to it. Operations on the result never affect @racket[s], unless they
run concurrently without synchronization (see @secref["sek"]).

@examples[
#:eval sek-eval
(define base (sek 1 2 3))
(define edit (sek->mutable-sek base))
(mutable-sek-push-back! edit 4)
(mutable-sek-set! edit 0 'x)
(values base edit)
]}

@defproc[(mutable-sek-snapshot [m mutable-sek?]) sek?]{

Returns an immutable sek with the current elements of @racket[m].
This operation takes @math{O(1)} time for a long mutable sek and
@math{O(N)} time for a short one. After a snapshot, @racket[m] gives
up ownership of the chunks it shares with the result, so later
operations on @racket[m] copy a chunk before writing to it and never
affect the snapshot, unless operations on @racket[m] run concurrently
without synchronization (see @secref["sek"]).

@examples[
#:eval sek-eval
(define buf (mutable-sek 1 2 3))
(define snap (mutable-sek-snapshot buf))
(mutable-sek-push-back! buf 4)
(mutable-sek-set! buf 0 'x)
(values snap buf)
]}

@defproc[(mutable-sek-copy [m mutable-sek?]) mutable-sek?]{

Returns a fresh mutable sek with the elements of @racket[m], equivalent
to @racket[(sek->mutable-sek (mutable-sek-snapshot m))]. The two
mutable seks share storage until either of them writes to a shared
chunk.}
