/* region-calc.h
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

/* Memory regions, computation layer (see "region-gc.architecture.md"
   at the top of the Racket tree): functions of their arguments only.
   A region table is passed in; nothing here reads or writes global
   state, allocates, or does I/O ("region-structure-check.rkt" in
   "racket/src/cs" checks that). The components that keep state are
   "region.c" (the region table), "remset.c" (remembered sets), and
   "parking.c" (parked allocation areas and bump areas); the driver is
   "region-driver.c". */

#ifndef REGION_CALC_H
#define REGION_CALC_H

/* Whether region r is region `top` or below it */
static inline IBOOL region_in_subtree(const region_info *rt, U32 r, U32 top) {
  while (r != 0) {
    if (r == top) return 1;
    r = rt[r].parent;
  }
  return 0;
}

/* The nearest live region above region r, or 0 */
static inline U32 region_live_ancestor(const region_info *rt, U32 r) {
  U32 p = rt[r].parent;
  while ((p != 0) && (rt[p].state != REGION_LIVE))
    p = rt[p].parent;
  return p;
}

/* Whether region a was created before region b, which is the case for
   a region above another */
static inline IBOOL region_created_before(const region_info *rt, U32 a, U32 b) {
  return rt[a].seq < rt[b].seq;
}

/* Whether region r went over its limit with `segments` segments */
static inline IBOOL region_count_over(const region_info *ri, uptr segments) {
  return (ri->limit_segments != 0) && (segments > ri->limit_segments);
}

/* Whether allocation that brings region r to `segments` segments
   flags it, which asks for a collection: past its limit, or past
   `trigger_segments` when that is higher */
static inline IBOOL region_count_triggered(const region_info *ri, uptr segments) {
  uptr t = ri->limit_segments;
  if (t == 0) return 0;
  if (ri->trigger_segments > t) t = ri->trigger_segments;
  return segments > t;
}

/* The count past which allocation flags a region that a collection
   left with `segments` segments, not over its limit of `limit`: the
   limit, unless that leaves less than 1/16 of the limit; then the
   count must grow by that much first. A collection of the region
   copies everything live in it, so flagging the region each time it
   reaches the limit again right after a collection would collect it
   ever more often while its live data approaches the limit. With the
   step, a collection follows at least 1/16 of the limit of growth,
   and the live data can be over the limit by at most that much when
   the collection that finds it runs. 0 stands for the limit. */
static inline uptr region_trigger_after(uptr limit, uptr segments) {
  uptr step = limit >> 4;
  if (step == 0) step = 1;
  return ((limit - segments) < step) ? (segments + step) : 0;
}

/* The segments that count toward region r's limit: its segments and,
   in whole segments, its phantom bytes */
static inline uptr region_used_segments(const region_info *ri) {
  return ri->segments + (ri->phantom_bytes + bytes_per_segment - 1) / bytes_per_segment;
}

/* Among regions 1 to n-1, one that is live and over its limit while no
   region above it is, the one created first if there are several; 0
   if there is none */
static inline U32 region_topmost_over(const region_info *rt, U32 n) {
  U32 r, best = 0;
  for (r = 1; r < n; r++) {
    if ((rt[r].state == REGION_LIVE) && rt[r].over) {
      U32 p = rt[r].parent;
      while ((p != 0) && !rt[p].over) p = rt[p].parent;
      if ((p == 0) && ((best == 0) || region_created_before(rt, r, best)))
        best = r;
    }
  }
  return best;
}

/* The limit in segments for a limit in bytes: 0 for no limit, at least
   one segment for any other limit */
static inline uptr region_limit_segments(uptr bytes) {
  uptr n = (bytes + bytes_per_segment - 1) >> segment_offset_bits;
  return ((bytes != 0) && (n == 0)) ? 1 : n;
}

/* The slot to start at for `card` in an open-addressing table of `cap`
   slots, a power of 2 */
static inline uptr remset_card_slot(uptr card, uptr cap) {
  return (uptr)(card * (uptr)0x9E3779B97F4A7C15ULL) & (cap - 1);
}

/* Spaces whose segments a region-local collection collects; code,
   symbols, and immobile objects stay (see "gc.c") */
static inline IBOOL region_collects_space(ISPC s) {
  return ((s != space_new) && (s != space_code) && (s != space_symbol)
          && (s != space_immobile_impure) && (s != space_immobile_data)
          && (s != space_empty));
}

/* Spaces that a region-local collection does not collect and whose
   objects refer to others, so that their pointers into their own
   region are remembered (see `REGION_KEPT_BIT` in "gc.c") */
static inline IBOOL region_kept_space(ISPC s) {
  return (s == space_code) || (s == space_symbol) || (s == space_immobile_impure);
}

/* A region-local collection does not collect the static generation
   either, so an object of a region there is kept like the objects of
   kept spaces: its pointers into its own region are remembered */
static inline IBOOL region_kept_generation(IGEN g) {
  return g == static_generation;
}

/* Spaces whose objects are remembered by object rather than by card,
   since their fields cannot be scanned by card (see `SET_SWEEP_OBJECT`
   in "gc.c") */
static inline IBOOL region_by_object_space(ISPC s) {
  return ((s == space_continuation) || (s == space_code)
          || (s == space_pure_typed_object) || (s == space_count_pure));
}

/* Spaces whose cards the dirty sweep in "gc.c" can scan */
static inline IBOOL region_card_scannable_space(ISPC s) {
  return ((s == space_impure) || (s == space_immobile_impure) || (s == space_impure_typed_object)
          || (s == space_count_impure) || (s == space_closure) || (s == space_symbol)
          || (s == space_port) || (s == space_impure_record) || (s == space_weakpair)
          || (s == space_ephemeron) || (s == space_reference_array) || (s == space_pure));
}

/* Spaces whose bump areas a collection sweeps with `sweep_space` in
   "gc.c"; the others are unswept, swept through the sweep stack, or
   never a copy's target */
static inline IBOOL region_parked_space_is_swept(ISPC s) {
  return ((s <= max_sweep_space) && (s != space_new) && (s != space_immobile_impure)
          && (s != space_count_pure) && (s != space_count_impure));
}

/* The bytes of a bump area from `base` to `next` in space s that are
   not counted yet when the area is closed off: a code area's bytes are
   all delayed, and other areas' bytes in their last segment */
static inline uptr region_delayed_area_bytes(ISPC s, ptr base, ptr next) {
  uptr bytes = (uptr)next - (uptr)base;
  return (s != space_code) ? (bytes & (uptr)(bytes_per_segment - 1)) : bytes;
}

#endif
