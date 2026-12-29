/* Persistent weight-balanced integer-keyed ordered maps for Racket BC.
   Matches the exact invariants and 30-primitive surface of
   racket/src/cs/rumble/intmap-ordered.ss (delta = 5, ratio = 2). */

#include "schpriv.h"

#define INTMAP_DELTA 5
#define INTMAP_RATIO 2

READ_ONLY Scheme_Object *scheme_intmap_stype;
READ_ONLY static Scheme_Object *intmap_cursor_stype;
READ_ONLY Scheme_Object *scheme_empty_core_intmap;

THREAD_LOCAL_DECL(struct Scheme_Hash_Table *scheme_intmap_place_props);
THREAD_LOCAL_DECL(Scheme_Object *scheme_intmap_custom_writer);

/* Node slots: [0]=size (fixnum), [1]=key, [2]=value, [3]=left, [4]=right */
#define IM_SLOT(o, i) (((Scheme_Structure *)(o))->slots[(i)])
#define IM_SIZE_OBJ(o) IM_SLOT(o, 0)
#define IM_SIZE(o) (SCHEME_INT_VAL(IM_SIZE_OBJ(o)))
#define IM_EMPTY_P(o) (IM_SIZE(o) == 0)
#define IM_KEY(o) IM_SLOT(o, 1)
#define IM_VAL(o) IM_SLOT(o, 2)
#define IM_LEFT(o) IM_SLOT(o, 3)
#define IM_RIGHT(o) IM_SLOT(o, 4)

/* Cursor slots: [0]=stack, [1]=reverse?, [2]=bound, [3]=inclusive-bound? */
#define CUR_STACK(c) IM_SLOT(c, 0)
#define CUR_REV(c) IM_SLOT(c, 1)
#define CUR_BOUND(c) IM_SLOT(c, 2)
#define CUR_INCL(c) IM_SLOT(c, 3)

XFORM_NONGCING int
scheme_is_core_intmap(Scheme_Object *obj)
{
  return (SCHEME_STRUCTP(obj)
          && SAME_OBJ((Scheme_Object *)((Scheme_Structure *)obj)->stype,
                      scheme_intmap_stype));
}

XFORM_NONGCING static int
is_core_intmap_cursor(Scheme_Object *obj)
{
  return (SCHEME_STRUCTP(obj)
          && SAME_OBJ((Scheme_Object *)((Scheme_Structure *)obj)->stype,
                      intmap_cursor_stype));
}

XFORM_NONGCING intptr_t
scheme_intmap_count_val(Scheme_Object *im)
{
  return IM_SIZE(im);
}

XFORM_NONGCING static int
is_exact_int(Scheme_Object *k)
{
  return SCHEME_INTP(k) || SCHEME_BIGNUMP(k);
}

/* Exact integer trichotomy: -1 if a < b, 0 if a == b, 1 if a > b */
XFORM_NONGCING static int
intmap_key_cmp(Scheme_Object *a, Scheme_Object *b)
{
  if (SAME_OBJ(a, b))
    return 0;
  if (SCHEME_INTP(a)) {
    if (SCHEME_INTP(b)) {
      intptr_t va = SCHEME_INT_VAL(a);
      intptr_t vb = SCHEME_INT_VAL(b);
      return (va < vb) ? -1 : ((va > vb) ? 1 : 0);
    } else {
      return SCHEME_BIGPOS(b) ? -1 : 1;
    }
  } else {
    if (SCHEME_INTP(b)) {
      return SCHEME_BIGPOS(a) ? 1 : -1;
    } else {
      if (scheme_bignum_lt(a, b))
        return -1;
      if (scheme_bignum_lt(b, a))
        return 1;
      return 0;
    }
  }
}

static void
check_intmap_arg(const char *who, int pos, int argc, Scheme_Object **argv)
{
  if (!scheme_is_core_intmap(argv[pos]))
    scheme_wrong_contract(who, "intmap?", pos, argc, argv);
}

static void
check_key_arg(const char *who, int pos, int argc, Scheme_Object **argv)
{
  if (!is_exact_int(argv[pos]))
    scheme_wrong_contract(who, "exact-integer?", pos, argc, argv);
}

static void
check_cursor_arg(const char *who, int pos, int argc, Scheme_Object **argv)
{
  if (!is_core_intmap_cursor(argv[pos]))
    scheme_wrong_contract(who, "core-intmap-cursor?", pos, argc, argv);
}

static Scheme_Object *
make_node(Scheme_Object *key, Scheme_Object *val,
          Scheme_Object *left, Scheme_Object *right)
{
  Scheme_Object *a[5];
  intptr_t sz;
  sz = 1 + IM_SIZE(left) + IM_SIZE(right);
  a[0] = scheme_make_integer(sz);
  a[1] = key;
  a[2] = val;
  a[3] = left;
  a[4] = right;
  return scheme_make_struct_instance(scheme_intmap_stype, 5, a);
}

Scheme_Object *
scheme_make_intmap_shell(void)
{
  Scheme_Object *a[5];
  a[0] = scheme_make_integer(0);
  a[1] = scheme_false;
  a[2] = scheme_false;
  a[3] = scheme_empty_core_intmap;
  a[4] = scheme_empty_core_intmap;
  return scheme_make_struct_instance(scheme_intmap_stype, 5, a);
}

XFORM_NONGCING void
scheme_intmap_shell_sync(Scheme_Object *shell, Scheme_Object *src)
{
  int i;
  for (i = 0; i < 5; i++) {
    IM_SLOT(shell, i) = IM_SLOT(src, i);
  }
}

static Scheme_Object *
single_left(Scheme_Object *key, Scheme_Object *val,
            Scheme_Object *left, Scheme_Object *right)
{
  Scheme_Object *new_left;
  new_left = make_node(key, val, left, IM_LEFT(right));
  return make_node(IM_KEY(right), IM_VAL(right), new_left, IM_RIGHT(right));
}

static Scheme_Object *
double_left(Scheme_Object *key, Scheme_Object *val,
            Scheme_Object *left, Scheme_Object *right)
{
  Scheme_Object *rl, *nl, *nr;
  rl = IM_LEFT(right);
  nl = make_node(key, val, left, IM_LEFT(rl));
  nr = make_node(IM_KEY(right), IM_VAL(right), IM_RIGHT(rl), IM_RIGHT(right));
  return make_node(IM_KEY(rl), IM_VAL(rl), nl, nr);
}

static Scheme_Object *
single_right(Scheme_Object *key, Scheme_Object *val,
             Scheme_Object *left, Scheme_Object *right)
{
  Scheme_Object *new_right;
  new_right = make_node(key, val, IM_RIGHT(left), right);
  return make_node(IM_KEY(left), IM_VAL(left), IM_LEFT(left), new_right);
}

static Scheme_Object *
double_right(Scheme_Object *key, Scheme_Object *val,
             Scheme_Object *left, Scheme_Object *right)
{
  Scheme_Object *lr, *nl, *nr;
  lr = IM_RIGHT(left);
  nl = make_node(IM_KEY(left), IM_VAL(left), IM_LEFT(left), IM_LEFT(lr));
  nr = make_node(key, val, IM_RIGHT(lr), right);
  return make_node(IM_KEY(lr), IM_VAL(lr), nl, nr);
}

static Scheme_Object *
balance_node(Scheme_Object *key, Scheme_Object *val,
             Scheme_Object *left, Scheme_Object *right)
{
  intptr_t ls = IM_SIZE(left);
  intptr_t rs = IM_SIZE(right);

  if (ls + rs <= 1)
    return make_node(key, val, left, right);

  if (rs >= INTMAP_DELTA * ls) {
    if (IM_EMPTY_P(right))
      return make_node(key, val, left, right);
    if (IM_EMPTY_P(IM_LEFT(right))
        || (IM_SIZE(IM_LEFT(right)) < INTMAP_RATIO * IM_SIZE(IM_RIGHT(right))))
      return single_left(key, val, left, right);
    return double_left(key, val, left, right);
  }

  if (ls >= INTMAP_DELTA * rs) {
    if (IM_EMPTY_P(left))
      return make_node(key, val, left, right);
    if (IM_EMPTY_P(IM_RIGHT(left))
        || (IM_SIZE(IM_RIGHT(left)) < INTMAP_RATIO * IM_SIZE(IM_LEFT(left))))
      return single_right(key, val, left, right);
    return double_right(key, val, left, right);
  }

  return make_node(key, val, left, right);
}

static Scheme_Object *
delete_find_min(Scheme_Object *t, Scheme_Object **out_k, Scheme_Object **out_v)
{
  if (IM_EMPTY_P(IM_LEFT(t))) {
    *out_k = IM_KEY(t);
    *out_v = IM_VAL(t);
    return IM_RIGHT(t);
  } else {
    Scheme_Object *k = NULL, *v = NULL, *left2;
    left2 = delete_find_min(IM_LEFT(t), &k, &v);
    *out_k = k;
    *out_v = v;
    return balance_node(IM_KEY(t), IM_VAL(t), left2, IM_RIGHT(t));
  }
}

static Scheme_Object *
delete_find_max(Scheme_Object *t, Scheme_Object **out_k, Scheme_Object **out_v)
{
  if (IM_EMPTY_P(IM_RIGHT(t))) {
    *out_k = IM_KEY(t);
    *out_v = IM_VAL(t);
    return IM_LEFT(t);
  } else {
    Scheme_Object *k = NULL, *v = NULL, *right2;
    right2 = delete_find_max(IM_RIGHT(t), &k, &v);
    *out_k = k;
    *out_v = v;
    return balance_node(IM_KEY(t), IM_VAL(t), IM_LEFT(t), right2);
  }
}

static Scheme_Object *
glue_nodes(Scheme_Object *left, Scheme_Object *right)
{
  if (IM_EMPTY_P(left))
    return right;
  if (IM_EMPTY_P(right))
    return left;
  if (IM_SIZE(left) > IM_SIZE(right)) {
    Scheme_Object *k = NULL, *v = NULL, *left2;
    left2 = delete_find_max(left, &k, &v);
    return balance_node(k, v, left2, right);
  } else {
    Scheme_Object *k = NULL, *v = NULL, *right2;
    right2 = delete_find_min(right, &k, &v);
    return balance_node(k, v, left, right2);
  }
}

Scheme_Object *
scheme_intmap_set(Scheme_Object *t, Scheme_Object *key, Scheme_Object *val)
{
  int cmp;
  if (IM_EMPTY_P(t))
    return make_node(key, val, scheme_empty_core_intmap, scheme_empty_core_intmap);
  cmp = intmap_key_cmp(key, IM_KEY(t));
  if (cmp < 0) {
    Scheme_Object *nl;
    nl = scheme_intmap_set(IM_LEFT(t), key, val);
    return balance_node(IM_KEY(t), IM_VAL(t), nl, IM_RIGHT(t));
  }
  if (cmp > 0) {
    Scheme_Object *nr;
    nr = scheme_intmap_set(IM_RIGHT(t), key, val);
    return balance_node(IM_KEY(t), IM_VAL(t), IM_LEFT(t), nr);
  }
  return make_node(key, val, IM_LEFT(t), IM_RIGHT(t));
}

static Scheme_Object *
produced_value(Scheme_Object *producer, Scheme_Object *old_val, int present)
{
  if (SCHEME_PROCP(producer)) {
    if (present) {
      Scheme_Object *a[1];
      a[0] = old_val;
      return _scheme_apply(producer, 1, a);
    } else {
      return _scheme_apply(producer, 0, NULL);
    }
  }
  return producer;
}

static Scheme_Object *
intmap_update_rec(Scheme_Object *t, Scheme_Object *key,
                  Scheme_Object *absent, Scheme_Object *present)
{
  int cmp;
  if (IM_EMPTY_P(t)) {
    Scheme_Object *nv;
    nv = produced_value(absent, scheme_false, 0);
    return make_node(key, nv, scheme_empty_core_intmap, scheme_empty_core_intmap);
  }
  cmp = intmap_key_cmp(key, IM_KEY(t));
  if (cmp < 0) {
    Scheme_Object *nl;
    nl = intmap_update_rec(IM_LEFT(t), key, absent, present);
    return balance_node(IM_KEY(t), IM_VAL(t), nl, IM_RIGHT(t));
  }
  if (cmp > 0) {
    Scheme_Object *nr;
    nr = intmap_update_rec(IM_RIGHT(t), key, absent, present);
    return balance_node(IM_KEY(t), IM_VAL(t), IM_LEFT(t), nr);
  }
  {
    Scheme_Object *nv;
    nv = produced_value(present, IM_VAL(t), 1);
    return make_node(key, nv, IM_LEFT(t), IM_RIGHT(t));
  }
}

static Scheme_Object *
intmap_set_absent_rec(Scheme_Object *t, Scheme_Object *key, Scheme_Object *val,
                      int *inserted)
{
  int cmp;
  if (IM_EMPTY_P(t)) {
    *inserted = 1;
    return make_node(key, val, scheme_empty_core_intmap, scheme_empty_core_intmap);
  }
  cmp = intmap_key_cmp(key, IM_KEY(t));
  if (cmp < 0) {
    Scheme_Object *nl;
    nl = intmap_set_absent_rec(IM_LEFT(t), key, val, inserted);
    if (*inserted)
      return balance_node(IM_KEY(t), IM_VAL(t), nl, IM_RIGHT(t));
    return t;
  }
  if (cmp > 0) {
    Scheme_Object *nr;
    nr = intmap_set_absent_rec(IM_RIGHT(t), key, val, inserted);
    if (*inserted)
      return balance_node(IM_KEY(t), IM_VAL(t), IM_LEFT(t), nr);
    return t;
  }
  *inserted = 0;
  return t;
}

/* mode: 0 = always, 1 = eq?, 2 = equal? */
static int
value_matches(int mode, Scheme_Object *expected, Scheme_Object *actual)
{
  if (mode == 0)
    return 1;
  if (mode == 1)
    return SAME_OBJ(expected, actual);
  return scheme_equal(expected, actual);
}

static Scheme_Object *
intmap_replace_rec(Scheme_Object *t, Scheme_Object *key,
                   int mode, Scheme_Object *expected, Scheme_Object *val,
                   int *changed)
{
  int cmp;
  if (IM_EMPTY_P(t)) {
    *changed = 0;
    return t;
  }
  cmp = intmap_key_cmp(key, IM_KEY(t));
  if (cmp < 0) {
    Scheme_Object *nl;
    nl = intmap_replace_rec(IM_LEFT(t), key, mode, expected, val, changed);
    if (*changed)
      return balance_node(IM_KEY(t), IM_VAL(t), nl, IM_RIGHT(t));
    return t;
  }
  if (cmp > 0) {
    Scheme_Object *nr;
    nr = intmap_replace_rec(IM_RIGHT(t), key, mode, expected, val, changed);
    if (*changed)
      return balance_node(IM_KEY(t), IM_VAL(t), IM_LEFT(t), nr);
    return t;
  }
  if (value_matches(mode, expected, IM_VAL(t))) {
    *changed = 1;
    return make_node(key, val, IM_LEFT(t), IM_RIGHT(t));
  }
  *changed = 0;
  return t;
}

static Scheme_Object *
intmap_remove_rec(Scheme_Object *t, Scheme_Object *key,
                  int mode, Scheme_Object *expected, int *removed)
{
  int cmp;
  if (IM_EMPTY_P(t)) {
    *removed = 0;
    return t;
  }
  cmp = intmap_key_cmp(key, IM_KEY(t));
  if (cmp < 0) {
    Scheme_Object *nl;
    nl = intmap_remove_rec(IM_LEFT(t), key, mode, expected, removed);
    if (*removed)
      return balance_node(IM_KEY(t), IM_VAL(t), nl, IM_RIGHT(t));
    return t;
  }
  if (cmp > 0) {
    Scheme_Object *nr;
    nr = intmap_remove_rec(IM_RIGHT(t), key, mode, expected, removed);
    if (*removed)
      return balance_node(IM_KEY(t), IM_VAL(t), IM_LEFT(t), nr);
    return t;
  }
  if (value_matches(mode, expected, IM_VAL(t))) {
    *removed = 1;
    return glue_nodes(IM_LEFT(t), IM_RIGHT(t));
  }
  *removed = 0;
  return t;
}

static Scheme_Object *
range_to_list_rec(Scheme_Object *t, Scheme_Object *lo, Scheme_Object *hi,
                  int incl_lo, int incl_hi, Scheme_Object *acc)
{
  Scheme_Object *key;
  int above_lo, below_hi, maybe_left, maybe_right, c;

  if (IM_EMPTY_P(t))
    return acc;

  key = IM_KEY(t);
  if (SCHEME_FALSEP(lo)) {
    above_lo = 1;
    maybe_left = 1;
  } else {
    c = intmap_key_cmp(key, lo);
    above_lo = incl_lo ? (c >= 0) : (c > 0);
    maybe_left = (c > 0);
  }

  if (SCHEME_FALSEP(hi)) {
    below_hi = 1;
    maybe_right = 1;
  } else {
    c = intmap_key_cmp(key, hi);
    below_hi = incl_hi ? (c <= 0) : (c < 0);
    maybe_right = (c < 0);
  }

  if (maybe_right)
    acc = range_to_list_rec(IM_RIGHT(t), lo, hi, incl_lo, incl_hi, acc);
  if (above_lo && below_hi) {
    Scheme_Object *pr;
    pr = scheme_make_pair(key, IM_VAL(t));
    acc = scheme_make_pair(pr, acc);
  }
  if (maybe_left)
    acc = range_to_list_rec(IM_LEFT(t), lo, hi, incl_lo, incl_hi, acc);
  return acc;
}

Scheme_Object *
scheme_intmap_to_alist(Scheme_Object *im)
{
  return range_to_list_rec(im, scheme_false, scheme_false, 1, 0, scheme_null);
}

static Scheme_Object *
build_from_sorted_snap(Scheme_Object *snap, intptr_t start, intptr_t end)
{
  intptr_t mid;
  Scheme_Object *entry, *left, *right;
  if (start >= end)
    return scheme_empty_core_intmap;
  mid = start + ((end - start) / 2);
  entry = SCHEME_VEC_ELS(snap)[mid];
  left = build_from_sorted_snap(snap, start, mid);
  right = build_from_sorted_snap(snap, mid + 1, end);
  return make_node(SCHEME_CAR(entry), SCHEME_CDR(entry), left, right);
}

Scheme_Object *
scheme_intmap_from_compact_pairs(Scheme_Object *snap, struct CPort *port)
{
  intptr_t len, i;
  Scheme_Object *prev = NULL;

  len = SCHEME_VEC_SIZE(snap);
  if (len == 0)
    return scheme_empty_core_intmap;
  for (i = 0; i < len; i++) {
    Scheme_Object *entry, *k;
    entry = SCHEME_VEC_ELS(snap)[i];
    k = SCHEME_CAR(entry);
    if (!is_exact_int(k))
      scheme_ill_formed_code(port);
    if (prev && (intmap_key_cmp(prev, k) >= 0))
      scheme_ill_formed_code(port);
    prev = k;
  }
  return build_from_sorted_snap(snap, 0, len);
}

/* ======================================================================
   Default prop:equal+hash procedures on scheme_intmap_stype
   ====================================================================== */

static Scheme_Object *
intmap_equal_proc(int argc, Scheme_Object *argv[])
{
  Scheme_Object *a = argv[0], *b = argv[1], *recur = argv[2];
  Scheme_Object *args[2];

  if (!scheme_is_core_intmap(b))
    return scheme_false;
  if (IM_SIZE(a) != IM_SIZE(b))
    return scheme_false;
  args[0] = scheme_intmap_to_alist(a);
  args[1] = scheme_intmap_to_alist(b);
  return _scheme_apply(recur, 2, args);
}

static Scheme_Object *
intmap_hash_proc(int argc, Scheme_Object *argv[])
{
  Scheme_Object *a = argv[0], *recur = argv[1];
  Scheme_Object *args[1];

  args[0] = scheme_intmap_to_alist(a);
  return _scheme_apply(recur, 1, args);
}

/* ======================================================================
   Kernel primitives
   ====================================================================== */

static Scheme_Object *
core_intmap_p_prim(int argc, Scheme_Object *argv[])
{
  return scheme_is_core_intmap(argv[0]) ? scheme_true : scheme_false;
}

static Scheme_Object *
core_intmap_empty_prim(int argc, Scheme_Object *argv[])
{
  return scheme_empty_core_intmap;
}

static Scheme_Object *
core_intmap_empty_p_prim(int argc, Scheme_Object *argv[])
{
  return SAME_OBJ(argv[0], scheme_empty_core_intmap) ? scheme_true : scheme_false;
}

static Scheme_Object *
core_intmap_count_prim(int argc, Scheme_Object *argv[])
{
  check_intmap_arg("core-intmap-count", 0, argc, argv);
  return IM_SIZE_OBJ(argv[0]);
}

static Scheme_Object *
core_intmap_ref_prim(int argc, Scheme_Object *argv[])
{
  Scheme_Object *t, *key;
  int cmp;
  check_intmap_arg("core-intmap-ref", 0, argc, argv);
  check_key_arg("core-intmap-ref", 1, argc, argv);
  t = argv[0];
  key = argv[1];
  while (!IM_EMPTY_P(t)) {
    cmp = intmap_key_cmp(key, IM_KEY(t));
    if (cmp < 0)
      t = IM_LEFT(t);
    else if (cmp > 0)
      t = IM_RIGHT(t);
    else
      return IM_VAL(t);
  }
  return argv[2];
}

static Scheme_Object *
core_intmap_has_key_p_prim(int argc, Scheme_Object *argv[])
{
  Scheme_Object *t, *key;
  int cmp;
  check_intmap_arg("core-intmap-has-key?", 0, argc, argv);
  check_key_arg("core-intmap-has-key?", 1, argc, argv);
  t = argv[0];
  key = argv[1];
  while (!IM_EMPTY_P(t)) {
    cmp = intmap_key_cmp(key, IM_KEY(t));
    if (cmp < 0)
      t = IM_LEFT(t);
    else if (cmp > 0)
      t = IM_RIGHT(t);
    else
      return scheme_true;
  }
  return scheme_false;
}

static Scheme_Object *
core_intmap_set_prim(int argc, Scheme_Object *argv[])
{
  check_intmap_arg("core-intmap-set", 0, argc, argv);
  check_key_arg("core-intmap-set", 1, argc, argv);
  return scheme_intmap_set(argv[0], argv[1], argv[2]);
}

static Scheme_Object *
core_intmap_update_prim(int argc, Scheme_Object *argv[])
{
  check_intmap_arg("core-intmap-update", 0, argc, argv);
  check_key_arg("core-intmap-update", 1, argc, argv);
  return intmap_update_rec(argv[0], argv[1], argv[2], argv[3]);
}

static Scheme_Object *
core_intmap_set_absent_prim(int argc, Scheme_Object *argv[])
{
  int inserted = 0;
  Scheme_Object *vals[2];
  check_intmap_arg("core-intmap-set/absent", 0, argc, argv);
  check_key_arg("core-intmap-set/absent", 1, argc, argv);
  vals[0] = intmap_set_absent_rec(argv[0], argv[1], argv[2], &inserted);
  vals[1] = inserted ? scheme_true : scheme_false;
  return scheme_values(2, vals);
}

static Scheme_Object *
core_intmap_replace_prim(int argc, Scheme_Object *argv[])
{
  int changed = 0;
  Scheme_Object *vals[2];
  check_intmap_arg("core-intmap-replace", 0, argc, argv);
  check_key_arg("core-intmap-replace", 1, argc, argv);
  vals[0] = intmap_replace_rec(argv[0], argv[1], 0, scheme_false, argv[2], &changed);
  vals[1] = changed ? scheme_true : scheme_false;
  return scheme_values(2, vals);
}

static Scheme_Object *
core_intmap_replace_eq_prim(int argc, Scheme_Object *argv[])
{
  int changed = 0;
  Scheme_Object *vals[2];
  check_intmap_arg("core-intmap-replace/eq", 0, argc, argv);
  check_key_arg("core-intmap-replace/eq", 1, argc, argv);
  vals[0] = intmap_replace_rec(argv[0], argv[1], 1, argv[2], argv[3], &changed);
  vals[1] = changed ? scheme_true : scheme_false;
  return scheme_values(2, vals);
}

static Scheme_Object *
core_intmap_replace_equal_prim(int argc, Scheme_Object *argv[])
{
  int changed = 0;
  Scheme_Object *vals[2];
  check_intmap_arg("core-intmap-replace/equal", 0, argc, argv);
  check_key_arg("core-intmap-replace/equal", 1, argc, argv);
  vals[0] = intmap_replace_rec(argv[0], argv[1], 2, argv[2], argv[3], &changed);
  vals[1] = changed ? scheme_true : scheme_false;
  return scheme_values(2, vals);
}

static Scheme_Object *
core_intmap_remove_prim(int argc, Scheme_Object *argv[])
{
  int removed = 0;
  check_intmap_arg("core-intmap-remove", 0, argc, argv);
  check_key_arg("core-intmap-remove", 1, argc, argv);
  return intmap_remove_rec(argv[0], argv[1], 0, scheme_false, &removed);
}

static Scheme_Object *
core_intmap_remove_eq_prim(int argc, Scheme_Object *argv[])
{
  int removed = 0;
  Scheme_Object *vals[2];
  check_intmap_arg("core-intmap-remove/eq", 0, argc, argv);
  check_key_arg("core-intmap-remove/eq", 1, argc, argv);
  vals[0] = intmap_remove_rec(argv[0], argv[1], 1, argv[2], &removed);
  vals[1] = removed ? scheme_true : scheme_false;
  return scheme_values(2, vals);
}

static Scheme_Object *
core_intmap_remove_equal_prim(int argc, Scheme_Object *argv[])
{
  int removed = 0;
  Scheme_Object *vals[2];
  check_intmap_arg("core-intmap-remove/equal", 0, argc, argv);
  check_key_arg("core-intmap-remove/equal", 1, argc, argv);
  vals[0] = intmap_remove_rec(argv[0], argv[1], 2, argv[2], &removed);
  vals[1] = removed ? scheme_true : scheme_false;
  return scheme_values(2, vals);
}

static Scheme_Object *
search_bound_entry(Scheme_Object *t, Scheme_Object *key,
                   int upper, int inclusive, Scheme_Object *defval)
{
  Scheme_Object *best = NULL;
  int cmp, ok;
  while (!IM_EMPTY_P(t)) {
    cmp = intmap_key_cmp(IM_KEY(t), key);
    if (!upper) {
      ok = inclusive ? (cmp <= 0) : (cmp < 0);
      if (ok) {
        best = t;
        t = IM_RIGHT(t);
      } else {
        t = IM_LEFT(t);
      }
    } else {
      ok = inclusive ? (cmp >= 0) : (cmp > 0);
      if (ok) {
        best = t;
        t = IM_LEFT(t);
      } else {
        t = IM_RIGHT(t);
      }
    }
  }
  if (best)
    return scheme_make_pair(IM_KEY(best), IM_VAL(best));
  return defval;
}

static Scheme_Object *
core_intmap_entry_lt_prim(int argc, Scheme_Object *argv[])
{
  check_intmap_arg("core-intmap-entry<", 0, argc, argv);
  check_key_arg("core-intmap-entry<", 1, argc, argv);
  return search_bound_entry(argv[0], argv[1], 0, 0, argv[2]);
}

static Scheme_Object *
core_intmap_entry_le_prim(int argc, Scheme_Object *argv[])
{
  check_intmap_arg("core-intmap-entry<=", 0, argc, argv);
  check_key_arg("core-intmap-entry<=", 1, argc, argv);
  return search_bound_entry(argv[0], argv[1], 0, 1, argv[2]);
}

static Scheme_Object *
core_intmap_entry_gt_prim(int argc, Scheme_Object *argv[])
{
  check_intmap_arg("core-intmap-entry>", 0, argc, argv);
  check_key_arg("core-intmap-entry>", 1, argc, argv);
  return search_bound_entry(argv[0], argv[1], 1, 0, argv[2]);
}

static Scheme_Object *
core_intmap_entry_ge_prim(int argc, Scheme_Object *argv[])
{
  check_intmap_arg("core-intmap-entry>=", 0, argc, argv);
  check_key_arg("core-intmap-entry>=", 1, argc, argv);
  return search_bound_entry(argv[0], argv[1], 1, 1, argv[2]);
}

static Scheme_Object *
core_intmap_min_entry_prim(int argc, Scheme_Object *argv[])
{
  Scheme_Object *t;
  check_intmap_arg("core-intmap-min-entry", 0, argc, argv);
  t = argv[0];
  if (IM_EMPTY_P(t))
    return argv[1];
  while (!IM_EMPTY_P(IM_LEFT(t))) {
    t = IM_LEFT(t);
  }
  return scheme_make_pair(IM_KEY(t), IM_VAL(t));
}

static Scheme_Object *
core_intmap_max_entry_prim(int argc, Scheme_Object *argv[])
{
  Scheme_Object *t;
  check_intmap_arg("core-intmap-max-entry", 0, argc, argv);
  t = argv[0];
  if (IM_EMPTY_P(t))
    return argv[1];
  while (!IM_EMPTY_P(IM_RIGHT(t))) {
    t = IM_RIGHT(t);
  }
  return scheme_make_pair(IM_KEY(t), IM_VAL(t));
}

static Scheme_Object *
core_intmap_range_to_list_prim(int argc, Scheme_Object *argv[])
{
  check_intmap_arg("core-intmap-range->list", 0, argc, argv);
  if (SCHEME_TRUEP(argv[1]))
    check_key_arg("core-intmap-range->list", 1, argc, argv);
  if (SCHEME_TRUEP(argv[2]))
    check_key_arg("core-intmap-range->list", 2, argc, argv);
  return range_to_list_rec(argv[0], argv[1], argv[2],
                           SCHEME_TRUEP(argv[3]), SCHEME_TRUEP(argv[4]),
                           scheme_null);
}

static Scheme_Object *
sorted_vec_ref(Scheme_Object *vec, intptr_t i)
{
  if (SCHEME_VECTORP(vec))
    return SCHEME_VEC_ELS(vec)[i];
  return scheme_chaperone_vector_ref(vec, i);
}

static Scheme_Object *
core_sorted_vector_to_intmap_prim(int argc, Scheme_Object *argv[])
{
  Scheme_Object *vec = argv[0], *snap, *prev = NULL;
  intptr_t len, i;

  if (!SCHEME_CHAPERONE_VECTORP(vec))
    scheme_wrong_contract("sorted-vector->intmap", "vector?", 0, argc, argv);

  len = SCHEME_VEC_SIZE(SCHEME_NP_CHAPERONEP(vec) ? SCHEME_CHAPERONE_VAL(vec) : vec);
  if (len == 0)
    return scheme_empty_core_intmap;

  snap = scheme_make_vector(len, NULL);
  for (i = 0; i < len; i++) {
    Scheme_Object *entry, *k, *v, *pr;
    entry = sorted_vec_ref(vec, i);
    if (!SCHEME_PAIRP(entry))
      scheme_wrong_contract("sorted-vector->intmap", "pair?", -1, 0, &entry);
    k = SCHEME_CAR(entry);
    v = SCHEME_CDR(entry);
    if (!is_exact_int(k))
      scheme_wrong_contract("sorted-vector->intmap", "exact-integer?", -1, 0, &k);
    if (prev && (intmap_key_cmp(prev, k) >= 0)) {
      scheme_contract_error("sorted-vector->intmap",
                            "expected strictly increasing integer keys",
                            "previous key", 1, prev,
                            "key", 1, k,
                            NULL);
    }
    pr = scheme_make_pair(k, v);
    SCHEME_VEC_ELS(snap)[i] = pr;
    prev = k;
  }

  return build_from_sorted_snap(snap, 0, len);
}

/* Wrapped item for stable literal mergesort: (key . (orig_idx . (key . val))) */
XFORM_NONGCING static int
wrapped_entry_lt(Scheme_Object *a, Scheme_Object *b)
{
  int cmp;
  cmp = intmap_key_cmp(SCHEME_CAR(a), SCHEME_CAR(b));
  if (cmp < 0)
    return 1;
  if (cmp > 0)
    return 0;
  return SCHEME_INT_VAL(SCHEME_CAR(SCHEME_CDR(a)))
       < SCHEME_INT_VAL(SCHEME_CAR(SCHEME_CDR(b)));
}

static Scheme_Object *
sort_wrapped_entries(Scheme_Object *src, intptr_t len)
{
  Scheme_Object *dst;
  intptr_t width;

  dst = scheme_make_vector(len, NULL);
  for (width = 1; width < len; width *= 2) {
    intptr_t lo;
    for (lo = 0; lo < len; lo += 2 * width) {
      intptr_t mid = lo + width;
      intptr_t hi = lo + 2 * width;
      intptr_t p, q, out;
      if (mid > len) mid = len;
      if (hi > len) hi = len;
      p = lo;
      q = mid;
      for (out = lo; out < hi; out++) {
        if (p < mid && (q >= hi || wrapped_entry_lt(SCHEME_VEC_ELS(src)[p],
                                                    SCHEME_VEC_ELS(src)[q]))) {
          SCHEME_VEC_ELS(dst)[out] = SCHEME_VEC_ELS(src)[p++];
        } else {
          SCHEME_VEC_ELS(dst)[out] = SCHEME_VEC_ELS(src)[q++];
        }
      }
    }
    {
      Scheme_Object *tmp = src;
      src = dst;
      dst = tmp;
    }
  }
  return src;
}

Scheme_Object *
scheme_core_intmap_literal_to_intmap(int argc, Scheme_Object *argv[])
{
  Scheme_Object *datum = argv[0];
  int accept_unordered = SCHEME_TRUEP(argv[1]);
  int accept_dups = SCHEME_TRUEP(argv[2]);
  intptr_t len = 0, i;
  Scheme_Object *p, *raw, *prev = NULL;
  int needs_sort = 0, needs_compact = 0;

  for (p = datum; SCHEME_PAIRP(p); p = SCHEME_CDR(p)) {
    len++;
  }
  if (!SCHEME_NULLP(p)) {
    scheme_signal_error("core-intmap-literal->intmap: entry-list is not a proper list: %V",
                        datum);
    return NULL;
  }
  if (len == 0)
    return scheme_empty_core_intmap;

  raw = scheme_make_vector(len, NULL);
  for (i = 0, p = datum; i < len; i++, p = SCHEME_CDR(p)) {
    Scheme_Object *entry, *k, *pair_copy;
    int cmp;
    entry = SCHEME_CAR(p);
    if (!SCHEME_PAIRP(entry))
      scheme_wrong_contract("core-intmap-literal->intmap", "pair?", -1, 0, &entry);
    k = SCHEME_CAR(entry);
    if (!is_exact_int(k))
      scheme_wrong_contract("core-intmap-literal->intmap", "exact-integer?", -1, 0, &k);
    pair_copy = scheme_make_pair(k, SCHEME_CDR(entry));
    SCHEME_VEC_ELS(raw)[i] = pair_copy;

    if (prev) {
      cmp = intmap_key_cmp(prev, k);
      if (cmp == 0) {
        if (accept_dups) {
          needs_compact = 1;
        } else if (accept_unordered) {
          scheme_contract_error("core-intmap-literal->intmap",
                                "duplicate key",
                                "key", 1, k,
                                NULL);
        } else {
          scheme_contract_error("core-intmap-literal->intmap",
                                "expected strictly increasing integer keys",
                                "previous key", 1, prev,
                                "key", 1, k,
                                NULL);
        }
      } else if (cmp > 0) {
        if (accept_unordered) {
          needs_sort = 1;
        } else {
          scheme_contract_error("core-intmap-literal->intmap",
                                "expected strictly increasing integer keys",
                                "previous key", 1, prev,
                                "key", 1, k,
                                NULL);
        }
      }
    }
    prev = k;
  }

  if (!needs_sort && !needs_compact)
    return build_from_sorted_snap(raw, 0, len);

  if (needs_sort) {
    Scheme_Object *wrapped;
    wrapped = scheme_make_vector(len, NULL);
    for (i = 0; i < len; i++) {
      Scheme_Object *e, *idx_obj, *inner_pr, *outer_pr;
      e = SCHEME_VEC_ELS(raw)[i];
      idx_obj = scheme_make_integer(i);
      inner_pr = scheme_make_pair(idx_obj, e);
      outer_pr = scheme_make_pair(SCHEME_CAR(e), inner_pr);
      SCHEME_VEC_ELS(wrapped)[i] = outer_pr;
    }
    wrapped = sort_wrapped_entries(wrapped, len);
    for (i = 0; i < len; i++) {
      SCHEME_VEC_ELS(raw)[i] = SCHEME_CDR(SCHEME_CDR(SCHEME_VEC_ELS(wrapped)[i]));
    }
  }

  /* Compact sorted entries in `raw`, checking duplicates if !accept_dups */
  {
    Scheme_Object *out, *cur, *cur_k;
    intptr_t out_i = 0;

    out = scheme_make_vector(len, NULL);
    cur = SCHEME_VEC_ELS(raw)[0];
    cur_k = SCHEME_CAR(cur);

    for (i = 1; i < len; i++) {
      Scheme_Object *nxt, *nxt_k;
      nxt = SCHEME_VEC_ELS(raw)[i];
      nxt_k = SCHEME_CAR(nxt);
      if (intmap_key_cmp(cur_k, nxt_k) == 0) {
        if (!accept_dups) {
          scheme_contract_error("core-intmap-literal->intmap",
                                "duplicate key",
                                "key", 1, nxt_k,
                                NULL);
        }
        cur = nxt;
      } else {
        SCHEME_VEC_ELS(out)[out_i++] = cur;
        cur = nxt;
        cur_k = nxt_k;
      }
    }
    SCHEME_VEC_ELS(out)[out_i++] = cur;
    return build_from_sorted_snap(out, 0, out_i);
  }
}

/* ======================================================================
   Cursor primitives
   ====================================================================== */

static Scheme_Object *
push_left(Scheme_Object *t, Scheme_Object *stack)
{
  while (!IM_EMPTY_P(t)) {
    stack = scheme_make_pair(t, stack);
    t = IM_LEFT(t);
  }
  return stack;
}

static Scheme_Object *
push_right(Scheme_Object *t, Scheme_Object *stack)
{
  while (!IM_EMPTY_P(t)) {
    stack = scheme_make_pair(t, stack);
    t = IM_RIGHT(t);
  }
  return stack;
}

static Scheme_Object *
push_left_from(Scheme_Object *t, Scheme_Object *stack,
               Scheme_Object *lo, int incl_lo)
{
  int c;
  while (!IM_EMPTY_P(t)) {
    if (SCHEME_TRUEP(lo)) {
      c = intmap_key_cmp(IM_KEY(t), lo);
      if ((c < 0) || (!incl_lo && (c == 0))) {
        t = IM_RIGHT(t);
        continue;
      }
    }
    stack = scheme_make_pair(t, stack);
    t = IM_LEFT(t);
  }
  return stack;
}

static Scheme_Object *
push_right_from(Scheme_Object *t, Scheme_Object *stack,
                Scheme_Object *hi, int incl_hi)
{
  int c;
  while (!IM_EMPTY_P(t)) {
    if (SCHEME_TRUEP(hi)) {
      c = intmap_key_cmp(IM_KEY(t), hi);
      if ((c > 0) || (!incl_hi && (c == 0))) {
        t = IM_LEFT(t);
        continue;
      }
    }
    stack = scheme_make_pair(t, stack);
    t = IM_RIGHT(t);
  }
  return stack;
}

static Scheme_Object *
make_cursor_or_false(Scheme_Object *stack, int rev,
                     Scheme_Object *bound, int incl_bound)
{
  Scheme_Object *a[4];
  if (SCHEME_NULLP(stack))
    return scheme_false;
  if (SCHEME_TRUEP(bound)) {
    Scheme_Object *k;
    int c, ok;
    k = IM_KEY(SCHEME_CAR(stack));
    c = intmap_key_cmp(k, bound);
    ok = rev ? (incl_bound ? (c >= 0) : (c > 0))
             : (incl_bound ? (c <= 0) : (c < 0));
    if (!ok)
      return scheme_false;
  }
  a[0] = stack;
  a[1] = rev ? scheme_true : scheme_false;
  a[2] = bound;
  a[3] = incl_bound ? scheme_true : scheme_false;
  return scheme_make_struct_instance(intmap_cursor_stype, 4, a);
}

static Scheme_Object *
core_intmap_cursor_start_prim(int argc, Scheme_Object *argv[])
{
  int rev = SCHEME_TRUEP(argv[1]);
  Scheme_Object *lo = argv[2], *hi = argv[3], *stack;
  int incl_lo = SCHEME_TRUEP(argv[4]), incl_hi = SCHEME_TRUEP(argv[5]);

  check_intmap_arg("core-intmap-cursor-start", 0, argc, argv);
  if (SCHEME_TRUEP(lo))
    check_key_arg("core-intmap-cursor-start", 2, argc, argv);
  if (SCHEME_TRUEP(hi))
    check_key_arg("core-intmap-cursor-start", 3, argc, argv);

  if (rev) {
    stack = push_right_from(argv[0], scheme_null, hi, incl_hi);
    return make_cursor_or_false(stack, 1, lo, incl_lo);
  } else {
    stack = push_left_from(argv[0], scheme_null, lo, incl_lo);
    return make_cursor_or_false(stack, 0, hi, incl_hi);
  }
}

static Scheme_Object *
core_intmap_cursor_key_prim(int argc, Scheme_Object *argv[])
{
  Scheme_Object *stack;
  check_cursor_arg("core-intmap-cursor-key", 0, argc, argv);
  stack = CUR_STACK(argv[0]);
  if (SCHEME_NULLP(stack))
    scheme_contract_error("core-intmap-cursor-key", "empty cursor", NULL);
  return IM_KEY(SCHEME_CAR(stack));
}

static Scheme_Object *
core_intmap_cursor_value_prim(int argc, Scheme_Object *argv[])
{
  Scheme_Object *stack;
  check_cursor_arg("core-intmap-cursor-value", 0, argc, argv);
  stack = CUR_STACK(argv[0]);
  if (SCHEME_NULLP(stack))
    scheme_contract_error("core-intmap-cursor-value", "empty cursor", NULL);
  return IM_VAL(SCHEME_CAR(stack));
}

static Scheme_Object *
cursor_advance(Scheme_Object *cursor)
{
  Scheme_Object *stack = CUR_STACK(cursor);
  Scheme_Object *node, *rest, *next_stack;
  int rev = SCHEME_TRUEP(CUR_REV(cursor));

  if (SCHEME_NULLP(stack))
    return scheme_false;
  node = SCHEME_CAR(stack);
  rest = SCHEME_CDR(stack);
  if (rev)
    next_stack = push_right(IM_LEFT(node), rest);
  else
    next_stack = push_left(IM_RIGHT(node), rest);
  return make_cursor_or_false(next_stack, rev, CUR_BOUND(cursor),
                              SCHEME_TRUEP(CUR_INCL(cursor)));
}

static Scheme_Object *
core_intmap_cursor_next_prim(int argc, Scheme_Object *argv[])
{
  check_cursor_arg("core-intmap-cursor-next", 0, argc, argv);
  return cursor_advance(argv[0]);
}

static Scheme_Object *
core_intmap_cursor_kvn_prim(int argc, Scheme_Object *argv[])
{
  Scheme_Object *stack, *top, *vals[3];
  check_cursor_arg("core-intmap-cursor-key+value+next", 0, argc, argv);
  stack = CUR_STACK(argv[0]);
  if (SCHEME_NULLP(stack))
    scheme_contract_error("core-intmap-cursor-key+value+next", "empty cursor", NULL);
  top = SCHEME_CAR(stack);
  vals[0] = IM_KEY(top);
  vals[1] = IM_VAL(top);
  vals[2] = cursor_advance(argv[0]);
  return scheme_values(3, vals);
}

/* ======================================================================
   Shape stats & unsafe property hook
   ====================================================================== */

XFORM_NONGCING static intptr_t
intmap_height(Scheme_Object *t)
{
  intptr_t lh, rh;
  if (IM_EMPTY_P(t))
    return 0;
  lh = intmap_height(IM_LEFT(t));
  rh = intmap_height(IM_RIGHT(t));
  return 1 + ((lh > rh) ? lh : rh);
}

XFORM_NONGCING static intptr_t
intmap_max_imbalance(Scheme_Object *t)
{
  intptr_t diff, li, ri, best;
  if (IM_EMPTY_P(t))
    return 0;
  diff = IM_SIZE(IM_LEFT(t)) - IM_SIZE(IM_RIGHT(t));
  if (diff < 0)
    diff = -diff;
  li = intmap_max_imbalance(IM_LEFT(t));
  ri = intmap_max_imbalance(IM_RIGHT(t));
  best = (diff > li) ? diff : li;
  return (best > ri) ? best : ri;
}

static Scheme_Object *
core_intmap_shape_stats_prim(int argc, Scheme_Object *argv[])
{
  Scheme_Hash_Table *ht;
  Scheme_Object *k_sym, *v_obj;
  intptr_t h, imb;

  check_intmap_arg("core-intmap-shape-stats", 0, argc, argv);
  ht = scheme_make_hash_table(SCHEME_hash_ptr);
  k_sym = scheme_intern_symbol("backend");
  v_obj = scheme_intern_symbol("core");
  scheme_hash_set(ht, k_sym, v_obj);
  k_sym = scheme_intern_symbol("count");
  scheme_hash_set(ht, k_sym, IM_SIZE_OBJ(argv[0]));
  h = intmap_height(argv[0]);
  k_sym = scheme_intern_symbol("height");
  v_obj = scheme_make_integer(h);
  scheme_hash_set(ht, k_sym, v_obj);
  imb = intmap_max_imbalance(argv[0]);
  k_sym = scheme_intern_symbol("max-imbalance");
  v_obj = scheme_make_integer(imb);
  scheme_hash_set(ht, k_sym, v_obj);
  return (Scheme_Object *)ht;
}

static Scheme_Object *
core_intmap_install_struct_property_prim(int argc, Scheme_Object *argv[])
{
  if (!SAME_TYPE(SCHEME_TYPE(argv[0]), scheme_struct_property_type)) {
    scheme_wrong_contract("core-intmap-install-struct-property!",
                          "struct-type-property?", 0, argc, argv);
    return NULL;
  }
  scheme_install_intmap_place_property(argv[0], argv[1]);
  return scheme_void;
}

/* ======================================================================
   Startup initialization
   ====================================================================== */

/* Properties installed with core-intmap-install-struct-property! (such
   as prop:sequence) are kept per place in scheme_intmap_place_props,
   which the property predicates and accessors in "struct.c" consult. The
   JIT inlines those predicates and accessors: for a struct type whose
   properties are in an array, it searches the array and answers "absent"
   by itself, so it never sees the installed properties (a `for` over an
   intmap then fails with JIT enabled). For a struct type whose properties
   are in a hash table, the JIT always takes the slow path, which goes
   through "struct.c". */
static void
use_hash_table_props(Scheme_Struct_Type *stype)
{
  Scheme_Hash_Table *ht;
  int i;

  if (stype->num_props < 0)
    return;
  ht = scheme_make_hash_table(SCHEME_hash_ptr);
  for (i = 0; i < stype->num_props; i++) {
    scheme_hash_set(ht, SCHEME_CAR(stype->props[i]), SCHEME_CDR(stype->props[i]));
  }
  stype->props = (Scheme_Object **)ht;
  stype->num_props = -1;
}

static void
add_prim_entry(Scheme_Startup_Env *env, const char *name, Scheme_Object *p)
{
  scheme_addto_prim_instance(name, p, env);
}

void
scheme_init_intmap(Scheme_Startup_Env *env)
{
  Scheme_Object *insp, *eq_p, *h1_p, *h2_p, *eq_list, *props, *p, *sym, *pr, *a[5];
  char immut5[5] = { 1, 1, 1, 1, 1 };
  char immut4[4] = { 1, 1, 1, 1 };

  REGISTER_SO(scheme_intmap_stype);
  REGISTER_SO(intmap_cursor_stype);
  REGISTER_SO(scheme_empty_core_intmap);

  /* The initial inspector, not a subinspector of it: code runs under the
     initial inspector or one below it, so no Racket code controls these
     types and `struct?` and `struct->vector` see intmaps and cursors as
     opaque, as on CS, where they are opaque records (the reduced-arity
     procedure struct in "fun.c" uses the same inspector). */
  insp = scheme_get_initial_inspector();

  eq_p = scheme_make_prim_w_arity(intmap_equal_proc, "intmap-equal?", 3, 3);
  h1_p = scheme_make_prim_w_arity(intmap_hash_proc, "intmap-hash-1", 2, 2);
  h2_p = scheme_make_prim_w_arity(intmap_hash_proc, "intmap-hash-2", 2, 2);
  sym = scheme_make_symbol("tag");
  eq_list = scheme_make_vector(4, NULL);
  SCHEME_VEC_ELS(eq_list)[0] = sym;
  SCHEME_VEC_ELS(eq_list)[1] = eq_p;
  SCHEME_VEC_ELS(eq_list)[2] = h1_p;
  SCHEME_VEC_ELS(eq_list)[3] = h2_p;

  p = scheme_get_print_attribute_property();
  sym = scheme_intern_symbol("never");
  pr = scheme_make_pair(p, sym);
  props = scheme_make_pair(pr, scheme_null);
  pr = scheme_make_pair(scheme_equal_property, eq_list);
  props = scheme_make_pair(pr, props);
  pr = scheme_make_pair(scheme_sealed_property, scheme_true);
  props = scheme_make_pair(pr, props);
  pr = scheme_make_pair(scheme_authentic_property, scheme_true);
  props = scheme_make_pair(pr, props);

  /* the name of the node record type on CS (where the empty intmap has a
     record type of its own) */
  sym = scheme_intern_symbol("core-intmap-node");
  scheme_intmap_stype =
    scheme_make_struct_type2(sym, NULL, insp, 5, 0, NULL, props, NULL, immut5, NULL);
  use_hash_table_props((Scheme_Struct_Type *)scheme_intmap_stype);

  pr = scheme_make_pair(scheme_sealed_property, scheme_true);
  props = scheme_make_pair(pr, scheme_null);
  pr = scheme_make_pair(scheme_authentic_property, scheme_true);
  props = scheme_make_pair(pr, props);

  sym = scheme_intern_symbol("core-intmap-cursor");
  intmap_cursor_stype =
    scheme_make_struct_type2(sym, NULL, insp, 4, 0, NULL, props, NULL, immut4, NULL);

  a[0] = scheme_make_integer(0);
  a[1] = scheme_false;
  a[2] = scheme_false;
  a[3] = scheme_false;
  a[4] = scheme_false;
  scheme_empty_core_intmap = scheme_make_struct_instance(scheme_intmap_stype, 5, a);
  IM_LEFT(scheme_empty_core_intmap) = scheme_empty_core_intmap;
  IM_RIGHT(scheme_empty_core_intmap) = scheme_empty_core_intmap;

  /* 29 safe #%kernel primitives */
  p = scheme_make_folding_prim(core_intmap_p_prim, "core-intmap?", 1, 1, 1);
  add_prim_entry(env, "core-intmap?", p);

  p = scheme_make_immed_prim(core_intmap_empty_prim, "core-intmap-empty", 0, 0);
  add_prim_entry(env, "core-intmap-empty", p);

  p = scheme_make_folding_prim(core_intmap_empty_p_prim, "core-intmap-empty?", 1, 1, 1);
  add_prim_entry(env, "core-intmap-empty?", p);

  p = scheme_make_immed_prim(core_intmap_count_prim, "core-intmap-count", 1, 1);
  add_prim_entry(env, "core-intmap-count", p);

  p = scheme_make_immed_prim(core_intmap_ref_prim, "core-intmap-ref", 3, 3);
  add_prim_entry(env, "core-intmap-ref", p);

  p = scheme_make_immed_prim(core_intmap_has_key_p_prim, "core-intmap-has-key?", 2, 2);
  add_prim_entry(env, "core-intmap-has-key?", p);

  p = scheme_make_immed_prim(core_intmap_set_prim, "core-intmap-set", 3, 3);
  add_prim_entry(env, "core-intmap-set", p);

  p = scheme_make_noncm_prim(core_intmap_update_prim, "core-intmap-update", 4, 4);
  add_prim_entry(env, "core-intmap-update", p);

  p = scheme_make_prim_w_arity2(core_intmap_replace_prim, "core-intmap-replace", 3, 3, 2, 2);
  add_prim_entry(env, "core-intmap-replace", p);

  p = scheme_make_prim_w_arity2(core_intmap_set_absent_prim, "core-intmap-set/absent", 3, 3, 2, 2);
  add_prim_entry(env, "core-intmap-set/absent", p);

  p = scheme_make_immed_prim(core_intmap_remove_prim, "core-intmap-remove", 2, 2);
  add_prim_entry(env, "core-intmap-remove", p);

  p = scheme_make_prim_w_arity2(core_intmap_remove_eq_prim, "core-intmap-remove/eq", 3, 3, 2, 2);
  add_prim_entry(env, "core-intmap-remove/eq", p);

  p = scheme_make_prim_w_arity2(core_intmap_remove_equal_prim, "core-intmap-remove/equal", 3, 3, 2, 2);
  add_prim_entry(env, "core-intmap-remove/equal", p);

  p = scheme_make_prim_w_arity2(core_intmap_replace_eq_prim, "core-intmap-replace/eq", 4, 4, 2, 2);
  add_prim_entry(env, "core-intmap-replace/eq", p);

  p = scheme_make_prim_w_arity2(core_intmap_replace_equal_prim, "core-intmap-replace/equal", 4, 4, 2, 2);
  add_prim_entry(env, "core-intmap-replace/equal", p);

  p = scheme_make_immed_prim(core_intmap_entry_lt_prim, "core-intmap-entry<", 3, 3);
  add_prim_entry(env, "core-intmap-entry<", p);

  p = scheme_make_immed_prim(core_intmap_entry_le_prim, "core-intmap-entry<=", 3, 3);
  add_prim_entry(env, "core-intmap-entry<=", p);

  p = scheme_make_immed_prim(core_intmap_entry_gt_prim, "core-intmap-entry>", 3, 3);
  add_prim_entry(env, "core-intmap-entry>", p);

  p = scheme_make_immed_prim(core_intmap_entry_ge_prim, "core-intmap-entry>=", 3, 3);
  add_prim_entry(env, "core-intmap-entry>=", p);

  p = scheme_make_immed_prim(core_intmap_min_entry_prim, "core-intmap-min-entry", 2, 2);
  add_prim_entry(env, "core-intmap-min-entry", p);

  p = scheme_make_immed_prim(core_intmap_max_entry_prim, "core-intmap-max-entry", 2, 2);
  add_prim_entry(env, "core-intmap-max-entry", p);

  p = scheme_make_immed_prim(core_intmap_range_to_list_prim, "core-intmap-range->list", 5, 5);
  add_prim_entry(env, "core-intmap-range->list", p);

  p = scheme_make_immed_prim(core_sorted_vector_to_intmap_prim, "core-sorted-vector->intmap", 1, 1);
  add_prim_entry(env, "core-sorted-vector->intmap", p);

  p = scheme_make_immed_prim(core_intmap_cursor_start_prim, "core-intmap-cursor-start", 6, 6);
  add_prim_entry(env, "core-intmap-cursor-start", p);

  p = scheme_make_immed_prim(core_intmap_cursor_key_prim, "core-intmap-cursor-key", 1, 1);
  add_prim_entry(env, "core-intmap-cursor-key", p);

  p = scheme_make_immed_prim(core_intmap_cursor_value_prim, "core-intmap-cursor-value", 1, 1);
  add_prim_entry(env, "core-intmap-cursor-value", p);

  p = scheme_make_immed_prim(core_intmap_cursor_next_prim, "core-intmap-cursor-next", 1, 1);
  add_prim_entry(env, "core-intmap-cursor-next", p);

  p = scheme_make_prim_w_arity2(core_intmap_cursor_kvn_prim,
                                "core-intmap-cursor-key+value+next",
                                1, 1, 3, 3);
  add_prim_entry(env, "core-intmap-cursor-key+value+next", p);

  p = scheme_make_immed_prim(core_intmap_shape_stats_prim, "core-intmap-shape-stats", 1, 1);
  add_prim_entry(env, "core-intmap-shape-stats", p);
}

void
scheme_init_intmap_unsafe(Scheme_Startup_Env *env)
{
  Scheme_Object *p;
  scheme_switch_prim_instance(env, "#%unsafe");
  p = scheme_make_immed_prim(core_intmap_install_struct_property_prim,
                             "core-intmap-install-struct-property!",
                             2, 2);
  add_prim_entry(env, "core-intmap-install-struct-property!", p);
  scheme_restore_prim_instance(env);
}

void
scheme_init_intmap_places(void)
{
  REGISTER_SO(scheme_intmap_place_props);
  REGISTER_SO(scheme_intmap_custom_writer);
}
