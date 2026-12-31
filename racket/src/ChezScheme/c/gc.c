/* gc.c
 * Copyright 1984-2017 Cisco Systems, Inc.
 * 
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 * 
 * http://www.apache.org/licenses/LICENSE-2.0
 * 
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */

#include "sort.h"
#include "region-calc.h"
#ifndef WIN32
#include <sys/wait.h>
#endif /* WIN32 */
#include <assert.h>

#ifdef NO_REGIONS
/* This collector runs only while no memory region exists (see
   `gc_dispatch` in "gcwrapper.c"), so every object and bump area is in
   region 0 and copies skip the region check */
# undef find_gc_room
# undef find_gc_room_rgn
# undef find_gc_room_voidp
# define find_gc_room(tgc, s, g, t, n, x) find_gc_room_T(tgc, s, g, t, n, ALREADY_PTR, x)
# define find_gc_room_rgn(tgc, r, s, g, t, n, x) find_gc_room_T(tgc, s, g, t, n, ALREADY_PTR, x)
# define find_gc_room_voidp(tgc, s, g, n, x) find_gc_room_T(tgc, s, g, type_untyped, n, TO_VOIDP, x)
#endif

/* Region transfer (see "region-gc.design.md", §5.4), only in a major
   collection by "gc-ocdr.c": an object that is reachable only through
   objects of other regions moves to the region of such a referrer.
   Region 0 (no region) never claims an object, so code in a region
   cannot shed its data by storing it in an object that it reaches but
   did not allocate; an edge from region 0 is treated like a root.
   The trace first follows only edges within a region (and from roots);
   an edge from a referrer in one region to a not-yet-copied object in
   another is deferred. Then each round takes the referrer region R
   created earliest among the deferred edges, copies their targets into
   R, and sweeps; while it sweeps, an edge from an object in R copies
   its target into R directly. Regions created earlier (so never below
   a later one in the custodian tree) take first. Only plain data moves: pairs,
   vectors, strings, bytevectors, fxvectors, flvectors, boxes, records,
   and numbers; continuations, closures, code, symbols, ports, weak
   pairs, and ephemerons stay where they are, and so do objects that
   are marked in place. */
/* a test that the region checks below expect to fail */
#if defined(__GNUC__) || defined(__clang__)
# define REGION_UNLIKELY(e) __builtin_expect((e), 0)
#else
# define REGION_UNLIKELY(e) (e)
#endif

/* `sweep_region` while sweeping roots: like region 0, which takes no
   object (see `REGION_EDGE_MAYBE`) and whose pointers into regions are
   remembered when they are in the heap */
#define REGION_ROOT 0

/* Remembered sets (see "region-gc.design.md", §16.4): a pointer from a
   referrer in a generation 1 or older to an object of another real
   region is recorded in that region's set, by card or, for
   continuations and code, by object (`sweep_object`). Only collectors
   that check regions and run on one thread record; the parallel one
   makes the sets invalid.

   The collectors for collections that are neither major nor
   region-local ("gc-011r.c" and "gc-ocdl.c") defer the sets
   (`PENDING_REMSETS`): instead of checking each pointer, they note the
   cards of the objects that they sweep (only cards that hold objects,
   since the dirty sweep of a card reads it from its start or from its
   segment's first object), the dirty cards that they sweep, and the
   objects that are remembered by object (see "remset.c"). A
   region-local collection turns those into dirty cards and roots before
   it starts (`region_gc_roots`), so it records what they refer to; a
   major collection rebuilds the sets. */
#if !defined(NO_REGIONS) && !defined(ENABLE_PARALLEL) && !defined(PENDING_REMSETS) && !defined(NO_REMSETS)
# define ENABLE_REMSETS
#endif

/* While no live region has a limit, no region-local collection can
   happen, so the collectors keep no remembered sets at all
   (`NO_REMSETS`, see `gc_dispatch` in "gcwrapper.c") and make them
   invalid; a major collection by "gc-ocdr.c" makes them valid again.
   A region-local collection needs them, so only that collector does
   one (`ENABLE_REGION_GC`). */
#if defined(ENABLE_REGION_TRANSFER) && defined(ENABLE_REMSETS)
# define ENABLE_REGION_GC
#endif

#if defined(ENABLE_REGION_TRANSFER) || defined(ENABLE_REMSETS)
# define TRACK_SWEEP_REGION
#endif

#ifdef TRACK_SWEEP_REGION
/* While a major collection defers edges between regions, `defer_from`
   is the sweep region without `REGION_KEPT_BIT`, and it is 0 otherwise,
   so that the inline test of `REGION_EDGE_MAYBE` reads one field */
# ifdef ENABLE_REGION_TRANSFER
#  define SET_DEFER_FROM(r) (tgc->defer_from = (tgc->region_defer ? ((r) & ~REGION_KEPT_BIT) : 0))
# else
#  define SET_DEFER_FROM(r) (void)(r)
# endif
# define SET_SWEEP_REGION(r) do { U32 SSR = (r); tgc->sweep_region = SSR; SET_DEFER_FROM(SSR); } while (0)
/* a reference slot holds a converted value while it is relocated, so
   its edge is neither deferred nor recorded */
# define SWEEP_REGION_SAVE() region_root_save(tgc)
# define SWEEP_REGION_RESTORE(r) SET_SWEEP_REGION(r)
static U32 region_root_save(thread_gc *tgc);
#else
# define SET_SWEEP_REGION(r) do { } while (0)
# define SWEEP_REGION_SAVE() 0
# define SWEEP_REGION_RESTORE(r) (void)(r)
#endif

#ifdef ENABLE_REMSETS
static void remset_record(thread_gc *tgc, ptr *ppp, U32 r);
static void remset_note_stack(thread_gc *tgc, ptr k);
static void remset_record_moved(thread_gc *tgc, ptr *ppp, ptr pp, seginfo *tsi);
static void remset_record_slot(thread_gc *tgc, ptr *ppp);
static void remset_code_reloc(thread_gc *tgc, ptr co);
/* `ppp` refers to an object that stays where it is, in segment `tsi`.
   Region 0 has no set (see `remset_record`), so an object there, the
   common case, takes one load and test. */
/* A region-local collection never moves a static object, so a pointer
   to one is not remembered; that keeps the static objects of a region,
   which are kept (see `SWEEP_REGION_OF`), from remembering each other */
# define REMSET_OTHER_REAL(tsi) (((tsi)->region != 0) && ((tsi)->region != tgc->sweep_region) \
                                 && ((tsi)->generation != static_generation))
# define REMSET_KEPT(ppp, tsi) do {                                       \
    if (REGION_UNLIKELY(REMSET_OTHER_REAL(tsi)))                          \
      remset_record(tgc, ppp, (tsi)->region);                             \
  } while (0)
/* `ppp` was relocated from `pp`, in segment `tsi`; when an object moved
   from `tsi` to another region (`xfer_out`, which only a round of
   transfer sets, see `copy_into_region`), the new copy may be in another
   region than `tsi`, even when `tsi` is in region 0; the bit is in the
   byte with `old_space`, which relocation has just read */
# define REMSET_MOVED(ppp, pp, tsi) do {                                  \
    if (REGION_UNLIKELY(REMSET_OTHER_REAL(tsi) || (tsi)->xfer_out))      \
      remset_record_moved(tgc, ppp, pp, tsi);                             \
  } while (0)
# define SET_SWEEP_OBJECT(p) (tgc->sweep_object = (p), tgc->sweep_object_recorded = 0)
/* A region-local collection does not collect code, symbols, or
   immobile objects, so their pointers into their own region are
   remembered, too: sweeping one of them sets this bit in
   `sweep_region`, which no segment's region has */
# define REGION_KEPT_BIT ((U32)1 << 31)
# define KEPT_BIT(s, g) ((region_kept_space(s) || region_kept_generation(g)) ? REGION_KEPT_BIT : 0)
/* While a region-local collection sweeps the remembered objects of the
   collected regions, the entries of those objects in the sets of other
   regions stay (their segments are not collected), so they are not
   added again */
static IBOOL remembered_sweep;
#else
# define REMSET_KEPT(ppp, tsi) do { } while (0)
# define REMSET_MOVED(ppp, pp, tsi) do { (void)(pp); } while (0)
# define remset_record_slot(tgc, ppp) do { } while (0)
# define remset_note_stack(tgc, k) do { } while (0)
# define remset_code_reloc(tgc, co) do { } while (0)
# ifdef PENDING_REMSETS
#  define SET_SWEEP_OBJECT(p) do { ptr SWP = (p); if (SWP != (ptr)0) S_remset_pend_object(SWP); } while (0)
# else
#  define SET_SWEEP_OBJECT(p) do { } while (0)
# endif
# define REGION_KEPT_BIT 0
# define KEPT_BIT(s, g) 0
#endif

#ifdef TRACK_SWEEP_REGION
static U32 region_root_save(thread_gc *tgc) { U32 r = tgc->sweep_region; SET_SWEEP_REGION(REGION_ROOT); return r; }
#endif

#ifdef PENDING_REMSETS
/* the cards of a range of objects, of a marked segment (whose dirty
   sweep visits only marked objects), of an object, and a dirty card */
/* most ranges of copies are a few objects in the card noted last */
# define PEND_RANGE(sl, nl) do {                                         \
    if ((((uptr)TO_PTR(sl) >> card_offset_bits) != pend_last_card)      \
        || ((((uptr)TO_PTR(nl) - 1) >> card_offset_bits) != pend_last_card)) \
      pend_range(sl, nl);                                               \
  } while (0)
/* the ranges that one `sweep_space_bump_range` sweeps mostly follow one
   another, so they are noted once per run of adjacent ranges, which has
   the same cards as the ranges */
# define PEND_RUN_DECL ptr *pend_run_sl = NULL, *pend_run_nl = NULL
# define PEND_RUN(sl, nl) do {                                           \
    if ((sl) != pend_run_nl) {                                          \
      if (pend_run_sl != NULL) PEND_RANGE(pend_run_sl, pend_run_nl);    \
      pend_run_sl = (sl);                                               \
    }                                                                   \
    pend_run_nl = (nl);                                                 \
  } while (0)
# define PEND_RUN_END() do {                                            \
    if (pend_run_sl != NULL) PEND_RANGE(pend_run_sl, pend_run_nl);      \
  } while (0)
# define PEND_MARKED_SEGMENT(si) pend_cards((si)->number, ALL_CARDS)
# define PEND_OBJECT(p) pend_object(p)
# define PEND_CARD(pp) pend_cards(addr_get_segment(TO_PTR(pp)), \
                                  (U64)1 << (((uptr)TO_PTR(pp) >> card_offset_bits) & (cards_per_segment - 1)))
# define ALL_CARDS ((cards_per_segment == 64) ? ~(U64)0 : (((U64)1 << cards_per_segment) - 1))
static void pend_cards(uptr seg, U64 cards);
static uptr pend_last_card;
static void pend_range(ptr *sl, ptr *nl);
static void pend_object(ptr p);
static void pend_cache_reset(void);
#else
# define PEND_RANGE(sl, nl) do { } while (0)
# define PEND_RUN_DECL do { } while (0)
# define PEND_RUN(sl, nl) do { } while (0)
# define PEND_RUN_END() do { } while (0)
# define PEND_MARKED_SEGMENT(si) do { } while (0)
# define PEND_OBJECT(p) do { } while (0)
# define PEND_CARD(pp) do { } while (0)
#endif
#if defined(ENABLE_REMSETS) || defined(PENDING_REMSETS)
static void remsets_after_sweep(thread_gc *tgc);
#endif
/* the region being swept, without `REGION_KEPT_BIT` */
#define SWEEP_REGION_REAL() (tgc->sweep_region & ~REGION_KEPT_BIT)
/* the sweep region for an object of region r in space s and generation
   g; region 0 has no remembered set, so its kept objects need no bit */
#define SWEEP_REGION_OF(r, s, g) ((r) | (((r) != 0) ? KEPT_BIT(s, g) : 0))

#ifdef ENABLE_REGION_GC
/* In a region-local collection, a copy stays in its generation, so it
   can refer to an object that is not collected and is younger, which
   needs a dirty card; elsewhere, an object that is not collected is
   never younger than the copy that refers to it */
# define REGION_GC_KEPT_YOUNGER(ppp, tsi, from_g) do {                    \
    if (tgc->region_gc && ((tsi)->generation < (from_g)))               \
      S_record_new_dirty_card(tgc, ppp, (tsi)->generation);             \
  } while (0)
/* A region-local collection gives the objects of an older generation
   in the segments that it marks (see `collect_region_segments`) the
   two properties that a collection of generation 0 gives an object of
   an older generation:

     1. such an object does not move, and

     2. a weak reference to it is not cleared, when the slot that holds
        the reference is in a segment that this collection does not
        collect.

   Both hold for every such object rather than for a list of kinds of
   objects, because what depends on them cannot be repaired afterwards:
   an `eq` or `eqv` hashtable hashes on an object's address and is
   rehashed only for the entries (tlcs) that the collection copies or
   marks (see "mkgc.ss" and the rehashing of `tlcs_to_rehash` below),
   and the tlc of a key in a region can be an object that this
   collection never visits, so a key that moved or became bwp would
   leave the table with a key that no lookup finds and a size that
   still counts it.

   Property 2 claims nothing about a weak slot that this collection
   does collect, which is a slot of generation 0 or one in a segment of
   the region that this collection marks: such a slot is cleared as
   usual when nothing else refers to the referent. That is correct and
   necessary, since the tlc of such an entry is collected by this
   collection too -- a tlc is allocated when its key is already there,
   so the tlc is no older than the key -- and so it is copied or
   marked, registered in `tlcs_to_rehash`, and the entry leaves the
   table and its size. The wider claim, that a region-local collection
   clears no weak reference to an object that it marks, is not true and
   must not be asserted anywhere: asserting it where an ephemeron key
   is cleared aborted the collector on exactly the generation-0 case
   that property 2 excludes.

   `region_gc_keeps_weak_slot` decides property 2 for a referent by its
   segment: this collection marks the older segments of the region and
   copies the ones of generation 0. */
static IBOOL region_gc_keeps_weak_slot(thread_gc *tgc, ptr *pp);
# define REGION_GC_KEEPS_WEAK(tgc, pp) (((tgc)->region_gc != 0) && region_gc_keeps_weak_slot(tgc, pp))
static void collect_region_segments(thread_gc *tgc, seginfo **old, seginfo **oldweak);
static void region_gc_roots(thread_gc *tgc);
static IBOOL guardian_involves_old_space(ptr ls);
#else
# define REGION_GC_KEPT_YOUNGER(ppp, tsi, from_g) do { } while (0)
# define REGION_GC_KEEPS_WEAK(tgc, pp) 0
#endif

#ifdef ENABLE_REGION_TRANSFER
/* the generation of the object that holds slot `ppp` */
# define _si_from_g(ppp) (SegInfo(addr_get_segment(TO_PTR(ppp)))->generation)
static IGEN copy_into_region(thread_gc *tgc, ptr p, seginfo *si, ptr *dest);
/* a copy goes to the region of the original (`copy_into_region`
   changes that for a moment) */
# define COPY_REGION(si) ((si)->region)
static int region_transfer_kind(ptr p, seginfo *si);
/* An edge is deferred only when its slot is in the heap: a code
   object's relocations and a ratnum's or exactnum's parts are relocated
   through a copy in C memory, which is written back before a deferred
   edge would be resolved, so such an edge is copied as usual */
# define region_slot_in_heap(ppp) (MaybeSegInfo(addr_get_segment(TO_PTR(ppp))) != NULL)
static void defer_region_edge(thread_gc *tgc, ptr *ppp, int impure, IGEN from_g);
static void resolve_region_edges(thread_gc *tgc);
/* Whether copying an object of segment `si` may instead defer the edge
   or copy into the referrer's region: while edges are deferred, the
   sweep region is a real region (not REGION_ROOT) and not the object's;
   this cheap part of the test is inline at every relocation, and
   `copy_across_regions` does the rest */
# define REGION_EDGE_MAYBE(si)                                          \
  ((tgc->defer_from != 0) && ((si)->region != tgc->defer_from))
/* `from_g` for `copy_across_regions` when the generation of the slot's
   object is not at hand */
# define REGION_FROM_SLOT 0xfe
static IGEN copy_across_regions(thread_gc *tgc, ptr p, seginfo *si, ptr *dest, int impure, IGEN from_g);
#else
# define COPY_REGION(si) ((si)->region)
# define REGION_EDGE_MAYBE(si) 0
# define copy_across_regions(tgc, p, si, dest, impure, from_g) copy(tgc, p, si, dest)
#endif

/* A phantom object's bytes count toward the region of the object, which
   is the region of segment `si` for a copy (see `COPY_REGION`) and for
   a mark; the generated code calls this where it counts the bytes for
   generation `tg`, with the GC mutex held */
#ifndef NO_REGIONS
# define REGION_PHANTOM_COUNT(si, tg, n) do {                           \
    if ((si)->region != 0) (void)S_region_add_phantom((si)->region, tg, n); \
  } while (0)
#else
# define REGION_PHANTOM_COUNT(si, tg, n) do { } while (0)
#endif

/* 
   GC Implementation
   -----------------

   The copying, sweeping, and marking operations that depend on
   object's shape are mostly implemented in "mkgc.ss". That script
   generates "gc-ocd.inc" (for modes where object counting and
   backpointers are disabled), "gc-oce.inc", and "gc-par.inc". The
   rest of the implementation here can still depend on representation
   details, though, especially for pairs, weak pairs, and ephemerons.

   GC Copying versus Marking
   -------------------------

   Generations range from 0 to `S_G.max_nonstatic_generation` plus a
   static generation. After an object moves to the static generation,
   it doesn't move anymore. In the case of code objects, relocations
   may be discarded when the code object moves into a static
   generation.

   For the most part, collecting generations 0 through MAX_CG (= max
   copied generation) to MIN_TG to MAX_TG (= target generation) means
   copying objects from old segments into fresh segments generations
   MIN_TG through MAX_TG. Note that MAX_TG is either the same as or
   one larger than MAX_CG. For objects in generation 0 through MAX_CG,
   the target generation is either one more than the current
   generation or it's MIN_TG.

   Objects might be marked [and swept] instead of copied [and swept]
   as triggered by two possibilities: one or more objects on the
   source segment are immobile (subsumes locked) or MAX_CG == MAX_TG
   and the object is on a MAX_CG segment that hasn't been discovered as
   sparse by a previous marking (non-copying) pass. Segments with
   marked objects are promoted to the target generation.

   As a special case, locking on `space_new` does not mark all objects
   on that segment, because dirty-write handling cannot deal with
   `space_new`; only locked objects stay on the old segment in that
   case, and they have to be marked by looking at a list of locked
   objects.

   During a collection, the `old_space` flag is set on a segment if
   objects are being copied out of it or marked on it; that is,
   `old_space` is set if the segment starts out in one of the
   generations 0 through mgc. If a segment is being marked instead of
   copied, the `use_marks` bit is also set; note that the bit will not
   be set for a `space_new` segment, and locked objects in that space
   will be specially marked.

   Marking an object means setting a bit in `marked_mask`, which is
   allocated as needed. Any segments that ends up with a non-NULL
   `marked_mask` is kept in its new generation at the end of
   collection. If a marked object spans multiple segments, then
   `masked_mask` is created across all of the segments. It's possible
   for a segment to end up with `marked_mask` even though `use_marks`
   was not set: an marked object spanned into the segment, or it's a
   `space_new` segment with locked objects; in that case, other
   objects will be copied out of the segment, because `use_marks` is
   how relocation decides whether to copy or mark.

   If an object is copied, then its first word is set to
   `forward_marker` and its second word is set to the new address.
   Obviously, that doesn't happen if an object is marked. So, to test
   whether an object has been reached:

   * the object must be in an `old_space` segment, otherwise it counts
     as reached because it's in a generation older than MAX_CG;

   * the object either starts with `forward_marker` or its mark bit is
     set (and those are mutually exclusive).

   Besides the one bit for the start of an object in the mark mask,
   extra bits for the object content may be set as well. Those extra
   bits tell the dirty-object sweeper which words in a previously
   marked page should be swept and which should be skipped, so the
   extra bits are only needed for impure objects in certain kinds of
   spaces. Only every alternate word needs to be marked that way, so
   half of the mark bits are usually irrelevant; the exception is that
   flonums can be between normal object-start positions, so those mark
   bits can matter, at least if we're preserving `eq?` on flonums (but
   the bits are not relevant to dirty-object sweeping, since flonums
   don't have pointer fields).

   It's ok to sweep an object multiple times, but that's to be be
   avoided if possible.

   Pending Ephemerons and Guardians
   --------------------------------

   Ephemerons and guardians act as a kind of "and": an object stays
   reachable only if some other object (besides the the
   ephemeron/guardian itself) is reachable or not. Instead of
   rechecking all guardians and ephemerons constantly, the collector
   queues pending guardians and ephemerons on the segment where the
   relevant object lives. If any object on that segment is discovered
   to be reachable (i.e., copied or marked), the guardian/ephemeron is
   put into a list of things to check again.

   Parallel Collection
   -------------------

   Parallel mode runs `sweep_generation` concurrently in multiple
   sweeper threads. It relies on a number of invariants:

    * There are no attempts to take tc_mutex during sweeping. To the
      degree that locking is needed (e.g., to allocate new segments),
      the allocation mutex is used. No other locks can be taken while
      that one is held.

      Along similar lines, get_thread_context() must not be used,
      because the sweepers threads are not the same as Scheme threads,
      and a sweeper thread may temporarily adapt a different Scheme
      thread context.

    * To copy from or mark on a segment, a sweeper must own the
      segment. A sweeper during sweeping may encounter a "remote"
      reference to a segment that it doesn't own; in that case, it
      registers the object containing the remote reference to be
      re-swept by the sweeper that owns the target of the reference.

      A segment is owned by the thread that originally allocated it.
      When a GC starts, for old-space segments that are owned by
      threads that do no have a corresponding sweeper, the segment is
      moved to the main collecting thread's ownership.

      Note that copying and marking are constrained so that they don't
      have to recursively copy or mark. In some cases, this property
      is achieved by not caring whether a reference goes to an old
      copy or unmarked object; for example, a record type's size field
      will be the same in both places, so either copy can be used to
      determine a record size of copying. A record type's parent field
      would not be available, however, since it can get overwritten
      with forwarding information.

    * An object that is marked does not count as "remote".

      Sweepers might attempt to access marked-object information at
      the same time that it is being updated by the owning sweeper.
      It's ok if the non-owning sweepers get stale information;
      they'll just send the referencing object to the owning thread
      for re-sweeping. A write fence ensures that non-owning sweepers
      do not inspect mark-bitmap bits that have not been initialized.

    * Normally, a sweeper that encounters a remote reference can
      continue sweeping and eventually register the remote re-sweep.
      An object is swept by only one sweeper at a time; if multiple
      remote references to different sweepers are discovered in an
      object, it is sent to only one of the remote sweepers, and that
      sweeper will eventually send on the object to the other sweeper.
      At worst, each object is swept N times for N sweepers.

      In rare cases, a sweeper cannot fully process an object, because
      doing so would require inspecting a remote object. For example,
      a record type's pointer mask or a stack frame's live-pointer
      mask can be a bignum, and the bignum might be remote. In those
      cases, the object might have to be sent back to the original
      sweeper, and so on. In the worst case, the object can be swept
      more than N times ---- but, again, this case rarely happens at
      all, and sweeping more than N times is very unlikely.

    * In counting/backtrace/measure mode, "parallel" collection can be
      used to preserve object ownership, but no extra sweeper threads
      are used. So, it is not really parallel, and counting and
      backtrace operations do not need locks.

      Counting needs to copy or mark a record-type or object-count
      object as part of a copy or mark operation, which is otherwise
      not allowed (but ok with counting, since it's not actually in
      parallel). For that purpose, `relocate_pure_in_owner`
      temporarily switches to the owning thread.

*/

/* locally defined functions */
static IGEN copy(thread_gc *tgc, ptr pp, seginfo *si, ptr *dest);
static IGEN mark_object(thread_gc *tgc, ptr pp, seginfo *si);
static void sweep(thread_gc *tgc, ptr p, IGEN from_g);
static void sweep_in_old(thread_gc *tgc, ptr p);
static void sweep_object_in_old(thread_gc *tgc, ptr p);
static IBOOL object_directly_refers_to_self(ptr p);
static ptr copy_stack(thread_gc *tgc, ptr old, iptr *length, iptr clength);
static void resweep_weak_pairs(thread_gc *tgc, seginfo *oldweakspacesegments);
static void forward_or_bwp(thread_gc *tgc, IGEN from_g, ptr *pp, ptr p);
static void sweep_generation(thread_gc *tgc);
static iptr sweep_from_stack(thread_gc *tgc);
static void enlarge_stack(thread_gc *tgc, ptr *stack, ptr *stack_start, ptr *stack_limit, uptr grow_at_least);
static uptr size_object(ptr p);
static iptr sweep_typed_object(thread_gc *tgc, ptr p, IGEN from_g);
static void sweep_symbol(thread_gc *tgc, ptr p, IGEN from_g);
static void sweep_port(thread_gc *tgc, ptr p, IGEN from_g);
static void sweep_thread(thread_gc *tgc, ptr p);
static void sweep_continuation(thread_gc *tgc, ptr p, IGEN from_g);
static void sweep_record(thread_gc *tgc, ptr x, IGEN from_g);
static IGEN sweep_dirty_record(thread_gc *tgc, ptr x, IGEN youngest);
static IGEN sweep_dirty_port(thread_gc *tgc, ptr x, IGEN youngest);
static IGEN sweep_dirty_symbol(thread_gc *tgc, ptr x, IGEN youngest);
static void sweep_code_object(thread_gc *tgc, ptr co, IGEN from_g);
static void record_dirty_segment(IGEN from_g, IGEN to_g, seginfo *si);
static void setup_sweep_dirty(thread_gc *tgc);
static uptr sweep_dirty_segments(thread_gc *tgc, seginfo **dirty_segments);
static void resweep_dirty_weak_pairs(thread_gc *tgc);
static void mark_untyped_data_object(thread_gc *tgc, ptr p, uptr len, seginfo *si);
static void add_pending_guardian(ptr gdn, ptr tconc);
static void add_trigger_guardians_to_recheck(ptr ls);
static void add_ephemeron_to_pending(thread_gc *tgc, ptr p);
static void add_trigger_ephemerons_to_pending(thread_gc *tgc, ptr p);
static void check_triggers(thread_gc *tgc, seginfo *si);
static void check_ephemeron(thread_gc *tgc, ptr pe);
static void check_pending_ephemerons(thread_gc *tgc);
static int check_dirty_ephemeron(thread_gc *tgc, ptr pe, int youngest);
static void finish_pending_ephemerons(thread_gc *tgc, seginfo *si);
static void init_fully_marked_mask(thread_gc *tgc, IGEN g);
static void copy_and_clear_list_bits(thread_gc *tgc, seginfo *oldspacesegments);

#ifdef ENABLE_OBJECT_COUNTS
static uptr total_size_so_far();
static uptr list_length(ptr ls);
static int counting_root_mark_sets_aside(ptr p, seginfo *si);
#endif
static uptr target_generation_space_so_far(thread_gc *tgc);

#ifdef ENABLE_MEASURE
static void init_measure(thread_gc *tgc, IGEN min_gen, IGEN max_gen);
static void finish_measure();
static void measure(thread_gc *tgc, ptr p);
static void flush_measure_stack(thread_gc *tgc);
static void init_measure_mask(thread_gc *tgc, seginfo *si);
static void init_counting_mask(thread_gc *tgc, seginfo *si);
static void push_measure(thread_gc *tgc, ptr p);
static void measure_add_stack_size(ptr stack, uptr size);
static void add_ephemeron_to_pending_measure(thread_gc *tgc, ptr pe);
static void add_trigger_ephemerons_to_pending_measure(ptr pe);
static void check_ephemeron_measure(thread_gc *tgc, ptr pe);
static void check_pending_measure_ephemerons(thread_gc *tgc);
#endif

#ifdef ENABLE_PARALLEL
/* # define ENABLE_TIMING */
#endif

#ifdef ENABLE_TIMING
#include <sys/time.h>
static uptr get_real_time () {
  struct timeval now;
  gettimeofday(&now, NULL);
  return ((uptr) now.tv_sec) * 1000 + ((uptr) now.tv_usec) / 1000;
}
static uptr get_cpu_time () {
  struct timespec now;
  clock_gettime(CLOCK_THREAD_CPUTIME_ID, &now);
  return ((uptr) now.tv_sec) * 1000 + ((uptr) now.tv_nsec) / 1000000;
}
# define GET_REAL_TIME(x) uptr x = get_real_time()
# define GET_CPU_TIME(x) uptr x = get_cpu_time()
# define ACCUM_REAL_TIME(a, y, x) uptr y = get_real_time() - x; a += y
# define ACCUM_CPU_TIME(a, y, x) uptr y = get_cpu_time() - x; a += y
# define REPORT_TIME(e) e
static uptr collect_accum, all_accum, par_accum;
# define COUNT_SWEPT_BYTES(start, end) num_swept_bytes += ((uptr)TO_PTR(end) - (uptr)TO_PTR(start))
# define ADJUST_COUNTER(e) e
#else
# define GET_REAL_TIME(x) do { } while (0)
# define GET_CPU_TIME(x) do { } while (0)
# define ACCUM_REAL_TIME(a, y, x) do { } while (0)
# define ACCUM_CPU_TIME(a, y, x) do { } while (0)
# define REPORT_TIME(e) do { } while (0)
# define COUNT_SWEPT_BYTES(start, end) do { } while (0)
# define ADJUST_COUNTER(e) do { } while (0)
#endif

#if defined(MIN_TG) && defined(MAX_TG)
# if MIN_TG == MAX_TG
#  define NO_DIRTY_NEWSPACE_POINTERS
# endif
#endif

/* #define DEBUG */

/* initialized and used each gc cycle.  any others should be defined in globals.h */
static ptr tlcs_to_rehash;
static ptr conts_to_promote;
static ptr recheck_guardians_ls;
static seginfo *resweep_weak_segments;

#ifdef ENABLE_OBJECT_COUNTS
static int measure_all_enabled;
static uptr count_root_bytes;
#endif

/* max_cg: maximum copied generation, i.e., maximum generation subject to collection.  max_cg >= 0 && max_cg <= static_generation.
 * min_tg: minimum target generation.  max_tg == 0 ? min_tg == 0 : min_tg > 0 && min_tg <= max_tg;
 * max_tg: maximum target generation.  max_tg == max_cg || max_tg == max_cg + 1.
 * Objects in generation g are collected into generation MIN(max_tg, MAX(min_tg, g+1)).
 */
#if defined(MAX_CG) && defined(MIN_TG) && defined(MAX_TG)
#else
static IGEN MAX_CG, MIN_TG, MAX_TG;
#endif

#if defined(MIN_TG) && defined(MAX_TG) && (MIN_TG == MAX_TG)
# define TARGET_GENERATION(si) MIN_TG
# define compute_target_generation(g) MIN_TG
# define CONSTANT_TARGET_GENERATION
#else
# define TARGET_GENERATION(si) si->generation
FORCEINLINE IGEN compute_target_generation(IGEN g) {
  return g == MAX_TG ? g : g < MIN_TG ? MIN_TG : g + 1;
}
#endif

static octet *fully_marked_mask[static_generation+1];

static const int sweep_stack_min_size = 256;

#define push_sweep(p) do {                                              \
    if (tgc->sweep_stack == tgc->sweep_stack_limit)                     \
      enlarge_stack(tgc, &tgc->sweep_stack, &tgc->sweep_stack_start, &tgc->sweep_stack_limit, ptr_bytes); \
    *(ptr *)TO_VOIDP(tgc->sweep_stack) = p;                             \
    tgc->sweep_stack = (ptr)((uptr)tgc->sweep_stack + ptr_bytes);       \
  } while (0)

#ifdef ENABLE_MEASURE
static uptr measure_total; /* updated by `measure` */
static IGEN min_measure_generation, max_measure_generation;
static ptr *measure_stack_start, *measure_stack, *measure_stack_limit;
static ptr measured_seginfos;
static ptr pending_measure_ephemerons;
#endif

#ifdef ENABLE_BACKREFERENCE
static ptr sweep_from;
# define BACKREFERENCES_ENABLED S_G.enable_object_backreferences
# define SET_SWEEP_FROM(p) if (S_G.enable_object_backreferences) sweep_from = p
# define WITH_TOP_BACKREFERENCE(v, e) SET_SWEEP_FROM(v); e; SET_SWEEP_FROM(Sfalse)
# define SET_BACKREFERENCE(p) sweep_from = p
# define PUSH_BACKREFERENCE(p) ptr old_sweep_from = sweep_from; SET_SWEEP_FROM(p);
# define POP_BACKREFERENCE() SET_SWEEP_FROM(old_sweep_from);
# define ADD_BACKREFERENCE_FROM(p, from_p, tg) do { \
    IGEN TG = tg;                                                       \
    if ((S_G.enable_object_backreferences) && (TG < static_generation)) \
      S_G.gcbackreference[TG] = S_cons_in(tgc->tc, space_impure, TG,       \
                                          S_cons_in(tgc->tc, space_impure, TG, p, from_p), \
                                          S_G.gcbackreference[TG]);     \
  } while (0)
# define ADD_BACKREFERENCE(p, tg) ADD_BACKREFERENCE_FROM(p, sweep_from, tg)
#else
# define BACKREFERENCES_ENABLED 0
# define WITH_TOP_BACKREFERENCE(v, e) e
# define SET_BACKREFERENCE(p) do { } while (0)
# define PUSH_BACKREFERENCE(p)
# define POP_BACKREFERENCE()
# define ADD_BACKREFERENCE_FROM(p, from_p, from_g)
# define ADD_BACKREFERENCE(p, from_g)
#endif

#if !defined(PTHREADS)
# undef ENABLE_PARALLEL
#endif

#ifdef ENABLE_PARALLEL

static int in_parallel_sweepers = 0;

#ifdef USE_PAR_SWEEPERS_WORKAROUND
FORCEINLINE int get_in_parallel_sweepers() { return in_parallel_sweepers; }
# define PAR_SWEEPERS_WORKAROUND() int in_parallel_sweepers = get_in_parallel_sweepers()
#endif

#define HAS_SWEEPER_WRT(t_tc, tc) 1

# define GC_MUTEX_ACQUIRE() alloc_mutex_acquire()
# define GC_MUTEX_RELEASE() alloc_mutex_release()

/* shadows `tgc` binding in context: */
# define BLOCK_SET_THREAD(a_tgc) thread_gc *tgc = a_tgc

# define SEGMENT_IS_LOCAL(si, p) (((si)->creator == tgc) || marked(si, p) || !in_parallel_sweepers)
# define FLUSH_REMOTE_BLOCK thread_gc *remote_tgc = NULL;
# define RECORD_REMOTE(si) remote_tgc = si->creator
# define FLUSH_REMOTE(tgc, p) do {                            \
    if (remote_tgc != NULL)                                   \
      push_remote_sweep(tgc, p, remote_tgc);                  \
  } while (0)
# define ASSERT_EMPTY_FLUSH_REMOTE() do {                            \
    if (remote_tgc != NULL) S_error_abort("non-empty remote flush"); \
  } while (0);

static void setup_sweepers(thread_gc *tgc);
static void run_sweepers(void);
static void teardown_sweepers(void);
# define parallel_sweep_generation(tgc) run_sweepers()
# define parallel_sweep_dirty_and_generation(tgc) run_sweepers()

static void push_remote_sweep(thread_gc *tgc, ptr p, thread_gc *remote_tgc);
static void send_and_receive_remote_sweeps(thread_gc *tgc);

#define SWEEPER_NONE             0
#define SWEEPER_READY            1
#define SWEEPER_SWEEPING         2
#define SWEEPER_WAITING_FOR_WORK 3

typedef struct {
  int status;
  s_thread_cond_t done_cond, work_cond;
  thread_gc *first_tgc, *last_tgc;

  iptr num_swept_bytes;

#ifdef ENABLE_TIMING
  int remotes_sent, remotes_received;
  uptr step, sweep_accum;
#endif
} gc_sweeper;

static gc_sweeper sweepers[maximum_parallel_collect_threads+1];
static int num_sweepers;

# define PARALLEL_UNUSED    UNUSED
# define NO_PARALLEL_UNUSED /* empty */

#else

#define HAS_SWEEPER_WRT(t_tc, tc) (t_tc == tc)

# define GC_MUTEX_ACQUIRE() do { } while (0)
# define GC_MUTEX_RELEASE() do { } while (0)

# define BLOCK_SET_THREAD(a_tgc) do { } while (0)

# define SEGMENT_IS_LOCAL(si, p) 1
# define FLUSH_REMOTE_BLOCK /* empty */
# define RECORD_REMOTE(si) do { } while (0)
# define FLUSH_REMOTE(tgc, p) do { } while (0)
# define ASSERT_EMPTY_FLUSH_REMOTE() do { } while (0)

# define setup_sweepers(tgc) do { } while (0)
# define parallel_sweep_generation(tgc) do { sweep_generation(tgc); } while (0)
# define parallel_sweep_dirty_and_generation(tgc) do { sweep_dirty(tgc); sweep_generation(tgc); } while (0)
# define send_and_receive_remote_sweeps(tgc) do { } while (0)
# define teardown_sweepers() do { } while (0)
static void sweep_dirty(thread_gc *tgc);

# define PARALLEL_UNUSED    /* empty */
# define NO_PARALLEL_UNUSED UNUSED

#endif

#ifndef PAR_SWEEPERS_WORKAROUND
# define PAR_SWEEPERS_WORKAROUND() do { } while (0)
#endif

#define SWEEP_NO_CHANGE        0
#define SWEEP_CHANGE_PROGRESS  1

#if ptr_alignment == 2
# define record_full_marked_mask 0x55
# define record_high_marked_bit  0x40
# define mask_bits_to_list_bits_mask(m) ((m) | ((m) << 1))
#elif ptr_alignment == 1
# define record_full_marked_mask 0xFF
# define record_high_marked_bit  0x80
# define mask_bits_to_list_bits_mask(m) (m)
#endif

#define segment_sufficiently_compact_bytes ((bytes_per_segment * 3) / 4)
#define chunk_sufficiently_compact(nsegs) ((nsegs) >> 2)
  
/* Values for a guardian entry's `pending` field when it's added to a
   seginfo's pending list: */
enum {
  GUARDIAN_PENDING_HOLD,
  GUARDIAN_PENDING_FINAL
};

#ifdef ENABLE_OBJECT_COUNTS
uptr list_length(ptr ls) {
  uptr i = 0;
  while (ls != Snil) { ls = Scdr(ls); i += 1; }
  return i;
}
#endif

#define init_mask(tgc, dest, tg, init) do {                             \
    octet *MASK;                                                        \
    find_gc_room_voidp(tgc, space_data, tg, ptr_align(segment_bitmap_bytes), MASK); \
    memset(MASK, init, segment_bitmap_bytes);                           \
    STORE_FENCE();                                                      \
    dest = MASK;                                                        \
    tgc->bitmask_overhead[tg] += ptr_align(segment_bitmap_bytes);       \
  } while (0)

#define marked(si, p) (si->marked_mask && (si->marked_mask[segment_bitmap_byte(p)] & segment_bitmap_bit(p)))

#ifdef NO_NEWSPACE_MARKS
# define new_marked(si, p) 0
# define CAN_MARK_AND(x) 0
#else
# define new_marked(si, p) marked(si, p)
# define CAN_MARK_AND(x) x
#endif

static void init_fully_marked_mask(thread_gc *tgc, IGEN g) {
  GC_MUTEX_ACQUIRE();
  if (!fully_marked_mask[g]) {
    init_mask(tgc, fully_marked_mask[g], g, 0xFF);
  }
  GC_MUTEX_RELEASE();
}

#ifdef PRESERVE_FLONUM_EQ

static void flonum_set_forwarded(thread_gc *tgc, ptr p, seginfo *si) {
  if (!si->forwarded_flonums)
    init_mask(tgc, si->forwarded_flonums, 0, 0);
  si->forwarded_flonums[segment_bitmap_byte(p)] |= segment_bitmap_bit(p);
}

static int flonum_is_forwarded_p(ptr p, seginfo *si) {
  if (!si->forwarded_flonums)
    return 0;
  else
    return si->forwarded_flonums[segment_bitmap_byte(p)] & segment_bitmap_bit(p);
}

# define FLONUM_FWDADDRESS(p) *(ptr*)TO_VOIDP(UNTYPE(p, type_flonum))

# define FORWARDEDP(p, si) ((TYPEBITS(p) == type_flonum) ? flonum_is_forwarded_p(p, si) : (FWDMARKER(p) == forward_marker))
# define GET_FWDADDRESS(p) ((TYPEBITS(p) == type_flonum) ? FLONUM_FWDADDRESS(p) : FWDADDRESS(p))
#else
# define FORWARDEDP(p, si) (FWDMARKER(p) == forward_marker && TYPEBITS(p) != type_flonum)
# define GET_FWDADDRESS(p) FWDADDRESS(p)
#endif

#ifdef ENABLE_OBJECT_COUNTS
# define MEASURE_NONOLDSPACE(p) do { if (measure_all_enabled) push_measure(tgc, p); } while (0)
#else
# define MEASURE_NONOLDSPACE(p) do { } while (0)
#endif

/* use relocate_pure for newspace fields that can't point to younger
   objects or where there's no need to track generations */

#define relocate_pure(ppp) do {                 \
    ptr* PPP = ppp; ptr PP = *PPP;              \
    relocate_pure_help(PPP, PP);                \
  } while (0)

#define relocate_pure_help(ppp, pp) do {     \
    seginfo *SI;                             \
    if (!FIXMEDIATE(pp) && (SI = MaybeSegInfo(ptr_get_segment(pp))) != NULL) {  \
      if (SI->old_space) {                    \
        relocate_pure_help_help(ppp, pp, SI); \
        REMSET_MOVED(ppp, pp, SI);            \
      } else {                                \
        REMSET_KEPT(ppp, SI);                 \
        MEASURE_NONOLDSPACE(pp);              \
      }                                       \
    }                                         \
  } while (0)

#define relocate_pure_help_help(ppp, pp, si) do {    \
    if (SEGMENT_IS_LOCAL(si, pp)) {                  \
      if (FORWARDEDP(pp, si))                        \
        *ppp = GET_FWDADDRESS(pp);                   \
      else if (!new_marked(si, pp))                  \
        mark_or_copy_pure(ppp, pp, si);              \
    } else                                           \
      RECORD_REMOTE(si);                             \
  } while (0)

#define relocate_code(pp, si) do {              \
    if (si->old_space) {                        \
      ptr rOLD = pp;                            \
      if (SEGMENT_IS_LOCAL(si, pp)) {           \
        if (FWDMARKER(pp) == forward_marker)    \
          pp = GET_FWDADDRESS(pp);              \
        else if (!new_marked(si, pp))           \
          mark_or_copy_pure(&pp, pp, si);       \
      } else                                    \
        RECORD_REMOTE(si);                      \
      REMSET_MOVED(&pp, rOLD, si);              \
    } else {                                    \
      REMSET_KEPT(&pp, si);                     \
      MEASURE_NONOLDSPACE(pp);                  \
    }                                           \
  } while (0)

#define mark_or_copy_pure(dest, p, si) do {   \
    if (CAN_MARK_AND(si->use_marks))          \
      (void)mark_object(tgc, p, si);          \
    else if (REGION_UNLIKELY(REGION_EDGE_MAYBE(si))) \
      (void)copy_across_regions(tgc, p, si, dest, 0, 0); \
    else                                      \
      (void)copy(tgc, p, si, dest);           \
  } while (0)

#define relocate_pure_now(ppp) do {           \
    FLUSH_REMOTE_BLOCK                        \
    relocate_pure(ppp);                       \
    ASSERT_EMPTY_FLUSH_REMOTE();              \
  } while (0)

#if defined(ENABLE_PARALLEL) && defined(ENABLE_OBJECT_COUNTS)
static void do_relocate_pure_in_owner(thread_gc *tgc, ptr *ppp) {
  seginfo *si;
  ptr pp = *ppp;
  if (!FIXMEDIATE(pp)
      && (si = MaybeSegInfo(ptr_get_segment(pp))) != NULL
      && si->old_space) {
    BLOCK_SET_THREAD(si->creator);
    relocate_pure_now(ppp);
  } else {
    relocate_pure_now(ppp);
  }
}
# define relocate_pure_in_owner(ppp) do_relocate_pure_in_owner(tgc, ppp)
#else
# define relocate_pure_in_owner(pp) relocate_pure(pp)
#endif

/* use relocate_impure for newspace fields that can point to younger objects */

#ifdef NO_DIRTY_NEWSPACE_POINTERS

# define relocate_impure_help(PPP, PP, FROM_G) do {(void)FROM_G; relocate_pure_help(PPP, PP);} while (0)
# define relocate_impure(PPP, FROM_G) do {(void)FROM_G; relocate_pure(PPP);} while (0)

# define NO_DIRTY_NEWSPACE_UNUSED    UNUSED

#else /* !NO_DIRTY_NEWSPACE_POINTERS */

#define relocate_impure(ppp, from_g) do {                       \
    ptr* PPP = ppp; ptr PP = *PPP; IGEN FROM_G = from_g;        \
    relocate_impure_help(PPP, PP, FROM_G);                      \
  } while (0)

#define relocate_impure_help(ppp, pp, from_g) do {                      \
    seginfo *SI;                                                        \
    if (!FIXMEDIATE(pp) && (SI = MaybeSegInfo(ptr_get_segment(pp))) != NULL) { \
      if (SI->old_space) {                                              \
        relocate_impure_help_help(ppp, pp, from_g, SI);                 \
        REMSET_MOVED(ppp, pp, SI);                                      \
      } else {                                                          \
        REMSET_KEPT(ppp, SI);                                           \
        REGION_GC_KEPT_YOUNGER(ppp, SI, from_g);                        \
        MEASURE_NONOLDSPACE(pp);                                        \
      }                                                                 \
    }                                                                   \
  } while (0)

#define relocate_impure_help_help(ppp, pp, from_g, si) do {             \
    IGEN __to_g;                                                        \
    if (SEGMENT_IS_LOCAL(si, pp)) {                                     \
      if (FORWARDEDP(pp, si)) {                                         \
        *ppp = GET_FWDADDRESS(pp);                                      \
        __to_g = TARGET_GENERATION(si);                                 \
      } else if (!new_marked(si, pp)) {                                 \
        mark_or_copy_impure(__to_g, ppp, pp, from_g, si);               \
      } else {                                                          \
        __to_g = TARGET_GENERATION(si);                                 \
      }                                                                 \
      if (__to_g < from_g) S_record_new_dirty_card(tgc, ppp, __to_g);   \
    } else                                                              \
      RECORD_REMOTE(si);                                                \
  } while (0)

#define mark_or_copy_impure(to_g, dest, p, from_g, si) do {      \
    if (CAN_MARK_AND(si->use_marks))                             \
      to_g = mark_object(tgc, p, si);                            \
    else if (REGION_UNLIKELY(REGION_EDGE_MAYBE(si)))             \
      to_g = copy_across_regions(tgc, p, si, dest, 1, from_g);   \
    else                                                         \
      to_g = copy(tgc, p, si, dest);                             \
  } while (0)

# define NO_DIRTY_NEWSPACE_UNUSED    /* empty */

#endif /* !NO_DIRTY_NEWSPACE_POINTERS */

#define relocate_dirty(PPP, YOUNGEST) do {                              \
    seginfo *_si; ptr *_ppp = PPP, _pp = *_ppp; IGEN _pg;               \
    if (!FIXMEDIATE(_pp) && (_si = MaybeSegInfo(ptr_get_segment(_pp))) != NULL) { \
      if (!_si->old_space) {                                            \
        _pg = _si->generation;                                          \
        REMSET_KEPT(_ppp, _si);                                         \
      } else {                                                          \
        if (SEGMENT_IS_LOCAL(_si, _pp)) {                               \
          if (FORWARDEDP(_pp, _si)) {                                   \
            *_ppp = GET_FWDADDRESS(_pp);                                \
            _pg = TARGET_GENERATION(_si);                               \
          } else if (new_marked(_si, _pp)) {                            \
            _pg = TARGET_GENERATION(_si);                               \
          } else if (CAN_MARK_AND(_si->use_marks)) {                    \
            _pg = mark_object(tgc, _pp, _si);                           \
          } else if (REGION_UNLIKELY(REGION_EDGE_MAYBE(_si))) {         \
            _pg = copy_across_regions(tgc, _pp, _si, _ppp, 1, REGION_FROM_SLOT); \
          } else {                                                      \
            _pg = copy(tgc, _pp, _si, _ppp);                            \
          }                                                             \
        } else {                                                        \
          RECORD_REMOTE(_si);                                           \
          _pg = 0xff;                                                   \
        }                                                               \
        REMSET_MOVED(_ppp, _pp, _si);                                   \
      }                                                                 \
      if (_pg < YOUNGEST) YOUNGEST = _pg;                               \
    }                                                                   \
  } while (0)

#define relocate_reference(ppp, from_g) do {                    \
    ptr* rPPP = ppp; ptr rPP = *rPPP;                           \
    if (!FOREIGN_REFERENCEP(rPP)) {                             \
      U32 rSR = SWEEP_REGION_SAVE();                            \
      *rPPP = S_reference_to_object(rPP);                       \
      relocate_impure(rPPP, from_g);                            \
      *rPPP = S_object_to_reference(*rPPP);                     \
      SWEEP_REGION_RESTORE(rSR);                                \
    }                                                           \
  } while (0)

#define relocate_reference_dirty(ppp, YOUNGEST) do {            \
    ptr* rPPP = ppp;                                            \
    if (!FOREIGN_REFERENCEP(*rPPP)) {                           \
      U32 rSR = SWEEP_REGION_SAVE();                            \
      *rPPP = S_reference_to_object(*rPPP);                     \
      relocate_dirty(rPPP, YOUNGEST);                           \
      *rPPP = S_object_to_reference(*rPPP);                     \
      SWEEP_REGION_RESTORE(rSR);                                \
    }                                                           \
  } while (0)

#ifdef ENABLE_OBJECT_COUNTS
# define is_counting_root(si, p) (si->counting_mask && (si->counting_mask[segment_bitmap_byte(p)] & segment_bitmap_bit(p)))
#endif

# define relocate_indirect(p) do { \
    ptr _P = p;                    \
    relocate_pure(&_P);            \
  } while (0)

# define relocate_reference_indirect(p) do {   \
    ptr _P = p;                                \
    if (!FOREIGN_REFERENCEP(_P)) {             \
      _P = S_reference_to_object(_P);          \
      relocate_pure(&_P);                      \
    }                                          \
  } while (0)

FORCEINLINE void check_triggers(thread_gc *tgc, seginfo *si) {
  /* Registering ephemerons and guardians to recheck at the
     granularity of a segment means that the worst-case complexity of
     GC is quadratic in the number of objects that fit into a segment
     (but that only happens if the objects are ephemeron keys that are
     reachable just through a chain via the value field of the same
     ephemerons). */
  if (si->has_triggers) {
    if (si->trigger_ephemerons) {
      add_trigger_ephemerons_to_pending(tgc, si->trigger_ephemerons);
      si->trigger_ephemerons = 0;
    }
    if (si->trigger_guardians) {
      add_trigger_guardians_to_recheck(si->trigger_guardians);
      si->trigger_guardians = 0;
    }
    si->has_triggers = 0;
  }
}

#if defined(ENABLE_OBJECT_COUNTS)
# include "gc-oce.inc"
#elif defined(ENABLE_PARALLEL)
# include "gc-par.inc"
#else
# include "gc-ocd.inc"
#endif

/* A region-local collection moves objects of older generations, which
   an old record's immutable fields can refer to (a remembered card is
   one of those), so its dirty sweep of a record visits every pointer
   field. The generated code of the pb seed, which the pb bootstrap
   kernel is built with, may lack `sweep_dirty_record_all`; that kernel
   only compiles the boot files and creates no memory regions. */
#ifdef ENABLE_MEASURE
/* Whether this kernel can do region-local collections (see
   `S_set_collect_region` in "region.c"); defined once, in the variant
   with `ENABLE_MEASURE`, whose generated code is from the same "mkgc.ss"
   run as the others' */
IBOOL S_region_collect_supported(void) {
#ifdef HAVE_SWEEP_DIRTY_RECORD_ALL
  return 1;
#else
  return 0;
#endif
}
#endif

#if defined(ENABLE_REGION_GC) && defined(HAVE_SWEEP_DIRTY_RECORD_ALL)
# define SWEEP_DIRTY_RECORD(tgc, p, y) \
  (tgc->region_gc ? sweep_dirty_record_all(tgc, p, y) : sweep_dirty_record(tgc, p, y))
#else
# define SWEEP_DIRTY_RECORD(tgc, p, y) sweep_dirty_record(tgc, p, y)
#endif

/* sweep_in_old() is like sweep(), but the goal is to sweep the
   object's content without copying the object itself, so we're sweep
   an object while it's still in old space. If an object refers back
   to itself, naively sweeping might copy the object while we're
   trying to sweep the old copy, which interacts badly with the words
   set to a forwarding marker and pointer. To handle that problem,
   sweep_in_old() is allowed to copy the object, since the object
   is going to get copied anyway. */
static void sweep_in_old(thread_gc *tgc, ptr p) {
  /* Detect all the cases when we need to give up on in-place
     sweeping: */
  if (object_directly_refers_to_self(p)) {
    relocate_pure_now(&p);
    return;
  }

  /* We've determined that `p` won't refer immediately back to itself,
     so it's ok to sweep(), but only update `p` for pure relocations;
     impure oness must that will happen later, after `p` is
     potentially copied, so the card updates will be right. */
  sweep_object_in_old(tgc, p);
}

static void sweep_dirty_object_if_space_new(thread_gc *tgc, ptr p) {
  seginfo *si = SegInfo(ptr_get_segment(p));
  if (si->space == space_new) {
#ifdef ENABLE_REGION_GC
    if (tgc->region_gc) {
      /* A region-local collection moves objects of older generations,
         which an immutable field can refer to, and `sweep_dirty_object`
         skips those fields (a closure's variables, for example), so the
         object is swept in full. Its card is never scanned (`space_new`),
         so a reference to another region is remembered by object. */
      SET_SWEEP_REGION(SWEEP_REGION_OF(si->region, si->space, si->generation));
      SET_SWEEP_OBJECT(p);
      sweep(tgc, p, si->generation);
      SET_SWEEP_OBJECT((ptr)0);
      SET_SWEEP_REGION(REGION_ROOT);
      return;
    }
#endif
    (void)sweep_dirty_object(tgc, p, 0);
  }
}

static ptr copy_stack(thread_gc *tgc, ptr old, iptr *length, iptr clength) {
  iptr n, m; ptr new; IGEN newg;
  seginfo *si = SegInfo(ptr_get_segment(old));

  /* Don't copy non-oldspace stacks, since we may be sweeping a
     continuation that is older than target_generation.  Doing so would
     be a waste of work anyway. */
  if (!si->old_space) return old;

  newg = TARGET_GENERATION(si);

  n = *length;

#ifndef NO_NEWSPACE_MARKS
  if (si->use_marks) {
    /* An empty stack has no bytes to mark (marking 0 bytes at the start
       of a segment would compute the previous segment as its end);
       drop it as a copy does, below */
    if (n == 0) return (ptr)0;

    if (!marked(si, old)) {
      mark_untyped_data_object(tgc, old, n, si);
    
#ifdef ENABLE_OBJECT_COUNTS
      S_G.countof[newg][countof_stack] += 1;
      S_G.bytesof[newg][countof_stack] += n;
#endif
    }

    return old;
  }
#endif

  /* reduce headroom created for excessively large frames (typically resulting from apply with long lists) */
  if (n != clength && n > default_stack_size && n > (m = clength + one_shot_headroom)) {
    *length = n = m;
  }

  n = ptr_align(n);
#ifdef ENABLE_OBJECT_COUNTS
  S_G.countof[newg][countof_stack] += 1;
  S_G.bytesof[newg][countof_stack] += n;
#endif /* ENABLE_OBJECT_COUNTS */

  if (n == 0) {
    return (ptr)0;
  } else {
    find_gc_room_rgn(tgc, si->region, space_data, newg, type_untyped, n, new);
    n = ptr_align(clength);
    /* warning: stack may have been left non-double-aligned by split_and_resize */
    memcpy_aligned(TO_VOIDP(new), TO_VOIDP(old), n);

    /* also returning possibly updated value in *length */
    return new;
  }
}

#define NONSTATICINHEAP(si, x) (!FIXMEDIATE(x) && (si = MaybeSegInfo(ptr_get_segment(x))) != NULL && si->generation != static_generation)
#define ALWAYSTRUE(si, x) (si = SegInfo(ptr_get_segment(x)), 1)
#define partition_guardians(LS, FILTER) do {                    \
    ptr ls; seginfo *si;                                        \
    for (ls = LS; ls != Snil; ls = next) {                      \
      obj = GUARDIANOBJ(ls);                                    \
      next = GUARDIANNEXT(ls);                                  \
      if (FILTER(si, obj)) {                                    \
        if (!si->old_space || new_marked(si, obj)) {            \
          INITGUARDIANNEXT(ls) = pend_hold_ls;                  \
          pend_hold_ls = ls;                                    \
        } else if (FORWARDEDP(obj, si)) {                       \
          INITGUARDIANOBJ(ls) = GET_FWDADDRESS(obj);            \
          INITGUARDIANNEXT(ls) = pend_hold_ls;                  \
          pend_hold_ls = ls;                                    \
        } else {                                                \
          seginfo *t_si;                                        \
          tconc = GUARDIANTCONC(ls);                            \
          t_si = SegInfo(ptr_get_segment(tconc));               \
          if (!t_si->old_space || new_marked(t_si, tconc)) {    \
            INITGUARDIANNEXT(ls) = final_ls;                    \
            final_ls = ls;                                      \
          } else if (FWDMARKER(tconc) == forward_marker) {      \
            INITGUARDIANTCONC(ls) = FWDADDRESS(tconc);          \
            INITGUARDIANNEXT(ls) = final_ls;                    \
            final_ls = ls;                                      \
          } else {                                              \
            INITGUARDIANNEXT(ls) = pend_final_ls;               \
            pend_final_ls = ls;                                 \
          }                                                     \
        }                                                       \
      }                                                         \
    }                                                           \
  } while (0)

typedef struct count_root_t {
  ptr p;
  IBOOL weak;
} count_root_t;

/* youngest generation among the objects a code object refers to,
   for the young-reference root table; called right after the code
   object was swept, so every reference is already updated */
static IGEN young_ref_code_youngest(ptr p) {
  IGEN y = static_generation;
  ptr t = CODERELOC(p);
#define YOUNG_REF_CHECK(obj) do {                                  \
    ptr o_ = (obj);                                                \
    if (!FIXMEDIATE(o_)) {                                         \
      seginfo *si_ = MaybeSegInfo(ptr_get_segment(o_));            \
      if ((si_ != NULL) && (si_->generation < y)) y = si_->generation; \
    }                                                              \
  } while (0)
  YOUNG_REF_CHECK(CODENAME(p));
  YOUNG_REF_CHECK(CODEARITYMASK(p));
  YOUNG_REF_CHECK(CODEINFO(p));
  YOUNG_REF_CHECK(CODEPINFOS(p));
  if (t != (ptr)0) {
    iptr m = RELOCSIZE(t), n = 0, a = 0;
    while (n < m) {
      uptr entry = RELOCIT(t, n), item_off, code_off;
      n += 1;
      if (RELOC_EXTENDED_FORMAT(entry)) {
        item_off = RELOCIT(t, n); n += 1;
        code_off = RELOCIT(t, n); n += 1;
      } else {
        item_off = RELOC_ITEM_OFFSET(entry);
        code_off = RELOC_CODE_OFFSET(entry);
      }
      a += code_off;
      YOUNG_REF_CHECK(S_get_code_obj(RELOC_TYPE(entry), p, a, item_off));
    }
  }
#undef YOUNG_REF_CHECK
  return y;
}

ptr GCENTRY(ptr tc, ptr count_roots_ls) {
    thread_gc *tgc = THREAD_GC(tc);
    IGEN g; ISPC s;
    IGEN cw_maxg; /* generation bound for enabling code writes during this collection */
    seginfo *oldspacesegments, *oldweakspacesegments, *si, *nextsi;
    ptr ls;
    bucket_pointer_list *buckets_to_rebuild;
    uptr pre_finalization_size, pre_phantom_bytes;
#ifdef ENABLE_REGION_GC
    /* `tgc->region_gc` as it was, for the promotion of marked segments,
       which comes after the sweep has reset it */
    U32 was_region_gc = 0;
#endif
#ifdef ENABLE_OBJECT_COUNTS
    ptr count_roots_counts = Snil;
    iptr count_roots_len;
    count_root_t *count_roots;
#endif

    GET_REAL_TIME(astart);

#ifdef TRACK_SWEEP_REGION
    tgc->sweep_region = REGION_ROOT;
    tgc->sweep_object = (ptr)0;
#endif
#ifdef ENABLE_REMSETS
    /* a full collection sweeps everything outside the static generation,
       whose dirty cards it also sweeps, so it rebuilds the sets */
    if (MAX_CG == S_G.max_nonstatic_generation) S_remsets_clear();
#endif
#ifdef PENDING_REMSETS
    pend_cache_reset();
#endif
#ifdef ENABLE_REGION_GC
    /* a region-local collection (see `region_gc_roots`) is a collection of
       generation 0 that also collects one region's older segments */
#ifdef HAVE_SWEEP_DIRTY_RECORD_ALL
    tgc->region_gc = (((MAX_CG == 0) && S_remsets_valid()) ? S_collect_region_request() : 0);
#else
    /* without `sweep_dirty_record_all` (see `SWEEP_DIRTY_RECORD`), a
       region-local collection would leave immutable record fields stale,
       so a kernel built with older generated code does none */
    tgc->region_gc = 0;
#endif
#endif
#ifdef ENABLE_REGION_TRANSFER
    /* transfer only in a major collection (see `REGION_EDGE_MAYBE`) */
    tgc->region_defer = (S_region_transfer_enabled() && (MAX_CG == S_G.max_nonstatic_generation));
    tgc->defer_from = 0; /* the sweep region is REGION_ROOT */
    tgc->region_round = REGION_ROOT;
    tgc->region_edges_n = 0;
#endif

    /* objects that an interrupted read allocated into an older
       generation are registered now (see `S_fasl_log_flush`), before
       their generations are covered below; no read runs during a
       collection, so whatever a thread's log holds was left by one */
    for (ls = S_threads; ls != Snil; ls = Scdr(ls))
      S_fasl_log_flush(THREAD_GC((ptr)THREADTC(Scar(ls))));

    /* code objects that "fasl.c" allocated into an older generation are
       swept as roots below and may be written to; the window names the
       oldest generation that is written to, so cover theirs too */
    cw_maxg = (S_G.young_ref_max_gen > MAX_TG) ? S_G.young_ref_max_gen : MAX_TG;
    S_thread_start_code_write(tc, cw_maxg, 0, NULL, 0);

   /* flush instruction cache: effectively clear_code_mod but safer */
    for (ls = S_threads; ls != Snil; ls = Scdr(ls)) {
      ptr t_tc = (ptr)THREADTC(Scar(ls));
      S_flush_instruction_cache(t_tc);
    }

    tlcs_to_rehash = Snil;
    conts_to_promote = Snil;
#ifndef NO_DIRTY_NEWSPACE_POINTERS
    S_G.new_dirty_cards = NULL;
#endif /* !NO_DIRTY_NEWSPACE_POINTERS */
    if (MIN_TG > 0)
      S_G.must_mark_gen0 = 0;

    setup_sweepers(tgc); /* maps  threads to sweepers */

    for (ls = S_threads; ls != Snil; ls = Scdr(ls)) {
      ptr t_tc = (ptr)THREADTC(Scar(ls));
      thread_gc *t_tgc = THREAD_GC(t_tc);
      S_scan_dirty(TO_VOIDP(EAP(t_tc)), TO_VOIDP(REAL_EAP(t_tc)));
      EAP(t_tc) = REAL_EAP(t_tc) = AP(t_tc) = (ptr)0;
      /* parked areas (see `S_switch_cursor_region`) are closed off,
         like the current ones below; allocation areas are in generation 0 */
      S_drop_parked_areas(t_tgc);
      for (g = 0; g <= MAX_CG; g++)
        S_close_parked_cursors(t_tgc, g);
#ifdef ENABLE_REGION_GC
      if (tgc->region_gc) {
        /* the region's bump areas are in segments about to be collected */
        for (g = 1; g <= static_generation; g++)
          for (s = 0; s <= max_real_space; s++)
            if (t_tgc->base_loc[g][s] && S_region_in_subtree(t_tgc->cursor_region[g][s], tgc->region_gc))
              S_close_off_thread_local_segment(t_tc, s, g);
        S_close_parked_region(t_tgc, tgc->region_gc);
      }
#endif

      /* clear thread-local allocation: */
      for (g = 0; g <= MAX_CG; g++) {
        for (s = 0; s <= max_real_space; s++) {
          if (t_tgc->base_loc[g][s]) {
            /* We close off, instead of just setting BASELOC to 0,
               in case the page ends up getting marked, in which
               case a terminator mark needed. */
            S_close_off_thread_local_segment(t_tc, s, g);
          }
        }
      }

      if (!HAS_SWEEPER_WRT(t_tc, tc)) {
        /* close off any current allocation in MAX_TG, and ensure that
           end-of-segment markers are otherwise set (in case that's
           needed for dirty-byte sweeping) */
        for (s = 0; s <= max_real_space; s++) {
          if (t_tgc->base_loc[MAX_TG][s])
            S_close_off_thread_local_segment(t_tc, s, MAX_TG);
          for (g = MAX_TG + 1; g <= static_generation; g++) {
            ptr old = t_tgc->next_loc[g][s];
            if (old != (ptr)0)
              *(ptr*)TO_VOIDP(old) = forward_marker;
          }
        }
        S_close_parked_cursors(t_tgc, MAX_TG);
        S_prepare_parked_cursors(t_tgc, MAX_TG, MAX_TG);
      } else {
        /* set up context for sweeping --- effectively remembering the current
           allocation state so anything new is recognized as needing sweeping */
        t_tgc->sweep_stack_start = t_tgc->sweep_stack = t_tgc->sweep_stack_limit = (ptr)0;
        t_tgc->send_remote_sweep_stack_start = t_tgc->send_remote_sweep_stack = t_tgc->send_remote_sweep_stack_limit = (ptr)0;
        t_tgc->receive_remote_sweep_stack_start = t_tgc->receive_remote_sweep_stack = t_tgc->receive_remote_sweep_stack_limit = (ptr)0;
        t_tgc->bitmask_overhead[0] = 0;
        for (g = MIN_TG; g <= MAX_TG; g++)
          t_tgc->bitmask_overhead[g] = 0;
        for (s = 0; s <= max_real_space; s++) {
          /* need to save `next_loc` to ensure that dirty sweeping
             doesn't overshoot into newly allocated objects */
          t_tgc->orig_next_loc[s] = t_tgc->next_loc[MAX_TG][s];
          t_tgc->sweep_loc[MAX_TG][s] = t_tgc->next_loc[MAX_TG][s];
          for (g = MIN_TG; g <= MAX_TG; g++)
            t_tgc->sweep_next[g][s] = NULL;
        }
        S_prepare_parked_cursors(t_tgc, MAX_CG, MAX_TG);
      }
    }

   /* perform after ScanDirty */
    if (S_checkheap) S_check_heap(0, MAX_CG);

#ifdef DEBUG
(void)printf("max_cg = %x;  go? ", MAX_CG); (void)fflush(stdout); (void)getc(stdin);
#endif

    resweep_weak_segments = NULL;
    for (g = MIN_TG; g <= MAX_TG; g++) fully_marked_mask[g] = NULL;

  /* set up generations to be copied */
    for (g = 0; g <= MAX_CG; g++) {
      S_G.bytes_of_generation[g] = 0;
      for (s = 0; s <= max_real_space; s++) {
        S_G.bytes_of_space[g][s] = 0;
        S_G.bitmask_overhead[g] = 0;
      }
    }

  /* reset phantom size in generations to be copied, even if counting is not otherwise enabled */
    pre_phantom_bytes = 0;
    for (g = 0; g <= MAX_CG; g++) {
      pre_phantom_bytes += S_G.bytesof[g][countof_phantom];
      S_G.bytesof[g][countof_phantom] = 0;
#ifndef NO_REGIONS
      (void)S_regions_phantom_take(g, 0);
#endif
    }
#ifdef ENABLE_REGION_GC
    if (tgc->region_gc) {
      /* the phantom objects of the region's older segments are copied or
         marked, too, and counted again then */
      for (g = 1; g <= S_G.max_nonstatic_generation; g++) {
        uptr n = S_regions_phantom_take(g, tgc->region_gc);
        S_G.bytesof[g][countof_phantom] -= n;
        pre_phantom_bytes += n;
      }
    }
#endif
    for (g = MIN_TG; g <= MAX_TG; g++) {
      pre_phantom_bytes += S_G.bytesof[g][countof_phantom];
    }

  /* mark segments from which objects are to be copied or marked */
    oldspacesegments = oldweakspacesegments = (seginfo *)NULL;
    for (g = 0; g <= MAX_CG; g += 1) {
      IBOOL maybe_mark = ((g >= S_G.min_mark_gen) && (g >= MIN_TG));
      for (s = 0; s <= max_real_space; s += 1) {
        seginfo *saved;

        if (s == space_weakpair) {
          saved = oldspacesegments;
          oldspacesegments = oldweakspacesegments;
        } else
          saved = NULL;

        for (si = S_G.occupied_segments[g][s]; si != NULL; si = nextsi) {
          nextsi = si->next;
          si->next = oldspacesegments;
          oldspacesegments = si;
          si->old_space = 1;
          /* update generation now, both to compute the target generation,
             and so that any updated dirty references will record the correct
             new generation; also used for a check in S_dirty_set */
          si->generation = compute_target_generation(si->generation);
          if (si->must_mark
              || (maybe_mark
#ifdef ENABLE_REGION_TRANSFER
                  /* a region's objects are copied, so that they can move */
                  && !(tgc->region_defer && (si->region != 0))
#endif
                  && (!si->marked_mask
                      || (si->marked_count >= segment_sufficiently_compact_bytes))
                  && (si->chunk->nused_segs >= chunk_sufficiently_compact(si->chunk->segs)))) {
            if (s != space_new) /* only lock-based marking is allowed on space_new */
              si->use_marks = 1;
          }
          si->marked_mask = NULL; /* clear old mark bits, if any */
          si->marked_count = 0;
          si->min_dirty_byte = 0; /* prevent registering as dirty while GCing */
#ifdef ENABLE_PARALLEL
          if (!si->creator->tc) si->creator = tgc;
#endif
        }
        S_G.occupied_segments[g][s] = NULL;

        if (s == space_weakpair) {
          oldweakspacesegments = oldspacesegments;
          oldspacesegments = saved;
        }
      }
    }
#ifdef ENABLE_REGION_GC
    if (tgc->region_gc)
      collect_region_segments(tgc, &oldspacesegments, &oldweakspacesegments);
#endif
    if (oldweakspacesegments) {
      /* make oldweakspacesegments a prefix of weakspacesegments */
      seginfo *p;
      for (p = oldweakspacesegments; p->next; p = p->next);
      p->next = oldspacesegments;
      oldspacesegments = oldweakspacesegments;
    }

#ifdef ENABLE_OBJECT_COUNTS
   /* clear object counts & bytes for copied generations; bump timestamp */
   {INT i;
    for (g = 0; g <= MAX_CG; g += 1) {
      for (i = 0; i < countof_types; i += 1) {
        S_G.countof[g][i] = 0;
        S_G.bytesof[g][i] = 0;
      }
      if (g == 0) {
        S_G.gctimestamp[g] += 1;
      } else {
        S_G.gctimestamp[g] = S_G.gctimestamp[0];
      }
    }
   }
#endif /* ENABLE_OBJECT_COUNTS */

   /* Clear any backreference lists for copied generations */
   for (g = 0; g <= MAX_CG; g += 1) {
      S_G.gcbackreference[g] = Snil;
   }

   SET_BACKREFERENCE(Sfalse); /* #f => root */

    /* Set mark bit for any locked object in `space_new`. Don't sweep until
       after handling counting roots. Note that the segment won't have
       `use_marks` set, so non-locked objects will be copied out. */
     for (g = 0; g <= MAX_CG; g += 1) {
       IGEN tg = compute_target_generation(g);
       for (ls = S_G.locked_objects[g]; ls != Snil; ls = Scdr(ls)) {
         ptr p = Scar(ls);
         seginfo *si = SegInfo(ptr_get_segment(p));
         if (si->space == space_new) {
           if (!si->marked_mask)
             init_mask(tgc, si->marked_mask, tg, 0);
           si->marked_mask[segment_bitmap_byte(p)] |= segment_bitmap_bit(p);
         }
       }
     }
   
#ifdef ENABLE_OBJECT_COUNTS
  /* set flag on count_roots objects so they get copied to space_count_root */
     if (count_roots_ls != Sfalse) {
       iptr i;

       count_roots_len = list_length(count_roots_ls);
       find_gc_room_voidp(tgc, space_data, 0, ptr_align(count_roots_len*sizeof(count_root_t)), count_roots);

       for (ls = count_roots_ls, i = 0; ls != Snil; ls = Scdr(ls), i++) {
         ptr p = Scar(ls);
         if (FIXMEDIATE(p)) {
           count_roots[i].p = p;
           count_roots[i].weak = 0;
         } else {
           seginfo *ls_si = SegInfo(ptr_get_segment(ls));
           seginfo *si = SegInfo(ptr_get_segment(p));

           if (!si->counting_mask)
             init_counting_mask(tgc, si);

           si->counting_mask[segment_bitmap_byte(p)] |= segment_bitmap_bit(p);

           count_roots[i].p = p;
           count_roots[i].weak = ((ls_si->space == space_weakpair)
                                  || (ls_si->space == space_ephemeron));
         }
       }
     } else {
       count_roots_len = 0;
       count_roots = NULL;
     }
#endif

#ifdef ENABLE_OBJECT_COUNTS
  /* sweep count_roots in order and accumulate counts */
     if (count_roots_len > 0) {
       ptr prev = 0; uptr prev_total = total_size_so_far();
       iptr i;

# ifdef ENABLE_MEASURE
       init_measure(tgc, MAX_TG+1, static_generation);
# endif

       for (i = 0; i < count_roots_len; i++) {
         uptr total;
         ptr p = count_roots[i].p;
         if (FIXMEDIATE(p)) {
           /* nothing to do */
         } else {
           seginfo *si = SegInfo(ptr_get_segment(p));

           if (si->counting_mask[segment_bitmap_byte(p)] & segment_bitmap_bit(p)) {
             si->counting_mask[segment_bitmap_byte(p)] -= segment_bitmap_bit(p);

             if (!si->old_space || FORWARDEDP(p, si) || marked(si, p)
                 || !count_roots[i].weak) {
               /* Reached before this turn, by a root earlier in the list: its
                  own size was set aside then, if it was copied into a counting
                  space or marked as a counting root, and it is counted now */
               int copied_before = si->old_space && FORWARDEDP(p, si);
               int marked_aside = (si->old_space && !copied_before && marked(si, p)
                                   && counting_root_mark_sets_aside(p, si));
               /* reached or older; sweep transitively */
#ifdef ENABLE_PARALLEL
               if (si->creator->tc == 0) si->creator = tgc;
#endif
               {
                 BLOCK_SET_THREAD(si->creator);
                 relocate_pure_now(&p);
                 push_sweep(p);
               }
               ADD_BACKREFERENCE(p, si->generation);

               parallel_sweep_generation(tgc);

               /* now count this object's size, if we have deferred it before */
               if (copied_before) {
                 si = SegInfo(ptr_get_segment(p));
                 if ((si->space == space_count_pure) || (si->space == space_count_impure))
                   count_root_bytes -= size_object(p);
               } else if (marked_aside)
                 count_root_bytes -= size_object(p);
             }
           } else {
             /* must have been already counted by being earlier in the list */
           }
         }

         total = total_size_so_far();
         p = S_cons_in(tc, space_new, 0, FIX(total-prev_total), Snil);
         if (prev != 0)
           Scdr(prev) = p;
         else
           count_roots_counts = p;
         prev = p;
         prev_total = total;
       }

# ifdef ENABLE_MEASURE
       finish_measure();
# endif

       /* clear `counting_mask`s */
       for (i = 0; i < count_roots_len; i++) {
         ptr p = count_roots[i].p;
         if (!FIXMEDIATE(p)) {
           seginfo *si = SegInfo(ptr_get_segment(p));
           si->counting_mask = NULL;
         }
       }
     }
#endif

    /* Gather and mark all younger locked objects.
       Any object on a `space_new` segment is already marked, but still
       needs to be swept. */
    {
       for (g = MAX_CG; g >= 0; g -= 1) {
         ptr locked_objects;
         IGEN tg = compute_target_generation(g);
         ls = S_G.locked_objects[g];
         S_G.locked_objects[g] = Snil;
         S_G.unlocked_objects[g] = Snil;
         locked_objects = S_G.locked_objects[tg];
         for (; ls != Snil; ls = Scdr(ls)) {
           ptr p = Scar(ls);
           seginfo *si = SegInfo(ptr_get_segment(p));
           if (si->space == space_new) {
             /* Retract the mark bit and mark properly, so anything that needs
                to happen with marking will happen. */
             if (!marked(si, p))
               S_error_abort("space_new locked object should have a mark bit set");
             si->marked_mask[segment_bitmap_byte(p)] -= segment_bitmap_bit(p);
             mark_object(tgc, p, si);
           }
           /* non-`space_new` objects will be swept via new pair */
           locked_objects = S_cons_in(tc, space_impure, tg, p, locked_objects);
#ifdef ENABLE_OBJECT_COUNTS
           S_G.countof[tg][countof_pair] += 1;
           S_G.countof[tg][countof_locked] += 1;
           S_G.bytesof[tg][countof_locked] += size_object(p);
#endif /* ENABLE_OBJECT_COUNTS */
         }
         S_G.locked_objects[tg] = locked_objects;
       }
    }

  /* for each thread with a sweeper, sweep in that thread's context to
     make sure the sweeper will perform that thread's work; otherwise,
     sweep non-oldspace threads, since any thread may have an active
     stack */
    for (ls = S_threads; ls != Snil; ls = Scdr(ls)) {
      ptr thread;

    /* someone may have their paws on the list */
      if (FWDMARKER(ls) == forward_marker) ls = FWDADDRESS(ls);

      thread = Scar(ls);

#ifdef ENABLE_PARALLEL
      {
        ptr t_tc = (ptr)THREADTC(thread);
        BLOCK_SET_THREAD(THREAD_GC(t_tc)); /* switches mark/sweep to thread */
        if (!OLDSPACE(thread)) {
          /* remember to sweep in sweeper thread */
          push_sweep(thread);
        } else {
          /* relocate now, then sweeping will happen in sweeper thread */
          relocate_pure_now(&thread);
        }
      }
#else
      if (!OLDSPACE(thread))
        sweep_thread(tgc, thread);
#endif
    }

    relocate_pure_now(&S_threads);

    GET_REAL_TIME(start);

  /* relocate nonempty oldspace symbols and set up list of buckets to rebuild later */
    buckets_to_rebuild = NULL;
    for (g = 0; g <= MAX_CG; g += 1) {
      bucket_list *bl, *blnext; bucket *b; bucket_pointer_list *bpl; bucket **oblist_cell; ptr sym; iptr idx;
      for (bl = S_G.buckets_of_generation[g]; bl != NULL; bl = blnext) {
        blnext = bl->cdr;
        b = bl->car;
        /* mark this bucket old for the rebuilding loop */
        b->next = TO_VOIDP((uptr)TO_PTR(b->next) | 1);
        sym = b->sym;
        idx = UNFIX(SYMHASH(sym)) % S_G.oblist_length;
        oblist_cell = &S_G.oblist[idx];
        if (!((uptr)TO_PTR(*oblist_cell) & 1)) {
          /* mark this bucket in the set */
          *oblist_cell = TO_VOIDP((uptr)TO_PTR(*oblist_cell) | 1);
          /* repurpose the bucket list element for the list of buckets to rebuild later */
          /* idiot_checks verifies these have the same size */
          bpl = (bucket_pointer_list *)bl;
          bpl->car = oblist_cell;
          bpl->cdr = buckets_to_rebuild;
          buckets_to_rebuild = bpl;
        }
        if (FWDMARKER(sym) != forward_marker &&
            /* coordinate with alloc.c */
            (SYMVAL(sym) != sunbound || SYMPLIST(sym) != Snil || SYMSPLIST(sym) != Snil)) {
          seginfo *sym_si = SegInfo(ptr_get_segment(sym));
          BLOCK_SET_THREAD(sym_si->creator); /* use symbol's creator thread context */
          if (!new_marked(sym_si, sym))
            mark_or_copy_pure(&sym, sym, sym_si);
        }
      }
      S_G.buckets_of_generation[g] = NULL;
    }

  /* relocate the protected C pointers */
    {uptr i;
     for (i = 0; i < S_G.protect_next; i++)
       relocate_pure_now(S_G.protected[i]);
    }

  /* sweep older locked and unlocked objects that are on `space_new` segments,
     because we can't find dirty writes there */
    for (g = MAX_CG + 1; g <= static_generation; INCRGEN(g)) {
      for (ls = S_G.locked_objects[g]; ls != Snil; ls = Scdr(ls))
        sweep_dirty_object_if_space_new(tgc, Scar(ls));
      for (ls = S_G.unlocked_objects[g]; ls != Snil; ls = Scdr(ls))
        sweep_dirty_object_if_space_new(tgc, Scar(ls));
    }

  /* sweep the objects that "fasl.c" allocated directly into an older
     generation and that may still refer to younger objects. One whose
     segment is being collected is handled like any other object of
     its space (its segment already carries the target generation, so
     only `old_space` tells); the rest act as roots here, swept whole.
     Afterwards every target is in MAX_TG or older, so an entry whose
     object is in MAX_TG or younger is done. */
    {
      iptr i, j = 0;
      for (i = 0; i < S_G.young_ref_n; i++) {
        young_ref_entry e = S_G.young_ref[i];
        ptr p = e.obj;
        seginfo *p_si = SegInfo(ptr_get_segment(p));
        if (!p_si->old_space) {
          IGEN pg = p_si->generation;
          /* sweep only when something it refers to may be collected
             now; afterwards everything it refers to is in MIN_TG or
             older, so remember that and skip collections that do not
             reach MIN_TG. The entry is done once nothing it refers to
             is younger than the object itself: ordinary dirty tracking
             covers later mutations. */
          if (e.youngest <= MAX_CG) {
            if (Scodep(p)) {
              /* sweeping a static code object normally drops its
                 relocation table, since static code is assumed to be
                 final; this one still refers to younger objects and
                 will be swept again, so keep the table until nothing
                 it refers to is younger than the code itself */
              IBOOL retain = S_G.retain_static_relocation;
              S_G.retain_static_relocation = 1;
              SET_SWEEP_REGION(SWEEP_REGION_OF(p_si->region, p_si->space, p_si->generation));
              SET_SWEEP_OBJECT(p);
              sweep_code_object(tgc, p, pg);
              remset_code_reloc(tgc, p);
              SET_SWEEP_OBJECT((ptr)0);
              S_G.retain_static_relocation = retain;
              e.youngest = young_ref_code_youngest(p);
              if ((e.youngest >= pg) && (pg == static_generation) && !retain
                  && !(CODETYPE(p) & (code_flag_template << code_flags_offset)))
                CODERELOC(p) = (ptr)0;
            } else {
              SET_SWEEP_REGION(SWEEP_REGION_OF(p_si->region, p_si->space, p_si->generation));
              PEND_OBJECT(p);
              /* an object whose fields cannot be scanned by card (a record
                 in `space_pure_typed_object`, see `S_record_init_old`) is
                 remembered by object, also as a pending entry */
              if (region_by_object_space(p_si->space)) SET_SWEEP_OBJECT(p);
              sweep(tgc, p, pg);
              SET_SWEEP_OBJECT((ptr)0);
              e.youngest = MIN_TG;
            }
          }
          if (e.youngest < pg)
            S_G.young_ref[j++] = e;
        }
      }
      S_G.young_ref_n = j;
      if (j == 0) S_G.young_ref_max_gen = 0;
    }

#ifdef ENABLE_REGION_GC
    if (tgc->region_gc) region_gc_roots(tgc);
#endif

  /* prepare to sweep areas marked dirty by assignments into older generations */
    setup_sweep_dirty(tgc);

    parallel_sweep_dirty_and_generation(tgc);

#ifdef ENABLE_REGION_TRANSFER
    /* deferred edges between regions, before anything decides on
       liveness (guardians, weak pairs); later phases do not defer */
    if (tgc->region_defer) {
      resolve_region_edges(tgc);
      tgc->region_defer = 0;
    }
#endif
    SET_SWEEP_REGION(REGION_ROOT);

    teardown_sweepers();

    pre_finalization_size = target_generation_space_so_far(tgc);

  /* handle guardians */
    {   ptr pend_hold_ls, final_ls, pend_final_ls, maybe_final_ordered_ls;
        ptr obj, rep, tconc, next;
        IBOOL do_ordered = 0;

      /* move each entry in guardian lists into one of:
       *   pend_hold_ls     if obj accessible
       *   final_ls         if obj not accessible and tconc accessible
       *   pend_final_ls    if obj not accessible and tconc not accessible
       * When a pend_hold_ls or pend_final_ls entry is tconc is
       * determined to be accessible, then it moves to hold_ls or
       * final_ls. When an entry in pend_hold_ls or pend_final_ls can't
       * be moved to final_ls or hold_ls, the entry moves into a
       * seginfo's trigger list (to avoid quadratic-time processing of
       * guardians). When the trigger fires, the entry is added to
       * recheck_guardians_ls, which is sorted back into pend_hold_ls
       * and pend_final_ls for another iteration.
       * Ordered and unordered guardian entries start out together;
       * when final_ls is processed, ordered entries are delayed by
       * moving them into maybe_final_ordered_ls, which is split back
       * into final_ls and pend_hold_ls after all unordered entries
       * have been handled. */
        pend_hold_ls = final_ls = pend_final_ls = maybe_final_ordered_ls = Snil;
        recheck_guardians_ls = Snil;

        for (ls = S_threads; ls != Snil; ls = Scdr(ls)) {
          ptr tc = (ptr)THREADTC(Scar(ls));
          partition_guardians(GUARDIANENTRIES(tc), NONSTATICINHEAP);
          GUARDIANENTRIES(tc) = Snil;
        }

        for (g = 0; g <= MAX_CG; g += 1) {
          partition_guardians(S_G.guardians[g], ALWAYSTRUE);
          S_G.guardians[g] = Snil;
        }
#ifdef ENABLE_REGION_GC
        if (tgc->region_gc) {
          /* entries in older generations that involve the region's
             segments; the rest stay */
          for (g = 1; g <= S_G.max_nonstatic_generation; g += 1) {
            ptr keep = Snil, involved = Snil, gls, gnext;
            for (gls = S_G.guardians[g]; gls != Snil; gls = gnext) {
              gnext = GUARDIANNEXT(gls);
              if (guardian_involves_old_space(gls)) {
                INITGUARDIANNEXT(gls) = involved;
                involved = gls;
              } else {
                INITGUARDIANNEXT(gls) = keep;
                keep = gls;
              }
            }
            S_G.guardians[g] = keep;
            partition_guardians(involved, ALWAYSTRUE);
          }
        }
#endif

       /* invariants after partition_guardians:
        * for entry in pend_hold_ls, obj is !OLDSPACE
        * for entry in final_ls, obj is OLDSPACE
        * for entry in final_ls, tconc is !OLDSPACE
        * for entry in pend_final_ls, obj and tconc are OLDSPACE
        */

        while (1) {
            IBOOL relocate_rep = final_ls != Snil;

          /* relocate & add the final objects to their tconcs */
            ls = final_ls; final_ls = Snil;
            for (; ls != Snil; ls = next) {
                ptr old_end, new_end;

                next = GUARDIANNEXT(ls);

                rep = GUARDIANREP(ls);
              /* ftype_guardian_rep is a marker for reference-counted ftype pointer */
                if (rep == ftype_guardian_rep) {
                  INT b; iptr *addr;
                  rep = GUARDIANOBJ(ls);
                  if (FWDMARKER(rep) == forward_marker) rep = FWDADDRESS(rep);
                /* Caution: Building in assumption about shape of an ftype pointer */
                  addr = TO_VOIDP(RECORDINSTIT(rep, 0));
                  LOCKED_DECR(addr, b);
                  if (!b) continue;
                }

                if (!do_ordered && (GUARDIANORDERED(ls) == Strue)) {
                  /* Sweep from the representative, but don't copy the
                     representative itself; if the object stays uncopied by
                     the end, then the entry is really final, and we copy the
                     representative only at that point; crucially, the
                     representative can't itself be a tconc, so we
                     won't discover any new tconcs at that point. */
                  ptr obj = GUARDIANOBJ(ls);
                  seginfo *o_si = SegInfo(ptr_get_segment(obj));
                  if (FORWARDEDP(obj, o_si) || new_marked(o_si, obj)) {
                    /* Object is reachable, so we might as well move
                       this one to the hold list --- via pend_hold_ls, which
                       leads to a copy to move to hold_ls */
                    INITGUARDIANNEXT(ls) = pend_hold_ls;
                    pend_hold_ls = ls;
                  } else {
                    seginfo *si;
                    if (!FIXMEDIATE(rep) && (si = MaybeSegInfo(ptr_get_segment(rep))) != NULL && si->old_space) {
                      /* mark things reachable from `rep`, but not `rep` itself, unless
                         `rep` is immediately reachable from itself */
                      PUSH_BACKREFERENCE(ls)
                      sweep_in_old(tgc, rep);
                      POP_BACKREFERENCE()
                    }
                    INITGUARDIANNEXT(ls) = maybe_final_ordered_ls;
                    maybe_final_ordered_ls = ls;
                  }
                } else {
                /* if tconc was old it's been forwarded */
                  tconc = GUARDIANTCONC(ls);

                  WITH_TOP_BACKREFERENCE(tconc, relocate_pure_now(&rep));

                  old_end = Scdr(tconc);
                  new_end = S_cons_in(tc, space_impure, 0, FIX(0), FIX(0));
#ifdef ENABLE_OBJECT_COUNTS
                  S_G.countof[0][countof_pair] += 1;
#endif /* ENABLE_OBJECT_COUNTS */

                  /* These assignments may trigger card marking or additions to `new_dirty_cards`: */
                  SETCAR(old_end,rep);
                  SETCDR(old_end,new_end);
                  SETCDR(tconc,new_end);
                }
            }

          /* copy each entry in pend_hold_ls into hold_ls if tconc accessible */
            ls = pend_hold_ls; pend_hold_ls = Snil;
            for ( ; ls != Snil; ls = next) {
              ptr p;
              seginfo *t_si;
#ifdef CONSTANT_TARGET_GENERATION
              g = MAX_TG;
#else
              seginfo *g_si;
              g_si = SegInfo(ptr_get_segment(ls));
              g = TARGET_GENERATION(g_si);
#endif

              next = GUARDIANNEXT(ls); 

              /* discard static pend_hold_ls entries */
              if (g == static_generation) continue;
              
              tconc = GUARDIANTCONC(ls);

              t_si = SegInfo(ptr_get_segment(tconc));
              
              if (t_si->old_space && !new_marked(t_si, tconc)) {
                if (FWDMARKER(tconc) == forward_marker)
                  tconc = FWDADDRESS(tconc);
                else {
                  INITGUARDIANPENDING(ls) = FIX(GUARDIAN_PENDING_HOLD);
                  add_pending_guardian(ls, tconc);
                  continue;
                }
              }
              
              rep = GUARDIANREP(ls);
              WITH_TOP_BACKREFERENCE(tconc, relocate_pure_now(&rep));
              relocate_rep = 1;

#ifdef ENABLE_OBJECT_COUNTS
                S_G.countof[g][countof_guardian] += 1;
#endif /* ENABLE_OBJECT_COUNTS */

                /* In backreference mode, we rely on sweep of the guardian
                   entry not registering any backreferences. Otherwise,
                   bogus pair pointers would get created. */
                find_gc_room(tgc, space_pure, g, type_untyped, size_guardian_entry, p);
                INITGUARDIANOBJ(p) = GUARDIANOBJ(ls);
                INITGUARDIANREP(p) = rep;
                INITGUARDIANTCONC(p) = tconc;
                INITGUARDIANNEXT(p) = S_G.guardians[g];
                INITGUARDIANORDERED(p) = GUARDIANORDERED(ls);
                INITGUARDIANPENDING(p) = FIX(0);
                S_G.guardians[g] = p;
            }

            if (!relocate_rep && !do_ordered && maybe_final_ordered_ls != Snil) {
              /* Switch to finishing up ordered. Move all maybe-final
                 ordered entries to final_ls and pend_hold_ls */
              do_ordered = relocate_rep = 1;
              ls = maybe_final_ordered_ls; maybe_final_ordered_ls = Snil;
              for (; ls != Snil; ls = next) {
                ptr obj = GUARDIANOBJ(ls);
                seginfo *o_si = SegInfo(ptr_get_segment(obj));
                next = GUARDIANNEXT(ls);
                if (FORWARDEDP(obj, o_si) || new_marked(o_si, obj)) {
                  /* Will defintely move to hold_ls, but the entry
                     must be copied to move from pend_hold_ls to
                     hold_ls: */
                  INITGUARDIANNEXT(ls) = pend_hold_ls;
                  pend_hold_ls = ls;
                } else {
                  INITGUARDIANNEXT(ls) = final_ls;
                  final_ls = ls;
                }
              }
            }

            if (!relocate_rep) break;

            sweep_generation(tgc);

            ls = recheck_guardians_ls; recheck_guardians_ls = Snil;
            for ( ; ls != Snil; ls = next) {
              next = GUARDIANNEXT(ls);
              if (GUARDIANPENDING(ls) == FIX(GUARDIAN_PENDING_HOLD)) {
                INITGUARDIANNEXT(ls) = pend_hold_ls;
                pend_hold_ls = ls;
              } else {
                INITGUARDIANNEXT(ls) = pend_final_ls;
                pend_final_ls = ls;
              }
            }
            
          /* move each entry in pend_final_ls into one of:
           *   final_ls         if tconc forwarded or marked
           *   pend_final_ls    if tconc not forwarded or marked
           * where the output pend_final_ls coresponds to pending in a segment */
            ls = pend_final_ls; pend_final_ls = Snil;
            for ( ; ls != Snil; ls = next) {
                tconc = GUARDIANTCONC(ls); next = GUARDIANNEXT(ls);

                if (FWDMARKER(tconc) == forward_marker) {
                    INITGUARDIANTCONC(ls) = FWDADDRESS(tconc);
                    INITGUARDIANNEXT(ls) = final_ls;
                    final_ls = ls;
                } else {
#ifndef NO_NEWSPACE_MARKS
                  seginfo *t_si = SegInfo(ptr_get_segment(tconc));
#endif
                  if (new_marked(t_si, tconc)) {
                    INITGUARDIANNEXT(ls) = final_ls;
                    final_ls = ls;
                  } else {
                    INITGUARDIANPENDING(ls) = FIX(GUARDIAN_PENDING_FINAL);
                    add_pending_guardian(ls, tconc);
                  }
                }
            }
        }
    }

    S_G.bytes_finalized = target_generation_space_so_far(tgc) - pre_finalization_size;
    {
      iptr post_phantom_bytes = 0;
      for (g = MIN_TG; g <= MAX_TG; g++) {
        post_phantom_bytes += S_G.bytesof[g][countof_phantom];
      }
      S_adjustmembytes(post_phantom_bytes - pre_phantom_bytes);
    }

  /* handle weak pairs */
    resweep_dirty_weak_pairs(tgc);
    resweep_weak_pairs(tgc, oldweakspacesegments);

   /* still-pending ephemerons all go to bwp */
    finish_pending_ephemerons(tgc, oldspacesegments);

    ACCUM_REAL_TIME(collect_accum, step, start);
    REPORT_TIME(fprintf(stderr, "%d coll  +%ld ms  %ld ms  [real time]\n",
                        MAX_CG, step, collect_accum));

   /* post-gc oblist handling.  rebuild old buckets in the target generation, pruning unforwarded symbols */
    { bucket_list *bl; bucket *b, *bnext; bucket_pointer_list *bpl; bucket **pb; ptr sym;
      for (bpl = buckets_to_rebuild; bpl != NULL; bpl = bpl->cdr) {
        pb = bpl->car;
        for (b = TO_VOIDP((uptr)TO_PTR(*pb) - 1); b != NULL && ((uptr)TO_PTR(b->next) & 1); b = bnext) {
          bnext = TO_VOIDP((uptr)TO_PTR(b->next) - 1);
          sym = b->sym;
          si = SegInfo(ptr_get_segment(sym));
          if (new_marked(si, sym) || (FWDMARKER(sym) == forward_marker && ((sym = FWDADDRESS(sym)) || 1))) {
            IGEN g = si->generation;
            find_gc_room_voidp(tgc, space_data, g, ptr_align(sizeof(bucket)), b);
#ifdef ENABLE_OBJECT_COUNTS
            S_G.countof[g][countof_oblist] += 1;
            S_G.bytesof[g][countof_oblist] += sizeof(bucket);
#endif /* ENABLE_OBJECT_COUNTS */
            b->sym = sym;
            *pb = b;
            pb = &b->next;
            if (g != static_generation) {
              find_gc_room_voidp(tgc, space_data, g, ptr_align(sizeof(bucket_list)), bl);
#ifdef ENABLE_OBJECT_COUNTS
              S_G.countof[g][countof_oblist] += 1;
              S_G.bytesof[g][countof_oblist] += sizeof(bucket_list);
#endif /* ENABLE_OBJECT_COUNTS */
              bl->car = b;
              bl->cdr = S_G.buckets_of_generation[g];
              S_G.buckets_of_generation[g] = bl;
            }
          } else {
            S_G.oblist_count -= 1;
          }
        }
        *pb = b;
      }
    }

  /* rebuild rtds_with_counts lists, dropping otherwise inaccessible rtds */
    { IGEN g, newg; ptr ls, p; seginfo *si;
      for (g = MAX_CG; g >= 0; g -= 1) {
        for (ls = S_G.rtds_with_counts[g], S_G.rtds_with_counts[g] = Snil; ls != Snil; ls = Scdr(ls)) {
          p = Scar(ls);
          si = SegInfo(ptr_get_segment(p));
          if (!si->old_space || new_marked(si, p)) {
            newg = TARGET_GENERATION(si);
            S_G.rtds_with_counts[newg] = S_cons_in(tc, space_impure, newg, p, S_G.rtds_with_counts[newg]);
#ifdef ENABLE_OBJECT_COUNTS
            S_G.countof[newg][countof_pair] += 1;
#endif
          } else if (FWDMARKER(p) == forward_marker) {
            p = FWDADDRESS(p);
            newg = GENERATION(p);
            S_G.rtds_with_counts[newg] = S_cons_in(tc, space_impure, newg, p, S_G.rtds_with_counts[newg]);
#ifdef ENABLE_OBJECT_COUNTS
            S_G.countof[newg][countof_pair] += 1;
#endif
          }
        }
      }
    }

#ifndef WIN32
  /* rebuild child_process list, reaping any that have died and refusing
     to promote into the static generation. */
    { IGEN g, newg; ptr ls, newls;
      for (g = MAX_CG; g >= 0; g -= 1) {
        newg = compute_target_generation(g);
        if (newg == static_generation) newg = S_G.max_nonstatic_generation;
        newls = newg == g ? Snil : S_child_processes[newg];
        for (ls = S_child_processes[g], S_child_processes[g] = Snil; ls != Snil; ls = Scdr(ls)) {
          INT pid = UNFIX(Scar(ls)), status, retpid;
          retpid = waitpid(pid, &status, WNOHANG);
          if (retpid == 0 || (retpid == pid && !(WIFEXITED(status) || WIFSIGNALED(status)))) {
            newls = S_cons_in(tc, space_impure, newg, FIX(pid), newls);
#ifdef ENABLE_OBJECT_COUNTS
            S_G.countof[newg][countof_pair] += 1;
#endif /* ENABLE_OBJECT_COUNTS */
          }
        }
        S_child_processes[newg] = newls;
      }
    }
#endif /* WIN32 */

#ifdef ENABLE_REMSETS
    remsets_after_sweep(tgc);
    if (MAX_CG == S_G.max_nonstatic_generation) S_remsets_set_valid(1);
# ifdef ENABLE_REGION_GC
    was_region_gc = tgc->region_gc;
    tgc->region_gc = 0;
# endif
#elif defined(PENDING_REMSETS)
    remsets_after_sweep(tgc);
#elif !defined(NO_REGIONS)
    S_remsets_set_valid(0); /* this collector does not keep them */
#endif

    copy_and_clear_list_bits(tgc, oldspacesegments);

  /* move copied old space segments to empty space, and promote
     marked old space segments to the target generation */
    for (si = oldspacesegments; si != NULL; si = nextsi) {
      nextsi = si->next;
      si->old_space = 0;
      si->use_marks = 0;
      if (si->marked_mask != NULL) {
        IGEN tg;
        si->min_dirty_byte = 0xff;
        if (si->space != space_data) {
          int d;
          for (d = 0; d < cards_per_segment; d += sizeof(ptr)) {
            iptr *dp = (iptr *)(si->dirty_bytes + d);
            /* fill sizeof(iptr) bytes at a time with 0xff */
            *dp = -1;
          }
        }
        tg = si->generation;
        if (tg == static_generation) S_G.number_of_nonstatic_segments -= 1;
        s = si->space;
        si->next = S_G.occupied_segments[tg][s];
        S_G.occupied_segments[tg][s] = si;
        S_G.bytes_of_space[tg][s] += si->marked_count;
#ifdef ENABLE_REGION_GC
        /* `collect_region_segments` takes a collected region segment's
           bytes off its generation as well as off its space, since a
           region-local collection does not reset the counters of the
           generations that it collects; what stays is counted again
           here. Every other collection resets `bytes_of_generation` for
           the generations it collects and counts the copies again as it
           makes them, and does not count marked bytes again, which this
           change leaves as it was. */
        if (was_region_gc) S_G.bytes_of_generation[tg] += si->marked_count;
#endif
        si->trigger_guardians = 0;
#ifdef PRESERVE_FLONUM_EQ
        si->forwarded_flonums = 0;
#endif
      } else {
        IBOOL for_code = (si->space == space_code);
        chunkinfo *chunk = si->chunk, **chunks = (for_code ? S_code_chunks : S_chunks);
        S_G.number_of_nonstatic_segments -= 1;
        S_G.number_of_empty_segments += 1;
        if (si->region != 0) {
          (void)S_region_add_segments(si->region, -1);
          si->region = 0;
        }
        si->space = space_empty;
        si->next = chunk->unused_segs;
        chunk->unused_segs = si;
#ifdef WIPECLEAN
        memset((void *)build_ptr(si->number,0), 0xc7, bytes_per_segment);
#endif
        if ((chunk->nused_segs -= 1) == 0) {
          if (chunk->bytes != (minimum_segment_request + 1) * bytes_per_segment) {
            /* release oversize chunks back to the O/S immediately to avoid allocating
             * small stuff into them and thereby invite fragmentation */
            S_free_chunk(chunk, for_code);
          } else {
            S_move_to_chunk_list(chunk, &chunks[PARTIAL_CHUNK_POOLS]);
          }
        } else {
          S_move_to_chunk_list(chunk, &chunks[PARTIAL_CHUNK_POOLS-1]);
        }
      }
    }

    S_G.g0_bytes_after_last_gc = S_G.bytes_of_generation[0];

    if (MAX_CG >= S_G.min_free_gen) S_free_chunks();

#if defined(WRITE_XOR_EXECUTE_CODE)
    /* any new allocation of code needs to happen on a new page; the
       areas that other memory regions parked would be resumed by a later
       allocation (see "parking.c"), so they are closed off, too */
    for (ls = S_threads; ls != Snil; ls = Scdr(ls)) {
      ptr t_tc = (ptr)THREADTC(Scar(ls));
      for (g = 0; g <= MAX_TG; g++) {
        S_close_off_thread_local_segment(t_tc, space_code, g);
        S_close_parked_space_cursors(THREAD_GC(t_tc), space_code, g);
      }
    }
#endif

    S_flush_instruction_cache(tc);
    S_thread_end_code_write(tc, cw_maxg, 0, NULL, 0);

#ifndef NO_DIRTY_NEWSPACE_POINTERS
    /* mark dirty those newspace cards to which we've added wrong-way pointers */
    { dirtycardinfo *ndc;
      for (ndc = S_G.new_dirty_cards; ndc != NULL; ndc = ndc->next)
        S_mark_card_dirty(ndc->card, ndc->youngest);
    }
#endif /* !NO_DIRTY_NEWSPACE_POINTERS */

    if (S_checkheap) S_check_heap(1, MAX_CG);

   /* post-collection rehashing of tlcs.
      must come after any use of relocate.
      logically comes after gc is entirely complete */
    while (tlcs_to_rehash != Snil) {
      ptr b, next; uptr old_idx, new_idx;
      ptr tlc = Scar(tlcs_to_rehash);
      ptr ht = TLCHT(tlc);
      ptr vec; uptr veclen; ptr key;

      if (Sboxp(ht)) {
       /* not an entry of an eq hashtable: the tlc belongs to a table
          that is managed outside of the collector, and the box holds
          the number of that table's entries whose keys are already
          reclaimed; no bucket to maintain, just the count, and
          clearing the next field keeps the tlc from being counted
          again.  Only a tlc whose next field is not #f is on this
          list, since that is a condition of registering it, but the
          test is here so that the count stays right if some other
          path ever registers one twice. */
        if (TLCNEXT(tlc) != Sfalse && Scar(TLCKEYVAL(tlc)) == Sbwp_object) {
          ptr n = Sunbox(ht);
          INITTLCNEXT(tlc) = Sfalse;
          if (Sfixnump(n)) INITBOXREF(ht) = FIX(UNFIX(n) + 1);
        }
        tlcs_to_rehash = Scdr(tlcs_to_rehash);
        continue;
      }

      vec = PTRFIELD(ht,eq_hashtable_vec_disp);
      veclen = Svector_length(vec);
      key = Scar(TLCKEYVAL(tlc));

     /* scan to end of bucket to find the index */
      for (b = TLCNEXT(tlc); !Sfixnump(b); b = TLCNEXT(b));
      old_idx = UNFIX(b);

      if (key == Sbwp_object && PTRFIELD(ht,eq_hashtable_subtype_disp) != FIX(eq_hashtable_subtype_normal)) {
       /* remove tlc */
        b = Svector_ref(vec, old_idx);
        if (b == tlc) {
          SETVECTIT(vec, old_idx, TLCNEXT(b));
        } else {
          for (;;) { next = TLCNEXT(b); if (next == tlc) break; b = next; }
          SETTLCNEXT(b,TLCNEXT(next));
        }
        INITTLCNEXT(tlc) = Sfalse;
        INITPTRFIELD(ht,eq_hashtable_size_disp) = FIX(UNFIX(PTRFIELD(ht,eq_hashtable_size_disp)) - 1);
      } else if ((new_idx = eq_hash(key) & (veclen - 1)) != old_idx) {
       /* remove tlc from old bucket */
        b = Svector_ref(vec, old_idx);
        if (b == tlc) {
          SETVECTIT(vec, old_idx, TLCNEXT(b));
        } else {
          for (;;) { next = TLCNEXT(b); if (next == tlc) break; b = next; }
          SETTLCNEXT(b,TLCNEXT(next));
        }
       /* and add to new bucket */
        SETTLCNEXT(tlc, Svector_ref(vec, new_idx));
        SETVECTIT(vec, new_idx, tlc);
      }
      tlcs_to_rehash = Scdr(tlcs_to_rehash);
    }

    /* Promote opportunistic 1-shot continuations, because we can no
       longer cache one and we can no longer reliably fuse the stack
       back. */
    while (conts_to_promote != Snil) {
      S_promote_to_multishot(CONTLINK(Scar(conts_to_promote)));
      conts_to_promote = Scdr(conts_to_promote);
    }

    S_resize_oblist();

    /* tell profile_release_counters to look for bwp'd counters at least through max_tg */
    if (S_G.prcgeneration < MAX_TG) S_G.prcgeneration = MAX_TG;

    if (tgc->sweep_stack_start != tgc->sweep_stack)
      S_error_abort("gc: sweep stack ended non-empty");

    S_G.bitmask_overhead[0] += tgc->bitmask_overhead[0];
    tgc->bitmask_overhead[0] = 0;
    for (g = MIN_TG; g <= MAX_TG; g++)
      S_G.bitmask_overhead[g] += tgc->bitmask_overhead[g];

    tgc->queued_fire = 0;

    ACCUM_REAL_TIME(all_accum, astep, astart);
    REPORT_TIME(fprintf(stderr, "%d all   +%ld ms  %ld ms  [real time]\n", MAX_CG, astep, all_accum));

    if (count_roots_ls != Sfalse) {
#ifdef ENABLE_OBJECT_COUNTS
      return count_roots_counts;
#else
      return Snil;
#endif
    } else
      return Svoid;
}

#ifdef ENABLE_PARALLEL

static void push_remote_sweep(thread_gc *tgc, ptr p, thread_gc *remote_tgc) {
  if (tgc->send_remote_sweep_stack == tgc->send_remote_sweep_stack_limit)
    enlarge_stack(tgc,
                  &tgc->send_remote_sweep_stack,
                  &tgc->send_remote_sweep_stack_start,
                  &tgc->send_remote_sweep_stack_limit,
                  2 * ptr_bytes);
  ((ptr *)TO_VOIDP(tgc->send_remote_sweep_stack))[0] = p;
  ((ptr *)TO_VOIDP(tgc->send_remote_sweep_stack))[1] = TO_PTR(remote_tgc);
  tgc->send_remote_sweep_stack = (ptr)((uptr)tgc->send_remote_sweep_stack + 2 * ptr_bytes);
  tgc->sweep_change = SWEEP_CHANGE_PROGRESS;
}

#endif

#ifdef NO_REGIONS
/* no parked bump areas without regions */
# define sweep_space(s, from_g, body) do {                              \
    sweep_space_segments(s, from_g, body);                              \
    sweep_space_bump_range(s, from_g, body);                            \
  } while (0)
#else
# define sweep_space(s, from_g, body) do {                              \
    sweep_space_segments(s, from_g, body);                              \
    sweep_space_bump_range(s, from_g, body);                            \
    sweep_space_parked(s, from_g, body);                                \
  } while (0)
#endif

/* Sweeps the unswept parts of parked bump areas (see
   `S_switch_cursor_region`); sweeping can park more */
#define sweep_space_parked(s, from_g, body) do {                        \
    ptr SL, NL;                                                         \
    while (S_parked_take_range(tgc, from_g, s, &SL, &NL)) {             \
      sl = TO_VOIDP(SL);                                                \
      nl = TO_VOIDP(NL);                                                \
      SET_SWEEP_REGION(SWEEP_REGION_OF(SegInfo(addr_get_segment(TO_PTR(sl)))->region, s, from_g)); \
      PEND_RANGE(sl, nl);                                               \
      pp = sl;                                                          \
      while (pp != nl) {                                                \
        p = *pp;                                                        \
        do body while (0);                                              \
      }                                                                 \
      COUNT_SWEPT_BYTES(sl, nl);                                        \
    }                                                                   \
  } while (0)

#define sweep_space_segments(s, from_g, body) do {                      \
    while ((si = (seginfo *)TO_VOIDP(tgc->sweep_next[from_g][s])) != NULL) { \
      tgc->sweep_next[from_g][s] = si->sweep_next;                      \
      SET_SWEEP_REGION(SWEEP_REGION_OF(si->region, s, si->generation)); \
      pp = TO_VOIDP(si->sweep_start);                                   \
      while ((p = *pp) != forward_marker) {                             \
        do body while (0);                                              \
      }                                                                 \
      PEND_RANGE(TO_VOIDP(si->sweep_start), pp);                        \
      COUNT_SWEPT_BYTES(si->sweep_start, pp);                           \
      save_resweep(s, si);                                              \
    }                                                                   \
  } while (0)

#define sweep_space_bump_range(s, from_g, body) do {                    \
    PEND_RUN_DECL;                                                      \
    slp = &tgc->sweep_loc[from_g][s];                                   \
    nlp = &tgc->next_loc[from_g][s];                                    \
    while ((sl = TO_VOIDP(*slp)) != (nl = TO_VOIDP(*nlp))) {            \
      *slp = TO_PTR(nl);                                                \
      SET_SWEEP_REGION(SWEEP_REGION_OF(tgc->cursor_region[from_g][s], s, from_g)); \
      PEND_RUN(sl, nl);                                                 \
      pp = sl;                                                          \
      while (pp != nl) {                                                \
        p = *pp;                                                        \
        do body while (0);                                              \
      }                                                                 \
      COUNT_SWEPT_BYTES(sl, nl);                                        \
    }                                                                   \
    PEND_RUN_END();                                                     \
  } while (0)

#define save_resweep(s, si) do {                  \
    if (s == space_weakpair) {                    \
      GC_MUTEX_ACQUIRE();                         \
      si->sweep_next = resweep_weak_segments;     \
      resweep_weak_segments = si;                 \
      GC_MUTEX_RELEASE();                         \
    }                                             \
  } while (0)

static void resweep_weak_pairs(thread_gc *tgc, seginfo *oldweakspacesegments) {
    IGEN from_g;
    ptr *pp, p, *nl, ls;
    seginfo *si;

    for (ls = S_threads; ls != Snil; ls = Scdr(ls)) {
      thread_gc *s_tgc = THREAD_GC(THREADTC(Scar(ls)));
      for (from_g = MIN_TG; from_g <= MAX_TG; from_g += 1) {
        /* By starting from `base_loc`, we may needlessly sweep pairs in `MAX_TG`
           that were allocated before the GC, but that's ok. Could consult
           `orig_next_loc` to detect that case. */
        pp = TO_VOIDP(s_tgc->base_loc[from_g][space_weakpair]);
        nl = TO_VOIDP(s_tgc->next_loc[from_g][space_weakpair]);
        while (pp != nl) {
          p = *pp;
          forward_or_bwp(tgc, from_g, pp, p);
          pp += 2;
        }
        { /* and parked areas (see `S_switch_cursor_region`) */
          U32 i = 0;
          ptr base, next;
          while (S_parked_area(s_tgc, from_g, space_weakpair, &i, &base, &next)) {
            pp = TO_VOIDP(base);
            nl = TO_VOIDP(next);
            while (pp != nl) {
              p = *pp;
              forward_or_bwp(tgc, from_g, pp, p);
              pp += 2;
            }
          }
        }
      }
    }

   for (si = resweep_weak_segments; si != NULL; si = si->sweep_next) {
     pp = TO_VOIDP(build_ptr(si->number, 0));
     while ((p = *pp) != forward_marker) {
       forward_or_bwp(tgc, si->generation, pp, p);
       pp += 2;
     }
   }

   for (si = oldweakspacesegments; si != NULL; si = si->next) {
     if (si->space != space_weakpair)
       break;
     if (si->marked_mask) {
       uptr i;
       for (i = 0; i < segment_bitmap_bytes; i++) {
         int mask = si->marked_mask[i];
         if (mask != 0) {
           /* Assuming 4 pairs per 8 words */
           pp = TO_VOIDP(build_ptr(si->number, (i << (log2_ptr_bytes+3))));
           if (mask & 0x1)
             forward_or_bwp(tgc, si->generation, pp, *pp);
           pp += 2;
           if (mask & 0x4)
             forward_or_bwp(tgc, si->generation, pp, *pp);
           pp += 2;
           if (mask & 0x10)
             forward_or_bwp(tgc, si->generation, pp, *pp);
           pp += 2;
           if (mask & 0x40)
             forward_or_bwp(tgc, si->generation, pp, *pp);
         }
       }
     }
   }
}

static void forward_or_bwp(NO_DIRTY_NEWSPACE_UNUSED thread_gc *tgc, NO_DIRTY_NEWSPACE_UNUSED IGEN from_g,
                           ptr *pp, ptr p) {
  seginfo *si;
#ifndef NO_DIRTY_NEWSPACE_POINTERS
  /* adapted from relocate_impure_help_help */
  if (!FIXMEDIATE(p) && (si = MaybeSegInfo(ptr_get_segment(p))) != NULL) {
    IGEN __to_g;
    if (!si->old_space || new_marked(si, p)) {
      __to_g = TARGET_GENERATION(si);
    } else if (FORWARDEDP(p, si)) {
      *pp = GET_FWDADDRESS(p);
      __to_g = TARGET_GENERATION(si);
    } else {
      *pp = Sbwp_object;
      __to_g = static_generation;
    }
    if (__to_g < from_g) S_record_new_dirty_card(tgc, pp, __to_g);
    if (*pp != Sbwp_object) remset_record_slot(tgc, pp);
  }
#else
  if (!FIXMEDIATE(p) && (si = MaybeSegInfo(ptr_get_segment(p))) != NULL && si->old_space && !new_marked(si, p)) {
    if (FORWARDEDP(p, si)) {
      *pp = GET_FWDADDRESS(p);
    } else {
      *pp = Sbwp_object;
    }
  }
#endif
}

static iptr sweep_generation_pass(thread_gc *tgc) {
  ptr *slp, *nlp; ptr *pp, *ppn, p, *nl, *sl; IGEN from_g;
  seginfo *si;
  iptr num_swept_bytes = 0;

  do {
    tgc->sweep_change = SWEEP_NO_CHANGE;

    num_swept_bytes += sweep_from_stack(tgc);

    for (from_g = MIN_TG; from_g <= MAX_TG; from_g += 1) {

      sweep_space(space_impure, from_g, {
          /* only pairs in these spaces in backreference mode */
          FLUSH_REMOTE_BLOCK
          SET_BACKREFERENCE(TYPE(TO_PTR(pp), type_pair));
          relocate_impure_help(pp, p, from_g);
          ppn = pp + 1;
          p = *ppn;
          relocate_impure_help(ppn, p, from_g);
          FLUSH_REMOTE(tgc, TYPE(TO_PTR(pp), type_pair)); /* can always treat as a pair to sweep words */
          pp = ppn + 1;
        });
      SET_BACKREFERENCE(Sfalse);

      sweep_space(space_symbol, from_g, {
          p = TYPE(TO_PTR(pp), type_symbol);
          sweep_symbol(tgc, p, from_g);
          pp += size_symbol / sizeof(ptr);
        });
      
      sweep_space(space_port, from_g, {
          p = TYPE(TO_PTR(pp), type_typed_object);
          sweep_port(tgc, p, from_g);
          pp += size_port / sizeof(ptr);
        });

      sweep_space(space_weakpair, from_g, {
          FLUSH_REMOTE_BLOCK
          SET_BACKREFERENCE(TYPE(TO_PTR(pp), type_pair));
          ppn = pp + 1;
          p = *ppn;
          relocate_impure_help(ppn, p, from_g);
          FLUSH_REMOTE(tgc, TYPE(TO_PTR(pp), type_pair));
          pp = ppn + 1;
        });
      SET_BACKREFERENCE(Sfalse);

      sweep_space(space_ephemeron, from_g, {
          p = TYPE(TO_PTR(pp), type_pair);
          add_ephemeron_to_pending(tgc, p);
          pp += size_ephemeron / sizeof(ptr);
        });

      sweep_space(space_pure, from_g, {
          FLUSH_REMOTE_BLOCK
          SET_BACKREFERENCE(TYPE(TO_PTR(pp), type_pair)); /* only pairs put here in backreference mode */
          relocate_impure_help(pp, p, from_g);
          ppn = pp + 1;
          p = *ppn;
          relocate_impure_help(ppn, p, from_g);
          FLUSH_REMOTE(tgc, TYPE(TO_PTR(pp), type_pair));
          pp = ppn + 1;
        });
      SET_BACKREFERENCE(Sfalse);

      sweep_space(space_continuation, from_g, {
          p = TYPE(TO_PTR(pp), type_closure);
          SET_SWEEP_OBJECT(p);
          sweep_continuation(tgc, p, from_g);
          remset_note_stack(tgc, p);
          SET_SWEEP_OBJECT((ptr)0);
          pp += size_continuation / sizeof(ptr);
        });

      sweep_space(space_pure_typed_object, from_g, {
          p = TYPE(TO_PTR(pp), type_typed_object);
          /* remembered by object, since its fields cannot be scanned by card */
          SET_SWEEP_OBJECT(p);
          pp = TO_VOIDP(((uptr)TO_PTR(pp) + sweep_typed_object(tgc, p, from_g)));
          SET_SWEEP_OBJECT((ptr)0);
        });

      sweep_space(space_code, from_g, {
          p = TYPE(TO_PTR(pp), type_typed_object);
          SET_SWEEP_OBJECT(p);
          sweep_code_object(tgc, p, from_g);
          remset_code_reloc(tgc, p);
          SET_SWEEP_OBJECT((ptr)0);
          pp += size_code(CODELEN(p)) / sizeof(ptr);
        });

      sweep_space(space_impure_record, from_g, {
          p = TYPE(TO_PTR(pp), type_typed_object);
          sweep_record(tgc, p, from_g);
          pp = TO_VOIDP((iptr)TO_PTR(pp) +
                        size_record_inst(UNFIX(RECORDDESCSIZE(RECORDINSTTYPE(p)))));
        });

      /* space used only as needed for backreferences: */
      sweep_space(space_impure_typed_object, from_g, {
          p = TYPE(TO_PTR(pp), type_typed_object);
          pp = TO_VOIDP((uptr)TO_PTR(pp) + sweep_typed_object(tgc, p, from_g));
        });

      /* space used only as needed for backreferences: */
      sweep_space(space_closure, from_g, {
          p = TYPE(TO_PTR(pp), type_closure);
          sweep(tgc, p, from_g);
          pp = TO_VOIDP((uptr)TO_PTR(pp) + size_object(p));
        });

      sweep_space(space_reference_array, from_g, {
          p = TYPE(TO_PTR(pp), type_typed_object);
          pp = TO_VOIDP((uptr)TO_PTR(pp) + sweep_typed_object(tgc, p, from_g));
        });

    }

    /* May add to the sweep stack: */
    send_and_receive_remote_sweeps(tgc);

    /* Waiting until sweeping doesn't trigger a change reduces the
       chance that an ephemeron must be registered as a
       segment-specific trigger or gets triggered for recheck, but
       it doesn't change the worst-case complexity. */
    if (tgc->sweep_change == SWEEP_NO_CHANGE)
      check_pending_ephemerons(tgc);

# ifdef ENABLE_MEASURE
    if ((tgc->sweep_change == SWEEP_NO_CHANGE)
        && measure_all_enabled) {
      flush_measure_stack(tgc);
    }
# endif
  } while (tgc->sweep_change == SWEEP_CHANGE_PROGRESS);

  return num_swept_bytes;
}

static void sweep_generation(thread_gc *tgc) {
  sweep_generation_pass(tgc);
}

void enlarge_stack(thread_gc *tgc, ptr *stack, ptr *stack_start, ptr *stack_limit, uptr grow_at_least) {
  uptr sz = ((uptr)*stack - (uptr)*stack_start);
  uptr new_sz = 2 * ((sz == 0) ? (uptr)sweep_stack_min_size : sz);
  ptr new_stack;
  if (new_sz - sz < grow_at_least) new_sz += grow_at_least;
  find_gc_room(tgc, space_data, 0, type_untyped, ptr_align(new_sz), new_stack);
  if (sz != 0)
    memcpy(TO_VOIDP(new_stack), TO_VOIDP(*stack_start), sz);
  tgc->bitmask_overhead[0] += ptr_align(new_sz);
  *stack_start = new_stack;
  *stack_limit = (ptr)((uptr)new_stack + new_sz);
  *stack = (ptr)((uptr)new_stack + sz);
}

iptr sweep_from_stack(thread_gc *tgc) {
  iptr num_swept_bytes = 0;
#if defined(TRACK_SWEEP_REGION) || defined(PENDING_REMSETS)
  seginfo *last_si = NULL;
#endif
#ifdef TRACK_SWEEP_REGION
  U32 last_region = 0;
  IBOOL last_by_object = 0;
#endif

  if (tgc->sweep_stack > tgc->sweep_stack_start) {
    while (tgc->sweep_stack > tgc->sweep_stack_start) {
      ptr p;
      seginfo *si;
      tgc->sweep_stack = (ptr)((uptr)tgc->sweep_stack - ptr_bytes);
      p = *(ptr *)TO_VOIDP(tgc->sweep_stack);
      /* Room for improvement: `si->generation` is needed only for
         objects that have impure fields. */
      si = SegInfo(ptr_get_segment(p));
#ifdef TRACK_SWEEP_REGION
      /* objects on the stack mostly come in runs from one segment, so
         the segment's sweep region and kind are kept for the next one;
         sweeping an object leaves the sweep region as it was (see
         `SWEEP_REGION_SAVE`), so it is set only for a new segment */
      if (si != last_si) {
        last_si = si;
        last_region = SWEEP_REGION_OF(si->region, si->space, si->generation);
        last_by_object = region_by_object_space(si->space);
        SET_SWEEP_REGION(last_region);
      }
      if (last_by_object) {
        /* objects whose fields cannot be scanned by card are remembered
           by object */
        SET_SWEEP_OBJECT(p);
        sweep(tgc, p, si->generation);
        if (si->space == space_continuation) remset_note_stack(tgc, p);
        else if (si->space == space_code) remset_code_reloc(tgc, p);
        SET_SWEEP_OBJECT((ptr)0);
      } else
        sweep(tgc, p, si->generation);
#else
# ifdef PENDING_REMSETS
      if (si->marked_mask) {
        if (si != last_si) {
          last_si = si;
          PEND_MARKED_SEGMENT(si);
        }
      } else
        PEND_OBJECT(p);
# endif
      if ((si->space == space_continuation) || (si->space == space_code)
          || (si->space == space_pure_typed_object) || (si->space == space_count_pure)) {
        SET_SWEEP_OBJECT(p);
        sweep(tgc, p, si->generation);
        if (si->space == space_continuation) remset_note_stack(tgc, p);
        else if (si->space == space_code) remset_code_reloc(tgc, p);
        SET_SWEEP_OBJECT((ptr)0);
      } else
        sweep(tgc, p, si->generation);
#endif
      COUNT_SWEPT_BYTES(0, size_object(p));
    }
  }

  return num_swept_bytes;
}
 
static iptr sweep_typed_object(thread_gc *tgc, ptr p, IGEN from_g) {
  ptr tf = TYPEFIELD(p);

  if (TYPEP(tf, mask_record, type_record)) {
    sweep_record(tgc, p, from_g);
    return size_record_inst(UNFIX(RECORDDESCSIZE(RECORDINSTTYPE(p))));
  } else if (TYPEP(tf, mask_thread, type_thread)) {
    sweep_thread(tgc, p);
    return size_thread;
  } else {
    /* We get here only if backreference mode pushed other typed objects into
       a typed space or if an object is a counting root */
    sweep(tgc, p, from_g);
    return size_object(p);
  }
}

typedef struct _weakseginfo {
  seginfo *si;
  IGEN youngest[cards_per_segment];
  struct _weakseginfo *next;
} weakseginfo;

static weakseginfo *weaksegments_to_resweep;

static void record_dirty_segment(IGEN from_g, IGEN to_g, seginfo *si) {
  if (si->min_dirty_byte != 0xff) {
    S_error_abort("record_dirty(gc): unexpected mutation while sweeping");
  }

  if (to_g < from_g) {
    seginfo *oldfirst;
    GC_MUTEX_ACQUIRE();
    oldfirst = DirtySegments(from_g, to_g);
    DirtySegments(from_g, to_g) = si;
    si->dirty_prev = &DirtySegments(from_g, to_g);
    si->dirty_next = oldfirst;
    if (oldfirst != NULL) oldfirst->dirty_prev = &si->dirty_next;
    si->min_dirty_byte = to_g;
    GC_MUTEX_RELEASE();
  }
}

static void add_weaksegments_to_resweep(weakseginfo *segs, weakseginfo *last_seg) {
  if (segs != NULL) {
    GC_MUTEX_ACQUIRE();
    last_seg->next = weaksegments_to_resweep;
    weaksegments_to_resweep = segs;
    GC_MUTEX_RELEASE();
  }
}

static void setup_sweep_dirty(NO_PARALLEL_UNUSED thread_gc *tgc) {
  IGEN from_g, to_g;

  weaksegments_to_resweep = NULL;

  /* clear dirty segment lists for copied generations */
  for (from_g = 1; from_g <= MAX_CG; from_g += 1) {
    for (to_g = 0; to_g < from_g; to_g += 1) {
      DirtySegments(from_g, to_g) = NULL;
    }
  }

#ifdef ENABLE_PARALLEL
  /* Move dirty-segment information to the right thread */
  for (from_g = MAX_CG + 1; from_g <= static_generation; INCRGEN(from_g)) {
    for (to_g = 0; to_g <= MAX_CG; to_g += 1) {
      seginfo *dirty_si, *nextsi;
      dirty_si = DirtySegments(from_g, to_g);
      DirtySegments(from_g, to_g) = NULL;
      for (; dirty_si != NULL; dirty_si = nextsi) {
        thread_gc *d_tgc;
        ISPC s;
        
        nextsi = dirty_si->dirty_next;
        s = dirty_si->space;

        if (s == space_new) {
          /* Must be a space that has only locked objects, which we sweeep every time */
          continue;
        }

        d_tgc = dirty_si->creator;
        if (d_tgc->tc == (ptr)0) d_tgc = tgc;

        dirty_si->dirty_next = DirtySegmentsAt(d_tgc->dirty_segments, from_g, to_g);
        DirtySegmentsAt(d_tgc->dirty_segments, from_g, to_g) = dirty_si;
      }
    }
  }
#endif
}

static uptr sweep_dirty_segments(thread_gc *tgc, seginfo **dirty_segments) {
  IGEN youngest, min_youngest;
  ptr *pp, *ppn, *ppend, *nl, start;
  uptr seg, d;
  ISPC s;
  IGEN from_g, to_g;
  seginfo *dirty_si, *nextsi;
  uptr num_swept_bytes = 0;
  weakseginfo *local_weaksegments_to_resweep = NULL, *last_local_weaksegments_to_resweep = NULL;

  PUSH_BACKREFERENCE(Snil) /* '() => from unspecified old object */

  /* no new dirty registrations should happen while sweeping */
  for (from_g = MAX_CG + 1; from_g <= static_generation; INCRGEN(from_g)) {
    for (to_g = 0; to_g <= MAX_CG; to_g += 1) {
      dirty_si = DirtySegmentsAt(dirty_segments, from_g, to_g);
      DirtySegmentsAt(dirty_segments, from_g, to_g) = NULL;
      for (; dirty_si != NULL; dirty_si = nextsi) {
        nextsi = dirty_si->dirty_next;
        seg = dirty_si->number;
        s = dirty_si->space;
        SET_SWEEP_REGION(SWEEP_REGION_OF(dirty_si->region, s, dirty_si->generation));

        /* a region-local collection unlinks its segments, but be safe */
        if (dirty_si->old_space) continue;

        /* reset min dirty byte so we can detect if byte is set while card is swept */
        dirty_si->min_dirty_byte = 0xff;

#ifndef ENABLE_PARALLEL
        if (s == space_new) {
          /* Must be a space that has only locked objects, which we sweeep every time */
          continue;
        }
#endif

        if (s == space_weakpair) {
          weakseginfo *next = local_weaksegments_to_resweep;
          find_gc_room_voidp(tgc, space_data, 0, ptr_align(sizeof(weakseginfo)), local_weaksegments_to_resweep);
          tgc->bitmask_overhead[0] += ptr_align(sizeof(weakseginfo));
          local_weaksegments_to_resweep->si = dirty_si;
          local_weaksegments_to_resweep->next = next;
          if (next == NULL)
            last_local_weaksegments_to_resweep = local_weaksegments_to_resweep;
        }
  
        min_youngest = 0xff;
        start = build_ptr(seg, 0);
        ppend = TO_VOIDP(start);

        /* The original allocation pointer may be relevant as the
           ending point. We assume that thread-local regions for all
           threads without a sweeper are terminated and won't get new
           allocations while dirty sweeping runs, while all
           allocations for a thread with a sweeper will be only using
           that tc, and no allocation happens for a non-target generation. */
#ifndef NO_REGIONS
        if (dirty_si->region != tgc->cursor_region[from_g][s])
          /* another region's bump area, which may be parked */
          nl = TO_VOIDP(S_parked_dirty_bound(tgc, from_g, s, dirty_si->region));
        else
#endif
        if (from_g == MAX_TG)
          nl = TO_VOIDP(tgc->orig_next_loc[s]);
        else
          nl = TO_VOIDP(tgc->next_loc[from_g][s]);

        d = 0;
        while (d < cards_per_segment) {
          uptr dend = d + sizeof(iptr);
          iptr *dp = (iptr *)(dirty_si->dirty_bytes + d);
          /* check sizeof(iptr) bytes at a time for 0xff */
          if (*dp == -1) {
            pp = ppend;
            ppend += bytes_per_card;
            d = dend;
          } else {
            while (d < dend) {
              pp = ppend;
              ppend += bytes_per_card / sizeof(ptr);
              if (pp <= nl && nl < ppend) ppend = nl;

              if (dirty_si->dirty_bytes[d] <= MAX_CG) {
                /* start out with assumption that we won't find any wrong-way pointers */
                youngest = 0xff;

                PEND_CARD(pp);

                COUNT_SWEPT_BYTES(pp, ppend);

                if ((s == space_impure) || (s == space_immobile_impure)
                    || (s == space_impure_typed_object) || (s == space_count_impure)
                    || (s == space_closure)
                    /* all pointers; listed only for a region's remembered set */
                    || (s == space_pure)) {
                  if (dirty_si->marked_mask) {
                    while (pp < ppend) {
                      /* handle two pointers at a time */
                      if (marked(dirty_si, TO_PTR(pp))) {
                        FLUSH_REMOTE_BLOCK
                        relocate_dirty(pp, youngest);
                        ppn = pp + 1;
                        relocate_dirty(ppn, youngest);
                        FLUSH_REMOTE(tgc, TYPE(TO_PTR(pp), type_pair));
                        pp = ppn + 1;
                      } else {
                        pp += 2;
                      }
                    }
                  } else {
                    while (pp < ppend && *pp != forward_marker) {
                      /* handle two pointers at a time */
                      FLUSH_REMOTE_BLOCK
                      relocate_dirty(pp, youngest);
                      ppn = pp + 1;
                      relocate_dirty(ppn, youngest);
                      FLUSH_REMOTE(tgc, TYPE(TO_PTR(pp), type_pair));
                      pp = ppn + 1;
                    }
                  }
                } else if (s == space_symbol) {
                  /* old symbols cannot overlap segment boundaries
                     since any object that spans multiple
                     segments begins at the start of a segment,
                     and symbols are much smaller (we assume)
                     than the segment size. */
                  pp = (ptr *)TO_VOIDP(build_ptr(seg,0)) +
                    ((pp - (ptr *)TO_VOIDP(build_ptr(seg,0))) /
                     (size_symbol / sizeof(ptr))) *
                    (size_symbol / sizeof(ptr));

                  /* might overshoot card by part of a symbol.  no harm. */
                  while (pp < ppend && (dirty_si->marked_mask || (*pp != forward_marker))) {
                    ptr p = TYPE(TO_PTR(pp), type_symbol);

                    if (!dirty_si->marked_mask || marked(dirty_si, p))
                      youngest = sweep_dirty_symbol(tgc, p, youngest);

                    pp += size_symbol / sizeof(ptr);
                  }
                } else if (s == space_port) {
                  /* old ports cannot overlap segment boundaries
                     since any object that spans multiple
                     segments begins at the start of a segment,
                     and ports are much smaller (we assume)
                     than the segment size. */
                  pp = (ptr *)TO_VOIDP(build_ptr(seg,0)) +
                    ((pp - (ptr *)TO_VOIDP(build_ptr(seg,0))) /
                     (size_port / sizeof(ptr))) *
                    (size_port / sizeof(ptr));

                  /* might overshoot card by part of a port.  no harm. */
                  while (pp < ppend && (dirty_si->marked_mask || (*pp != forward_marker))) {
                    ptr p = TYPE(TO_PTR(pp), type_typed_object);

                    if (!dirty_si->marked_mask || marked(dirty_si, p))
                      youngest = sweep_dirty_port(tgc, p, youngest);

                    pp += size_port / sizeof(ptr);
                  }
                } else if (s == space_impure_record) { /* abandon hope all ye who enter here */
                  ptr p;
                  if (dirty_si->marked_mask) {
                    /* To get to the start of a record, move backward as long as bytes
                       are marked and segment space+generation+marked is the same. */
                    uptr byte = segment_bitmap_byte(TO_PTR(pp));
                    uptr bit = segment_bitmap_bit(TO_PTR(pp));
                    uptr at_seg = seg;
                    seginfo *si = dirty_si;

                    while (si->marked_mask[byte] & (bit >> ptr_alignment))
                      bit >>= ptr_alignment;
                    if (bit == 1) {
                      /* try previous byte(s) */
                      while (1) {
                        if (byte == 0) {
                          seginfo *prev_si = MaybeSegInfo(at_seg-1);
                          if (prev_si
                              && (prev_si->space == si->space)
                              && (prev_si->generation == si->generation)
                              && prev_si->marked_mask
                              /* object can only continue from the previous segment
                                 if that segment is fully marked (including last words) */
                              && (prev_si->marked_mask[segment_bitmap_bytes-1] == record_full_marked_mask)) {
                            /* maybe the object continues from the previous segment, although
                               we don't really know... */
                            at_seg -= 1;
                            si = prev_si;
                            byte = segment_bitmap_bytes-1;
                          } else {
                            /* object does not continue from the previous segment */
                            break;
                          }
                        } else {
                          if (si->marked_mask[byte-1] == record_full_marked_mask) {
                            /* next byte is full, so keep looking */
                            byte--;
                          } else if (si->marked_mask[byte-1] & record_high_marked_bit) {
                            /* next byte continues, but is not full, so we can start
                               there */
                            if (at_seg != seg) {
                              /* in fact, we can start at the beginning of the
                                 next segment, because that segment's
                                 first object cannot start on this segment */
                              at_seg++;
                              byte = 0;
                              si = SegInfo(at_seg);
                            } else {
                              byte--;
                              bit = record_high_marked_bit;
                              /* find bit contiguous with highest bit */
                              while (si->marked_mask[byte] & (bit >> ptr_alignment))
                                bit >>= ptr_alignment;
                            }
                            break;
                          } else {
                            /* next byte is empty, so don't go there */
                            break;
                          }
                        }
                      }
                    }

                    /* `bit` and `byte` refer to a non-0 mark bit that must be
                       the start of an object */
                    p = build_ptr(at_seg, (byte << (log2_ptr_bytes+3)));
                    while (bit > ptr_alignment) {
                      p = (ptr)((uptr)p + byte_alignment);
                      bit >>= ptr_alignment;
                    }
                    p = TYPE(p, type_typed_object);

                    /* now sweep, but watch out for unmarked holes in the dirty region */
                    while ((ptr *)TO_VOIDP(UNTYPE(p, type_typed_object)) < ppend) {
                      seginfo *si = SegInfo(ptr_get_segment(p));
                      if (!marked(si, p)) {
                        /* skip unmarked words */
                        p = (ptr)((uptr)p + byte_alignment);
                      } else {
                        youngest = SWEEP_DIRTY_RECORD(tgc, p, youngest);
                        p = (ptr)((iptr)p +
                            size_record_inst(UNFIX(RECORDDESCSIZE(
                                  RECORDINSTTYPE(p)))));
                      }
                    }
                  } else {
                    uptr j; ptr pnext; seginfo *si;

                    /* synchronize on first record that overlaps the dirty
                       area, then relocate any mutable pointers in that
                       record and those that follow within the dirty area. */

                    /* find first segment of group of like segments */
                    j = seg - 1;
                    while ((si = MaybeSegInfo(j)) != NULL &&
                           si->space == s &&
                           si->generation == from_g &&
                           !si->marked_mask)
                      j -= 1;
                    j += 1;

                    /* now find first record in segment seg */
                    /* we count on following fact: if an object spans two
                       or more segments, then it starts at the beginning
                       of a segment */
                    for (;;) {
                      p = TYPE(build_ptr(j,0),type_typed_object);
                      pnext = (ptr)((iptr)p +
                                    size_record_inst(UNFIX(RECORDDESCSIZE(RECORDINSTTYPE(p)))));
                      if (ptr_get_segment(pnext) >= seg) break;
                      j = ptr_get_segment(pnext) + 1;
                    }

                    /* now find first within dirty area */
                    while ((ptr *)TO_VOIDP(UNTYPE(pnext, type_typed_object)) <= pp) {
                      p = pnext;
                      pnext = (ptr)((iptr)p +
                                    size_record_inst(UNFIX(RECORDDESCSIZE(RECORDINSTTYPE(p)))));
                    }

                    /* now sweep */
                    while ((ptr *)TO_VOIDP(UNTYPE(p, type_typed_object)) < ppend) {
                      /* quit on end of segment */
                      if (FWDMARKER(p) == forward_marker) break;

                      youngest = SWEEP_DIRTY_RECORD(tgc, p, youngest);
                      p = (ptr)((iptr)p +
                          size_record_inst(UNFIX(RECORDDESCSIZE(
                                RECORDINSTTYPE(p)))));
                    }
                  }
                } else if (s == space_weakpair) {
                  while (pp < ppend && (dirty_si->marked_mask || (*pp != forward_marker))) {
                    /* skip car field and handle cdr field */
                    if (!dirty_si->marked_mask || marked(dirty_si, TO_PTR(pp))) {
                      FLUSH_REMOTE_BLOCK
                      ptr *ppn = pp + 1;
                      /* a region-local collection keeps the referent of a
                         weak car that comes from outside its segments, so
                         it handles the car field too (see
                         `REGION_GC_KEEPS_WEAK`); the resweep then finds
                         the car marked or forwarded */
                      if (REGION_GC_KEEPS_WEAK(tgc, pp)) relocate_dirty(pp, youngest);
                      relocate_dirty(ppn, youngest);
                      FLUSH_REMOTE(tgc, TYPE(TO_PTR(pp), type_pair));
                      pp = ppn + 1;
                    } else {
                      pp += 2;
                    }
                  }
                } else if (s == space_ephemeron) {
                  while (pp < ppend && (dirty_si->marked_mask || (*pp != forward_marker))) {
                    ptr p = TYPE(TO_PTR(pp), type_pair);
                    if (!dirty_si->marked_mask || marked(dirty_si, p))
                      youngest = check_dirty_ephemeron(tgc, p, youngest);
                    pp += size_ephemeron / sizeof(ptr);
                  }
                } else if (s == space_reference_array) {
                  /* the same as space_impure and others above, but for object references */
                  if (dirty_si->marked_mask) {
                    while (pp < ppend) {
                      /* handle two pointers at a time */
                      if (marked(dirty_si, TO_PTR(pp))) {
                        FLUSH_REMOTE_BLOCK
                        relocate_reference_dirty(pp, youngest);
                        ppn = pp + 1;
                        relocate_reference_dirty(ppn, youngest);
                        FLUSH_REMOTE(tgc, TYPE(TO_PTR(pp), type_pair)); /* can treat as a pair for resweep */
                        pp = ppn + 1;
                      } else {
                        pp += 2;
                      }
                    }
                  } else {
                    while (pp < ppend && *pp != forward_marker) {
                      /* handle two pointers at a time */
                      FLUSH_REMOTE_BLOCK
                      relocate_reference_dirty(pp, youngest);
                      ppn = pp + 1;
                      relocate_reference_dirty(ppn, youngest);
                      FLUSH_REMOTE(tgc, TYPE(TO_PTR(pp), type_pair));
                      pp = ppn + 1;
                    }
                  }
                } else {
                  S_error_abort("sweep_dirty(gc): unexpected space");
                }

                if (s == space_weakpair) {
                  local_weaksegments_to_resweep->youngest[d] = youngest;
                } else {
                  dirty_si->dirty_bytes[d] = youngest < from_g ? youngest : 0xff;
                }
                if (youngest < min_youngest) min_youngest = youngest;
              } else {
                if (dirty_si->dirty_bytes[d] < min_youngest) min_youngest = dirty_si->dirty_bytes[d];
              }
              d += 1;
            }
          }
        }
        if (s != space_weakpair) {
          record_dirty_segment(from_g, min_youngest, dirty_si);
        }
      }
    }
  }

  add_weaksegments_to_resweep(local_weaksegments_to_resweep, last_local_weaksegments_to_resweep);

  POP_BACKREFERENCE()

  return num_swept_bytes;
}

#ifndef ENABLE_PARALLEL
static void sweep_dirty(thread_gc *tgc) {
  (void)sweep_dirty_segments(tgc, S_G.dirty_segments);
}
#endif

static void resweep_dirty_weak_pairs(thread_gc *tgc) {
  weakseginfo *ls;
  ptr *pp, *ppend, p;
  IGEN from_g, min_youngest, youngest;
  uptr d;

  /* Make sure terminator is in place for allocation areas relevant to this thread */
  for (from_g = MIN_TG; from_g <= static_generation; from_g++) {
    ptr old;
    old = tgc->next_loc[from_g][space_weakpair];
    if (old != (ptr)0)
      *(ptr*)TO_VOIDP(old) = forward_marker;
    { /* and parked areas (see `S_switch_cursor_region`) */
      U32 i = 0;
      ptr base, next;
      while (S_parked_area(tgc, from_g, space_weakpair, &i, &base, &next))
        *(ptr*)TO_VOIDP(next) = forward_marker;
    }
  }

  for (ls = weaksegments_to_resweep; ls != NULL; ls = ls->next) {
    seginfo *dirty_si = ls->si;
    from_g = dirty_si->generation;
    ppend = TO_VOIDP(build_ptr(dirty_si->number, 0));
    min_youngest = 0xff;
    d = 0;
    while (d < cards_per_segment) {
      uptr dend = d + sizeof(iptr);
      iptr *dp = (iptr *)(dirty_si->dirty_bytes + d);
      /* check sizeof(iptr) bytes at a time for 0xff */
      if (*dp == -1) {
        d = dend;
        ppend += bytes_per_card;
      } else {
        while (d < dend) {
          pp = ppend;
          ppend += bytes_per_card / sizeof(ptr);
          if (dirty_si->dirty_bytes[d] <= MAX_CG) {
            youngest = ls->youngest[d];
            while (pp < ppend) {
              if (!dirty_si->marked_mask && *pp == forward_marker)
                break;
              if (!dirty_si->marked_mask || marked(dirty_si, TO_PTR(pp))) {
                p = *pp;
                seginfo *si;

                /* handle car field */
                if (!FIXMEDIATE(p) && (si = MaybeSegInfo(ptr_get_segment(p))) != NULL) {
                  if (si->old_space) {
                    if (new_marked(si, p)) {
                      /* the minimum, not an assignment: the cdr of this
                         pair or of another pair of the same card has
                         already contributed to `youngest` (see
                         `ls->youngest` in `sweep_dirty_segments`), and a
                         marked car cannot stand for a card that refers
                         to something younger. A region-local collection
                         marks the region's older objects, so a weak car
                         into the region reaches this branch instead of
                         the one below, and an assignment here left the
                         card of a weak pair whose value is a fresh
                         object of generation 1 marked clean; the next
                         collection of generation 1 then did not update
                         the cdr. */
                      IGEN newpg = TARGET_GENERATION(si);
                      if (newpg < youngest) youngest = newpg;
                    } else if (FORWARDEDP(p, si)) {
                      IGEN newpg;
                      *pp = GET_FWDADDRESS(p);
                      newpg = TARGET_GENERATION(si);
                      if (newpg < youngest) youngest = newpg;
                    } else {
                      /* This slot is in a segment that the collection
                         does not collect (see the `old_space` test in
                         `sweep_dirty_segments`), so property 2 of
                         `REGION_GC_KEEPS_WEAK` applies to it, and
                         `sweep_dirty_segments` has marked the referent
                         of such a slot already, which the branch above
                         then finds. Reaching this line with such a slot
                         means the collector has lost that marking. */
                      if (REGION_GC_KEEPS_WEAK(tgc, pp))
                        S_error_abort("gc: region-local collection clears a weak reference to an object that it marks");
                      *pp = Sbwp_object;
                    }
                  } else {
                    IGEN pg = si->generation;
                    if (pg < youngest) youngest = pg;
                  }
                  /* a weak car into a region stays remembered */
                  if (*pp != Sbwp_object) remset_record_slot(tgc, pp);
                }
              }

              /* skip cdr field */
              pp += 2;
            }

            dirty_si->dirty_bytes[d] = youngest < from_g ? youngest : 0xff;
            if (youngest < min_youngest) min_youngest = youngest;
          } else {
            if (dirty_si->dirty_bytes[d] < min_youngest) min_youngest = dirty_si->dirty_bytes[d];
          }
          d += 1;
        }
      }
    }
    record_dirty_segment(from_g, min_youngest, dirty_si);
  }
}

static void add_pending_guardian(ptr gdn, ptr tconc)
{
  seginfo *si = SegInfo(ptr_get_segment(tconc));
  INITGUARDIANNEXT(gdn) = si->trigger_guardians;
  si->trigger_guardians = gdn;
  si->has_triggers = 1;
}

static void add_trigger_guardians_to_recheck(ptr ls)
{
  ptr last = ls, next;

  GC_MUTEX_ACQUIRE();

  next = GUARDIANNEXT(ls);
  while (next != 0) {
    last = next;
    next = GUARDIANNEXT(next);
  }
  INITGUARDIANNEXT(last) = recheck_guardians_ls;
  recheck_guardians_ls = ls;

  GC_MUTEX_RELEASE();
}

static void ephemeron_remove(ptr pe) {
  ptr next = EPHEMERONNEXT(pe);
  *((ptr *)TO_VOIDP(EPHEMERONPREVREF(pe))) = next;
  if (next)
    EPHEMERONPREVREF(next) = EPHEMERONPREVREF(pe);
  EPHEMERONPREVREF(pe) = 0;
  EPHEMERONNEXT(pe) = 0;
}

static void ephemeron_add(ptr *first, ptr pe) {
  ptr last_pe = pe, next_pe = EPHEMERONNEXT(pe), next;
  while (next_pe != 0) {
    last_pe = next_pe;
    next_pe = EPHEMERONNEXT(next_pe);
  }
  next = *first;
  *first = pe;
  EPHEMERONPREVREF(pe) = TO_PTR(first);
  EPHEMERONNEXT(last_pe) = next;
  if (next)
    EPHEMERONPREVREF(next) = TO_PTR(&EPHEMERONNEXT(last_pe));
}

static void add_ephemeron_to_pending(thread_gc *tgc, ptr pe) {
  /* We could call check_ephemeron directly here, but the indirection
     through `PENDINGEPHEMERONS` can dramatically decrease the number
     of times that we have to trigger re-checking, especially since
     check_pending_pehemerons() is run only after all other sweep
     opportunities are exhausted. */
  if (EPHEMERONPREVREF(pe)) ephemeron_remove(pe);
  ephemeron_add(&tgc->pending_ephemerons, pe);
}

static void add_trigger_ephemerons_to_pending(thread_gc *tgc, ptr pe) {
  ephemeron_add(&tgc->pending_ephemerons, pe);
}

static void check_ephemeron(thread_gc *tgc, ptr pe) {
  FLUSH_REMOTE_BLOCK
  ptr p;
  seginfo *si;
  IGEN from_g;
  PUSH_BACKREFERENCE(pe);

  EPHEMERONNEXT(pe) = 0;
  EPHEMERONPREVREF(pe) = 0;
  
  from_g = GENERATION(pe);
  {
    seginfo *pe_si = SegInfo(ptr_get_segment(pe));
    SET_SWEEP_REGION(SWEEP_REGION_OF(pe_si->region, pe_si->space, pe_si->generation));
  }
  
  p = Scar(pe);
  if (!FIXMEDIATE(p) && (si = MaybeSegInfo(ptr_get_segment(p))) != NULL && si->old_space) {
    if (SEGMENT_IS_LOCAL(si, p)) {
      if (new_marked(si, p)) {
#ifndef NO_DIRTY_NEWSPACE_POINTERS
        IGEN tg = TARGET_GENERATION(si);
        if (tg < from_g) S_record_new_dirty_card(tgc, &INITCAR(pe), tg);
#endif
        remset_record_slot(tgc, &INITCAR(pe));
        relocate_impure(&INITCDR(pe), from_g);
      } else if (FORWARDEDP(p, si)) {
#ifndef NO_DIRTY_NEWSPACE_POINTERS
        IGEN tg = TARGET_GENERATION(si);
        if (tg < from_g) S_record_new_dirty_card(tgc, &INITCAR(pe), tg);
#endif
        INITCAR(pe) = GET_FWDADDRESS(p);
        remset_record_slot(tgc, &INITCAR(pe));
        relocate_impure(&INITCDR(pe), from_g);
      } else {
        /* Not reached, so far; install as trigger */
        ephemeron_add(&si->trigger_ephemerons, pe);
        si->has_triggers = 1;
      }
    } else {
      RECORD_REMOTE(si);
    }
  } else {
    remset_record_slot(tgc, &INITCAR(pe));
    relocate_impure(&INITCDR(pe), from_g);
  }

  FLUSH_REMOTE(tgc, pe);

  POP_BACKREFERENCE();
}

static void check_pending_ephemerons(thread_gc *tgc) {
  ptr pe, next_pe;

  pe = tgc->pending_ephemerons;
  tgc->pending_ephemerons = 0;

  while (pe != 0) {
    next_pe = EPHEMERONNEXT(pe);
    check_ephemeron(tgc, pe);
    pe = next_pe;
  }

  
}

/* Like check_ephemeron(), but for a dirty, old-generation
   ephemeron (that was not yet added to the pending list), so we can
   be less pessimistic than setting `youngest` to the target
   generation: */
static IGEN check_dirty_ephemeron(thread_gc *tgc, ptr pe, IGEN youngest) {
  FLUSH_REMOTE_BLOCK
  ptr p;
  seginfo *si;
  IGEN pg;
  PUSH_BACKREFERENCE(pe);
 
  p = Scar(pe);
  if (!FIXMEDIATE(p) && (si = MaybeSegInfo(ptr_get_segment(p))) != NULL) {
    if (si->old_space) {
      if (SEGMENT_IS_LOCAL(si, p)) {
        if (new_marked(si, p)) {
          remset_record_slot(tgc, &INITCAR(pe));
          relocate_dirty(&INITCDR(pe), youngest);
        } else if (FORWARDEDP(p, si)) {
          INITCAR(pe) = GET_FWDADDRESS(p);
          remset_record_slot(tgc, &INITCAR(pe));
          relocate_dirty(&INITCDR(pe), youngest);
        } else if (REGION_GC_KEEPS_WEAK(tgc, &INITCAR(pe))) {
          /* a region-local collection keeps the key of an ephemeron
             that comes from outside its segments, as it keeps a weak
             car (see `REGION_GC_KEEPS_WEAK`) */
          relocate_dirty(&INITCAR(pe), youngest);
          remset_record_slot(tgc, &INITCAR(pe));
          relocate_dirty(&INITCDR(pe), youngest);
        } else {
          /* Not reached, so far; add to pending list */
          add_ephemeron_to_pending(tgc, pe);

          /* Make the consistent (but pessimistic w.r.t. to wrong-way
             pointers) assumption that the key will stay live and move
             to the target generation. That assumption covers the value
             part, too, since it can't end up younger than the target
             generation. */
          if (youngest != MIN_TG && (pg = TARGET_GENERATION(si)) < youngest)
            youngest = pg;
        }
      } else {
        RECORD_REMOTE(si);
        FLUSH_REMOTE(tgc, pe);
        return youngest;
      }
    } else {
      if (youngest != MIN_TG && (pg = si->generation) < youngest)
        youngest = pg;
      remset_record_slot(tgc, &INITCAR(pe));
      relocate_dirty(&INITCDR(pe), youngest);
    }
  } else {
    /* Non-collectable key means that the value determines
       `youngest`: */
    relocate_dirty(&INITCDR(pe), youngest);
  }

  FLUSH_REMOTE(tgc, pe);

  POP_BACKREFERENCE()

  return youngest;
}

static void finish_pending_ephemerons(thread_gc *tgc, seginfo *si) {
  /* Any ephemeron still in a trigger list is an ephemeron
     whose key was not reached. */
  if (tgc->pending_ephemerons != 0)
    S_error_abort("clear_trigger_ephemerons(gc): non-empty pending list");

  for (; si != NULL; si = si->next) {
    if (si->trigger_ephemerons) {
      ptr pe, next_pe;
      for (pe = si->trigger_ephemerons; pe != 0; pe = next_pe) {
        /* An ephemeron reaches a trigger list only from
           `check_ephemeron`, which this collection runs on an
           ephemeron that it collects, or from `check_dirty_ephemeron`,
           which keeps the key of an ephemeron that this collection
           does not collect when that key is one it marks (see
           `REGION_GC_KEEPS_WEAK`). So a region-local collection clears
           only the key of an ephemeron that it collects itself, which
           property 2 of `REGION_GC_KEEPS_WEAK` excludes and which is
           what a collection of generation 0 does. Nothing here can
           tell the two apart: the ephemeron of generation 0 is already
           a copy, and a copy is no more in old space than an
           ephemeron that this collection never collected. */
        INITCAR(pe) = Sbwp_object;
        INITCDR(pe) = Sbwp_object;
        next_pe = EPHEMERONNEXT(pe);
        EPHEMERONPREVREF(pe) = 0;
        EPHEMERONNEXT(pe) = 0;
      }
      si->trigger_ephemerons = 0;
    }
  }
}

#ifdef ENABLE_OBJECT_COUNTS
/* Whether marking `p` in place before its own turn as a counting root
   set its size aside in `count_root_bytes`, which is when its kind of
   object is marked with the `counting-root` flag in "mkgc.ss" */
static int counting_root_mark_sets_aside(ptr p, seginfo *si) {
  if (TYPEP(p, mask_pair, type_pair))
    return si->space != space_ephemeron;
  else if (TYPEP(p, mask_closure, type_closure))
    return 1;
  else if (TYPEP(p, mask_typed_object, type_typed_object)) {
    ptr tf = TYPEFIELD(p);
    return (TYPEP(tf, mask_record, type_record)
            || TYPEP(tf, mask_vector, type_vector)
            || TYPEP(tf, mask_any_stencil_vector, type_any_stencil_vector)
            || TYPEP(tf, mask_box, type_box)
            || TYPEP(tf, mask_thread, type_thread));
  } else
    return 0;
}

static uptr total_size_so_far() {
  IGEN g;
  int i;
  uptr total = 0;

  for (g = 0; g <= static_generation; g += 1) {
    for (i = 0; i < countof_types; i += 1) {
      uptr bytes;
      bytes = S_G.bytesof[g][i];
      if (bytes == 0) bytes = S_G.countof[g][i] * S_G.countof_size[i];
      total += bytes;
    }
  }

  return total - count_root_bytes;
}
#endif

static uptr target_generation_space_so_far(thread_gc *tgc) {
  IGEN g;
  ISPC s;
  uptr sz = 0;

  for (g = MIN_TG; g <= MAX_TG; g++) {
    sz += S_G.bytesof[g][countof_phantom];
    
    for (s = 0; s <= max_real_space; s++) {
      sz += S_G.bytes_of_space[g][s];
      if (tgc->next_loc[g][s] != FIX(0))
        sz += (uptr)tgc->next_loc[g][s] - (uptr)tgc->base_loc[g][s];
    }
    sz += S_parked_cursor_bytes(tgc, g);
  }

  return sz;
}

void copy_and_clear_list_bits(thread_gc *tgc, seginfo *oldspacesegments) {
  seginfo *si;
  int i;

  /* Update bits that are used by `list-assuming-immutable?`. */

  for (si = oldspacesegments; si != NULL; si = si->next) {
    if (si->list_bits) {
      if ((si->generation == 1) && !si->marked_mask) {
        /* drop (former) generation-0 bits, because probably the relevant pairs
           were short-lived, and it's ok to recompute them if needed */
      } else {
        if (si->marked_mask) {
          /* Besides marking or copying `si->list_bits`, clear bits
             where there's no corresponding mark bit, so we don't try to
             check forwarding in a future GC */
          seginfo *bits_si = SegInfo(ptr_get_segment(TO_PTR(si->list_bits)));
        
          if (bits_si->old_space) {
            if (bits_si->use_marks) {
              if (!bits_si->marked_mask)
                init_mask(tgc, bits_si->marked_mask, bits_si->generation, 0);
              bits_si->marked_mask[segment_bitmap_byte(TO_PTR(si->list_bits))] |= segment_bitmap_bit(TO_PTR(si->list_bits));
            } else {
              octet *copied_bits;
              find_gc_room_voidp(tgc, space_data, bits_si->generation, ptr_align(segment_bitmap_bytes), copied_bits);
              memcpy_aligned(copied_bits, si->list_bits, segment_bitmap_bytes);
              si->list_bits = copied_bits;
              S_G.bitmask_overhead[bits_si->generation] += ptr_align(segment_bitmap_bytes);
            }
          }

          for (i = 0; i < segment_bitmap_bytes; i++) {
            int m = si->marked_mask[i];
            si->list_bits[i] &= mask_bits_to_list_bits_mask(m);
          }
        }

        if (si->use_marks) {
          /* No forwarding possible from this segment */
        } else {
          /* For forwarded pointers, copy over list bits */
          for (i = 0; i < segment_bitmap_bytes; i++) {
            if (si->list_bits[i]) {
              int bitpos;
              for (bitpos = 0; bitpos < 8; bitpos += ptr_alignment) {
                int bits = si->list_bits[i] & (list_bits_mask << bitpos);
                if (bits != 0) {
                  ptr p = build_ptr(si->number, ((i << (log2_ptr_bytes+3)) + (bitpos << log2_ptr_bytes)));
                  if (FWDMARKER(p) == forward_marker) {
                    ptr new_p = FWDADDRESS(p);
                    seginfo *new_si = SegInfo(ptr_get_segment(new_p));
                    if (!new_si->list_bits)
                      init_mask(tgc, new_si->list_bits, new_si->generation, 0);
                    bits >>= bitpos;
                    new_si->list_bits[segment_bitmap_byte(new_p)] |= segment_bitmap_bits(new_p, bits);
                  }
                }
              }
            }
          }
        }
      }
    }
  }
}

/* **************************************** */

#ifdef ENABLE_PARALLEL

static int sweep_mutex_initialized = 0;
static s_thread_mutex_t sweep_mutex;
static s_thread_cond_t sweep_cond;

static int num_running_sweepers;

static IBOOL sweeper_started(int i, IBOOL start_new);
static void run_sweeper(gc_sweeper *sweeper);

static void assign_sweeper(int n, thread_gc *t_tgc) {
  if (sweepers[n].last_tgc == NULL) {
    sweepers[n].first_tgc = t_tgc;
    sweepers[n].last_tgc = t_tgc;
  } else {
    sweepers[n].last_tgc->next = t_tgc;
    sweepers[n].last_tgc = t_tgc;
  }
  t_tgc->next = NULL;
  t_tgc->sweeper = n;
}

#if defined(ENABLE_OBJECT_COUNTS)
# define MAX_SWEEPERS 0
#else
# define MAX_SWEEPERS maximum_parallel_collect_threads
#endif

static void setup_sweepers(thread_gc *tgc) {
  int i, n, next = 0;
  ptr ls;

  assign_sweeper(main_sweeper_index, tgc);

  /* assign a tc for each sweeper to run in parallel */
  for (n = 0, i = 0; (n < MAX_SWEEPERS) && (i < S_collect_waiting_threads); i++) {
    if ((i < MAX_SWEEPERS) && (S_collect_waiting_tcs[i] != (ptr)0)) {
      if (sweeper_started(n, 1)) {
        assign_sweeper(n, THREAD_GC(S_collect_waiting_tcs[i]));
        n++;
      } else
        break;
    }
  }

  next = n;

  /* map remaining threads to existing sweepers */
  for (ls = S_threads; ls != Snil; ls = Scdr(ls)) {
    thread_gc *t_tgc = THREAD_GC(THREADTC(Scar(ls)));
    t_tgc->during_alloc += 1;
    if ((t_tgc != tgc) && (t_tgc->sweeper == main_sweeper_index)) {
      if ((n < MAX_SWEEPERS) && sweeper_started(n, 0)) {
        assign_sweeper(n, t_tgc);
        n++;
        next = n;
      } else {
        if (next == n)
          next = main_sweeper_index;

        assign_sweeper(next, t_tgc);

        if (next == main_sweeper_index)
          next = 0;
        else
          next++;
      }
    }
  }

  num_sweepers = n;

  for (i = 0; i <= num_sweepers; i++) {
    int idx = ((i == num_sweepers) ? main_sweeper_index : i);
    sweepers[idx].num_swept_bytes = 0;
    ADJUST_COUNTER(sweepers[idx].remotes_sent = 0);
    ADJUST_COUNTER(sweepers[idx].remotes_received = 0);
  }
}

static s_thread_rv_t start_sweeper(void *_sweeper) {
  gc_sweeper *sweeper = _sweeper;

#if !defined(WRITE_XOR_EXECUTE_CODE)
  S_thread_start_code_write((ptr)0, static_generation, 0, NULL, 0); /* never ended */
#endif

  (void)s_thread_mutex_lock(&sweep_mutex);
  while (1) {
    while (sweeper->status != SWEEPER_SWEEPING) {
      s_thread_cond_wait(&sweep_cond, &sweep_mutex);
    }
    (void)s_thread_mutex_unlock(&sweep_mutex);

    run_sweeper(sweeper);

    (void)s_thread_mutex_lock(&sweep_mutex);

    s_thread_cond_signal(&sweeper->done_cond);
    sweeper->status = SWEEPER_READY;
  }

  s_thread_return;
}

static IBOOL sweeper_started(int i, IBOOL start_new) {
  if (!sweep_mutex_initialized) {
    s_thread_mutex_init(&sweep_mutex);
    s_thread_cond_init(&sweep_cond);
    s_thread_cond_init(&sweepers[main_sweeper_index].work_cond);
    sweep_mutex_initialized = 1;
  }

  if (sweepers[i].status == SWEEPER_NONE) {
    int status;

    if (!start_new)
      return 0;

    sweepers[i].status = SWEEPER_READY;
    s_thread_cond_init(&sweepers[i].done_cond);
    s_thread_cond_init(&sweepers[i].work_cond);
    
    if ((status = s_thread_create(start_sweeper, &sweepers[i])) != 0) {
      /* eror creating a thread; just go with as many as we have */
      sweepers[i].status = SWEEPER_NONE;
      s_thread_cond_destroy(&sweepers[i].done_cond);
      return 0;
    }
  }

  return 1;
}

static void run_sweepers(void) {
  int i;

  in_parallel_sweepers = 1;

  /* start other sweepers */
  (void)s_thread_mutex_lock(&sweep_mutex);
  for (i = 0; i < num_sweepers + 1; i++) {
    int idx = ((i == num_sweepers) ? main_sweeper_index : i);
    sweepers[idx].status = SWEEPER_SWEEPING;
    num_running_sweepers++;
  }
  s_thread_cond_broadcast(&sweep_cond);
  (void)s_thread_mutex_unlock(&sweep_mutex);
  
  /* sweep in the main thread */
  run_sweeper(&sweepers[main_sweeper_index]);
  
  /* wait for other sweepers and clean up each tgc */
  (void)s_thread_mutex_lock(&sweep_mutex);
  for (i = 0; i < num_sweepers; i++) {
    while (sweepers[i].status != SWEEPER_READY)
      s_thread_cond_wait(&sweepers[i].done_cond, &sweep_mutex);
  }
  (void)s_thread_mutex_unlock(&sweep_mutex);

  in_parallel_sweepers = 0;
}

static void teardown_sweepers(void) {
  thread_gc *t_tgc;
  int i;

  REPORT_TIME(fprintf(stderr, "------\n"));
  for (i = 0; i <= num_sweepers; i++) {
    int idx = ((i == num_sweepers) ? main_sweeper_index : i);

    for (t_tgc = sweepers[idx].first_tgc; t_tgc != NULL; t_tgc = t_tgc->next) {
      IGEN g;
      S_G.bitmask_overhead[0] += t_tgc->bitmask_overhead[0];
      t_tgc->bitmask_overhead[0] = 0;
      for (g = MIN_TG; g <= MAX_TG; g++) {
        S_G.bitmask_overhead[g] += t_tgc->bitmask_overhead[g];
        t_tgc->bitmask_overhead[g] = 0; /* needed to avoid double add for main_sweeper_index */
      }
      S_flush_instruction_cache(t_tgc->tc);
      t_tgc->sweeper = main_sweeper_index;
      t_tgc->queued_fire = 0;
      t_tgc->during_alloc -= 1;
    }
    
    REPORT_TIME(fprintf(stderr, "%d swpr  +%ld ms  %ld ms  %ld bytes  %d sent %d received\n",
                        MAX_CG, sweepers[idx].step, sweepers[idx].sweep_accum, sweepers[idx].num_swept_bytes,
                        sweepers[idx].remotes_sent,
                        sweepers[idx].remotes_received));

    sweepers[idx].first_tgc = sweepers[idx].last_tgc = NULL;
  }
}

static void run_sweeper(gc_sweeper *sweeper) {
  iptr num_swept_bytes = 0;
  thread_gc *tgc;

  GET_CPU_TIME(start);

  for (tgc = sweeper->first_tgc; tgc != NULL; tgc = tgc->next) {
    num_swept_bytes += sweep_dirty_segments(tgc, tgc->dirty_segments);
    num_swept_bytes += sweep_generation_pass(tgc);
  }
  
  (void)s_thread_mutex_lock(&sweep_mutex);
  --num_running_sweepers;
  while (1) {
    IBOOL any_ranges = 0;
    for (tgc = sweeper->first_tgc; tgc != NULL; tgc = tgc->next) {
      if (tgc->receive_remote_sweep_stack != tgc->receive_remote_sweep_stack_start) {
        any_ranges = 1;
        break;
      }
    }

    if ((num_running_sweepers == 0) && !any_ranges) {
      /* everyone is done */
      int i, they = main_sweeper_index;
      for (i = -1; i < num_sweepers; i++) {
        s_thread_cond_signal(&sweepers[they].work_cond);
        they = i + 1;
      }
      (void)s_thread_mutex_unlock(&sweep_mutex);
      break;
    } else {
      /* wait for work */
      if (any_ranges) {
        /* some work appeared since we last checked */
        num_running_sweepers++;
      } else {
        sweeper->status = SWEEPER_WAITING_FOR_WORK;
        s_thread_cond_wait(&sweeper->work_cond, &sweep_mutex);
      }
      if (sweeper->status != SWEEPER_WAITING_FOR_WORK) {
        /* got work; num_running_sweepers was incremented, too */
        (void)s_thread_mutex_unlock(&sweep_mutex);

        for (tgc = sweeper->first_tgc; tgc != NULL; tgc = tgc->next) {
          num_swept_bytes += sweep_generation_pass(tgc);
        }
 
        (void)s_thread_mutex_lock(&sweep_mutex);
        --num_running_sweepers;
      } else if (num_running_sweepers == 0) {
        /* other sweeper noticed that everyone is done */
        (void)s_thread_mutex_unlock(&sweep_mutex);
        break;
      } else {
        /* not clear why we were awoken, so just go around again */
      }
    }
  }

  ACCUM_CPU_TIME(sweeper->sweep_accum, step, start);
  ADJUST_COUNTER(sweeper->step = step);

  sweeper->num_swept_bytes += num_swept_bytes;
}

static void send_and_receive_remote_sweeps(thread_gc *tgc) {
  (void)s_thread_mutex_lock(&sweep_mutex);

  /* Send objects to remote sweepers */
  while (tgc->send_remote_sweep_stack > tgc->send_remote_sweep_stack_start) {
    thread_gc *r_tgc;    
    ptr p;

    tgc->send_remote_sweep_stack = (ptr)((uptr)tgc->send_remote_sweep_stack - (2 * ptr_bytes));
    p = ((ptr *)TO_VOIDP(tgc->send_remote_sweep_stack))[0];
    r_tgc = TO_VOIDP(((ptr *)TO_VOIDP(tgc->send_remote_sweep_stack))[1]);

    if (r_tgc->receive_remote_sweep_stack == r_tgc->receive_remote_sweep_stack_limit)
      enlarge_stack(tgc,
                    &r_tgc->receive_remote_sweep_stack,
                    &r_tgc->receive_remote_sweep_stack_start,
                    &r_tgc->receive_remote_sweep_stack_limit,
                    ptr_bytes);
    
    *(ptr *)TO_VOIDP(r_tgc->receive_remote_sweep_stack) = p;
    r_tgc->receive_remote_sweep_stack = (ptr)((uptr)r_tgc->receive_remote_sweep_stack + ptr_bytes);

    if (sweepers[r_tgc->sweeper].status == SWEEPER_WAITING_FOR_WORK) {
      num_running_sweepers++;
      sweepers[r_tgc->sweeper].status = SWEEPER_SWEEPING;
      s_thread_cond_signal(&sweepers[r_tgc->sweeper].work_cond);
    }

    ADJUST_COUNTER(sweepers[tgc->sweeper].remotes_sent++);
  }

  /* Received objects from remote sweepers, moving to sweep stack: */
  if (tgc->receive_remote_sweep_stack != tgc->receive_remote_sweep_stack_start) {
    iptr len = (uptr)tgc->receive_remote_sweep_stack - (uptr)tgc->receive_remote_sweep_stack_start;
    
    tgc->sweep_change = SWEEP_CHANGE_PROGRESS;

    if (((uptr)tgc->sweep_stack + len) > (uptr)tgc->sweep_stack_limit)
      enlarge_stack(tgc, &tgc->sweep_stack, &tgc->sweep_stack_start, &tgc->sweep_stack_limit, len);

    memcpy(TO_VOIDP(tgc->sweep_stack), TO_VOIDP(tgc->receive_remote_sweep_stack_start), len);
    tgc->sweep_stack = (ptr)((uptr)tgc->sweep_stack + len);
    if ((uptr)tgc->sweep_stack > (uptr)tgc->sweep_stack_limit)
      abort();
    tgc->receive_remote_sweep_stack = tgc->receive_remote_sweep_stack_start;

    ADJUST_COUNTER(sweepers[tgc->sweeper].remotes_received += (len / ptr_bytes));
  }

  (void)s_thread_mutex_unlock(&sweep_mutex);
}

#endif

/* **************************************** */

#ifdef ENABLE_MEASURE

static void init_measure(thread_gc *tgc, IGEN min_gen, IGEN max_gen) {
  uptr init_stack_len = 1024;

  min_measure_generation = min_gen;
  max_measure_generation = max_gen;
  
  find_gc_room_voidp(tgc, space_data, 0, ptr_align(init_stack_len), measure_stack_start);
  S_G.bitmask_overhead[0] += ptr_align(init_stack_len);
  measure_stack = TO_VOIDP(measure_stack_start);
  measure_stack_limit = TO_VOIDP((uptr)TO_PTR(measure_stack_start) + init_stack_len);

  measured_seginfos = Snil;

  measure_all_enabled = 1;
}

static void finish_measure() {
  ptr ls;

  for (ls = measured_seginfos; ls != Snil; ls = Scdr(ls)) {
    ptr pe, next_pe;
    seginfo *si = TO_VOIDP(Scar(ls));
    si->measured_mask = NULL;
    for (pe = si->trigger_ephemerons; pe != 0; pe = next_pe) {
      next_pe = EPHEMERONNEXT(pe);
      EPHEMERONPREVREF(pe) = 0;
      EPHEMERONNEXT(pe) = 0;
    }
    si->trigger_ephemerons = 0;
  }

  measure_all_enabled = 0;
}

static void init_counting_mask(thread_gc *tgc, seginfo *si) {
  init_mask(tgc, si->counting_mask, 0, 0);
}

static void init_measure_mask(thread_gc *tgc, seginfo *si) {
  init_mask(tgc, si->measured_mask, 0, 0);
  measured_seginfos = S_cons_in(tgc->tc, space_new, 0, TO_PTR(si), measured_seginfos);
}

#define measure_unreached(si, p) \
  (!si->measured_mask \
   || !(si->measured_mask[segment_bitmap_byte(p)] & segment_bitmap_bit(p)))

#define measure_mask_is_set(mm, si, p) \
  (mm[segment_bitmap_byte(p)] & segment_bitmap_bit(p))
#define measure_mask_set(mm, si, p) \
  do { mm[segment_bitmap_byte(p)] |= segment_bitmap_bit(p); } while (0)
#define measure_mask_unset(mm, si, p) \
  do { mm[segment_bitmap_byte(p)] -= segment_bitmap_bit(p); } while (0)

static void push_measure(thread_gc *tgc, ptr p)
{
  seginfo *si = MaybeSegInfo(ptr_get_segment(p));

  if (!si)
    return;

  if (si->old_space) {
    /* We must be in a GC--measure fusion, so switch back to GC */
    FLUSH_REMOTE_BLOCK
    BLOCK_SET_THREAD(si->creator);
    relocate_pure_help_help(&p, p, si);
    ASSERT_EMPTY_FLUSH_REMOTE();
    return;
  }

#ifdef ENABLE_OBJECT_COUNTS
  if (is_counting_root(si, p)) {
    /* a counting root whose turn has not come: it is measured (and
       swept) when its own turn comes, so that it is charged to its own
       accounting domain instead of an earlier root's */
    return;
  }
#endif

  if (si->generation > max_measure_generation)
    return;
  else if (si->generation < min_measure_generation) {
    /* this only happens in fusion mode, too; si must be a new segment */
    return;
  } else {
    uptr byte = segment_bitmap_byte(p);
    uptr bit = segment_bitmap_bit(p);

    if (!si->measured_mask)
      init_measure_mask(tgc, si);
    else if (si->measured_mask[byte] & bit)
      return;

    si->measured_mask[byte] |= bit;
  }

  if (si->trigger_ephemerons) {
    add_trigger_ephemerons_to_pending_measure(si->trigger_ephemerons);
    si->trigger_ephemerons = 0;
  }

  if (measure_stack == measure_stack_limit) {
    uptr sz = ptr_bytes * (measure_stack_limit - measure_stack_start);
    uptr new_sz = 2*sz;
    ptr *new_measure_stack;
    find_gc_room_voidp(tgc, space_data, 0, ptr_align(new_sz), new_measure_stack);
    S_G.bitmask_overhead[0] += ptr_align(new_sz);
    memcpy(new_measure_stack, measure_stack_start, sz);
    measure_stack_start = new_measure_stack;
    measure_stack_limit = TO_VOIDP((uptr)TO_PTR(new_measure_stack) + new_sz);
    measure_stack = TO_VOIDP((uptr)TO_PTR(new_measure_stack) + sz);
  }
  
  *(measure_stack++) = p;
}

static void measure_add_stack_size(ptr stack, uptr size) {
  seginfo *si = SegInfo(ptr_get_segment(stack));
  if (!(si->old_space)
      && (si->generation <= max_measure_generation)
      && (si->generation >= min_measure_generation))
    measure_total += size;
}

static void add_ephemeron_to_pending_measure(thread_gc *tgc, ptr pe) {
  /* If we're in hybrid mode and the key in `pe` is in the
     old space, then we need to use the regular pending list
     instead of the measure-specific one */
  seginfo *si;
  ptr p = Scar(pe);

  if (!FIXMEDIATE(p) && (si = MaybeSegInfo(ptr_get_segment(p))) != NULL && si->old_space)
    add_ephemeron_to_pending(tgc, pe);
  else {
    if (EPHEMERONPREVREF(pe))
      S_error_abort("add_ephemeron_to_pending_measure: ephemeron is in some list");
    ephemeron_add(&pending_measure_ephemerons, pe);
  }
}

static void add_trigger_ephemerons_to_pending_measure(ptr pe) {
  ephemeron_add(&pending_measure_ephemerons, pe);
}

static void check_ephemeron_measure(thread_gc *tgc, ptr pe) {
  ptr p;
  seginfo *si;

  EPHEMERONPREVREF(pe) = 0;
  EPHEMERONNEXT(pe) = 0;

  p = Scar(pe);
  if (!FIXMEDIATE(p) && (si = MaybeSegInfo(ptr_get_segment(p))) != NULL
      && (si->generation <= max_measure_generation)
      && (si->generation >= min_measure_generation)
      && (!(si->old_space) || !FORWARDEDP(p, si))
      && (measure_unreached(si, p)
          || (si->counting_mask
              && (si->counting_mask[segment_bitmap_byte(p)] & segment_bitmap_bit(p))))) {
    /* Not reached, so far; install as trigger */
    ephemeron_add(&si->trigger_ephemerons, pe);
    if (!si->measured_mask)
      init_measure_mask(tgc, si); /* so triggers are cleared at end */
    return;
  }

  p = Scdr(pe);
  if (!FIXMEDIATE(p))
    push_measure(tgc, p);
}

static void check_pending_measure_ephemerons(thread_gc *tgc) {
  ptr pe, next_pe;

  pe = pending_measure_ephemerons;
  pending_measure_ephemerons = 0;
  while (pe != 0) {
    next_pe = EPHEMERONNEXT(pe);
    check_ephemeron_measure(tgc, pe);
    pe = next_pe;
  }
}

void gc_measure_one(thread_gc *tgc, ptr p) {
  seginfo *si = SegInfo(ptr_get_segment(p));

  if (si->trigger_ephemerons) {
    add_trigger_ephemerons_to_pending_measure(si->trigger_ephemerons);
    si->trigger_ephemerons = 0;
  }
  
  measure(tgc, p);

  flush_measure_stack(tgc);
}

void flush_measure_stack(thread_gc *tgc) {
  if ((measure_stack <= measure_stack_start)
      && !pending_measure_ephemerons)
    return;

  tgc->sweep_change = SWEEP_CHANGE_PROGRESS;

  while (1) {
    while (measure_stack > measure_stack_start)
      measure(tgc, *(--measure_stack));

    if (!pending_measure_ephemerons)
      break;
    check_pending_measure_ephemerons(tgc);
  }
}

ptr S_count_size_increments(ptr ls, IGEN generation) {
  ptr l, totals = Snil, totals_prev = 0;
  ptr tc = get_thread_context();
  thread_gc *tgc = THREAD_GC(tc);

  /* caller acquires mutex and ensures that this is the only thread */

  init_measure(tgc, 0, generation);

  for (l = ls; l != Snil; l = Scdr(l)) {
    ptr p = Scar(l);
    if (!FIXMEDIATE(p)) {
      seginfo *si = SegInfo(ptr_get_segment(p));

      if (!si->measured_mask)
        init_measure_mask(tgc, si);
      measure_mask_set(si->measured_mask, si, p);

      if (!si->counting_mask)
        init_counting_mask(tgc, si);
      measure_mask_set(si->counting_mask, si, p);
    }
  }

  for (l = ls; l != Snil; l = Scdr(l)) {
    ptr p = Scar(l);

    measure_total = 0;

    if (!FIXMEDIATE(p)) {
      seginfo *si = SegInfo(ptr_get_segment(p));
      if (measure_mask_is_set(si->counting_mask, si, p)) {
        measure_mask_unset(si->counting_mask, si, p);
        gc_measure_one(tgc, p);
      }
    }

    p = Scons(FIX(measure_total), Snil);
    if (totals_prev)
      Scdr(totals_prev) = p;
    else
      totals = p;
    totals_prev = p;
  }

  for (l = ls; l != Snil; l = Scdr(l)) {
    ptr p = Scar(l);
    if (!FIXMEDIATE(p)) {
      seginfo *si = SegInfo(ptr_get_segment(p));
      si->counting_mask = NULL;
    }
  }

  finish_measure();

  return totals;
}

#endif

#ifdef ENABLE_REGION_TRANSFER

/* Whether a not-yet-copied `p` can move to another region (see
   `copy_across_regions`): plain data, not in a weak-pair or ephemeron space */
static int region_transfer_kind(ptr p, seginfo *si) {
  ISPC s = si->space;
  if ((s == space_weakpair) || (s == space_ephemeron) || (s == space_code)
      || (s == space_continuation) || (s == space_symbol) || (s == space_port)
      || (s == space_immobile_impure) || (s == space_immobile_data))
    return 0;
  switch (TYPEBITS(p)) {
  case type_pair:
  case type_flonum:
    return 1;
  case type_typed_object: {
    ptr tf = TYPEFIELD(p);
    return (TYPEP(tf, mask_record, type_record)
            || TYPEP(tf, mask_vector, type_vector)
            || TYPEP(tf, mask_string, type_string)
            || TYPEP(tf, mask_bytevector, type_bytevector)
            || TYPEP(tf, mask_fxvector, type_fxvector)
            || TYPEP(tf, mask_flvector, type_flvector)
            || TYPEP(tf, mask_box, type_box)
            || TYPEP(tf, mask_stencil_vector, type_stencil_vector)
            || TYPEP(tf, mask_bignum, type_bignum)
            || TYPEP(tf, mask_inexactnum, type_inexactnum)
            || TYPEP(tf, mask_ratnum, type_ratnum));
  }
  default:
    return 0;
  }
}

/* Remembers an edge from the current sweep region to an object in
   another region, for `resolve_region_edges` */
static void defer_region_edge(thread_gc *tgc, ptr *ppp, int impure, IGEN from_g) {
  region_edge *e;
  /* the slot is updated when the edge is resolved, so it must stay where
     it is until then: a slot of a heap object, not a copy in C memory */
  if (MaybeSegInfo(addr_get_segment(TO_PTR(ppp))) == NULL) {
    ptr p = *ppp;
    seginfo *psi = MaybeSegInfo(ptr_get_segment(p));
    fprintf(stderr, "defer_region_edge: slot %p is not in the heap; object %p, tag %d, space %d, region %u, sweep region %u, type word %p\n",
            (void *)ppp, TO_VOIDP(p), (int)((uptr)p & 7), psi ? (int)psi->space : -1, psi ? psi->region : 0,
            SWEEP_REGION_REAL(), ((((uptr)p & 7) == type_typed_object) ? TO_VOIDP(TYPEFIELD(p)) : (void *)0));
    S_error_abort("defer_region_edge: the slot is not in the heap");
  }
  if (tgc->region_edges_n == tgc->region_edges_cap) {
    uptr cap = (tgc->region_edges_cap == 0) ? 256 : 2 * tgc->region_edges_cap;
    region_edge *edges = malloc(cap * sizeof(region_edge));
    if (edges == NULL) S_error_abort("defer_region_edge: out of memory");
    if (tgc->region_edges != NULL) {
      memcpy(edges, tgc->region_edges, tgc->region_edges_n * sizeof(region_edge));
      free(tgc->region_edges);
    }
    tgc->region_edges = edges;
    tgc->region_edges_cap = cap;
  }
  e = &tgc->region_edges[tgc->region_edges_n++];
  e->ppp = ppp;
  e->region = SWEEP_REGION_REAL();
  e->impure = impure;
  e->from_g = from_g;
}

/* Copies `p` into the region that is being swept: the copy takes the
   region of its original's segment (`COPY_REGION`), so that segment
   has the target region while `p` is copied, which also applies to the
   parts that `copy` copies with it */
static IGEN copy_into_region(thread_gc *tgc, ptr p, seginfo *si, ptr *dest) {
  IGEN tg;
  U32 r = si->region;
  si->xfer_out = 1;
  si->region = SWEEP_REGION_REAL();
  tg = copy(tgc, p, si, dest);
  si->region = r;
  return tg;
}

/* The rest of `REGION_EDGE_MAYBE`: for plain data whose slot is in the
   heap, copies `p` into the region being swept during a round of
   transfer for that region, and otherwise defers the edge in `dest`
   (the result is then 0xff); copies `p` as usual in other cases.
   `impure` and `from_g` are for the deferred edge. */
static IGEN copy_across_regions(thread_gc *tgc, ptr p, seginfo *si, ptr *dest, int impure, IGEN from_g) {
  if (region_transfer_kind(p, si) && region_slot_in_heap(dest)) {
    if (SWEEP_REGION_REAL() == tgc->region_round)
      return copy_into_region(tgc, p, si, dest);
    if (from_g == REGION_FROM_SLOT) from_g = _si_from_g(dest);
    defer_region_edge(tgc, dest, impure, from_g);
    return 0xff;
  }
  return copy(tgc, p, si, dest);
}

/* Rounds of transfer (see `REGION_EDGE_MAYBE`): each takes the lowest
   referrer region among the deferred edges, relocates their targets in
   that region, and sweeps until no more progress */
static void resolve_region_edges(thread_gc *tgc) {
  while (tgc->region_edges_n > 0) {
    U32 r = tgc->region_edges[0].region;
    uptr i, j, n = tgc->region_edges_n;
    region_edge *round;

    /* the region created earliest, which is never below another */
    for (i = 1; i < n; i++)
      if (S_region_created_before(tgc->region_edges[i].region, r))
        r = tgc->region_edges[i].region;

    /* take this round's edges out, in the order they were found */
    round = malloc(n * sizeof(region_edge));
    if (round == NULL) S_error_abort("resolve_region_edges: out of memory");
    for (i = 0, j = 0; i < n; i++) {
      if (tgc->region_edges[i].region == r)
        round[j++] = tgc->region_edges[i];
      else
        tgc->region_edges[i - j] = tgc->region_edges[i];
    }
    tgc->region_edges_n = n - j;

    tgc->region_round = r;
    for (i = 0; i < j; i++) {
      SET_SWEEP_REGION(r);
      if (round[i].impure)
        relocate_impure(round[i].ppp, round[i].from_g);
      else
        relocate_pure(round[i].ppp);
    }
    free(round);
    sweep_generation(tgc);
    tgc->region_round = REGION_ROOT;
  }
}

#endif

#ifdef ENABLE_REMSETS

/* Records that slot `ppp` (or, while sweeping a continuation or code
   object, that object) refers to region r, which differs from the
   sweep region */
static void remset_record(thread_gc *tgc, ptr *ppp, U32 r) {
  seginfo *ssi;
  if (r == 0) return;
  if (tgc->sweep_object != (ptr)0) {
    if (remembered_sweep && !S_region_in_subtree(r, tgc->region_gc)) return;
    if (!tgc->sweep_object_recorded || (tgc->sweep_object_region != r)) {
      S_remset_add_object(r, tgc->sweep_object);
      tgc->sweep_object_recorded = 1;
      tgc->sweep_object_region = r;
    }
    return;
  }
  ssi = MaybeSegInfo(addr_get_segment(TO_PTR(ppp)));
  /* a slot in stack memory (space_data) belongs to a running thread's
     stack, which every collection sweeps as a root, or to a
     continuation, which is remembered by object */
  if ((ssi != NULL) && (ssi->generation != 0) && (ssi->space != space_data))
    S_remset_add_card(r, (uptr)TO_PTR(ppp) >> card_offset_bits);
}

static void remset_record_moved(thread_gc *tgc, ptr *ppp, ptr pp, seginfo *tsi) {
  ptr np = *ppp;
  seginfo *nsi = (np == pp) ? tsi : SegInfo(ptr_get_segment(np));
  U32 r = ((np == pp) || !tsi->xfer_out) ? tsi->region : nsi->region;
  /* a copy promoted to the static generation is not moved again by a
     region-local collection (see `REMSET_OTHER_REAL`) */
  if ((r != tgc->sweep_region) && (nsi->generation != static_generation))
    remset_record(tgc, ppp, r);
}

/* A continuation refers to its stack outside the relocation macros (see
   `copy_stack`); a stack in another region than the continuation's
   (a thread's stack segment can be allocated while another region's
   thread runs) keeps the continuation in that region's set */
static void remset_note_stack(thread_gc *tgc, ptr k) {
  ptr stk;
  seginfo *ssi;
  if (CONTLENGTH(k) == scaled_shot_1_shot_flag) return;
  stk = CONTSTACK(k);
  if ((stk == (ptr)0) || ((ssi = MaybeSegInfo(ptr_get_segment(stk))) == NULL)) return;
  if ((ssi->region != 0) && (ssi->region != SegInfo(ptr_get_segment(k))->region)
      && !(remembered_sweep && !S_region_in_subtree(ssi->region, tgc->region_gc)))
    S_remset_add_object(ssi->region, k);
}

/* A code object's relocation table is not traced by the relocation
   macros (see `sweep_code_object`), and it stays in its region, which a
   region-local collection collects (space_data), so a code object
   whose table is in a region other than the sweep region is remembered
   there; while sweeping code, `REGION_KEPT_BIT` makes that every region */
static void remset_code_reloc(thread_gc *tgc, ptr co) {
  ptr t = CODERELOC(co);
  if (t != (ptr)0) {
    U32 r = SegInfo(ptr_get_segment(t))->region;
    if (r != tgc->sweep_region) remset_record(tgc, &CODERELOC(co), r);
  }
}

/* Like `REMSET_KEPT`, but for a slot that the regular sweeps skip (a
   weak pair's car, an ephemeron's key), with both regions looked up */
static void remset_record_slot(thread_gc *tgc, ptr *ppp) {
  ptr p = *ppp;
  seginfo *tsi, *ssi;
  if (FIXMEDIATE(p) || ((tsi = MaybeSegInfo(ptr_get_segment(p))) == NULL) || (tsi->region == 0)
      || (tsi->generation == static_generation))
    return;
  ssi = MaybeSegInfo(addr_get_segment(TO_PTR(ppp)));
  /* a static slot is kept even in its own region (see `SWEEP_REGION_OF`) */
  if ((ssi != NULL) && (ssi->generation != 0)
      && ((ssi->region != tsi->region) || region_kept_generation(ssi->generation)))
    S_remset_add_card(tsi->region, (uptr)TO_PTR(ppp) >> card_offset_bits);
}

/* After sweeping, before the old space is freed: an entry whose card or
   object is in a copied part of the old space goes away, since a
   surviving referrer was copied and swept, and recorded again then. A
   segment marked in place stays where it is, so its cards stay (the
   dirty sweep visits only its marked objects), and so do its marked
   objects. */
#endif

#if defined(ENABLE_REMSETS) || defined(PENDING_REMSETS)

static IBOOL remset_keeps_object(ptr p) {
  seginfo *si = MaybeSegInfo(ptr_get_segment(p));
  return ((si != NULL)
          && (!si->old_space
              || (si->use_marks && si->marked_mask
                  && (si->marked_mask[segment_bitmap_byte(p)] & segment_bitmap_bit(p)))));
}

static IBOOL remset_keeps_card(uptr card) {
  seginfo *si = MaybeSegInfo(card >> (segment_offset_bits - card_offset_bits));
  /* a marked segment with no marks at all is released after the sweep,
     so a card on it must not survive; this runs before that release,
     while `marked_mask` is still valid */
  return (si != NULL) && (si->space != space_empty)
         && (!si->old_space || (si->use_marks && (si->marked_mask != NULL)));
}

static void remsets_after_sweep(thread_gc *tgc) {
  /* only a collection that moves objects out of older generations
     drops cards; a collection of generation 0 alone usually drops
     nothing (see "remset.c") */
  S_remsets_filter(remset_keeps_card, remset_keeps_object, (MAX_CG >= 1) || tgc->region_gc, MIN_TG == 0);
}

#endif

#ifdef PENDING_REMSETS
/* Cards already noted in this collection, for the segments that it
   noted last (by segment number): ranges of copies come a few objects
   at a time as the sweep catches up with copying, so most are in cards
   just noted. The noted cards are taken only by a region-local
   collection, which does not defer, so the cache holds within one
   collection. */
# define PEND_CACHE_SIZE 16
static uptr pend_cache_seg[PEND_CACHE_SIZE];
static U64 pend_cache_cards[PEND_CACHE_SIZE];

static void pend_cache_reset(void) {
  int i;
  for (i = 0; i < PEND_CACHE_SIZE; i++) pend_cache_seg[i] = 0;
  pend_last_card = 0;
}

static void pend_cards(uptr seg, U64 cards) {
  int i = (int)(seg & (PEND_CACHE_SIZE - 1));
  if (pend_cache_seg[i] == seg) {
    if ((cards & ~pend_cache_cards[i]) == 0) return;
    pend_cache_cards[i] |= cards;
  } else {
    pend_cache_seg[i] = seg;
    pend_cache_cards[i] = cards;
  }
  S_remset_pend_cards(seg, cards);
}

/* Notes the cards from `sl` up to `nl`, which can span segments in a
   bump area of more than one segment */
static void pend_range(ptr *sl, ptr *nl) {
  if (sl != nl) {
    uptr from = (uptr)TO_PTR(sl), to = (uptr)TO_PTR(nl) - 1;
    pend_last_card = to >> card_offset_bits;
    uptr seg = addr_get_segment(from), last = addr_get_segment(to);
    for (; seg <= last; seg++) {
      uptr base = (uptr)build_ptr(seg, 0);
      uptr c0 = (seg == addr_get_segment(from)) ? ((from - base) >> card_offset_bits) : 0;
      uptr c1 = (seg == last) ? ((to - base) >> card_offset_bits) : (cards_per_segment - 1);
      U64 below_c1 = (c1 == 63) ? ~(U64)0 : (((U64)1 << (c1 + 1)) - 1);
      pend_cards(seg, below_c1 & ~(((U64)1 << c0) - 1));
    }
  }
}

/* Notes the cards of object `p` */
static void pend_object(ptr p) {
  ptr *start = TO_VOIDP((uptr)TO_PTR(p) & ~(uptr)(byte_alignment - 1));
  pend_range(start, (ptr *)TO_VOIDP((uptr)TO_PTR(start) + size_object(p)));
}
#endif

#ifdef ENABLE_REGION_GC

/* Region-local collection ("region-gc.design.md", §16.5b): a collection
   of generation 0 that also collects the segments of one region and its
   subregions (a limit covers the subtree) in older generations, which
   stay in their generations. The outside references come from the
   remembered sets of those regions. Code, symbols, and immobile
   objects of the region are not collected: moving code would break
   closures elsewhere whose cards are swept word by word, and symbols are
   filed in per-generation buckets; their pointers into their own region
   are in its remembered set (see `REGION_KEPT_BIT`). */

static void collect_region_segments(thread_gc *tgc, seginfo **old, seginfo **oldweak) {
  U32 r = tgc->region_gc;
  IGEN g; ISPC s;
  for (g = 1; g <= S_G.max_nonstatic_generation; g++) {
    for (s = 0; s <= max_real_space; s++) {
      seginfo *si, *nextsi, *keep = NULL, **keep_tail = &keep;
      if (!region_collects_space(s)) continue;
      for (si = S_G.occupied_segments[g][s]; si != NULL; si = nextsi) {
        nextsi = si->next;
        if (S_region_in_subtree(si->region, r)) {
          /* off its dirty list: its objects are swept as collected ones */
          if (si->min_dirty_byte != 0xff) {
            *si->dirty_prev = si->dirty_next;
            if (si->dirty_next != NULL) si->dirty_next->dirty_prev = si->dirty_prev;
          }
          if (s == space_weakpair) {
            si->next = *oldweak;
            *oldweak = si;
          } else {
            si->next = *old;
            *old = si;
          }
          si->old_space = 1;
          /* the generation stays, which makes it the target generation,
             so the segment's objects can be marked where they are */
          si->use_marks = 1;
          si->marked_mask = NULL;
          si->marked_count = 0;
          si->min_dirty_byte = 0;
          /* what stays is counted again, as a copy or as the
             `marked_count` of a segment that is kept (see where old
             space segments are promoted); a segment's exact use is not
             known, so this undercounts what stays in a partly used one */
          S_G.bytes_of_space[g][s] -= ((S_G.bytes_of_space[g][s] > bytes_per_segment)
                                       ? bytes_per_segment : S_G.bytes_of_space[g][s]);
          S_G.bytes_of_generation[g] -= ((S_G.bytes_of_generation[g] > bytes_per_segment)
                                         ? bytes_per_segment : S_G.bytes_of_generation[g]);
        } else {
          *keep_tail = si;
          keep_tail = &si->next;
        }
      }
      *keep_tail = NULL;
      S_G.occupied_segments[g][s] = keep;
    }
  }
}

/* Whether the object that slot `pp` refers to is one that this
   region-local collection keeps even though the reference is weak,
   which is property 2 of `REGION_GC_KEEPS_WEAK`: that is so for an
   object in a segment of the collected region and an older generation,
   which this collection marks instead of copying, because the
   structures that hash on its address are not repaired after this
   collection. An object of generation 0 is copied, and those
   structures are repaired, so a weak reference to it is cleared as
   usual. Only the sweeps of a dirty slot ask, and they see only the
   slots of segments that this collection does not collect, which is
   the other half of property 2. */
static IBOOL region_gc_keeps_weak_slot(thread_gc *tgc, ptr *pp) {
  ptr p = *pp;
  seginfo *si;
  return (!FIXMEDIATE(p)
          && ((si = MaybeSegInfo(ptr_get_segment(p))) != NULL)
          && si->old_space
          && si->use_marks
          && S_region_in_subtree(si->region, tgc->region_gc));
}

/* Makes a remembered card one that the dirty sweep visits */
static void mark_remembered_card_dirty(seginfo *si, uptr card) {
  uptr d = card & (cards_per_segment - 1);
  si->dirty_bytes[d] = 0;
  if (si->min_dirty_byte != 0) {
    seginfo *oldfirst;
    if (si->min_dirty_byte != 0xff) {
      *si->dirty_prev = si->dirty_next;
      if (si->dirty_next != NULL) si->dirty_next->dirty_prev = si->dirty_prev;
    }
    oldfirst = DirtySegments(si->generation, 0);
    DirtySegments(si->generation, 0) = si;
    si->dirty_prev = &DirtySegments(si->generation, 0);
    si->dirty_next = oldfirst;
    if (oldfirst != NULL) oldfirst->dirty_prev = &si->dirty_next;
    si->min_dirty_byte = 0;
  }
}

/* A remembered or pending card becomes a dirty card. A remembered card
   is always in a space that the dirty sweep can scan; a pending card or
   segment may not be (see `PENDING_REMSETS`), and it has no pointers to
   record then, or its objects are pending objects. */
static void card_root(uptr card, IBOOL remembered) {
  seginfo *si = MaybeSegInfo(card >> (segment_offset_bits - card_offset_bits));
  if ((si != NULL) && !si->old_space && (si->space != space_empty) && (si->generation != 0)) {
    if (region_card_scannable_space(si->space))
      mark_remembered_card_dirty(si, card);
    else if (remembered) {
      fprintf(stderr, "region_gc_roots: card in space %d gen %d region %u\n", (int)si->space, (int)si->generation, si->region);
      S_error_abort("region_gc_roots: remembered card in a space that has no card sweep");
    }
  }
}

/* A remembered or pending object is swept now, which records it again */
static void object_root(thread_gc *tgc, ptr p) {
  seginfo *si = MaybeSegInfo(ptr_get_segment(p));
  if ((si != NULL) && !si->old_space && (si->space != space_empty)) {
    SET_SWEEP_REGION(SWEEP_REGION_OF(si->region, si->space, si->generation));
    SET_SWEEP_OBJECT(p);
    if (si->space == space_code) {
      sweep_code_object(tgc, p, si->generation);
      remset_code_reloc(tgc, p);
    } else if (si->space == space_continuation) {
      sweep_continuation(tgc, p, si->generation);
      remset_note_stack(tgc, p);
    } else
      sweep(tgc, p, si->generation);
    SET_SWEEP_OBJECT((ptr)0);
  }
}

/* Roots of a region-local collection: locked objects; the entries that
   other collections deferred, which become dirty cards and objects
   swept now, so that what they refer to is recorded; and the
   remembered cards of the region and its subregions, which become dirty
   cards, and their remembered objects, which are swept now. The sets
   are rebuilt by the collection's sweeps. */
static void region_gc_roots(thread_gc *tgc) {
  U32 top = tgc->region_gc;
  IGEN g;
  ptr ls, *objs;
  uptr *segs, *cards, i, n, nsegs, ncards;
  U64 *seg_cards;
  /* locked objects in older generations are roots, as they are in a
     collection of their generation; the lists are in region 0 (see
     `Slock_object`) */
  SET_SWEEP_REGION(REGION_ROOT);
  for (g = 1; g <= S_G.max_nonstatic_generation; g++)
    for (ls = S_G.locked_objects[g]; ls != Snil; ls = Scdr(ls))
      relocate_pure(&INITCAR(ls));
  /* deferred entries, for every region */
  S_remset_take_pending(&segs, &seg_cards, &nsegs, &objs, &n);
  for (i = 0; i < nsegs; i++) {
    uptr d, first = segs[i] << (segment_offset_bits - card_offset_bits);
    for (d = 0; d < cards_per_segment; d++)
      if (seg_cards[i] & ((U64)1 << d)) card_root(first + d, 0);
  }
  for (i = 0; i < n; i++) object_root(tgc, objs[i]);
  if (segs != NULL) free(segs);
  if (seg_cards != NULL) free(seg_cards);
  if (objs != NULL) free(objs);
  /* the subtree's sets are emptied before anything is swept, since a
     sweep records entries again; an object is returned once */
  S_remset_take_subtree(top, &cards, &ncards, &objs, &n);
  for (i = 0; i < ncards; i++) card_root(cards[i], 1);
  if (cards != NULL) free(cards);
  remembered_sweep = 1;
  for (i = 0; i < n; i++) object_root(tgc, objs[i]);
  remembered_sweep = 0;
  if (objs != NULL) free(objs);
  SET_SWEEP_REGION(REGION_ROOT);
}

static IBOOL guardian_involves_old_space(ptr ls) {
  ptr objs[3]; int i;
  objs[0] = GUARDIANOBJ(ls);
  objs[1] = GUARDIANTCONC(ls);
  objs[2] = GUARDIANREP(ls);
  for (i = 0; i < 3; i++) {
    ptr p = objs[i];
    seginfo *si;
    if (!FIXMEDIATE(p) && ((si = MaybeSegInfo(ptr_get_segment(p))) != NULL) && si->old_space)
      return 1;
  }
  return 0;
}

#endif
