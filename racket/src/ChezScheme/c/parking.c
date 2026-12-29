/* parking.c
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

/* Memory regions, the parked areas of each thread (a component; see
   "region-gc.architecture.md" at the top of the Racket tree): a
   thread allocates in one region at a time, and a collection copies
   into one region at a time per space and generation; switching
   regions parks the current area, so that switching back resumes it
   instead of starting a segment. Tables are indexed by region.

   This file owns the region fields of `thread_gc`: `alloc_region`,
   `find_region` (the region of segments that the thread acquires,
   which `S_find_more_gc_room` sets for a moment), `cursor_region`, and
   the parked tables. It does not request collections. */

/* Grows a region-indexed table to cover all regions */
static void *grow_region_table(void *old, U32 old_cap, U32 cap, size_t elt) {
  void *t = malloc(cap * elt);
  if (t == NULL) S_error_abort("memory regions: out of memory");
  memset(t, 0, cap * elt);
  if (old != NULL) {
    memcpy(t, old, old_cap * elt);
    free(old);
  }
  return t;
}

/* Switches thread `tc`'s allocation region. The current allocation
   area is parked, so that switching back to its region resumes it;
   Racket threads in different regions take turns on a thread, so a
   switch happens at each such turn. Each region has at most one parked
   area per thread, so memory set aside is at most a segment per region
   and thread; a collection drops all parked areas, since they are in
   generation 0. Starting an area can acquire a segment, which can ask
   for a collection (see `S_set_allocation_region`). */
void S_switch_allocation_region(ptr tc, U32 r) {
  thread_gc *tgc = THREAD_GC(tc);
  uptr ap, eap, real_eap;
  parked_area *e;

  if ((r != 0) && !S_region_is_live(r)) S_error_abort("set_allocation_region: no such region");
  if (tgc->alloc_region == r) return;

  alloc_mutex_acquire();

  if (tgc->parked_areas_cap < S_region_capacity()) {
    U32 cap = S_region_capacity();
    tgc->parked_areas = grow_region_table(tgc->parked_areas, tgc->parked_areas_cap, cap, sizeof(parked_area));
    tgc->parked_area_ids = grow_region_table(tgc->parked_area_ids, tgc->parked_areas_cap, cap, sizeof(U32));
    tgc->parked_areas_cap = cap;
  }

  ap = (uptr)AP(tc);
  eap = (uptr)EAP(tc);
  real_eap = (uptr)REAL_EAP(tc);

  /* the remembered set lives at the end of the allocation area */
  S_scan_dirty(TO_VOIDP(eap), TO_VOIDP(real_eap));
  eap = real_eap;

  /* park the current area, if there is one */
  if (ap != 0) {
    e = &tgc->parked_areas[tgc->alloc_region];
    e->ap = (ptr)ap;
    e->real_eap = (ptr)eap;
    if (!e->listed) {
      e->listed = 1;
      tgc->parked_area_ids[tgc->parked_areas_n++] = tgc->alloc_region;
    }
  }

  tgc->alloc_region = r;
  tgc->find_region = r;

  /* resume a parked area of the new region, or start a new one */
  e = &tgc->parked_areas[r];
  if (e->ap != 0) {
    AP(tc) = e->ap;
    EAP(tc) = REAL_EAP(tc) = e->real_eap;
    e->ap = (ptr)0;
  } else
    S_reset_allocation_pointer(tc);

  alloc_mutex_release();
}

U32 S_allocation_region(void) {
  return THREAD_GC(get_thread_context())->alloc_region;
}

/* Sets the region of segments that `tgc` acquires, for a moment;
   returns the old one */
U32 S_swap_find_region(thread_gc *tgc, U32 r) {
  U32 old = tgc->find_region;
  tgc->find_region = r;
  return old;
}

/* A new thread allocates in no region and has no parked areas; a
   `thread_gc` that is not `fresh` comes from a thread that exited and
   keeps its (empty) tables */
void S_parking_init_thread(thread_gc *tgc, IBOOL fresh) {
  IGEN g; ISPC s;
  for (g = 0; g <= static_generation; g++)
    for (s = 0; s <= max_real_space; s++) {
      if (fresh) tgc->gc_parked[g][s] = NULL;
      tgc->cursor_region[g][s] = 0;
    }
  if (fresh) {
    tgc->parked_areas = NULL;
    tgc->parked_area_ids = NULL;
    tgc->parked_areas_cap = 0;
  }
  tgc->parked_areas_n = 0;
  tgc->alloc_region = 0;
  tgc->find_region = 0;
  tgc->orig_g = 0xff;
}

/* Segments that a collection acquires are in region 0, whichever
   thread's context they are acquired for (copies go to their regions'
   bump areas through `cursor_region` instead) */
void S_parking_collection_mode(IBOOL collecting) {
  ptr ls;
  for (ls = S_threads; ls != Snil; ls = Scdr(ls)) {
    thread_gc *t_tgc = THREAD_GC(THREADTC(Scar(ls)));
    t_tgc->find_region = (collecting ? 0 : t_tgc->alloc_region);
  }
}

/* Drops all parked allocation areas of `tgc`, as a collection and a
   thread's exit do */
void S_drop_parked_areas(thread_gc *tgc) {
  U32 i;
  for (i = 0; i < tgc->parked_areas_n; i++) {
    parked_area *e = &tgc->parked_areas[tgc->parked_area_ids[i]];
    e->ap = (ptr)0;
    e->listed = 0;
  }
  tgc->parked_areas_n = 0;
}

static parked_cursors *get_parked_cursors(thread_gc *tgc, ISPC s, IGEN g) {
  parked_cursors *pcs = tgc->gc_parked[g][s];

  if (pcs == NULL) {
    pcs = malloc(sizeof(parked_cursors));
    if (pcs == NULL) S_error_abort("memory regions: out of memory");
    memset(pcs, 0, sizeof(parked_cursors));
    tgc->gc_parked[g][s] = pcs;
  }

  if (pcs->cap < S_region_capacity()) {
    U32 cap = S_region_capacity();
    pcs->by_region = grow_region_table(pcs->by_region, pcs->cap, cap, sizeof(parked_cursor));
    pcs->ids = grow_region_table(pcs->ids, pcs->cap, cap, sizeof(U32));
    pcs->cap = cap;
  }

  return pcs;
}

/* Gives a parked bump area an end marker and counts its delayed bytes,
   as `S_close_off_thread_local_segment` does for a current one */
static void close_parked_cursor(parked_cursor *e, ISPC s, IGEN g) {
  uptr n_delayed = region_delayed_area_bytes(s, e->base_loc, e->next_loc);
  S_G.bytes_of_space[g][s] += n_delayed;
  S_G.bytes_of_generation[g] += n_delayed;
  *(ptr*)TO_VOIDP(e->next_loc) = forward_marker;
  e->base_loc = (ptr)0;
}

/* Makes parked area `e` the current bump area for space s and
   generation g; the current one is already parked or closed off */
static void resume_parked_cursor(thread_gc *tgc, parked_cursor *e, ISPC s, IGEN g) {
  tgc->base_loc[g][s] = e->base_loc;
  tgc->next_loc[g][s] = e->next_loc;
  tgc->sweep_loc[g][s] = e->next_loc;
  tgc->bytes_left[g][s] = e->bytes_left;
  if (g == tgc->orig_g) tgc->orig_next_loc[s] = e->orig_next_loc;
  e->base_loc = (ptr)0;
}

/* Makes region r's bump area current for space s and generation g. The
   current area is parked, so that objects of interleaved regions (as
   when a collection copies two regions' lists node by node) share
   their segments instead of each starting one. During a collection,
   the parked area's unswept part goes to the table's `ranges`, which
   `sweep_space_parked` in "gc.c" sweeps; a resumed area starts
   unswept-free. */
void S_switch_cursor_region(thread_gc *tgc, U32 r, ISPC s, IGEN g) {
  parked_cursors *pcs;
  parked_cursor *e;
  U32 c = tgc->cursor_region[g][s];

  alloc_mutex_acquire();

  pcs = get_parked_cursors(tgc, s, g);

  if (tgc->base_loc[g][s]) {
    ptr sl = tgc->sweep_loc[g][s], nl = tgc->next_loc[g][s];
    e = &pcs->by_region[c];
    e->base_loc = tgc->base_loc[g][s];
    e->next_loc = nl;
    e->bytes_left = tgc->bytes_left[g][s];
    if (g == tgc->orig_g) e->orig_next_loc = tgc->orig_next_loc[s];
    if (!e->listed) {
      e->listed = 1;
      pcs->ids[pcs->n++] = c;
    }
    if (S_regions_collecting() && (sl != nl) && region_parked_space_is_swept(s)) {
      if (pcs->nranges == pcs->ranges_cap) {
        uptr cap = (pcs->ranges_cap == 0) ? 64 : 2 * pcs->ranges_cap;
        ptr *ranges = malloc(2 * cap * sizeof(ptr));
        if (ranges == NULL) S_error_abort("memory regions: out of memory");
        if (pcs->ranges != NULL) {
          memcpy(ranges, pcs->ranges, 2 * pcs->nranges * sizeof(ptr));
          free(pcs->ranges);
        }
        pcs->ranges = ranges;
        pcs->ranges_cap = cap;
      }
      pcs->ranges[2 * pcs->nranges] = sl;
      pcs->ranges[2 * pcs->nranges + 1] = nl;
      pcs->nranges += 1;
    }
  }

  e = &pcs->by_region[r];
  if (e->base_loc)
    resume_parked_cursor(tgc, e, s, g);
  else {
    tgc->base_loc[g][s] = (ptr)0;
    tgc->bytes_left[g][s] = 0;
    tgc->next_loc[g][s] = (ptr)0;
    tgc->sweep_loc[g][s] = (ptr)0;
    if (g == tgc->orig_g) tgc->orig_next_loc[s] = (ptr)0;
  }
  tgc->cursor_region[g][s] = r;

  alloc_mutex_release();
}

/* Applies `S_close_off_thread_local_segment` to all parked bump areas
   of `tgc` in space s and generation g: each gets an end-of-segment
   marker and has its bytes counted. Called with the allocation mutex
   held or while collecting. */
void S_close_parked_space_cursors(thread_gc *tgc, ISPC s, IGEN g) {
  parked_cursors *pcs = tgc->gc_parked[g][s];
  if (pcs != NULL) {
    U32 i;
    for (i = 0; i < pcs->n; i++) {
      parked_cursor *e = &pcs->by_region[pcs->ids[i]];
      if (e->base_loc) close_parked_cursor(e, s, g);
      e->listed = 0;
    }
    pcs->n = 0;
    pcs->nranges = 0;
  }
}

/* The same for all spaces of generation g */
void S_close_parked_cursors(thread_gc *tgc, IGEN g) {
  ISPC s;
  for (s = 0; s <= max_real_space; s++)
    S_close_parked_space_cursors(tgc, s, g);
}

/* Closes off the parked bump areas of region r and its subregions in
   generations 1 and older, before a collection of their segments */
void S_close_parked_region(thread_gc *tgc, U32 r) {
  IGEN g; ISPC s;
  for (g = 1; g <= static_generation; g++) {
    for (s = 0; s <= max_real_space; s++) {
      parked_cursors *pcs = tgc->gc_parked[g][s];
      U32 k;
      if (pcs == NULL) continue;
      for (k = 0; k < pcs->n; k++) {
        parked_cursor *e = &pcs->by_region[pcs->ids[k]];
        if (e->base_loc && S_region_in_subtree(pcs->ids[k], r))
          close_parked_cursor(e, s, g);
      }
    }
  }
}

/* Prepares the parked bump areas of `tgc` in generations above
   `max_cg` for a collection into `max_tg`, the way "gc.c" prepares
   the current bump areas: areas that do not take new objects get
   end-of-segment markers for dirty sweeping, and areas in `max_tg`
   record their `orig_next_loc`. The lists drop resumed entries. */
void S_prepare_parked_cursors(thread_gc *tgc, IGEN max_cg, IGEN max_tg) {
  IGEN g; ISPC s; U32 i, j;
  tgc->orig_g = max_tg;
  for (g = max_cg + 1; g <= static_generation; g++) {
    for (s = 0; s <= max_real_space; s++) {
      parked_cursors *pcs = tgc->gc_parked[g][s];
      if (pcs != NULL) {
        for (i = 0, j = 0; i < pcs->n; i++) {
          U32 r = pcs->ids[i];
          parked_cursor *e = &pcs->by_region[r];
          if (e->base_loc) {
            pcs->ids[j++] = r;
            /* a marker stops dirty sweeping of the area's segment when
               the area is not resumed during the collection; the
               `orig_next_loc` stops it otherwise */
            *(ptr*)TO_VOIDP(e->next_loc) = forward_marker;
            e->orig_next_loc = (g == max_tg) ? e->next_loc : (ptr)0;
          } else
            e->listed = 0;
        }
        pcs->n = j;
        pcs->nranges = 0;
      }
    }
  }
}

/* The bound for dirty sweeping of a segment of region r in space s
   and generation g (see `sweep_dirty` in "gc.c") from a parked area,
   or 0 if r has no parked area there */
ptr S_parked_dirty_bound(thread_gc *tgc, IGEN g, ISPC s, U32 r) {
  parked_cursors *pcs = tgc->gc_parked[g][s];
  parked_cursor *e;
  if ((pcs == NULL) || (r >= pcs->cap)) return (ptr)0;
  e = &pcs->by_region[r];
  if (!e->base_loc) return (ptr)0;
  return (g == tgc->orig_g) ? e->orig_next_loc : e->next_loc;
}

/* Takes out an unswept range of a parked area of space s and
   generation g, if there is one (see `sweep_space_parked` in "gc.c") */
IBOOL S_parked_take_range(thread_gc *tgc, IGEN g, ISPC s, ptr *sl, ptr *nl) {
  parked_cursors *pcs = tgc->gc_parked[g][s];
  if ((pcs == NULL) || (pcs->nranges == 0)) return 0;
  pcs->nranges -= 1;
  *sl = pcs->ranges[2 * pcs->nranges];
  *nl = pcs->ranges[2 * pcs->nranges + 1];
  return 1;
}

/* Steps through the parked areas of space s and generation g: starting
   with `*i` at 0, each call gives the next area's start and end and
   returns 1, or returns 0 after the last one */
IBOOL S_parked_area(thread_gc *tgc, IGEN g, ISPC s, U32 *i, ptr *base, ptr *next) {
  parked_cursors *pcs = tgc->gc_parked[g][s];
  if (pcs == NULL) return 0;
  while (*i < pcs->n) {
    parked_cursor *e = &pcs->by_region[pcs->ids[*i]];
    *i += 1;
    if (e->base_loc) {
      *base = e->base_loc;
      *next = e->next_loc;
      return 1;
    }
  }
  return 0;
}

/* Bytes in parked bump areas of `tgc` in generation g */
uptr S_parked_cursor_bytes(thread_gc *tgc, IGEN g) {
  ISPC s; U32 i; uptr sz = 0;
  for (s = 0; s <= max_real_space; s++) {
    parked_cursors *pcs = tgc->gc_parked[g][s];
    if (pcs != NULL) {
      for (i = 0; i < pcs->n; i++) {
        parked_cursor *e = &pcs->by_region[pcs->ids[i]];
        if (e->base_loc) sz += (uptr)e->next_loc - (uptr)e->base_loc;
      }
    }
  }
  return sz;
}

/* While no region has a segment, the collectors skip region checks (see
   `S_regions_before_collection`), so thread `tc` keeps no region state
   for them: parked bump areas are closed off, and every cursor names
   region 0. A current area of another region cannot exist then, since
   it would be in a segment of that region, but one is closed off, too.
   Called while the other threads are stopped, inside a code-write
   window, since an area can be in code memory. */
void S_parking_forget_regions(ptr tc) {
  thread_gc *tgc = THREAD_GC(tc);
  IGEN g; ISPC s;
  for (g = 0; g <= static_generation; g++) {
    S_close_parked_cursors(tgc, g);
    for (s = 0; s <= max_real_space; s++) {
      if (tgc->cursor_region[g][s] != 0) {
        if (tgc->base_loc[g][s]) S_close_off_thread_local_segment(tc, s, g);
        tgc->cursor_region[g][s] = 0;
      }
    }
  }
}

/* Thread `tc` forgets the released regions (see "region.c"): it closes
   off its current and parked bump areas in them, and a region field
   that names one names its heir instead. Called while the other
   threads are stopped, inside a code-write window, since an area can
   be in code memory. */
void S_parked_forget_released(ptr tc) {
  thread_gc *tgc = THREAD_GC(tc);
  IGEN g; ISPC s;
  for (g = 0; g <= static_generation; g++) {
    for (s = 0; s <= max_real_space; s++) {
      U32 c = tgc->cursor_region[g][s];
      parked_cursors *pcs = tgc->gc_parked[g][s];
      if (S_region_is_released(c)) {
        U32 h = S_region_heir(c);
        if (tgc->base_loc[g][s]) S_close_off_thread_local_segment(tc, s, g);
        tgc->cursor_region[g][s] = h;
        /* the heir's parked area becomes current: a region's area is
           current or parked, never both, and the dirty sweep in "gc.c"
           takes the end of a region's area from the current area when
           the cursor names the region, so an empty current area must
           mean that the region has no area */
        if ((pcs != NULL) && (h < pcs->cap) && pcs->by_region[h].base_loc)
          resume_parked_cursor(tgc, &pcs->by_region[h], s, g);
      }
      if (pcs != NULL) {
        U32 i, j;
        for (i = 0, j = 0; i < pcs->n; i++) {
          U32 pr = pcs->ids[i];
          parked_cursor *e = &pcs->by_region[pr];
          if (S_region_is_released(pr)) {
            if (e->base_loc) close_parked_cursor(e, s, g);
            e->listed = 0;
          } else
            pcs->ids[j++] = pr;
        }
        pcs->n = j;
      }
    }
  }
  /* a thread does not allocate in a released region, but be safe */
  tgc->alloc_region = S_region_heir(tgc->alloc_region);
  tgc->find_region = S_region_heir(tgc->find_region);
}
