/* region-driver.c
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

/* Memory regions, the driver (see "region-gc.architecture.md" at the
   top of the Racket tree): the entry points from Scheme that involve
   more than one component or may request a collection, and the region
   steps around each collection. The components are "region.c" (the
   region table), "remset.c" (remembered sets), and "parking.c" (parked
   areas); only Scheme (through "prim.c") and `S_gc` in "gcwrapper.c"
   call this file. */

/* (cs)set_allocation_region: starting an area in the new region can
   acquire a segment that takes the region over its limit */
void S_set_allocation_region(U32 r) {
  ptr tc = get_thread_context();
  S_switch_allocation_region(tc, r);
  S_maybe_fire_collector(THREAD_GC(tc));
}

/* (cs)region_stats, for `dump-memory-stats`: #f when region r is not
   live, and otherwise a vector of its parent, the bytes of its segments
   and its phantom bytes (both including its subregions'), its limit in
   bytes (0 for none), and the cards and objects in its remembered set */
ptr S_region_stats(U32 r) {
  ptr v;
  if ((r == 0) || !S_region_is_live(r)) return Sfalse;
  v = S_vector(6);
  INITVECTIT(v, 0) = Sunsigned(S_region_parent(r));
  INITVECTIT(v, 1) = Sunsigned(S_region_segment_bytes(r));
  INITVECTIT(v, 2) = Sunsigned(S_region_phantom_bytes(r));
  INITVECTIT(v, 3) = Sunsigned(S_region_limit_bytes(r));
  INITVECTIT(v, 4) = Sunsigned(S_region_remset_cards(r));
  INITVECTIT(v, 5) = Sunsigned(S_region_remset_objects(r));
  return v;
}

/* (cs)set_region_limit: a region that is over its new limit requests a
   collection right away */
void S_region_limit(U32 r, uptr bytes) {
  thread_gc *tgc = THREAD_GC(get_thread_context());
  if (S_set_region_limit(r, bytes)) {
    tgc->queued_fire = 1;
    S_maybe_fire_collector(tgc);
  }
}

/* Before a collection, while the other threads are stopped. While
   regions exist but none has a segment, no object is in a region, and
   the collector skips region checks (see `gc_dispatch` in
   "gcwrapper.c"), which keeps no remembered sets, parked areas, or
   cursors of regions: those are emptied first. The empty sets are
   valid, since nothing can refer to a region until one acquires a
   segment again; the collection after that checks regions, and its
   dirty sweep covers the references that the mutator made to the new
   objects meanwhile. */
void S_regions_before_collection(void) {
  if (S_regions_exist() && !S_regions_have_segments()) {
    ptr tc = get_thread_context();
    ptr ls;
    S_remsets_clear();
    S_remsets_set_valid(1);
    /* closing a bump area writes an end marker, which may be in code
       memory */
    S_thread_start_code_write(tc, static_generation, 0, NULL, 0);
    for (ls = S_threads; ls != Snil; ls = Scdr(ls))
      S_parking_forget_regions((ptr)THREADTC(Scar(ls)));
    S_thread_end_code_write(tc, static_generation, 0, NULL, 0);
  }
  S_parking_collection_mode(1);
  S_regions_set_collecting(1);
}

/* Frees the regions released since the last collection: the segment
   table, each thread's parked areas, and the remembered sets move what
   they keep for those regions to their heirs (see "region.c"), and then
   the numbers are free. When no region is left, threads close off all
   parked areas, so that collections can skip region checks again. */
static void free_released_regions(ptr tc) {
  U32 r;
  ptr ls;

  if (S_regions_begin_free() == 0) return;

  /* closing a bump area writes an end marker, which may be in code
     memory */
  S_thread_start_code_write(tc, static_generation, 0, NULL, 0);

  S_segments_to_heirs();
  for (ls = S_threads; ls != Snil; ls = Scdr(ls))
    S_parked_forget_released((ptr)THREADTC(Scar(ls)));
  for (r = S_released_region_after(0); r != 0; r = S_released_region_after(r))
    S_remset_release(r, S_region_heir(r));
  S_regions_end_free();

  if (!S_regions_exist()) {
    /* the collectors that skip region checks do not keep the pending
       remembered-set entries up to date (see "remset.c") */
    S_remsets_clear();
    for (ls = S_threads; ls != Snil; ls = Scdr(ls)) {
      thread_gc *t_tgc = THREAD_GC(THREADTC(Scar(ls)));
      IGEN g;
      for (g = 1; g <= static_generation; g++) S_close_parked_cursors(t_tgc, g);
    }
  }

  S_thread_end_code_write(tc, static_generation, 0, NULL, 0);
}

/* At the end of a collection, while the other threads are stopped */
void S_regions_after_collection(ptr tc) {
  S_parking_collection_mode(0);
  S_regions_set_collecting(0);
  (void)S_set_collect_region(0); /* a request applies to one collection */
  free_released_regions(tc);
  S_refresh_regions_over();
}
