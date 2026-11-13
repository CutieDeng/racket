/*
  Racket BC: the `#%rktrandom` primitive table over librktrandom
  (racket/src/random), the built-in non-cryptographic PRNG subsystem.

  The CS runtime builds the same table through the Chez FFI from
  "rktrandom.rktl" (see racket/src/cs/io.sls); `racket/random`
  consumes the table directly, by the C function names, with byte
  strings as state and output buffers and fixnums for the rest.  Three
  extra entries, `rgen-refill-f64!`, `rgen-refill-normal!` and
  `rgen-refill-exp!`, fill an flvector with doubles; CS converts
  through a scratch byte string, and here the doubles are written into
  the flvector's storage directly.  `rktrandom-available?` reports
  whether the library is linked in, which for this runtime is always.
*/

#include "schpriv.h"

/* librktrandom makes no callbacks, so no GC. */
#define RKTRANDOM_EXTERN XFORM_NONGCING extern
#include "rktrandom.h"

static Scheme_Object *rr_state_size(int argc, Scheme_Object **argv);
static Scheme_Object *rr_init(int argc, Scheme_Object **argv);
static Scheme_Object *rr_init_int(int argc, Scheme_Object **argv);
static Scheme_Object *rr_fill(int argc, Scheme_Object **argv);
static Scheme_Object *rr_jump(int argc, Scheme_Object **argv);
static Scheme_Object *rr_long_jump(int argc, Scheme_Object **argv);
static Scheme_Object *rr_fill_f64(int argc, Scheme_Object **argv);
static Scheme_Object *rr_fill_normal(int argc, Scheme_Object **argv);
static Scheme_Object *rr_fill_exp(int argc, Scheme_Object **argv);
static Scheme_Object *rr_fill_bounded(int argc, Scheme_Object **argv);
static Scheme_Object *rr_selftest(int argc, Scheme_Object **argv);
static Scheme_Object *rr_available_p(int argc, Scheme_Object **argv);
static Scheme_Object *rr_refill_f64(int argc, Scheme_Object **argv);
static Scheme_Object *rr_refill_normal(int argc, Scheme_Object **argv);
static Scheme_Object *rr_refill_exp(int argc, Scheme_Object **argv);

/* ---------- argument checks ---------- */

/* a generator id: a fixnum in the library's range */
static int checked_gen(const char *who, int argc, Scheme_Object **argv, int pos)
{
  Scheme_Object *v = argv[pos];

  if (!SCHEME_INTP(v)
      || (SCHEME_INT_VAL(v) < RKTRANDOM_GEN_FIRST)
      || (SCHEME_INT_VAL(v) > RKTRANDOM_GEN_LAST)) {
    scheme_wrong_contract(who, "(integer-in 1 6)", pos, argc, argv);
    return 0;
  }
  return (int)SCHEME_INT_VAL(v);
}

/* a state buffer: a mutable byte string long enough for `gen` */
static unsigned char *checked_state(const char *who, int argc, Scheme_Object **argv, int pos, int gen)
{
  Scheme_Object *v = argv[pos];
  int need;

  if (!SCHEME_MUTABLE_BYTE_STRINGP(v)) {
    scheme_wrong_contract(who, "(and/c bytes? (not/c immutable?))", pos, argc, argv);
    return NULL;
  }
  /* xform wants calls as statements of their own */
  need = rktrandom_state_size(gen);
  if (SCHEME_BYTE_STRLEN_VAL(v) < need) {
    scheme_contract_error(who, "state byte string is too short for the generator",
                          "state length", 1, scheme_make_integer(SCHEME_BYTE_STRLEN_VAL(v)),
                          "required length", 1, scheme_make_integer(need),
                          NULL);
    return NULL;
  }
  return (unsigned char *)SCHEME_BYTE_STR_VAL(v);
}

/* an exact integer that fits a machine word */
static intptr_t checked_intptr(const char *who, int argc, Scheme_Object **argv, int pos)
{
  intptr_t v;

  if (!SCHEME_EXACT_INTEGERP(argv[pos]) || !scheme_get_int_val(argv[pos], &v)) {
    scheme_wrong_contract(who, "(and/c exact-integer? fixnum-for-every-system?)", pos, argc, argv);
    return 0;
  }
  return v;
}

/* a mutable byte string at `pos` with `start`/`end` fixnum positions
   at `pos + 1` and `pos + 2` that form a range within it; the range
   is returned through the pointers */
static unsigned char *checked_range(const char *who, int argc, Scheme_Object **argv, int pos,
                                    intptr_t *_start, intptr_t *_end)
{
  Scheme_Object *v = argv[pos];
  intptr_t len, start, end;

  if (!SCHEME_MUTABLE_BYTE_STRINGP(v)) {
    scheme_wrong_contract(who, "(and/c bytes? (not/c immutable?))", pos, argc, argv);
    return NULL;
  }
  len = SCHEME_BYTE_STRLEN_VAL(v);
  start = checked_intptr(who, argc, argv, pos + 1);
  end = checked_intptr(who, argc, argv, pos + 2);
  if ((start < 0) || (start > len)) {
    scheme_out_of_range(who, "byte string", "starting ", argv[pos + 1], v, 0, len);
    return NULL;
  }
  if ((end < start) || (end > len)) {
    scheme_out_of_range(who, "byte string", "ending ", argv[pos + 2], v, start, len);
    return NULL;
  }
  *_start = start;
  *_end = end;
  return (unsigned char *)SCHEME_BYTE_STR_VAL(v);
}

/* ---------- the library functions ---------- */

static Scheme_Object *rr_state_size(int argc, Scheme_Object **argv)
{
  int gen, r;

  gen = checked_gen("rktrandom_state_size", argc, argv, 0);
  r = rktrandom_state_size(gen);
  return scheme_make_integer(r);
}

/* (rktrandom_init gen state seed seed_start seq): `seed` supplies 32
   bytes from `seed_start` */
static Scheme_Object *rr_init(int argc, Scheme_Object **argv)
{
  int gen, r;
  unsigned char *state, *seed;
  intptr_t seed_start, seq, seed_len;

  gen = checked_gen("rktrandom_init", argc, argv, 0);
  state = checked_state("rktrandom_init", argc, argv, 1, gen);
  if (!SCHEME_BYTE_STRINGP(argv[2])) {
    scheme_wrong_contract("rktrandom_init", "bytes?", 2, argc, argv);
    return NULL;
  }
  seed_start = checked_intptr("rktrandom_init", argc, argv, 3);
  seq = checked_intptr("rktrandom_init", argc, argv, 4);
  seed_len = SCHEME_BYTE_STRLEN_VAL(argv[2]);
  if (seed_len < 32) {
    scheme_contract_error("rktrandom_init", "seed byte string is shorter than 32 bytes",
                          "seed", 1, argv[2],
                          NULL);
    return NULL;
  }
  /* `seed_len - 32 >= 0` here, and the subtraction cannot overflow
     where `seed_start + 32` could */
  if ((seed_start < 0) || (seed_start > seed_len - 32)) {
    scheme_out_of_range("rktrandom_init", "seed byte string", "starting ", argv[3], argv[2],
                        0, seed_len - 32);
    return NULL;
  }
  seed = (unsigned char *)SCHEME_BYTE_STR_VAL(argv[2]);
  r = rktrandom_init(gen, state, seed, seed_start, seq);
  return scheme_make_integer(r);
}

static Scheme_Object *rr_init_int(int argc, Scheme_Object **argv)
{
  int gen, r;
  unsigned char *state;
  intptr_t seed, seq;

  gen = checked_gen("rktrandom_init_int", argc, argv, 0);
  state = checked_state("rktrandom_init_int", argc, argv, 1, gen);
  seed = checked_intptr("rktrandom_init_int", argc, argv, 2);
  seq = checked_intptr("rktrandom_init_int", argc, argv, 3);
  r = rktrandom_init_int(gen, state, seed, seq);
  return scheme_make_integer(r);
}

/* the fill functions share a shape: (f gen state buf start end) */
typedef int (*rr_fill_proc)(int gen, unsigned char *state, unsigned char *buf, intptr_t start, intptr_t end);

static Scheme_Object *do_fill(const char *who, rr_fill_proc proc, int argc, Scheme_Object **argv)
{
  int gen, r;
  unsigned char *state, *buf;
  intptr_t start, end;

  gen = checked_gen(who, argc, argv, 0);
  state = checked_state(who, argc, argv, 1, gen);
  buf = checked_range(who, argc, argv, 2, &start, &end);
  r = proc(gen, state, buf, start, end);
  return scheme_make_integer(r);
}

static Scheme_Object *rr_fill(int argc, Scheme_Object **argv)
{
  return do_fill("rktrandom_fill", rktrandom_fill, argc, argv);
}

static Scheme_Object *rr_fill_f64(int argc, Scheme_Object **argv)
{
  return do_fill("rktrandom_fill_f64", rktrandom_fill_f64, argc, argv);
}

static Scheme_Object *rr_fill_normal(int argc, Scheme_Object **argv)
{
  return do_fill("rktrandom_fill_normal", rktrandom_fill_normal, argc, argv);
}

static Scheme_Object *rr_fill_exp(int argc, Scheme_Object **argv)
{
  return do_fill("rktrandom_fill_exp", rktrandom_fill_exp, argc, argv);
}

static Scheme_Object *rr_fill_bounded(int argc, Scheme_Object **argv)
{
  int gen, r;
  unsigned char *state, *buf;
  intptr_t start, end, bound;

  gen = checked_gen("rktrandom_fill_bounded", argc, argv, 0);
  state = checked_state("rktrandom_fill_bounded", argc, argv, 1, gen);
  buf = checked_range("rktrandom_fill_bounded", argc, argv, 2, &start, &end);
  bound = checked_intptr("rktrandom_fill_bounded", argc, argv, 5);
  r = rktrandom_fill_bounded(gen, state, buf, start, end, bound);
  return scheme_make_integer(r);
}

static Scheme_Object *rr_jump(int argc, Scheme_Object **argv)
{
  int gen, r;
  unsigned char *state;

  gen = checked_gen("rktrandom_jump", argc, argv, 0);
  state = checked_state("rktrandom_jump", argc, argv, 1, gen);
  r = rktrandom_jump(gen, state);
  return scheme_make_integer(r);
}

static Scheme_Object *rr_long_jump(int argc, Scheme_Object **argv)
{
  int gen, r;
  unsigned char *state;

  gen = checked_gen("rktrandom_long_jump", argc, argv, 0);
  state = checked_state("rktrandom_long_jump", argc, argv, 1, gen);
  r = rktrandom_long_jump(gen, state);
  return scheme_make_integer(r);
}

static Scheme_Object *rr_selftest(int argc, Scheme_Object **argv)
{
  int r;

  r = rktrandom_selftest();
  return scheme_make_integer(r);
}

static Scheme_Object *rr_available_p(int argc, Scheme_Object **argv)
{
  return scheme_true;
}

/* ---------- flvector refills ---------- */

/* (rgen-refill-<dist>! gen state scratch flv): fills `flv` with
   doubles from the generator; `scratch` is the conversion buffer the
   CS table uses and is ignored here, since the doubles go straight
   into the flvector's storage */
static Scheme_Object *do_refill(const char *who, rr_fill_proc proc, int argc, Scheme_Object **argv)
{
  int gen;
  unsigned char *state;
  /* `buf` points into the flvector, not at its start, and nothing
     between its assignment and the fill can trigger a GC, so the
     GC must not try to fix it up */
  GC_CAN_IGNORE unsigned char *buf;
  intptr_t n;

  gen = checked_gen(who, argc, argv, 0);
  state = checked_state(who, argc, argv, 1, gen);
  if (!SCHEME_FLVECTORP(argv[3])) {
    scheme_wrong_contract(who, "flvector?", 3, argc, argv);
    return NULL;
  }
  n = SCHEME_FLVEC_SIZE(argv[3]);
  n = n * (intptr_t)sizeof(double);
  buf = (unsigned char *)SCHEME_FLVEC_ELS(argv[3]);
  (void)proc(gen, state, buf, 0, n);
  return scheme_void;
}

static Scheme_Object *rr_refill_f64(int argc, Scheme_Object **argv)
{
  return do_refill("rgen-refill-f64!", rktrandom_fill_f64, argc, argv);
}

static Scheme_Object *rr_refill_normal(int argc, Scheme_Object **argv)
{
  return do_refill("rgen-refill-normal!", rktrandom_fill_normal, argc, argv);
}

static Scheme_Object *rr_refill_exp(int argc, Scheme_Object **argv)
{
  return do_refill("rgen-refill-exp!", rktrandom_fill_exp, argc, argv);
}

/* ---------- registration ---------- */

#define ADD_RR_PRIM(name, proc, mina, maxa) \
  scheme_addto_prim_instance(name, scheme_make_immed_prim(proc, name, mina, maxa), env)

/* constants go into the table directly: scheme_addto_prim_instance
   also numbers each entry as a primitive for compiled-code references,
   which is for procedures */
#define ADD_RR_CONST(name, v) \
  scheme_hash_set(env->current_table, scheme_intern_symbol(name), scheme_make_integer(v))

/* registered after every other primitive, so the positions of the
   existing primitives in compiled code do not move; the fifteen
   procedures raise EXPECTED_PRIM_COUNT in "schminc.h" by fifteen */
void scheme_init_rktrandom(Scheme_Startup_Env *env)
{
  scheme_switch_prim_instance(env, "#%rktrandom");

  ADD_RR_CONST("RKTRANDOM_XOSHIRO256PP", RKTRANDOM_XOSHIRO256PP);
  ADD_RR_CONST("RKTRANDOM_XOSHIRO256SS", RKTRANDOM_XOSHIRO256SS);
  ADD_RR_CONST("RKTRANDOM_XOROSHIRO128PP", RKTRANDOM_XOROSHIRO128PP);
  ADD_RR_CONST("RKTRANDOM_SFC64", RKTRANDOM_SFC64);
  ADD_RR_CONST("RKTRANDOM_PCG64DXSM", RKTRANDOM_PCG64DXSM);
  ADD_RR_CONST("RKTRANDOM_PHILOX4X64", RKTRANDOM_PHILOX4X64);
  ADD_RR_CONST("RKTRANDOM_GEN_FIRST", RKTRANDOM_GEN_FIRST);
  ADD_RR_CONST("RKTRANDOM_GEN_LAST", RKTRANDOM_GEN_LAST);
  ADD_RR_CONST("RKTRANDOM_STATE_SIZE", RKTRANDOM_STATE_SIZE);

  ADD_RR_PRIM("rktrandom_state_size", rr_state_size, 1, 1);
  ADD_RR_PRIM("rktrandom_init", rr_init, 5, 5);
  ADD_RR_PRIM("rktrandom_init_int", rr_init_int, 4, 4);
  ADD_RR_PRIM("rktrandom_fill", rr_fill, 5, 5);
  ADD_RR_PRIM("rktrandom_jump", rr_jump, 2, 2);
  ADD_RR_PRIM("rktrandom_long_jump", rr_long_jump, 2, 2);
  ADD_RR_PRIM("rktrandom_fill_f64", rr_fill_f64, 5, 5);
  ADD_RR_PRIM("rktrandom_fill_normal", rr_fill_normal, 5, 5);
  ADD_RR_PRIM("rktrandom_fill_exp", rr_fill_exp, 5, 5);
  ADD_RR_PRIM("rktrandom_fill_bounded", rr_fill_bounded, 6, 6);
  ADD_RR_PRIM("rktrandom_selftest", rr_selftest, 0, 0);

  ADD_RR_PRIM("rktrandom-available?", rr_available_p, 0, 0);
  ADD_RR_PRIM("rgen-refill-f64!", rr_refill_f64, 4, 4);
  ADD_RR_PRIM("rgen-refill-normal!", rr_refill_normal, 4, 4);
  ADD_RR_PRIM("rgen-refill-exp!", rr_refill_exp, 4, 4);

  scheme_restore_prim_instance(env);
}
