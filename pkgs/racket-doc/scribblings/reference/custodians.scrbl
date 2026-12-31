#lang scribble/doc
@(require "mz.rkt"
          (for-label racket/async-channel))

@(define eventspaces @tech[#:doc '(lib "scribblings/gui/gui.scrbl")]{eventspaces})

@title[#:tag "custodians"]{Custodians}

See @secref["custodian-model"] for basic information on the Racket
custodian model.

@defproc[(custodian? [v any/c]) boolean?]{

Returns @racket[#t] if @racket[v] is a @tech{custodian} value,
@racket[#f] otherwise.}


@defproc[(make-custodian [cust (and/c custodian? (not/c custodian-shut-down?))
                               (current-custodian)])
         custodian?]{

Creates a new custodian that is subordinate to @racket[cust]. When
@racket[cust] is directed (via @racket[custodian-shutdown-all]) to
shut down all of its managed values, the new subordinate custodian is
automatically directed to shut down its managed values as well.}

@defproc[(make-memory-region-custodian [cust (and/c custodian? (not/c custodian-shut-down?))
                                             (current-custodian)])
         custodian?]{

Like @racket[make-custodian], but the new custodian also has its own
@deftech{memory region}. Memory that is allocated by a thread or future
created while the new custodian is current, or by one created that way
under a subordinate custodian, is counted in the region. A subordinate
custodian shares the region of its custodian, unless it is created by
@racket[make-memory-region-custodian] itself.

Garbage collection keeps objects in their region, with one exception:
a major collection moves an object that is reachable only through
objects of other regions to the region of such an object, preferring
the region that was created first (so a custodian higher in the
custodian tree takes first). For example, data that a host thread
allocates and that only a thread in a region keeps moves to that
region. Only plain data moves (pairs, vectors, strings, byte strings,
boxes, structures, and numbers); procedures, continuations, ports, and
other objects stay where they were allocated, and a constant in
compiled code does not move to the code's region. An object that is in no
region never takes a region's object, so code in a region cannot shed
its memory by storing data into an object that it reaches but did not
allocate; a host that shares a mutable object with such code can
allocate the object with @racket[call-with-memory-region], so that what
the code stores there counts toward the code's region either way. A
reference from the stack of the thread that is running when the
collection starts keeps an object in its own region; the object can
move at a later major collection.

For a custodian with its own region, @racket[(current-memory-use cust)]
reports the memory in the custodian's region and in the regions of its
subordinate custodians, without a garbage collection. Unlike the
accounting described for @racket[custodian-limit-memory], it counts
memory where it was allocated, and it includes garbage that has not been
collected yet.

Memory limits on a custodian with its own region (see
@racket[custodian-limit-memory] and @racket[custodian-set-memory-limit!])
are checked against the same count: when allocation takes the region
past the custodian's smallest armed limit, a garbage collection of the
region (and of recently allocated objects elsewhere) is triggered right
away; if the region is still past the limit, a major garbage collection
follows, and every armed limit that the region still reaches after it
fires. The point where a limit fires thus
depends on the custodian's allocation and not on when other garbage
collections happen; it can be past the limit by the memory that the
custodian's threads allocate before the collection starts. A collection
of a region alone leaves the region's older objects where they are, so
that the tables and sets that hash on an object's address keep working;
it therefore reclaims only the memory of a region's parts that hold
nothing live, and a region whose dead objects are mixed in among live
ones of the same age is brought back under its limit by the major
collection that follows instead. If
@racket[cust] is in a region (its own or one that it shares with its
custodian), the new region is a subregion of it: its memory also counts
toward that region and its limits.

A thread allocates in the region of the custodian that is current when
the thread is created; @racket[thread-resume] with another custodian
does not change its region. Memory that the run-time system allocates on
behalf of all threads, such as for scheduling, is in no region. See
also @racket[call-with-memory-region].

After @racket[cust] is shut down, @racket[(current-memory-use cust)]
reports @racket[0]. The region ends once nothing can allocate in it:
when its custodian is shut down or unreachable, and the threads that
allocate in it or in its subregions have terminated. Memory that is
still reachable then counts toward the region that the ended region was
a subregion of, if any.

@history[#:added "9.3.16"]}

@defproc[(call-with-memory-region [cust custodian?] [thunk (-> any)]) any]{

Calls @racket[thunk] with the current thread allocating in the
@tech{memory region} of @racket[cust], and returns the results of
@racket[thunk]. Use it when code does work on behalf of code that it
runs under @racket[cust], such as parsing input for it, so that the
memory counts toward @racket[cust]'s region and its limits.

The current custodian must be @racket[cust] or manage it; otherwise,
the @exnraise[exn:fail:contract]. When control leaves @racket[thunk]
(normally, by an exception, or through a continuation jump), the thread
allocates in its previous region again. Threads and futures created by
@racket[thunk] allocate in the region of their own custodian.

@history[#:added "9.3.16"]}


@defproc[(custodian-shutdown-all [cust custodian?]) void?]{

@margin-note{In @racketmodname[racket/gui/base],
             @|eventspaces| managed by @racket[cust] are also
             shut down.}

Closes all @tech{file-stream ports}, @tech{TCP ports}, @tech{TCP
listeners}, and @tech{UDP sockets} that are managed by @racket[cust]
(and its subordinates), and empties all @tech{custodian box}es
associated with @racket[cust] (and its subordinates). It also removes
@racket[cust] (and its subordinates) as managers of all threads; when
a thread has no managers, it is killed (or suspended; see
@racket[thread/suspend-to-kill]) If the current thread is to be
killed, all other shut-down actions take place before killing the
thread.

If @racket[cust] is already shut down, then
@racket[custodian-shutdown-all] has no effect. When a custodian is
shut down and it has subordinate custodians, the subordinates are not
only shut down, they no longer count as subordinates.}


@defproc[(custodian-shut-down? [cust custodian?]) boolean?]{

Returns @racket[#t] if @racket[cust] has been shut down with
@racket[custodian-shutdown-all] or if it was a subordinate of a
custodian that is shut down, @racket[#f] otherwise.

@history[#:added "6.11.0.5"]}


@defproc[(custodian-shutdown-reason [cust custodian?])
         (or/c #f 'memory 'explicit 'parent)]{

Reports why @racket[cust] was shut down:

@itemlist[

 @item{@racket[#f] --- @racket[cust] has not been shut down.}

 @item{@racket['memory] --- a memory limit registered with
       @racket[custodian-limit-memory] or
       @racket[custodian-set-memory-limit!] named @racket[cust] as the
       custodian to shut down.}

 @item{@racket['explicit] --- @racket[cust] was passed to
       @racket[custodian-shutdown-all].}

 @item{@racket['parent] --- a custodian that manages @racket[cust]
       was shut down (for any reason), or @racket[cust] was shut down
       because Racket or its @tech{place} is exiting.}

]

@history[#:added "9.3.15"]}


@defparam[current-custodian cust custodian?]{

@margin-note{Custodians also manage @|eventspaces|
             from @racketmodname[racket/gui/base].}

A @tech{parameter} that determines a custodian that assumes responsibility
for newly created threads, @tech{file-stream ports}, TCP ports,
@tech{TCP listeners}, @tech{UDP sockets}, and @tech{byte converters}.}


@defproc[(custodian-managed-list [cust custodian?] [super custodian?]) list?]{

Returns a list of immediately managed objects (not including
@tech{custodian box}es) and subordinate custodians for @racket[cust],
where @racket[cust] is itself subordinate to @racket[super] (directly
or indirectly). If @racket[cust] is not strictly subordinate to
@racket[super], the @exnraise[exn:fail:contract].

If @racket[cust] has been shut down, the result is @racket['()]. If
@racket[cust] was a subordinate of a custodian that was shut
down, then it cannot be a subordinate of @racket[super].}


@defproc[(custodian-memory-accounting-available? [kind (or/c #f symbol?) #f]) boolean?]{

@margin-note{Memory accounting is normally available, but not in
the @tech{CGC} implementation.}

Returns @racket[#t] if Racket is compiled with support for the
@racket[kind] of memory accounting, @racket[#f] otherwise:

@itemlist[

 @item{@racket[#f] --- per-custodian memory accounting, as for
       @racket[custodian-limit-memory].}

 @item{@racket['region] --- @tech{memory regions} (see
       @racket[make-memory-region-custodian] and
       @racket[call-with-memory-region]), which are available in the
       @tech{CS} implementation.}

]

The result is @racket[#f] for any other symbol, so that a program can
test for a kind of accounting that a later version may add.

@history[#:changed "9.3.17" @elem{Added the optional @racket[kind] argument.}]}


@defproc[(custodian-require-memory [limit-cust custodian?]
                                   [need-amt exact-nonnegative-integer?]
                                   [stop-cust custodian?]) void?]{

Registers a required-memory check if Racket is compiled with
support for per-custodian memory accounting, otherwise the
@exnraise[exn:fail:unsupported].

If a check is registered, and if Racket later reaches a state after
garbage collection (see @secref["gc-model"]) where allocating
@racket[need-amt] bytes charged to @racket[limit-cust] would fail or
trigger some shutdown, then @racket[stop-cust] is shut down.

The @racket[stop-cust] must be a subordinate custodian of
@racket[limit-cust].}


@defproc[(custodian-limit-memory [limit-cust custodian?]
                                 [limit-amt exact-nonnegative-integer?]
                                 [stop-cust custodian? limit-cust]
                                 [action (or/c 'shutdown 'suspend) 'shutdown]) void?]{

Registers a limited-memory check if Racket is compiled with
support for per-custodian memory accounting, otherwise the
@exnraise[exn:fail:unsupported].

If a check is registered, and if Racket later reaches a state
after garbage collection (see @secref["gc-model"]) where
@racket[limit-cust] owns more than @racket[limit-amt] bytes, then
@racket[stop-cust] is shut down, or, if @racket[action] is
@racket['suspend], @racket[stop-cust] is suspended as by
@racket[custodian-suspend-all] and is not shut down: its
@tech{custodian box}es keep their values, its ports stay open, and
its other limits stay in place. A host can then raise the limit with
@racket[custodian-set-memory-limit!] and continue with
@racket[custodian-resume-all], or reclaim with
@racket[custodian-shutdown-all]. The event from
@racket[custodian-limit-evt] reports either kind of trigger.

A limit triggers at most once. After it triggers, it remains
registered with @racket[limit-cust], but disarmed: see
@racket[custodian-memory-limits]. Use
@racket[custodian-set-memory-limit!] to replace or re-arm a limit.

@margin-note{A custodian's limit is checked only after a garbage
             collection, except that it may also be checked during
             certain large allocations that are individually larger
             than the custodian's limit. A single garbage collection
             may shut down multiple custodians, even if shutting down
             only one of the custodians would have reduced memory use
             for other custodians.}

While a @racket['suspend] limit is armed, Racket schedules the
collections that check it according to the limit, not only according
to the size of the whole heap: if the custodian used @racket[_use] bytes at the last
check, the next check happens once memory use has grown by about
@racket[(- limit-amt _use)] bytes, and at most by
@racket[(max (* 16 1024 1024) (quotient limit-amt 10))] bytes when
@racket[_use] is close to @racket[limit-amt]. A limit is therefore
noticed when @racket[limit-cust] owns at most about that much more
than @racket[limit-amt] bytes, at the cost of more frequent major
collections while a custodian's use grows near its limit. When several
@tech{places} or @tech{parallel threads} allocate at the same time,
each can add up to about 8 megabytes more before the check. Growth is
estimated as the sum of the increases of memory use from the end of
one garbage collection to the end of the next since the last check,
and the check follows right after the collection that sees enough
growth; objects that die before a collection do not count, so a
program that allocates only short-lived objects does not cause checks
even when a custodian's use is just below its limit. When a collection
frees memory that other code no longer uses, growth in the same period
is reduced by that amount, which can delay the check by up to the
memory allocated in that period. Each
check is a major collection of the whole heap, so a program whose
heap is large compared to the limit, and whose limited code allocates
data that survives a minor collection, can spend much more time in
collections. A @racket['shutdown] limit does not schedule collections:
it is checked only at collections that happen anyway, which are
scheduled according to the size of the whole heap, so
@racket[limit-cust] can own considerably more than
@racket[limit-amt] bytes before the limit is noticed.

For reliable shutdown, @racket[limit-amt] for
@racket[custodian-limit-memory] must be much lower than the total
amount of memory available (minus the size of memory that is
potentially used and not charged to @racket[limit-cust]). Moreover, if
individual allocations that are initially charged to
@racket[limit-cust] can be arbitrarily large, then @racket[stop-cust]
must be the same as @racket[limit-cust], so that excessively large
immediate allocations can be rejected with an
@racket[exn:fail:out-of-memory] exception. For a @racket['suspend]
limit, such an allocation instead triggers the limit and suspends
@racket[limit-cust] before the allocation; when the allocating thread
is resumed, the allocation is checked again against the limits in
place at that time.

@margin-note{New memory allocation will be accounted to the running
 @seclink["threads"]{thread}'s managing custodian. In other words, a custodian's limit applies
 only to the allocation made by the threads that it manages.
 See also @racket[call-in-nested-thread] for a simpler setup.}

@examples[
 (require racket/async-channel)
 (define ch (make-async-channel))
 (eval:alts
  (parameterize ([current-custodian (make-custodian)])
    (thread-wait
     (thread
      (λ ()
        (with-handlers ([exn:fail:out-of-memory?
                         (λ (e) (async-channel-put ch e))])
          (custodian-limit-memory (current-custodian) (* 1024 1024))
          (make-bytes (* 4 1024 1024))
          (async-channel-put ch "Not OK")))))
    (async-channel-get ch))
   (exn:fail:out-of-memory "out of memory" (current-continuation-marks)))
 (define cust (make-custodian))
 (eval:alts
   (with-handlers ([exn:fail:out-of-memory?
                    (λ (e) (error "Caught OOM exn"))])
     (call-in-nested-thread
      (λ ()
        (custodian-limit-memory cust (* 1024 1024))
        (make-bytes (* 4 1024 1024))
        "Not OK")
      cust))
   (eval:error
    (error "Caught OOM exn")))
 ]

@examples[
 #:label "Non-examples:"
 (eval:alts
  (parameterize ([current-custodian (make-custodian)])
    (custodian-limit-memory (current-custodian) (* 1024 1024))
    (code:comment @#,elem{Allocation of @racket[make-bytes] is charged to the current thread's})
    (code:comment @#,elem{managing custodian, not the new custodian.})
    (make-bytes (* 4 1024 1024))
    "Not OK")
   "Not OK")
 ]
}

@defproc[(custodian-set-memory-limit! [cust custodian?]
                                      [amount (or/c #f exact-nonnegative-integer?)]
                                      [action (or/c 'shutdown 'suspend) 'shutdown]
                                      [stop-cust custodian? cust])
         void?]{

Replaces the memory limits registered with @racket[cust] that stop
@racket[stop-cust]: all of them, armed or not, are removed, and if
@racket[amount] is not @racket[#f], a single armed limit of
@racket[amount] bytes is added. A limit that has triggered can be
re-armed this way, and the limit can be raised as well as lowered;
if @racket[amount] is @racket[#f], the limits are only removed.
Limits are checked as for @racket[custodian-limit-memory].

The @tech{current custodian} must be a strict superior of
@racket[cust] (i.e., @racket[cust] must be subordinate to it), so
that code running under @racket[cust] cannot lift its own limits;
otherwise, the @exnraise[exn:fail:contract]. If @racket[cust] is
already shut down, @racket[custodian-set-memory-limit!] has no effect;
if @racket[stop-cust] is shut down, the limits that stop it are removed
and no limit is added.

@history[#:added "9.3.15"]}


@defproc[(custodian-memory-limits [cust custodian?])
         (listof (list/c exact-nonnegative-integer?
                         (or/c 'shutdown 'suspend)
                         (or/c custodian? #f)
                         boolean?))]{

Returns the memory limits registered with @racket[cust], most
recently registered first. Each limit is reported as a list of its
size in bytes, its action, the custodian it stops, and whether it is
still armed (@racket[#f] after it has triggered). The custodian that a
limit stops is reported only if the @tech{current custodian} is that
custodian or one of its superiors, and as @racket[#f] otherwise, so
that code running under a limited custodian cannot obtain a superior
custodian that a limit stops. The result is
@racket['()] after @racket[cust] is shut down. Like the limits that
it reports, this procedure is available in the @tech{CS}
implementation.

@history[#:added "9.3.15"]}


@defproc[(custodian-suspend-all [cust custodian?]) void?]{

Suspends all threads managed by @racket[cust] and its subordinates,
without shutting down @racket[cust]. A thread that is suspended this
way stops at a point where it could be swapped out, like a thread
suspended with @racket[thread-suspend], so it holds no locks of the
runtime system; @racket[sync] on the thread, @racket[thread-dead?],
@racket[kill-thread], and @racket[custodian-shutdown-all] all work as
usual. Threads created later under @racket[cust] or a subordinate
start out suspended. A suspended thread does not accumulate CPU time.

A thread is suspended by @racket[custodian-suspend-all] only if all
of its managing custodians (see @racket[thread-resume]) are
suspended. This suspension is independent of @racket[thread-suspend]:
@racket[thread-resume] does not resume a thread whose custodians are
suspended, and @racket[custodian-resume-all] does not resume a thread
that was suspended with @racket[thread-suspend]. Threads in other
@tech{places} and @tech{futures} that are already running are not
suspended. If the current thread is suspended, then
@racket[custodian-suspend-all] returns only after it is resumed.

While @racket[cust] is suspended, it and the threads that it
suspends are retained, unlike a thread suspended with
@racket[thread-suspend], which can be reclaimed when it is otherwise
unreachable; they are released when @racket[cust] is resumed or shut
down.

Suspending an already suspended custodian has no effect. The
@tech{current custodian} must be @racket[cust] or one of its
superiors, and @racket[cust] must have a superior (so that it can be
resumed), otherwise the @exnraise[exn:fail:contract]. For the same
reason, a @racket['suspend] limit cannot stop a custodian without a
superior.

@history[#:added "9.3.15"]}


@defproc[(custodian-resume-all [cust custodian?]) void?]{

Reverses @racket[custodian-suspend-all] for @racket[cust]: threads
whose managing custodians are no longer all suspended continue,
unless they are also suspended with @racket[thread-suspend].

The @tech{current custodian} must be a strict superior of
@racket[cust], so that code running under @racket[cust] cannot resume
itself; otherwise, the @exnraise[exn:fail:contract].

@history[#:added "9.3.15"]}


@defproc[(custodian-suspended? [cust custodian?]) boolean?]{

Returns @racket[#t] if @racket[cust] or one of its superiors is
suspended with @racket[custodian-suspend-all], @racket[#f] otherwise,
including when @racket[cust] is shut down.

@history[#:added "9.3.15"]}


@defproc[(custodian-limit-evt [cust custodian?]
                              [subordinates? any/c #f])
         evt?]{

Returns a @tech{synchronizable event} that is ready while a memory
limit registered with @racket[cust], or, if @racket[subordinates?] is
true, with one of its live subordinates, has triggered and has not
been replaced or re-armed with @racket[custodian-set-memory-limit!].
After @racket[cust] is shut down, the event stays ready if one of
those limits ever triggered. By default, the event covers only
@racket[cust]'s own limits: since the event is level-triggered, a
pending trigger in a subordinate, including one that code running
under @racket[cust] set up for itself, would otherwise keep it ready.

The event's @tech{synchronization result} describes the most recent
trigger as
@racket[(vector 'memory _used _limit _stop-cust)], where @racket[_used]
is the memory use in bytes that was found to exceed the limit,
@racket[_limit] is the limit in bytes, and @racket[_stop-cust] is the
custodian that was suspended or shut down. The event becomes ready
only after that custodian is suspended or shut down.

@history[#:added "9.3.15"]}


@defproc[(make-custodian-box [cust custodian?] [v any/c]) custodian-box?]{

Returns a @tech{custodian box} that contains @racket[v] as long as
@racket[cust] has not been shut down. If @racket[cust] is already
shut down, the custodian box's value is immediately removed.

A @tech{custodian box} is a @tech{synchronizable event} (see @secref["sync"]).
The @tech{custodian box} becomes ready when its custodian is shut down;
@resultItself{@tech{custodian box}}.

For memory accounting (see @racket[custodian-limit-memory]), the
content of a custodian box is charged to @racket[cust], even when the
box itself is also reachable from a value or thread that is charged to
a superior of @racket[cust]. Holding data for code that runs under
@racket[cust] in a custodian box is therefore a way to keep that data
counted against @racket[cust]'s limits; see also
@racket[custodian-account-root!].}


@defproc[(custodian-box? [v any/c]) boolean?]{

Returns @racket[#t] if @racket[v] is a @tech{custodian box} produced
by @racket[make-custodian-box], @racket[#f] otherwise.}


@defproc[(custodian-box-value [cb custodian-box?]) any]{

Returns the value in the given @tech{custodian box}, or @racket[#f] if
the value has been removed.}


@defproc[(custodian-account-root! [cust custodian?]
                                  [v (not/c (or/c custodian? place?))])
         void?]{

Directs memory accounting to charge @racket[v], and the values
reachable from it that are not charged to a subordinate of
@racket[cust], to @racket[cust], even when @racket[v] is also
reachable from a value or thread that is charged to a superior of
@racket[cust]. Ordinarily, a value that is reachable from several
custodians' threads and values is charged to the most superior of
them. This applies to a @racket[v] that refers to other values, such
as a pair, vector, box, hash table, structure, or procedure; a value
without references to other values, such as a byte string, is
charged to whichever custodian reaches it first.

Unlike a @tech{custodian box}, @racket[cust] does not retain
@racket[v]: the registration is dropped when @racket[v] is otherwise
unreachable, and it ends when @racket[cust] is shut down. If
@racket[cust] is already shut down, the
@exnraise[exn:fail:contract].

@history[#:added "9.3.15"]}
