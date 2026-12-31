/* region.c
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
#include "region-calc.h"

/* Memory regions, the region table (a component; see
   "region-gc.architecture.md" at the top of the Racket tree): a region
   owns the segments that a thread acquires while the region is the
   thread's allocation region. Regions form a tree, and a region's
   count includes its subregions'. A region is live from
   `S_region_new`, released by `S_region_release` once nothing outside
   the heap refers to its number, and free after the collection that
   follows (see `S_regions_begin_free`); free numbers are reused.

   This file owns the region fields of `S_G`; it does not request
   collections, but reports when a region goes over its limit, and its
   callers decide. */

#define REGION_IS_LIVE(r) (((r) < S_G.region_next) && (S_G.regions[r].state == REGION_LIVE))
#define REGION_IS_RELEASED(r) (((r) != 0) && ((r) < S_G.region_next) \
                               && (S_G.regions[r].state == REGION_RELEASED))

U32 S_region_new(U32 parent) {
  U32 r;
  region_info *ri;
  alloc_mutex_acquire();
  if ((parent != 0) && !REGION_IS_LIVE(parent)) S_error_abort("region_new: no such region");
  if (S_G.region_free != 0) {
    r = S_G.region_free;
    S_G.region_free = S_G.regions[r].next_free;
  } else {
    if (S_G.region_next == 0) S_G.region_next = 1;
    if (S_G.region_next >= S_G.region_capacity) {
      U32 cap = (S_G.region_capacity == 0) ? 64 : 2 * S_G.region_capacity;
      region_info *regions = malloc(cap * sizeof(region_info));
      if (regions == NULL) S_error_abort("region_new: out of memory");
      memset(regions, 0, cap * sizeof(region_info));
      if (S_G.regions != NULL) {
        memcpy(regions, S_G.regions, S_G.region_capacity * sizeof(region_info));
        free(S_G.regions);
      }
      S_G.regions = regions;
      S_G.region_capacity = cap;
    }
    /* the top bit of a region is `REGION_KEPT_BIT` in "gc.c" */
    if (S_G.region_next >= ((U32)1 << 31)) S_error_abort("region_new: too many regions");
    r = S_G.region_next++;
  }
  ri = &S_G.regions[r];
  memset(ri, 0, sizeof(region_info));
  ri->parent = parent;
  ri->seq = ++S_G.region_seq;
  ri->state = REGION_LIVE;
  S_G.regions_live += 1;
  alloc_mutex_release();
  return r;
}

/* Releases region r, whose number nothing outside the heap refers to
   any more (Racket releases a region when its handle is unreachable,
   see "rumble/memory-region.ss"); its limit no longer applies */
void S_region_release(U32 r) {
  region_info *ri;
  alloc_mutex_acquire();
  if ((r == 0) || !REGION_IS_LIVE(r)) S_error_abort("region_release: no such region");
  ri = &S_G.regions[r];
  if (ri->limit_segments != 0) {
    S_G.limited_regions -= 1;
    ri->limit_segments = 0;
    ri->trigger_segments = 0;
  }
  ri->over = 0;
  ri->state = REGION_RELEASED;
  S_G.regions_released = 1;
  alloc_mutex_release();
}

IBOOL S_region_is_live(U32 r) {
  return (r != 0) && REGION_IS_LIVE(r);
}

/* Regions that are not free, so that collections check regions */
IBOOL S_regions_exist(void) {
  return S_G.regions_live > 0;
}

/* Whether a live region has a limit, so that a region-local collection
   can happen and the collectors keep remembered sets (see `NO_REMSETS`
   in "gc.c") */
IBOOL S_regions_limited(void) {
  return S_G.limited_regions != 0;
}

/* A size for tables indexed by region (see "parking.c") */
U32 S_region_capacity(void) {
  return S_G.region_capacity;
}

/* Bytes in the segments of region r and its subregions, and their
   phantom bytes */
uptr S_region_bytes(U32 r) {
  if (!S_region_is_live(r)) return 0;
  return (S_G.regions[r].segments * bytes_per_segment) + S_G.regions[r].phantom_bytes;
}

/* Whether some region, live or released, has a segment: while none has,
   no object is in a region, and collections skip region checks (see
   `gc_dispatch` in "gcwrapper.c") */
IBOOL S_regions_have_segments(void) {
  U32 r;
  for (r = 1; r < S_G.region_next; r++)
    if ((S_G.regions[r].state != REGION_FREE) && (S_G.regions[r].segments != 0))
      return 1;
  return 0;
}

/* For reports (see `S_region_stats`): region r's parent, the bytes of the
   segments and the phantom bytes of r and its subregions, and r's limit
   in bytes (0 for none); r must be live */
U32 S_region_parent(U32 r) { return S_G.regions[r].parent; }
uptr S_region_segment_bytes(U32 r) { return S_G.regions[r].segments * bytes_per_segment; }
uptr S_region_phantom_bytes(U32 r) { return S_G.regions[r].phantom_bytes; }
uptr S_region_limit_bytes(U32 r) { return S_G.regions[r].limit_segments * bytes_per_segment; }

/* Counts n phantom bytes (negative when they go away) in generation g
   for region r, and in the totals of r and the regions above it. Like
   `S_region_add_segments`, it flags a region that goes over its limit
   outside a collection and says so. Called with the allocation mutex
   held or while collecting. */
IBOOL S_region_add_phantom(U32 r, IGEN g, iptr n) {
  IBOOL went_over = 0;
  if (r == 0) return 0;
  S_G.regions[r].phantom_gen[g] += n;
  while (r != 0) {
    region_info *ri = &S_G.regions[r];
    ri->phantom_bytes += n;
    if ((n > 0) && !S_G.region_collecting && !ri->over && region_count_triggered(ri, region_used_segments(ri))) {
      ri->over = 1;
      S_G.regions_over = 1;
      went_over = 1;
    }
    r = ri->parent;
  }
  return went_over;
}

/* At the start of a collection that copies or marks the phantom
   objects of generation g in region `top` and its subregions (all
   regions when `top` is 0): takes out their phantom bytes, which the
   collection counts again for the objects that survive, and returns
   how many bytes that was */
uptr S_regions_phantom_take(IGEN g, U32 top) {
  U32 r;
  uptr total = 0;
  for (r = 1; r < S_G.region_next; r++) {
    region_info *ri = &S_G.regions[r];
    uptr n = ri->phantom_gen[g];
    if ((n != 0) && ((top == 0) || region_in_subtree(S_G.regions, r, top))) {
      U32 a;
      ri->phantom_gen[g] = 0;
      for (a = r; a != 0; a = S_G.regions[a].parent)
        S_G.regions[a].phantom_bytes -= n;
      total += n;
    }
  }
  return total;
}

/* Collections set this, since a region's count during a collection
   includes both the original and the copied objects */
void S_regions_set_collecting(IBOOL on) {
  S_G.region_collecting = on;
}

IBOOL S_regions_collecting(void) {
  return S_G.region_collecting;
}

/* Counts n segments (negative when freed) for region r and the regions
   above it. Outside a collection, a region that goes over its limit is
   flagged, and the result says so, so that the caller requests a
   collection; during a collection, flags are set from the counts at
   its end instead (see `S_refresh_regions_over`). Called with the
   allocation mutex held or while collecting. */
IBOOL S_region_add_segments(U32 r, iptr n) {
  IBOOL went_over = 0;
  while (r != 0) {
    region_info *ri = &S_G.regions[r];
    ri->segments += n;
    if ((n > 0) && !S_G.region_collecting && !ri->over && region_count_triggered(ri, region_used_segments(ri))) {
      ri->over = 1;
      S_G.regions_over = 1;
      went_over = 1;
    }
    r = ri->parent;
  }
  return went_over;
}

/* Sets each region's flag to whether it is over its limit, and
   `S_G.regions_over` to whether any is; after each collection and
   after limits change. A region under its limit gets the count at
   which allocation flags it next (see `region_trigger_after`). */
void S_refresh_regions_over(void) {
  U32 r;
  IBOOL any = 0;
  if (S_G.limited_regions != 0) {
    for (r = 1; r < S_G.region_next; r++) {
      region_info *ri = &S_G.regions[r];
      uptr used = region_used_segments(ri);
      ri->over = region_count_over(ri, used);
      if (ri->over) any = 1;
      ri->trigger_segments = ((ri->limit_segments != 0) && !ri->over
                              ? region_trigger_after(ri->limit_segments, used)
                              : 0);
    }
  }
  S_G.regions_over = any;
}

/* Sets region r's limit, 0 for none; returns whether the region is
   over the new limit, which flags it */
IBOOL S_set_region_limit(U32 r, uptr bytes) {
  region_info *ri;
  uptr limit_segments = region_limit_segments(bytes);
  IBOOL over;
  if (!S_region_is_live(r)) S_error_abort("set_region_limit: no such region");
  alloc_mutex_acquire();
  ri = &S_G.regions[r];
  if ((ri->limit_segments == 0) != (limit_segments == 0))
    S_G.limited_regions += ((limit_segments != 0) ? 1 : -1);
  ri->limit_segments = limit_segments;
  ri->trigger_segments = 0;
  over = ri->over = region_count_over(ri, region_used_segments(ri));
  if (over) S_G.regions_over = 1;
  alloc_mutex_release();
  return over;
}

/* Whether some region is over its limit */
IBOOL S_regions_over(void) {
  return S_G.regions_over;
}

/* A region to collect: one that is over its limit while no region
   above it is, or 0 */
U32 S_first_region_over(void) {
  if (!S_G.regions_over) return 0;
  return region_topmost_over(S_G.regions, S_G.region_next);
}

IBOOL S_region_in_subtree(U32 r, U32 top) {
  return region_in_subtree(S_G.regions, r, top);
}

IBOOL S_region_created_before(U32 a, U32 b) {
  return region_created_before(S_G.regions, a, b);
}

/* Makes the next collection of generation 0 into generations 1 through
   the maximum also collect region r's older objects (see "gc.c"), if
   the remembered sets are valid; 0 for none. Returns whether it will.
   The argument is a `uptr`, because Scheme calls this function and pb
   supports only some combinations of argument and result types. */
IBOOL S_set_collect_region(uptr r) {
  if ((r != 0) && ((r != (U32)r) || !S_region_is_live((U32)r) || !S_remsets_valid() || S_G.region_collect_off
                   || !S_region_collect_supported())) {
    S_G.collect_region = 0;
    return 0;
  }
  S_G.collect_region = (U32)r;
  return 1;
}

/* The region that the next collection should collect, or 0 */
U32 S_collect_region_request(void) {
  return S_G.collect_region;
}

/* Turns region-local collection on or off (on by default); while it is
   off, `S_set_collect_region` declines, so a request to collect a
   region becomes an ordinary collection of generation 0, and a region
   that stays over its limit is left to a major collection. Scheme sets
   it through the foreign entry "(cs)set_region_collect" and reads it
   through "(cs)region_collect_enabled" (see "prim.c"), because the
   choice is one of cost and so belongs to the caller: a region-local
   collection marks the region's older objects where they are, as it
   must to keep the structures that hash on their addresses (see
   `collect_region_segments` in "gc.c"), so it frees only the segments
   of the region that hold nothing live, while a major collection
   compacts them. */
void S_set_region_collect(IBOOL on) {
  S_G.region_collect_off = !on;
}

IBOOL S_region_collect_enabled(void) {
  return !S_G.region_collect_off;
}

/* Turns region transfer in major collections on or off (on by default) */
void S_set_region_transfer(IBOOL on) {
  S_G.region_transfer = on;
}

IBOOL S_region_transfer_enabled(void) {
  return S_G.region_transfer;
}

/* Freeing released regions, at the end of a collection (see
   `S_regions_after_collection` in "region-driver.c"). A released
   region's heir is its nearest live ancestor, or region 0: the heir
   takes the region's remaining segments (and already counts them,
   since a region's count includes its subregions'), its live
   subregions, and its remembered entries. `S_regions_begin_free`
   settles the heirs and returns how many regions are released; then
   the other components move what they keep for those regions to their
   heirs, and `S_regions_end_free` frees them. */

U32 S_regions_begin_free(void) {
  U32 r, n = 0;
  if (!S_G.regions_released) return 0;
  S_G.regions_released = 0;
  /* `next_free` holds the heir until the region is free */
  for (r = 1; r < S_G.region_next; r++)
    if (S_G.regions[r].state == REGION_RELEASED) {
      S_G.regions[r].next_free = region_live_ancestor(S_G.regions, r);
      n += 1;
    }
  for (r = 1; r < S_G.region_next; r++) {
    region_info *ri = &S_G.regions[r];
    if ((ri->state == REGION_LIVE) && REGION_IS_RELEASED(ri->parent))
      ri->parent = S_G.regions[ri->parent].next_free;
  }
  return n;
}

IBOOL S_region_is_released(U32 r) {
  return REGION_IS_RELEASED(r);
}

/* The heir of a released region, and any other region itself */
U32 S_region_heir(U32 r) {
  return REGION_IS_RELEASED(r) ? S_G.regions[r].next_free : r;
}

/* The released region after r, or 0 */
U32 S_released_region_after(U32 r) {
  for (r = r + 1; r < S_G.region_next; r++)
    if (S_G.regions[r].state == REGION_RELEASED) return r;
  return 0;
}

void S_regions_end_free(void) {
  U32 r;
  for (r = 1; r < S_G.region_next; r++) {
    region_info *ri = &S_G.regions[r];
    if (ri->state == REGION_RELEASED) {
      /* the heir takes the region's phantom objects with its segments;
         its total already counts them, as for segments */
      U32 h = ri->next_free;
      if (h != 0) {
        IGEN g;
        for (g = 0; g <= static_generation; g++)
          S_G.regions[h].phantom_gen[g] += ri->phantom_gen[g];
      }
      memset(ri, 0, sizeof(region_info)); /* REGION_FREE */
      ri->next_free = S_G.region_free;
      S_G.region_free = r;
      S_G.regions_live -= 1;
    }
  }
}

/* For tests: regions that are not free, and the bound on region numbers */
U32 S_regions_live(void) {
  return S_G.regions_live;
}

U32 S_region_high_water(void) {
  return S_G.region_next;
}
