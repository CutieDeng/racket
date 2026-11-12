/* remset.c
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

#include "system.h"

/* pending cards are kept as one 64-bit mask per segment */
#if cards_per_segment > 64
# error "remset.c: more than 64 cards per segment"
#endif
#include "region-calc.h"

/* Memory regions, the remembered sets (a component; see
   "region-gc.architecture.md" at the top of the Racket tree, and
   "region-gc.design.md", §16.3): for each region, the cards (as an
   open-addressing hash set) and the objects (as an array) that may
   refer to the region's objects from outside it. The collector in
   "gc.c" records entries while it sweeps and uses a region's set as
   roots when it collects the region. The sets are valid when every
   collection since the last full one kept them.

   Collections that are neither major nor region-local defer the sets
   (`PENDING_REMSETS` in "gc.c"): they note the cards that hold the
   objects that they copy or sweep, and the objects that are remembered
   by object, and a region-local collection takes those as roots before
   it starts (`S_remset_take_pending`), which records them; a major
   collection rebuilds the sets and drops what is noted. Noted cards
   are kept per segment as a mask, and the segment's `remset_pending`
   bit says whether its mask is current: `initialize_seginfo` clears
   the bit when a segment is reused, which drops the mask of its earlier
   use, since that use's objects and end marker are gone.

   This file owns `S_G.remsets`, `S_G.remsets_valid`, the pending
   entries, and the `remset_pending` bit. Called while collecting, by
   one thread, except for `S_remset_note_split`. */

static region_remset *get_remset(U32 r) {
  region_remset *rs;
  if (r >= S_G.remsets_cap) {
    U32 cap = (S_G.remsets_cap == 0) ? 64 : S_G.remsets_cap;
    region_remset **sets;
    while (cap <= r) cap *= 2;
    sets = malloc(cap * sizeof(region_remset *));
    if (sets == NULL) S_error_abort("remset: out of memory");
    memset(sets, 0, cap * sizeof(region_remset *));
    if (S_G.remsets != NULL) {
      memcpy(sets, S_G.remsets, S_G.remsets_cap * sizeof(region_remset *));
      free(S_G.remsets);
    }
    S_G.remsets = sets;
    S_G.remsets_cap = cap;
  }
  rs = S_G.remsets[r];
  if (rs == NULL) {
    rs = malloc(sizeof(region_remset));
    if (rs == NULL) S_error_abort("remset: out of memory");
    memset(rs, 0, sizeof(region_remset));
    S_G.remsets[r] = rs;
  }
  return rs;
}

static region_remset *find_remset(U32 r) {
  return (r < S_G.remsets_cap) ? S_G.remsets[r] : NULL;
}

static void insert_card(region_remset *rs, uptr card) {
  uptr i = remset_card_slot(card, rs->cards_cap);
  while (rs->cards[i] != 0) {
    if (rs->cards[i] == card) return;
    i = (i + 1) & (rs->cards_cap - 1);
  }
  rs->cards[i] = card;
  rs->cards_n += 1;
}

static void add_card(region_remset *rs, uptr card) {
  if (2 * (rs->cards_n + 1) > rs->cards_cap) {
    uptr old_cap = rs->cards_cap, i;
    uptr *old = rs->cards;
    rs->cards_cap = (old_cap == 0) ? 64 : 2 * old_cap;
    rs->cards = malloc(rs->cards_cap * sizeof(uptr));
    if (rs->cards == NULL) S_error_abort("remset: out of memory");
    memset(rs->cards, 0, rs->cards_cap * sizeof(uptr));
    rs->cards_n = 0;
    for (i = 0; i < old_cap; i++)
      if (old[i] != 0) insert_card(rs, old[i]);
    if (old != NULL) free(old);
  }
  insert_card(rs, card);
}

void S_remset_add_card(U32 r, uptr card) {
  add_card(get_remset(r), card);
}

static void add_object(region_remset *rs, ptr p) {
  /* an object that refers to several regions is recorded once per
     region change while it is swept */
  if ((rs->objects_n > 0) && (rs->objects[rs->objects_n - 1] == p)) return;
  if (rs->objects_n == rs->objects_cap) {
    uptr cap = (rs->objects_cap == 0) ? 16 : 2 * rs->objects_cap;
    ptr *objects = malloc(cap * sizeof(ptr));
    if (objects == NULL) S_error_abort("remset: out of memory");
    if (rs->objects != NULL) {
      memcpy(objects, rs->objects, rs->objects_n * sizeof(ptr));
      free(rs->objects);
    }
    rs->objects = objects;
    rs->objects_cap = cap;
  }
  rs->objects[rs->objects_n++] = p;
}

void S_remset_add_object(U32 r, ptr p) {
  add_object(get_remset(r), p);
}

static void empty_remset(region_remset *rs) {
  if (rs->cards != NULL) memset(rs->cards, 0, rs->cards_cap * sizeof(uptr));
  rs->cards_n = 0;
  rs->objects_n = 0;
}

/* The map from segment to noted cards: open addressing, 0 for an empty
   slot (segment 0 is never in the heap) */
static void drop_pending_segments(void) {
  uptr i;
  for (i = 0; i < S_G.pending_segments_cap; i++) {
    uptr seg = S_G.pending_segments[i];
    if (seg != 0) {
      seginfo *si = MaybeSegInfo(seg);
      if (si != NULL) si->remset_pending = 0;
      S_G.pending_segments[i] = 0;
    }
  }
  S_G.pending_segments_n = 0;
}

/* Empties every remembered set and the pending entries, as a full
   collection rebuilds the sets */
void S_remsets_clear(void) {
  U32 r;
  for (r = 1; r < S_G.remsets_cap; r++)
    if (S_G.remsets[r] != NULL) empty_remset(S_G.remsets[r]);
  empty_remset(&S_G.remsets_pending);
  drop_pending_segments();
  S_G.remsets_gen0 = 0;
}

void S_remsets_set_valid(IBOOL valid) {
  S_G.remsets_valid = valid;
}

IBOOL S_remsets_valid(void) {
  return S_G.remsets_valid;
}

static int compare_ptrs(const void *a, const void *b) {
  uptr x = (uptr)*(const ptr *)a, y = (uptr)*(const ptr *)b;
  return (x < y) ? -1 : ((x > y) ? 1 : 0);
}

/* Takes out the entries of region `top` and its subregions, leaving
   their sets empty, as the roots of a collection of those regions,
   which records entries again as it sweeps: every set of the subtree
   is emptied before anything is swept, so that no set still holds
   entries that a sweep adds again. The cards are distinct per region;
   an object in several sets is returned once. The caller frees the
   arrays. */
void S_remset_take_subtree(U32 top, uptr **cards_out, uptr *ncards_out, ptr **objs_out, uptr *nobjs_out) {
  uptr ncards = 0, nobjs = 0, cards_cap = 0, objs_cap = 0, i, j;
  uptr *cards = NULL;
  ptr *objs = NULL;
  U32 r;

  for (r = 1; r < S_G.remsets_cap; r++) {
    region_remset *rs = S_G.remsets[r];
    if ((rs != NULL) && S_region_in_subtree(r, top)) {
      if (rs->cards_n > 0) {
        if (ncards + rs->cards_n > cards_cap) {
          uptr *more;
          cards_cap = 2 * (ncards + rs->cards_n);
          more = malloc(cards_cap * sizeof(uptr));
          if (more == NULL) S_error_abort("remset: out of memory");
          if (cards != NULL) {
            memcpy(more, cards, ncards * sizeof(uptr));
            free(cards);
          }
          cards = more;
        }
        for (i = 0; i < rs->cards_cap; i++)
          if (rs->cards[i] != 0) cards[ncards++] = rs->cards[i];
      }
      if (rs->objects_n > 0) {
        if (nobjs + rs->objects_n > objs_cap) {
          ptr *more;
          objs_cap = 2 * (nobjs + rs->objects_n);
          more = malloc(objs_cap * sizeof(ptr));
          if (more == NULL) S_error_abort("remset: out of memory");
          if (objs != NULL) {
            memcpy(more, objs, nobjs * sizeof(ptr));
            free(objs);
          }
          objs = more;
        }
        memcpy(objs + nobjs, rs->objects, rs->objects_n * sizeof(ptr));
        nobjs += rs->objects_n;
      }
      empty_remset(rs);
    }
  }

  if (nobjs > 1) {
    qsort(objs, nobjs, sizeof(ptr), compare_ptrs);
    for (i = 1, j = 1; i < nobjs; i++)
      if (objs[i] != objs[j - 1]) objs[j++] = objs[i];
    nobjs = j;
  }

  *cards_out = cards;
  *ncards_out = ncards;
  *objs_out = objs;
  *nobjs_out = nobjs;
}

static void filter_remset(region_remset *rs, IBOOL (*keep_card)(uptr card), IBOOL (*keep_object)(ptr p), IBOOL cards_too) {
  uptr i, j;
  for (i = 0, j = 0; i < rs->objects_n; i++)
    if (keep_object(rs->objects[i]))
      rs->objects[j++] = rs->objects[i];
  rs->objects_n = j;
  if (cards_too && (rs->cards_n > 0)) {
    uptr cap = rs->cards_cap, *old = rs->cards;
    uptr *keep = malloc(rs->cards_n * sizeof(uptr)), n = 0;
    if (keep == NULL) S_error_abort("remset: out of memory");
    for (i = 0; i < cap; i++)
      if ((old[i] != 0) && keep_card(old[i]))
        keep[n++] = old[i];
    memset(old, 0, cap * sizeof(uptr));
    rs->cards_n = 0;
    for (i = 0; i < n; i++) insert_card(rs, keep[i]);
    free(keep);
  }
}

/* Keeps the entries that the collector's predicates keep, after a
   collection's sweeps and before its old space is freed (see
   `remsets_after_sweep` in "gc.c"). The pending entries are filtered
   the same way; a pending segment that a collection frees loses its
   bit when the segment is reused.

   Entries are in generation 1 or older: a card is recorded only there,
   and an object is the one being swept, which ends up in a target
   generation. Only a collection into generation 0 puts objects there.
   So a collection of generation 0 alone (not `older`) drops entries
   only when such a collection came since the last filter; it then
   checks only objects. `into_gen0` says whether this collection is
   such a collection. */
void S_remsets_filter(IBOOL (*keep_card)(uptr card), IBOOL (*keep_object)(ptr p), IBOOL older, IBOOL into_gen0) {
  U32 r;
  if (older || S_G.remsets_gen0) {
    for (r = 1; r < S_G.remsets_cap; r++)
      if (S_G.remsets[r] != NULL) filter_remset(S_G.remsets[r], keep_card, keep_object, older);
    filter_remset(&S_G.remsets_pending, keep_card, keep_object, older);
  }
  S_G.remsets_gen0 = into_gen0;
}

/* Pending entries (see the top of this file) */

static IBOOL pending_segment_current(uptr seg) {
  seginfo *si = MaybeSegInfo(seg);
  return (si != NULL) && si->remset_pending && (si->space != space_empty);
}

static uptr pending_slot(uptr seg) {
  uptr cap = S_G.pending_segments_cap;
  uptr i = remset_card_slot(seg, cap);
  while ((S_G.pending_segments[i] != 0) && (S_G.pending_segments[i] != seg))
    i = (i + 1) & (cap - 1);
  return i;
}

/* Rehashes the map into `cap` slots, dropping segments whose mask is
   no longer current */
static void rehash_pending(uptr cap) {
  uptr old_cap = S_G.pending_segments_cap, i, j;
  uptr *old_segs = S_G.pending_segments;
  U64 *old_cards = S_G.pending_cards;
  S_G.pending_segments = malloc(cap * sizeof(uptr));
  S_G.pending_cards = malloc(cap * sizeof(U64));
  if ((S_G.pending_segments == NULL) || (S_G.pending_cards == NULL))
    S_error_abort("remset: out of memory");
  memset(S_G.pending_segments, 0, cap * sizeof(uptr));
  S_G.pending_segments_cap = cap;
  S_G.pending_segments_n = 0;
  for (i = 0; i < old_cap; i++) {
    uptr seg = old_segs[i];
    if ((seg != 0) && pending_segment_current(seg)) {
      j = pending_slot(seg);
      S_G.pending_segments[j] = seg;
      S_G.pending_cards[j] = old_cards[i];
      S_G.pending_segments_n += 1;
    }
  }
  if (old_segs != NULL) free(old_segs);
  if (old_cards != NULL) free(old_cards);
}

/* Notes `cards`, a mask of the cards of segment `seg` */
void S_remset_pend_cards(uptr seg, U64 cards) {
  seginfo *si = SegInfo(seg);
  uptr i;
  if (S_G.pending_segments_cap == 0) rehash_pending(256);
  i = pending_slot(seg);
  if (S_G.pending_segments[i] == seg) {
    if (si->remset_pending)
      S_G.pending_cards[i] |= cards;
    else {
      /* the mask is from an earlier use of the segment */
      si->remset_pending = 1;
      S_G.pending_cards[i] = cards;
    }
    return;
  }
  if (2 * (S_G.pending_segments_n + 1) > S_G.pending_segments_cap) {
    rehash_pending(S_G.pending_segments_cap);
    if (2 * (S_G.pending_segments_n + 1) > S_G.pending_segments_cap)
      rehash_pending(2 * S_G.pending_segments_cap);
    i = pending_slot(seg);
  }
  si->remset_pending = 1;
  S_G.pending_segments[i] = seg;
  S_G.pending_cards[i] = cards;
  S_G.pending_segments_n += 1;
}

void S_remset_pend_object(ptr p) {
  add_object(&S_G.remsets_pending, p);
}

/* `split` in "schsig.c" makes continuation `n` directly in the older
   generation of continuation `k`, which then links to it, and no
   collection sweeps either of them until that generation is collected;
   `n`'s stack can be in another region than `n` (a thread's stack
   segment can be allocated while another region's thread runs), and so
   can `n` than `k`, so both are noted the way a collection notes an
   object that it sweeps. Called outside collections, so it takes the
   allocation mutex. Nothing is noted while no region has a segment or
   the sets are not kept: the collectors then do not keep the noted objects up to
   date, and the collection that makes the sets valid again sweeps
   everything. */
void S_remset_note_split(ptr k, ptr n) {
  if (!S_G.remsets_valid || !S_regions_have_segments()) return;
  alloc_mutex_acquire();
  add_object(&S_G.remsets_pending, k);
  add_object(&S_G.remsets_pending, n);
  alloc_mutex_release();
}

/* Takes out the pending entries, as roots of a region-local collection,
   which records what they refer to: the segments whose noted cards are
   current, with those cards as masks, and the objects (each once). The
   caller frees the arrays. */
void S_remset_take_pending(uptr **segs_out, U64 **cards_out, uptr *nsegs_out, ptr **objs_out, uptr *nobjs_out) {
  region_remset *rs = &S_G.remsets_pending;
  uptr i, j, n;
  uptr *segs = NULL;
  U64 *cards = NULL;
  ptr *objs = NULL;

  n = 0;
  if (S_G.pending_segments_n > 0) {
    segs = malloc(S_G.pending_segments_n * sizeof(uptr));
    cards = malloc(S_G.pending_segments_n * sizeof(U64));
    if ((segs == NULL) || (cards == NULL)) S_error_abort("remset: out of memory");
    for (i = 0; i < S_G.pending_segments_cap; i++) {
      uptr seg = S_G.pending_segments[i];
      if ((seg != 0) && pending_segment_current(seg)) {
        segs[n] = seg;
        cards[n] = S_G.pending_cards[i];
        n += 1;
      }
    }
  }
  drop_pending_segments();
  *segs_out = segs;
  *cards_out = cards;
  *nsegs_out = n;

  n = rs->objects_n;
  if (n > 0) {
    objs = malloc(n * sizeof(ptr));
    if (objs == NULL) S_error_abort("remset: out of memory");
    memcpy(objs, rs->objects, n * sizeof(ptr));
    if (n > 1) {
      qsort(objs, n, sizeof(ptr), compare_ptrs);
      for (i = 1, j = 1; i < n; i++)
        if (objs[i] != objs[j - 1]) objs[j++] = objs[i];
      n = j;
    }
  }
  *objs_out = objs;
  *nobjs_out = n;

  empty_remset(rs);
}

/* Region r is being freed: pointers into it now point into its heir,
   so the heir takes its entries, unless the heir is region 0, which is
   never collected on its own */
void S_remset_release(U32 r, U32 heir) {
  region_remset *rs = find_remset(r);
  if (rs != NULL) {
    if ((heir != 0) && S_G.remsets_valid) {
      uptr i;
      for (i = 0; i < rs->cards_cap; i++)
        if (rs->cards[i] != 0) S_remset_add_card(heir, rs->cards[i]);
      for (i = 0; i < rs->objects_n; i++)
        S_remset_add_object(heir, rs->objects[i]);
    }
    if (rs->cards != NULL) free(rs->cards);
    if (rs->objects != NULL) free(rs->objects);
    free(rs);
    S_G.remsets[r] = NULL;
  }
}

/* For tests and measurements: cards and objects in region r's set */
uptr S_region_remset_cards(U32 r) {
  region_remset *rs = find_remset(r);
  return (rs == NULL) ? 0 : rs->cards_n;
}

uptr S_region_remset_objects(U32 r) {
  region_remset *rs = find_remset(r);
  return (rs == NULL) ? 0 : rs->objects_n;
}
