/* types.h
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

/* C datatypes (mostly defined in equates.h or scheme.h)
 *    ptr: scheme object: (void *) on most platforms
 *   uptr: unsigned integer sizeof(uptr) == sizeof(ptr): typically unsigned long
 *   iptr: signed integer sizeof(uptr) == sizeof(ptr): typically long
 *     I8: 8-bit signed integer: typically char
 *    I16: 16-bit signed integer: typically short
 *    I32: 32-bit signed integer: typically int
 *    U32: 32-bit unsigned integer: typically unsigned int
 *    I64: 64-bit signed integer: typically long long
 *    U64: 64-bit unsigned integer: typically unsigned long long
 *  bigit: unsigned integer sizeof(bigit)*8 == bigit_bits
 *  bigit: unsigned integer sizeof(bigit)*8 == bigit_bits
 */

#if (bigit_bits == 32)
typedef U32 bigit;
typedef U64 bigitbigit;
typedef I32 ibigit;
typedef I64 ibigitbigit;
#endif

/* C signed/unsigned conventions:
 *  signed/unsigned distinction is felt in comparisons with zero, right
 *  shifts, multiplies, and divides.
 *
 *  general philosophy is to avoid surprises by using signed quantities,
 *  with a few exceptions.
 *
 *  use unsigned whenever shifting right.  ANSI C >> is undefined for
 *  negative numbers.  if arithmetic shift is desired, divide by the
 *  appropriate power of two and hope that the C compiler generates a
 *  shift instruction.
 *
 *  cast to uptr for ptr address computations.  this is really necessary
 *  only when shifting addresses, but we do it all the time since
 *  addresses are inherently unsigned values.
 *
 *  however, use signed (usually iptr) for lengths and array indices.
 *  this allows base cases like i < 0 when working backward from the end
 *  to the front of an array.  using uptr would give a slightly larger
 *  range in theory, but not in practice.
 */

/* documentary names for ints and unsigned ints */
typedef int INT;            /* honest-to-goodness C int */
typedef unsigned int UINT;  /* honest-to-goodness C unsigned int */
typedef int ITYPE;          /* ptr types */
typedef int ISPC;           /* storage manager spaces */
typedef int IGEN;           /* storage manager generations */
typedef int IDIRTYBYTE;     /* storage manager dirty bytes */
typedef int IBOOL;          /* int used exclusively as a boolean */
typedef int ICHAR;          /* int used exclusively as a character */
typedef int IFASLCODE;      /* fasl type codes */

#if (BUFSIZ < 4096)
#define SBUFSIZ 4096
#else
#define SBUFSIZ BUFSIZ
#endif

#define ALREADY_PTR(p) (p)

/* inline allocation --- no mutex required */
/* find room allocates n bytes in space s and generation g into
 * destination x, tagged with ty, punting to find_more_room if
 * no space is left in the current segment.  n is assumed to be
 * an integral multiple of the object alignment. */
#define find_gc_room_T(tgc, s, g, t, n, T, x) do {         \
    thread_gc *TGC = tgc;                                  \
    iptr N_BYTES = n;                                      \
    ptr X = TGC->next_loc[g][s];                           \
    TGC->next_loc[g][s] = (ptr)((uptr)X + N_BYTES);        \
    if ((TGC->bytes_left[g][s] -= (n)) < 0) X = S_find_more_gc_room(tgc, s, g, N_BYTES, X); \
    (x) = T(TYPE(X, t));                                   \
  } while(0)

/* allocation in memory region r: a thread's bump area for space s and
   generation g is in one region at a time (`cursor_region`), so the
   area is switched when an object goes to another region */
#define find_gc_room_rgn_T(tgc, r, s, g, t, n, T, x) do {  \
    thread_gc *TGCR = tgc;                                  \
    U32 RR = r;                                             \
    if (TGCR->cursor_region[g][s] != RR) S_switch_cursor_region(TGCR, RR, s, g); \
    find_gc_room_T(TGCR, s, g, t, n, T, x);                 \
  } while(0)

/* the mutator allocates in the thread's region; a collection's own
   objects (other than copies) are in region 0 */
#define find_room(tc, s, g, t, n, x) find_gc_room_rgn_T(THREAD_GC(tc), THREAD_GC(tc)->find_region, s, g, t, n, ALREADY_PTR, x)
#define find_gc_room(tgc, s, g, t, n, x) find_gc_room_rgn_T(tgc, 0, s, g, t, n, ALREADY_PTR, x)
#define find_gc_room_rgn(tgc, r, s, g, t, n, x) find_gc_room_rgn_T(tgc, r, s, g, t, n, ALREADY_PTR, x)
#define find_room_voidp(tc, s, g, n, x) find_gc_room_rgn_T(THREAD_GC(tc), THREAD_GC(tc)->find_region, s, g, type_untyped, n, TO_VOIDP, x)
/* memory in an older generation that only C refers to (list bits,
   symbol-table buckets) is in region 0: a region-local collection
   frees a region's segments of older generations, and nothing would
   copy such memory out of them */
#define find_room_voidp_untraced(tc, s, g, n, x) find_gc_room_rgn_T(THREAD_GC(tc), 0, s, g, type_untyped, n, TO_VOIDP, x)
#define find_gc_room_voidp(tgc, s, g, n, x) find_gc_room_rgn_T(tgc, 0, s, g, type_untyped, n, TO_VOIDP, x)

/* new-space inline allocation --- no mutex required */
/* Like `find_room`, but always `space_new` and generation 0,
   so using the same bump pointer as most new allocation */
#define newspace_find_room_T(tc, t, n, T, x) do {     \
  ptr _tc = tc;\
  uptr _ap = (uptr)AP(_tc);\
  if ((uptr)n > ((uptr)EAP(_tc) - _ap)) {\
    ptr _hp = S_get_more_room_help(_tc, _ap, t, n); \
    (x) = T(_hp);                       \
  } else {\
    (x) = T(TYPE(_ap,t));                       \
    AP(_tc) = (ptr)(_ap + n);\
  }\
 } while(0)

#define newspace_find_room(tc, t, n, x) newspace_find_room_T(tc, t, n, ALREADY_PTR, x)
#define newspace_find_room_voidp(tc, n, x) newspace_find_room_T(tc, type_untyped, n, TO_VOIDP, x)

#ifndef NO_PRESERVE_FLONUM_EQ
# define PRESERVE_FLONUM_EQ
#endif

/* size of protected array used to store roots for the garbage collector */
#define max_protected 100

#define build_ptr(s,o) ((ptr)(((uptr)(s) << segment_offset_bits) | (uptr)(o)))
#define addr_get_segment(p) ((uptr)(p) >> segment_offset_bits)
#define ptr_get_segment(p) (((uptr)(p) + typemod - 1) >> segment_offset_bits)

#define segment_bitmap_bytes      (bytes_per_segment >> (log2_ptr_bytes+3))
#define segment_bitmap_index(p)   ((((uptr)(p) + (typemod-1)) & ~(typemod-1) & (bytes_per_segment - 1)) >> log2_ptr_bytes)
#define segment_bitmap_byte(p)    (segment_bitmap_index(p) >> 3)
#define segment_bitmap_bits(p, b) ((uptr)(b) << (segment_bitmap_index(p) & 0x7))
#define segment_bitmap_bit(p)     segment_bitmap_bits(p,1)

#define SPACE(p) SegmentSpace(ptr_get_segment(p))
#define GENERATION(p) SegmentGeneration(ptr_get_segment(p))
#define OLDSPACE(p) SegmentOldSpace(ptr_get_segment(p))

#define ptr_align(size) (((size)+byte_alignment-1) & ~(byte_alignment-1))

#define MUST_MARK_INFINITY 3

/* The inlined implementation of primitives like `weak-pair?`
   rely on the first two fields of `seginfo`: */
/* On a 32-bit host, gcc and clang align a 64-bit `ptr` of the portable
   bytecode machine on 4 bytes in a struct, so the union below would line
   `dirty_bytes` up with `ptr` only for some sets of the fields before it
   (see the `dirty_bytes` check in "scheme.c"); this aligns it in any case */
#if defined(PORTABLE_BYTECODE) && (defined(__GNUC__) || defined(__clang__))
# define PB_DIRTY_BYTES_ALIGN __attribute__((aligned(sizeof(ptr))))
#else
# define PB_DIRTY_BYTES_ALIGN
#endif

typedef struct _seginfo {
  unsigned char space;                      /* space the segment is in */
  unsigned char generation;                 /* generation the segment is in */
  unsigned char old_space : 1;              /* set during GC to indcate space being collected */
  unsigned char use_marks : 1;              /* set during GC to indicate space to mark in place instead of copy */
  unsigned char sorted : 1;                 /* sorted indicator */
  unsigned char has_triggers : 1;           /* set if trigger_ephemerons or trigger_guardians is set */
  unsigned char must_mark : 2;              /* a form of locking, where 3 counts as "infinite" */
  unsigned char xfer_out : 1;               /* set during GC when an object moved from here to another region */
  unsigned char remset_pending : 1;         /* noted for the remembered sets (see "remset.c") */
  octet min_dirty_byte;                     /* dirty byte for full segment, effectively min(dirty_bytes) */
  /* `region` is the memory region that owns the segment, 0 for none.
     Scheme code reads `list_bits` at offset `ptr_bytes` (see
     "cmacros.ss"), so where `ptr_bytes` is 8 `region` goes in the
     padding before it, and elsewhere after it. */
#if ptr_bytes == 8
  U32 region;
#endif
  octet *list_bits;                         /* for `$list-bits-ref` and `$list-bits-set!` */
#if ptr_bytes != 8
  U32 region;
#endif
  uptr number;                              /* the segment number */
#ifdef PTHREADS
  struct thread_gc *creator;                /* for GC parallelism; might not have an active thread, unless old_space */
#endif
  struct _chunkinfo *chunk;                 /* the chunk this segment belongs to */
  struct _seginfo *next;                    /* pointer to the next seginfo (used in occupied_segments and unused_segs) */
  struct _seginfo *sweep_next;              /* next in list of segments allocated during GC => need to sweep */
  ptr sweep_start;                          /* address within segment to start sweep */
#if defined(WRITE_XOR_EXECUTE_CODE)
  iptr sweep_bytes;                         /* total number of bytes starting at the segment's base */
#endif
  struct _seginfo **dirty_prev;             /* pointer to the next pointer on the previous seginfo in the DirtySegments list */
  struct _seginfo *dirty_next;              /* pointer to the next seginfo on the DirtySegments list */
  ptr trigger_ephemerons;                   /* ephemerons to re-check if object in segment is copied out */
  ptr trigger_guardians;                    /* guardians to re-check if object in segment is copied out */
  octet *marked_mask;                       /* bitmap of live objects for a segment in "compacting" mode */
  uptr marked_count;                        /* number of marked bytes in segment */
#ifdef PRESERVE_FLONUM_EQ
  octet *forwarded_flonums;                 /* bitmap of flonums whose payload is a forwarding pointer */
#endif
  octet *counting_mask;                     /* bitmap of counting roots during a GC */
  octet *measured_mask;                     /* bitmap of objects that have been measured */
#ifdef PORTABLE_BYTECODE
# ifndef PTHREADS
  void *encorage_alignment;                 /* hack for 32-bit systems that align 64-bit values on 4 bytes */
# endif
  union { ptr force_alignment;    
#endif
  octet dirty_bytes[cards_per_segment];     /* one dirty byte per card */
#ifdef PORTABLE_BYTECODE
  } PB_DIRTY_BYTES_ALIGN;
#endif
} seginfo;

typedef struct _chunkinfo {
  void *addr;                               /* chunk starting address */
  iptr base;                                /* first segment */
  iptr bytes;                               /* size in bytes */
  iptr segs;                                /* size in segments */
  iptr nused_segs;                          /* number of segments currently in use */
  struct _chunkinfo **prev;                 /* pointer to previous chunk's next */
  struct _chunkinfo *next;                  /* next chunk */
  struct _seginfo *unused_segs;             /* list of unused segments */
  struct _seginfo sis[0];                   /* one seginfo per segment */
} chunkinfo;

#ifdef segment_t2_bits
typedef struct _t1table {
  seginfo *t1[1<<segment_t1_bits];         /* table first to reduce access cost */
  iptr refcount;                           /* refcount last, since it's rarely accessed */
} t1table;
#ifdef segment_t3_bits
typedef struct _t2table {
  t1table *t2[1<<segment_t2_bits];         /* table first to reduce access cost */
  iptr refcount;                           /* refcount last, since it's rarely accessed */
} t2table;
#endif /* segment_t3_bits */
#endif /* segment_t2_bits */

/* CHUNK_POOLS determines the number of bins into which find_segment sorts chunks with
   varying lengths of empty segment chains.  it must be at least 1. */
#define PARTIAL_CHUNK_POOLS 8

/* dirty list table is conceptually a two-dimensional gen x gen table,
   but we use only the to_g entries for 0..from_g - 1.  say
   static_generation were 5 instead of 255, we don't need the 'X'
   entries in the table below, and they would clutter up our cache lines:

                     to_g
          0     1     2     3     4     5
       +-----+-----+-----+-----+-----+-----+
    0  |  X  |  X  |  X  |  X  |  X  |  X  |
       +-----+-----+-----+-----+-----+-----+
    1  |     |  X  |  X  |  X  |  X  |  X  |
       +-----+-----+-----+-----+-----+-----+
    2  |     |     |  X  |  X  |  X  |  X  |
       +-----+-----+-----+-----+-----+-----+
    3  |     |     |     |  X  |  X  |  X  |
       +-----+-----+-----+-----+-----+-----+
    4  |     |     |     |     |  X  |  X  |
       +-----+-----+-----+-----+-----+-----+
    5  |     |     |     |     |     |  X  |
       +-----+-----+-----+-----+-----+-----+

   so we create a vector instead of a matrix and roll our own version
   of row-major order.

       +-----+-----+-----+-----+----
       | 1,0 | 2,0 | 2,1 | 3,0 | ...
       +-----+-----+-----+-----+----

   any entry from_g, to_g can be found at from_g*(from_g-1)/2+to_g.
*/

#define DIRTY_SEGMENT_INDEX(from_g, to_g) ((((unsigned)((from_g)*((from_g)-1)))>>1)+to_g)
#define DIRTY_SEGMENT_LISTS DIRTY_SEGMENT_INDEX(static_generation, static_generation)

#define DirtySegmentsAt(dirty_segments, from_g, to_g) dirty_segments[DIRTY_SEGMENT_INDEX(from_g, to_g)]
#define DirtySegments(from_g, to_g) DirtySegmentsAt(S_G.dirty_segments, from_g, to_g) 

/* oblist */

typedef struct _bucket {
  ptr sym;
  struct _bucket *next;
} bucket;

typedef struct _bucket_list {
  struct _bucket *car;
  struct _bucket_list *cdr;
} bucket_list;

typedef struct _bucket_pointer_list {
  struct _bucket **car;
  struct _bucket_pointer_list *cdr;
} bucket_pointer_list;

/* size macros for variable-sized objects */

#define size_vector(n) ptr_align(header_size_vector + (n)*ptr_bytes)
#define size_stencil_vector(n) ptr_align(header_size_stencil_vector + (n)*ptr_bytes)
#define size_closure(n) ptr_align(header_size_closure + (n)*ptr_bytes)
#define size_string(n) ptr_align(header_size_string + (n)*string_char_bytes)
#define size_fxvector(n) ptr_align(header_size_fxvector + (n)*ptr_bytes)
#define size_flvector(n) ptr_align(header_size_flvector + (n)*sizeof(double))
#define size_bytevector(n) ptr_align(header_size_bytevector + (n))
#define size_bignum(n) ptr_align(header_size_bignum + (n)*bigit_bytes)
#define size_code(n) ptr_align(header_size_code + (n))
#define size_reloc_table(n) ptr_align(header_size_reloc_table + (n)*ptr_bytes)
#define size_record_inst(n) ptr_align(n)
#define unaligned_size_record_inst(n) (n)

#define rtd_parent(x) INITVECTIT(RECORDDESCANCESTRY(x), Svector_length(RECORDDESCANCESTRY(x)) - ancestry_parent_offset)

/* type tagging macros */

#define TYPE(x,type) ((ptr)((iptr)(x) - typemod + (type)))
#define UNTYPE(x,type) ((ptr)((iptr)(x) + typemod - (type)))
#define UNTYPE_ANY(x) ((ptr)(((iptr)(x) + (typemod - 1)) & ~(typemod - 1)))
#define TYPEBITS(x) ((iptr)(x) & (typemod - 1))
#define TYPEFIELD(x) (*(ptr *)TO_VOIDP(UNTYPE(x, type_typed_object)))

#define FIX(x) Sfixnum(x)
#define UNFIX(x) Sfixnum_value(x)

#define TYPEP(x,mask,type) (((iptr)(x) & (mask)) == (type))

/* reloc fields */
#define RELOC_EXTENDED_FORMAT(x) ((x)&reloc_extended_format)
#define RELOC_TYPE(x) (((x)>>reloc_type_offset)&reloc_type_mask)
#define RELOC_CODE_OFFSET(x) (((x)>>reloc_code_offset_offset)&reloc_code_offset_mask)
#define RELOC_ITEM_OFFSET(x) (((x)>>reloc_item_offset_offset)&reloc_item_offset_mask)
#define MAKE_SHORT_RELOC(ty,co,io) (((ty)<<reloc_type_offset)|((co)<<reloc_code_offset_offset)|((io)<<reloc_item_offset_offset))

/* derived type predicates */

#define GENSYMP(x) (Ssymbolp(x) && (!Sstringp(SYMNAME(x))))
#define FIXRANGE(x) ((uptr)((x) - most_negative_fixnum) <= (uptr)(most_positive_fixnum - most_negative_fixnum))
/* this breaks gcc 2.96
#define FIXRANGE(x) (Sfixnum_value(Sfixnum(x)) == x)
*/

/* Symbol-name hash, shared by the symbol table (intern.c) and the fasl
   reader, which computes it while decoding a symbol's characters. */
#define SYM_HASH_INIT(n) ((uptr)(n) + 401887359)
#define SYM_HASH_MIX(hc) (hc += (hc << 10), hc ^= (hc >> 6))


#define DIRTYSET(lhs,rhs) S_dirty_set(lhs, rhs);

typedef struct _dirtycardinfo {
  uptr card;
  IGEN youngest;
  struct _dirtycardinfo *next;
} dirtycardinfo;

/* derived accessors/constructors */
#define FWDMARKER(p) FORWARDMARKER((uptr)UNTYPE_ANY(p))
#define FWDADDRESS(p) FORWARDADDRESS((uptr)UNTYPE_ANY(p))

#define ISENTRYCOMPACT(x) (RPCOMPACTHEADERMASKANDSIZE((uptr)(x) - size_rp_compact_header) & compact_header_mask)
#define COMPACTENTRYFIELD(x, offset) (RPCOMPACTHEADERMASKANDSIZE((uptr)(x) - size_rp_compact_header) >> offset)

#define ENTRYFRAMESIZE(x) (ISENTRYCOMPACT(x)                            \
                           ? ((COMPACTENTRYFIELD(x, compact_frame_words_offset) & compact_frame_words_mask) << log2_ptr_bytes) \
                           : RPHEADERFRAMESIZE((uptr)(x) - size_rp_header))
#define ENTRYLIVEMASK(x) (ISENTRYCOMPACT(x)                             \
                          ? FIX(COMPACTENTRYFIELD(x, compact_frame_mask_offset)) \
                          : RPHEADERLIVEMASK((uptr)(x) - size_rp_header))
#define ENTRYNONCOMPACTLIVEMASKADDR(x) (&RPHEADERLIVEMASK((uptr)(x) - size_rp_header))

/* `top-link` must be a fixed distance from end or header, whether compact or not: */
#define ENTRYOFFSET(x) (RPCOMPACTHEADERTOPLINK((uptr)(x) - size_rp_compact_header))
#define ENTRYOFFSETADDR(x) (&ENTRYOFFSET(x))

#define PORTFD(x) ((iptr)PORTHANDLER(x))
#define PORTGZFILE(x) ((gzFile)(PORTHANDLER(x)))

#define CAAR(x) Scar(Scar(x))
#define CADR(x) Scar(Scdr(x))
#define CDAR(x) Scdr(Scar(x))
#define LIST1(x) Scons(x, Snil)
#define LIST2(x,y) Scons(x, LIST1(y))
#define LIST3(x,y,z) Scons(x, LIST2(y, z))
#define LIST4(x,y,z,w) Scons(x, LIST3(y, z, w))

#define REGARG(tc,i) ARGREG(tc,(i)-1)
#define FRAME(tc,i) (((ptr *)TO_VOIDP(SFP(tc)))[i])

#ifdef PTHREADS
typedef struct {
  volatile s_thread_t owner;
  volatile uptr count;
  s_thread_mutex_t pmutex;
} scheme_mutex_t;

#define get_thread_context() TO_PTR(s_thread_getspecific(S_tc_key))
/* deactivate thread prepares the thread for a possible collection.
   if it's the last active thread, it signals one of the threads
   waiting on the collect condition, if any, so that a collection
   can proceed.  if we happen to be the collecting thread, the active
   thread count is zero, in which case we don't signal.  collection
   is not permitted to happen when interrupts are disabled, so we
   don't let anything happen in that case. */
#define deactivate_thread_signal_collect(tc, check_collect) {  \
  if (ACTIVE(tc)) {\
    ptr code;\
    tc_mutex_acquire();\
    code = CP(tc);\
    if (Sprocedurep(code)) CP(tc) = code = CLOSCODE(code);\
    Slock_object(code);\
    SETSYMVAL(S_G.active_threads_id,\
     FIX(UNFIX(SYMVAL(S_G.active_threads_id)) - 1));\
    if (check_collect \
        && Sboolean_value(SYMVAL(S_G.collect_request_pending_id))  \
        && SYMVAL(S_G.active_threads_id) == FIX(0)) {\
      s_thread_cond_signal(&S_collect_cond);\
      s_thread_cond_signal(&S_collect_thread0_cond);\
    }\
    ACTIVE(tc) = 0;\
    tc_mutex_release()\
  }\
}
#define deactivate_thread(tc) deactivate_thread_signal_collect(tc, 1) 
#define reactivate_thread(tc) {\
  if (!ACTIVE(tc)) {\
    tc_mutex_acquire();                         \
    SETSYMVAL(S_G.active_threads_id,\
     FIX(UNFIX(SYMVAL(S_G.active_threads_id)) + 1));\
    Sunlock_object(CP(tc));\
    ACTIVE(tc) = 1;\
    tc_mutex_release()\
  }\
}

#define tc_mutex_acquire() do {                 \
    assert_no_alloc_mutex();                    \
    S_mutex_acquire(&S_tc_mutex);               \
    S_tc_mutex_depth += 1;                      \
  } while (0);
#define tc_mutex_release() do {                 \
    S_tc_mutex_depth -= 1;                      \
    S_mutex_release(&S_tc_mutex);               \
  } while (0);

/* Allocation mutex is ordered after tc mutex */
#define alloc_mutex_acquire() do {              \
    S_mutex_acquire(&S_alloc_mutex);            \
    S_alloc_mutex_depth += 1;                   \
  } while (0);
#define alloc_mutex_release() do {              \
    S_alloc_mutex_depth -= 1;                   \
    S_mutex_release(&S_alloc_mutex);            \
  } while (0);

/* To enable checking lock order: */
#if 0
# define assert_no_alloc_mutex() do {                                   \
    if (S_mutex_is_owner(&S_alloc_mutex))                               \
      S_error_abort("cannot take tc mutex after allocation mutex");     \
  } while (0)
#else
# define assert_no_alloc_mutex() do { } while (0)
#endif

#define IS_TC_MUTEX_OWNER() S_mutex_is_owner(&S_tc_mutex)
#define IS_ALLOC_MUTEX_OWNER() S_mutex_is_owner(&S_alloc_mutex)

/* Enable in "version.h": */
#ifdef IMPLICIT_ATOMIC_AS_EXPLICIT
# define AS_IMPLICIT_ATOMIC(T, X) ({       \
      T RESLT;                             \
      s_thread_mutex_lock(&S_implicit_mutex);   \
      RESLT = X;                           \
      s_thread_mutex_unlock(&S_implicit_mutex); \
      RESLT;                               \
  })
# define BEGIN_IMPLICIT_ATOMIC() s_thread_mutex_lock(&S_implicit_mutex)
# define END_IMPLICIT_ATOMIC() s_thread_mutex_unlock(&S_implicit_mutex)
#else
# define AS_IMPLICIT_ATOMIC(T, X) X
# define BEGIN_IMPLICIT_ATOMIC() do {  } while (0)
# define END_IMPLICIT_ATOMIC() do {  } while (0)
#endif

#else
#define get_thread_context() TO_PTR(S_G.thread_context)
#define deactivate_thread(tc) {}
#define reactivate_thread(tc) {}
#define tc_mutex_acquire() do {} while (0)
#define tc_mutex_release() do {} while (0)
#define alloc_mutex_acquire() do {} while (0)
#define alloc_mutex_release() do {} while (0)
#define IS_TC_MUTEX_OWNER() 1
#define IS_ALLOC_MUTEX_OWNER() 1
#define BEGIN_IMPLICIT_ATOMIC() do {  } while (0)
#define END_IMPLICIT_ATOMIC() do {  } while (0)
#define AS_IMPLICIT_ATOMIC(T, X) X
#endif

/* an object that "fasl.c" allocated directly into an older generation
   and that may still refer to younger objects; `youngest` bounds the
   generation of what it refers to, like a dirty card's youngest byte */
typedef struct young_ref_entry {
  ptr obj;
  IGEN youngest;
} young_ref_entry;

/* A memory region (see `S_region_new`). Regions form a tree, and a
   region's count includes its subregions, so that a limit covers a
   subtree. */
/* A region's remembered set (see "region-gc.design.md", §16.3): cards
   outside the region, in generation 1 or older, that may hold pointers
   to the region's objects, and objects whose fields cannot be scanned by
   card (continuations, code) that may */
typedef struct region_remset {
  uptr *cards;           /* open addressing; 0 is empty */
  uptr cards_cap, cards_n;
  ptr *objects;          /* updated or dropped by each collection */
  uptr objects_cap, objects_n;
} region_remset;

typedef struct region_info {
  uptr segments;        /* segments of the region and its subregions */
  uptr phantom_bytes;   /* phantom bytes of the region and its subregions */
  uptr phantom_gen[static_generation+1]; /* the region's own phantom bytes, by generation */
  uptr limit_segments;  /* 0 for no limit */
  uptr trigger_segments; /* flagged past this count when above the limit (see `region_trigger_after`) */
  U32 parent;           /* 0 for none */
  IBOOL over;           /* `segments` exceeded the limit since the limit was set */
  U64 seq;              /* creation order: a region comes after the regions above it */
  U32 next_free;        /* the next free region, while free (see `S_free_released_regions`) */
  unsigned char state;  /* one of the following */
} region_info;

/* Region numbers are reused: a region is live from `S_region_new`,
   released by `S_region_release` once nothing outside the heap refers
   to its number, and free from the end of the next collection */
#define REGION_FREE 0
#define REGION_LIVE 1
#define REGION_RELEASED 2

/* Bump areas set aside while other regions' objects are allocated in
   the same space and generation (see `S_switch_cursor_region`), one
   table per space and generation, indexed by region; an entry is
   parked when its `base_loc` is not 0. `ids` lists the regions whose
   entries may be parked. During a collection, `ranges` holds the
   unswept start/end pairs of parked areas. */
typedef struct parked_cursor {
  ptr base_loc, next_loc;
  iptr bytes_left;
  ptr orig_next_loc;   /* `orig_next_loc` of "gc.c" for the area, or 0 */
  IBOOL listed;        /* in `ids` */
} parked_cursor;

typedef struct parked_cursors {
  parked_cursor *by_region;
  U32 *ids;
  U32 cap, n;
  ptr *ranges;
  uptr nranges, ranges_cap;
} parked_cursors;

/* an edge to an object in another region, deferred during a major
   collection (see `REGION_EDGE` in "gc.c") */
typedef struct region_edge {
  ptr *ppp;
  U32 region;   /* the referrer's region */
  IBOOL impure;
  IGEN from_g;  /* the referrer's generation, for an impure edge */
} region_edge;

/* an allocation area of the mutator set aside the same way (see
   `S_set_allocation_region`); parked when `ap` is not 0 */
typedef struct parked_area {
  ptr ap, real_eap;
  IBOOL listed;
} parked_area;

typedef struct thread_gc {
  ptr tc;

  int during_alloc;
  IBOOL queued_fire;
  IBOOL preserve_ownership;

  struct thread_gc *next;

  ptr base_loc[static_generation+1][max_real_space+1];
  ptr next_loc[static_generation+1][max_real_space+1];
  iptr bytes_left[static_generation+1][max_real_space+1];
  ptr orig_next_loc[max_real_space+1];
  ptr sweep_loc[static_generation+1][max_real_space+1];
  seginfo *sweep_next[static_generation+1][max_real_space+1];

  ptr pending_ephemerons;

  ptr sweep_stack;
  ptr sweep_stack_start;
  ptr sweep_stack_limit;

  int sweep_change;
  
  int sweeper; /* parallel GC: sweeper thread identity */

  /* modified only by owning sweeper; contains ptr and thread_gc* */
  ptr send_remote_sweep_stack;
  ptr send_remote_sweep_stack_start;
  ptr send_remote_sweep_stack_limit;

  /* modified with sweeper mutex held; contains just ptr */
  ptr receive_remote_sweep_stack;
  ptr receive_remote_sweep_stack_start;
  ptr receive_remote_sweep_stack_limit;

  seginfo *dirty_segments[DIRTY_SEGMENT_LISTS];

  iptr bitmask_overhead[static_generation+1];

  /* "fasl.c": generation that a fasl read allocates into (0 normally),
     and the pointer-holding objects it allocated there, whose cards
     are marked dirty when the read completes */
  IGEN fasl_gen;
  uptr fasl_gen_mask; /* which kinds of object use fasl_gen; see "fasl.c" */
  ptr *fasl_log;
  iptr fasl_log_n;
  iptr fasl_log_cap;

  /* memory regions, after the fields that every collection uses, which
     keep their layout: `alloc_region` is where the thread allocates;
     `find_region` is the region of segments that it acquires, which is
     `alloc_region` except while collecting */
  U32 alloc_region;
  U32 find_region;
  U32 cursor_region[static_generation+1][max_real_space+1]; /* region of each bump area */
  parked_cursors *gc_parked[static_generation+1][max_real_space+1]; /* NULL until a first park */
  IGEN orig_g; /* generation whose bump areas have `orig_next_loc`s */
  parked_area *parked_areas; /* indexed by region, `parked_areas_cap` entries */
  U32 *parked_area_ids;
  U32 parked_areas_cap, parked_areas_n;

  /* remembered sets (see `REMSET_KEPT` in "gc.c"): the object whose
     fields are swept when they cannot be scanned by card, or 0 */
  ptr sweep_object;
  IBOOL sweep_object_recorded; /* `sweep_object` is in the set of `sweep_object_region` */
  U32 sweep_object_region;

  /* the region that a region-local collection collects, or 0 */
  U32 region_gc;

  /* region transfer in a major collection (see `REGION_EDGE` in "gc.c") */
  IBOOL region_defer;
  U32 sweep_region, region_round;
  U32 defer_from; /* the sweep region without its kept bit while edges are deferred, else 0 */
  region_edge *region_edges;
  uptr region_edges_n, region_edges_cap;
} thread_gc;

#define THREAD_GC(tc) ((thread_gc *)TO_VOIDP(GCDATA(tc)))

#define main_sweeper_index maximum_parallel_collect_threads

#if defined(__MINGW32__) && !defined(HAND_CODED_SETJMP_SIZE) && !defined(__aarch64__)
/* With MinGW on 64-bit Windows, setjmp/longjmp is not reliable. Using
   __builtin_setjmp/__builtin_longjmp is reliable, but
   __builtin_longjmp requires 1 as its second argument. So, allocate
   room in the buffer for a return value. */
# define JMPBUF_RET(jb) (*(int *)((char *)(jb)+sizeof(jmp_buf)))
# define CREATEJMPBUF() malloc(sizeof(jmp_buf)+sizeof(int))
# define FREEJMPBUF(jb) free(jb)
# define SETJMP(jb) (JMPBUF_RET(jb) = 0, __builtin_setjmp(jb), JMPBUF_RET(jb))
# define LONGJMP(jb,n) (JMPBUF_RET(jb) = n, __builtin_longjmp(jb, 1))
#elif defined(HAND_CODED_SETJMP_SIZE)
# define CREATEJMPBUF() malloc(sizeof(ptr) * HAND_CODED_SETJMP_SIZE)
# define FREEJMPBUF(jb) free(jb)
# define SETJMP(jb) S_setjmp(jb)
# define LONGJMP(jb,n) S_longjmp(jb, n)
#else
/* assuming malloc will give us required alignment */
# define CREATEJMPBUF() malloc(sizeof(jmp_buf))
# define FREEJMPBUF(jb) free(jb)
# if defined(__MINGW32__) && defined(__aarch64__)
   /* no _-prefixed variants */
#  define SETJMP(jb) setjmp(jb)
#  define LONGJMP(jb,n) longjmp(jb, n)
#else
#  define SETJMP(jb) _setjmp(jb)
#  define LONGJMP(jb,n) _longjmp(jb, n)
# endif
#endif

#define DOUNDERFLOW\
 &CODEIT(CLOSCODE(S_lookup_library_entry(library_dounderflow, 1)),size_rp_header)

#define HEAP_VERSION_LENGTH 24
#define HEAP_MACHID_LENGTH 16
#define HEAP_STAMP_LENGTH 16

/* keep MAKE_FD in sync with io.ss make-fd */
#define MAKE_FD(fd) Sinteger(fd)
#define GET_FD(file) ((INT)Sinteger_value(file))

#define PTRFIELD(x,disp) (*(ptr *)TO_VOIDP(((uptr)(x)+disp)))
#define INITPTRFIELD(x,disp) (*(ptr *)TO_VOIDP(((uptr)(x)+disp)))
#define SETPTRFIELD(x,disp,y) DIRTYSET(((ptr *)TO_VOIDP((uptr)(x)+disp)),(y))

#define INCRGEN(g) (g = g == S_G.max_nonstatic_generation ? static_generation : g+1)
#define FIXMEDIATE(x) (Sfixnump(x) || Simmediatep(x))

#define Sbytevector_reference_length(p) (Sbytevector_length(p) >> log2_ptr_bytes)
#define INITBVREFIT(p, i) (*(ptr *)(&BVIT(p, (i) << log2_ptr_bytes)))

/* For `memcpy_aligned, that the first two arguments are word-aligned
   and it would be ok to round up the length to a word size. But
   probably the compiler does a fine job with plain old `mempcy`. */
#define memcpy_aligned memcpy

#define USE_TRAP_FUEL(tc, n) do {                         \
    uptr _amt_ = (uptr)(n);                               \
    if ((uptr)TRAP(tc) > _amt_)                           \
      TRAP(tc) = (ptr)((uptr)TRAP(tc) - _amt_);           \
     else                                                 \
       TRAP(tc) = (ptr)1;                                 \
  } while (0)

typedef struct unbufFaslFileObj {
  ptr path;
  INT type;
  INT fd;
} *unbufFaslFile;

typedef struct faslFileObj {
  struct unbufFaslFileObj uf;
  int buffer_mode;
  iptr remaining;
  octet *next;
  octet *end;
  octet *buf;
} *faslFile;

typedef struct fileFaslFileObj {
  struct faslFileObj f;
  octet buf_space[SBUFSIZ];
} *fileFaslFile;

#define FASL_BUFFER_READ_ALL        0
#define FASL_BUFFER_READ_MINIMAL    1
#define FASL_BUFFER_READ_REMAINING  2
