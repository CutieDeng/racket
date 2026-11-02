/* alloc.c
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

/* locally defined functions */
static void maybe_queue_fire_collector(thread_gc *tgc);

void S_alloc_init(void) {
    ISPC s; IGEN g; UINT i;

    if (S_boot_time) {
      ptr tc = TO_PTR(S_G.thread_context);

      GCDATA(tc) = TO_PTR(&S_G.main_thread_gc);
      S_G.main_thread_gc.tc = tc;

      /* reset the allocation tables */
        for (g = 0; g <= static_generation; g++) {
            S_G.bytes_of_generation[g] = 0;
            for (s = 0; s <= max_real_space; s++) {
              S_G.main_thread_gc.base_loc[g][s] = FIX(0);
              S_G.main_thread_gc.next_loc[g][s] = FIX(0);
              S_G.main_thread_gc.bytes_left[g][s] = 0;
              S_G.main_thread_gc.sweep_next[g][s] = NULL;
              S_G.bytes_of_space[g][s] = 0;
            }
        }

        /* initialize the dirty-segment lists. */
        for (i = 0; i < DIRTY_SEGMENT_LISTS; i += 1) {
          S_G.dirty_segments[i] = NULL;
        }

        S_G.collect_trip_bytes = default_collect_trip_bytes;
        S_G.g0_bytes_after_last_gc = 0;

       /* set to final value in prim.c when known */
        S_protect(&S_G.nonprocedure_code);
        S_G.nonprocedure_code = FIX(0);

        S_protect(&S_G.null_vector);
        find_room(tc, space_new, 0, type_typed_object, size_vector(0), S_G.null_vector);
        VECTTYPE(S_G.null_vector) = (0 << vector_length_offset) | type_vector;

        S_protect(&S_G.null_fxvector);
        find_room(tc, space_new, 0, type_typed_object, size_fxvector(0), S_G.null_fxvector);
        FXVECTOR_TYPE(S_G.null_fxvector) = (0 << fxvector_length_offset) | type_fxvector;

        S_protect(&S_G.null_flvector);
        find_room(tc, space_new, 0, type_typed_object, size_flvector(0), S_G.null_flvector);
        FXVECTOR_TYPE(S_G.null_flvector) = (0 << flvector_length_offset) | type_flvector;

        S_protect(&S_G.null_bytevector);
        find_room(tc, space_new, 0, type_typed_object, size_bytevector(0), S_G.null_bytevector);
        BYTEVECTOR_TYPE(S_G.null_bytevector) = (0 << bytevector_length_offset) | type_bytevector;

        S_protect(&S_G.null_string);
        find_room(tc, space_new, 0, type_typed_object, size_string(0), S_G.null_string);
        STRTYPE(S_G.null_string) = (0 << string_length_offset) | type_string;

        S_protect(&S_G.null_immutable_vector);
        find_room(tc, space_new, 0, type_typed_object, size_vector(0), S_G.null_immutable_vector);
        VECTTYPE(S_G.null_immutable_vector) = (0 << vector_length_offset) | type_vector | vector_immutable_flag;

        S_protect(&S_G.null_immutable_bytevector);
        find_room(tc, space_new, 0, type_typed_object, size_bytevector(0), S_G.null_immutable_bytevector);
        BYTEVECTOR_TYPE(S_G.null_immutable_bytevector) = (0 << bytevector_length_offset) | type_bytevector | bytevector_immutable_flag;

        S_protect(&S_G.null_immutable_string);
        find_room(tc, space_new, 0, type_typed_object, size_string(0), S_G.null_immutable_string);
        STRTYPE(S_G.null_immutable_string) = (0 << string_length_offset) | type_string | string_immutable_flag;

        S_protect(&S_G.zero_length_bignum);
        S_G.zero_length_bignum = S_bignum(tc, 0, 0);

#ifdef PORTABLE_BYTECODE
        S_protect(&S_G.foreign_callables);
        S_G.foreign_callables = Snil;
#endif
    }
}

void S_protect(ptr *p) {
    if (S_G.protect_next > max_protected)
        S_error_abort("max_protected constant too small");
    *p = snil;
    S_G.protected[S_G.protect_next++] = p;
}

void S_reset_scheme_stack(ptr tc, iptr n) {
    ptr *x; iptr m;

  /* we allow less than one_shot_headroom here for no truly justifiable
     reason */
    n = ptr_align(n + (one_shot_headroom >> 1));

    x = &STACKCACHE(tc);
    for (;;) {
        if (*x == snil) {
            if (n < default_stack_size) n = default_stack_size;
          /* stacks are untyped objects */
            find_room(tc, space_new, 0, type_untyped, n, SCHEMESTACK(tc));
            break;
        }
        if ((m = CACHEDSTACKSIZE(*x)) >= n) {
            n = m;
            SCHEMESTACK(tc) = *x;
/* if we decide to leave KEEPSMALLPUPPIES undefined permanently, we should
   rewrite this code to remove the indirect on x */
/* #define KEEPSMALLPUPPIES */
#ifdef KEEPSMALLPUPPIES
            *x = CACHEDSTACKLINK(*x);
#else
            STACKCACHE(tc) = CACHEDSTACKLINK(*x);
#endif
            break;
        }
        x = &CACHEDSTACKLINK(*x);
    }
    SCHEMESTACKSIZE(tc) = n;
    ESP(tc) = (ptr)((uptr)SCHEMESTACK(tc) + n - stack_slop);
    SFP(tc) = (ptr)SCHEMESTACK(tc);
}

ptr S_compute_bytes_allocated(ptr xg, ptr xs) {
  ptr tc = get_thread_context();
  ISPC s, smax, smin; IGEN g, gmax, gmin;
  uptr n;

  tc_mutex_acquire();
  alloc_mutex_acquire();

  gmin = (IGEN)UNFIX(xg);
  if (gmin < 0) {
    gmin = 0;
    gmax = static_generation;
  } else if (gmin == S_G.new_max_nonstatic_generation) {
   /* include virtual inhabitents too */
    gmax = S_G.max_nonstatic_generation;
  } else {
    gmax = gmin;
  }

  smin = (ISPC)(UNFIX(xs));
  smax = smin < 0 ? max_real_space : smin;
  smin = smin < 0 ? 0 : smin;

  n = 0;

  g = gmin;
  while (g <= gmax) {
    n += S_G.bytesof[g][countof_phantom];
    for (s = smin; s <= smax; s++) {
      ptr next_loc;
      uptr amt;
     /* add in bytes previously recorded */
      n += S_G.bytes_of_space[g][s];
     /* add in bytes in active segments */
      next_loc = THREAD_GC(tc)->next_loc[g][s];
      if (next_loc != FIX(0)) {
        amt = (uptr)next_loc - (uptr)THREAD_GC(tc)->base_loc[g][s];
        if (s != space_code) {
          /* don't double-count eagerly counted part */
          n += amt & (uptr)(bytes_per_segment - 1);
        } else
          n += amt;
      }
      if (s == space_data) {
        /* don't count space used for bitmaks */
        n -= S_G.bitmask_overhead[g];
      }
    }
    if (g == S_G.max_nonstatic_generation)
      g = static_generation;
    else
      g += 1;
  }

 /* subtract off bytes not allocated */
  if (gmin == 0 && smin <= space_new && space_new <= smax)
      n -= (uptr)REAL_EAP(tc) - (uptr)AP(tc);

  alloc_mutex_release();
  tc_mutex_release();
  
  return Sunsigned(n);
}

ptr S_bytes_finalized() {
  return Sunsigned(S_G.bytes_finalized);
}

/* called with alloc mutex */
static void maybe_queue_fire_collector(thread_gc *tgc) {
  if ((S_G.bytes_of_generation[0] + S_G.bytesof[0][countof_phantom]) - S_G.g0_bytes_after_last_gc >= S_G.collect_trip_bytes)
    tgc->queued_fire = 1;
}

void S_maybe_fire_collector(thread_gc *tgc) {
  if ((tgc->during_alloc == 0) && (!IS_ALLOC_MUTEX_OWNER() || IS_TC_MUTEX_OWNER())) {
    if (tgc->queued_fire) {
      tgc->queued_fire = 0;
      S_fire_collector();
    }
  }
}

/* allocation mutex must be held (or single-threaded guaranteed because collecting) */
static void close_off_segment(thread_gc *tgc, ptr old, ptr base_loc, ptr sweep_loc, ISPC s, IGEN g)
{
  if (base_loc) {
    seginfo *si;
    uptr bytes = (uptr)old - (uptr)base_loc;
    uptr n_delayed;

    /* increment bytes_allocated by the closed-off partial segment */
    if (s != space_code) {
      /* delayed count is only for the last segment */
      n_delayed = bytes & (uptr)(bytes_per_segment - 1);
    } else
      n_delayed = bytes;

    S_G.bytes_of_space[g][s] += n_delayed;
    S_G.bytes_of_generation[g] += n_delayed;

    /* lay down an end-of-segment marker */
    *(ptr*)TO_VOIDP(old) = forward_marker;

    /* in case this is during a GC, add to sweep list */
    si = SegInfo(addr_get_segment(base_loc));
    si->sweep_start = sweep_loc;
#if defined(WRITE_XOR_EXECUTE_CODE)
    si->sweep_bytes = bytes;
#endif
    si->sweep_next = tgc->sweep_next[g][s];
    tgc->sweep_next[g][s] = si;
  }
}

ptr S_find_more_gc_room(thread_gc *tgc, ISPC s, IGEN g, iptr n, ptr old) {
  iptr nsegs, seg;
  ptr new;
  iptr new_bytes;

  alloc_mutex_acquire();

  close_off_segment(tgc, old, tgc->base_loc[g][s], tgc->sweep_loc[g][s], s, g);

  tgc->during_alloc += 1;

  nsegs = (uptr)(n + allocation_segment_tail_padding + bytes_per_segment - 1) >> segment_offset_bits;

 /* block requests to minimize fragmentation and improve cache locality */
  if (s == space_code && nsegs < 16) nsegs = 16;

  /* the new segments are in the region of this bump area */
  {
    U32 saved_region = tgc->find_region;
    tgc->find_region = tgc->cursor_region[g][s];
    seg = S_find_segments(tgc, s, g, nsegs);
    tgc->find_region = saved_region;
  }
  new = build_ptr(seg, 0);

  new_bytes = nsegs * bytes_per_segment;

  tgc->base_loc[g][s] = new;
  tgc->sweep_loc[g][s] = new;
  tgc->bytes_left[g][s] = (new_bytes - n) - allocation_segment_tail_padding;
  tgc->next_loc[g][s] = (ptr)((uptr)new + n);

  if ((s != space_code) && (n >= bytes_per_segment)) {
    /* count most of the memory now, instead of waiting until the segment is closed off */
    iptr n_now = n & ~((uptr)(bytes_per_segment - 1));
    S_G.bytes_of_space[g][s] += n_now;
    S_G.bytes_of_generation[g] += n_now;
  }

#if defined(WRITE_XOR_EXECUTE_CODE)
  if (s == space_code) {
    /* Ensure allocated code segments are writable. The caller should
       already have bracketed the writes with calls to start and stop
       so there is no need for a stop here. */
    S_thread_start_code_write(tgc->tc, 0, 1, NULL, 0);
  }
#endif

  if (tgc->during_alloc == 1) maybe_queue_fire_collector(tgc);

  tgc->during_alloc -= 1;

  alloc_mutex_release();
  S_maybe_fire_collector(tgc);

  return new;
}

/* allocation mutex must be held (or single-threaded guaranteed because collecting) */
void S_close_off_thread_local_segment(ptr tc, ISPC s, IGEN g) {
  thread_gc *tgc = THREAD_GC(tc);

  close_off_segment(tgc, tgc->next_loc[g][s], tgc->base_loc[g][s], tgc->sweep_loc[g][s], s, g);

  tgc->base_loc[g][s] = (ptr)0;
  tgc->bytes_left[g][s] = 0;
  tgc->next_loc[g][s] = (ptr)0;
  tgc->sweep_loc[g][s] = (ptr)0;
  tgc->sweep_next[g][s] = NULL;
}

/* S_reset_allocation_pointer is always called with allocation mutex
   (or single-threaded guaranteed because collecting) */
/* We always allocate exactly one segment for the allocation area, since
   we can get into hot water with formerly locked objects, specifically
   symbols and impure records, that cross segment boundaries.  This allows
   us to maintain the invariant that no object crosses a segment boundary
   unless it starts on a segment boundary (and is thus at least one
   segment long).  NB.  This invariant does not apply to code objects
   since we grab large blocks of segments for them.
*/

void S_reset_allocation_pointer(ptr tc) {
  iptr seg;
  thread_gc *tgc = THREAD_GC(tc);

  tgc->during_alloc += 1;

  seg = S_find_segments(tgc, space_new, 0, 1);

  /* NB: if allocate_segments didn't already ensure we don't use the last segment
     of memory, we'd have to reject it here so cp2-alloc can avoid a carry check for
     small allocation requests, using something like this:

     if (seg == (((uptr)1 << (ptr_bits - segment_offset_bits)) - 1))
       seg = S_find_segments(THREAD_GC(tc), space_new, 0, 1);
  */

  S_G.bytes_of_space[0][space_new] += bytes_per_segment;
  S_G.bytes_of_generation[0] += bytes_per_segment;

  if (tgc->during_alloc == 1) maybe_queue_fire_collector(THREAD_GC(tc));

  AP(tc) = build_ptr(seg, 0);
  REAL_EAP(tc) = EAP(tc) = (ptr)((uptr)AP(tc) + bytes_per_segment);

  tgc->during_alloc -= 1;
}

void S_record_new_dirty_card(thread_gc *tgc, ptr *ppp, IGEN to_g) {
  uptr card = (uptr)TO_PTR(ppp) >> card_offset_bits;
  dirtycardinfo *ndc;

  alloc_mutex_acquire();
  ndc = S_G.new_dirty_cards;
  if (ndc != NULL && ndc->card == card) {
    if (to_g < ndc->youngest) ndc->youngest = to_g;
  } else {
    dirtycardinfo *next = ndc;
    find_gc_room_voidp(tgc, space_new, 0, ptr_align(sizeof(dirtycardinfo)), ndc);
    ndc->card = card;
    ndc->youngest = to_g;
    ndc->next = next;
    S_G.new_dirty_cards = ndc;
  }
  alloc_mutex_release();
}

/* allocation mutex must be held (or only one thread due to call by collector) */
FORCEINLINE void mark_segment_dirty(seginfo *si, IGEN from_g, IGEN to_g) {
  IGEN old_to_g = si->min_dirty_byte;
  if (to_g < old_to_g) {
    seginfo **pointer_to_first, *oldfirst;
    if (old_to_g != 0xff) {
      seginfo *next = si->dirty_next, **prev = si->dirty_prev;
      /* presently on some other list, so remove */
      *prev = next;
      if (next != NULL) next->dirty_prev = prev;
    }
    oldfirst = *(pointer_to_first = &DirtySegments(from_g, to_g));
    *pointer_to_first = si;
    si->dirty_prev = pointer_to_first;
    si->dirty_next = oldfirst;
    if (oldfirst != NULL) oldfirst->dirty_prev = &si->dirty_next;
    si->min_dirty_byte = to_g;
  }
}

void S_dirty_set(ptr *loc, ptr x) {
  *loc = x;
  if (!Sfixnump(x)) {
    seginfo *si = SegInfo(addr_get_segment(TO_PTR(loc)));
    if (si->use_marks) {
      /* GC must be in progress */
      if (!FIXMEDIATE(x)) {
        seginfo *t_si = SegInfo(ptr_get_segment(x));
        if (t_si->generation < si->generation)
          S_record_new_dirty_card(THREAD_GC(get_thread_context()), loc, t_si->generation);
      }
    } else {
      IGEN from_g = si->generation;
      if (from_g != 0) {
        alloc_mutex_acquire();
        si->dirty_bytes[((uptr)TO_PTR(loc) >> card_offset_bits) & ((1 << segment_card_offset_bits) - 1)] = 0;
        mark_segment_dirty(si, from_g, 0);
        alloc_mutex_release();
      }
    }
  }
}

/* Register objects allocated directly into an older generation (see
   "fasl.c"); "gc.c" sweeps the list as roots */
/* `g` is the generation the objects were allocated in; each entry
   starts with youngest 0, since a freshly read object may refer to
   anything (symbols interned during the read, externals, rtds) */
void S_young_ref_add(ptr *v, iptr n, IGEN g) {
  iptr i;
  alloc_mutex_acquire();
  if (S_G.young_ref_n + n > S_G.young_ref_cap) {
    iptr cap = (S_G.young_ref_cap == 0) ? 4096 : S_G.young_ref_cap;
    young_ref_entry *nv;
    while (S_G.young_ref_n + n > cap) cap *= 2;
    nv = realloc(S_G.young_ref, cap * sizeof(young_ref_entry));
    if (nv == NULL) S_error_abort("out of memory for the young-reference list");
    S_G.young_ref = nv;
    S_G.young_ref_cap = cap;
  }
  for (i = 0; i < n; i++) {
    S_G.young_ref[S_G.young_ref_n + i].obj = v[i];
    S_G.young_ref[S_G.young_ref_n + i].youngest = 0;
  }
  S_G.young_ref_n += n;
  if (g > S_G.young_ref_max_gen) S_G.young_ref_max_gen = g;
  alloc_mutex_release();
}

/* only called by GC, so no other thread is running */
void S_mark_card_dirty(uptr card, IGEN to_g) {
  uptr loc = card << card_offset_bits;
  uptr seg = addr_get_segment(loc);
  seginfo *si = SegInfo(seg);
  uptr cardno = card & ((1 << segment_card_offset_bits) - 1);
  if (to_g < si->dirty_bytes[cardno]) {
    si->dirty_bytes[cardno] = to_g;
    mark_segment_dirty(si, si->generation, to_g);
  }
}

/* scan remembered set from P to ENDP, transferring to dirty vector;
   allocation mutex must be held */
void S_scan_dirty(ptr *p, ptr *endp) {
  uptr this, last;
 
  last = 0;

  while (p < endp) {
    ptr loc = *p;
   /* whether building s directory or running UXLB code, the most
      common situations are that *loc is a fixnum, this == last, or loc
      is in generation 0. the generated code no longer adds elements
      to the remembered set if the RHS val is a fixnum.  the other
      checks we do here.  we don't bother looking for *loc being an
      immediate or outside the heap, nor for the generation of *loc
      being the same or older than the generation of loc, since these
      don't seem to weed out many dirty writes, and we don't want to
      waste time here on fruitless memory reads and comparisions */
    if ((this = (uptr)loc >> card_offset_bits) != last) {
      seginfo *si = SegInfo(addr_get_segment(loc));
      IGEN from_g = si->generation;
      if (from_g != 0) {
        si->dirty_bytes[((uptr)loc >> card_offset_bits) & ((1 << segment_card_offset_bits) - 1)] = 0;
        if (this >> segment_card_offset_bits != last >> segment_card_offset_bits) mark_segment_dirty(si, from_g, 0);
      }
      last = this;
    }
    p += 1;
  }
}

/* Memory regions (see "region-gc.design.md" at the top of the Racket
   tree): a region owns the segments that a thread acquires while it is
   the thread's allocation region; segments created by a collection are
   in region 0 for now */

#define REGION_IS_LIVE(r) (((r) < S_G.region_next) && (S_G.regions[r].state == REGION_LIVE))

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
   see "rumble/memory.ss"); its limit no longer applies, and the end of
   the next collection frees it */
void S_region_release(U32 r) {
  region_info *ri;
  alloc_mutex_acquire();
  if ((r == 0) || !REGION_IS_LIVE(r)) S_error_abort("region_release: no such region");
  ri = &S_G.regions[r];
  if (ri->limit_segments != 0) {
    S_G.limited_regions -= 1;
    ri->limit_segments = 0;
  }
  ri->over = 0;
  ri->state = REGION_RELEASED;
  S_G.regions_released = 1;
  alloc_mutex_release();
}

/* The nearest live region above r, or 0 */
static U32 live_ancestor(U32 r) {
  U32 p = S_G.regions[r].parent;
  while ((p != 0) && (S_G.regions[p].state != REGION_LIVE))
    p = S_G.regions[p].parent;
  return p;
}

#define REGION_IS_RELEASED(r) (((r) != 0) && (S_G.regions[r].state == REGION_RELEASED))

/* Frees the released regions, at the end of a collection while the
   other threads are stopped. A released region's heir is its nearest
   live ancestor, or region 0: the heir takes the region's remaining
   segments (and already counts them, since a region's count includes
   its subregions'), its subregions, and its remembered entries, and
   every thread closes off its bump areas in the region. When no region
   is left, threads close off all parked bump areas, so that the
   collectors that skip region checks can be used again. Closing an
   area writes an end marker, which may be in code memory. */
void S_free_released_regions(ptr tc) {
  U32 r; IGEN g; ISPC s; ptr ls;

  if (!S_G.regions_released) return;
  S_G.regions_released = 0;

  S_thread_start_code_write(tc, static_generation, 0, NULL, 0);

  /* `next_free` holds the heir until the region is free */
  for (r = 1; r < S_G.region_next; r++)
    if (S_G.regions[r].state == REGION_RELEASED)
      S_G.regions[r].next_free = live_ancestor(r);

  for (r = 1; r < S_G.region_next; r++) {
    region_info *ri = &S_G.regions[r];
    if ((ri->state == REGION_LIVE) && REGION_IS_RELEASED(ri->parent))
      ri->parent = S_G.regions[ri->parent].next_free;
  }

  for (g = 0; g <= static_generation; g++)
    for (s = 0; s <= max_real_space; s++) {
      seginfo *si;
      for (si = S_G.occupied_segments[g][s]; si != NULL; si = si->next)
        if (REGION_IS_RELEASED(si->region))
          si->region = S_G.regions[si->region].next_free;
    }

  for (ls = S_threads; ls != Snil; ls = Scdr(ls)) {
    ptr t_tc = (ptr)THREADTC(Scar(ls));
    thread_gc *t_tgc = THREAD_GC(t_tc);
    for (g = 0; g <= static_generation; g++) {
      for (s = 0; s <= max_real_space; s++) {
        U32 c = t_tgc->cursor_region[g][s];
        parked_cursors *pcs = t_tgc->gc_parked[g][s];
        if (REGION_IS_RELEASED(c)) {
          if (t_tgc->base_loc[g][s]) S_close_off_thread_local_segment(t_tc, s, g);
          t_tgc->cursor_region[g][s] = S_G.regions[c].next_free;
        }
        if (pcs != NULL) {
          U32 i, j;
          for (i = 0, j = 0; i < pcs->n; i++) {
            U32 pr = pcs->ids[i];
            parked_cursor *e = &pcs->by_region[pr];
            if (REGION_IS_RELEASED(pr)) {
              if (e->base_loc) {
                uptr bytes = (uptr)e->next_loc - (uptr)e->base_loc;
                uptr n_delayed = (s != space_code) ? (bytes & (uptr)(bytes_per_segment - 1)) : bytes;
                S_G.bytes_of_space[g][s] += n_delayed;
                S_G.bytes_of_generation[g] += n_delayed;
                *(ptr*)TO_VOIDP(e->next_loc) = forward_marker;
                e->base_loc = (ptr)0;
              }
              e->listed = 0;
            } else
              pcs->ids[j++] = pr;
          }
          pcs->n = j;
        }
      }
    }
    /* a thread does not allocate in a released region, but be safe */
    if (REGION_IS_RELEASED(t_tgc->alloc_region))
      t_tgc->alloc_region = S_G.regions[t_tgc->alloc_region].next_free;
    if (REGION_IS_RELEASED(t_tgc->find_region))
      t_tgc->find_region = S_G.regions[t_tgc->find_region].next_free;
  }

  for (r = 1; r < S_G.region_next; r++) {
    region_info *ri = &S_G.regions[r];
    if (ri->state == REGION_RELEASED) {
      region_remset *rs = ri->remset;
      U32 heir = ri->next_free;
      if (rs != NULL) {
        /* pointers into the region now point into the heir */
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
      }
      memset(ri, 0, sizeof(region_info)); /* REGION_FREE */
      ri->next_free = S_G.region_free;
      S_G.region_free = r;
      S_G.regions_live -= 1;
    }
  }

  if (S_G.regions_live == 0) {
    for (ls = S_threads; ls != Snil; ls = Scdr(ls)) {
      thread_gc *t_tgc = THREAD_GC(THREADTC(Scar(ls)));
      for (g = 1; g <= static_generation; g++) S_close_parked_cursors(t_tgc, g);
    }
  }

  S_thread_end_code_write(tc, static_generation, 0, NULL, 0);
}

/* For tests: regions that are not free, and the bound on region numbers */
U32 S_regions_live(void) {
  return S_G.regions_live;
}

U32 S_region_high_water(void) {
  return S_G.region_next;
}

/* Bytes in the segments of region r and its subregions */
uptr S_region_bytes(U32 r) {
  if ((r == 0) || !REGION_IS_LIVE(r)) return 0;
  return S_G.regions[r].segments * bytes_per_segment;
}

/* Counts n segments (negative when freed) for region r and the regions
   above it. Outside a collection, a region that goes over its limit is
   flagged, and the thread that acquired the segment requests a
   collection, which checks the flag (see "rumble/memory.ss"). During a
   collection, a region's count includes both the original and the
   copied objects, so the flags are set from the counts at its end
   instead (see `S_refresh_regions_over`). Called with the allocation
   mutex held or while collecting. */
void S_region_add_segments(thread_gc *tgc, U32 r, iptr n) {
  while (r != 0) {
    region_info *ri = &S_G.regions[r];
    ri->segments += n;
    if ((n > 0) && !S_G.region_collecting && (ri->limit_segments != 0)
        && (ri->segments > ri->limit_segments) && !ri->over) {
      ri->over = 1;
      S_G.regions_over = 1;
      tgc->queued_fire = 1;
    }
    r = ri->parent;
  }
}

/* Sets each region's flag to whether it is over its limit, and
   `S_G.regions_over` to whether any is; called at the end of each
   collection and after limits change */
void S_refresh_regions_over(void) {
  U32 r;
  IBOOL any = 0;
  if (S_G.limited_regions != 0) {
    for (r = 1; r < S_G.region_next; r++) {
      region_info *ri = &S_G.regions[r];
      ri->over = ((ri->limit_segments != 0) && (ri->segments > ri->limit_segments));
      if (ri->over) any = 1;
    }
  }
  S_G.regions_over = any;
}

/* Sets region r's limit, 0 for none; a region already over the new
   limit is flagged and requests a collection */
void S_set_region_limit(U32 r, uptr bytes) {
  region_info *ri;
  uptr limit_segments;
  if ((r == 0) || !REGION_IS_LIVE(r)) S_error_abort("set_region_limit: no such region");
  alloc_mutex_acquire();
  ri = &S_G.regions[r];
  limit_segments = (bytes + bytes_per_segment - 1) >> segment_offset_bits;
  if ((bytes != 0) && (limit_segments == 0)) limit_segments = 1;
  if ((ri->limit_segments == 0) != (limit_segments == 0))
    S_G.limited_regions += ((limit_segments != 0) ? 1 : -1);
  ri->limit_segments = limit_segments;
  ri->over = ((limit_segments != 0) && (ri->segments > limit_segments));
  if (ri->over) {
    S_G.regions_over = 1;
    THREAD_GC(get_thread_context())->queued_fire = 1;
  }
  alloc_mutex_release();
  S_maybe_fire_collector(THREAD_GC(get_thread_context()));
}

/* Remembered sets (see "region-gc.design.md", §16.3). Called while
   collecting, by one thread. */

static region_remset *get_remset(U32 r) {
  region_info *ri = &S_G.regions[r];
  if (ri->remset == NULL) {
    ri->remset = malloc(sizeof(region_remset));
    if (ri->remset == NULL) S_error_abort("remset: out of memory");
    memset(ri->remset, 0, sizeof(region_remset));
  }
  return ri->remset;
}

#define REMSET_HASH(card, cap) ((uptr)((card) * (uptr)0x9E3779B97F4A7C15ULL) & ((cap) - 1))

static void remset_insert_card(region_remset *rs, uptr card) {
  uptr i = REMSET_HASH(card, rs->cards_cap);
  while (rs->cards[i] != 0) {
    if (rs->cards[i] == card) return;
    i = (i + 1) & (rs->cards_cap - 1);
  }
  rs->cards[i] = card;
  rs->cards_n += 1;
}

void S_remset_add_card(U32 r, uptr card) {
  region_remset *rs = get_remset(r);
  if (2 * (rs->cards_n + 1) > rs->cards_cap) {
    uptr old_cap = rs->cards_cap, i;
    uptr *old = rs->cards;
    rs->cards_cap = (old_cap == 0) ? 64 : 2 * old_cap;
    rs->cards = malloc(rs->cards_cap * sizeof(uptr));
    if (rs->cards == NULL) S_error_abort("remset: out of memory");
    memset(rs->cards, 0, rs->cards_cap * sizeof(uptr));
    rs->cards_n = 0;
    for (i = 0; i < old_cap; i++)
      if (old[i] != 0) remset_insert_card(rs, old[i]);
    if (old != NULL) free(old);
  }
  remset_insert_card(rs, card);
}

void S_remset_add_object(U32 r, ptr p) {
  region_remset *rs = get_remset(r);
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

/* Empties every remembered set, as a full collection rebuilds them */
void S_remsets_clear(void) {
  U32 r;
  for (r = 1; r < S_G.region_next; r++) {
    region_remset *rs = S_G.regions[r].remset;
    if (rs != NULL) {
      if (rs->cards != NULL) memset(rs->cards, 0, rs->cards_cap * sizeof(uptr));
      rs->cards_n = 0;
      rs->objects_n = 0;
    }
  }
}

/* For tests and measurements: cards and objects in region r's set,
   and whether the sets are valid */
uptr S_region_remset_cards(U32 r) {
  if ((r == 0) || (r >= S_G.region_next) || (S_G.regions[r].remset == NULL)) return 0;
  return S_G.regions[r].remset->cards_n;
}

uptr S_region_remset_objects(U32 r) {
  if ((r == 0) || (r >= S_G.region_next) || (S_G.regions[r].remset == NULL)) return 0;
  return S_G.regions[r].remset->objects_n;
}

IBOOL S_remsets_valid(void) {
  return S_G.remsets_valid;
}

/* Makes the next collection of generation 0 into generations 1 through
   the maximum also collect region r's older objects (see "gc.c"), if
   the remembered sets are valid; 0 for none. Returns whether it will. */
IBOOL S_set_collect_region(U32 r) {
  if ((r != 0) && (!REGION_IS_LIVE(r) || !S_G.remsets_valid || S_G.region_collect_off)) {
    S_G.collect_region = 0;
    return 0;
  }
  S_G.collect_region = r;
  return 1;
}

/* Whether region r is region `top` or one of its subregions */
IBOOL S_region_in_subtree(U32 r, U32 top) {
  while (r != 0) {
    if (r == top) return 1;
    r = S_G.regions[r].parent;
  }
  return 0;
}

/* A region that is over its limit while no region above it is, the
   earliest created if there are several, or 0 */
U32 S_first_region_over(void) {
  U32 r, best = 0;
  if (!S_G.regions_over) return 0;
  for (r = 1; r < S_G.region_next; r++) {
    region_info *ri = &S_G.regions[r];
    if ((ri->state == REGION_LIVE) && ri->over) {
      U32 p = ri->parent;
      while ((p != 0) && !S_G.regions[p].over) p = S_G.regions[p].parent;
      if ((p == 0) && ((best == 0) || (ri->seq < S_G.regions[best].seq)))
        best = r;
    }
  }
  return best;
}

/* Turns region-local collection on or off (on by default), for measurements */
void S_set_region_collect(IBOOL on) {
  S_G.region_collect_off = !on;
}

/* Turns region transfer in major collections on or off (on by default) */
void S_set_region_transfer(IBOOL on) {
  S_G.region_transfer = on;
}

/* Whether some region is over its limit */
IBOOL S_regions_over(void) {
  return S_G.regions_over;
}

U32 S_allocation_region(void) {
  return THREAD_GC(get_thread_context())->alloc_region;
}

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

/* Switches the current thread's allocation region. The current
   allocation area is parked, so that switching back to its region
   resumes it; Racket threads in different regions take turns on a
   thread, so a switch happens at each such turn. Each region has at
   most one parked area per thread, so memory set aside is at most a
   segment per region and thread; a collection drops all parked areas,
   since they are in generation 0. */
void S_set_allocation_region(U32 r) {
  ptr tc = get_thread_context();
  thread_gc *tgc = THREAD_GC(tc);
  uptr ap, eap, real_eap;
  parked_area *e;

  if ((r != 0) && !REGION_IS_LIVE(r)) S_error_abort("set_allocation_region: no such region");
  if (tgc->alloc_region == r) return;

  alloc_mutex_acquire();

  if (tgc->parked_areas_cap < S_G.region_capacity) {
    U32 cap = S_G.region_capacity;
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
  S_maybe_fire_collector(tgc);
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

  if (pcs->cap < S_G.region_capacity) {
    U32 cap = S_G.region_capacity;
    pcs->by_region = grow_region_table(pcs->by_region, pcs->cap, cap, sizeof(parked_cursor));
    pcs->ids = grow_region_table(pcs->ids, pcs->cap, cap, sizeof(U32));
    pcs->cap = cap;
  }

  return pcs;
}

/* Spaces whose bump areas a collection sweeps with `sweep_space` in
   "gc.c"; the others are unswept, swept through the sweep stack, or
   never a copy's target */
#define parked_space_is_swept(s) (((s) <= max_sweep_space) && ((s) != space_new) \
                                  && ((s) != space_immobile_impure)             \
                                  && ((s) != space_count_pure) && ((s) != space_count_impure))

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
    if (S_G.region_collecting && (sl != nl) && parked_space_is_swept(s)) {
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
  if (e->base_loc) {
    tgc->base_loc[g][s] = e->base_loc;
    tgc->next_loc[g][s] = e->next_loc;
    tgc->sweep_loc[g][s] = e->next_loc;
    tgc->bytes_left[g][s] = e->bytes_left;
    if (g == tgc->orig_g) tgc->orig_next_loc[s] = e->orig_next_loc;
    e->base_loc = (ptr)0;
  } else {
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
   of `tgc` in generation g: each gets an end-of-segment marker and has
   its bytes counted. Called with the allocation mutex held or while
   collecting. */
void S_close_parked_cursors(thread_gc *tgc, IGEN g) {
  ISPC s; U32 i;
  for (s = 0; s <= max_real_space; s++) {
    parked_cursors *pcs = tgc->gc_parked[g][s];
    if (pcs != NULL) {
      for (i = 0; i < pcs->n; i++) {
        parked_cursor *e = &pcs->by_region[pcs->ids[i]];
        if (e->base_loc) {
          uptr bytes = (uptr)e->next_loc - (uptr)e->base_loc;
          uptr n_delayed = (s != space_code) ? (bytes & (uptr)(bytes_per_segment - 1)) : bytes;
          S_G.bytes_of_space[g][s] += n_delayed;
          S_G.bytes_of_generation[g] += n_delayed;
          *(ptr*)TO_VOIDP(e->next_loc) = forward_marker;
          e->base_loc = (ptr)0;
        }
        e->listed = 0;
      }
      pcs->n = 0;
      pcs->nranges = 0;
    }
  }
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
        if (e->base_loc && S_region_in_subtree(pcs->ids[k], r)) {
          uptr bytes = (uptr)e->next_loc - (uptr)e->base_loc;
          uptr n_delayed = (s != space_code) ? (bytes & (uptr)(bytes_per_segment - 1)) : bytes;
          S_G.bytes_of_space[g][s] += n_delayed;
          S_G.bytes_of_generation[g] += n_delayed;
          *(ptr*)TO_VOIDP(e->next_loc) = forward_marker;
          e->base_loc = (ptr)0;
        }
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

/* S_scan_remembered_set is called from generated machine code when there
 * is insufficient room for a remembered set addition.
 */

void S_scan_remembered_set(void) {
  ptr tc = get_thread_context();
  uptr ap, eap, real_eap;

  alloc_mutex_acquire();

  ap = (uptr)AP(tc);
  eap = (uptr)EAP(tc);
  real_eap = (uptr)REAL_EAP(tc);

  S_scan_dirty(TO_VOIDP(eap), TO_VOIDP(real_eap));
  eap = real_eap;

  if (eap - ap > alloc_waste_maximum) {
    AP(tc) = (ptr)ap;
    EAP(tc) = (ptr)eap;
  } else {
    uptr bytes = eap - ap;
    S_G.bytes_of_space[0][space_new] -= bytes;
    S_G.bytes_of_generation[0] -= bytes;
    S_reset_allocation_pointer(tc);
  }

  alloc_mutex_release();
  S_maybe_fire_collector(THREAD_GC(tc));
}

/* S_get_more_room is called from generated machine code when there is
 * insufficient room for an allocation.  ap has already been incremented
 * by the size of the object and xp is a (typed) pointer to the value of
 * ap before the allocation attempt.  xp must be set to a new object of
 * the appropriate type and size.
 */

void S_get_more_room(void) {
  ptr tc = get_thread_context();
  ptr xp; uptr ap, type, size;

  xp = XP(tc);
  type = TYPEBITS(xp);
  if ((type_untyped != 0) && (type == 0)) type = type_untyped;
  ap = (uptr)UNTYPE(xp, type);
  size = (uptr)((iptr)AP(tc) - (iptr)ap);

  XP(tc) = S_get_more_room_help(tc, ap, type, size);
}

ptr S_get_more_room_help(ptr tc, uptr ap, uptr type, uptr size) {
  ptr x; uptr eap, real_eap;

  eap = (uptr)EAP(tc);
  real_eap = (uptr)REAL_EAP(tc);

  alloc_mutex_acquire();

  S_scan_dirty(TO_VOIDP(eap), TO_VOIDP(real_eap));
  eap = real_eap;

  if (eap - ap >= size) {
    x = TYPE(ap, type);
    ap += size;
    if (eap - ap > alloc_waste_maximum) {
      AP(tc) = (ptr)ap;
      EAP(tc) = (ptr)eap;
    } else {
      uptr bytes = eap - ap;
      S_G.bytes_of_space[0][space_new] -= bytes;
      S_G.bytes_of_generation[0] -= bytes;
      S_reset_allocation_pointer(tc);
    }
  } else if (eap - ap > alloc_waste_maximum) {
    AP(tc) = (ptr)ap;
    EAP(tc) = (ptr)eap;
    find_room(tc, space_new, 0, type, size, x);
  } else {
    uptr bytes = eap - ap;
    S_G.bytes_of_space[0][space_new] -= bytes;
    S_G.bytes_of_generation[0] -= bytes;
    S_reset_allocation_pointer(tc);
    ap = (uptr)AP(tc);
    if (size + alloc_waste_maximum <= (uptr)EAP(tc) - ap) {
      x = TYPE(ap, type);
      AP(tc) = (ptr)(ap + size);
    } else {
      find_room(tc, space_new, 0, type, size, x);
    }
  }

  alloc_mutex_release();
  S_maybe_fire_collector(THREAD_GC(tc));

  return x;
}

ptr S_list_bits_ref(ptr p) {
  seginfo *si = SegInfo(ptr_get_segment(p));

  if (si->list_bits) {
    int bit_pos = (segment_bitmap_index(p) & 0x7);
    return FIX((si->list_bits[segment_bitmap_byte(p)] >> bit_pos) & list_bits_mask);
  } else
    return FIX(0);
}

void S_list_bits_set(ptr p, iptr bits) {
  seginfo *si = SegInfo(ptr_get_segment(p));

  /* This function includes potential races when writing list bits.
     If a race loses bits, that's ok, as long as it's unlikely. */

  if (!si->list_bits) {
    void *list_bits;
    ptr tc = get_thread_context();

    if (si->generation == 0)
      newspace_find_room_voidp(tc, ptr_align(segment_bitmap_bytes), list_bits);
    else
      find_room_voidp(tc, space_data, si->generation, ptr_align(segment_bitmap_bytes), list_bits);

    memset(list_bits, 0, segment_bitmap_bytes);

    /* A store fence is needed here to make sure `list_bits` is zeroed
       for everyone who sees it. On x86, TSO takes care of that
       ordering already. */
    STORE_FENCE();

    /* beware: racy write here */
    si->list_bits = list_bits;
  }

  /* beware: racy read+write here */
  si->list_bits[segment_bitmap_byte(p)] |= segment_bitmap_bits(p, bits);
}

ptr S_cons_in(ptr tc, ISPC s, IGEN g, ptr car, ptr cdr) {
    ptr p;

    find_room(tc, s, g, type_pair, size_pair, p);
    INITCAR(p) = car;
    INITCDR(p) = cdr;
    return p;
}

ptr Scons(ptr car, ptr cdr) {
    ptr tc = get_thread_context();
    ptr p;

    newspace_find_room(tc, type_pair, size_pair, p);
    INITCAR(p) = car;
    INITCDR(p) = cdr;
    return p;
}

ptr S_ephemeron_cons_in(IGEN gen, ptr car, ptr cdr) {
  ptr p;
  ptr tc = get_thread_context();

  find_room(tc, space_ephemeron, gen, type_pair, size_ephemeron, p);
  INITCAR(p) = car;
  INITCDR(p) = cdr;
  EPHEMERONPREVREF(p) = 0;
  EPHEMERONNEXT(p) = 0;

  return p;
}

ptr S_box2(ptr ref, IBOOL immobile) {
    ptr tc = get_thread_context();
    ptr p;

    if (immobile)
      find_room(tc, space_immobile_impure, 0, type_typed_object, size_box, p);
    else
      newspace_find_room(tc, type_typed_object, size_box, p);
    BOXTYPE(p) = type_box;
    INITBOXREF(p) = ref;
    return p;
}

ptr Sbox(ptr ref) {
    return S_box2(ref, 0);
}

ptr S_symbol(ptr name) {
    ptr tc = get_thread_context();
    ptr p;

    newspace_find_room(tc, type_symbol, size_symbol, p);
  /* changes here should be reflected in the oblist collection code in gc.c */
    INITSYMVAL(p) = sunbound;
    INITSYMCODE(p,S_G.nonprocedure_code);
    INITSYMPLIST(p) = snil;
    INITSYMSPLIST(p) = snil;
    INITSYMNAME(p) = name;
    INITSYMHASH(p) = Sfalse;
    return p;
}

ptr S_rational(ptr n, ptr d) {
    if (d == FIX(1)) return n;
    else {
        ptr tc = get_thread_context();
        ptr p;

        newspace_find_room(tc, type_typed_object, size_ratnum, p);
        RATTYPE(p) = type_ratnum;
        RATNUM(p) = n;
        RATDEN(p) = d;
        return p;
    }
}

ptr S_tlc(ptr keyval, ptr ht, ptr next) {
    ptr tc = get_thread_context();
    ptr p;

    newspace_find_room(tc, type_typed_object, size_tlc, p);
    TLCTYPE(p) = type_tlc;
    INITTLCKEYVAL(p) = keyval;
    INITTLCHT(p) = ht;
    INITTLCNEXT(p) = next;
    return p;
}

ptr S_vector_in(ptr tc, ISPC s, IGEN g, iptr n) {
    ptr p; iptr d;

    if (n == 0) return S_G.null_vector;

    if ((uptr)n >= maximum_vector_length)
        S_error("", "invalid vector size request");

    d = size_vector(n);
    find_room(tc, s, g, type_typed_object, d, p);
    VECTTYPE(p) = (n << vector_length_offset) | type_vector;
    return p;
}

ptr S_vector(iptr n) {
    ptr tc;
    ptr p; iptr d;

    if (n == 0) return S_G.null_vector;

    if ((uptr)n >= maximum_vector_length)
        S_error("", "invalid vector size request");

    tc = get_thread_context();

    d = size_vector(n);
    newspace_find_room(tc, type_typed_object, d, p);
    VECTTYPE(p) = (n << vector_length_offset) | type_vector;
    return p;
}

ptr S_fxvector(iptr n) {
    ptr tc;
    ptr p; iptr d;

    if (n == 0) return S_G.null_fxvector;

    if ((uptr)n > (uptr)maximum_fxvector_length)
        S_error("", "invalid fxvector size request");

    tc = get_thread_context();

    d = size_fxvector(n);
    newspace_find_room(tc, type_typed_object, d, p);
    FXVECTOR_TYPE(p) = (n << fxvector_length_offset) | type_fxvector;
    return p;
}

ptr S_flvector(iptr n) {
    ptr tc;
    ptr p; iptr d;

    if (n == 0) return S_G.null_flvector;

    if ((uptr)n > (uptr)maximum_flvector_length)
        S_error("", "invalid flvector size request");

    tc = get_thread_context();

    d = size_flvector(n);
    newspace_find_room(tc, type_typed_object, d, p);
    FLVECTOR_TYPE(p) = (n << flvector_length_offset) | type_flvector;
    return p;
}

ptr S_bytevector(iptr n) {
  return S_bytevector2(get_thread_context(), n, space_new);
}

ptr S_bytevector2(ptr tc, iptr n, ISPC spc) {
    ptr p; iptr d;

    if (n == 0) return S_G.null_bytevector;

    if ((uptr)n > (uptr)maximum_bytevector_length)
        S_error("", "invalid bytevector size request");

    d = size_bytevector(n);
    if (spc != space_new)
      find_room(tc, spc, 0, type_typed_object, d, p);
    else
      newspace_find_room(tc, type_typed_object, d, p);
    BYTEVECTOR_TYPE(p) = (n << bytevector_length_offset) | type_bytevector;
    return p;
}

ptr S_null_immutable_vector(void) {
  ptr tc = get_thread_context();
  ptr v;
  find_room(tc, space_new, 0, type_typed_object, size_vector(0), v);
  VECTTYPE(v) = (0 << vector_length_offset) | type_vector | vector_immutable_flag;
  return v;
}

ptr S_null_immutable_bytevector(void) {
  ptr tc = get_thread_context();
  ptr v;
  find_room(tc, space_new, 0, type_typed_object, size_bytevector(0), v);
  VECTTYPE(v) = (0 << bytevector_length_offset) | type_bytevector | bytevector_immutable_flag;
  return v;
}

ptr S_null_immutable_string(void) {
  ptr tc = get_thread_context();
  ptr v;
  find_room(tc, space_new, 0, type_typed_object, size_string(0), v);
  VECTTYPE(v) = (0 << string_length_offset) | type_string | string_immutable_flag;
  return v;
}

static ptr stencil_vector(uptr type, uptr mask) {
  ptr tc;
  ptr p;
  iptr d;
  iptr n;

  if (mask >= ((uptr)1 << stencil_vector_mask_bits))
    S_error("", "invalid stencil vector mask request");

  n = Spopcount(mask);
  tc = get_thread_context();

  d = size_stencil_vector(n);
  newspace_find_room(tc, type_typed_object, d, p);
  VECTTYPE(p) = (mask << stencil_vector_mask_offset) | type;
  return p;
}

ptr S_stencil_vector(uptr mask) {
  return stencil_vector(type_stencil_vector, mask);
}

ptr S_system_stencil_vector(uptr mask) {
  return stencil_vector(type_sys_stencil_vector, mask);
}

ptr S_record(iptr n) {
    ptr tc = get_thread_context();
    ptr p;

    newspace_find_room(tc, type_typed_object, n, p);
    return p;
}

ptr Srecord_type(ptr r) {
  return RECORDINSTTYPE(r);
}

ptr Srecord_type_parent(ptr rtd) {
  return rtd_parent(rtd);
}

uptr Srecord_type_size(ptr rtd) {
  return UNFIX(RECORDDESCSIZE(rtd));
}

int Srecord_type_uniformp(ptr rtd) {
  return RECORDDESCPM(rtd) == FIX(-1);
}

ptr S_closure(ptr cod, iptr n) {
    ptr tc = get_thread_context();
    ptr p; iptr d;

    d = size_closure(n);
    newspace_find_room(tc, type_closure, d, p);
    CLOSENTRY(p) = cod;
    return p;
}

ptr S_mkcontinuation(ISPC s, IGEN g, ptr nuate, ptr stack, iptr length, iptr clength, ptr link,
                     ptr ret, ptr winders, ptr attachments) {
    ptr p;
    ptr tc = get_thread_context();

    find_room(tc, s, g, type_closure, size_continuation, p);
    CLOSENTRY(p) = nuate;
    CONTSTACK(p) = stack;
    CONTLENGTH(p) = length;
    CONTCLENGTH(p) = clength;
    CONTLINK(p) = link;
    CONTRET(p) = ret;
    CONTWINDERS(p) = winders;
    CONTATTACHMENTS(p) = attachments;
    return p;
}

ptr Sflonum(double x) {
    ptr tc = get_thread_context();
    ptr p;

    newspace_find_room(tc, type_flonum, size_flonum, p);
    FLODAT(p) = x;
    return p;
}

ptr S_inexactnum(double rp, double ip) {
    ptr tc = get_thread_context();
    ptr p;

    newspace_find_room(tc, type_typed_object, size_inexactnum, p);
    INEXACTNUM_TYPE(p) = type_inexactnum;
    INEXACTNUM_REAL_PART(p) = rp;
    INEXACTNUM_IMAG_PART(p) = ip;
    return p;
}

ptr S_thread(ptr tc) {
    ptr p;

    find_room(tc, space_new, 0, type_typed_object, size_thread, p);
    TYPEFIELD(p) = (ptr)type_thread;
    THREADTC(p) = (uptr)tc;
    return p;
}

ptr S_exactnum(ptr a, ptr b) {
    ptr tc = get_thread_context();
    ptr p;

    newspace_find_room(tc, type_typed_object, size_exactnum, p);
    EXACTNUM_TYPE(p) = type_exactnum;
    EXACTNUM_REAL_PART(p) = a;
    EXACTNUM_IMAG_PART(p) = b;
    return p;
}

/* S_string returns a new string of length n.  If s is not NULL, it is
 * copied into the new string.  If n < 0, then s must be non-NULL,
 * and the length of s (by strlen) determines the length of the string */
ptr S_string(const char *s, iptr n) {
    ptr tc;
    ptr p; iptr d;
    iptr i;

    if (n < 0) n = strlen(s);

    if (n == 0) return S_G.null_string;

    if ((uptr)n > (uptr)maximum_string_length)
        S_error("", "invalid string size request");

    tc = get_thread_context();

    d = size_string(n);
    newspace_find_room(tc, type_typed_object, d, p);
    STRTYPE(p) = (n << string_length_offset) | type_string;

  /* fill the string with valid characters */
    i = 0;

  /* first copy input string, if any */
    if (s != (char *)NULL) {
      while (i != n && *s != 0) {
        Sstring_set(p, i, *s++);
        i += 1;
      }
    }

  /* fill remaining slots with nul */
    while (i != n) {
      Sstring_set(p, i, 0);
      i += 1;
    }

    return p;
}

ptr Sstring_utf8(const char *s, iptr n) {
  const char* u8;
  iptr cc, d, i, n8;
  ptr p, tc;

  if (n < 0) n = strlen(s);

  if (n == 0) return S_G.null_string;

  /* determine code point count cc */
  u8 = s;
  n8 = n;
  cc = 0;
  while (n8 > 0) {
    unsigned char b1 = *(const unsigned char*)u8++;
    n8--;
    cc++;
    if ((b1 & 0x80) == 0)
      ;
    else if ((b1 & 0x40) == 0)
      ;
    else if ((b1 & 0x20) == 0) {
      if ((n8 >= 1) && ((*u8 & 0xc0) == 0x80)) {
        u8++;
        n8--;
      }
    } else if ((b1 & 0x10) == 0) {
      if ((n8 >= 1) && ((*u8 & 0xc0) == 0x80)) {
        u8++;
        n8--;
        if ((n8 >= 1) && ((*u8 & 0xc0) == 0x80)) {
          u8++;
          n8--;
        }
      }
    } else if ((b1 & 0x08) == 0) {
      if ((n8 >= 1) && ((*u8 & 0xc0) == 0x80)) {
        u8++;
        n8--;
        if ((n8 >= 1) && ((*u8 & 0xc0) == 0x80)) {
          u8++;
          n8--;
          if ((n8 >= 1) && ((*u8 & 0xc0) == 0x80)) {
            u8++;
            n8--;
          }
        }
      }
    }
  }

  if ((uptr)cc > (uptr)maximum_string_length)
    S_error("", "invalid string size request");

  tc = get_thread_context();
  d = size_string(cc);
  newspace_find_room(tc, type_typed_object, d, p);
  STRTYPE(p) = (cc << string_length_offset) | type_string;

  /* fill the string */
  u8 = s;
  n8 = n;
  i = 0;
  while (n8 > 0) {
    unsigned char b1 = *u8++;
    int c = 0xfffd;
    n8--;
    if ((b1 & 0x80) == 0)
      c = b1;
    else if ((b1 & 0x40) == 0)
      ;
    else if ((b1 & 0x20) == 0) {
      unsigned char b2;
      if ((n8 >= 1) && (((b2 = *u8) & 0xc0) == 0x80)) {
        int x = ((b1 & 0x1f) << 6) | (b2 & 0x3f);
        u8++;
        n8--;
        if (x >= 0x80)
          c = x;
      }
    } else if ((b1 & 0x10) == 0) {
      unsigned char b2;
      if ((n8 >= 1) && (((b2 = *u8) & 0xc0) == 0x80)) {
        unsigned char b3;
        u8++;
        n8--;
        if ((n8 >= 1) && (((b3 = *u8) & 0xc0) == 0x80)) {
          int x = ((b1 & 0x0f) << 12) | ((b2 & 0x3f) << 6) | (b3 & 0x3f);
          u8++;
          n8--;
          if ((x >= 0x800) && ((x < 0xd800) || (x > 0xdfff)))
            c = x;
        }
      }
    } else if ((b1 & 0x08) == 0) {
      unsigned char b2;
      if ((n8 >= 1) && (((b2 = *u8) & 0xc0) == 0x80)) {
        unsigned char b3;
        u8++;
        n8--;
        if ((n8 >= 1) && (((b3 = *u8) & 0xc0) == 0x80)) {
          unsigned char b4;
          u8++;
          n8--;
          if ((n8 >= 1) && (((b4 = *u8) & 0xc0) == 0x80)) {
            int x = ((b1 & 0x07) << 18) | ((b2 & 0x3f) << 12) | ((b3 & 0x3f) << 6) | (b4 & 0x3f);
            u8++;
            n8--;
            if ((x >= 0x10000) && (x <= 0x10ffff))
              c = x;
          }
        }
      }
    }
    Sstring_set(p, i++, c);
  }
  return p;
}

ptr S_bignum(ptr tc, iptr n, IBOOL sign) {
    ptr p; iptr d;

    if ((uptr)n > (uptr)maximum_bignum_length)
        S_error("", "invalid bignum size request");

    /* for anything that allocates bignums, make sure scheduling fuel is consumed */
    USE_TRAP_FUEL(tc, n);

    d = size_bignum(n);
    newspace_find_room(tc, type_typed_object, d, p);
    BIGTYPE(p) = (uptr)n << bignum_length_offset | sign << bignum_sign_offset | type_bignum;
    return p;
}

ptr S_code(ptr tc, iptr type, iptr n) {
    ptr p; iptr d;

    if ((uptr)n > (uptr)most_positive_fixnum)
        S_error("", "invalid code size request");

    d = size_code(n);
    find_room(tc, space_code, 0, type_typed_object, d, p);
    CODETYPE(p) = type;
    CODELEN(p) = n;
  /* we record the code modification here, even though we haven't
     even started modifying the code yet, since we always create
     and fill the code object within a critical section. */
    S_record_code_mod(tc, (uptr)TO_PTR(&CODEIT(p,0)), (uptr)n);
    return p;
}

ptr S_relocation_table(iptr n) {
    ptr tc = get_thread_context();
    ptr p; iptr d;

    if ((uptr)n > (uptr)most_positive_fixnum)
        S_error("", "invalid relocation table size request");

    d = size_reloc_table(n);
    newspace_find_room(tc, type_untyped, d, p);
    RELOCSIZE(p) = n;
    return p;
}

ptr S_weak_cons(ptr car, ptr cdr) {
  ptr tc = get_thread_context();
  return S_cons_in(tc, space_weakpair, 0, car, cdr);
}

ptr S_phantom_bytevector(uptr sz) {
    ptr tc = get_thread_context();
    ptr p;

    newspace_find_room(tc, type_typed_object, size_phantom, p);

    PHANTOMTYPE(p) = type_phantom;
    PHANTOMLEN(p) = 0;

    S_phantom_bytevector_adjust(p, sz);

    return p;
}

void S_phantom_bytevector_adjust(ptr ph, uptr new_sz) {
  ptr tc = get_thread_context();
  uptr old_sz = PHANTOMLEN(ph);
  seginfo *si;
  IGEN g;

  tc_mutex_acquire();

  si = SegInfo(ptr_get_segment(ph));
  g = si->generation;

  S_G.bytesof[g][countof_phantom] += (new_sz - old_sz);
  S_adjustmembytes(new_sz - old_sz);
  PHANTOMLEN(ph) = new_sz;

  maybe_queue_fire_collector(THREAD_GC(tc));

  tc_mutex_release();

  S_maybe_fire_collector(THREAD_GC(tc));
}
