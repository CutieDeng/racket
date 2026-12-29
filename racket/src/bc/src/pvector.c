/* Persistent vectors for Racket BC: a size-measured 2-3 finger tree in
   the shape of Hinze and Paterson's "Finger trees: a simple
   general-purpose data structure".

   A tree at level L holds items: elements when L is 0, level-L nodes
   otherwise.  Its forms are
     Empty   -- the empty pvector at level 0, scheme_false deeper;
     Single  -- a SINGLE-shaped pvector object at level 0, the bare node
                deeper;
     Deep    -- a DEEP-shaped pvector object whose edge digits hold one
                to four items and whose middle is the level-(L+1) tree.
   A node's `level` field is the tree level of the node's parent digit
   minus one: a leaf node (level 0) holds elements, a level-k node holds
   level-(k-1) nodes, all children at one level.  Nodes cache their
   element count as `measure`.  The same object layouts serve every
   level, so the GC traversers are unchanged. */

#include "schpriv.h"

static Scheme_Object *core_pvector_empty;
/* the prop:custom-write procedure installed by racket/pvector, which
   print.c uses in place of the built-in forms when it is set; the
   procedure is allocated by the place that instantiates
   racket/pvector, so the variable is place-local and is registered
   as a root in scheme_init_print_buffers_places() */
THREAD_LOCAL_DECL(Scheme_Object *scheme_pvector_custom_writer);
Scheme_Object *scheme_pvector_empty;

static Scheme_Object *core_pvector_p(int argc, Scheme_Object *argv[]);
static Scheme_Object *core_pvector_empty_prim(int argc, Scheme_Object *argv[]);
static Scheme_Object *core_pvector_empty_p(int argc, Scheme_Object *argv[]);
static Scheme_Object *core_pvector_length_prim(int argc, Scheme_Object *argv[]);
static Scheme_Object *core_pvector_shape_stats(int argc, Scheme_Object *argv[]);
static Scheme_Object *core_vector_to_pvector(int argc, Scheme_Object *argv[]);
static Scheme_Object *core_immutable_vector_to_pvector(int argc, Scheme_Object *argv[]);
static Scheme_Object *core_fresh_vector_to_pvector(int argc, Scheme_Object *argv[]);
static Scheme_Object *core_list_to_pvector(int argc, Scheme_Object *argv[]);
static Scheme_Object *core_make_single_pvector(int argc, Scheme_Object *argv[]);
static Scheme_Object *core_make_deep2_pvector(int argc, Scheme_Object *argv[]);
static Scheme_Object *core_make_deep3_pvector(int argc, Scheme_Object *argv[]);
static Scheme_Object *core_make_deep4_pvector(int argc, Scheme_Object *argv[]);
static Scheme_Object *core_make_pvector(int argc, Scheme_Object *argv[]);
static Scheme_Object *core_pvector_to_vector(int argc, Scheme_Object *argv[]);
static Scheme_Object *core_pvector_to_list(int argc, Scheme_Object *argv[]);
static Scheme_Object *core_pvector_ref_prim(int argc, Scheme_Object *argv[]);
static Scheme_Object *core_unsafe_pvector_length_prim(int argc, Scheme_Object *argv[]);
static Scheme_Object *core_unsafe_pvector_ref_prim(int argc, Scheme_Object *argv[]);
static Scheme_Object *core_unsafe_pvector_view_left_prim(int argc, Scheme_Object *argv[]);
static Scheme_Object *core_unsafe_pvector_view_right_prim(int argc, Scheme_Object *argv[]);
static Scheme_Object *core_pvector_cursor_start_prim(int argc, Scheme_Object *argv[]);
static Scheme_Object *core_pvector_cursor_next_prim(int argc, Scheme_Object *argv[]);
static Scheme_Object *core_pvector_set_prim(int argc, Scheme_Object *argv[]);
static Scheme_Object *core_pvector_cons_left_prim(int argc, Scheme_Object *argv[]);
static Scheme_Object *core_pvector_cons_right_prim(int argc, Scheme_Object *argv[]);
static Scheme_Object *core_pvector_pop_left_prim(int argc, Scheme_Object *argv[]);
static Scheme_Object *core_pvector_pop_right_prim(int argc, Scheme_Object *argv[]);
static Scheme_Object *core_pvector_append_prim(int argc, Scheme_Object *argv[]);
static Scheme_Object *core_pvector_map_prim(int argc, Scheme_Object *argv[]);
static Scheme_Object *core_pvector_for_each_prim(int argc, Scheme_Object *argv[]);
static Scheme_Object *core_pvector_split_at_prim(int argc, Scheme_Object *argv[]);
static Scheme_Object *core_pvector_split_at_right_prim(int argc, Scheme_Object *argv[]);
static Scheme_Object *core_pvector_split_prim(int argc, Scheme_Object *argv[]);
static Scheme_Object *core_pvector_insert_prim(int argc, Scheme_Object *argv[]);
static Scheme_Object *core_pvector_delete_prim(int argc, Scheme_Object *argv[]);
static Scheme_Object *core_pvector_take_prim(int argc, Scheme_Object *argv[]);
static Scheme_Object *core_pvector_drop_prim(int argc, Scheme_Object *argv[]);
static Scheme_Object *core_pvector_take_right_prim(int argc, Scheme_Object *argv[]);
static Scheme_Object *core_pvector_drop_right_prim(int argc, Scheme_Object *argv[]);
static Scheme_Object *core_pvector_copy_prim(int argc, Scheme_Object *argv[]);
static Scheme_Object *core_pvector_view_left(int argc, Scheme_Object *argv[]);
static Scheme_Object *core_pvector_view_right(int argc, Scheme_Object *argv[]);
static int pvector_equal(Scheme_Object *left_obj, Scheme_Object *right_obj,
                         void *cycle_data);
static intptr_t pvector_hash1(Scheme_Object *pv_obj, intptr_t base,
                              void *cycle_data);
static intptr_t pvector_hash2(Scheme_Object *pv_obj, void *cycle_data);

/* The CS runtime packs a node's measure with its level into a fixnum,
   which bounds a pvector at 2^54-1 elements on a 64-bit machine and
   2^23-1 on a 32-bit one; the same bound applies here so that a
   stream or literal that overflows it is rejected on either runtime
   instead of being built */
#ifdef SIXTY_FOUR_BIT_INTEGERS
# define PVECTOR_MAX_LENGTH ((((intptr_t)1) << 54) - 1)
#else
# define PVECTOR_MAX_LENGTH ((((intptr_t)1) << 23) - 1)
#endif

static void check_pvector_measure(const char *who, intptr_t measure)
{
  if (measure > PVECTOR_MAX_LENGTH) {
    scheme_contract_error(who, "pvector too large",
                          "length", 1, scheme_make_integer_value(measure),
                          NULL);
  }
}

/* appending can overshoot the bound by more than one, so the sum is
   checked itself; the message is the CS runtime's */
static void check_pvector_append_length(intptr_t len)
{
  if (len > PVECTOR_MAX_LENGTH) {
    scheme_contract_error("pvector-append", "result length exceeds the maximum pvector length",
                          "result length", 1, scheme_make_integer_value(len),
                          "maximum", 1, scheme_make_integer_value(PVECTOR_MAX_LENGTH),
                          NULL);
  }
}

static void check_pvector_growth(const char *who, intptr_t len)
{
  if (len >= PVECTOR_MAX_LENGTH) {
    scheme_contract_error(who, "result length exceeds the maximum pvector length",
                          "maximum", 1, scheme_make_integer_value(PVECTOR_MAX_LENGTH),
                          NULL);
  }
}

XFORM_NONGCING static int middle_item_level(Scheme_Object *middle);
XFORM_NONGCING static int item_level(Scheme_Object *v);

static Scheme_Object *pvector_from_small_fields(int count,
                                                Scheme_Object *a,
                                                Scheme_Object *b,
                                                Scheme_Object *c,
                                                Scheme_Object *d);
static Scheme_Object *ft_cons_left(Scheme_Object *ft, Scheme_Object *item, int level);
static Scheme_Object *ft_cons_right(Scheme_Object *ft, Scheme_Object *item, int level);
static void ft_view_left(Scheme_Object *ft, int level,
                         Scheme_Object **out_item, Scheme_Object **out_rest);
static void ft_view_right(Scheme_Object *ft, int level,
                          Scheme_Object **out_rest, Scheme_Object **out_item);
static Scheme_Object *ft_app3(Scheme_Object *ft1, Scheme_Object **items, int item_count,
                              Scheme_Object *ft2, int level);
static void ft_split(Scheme_Object *ft, intptr_t index, int level,
                     Scheme_Object **out_left, Scheme_Object **out_item,
                     intptr_t *out_sub, Scheme_Object **out_right);
static Scheme_Object *ft_ref(Scheme_Object *ft, intptr_t index);
static Scheme_Object *ft_set(Scheme_Object *ft, intptr_t index, Scheme_Object *value);
static Scheme_Object *build_ft_from_array(Scheme_Object **items, intptr_t start,
                                          intptr_t count, intptr_t total, int level);
static Scheme_Object *pvector_ref_unsafe(Scheme_Object *pv_obj, intptr_t index);
static Scheme_Object *core_pvector_cursor_value_prim(int argc, Scheme_Object *argv[]);
static Scheme_Object *core_pvector_cursor_value_next_prim(int argc, Scheme_Object *argv[]);
static Scheme_Object *core_pvector_fold_left_prim(int argc, Scheme_Object *argv[]);
static Scheme_Object *core_unsafe_pvector_fold_left_prim(int argc, Scheme_Object *argv[]);
static Scheme_Object *core_unsafe_pvector_for_each_prim(int argc, Scheme_Object *argv[]);
static Scheme_Object *core_pvector_reverse_prim(int argc, Scheme_Object *argv[]);
static Scheme_Object *core_pvector_literal_to_pvector_prim(int argc, Scheme_Object *argv[]);
static Scheme_Object *core_pvector_literal_body_shape_prim(int argc, Scheme_Object *argv[]);
static Scheme_Object *make_pvector_placeholder_prim(int argc, Scheme_Object *argv[]);

/* ------------------------------------------------------------ */
/* Object construction                                           */

static Scheme_Object *
make_pvector_object(int shape, intptr_t len,
                    Scheme_Object *a, Scheme_Object *b,
                    Scheme_Object *c, Scheme_Object *d,
                    int prefix_len, int suffix_len)
{
  Scheme_PVector *pv;

  pv = (Scheme_PVector *)scheme_malloc_tagged(sizeof(Scheme_PVector));
  pv->iso.so.type = scheme_pvector_type;
  pv->length = len;
  pv->shape = shape;
  pv->prefix_len = prefix_len;
  pv->suffix_len = suffix_len;
  pv->reserved = 0;
  pv->a = a;
  pv->b = b;
  pv->c = c;
  pv->d = d;

  return (Scheme_Object *)pv;
}

static Scheme_Object *
make_single_pvector(Scheme_Object *v)
{
  return make_pvector_object(SCHEME_PVECTOR_SINGLE, 1,
                             v, NULL, NULL, NULL,
                             0, 0);
}

/* `len` is the measure of the whole tree: the element count below it */
static Scheme_Object *
make_deep_pvector(intptr_t len, Scheme_Object *prefix,
                  Scheme_Object *middle, Scheme_Object *suffix,
                  int prefix_len, int suffix_len)
{
  return make_pvector_object(SCHEME_PVECTOR_DEEP, len,
                             prefix, middle, suffix, NULL,
                             prefix_len, suffix_len);
}

static Scheme_Object *
make_digit_from_fields(int count,
                       Scheme_Object *a, Scheme_Object *b,
                       Scheme_Object *c, Scheme_Object *d)
{
  Scheme_PVector_Digit *digit;

  digit = (Scheme_PVector_Digit *)scheme_malloc_tagged(sizeof(Scheme_PVector_Digit));
  digit->so.type = scheme_pvector_node_type;
  digit->kind = SCHEME_PVECTOR_NODE_DIGIT;
  digit->count = count;
  digit->level = 0;
  digit->els[0] = (count > 0) ? a : NULL;
  digit->els[1] = (count > 1) ? b : NULL;
  digit->els[2] = (count > 2) ? c : NULL;
  digit->els[3] = (count > 3) ? d : NULL;

  return (Scheme_Object *)digit;
}

static Scheme_Object *
make_digit_from_array(Scheme_Object **items, intptr_t start, int count)
{
  return make_digit_from_fields(count,
                                (count > 0) ? items[start] : NULL,
                                (count > 1) ? items[start + 1] : NULL,
                                (count > 2) ? items[start + 2] : NULL,
                                (count > 3) ? items[start + 3] : NULL);
}

static Scheme_Object *
make_digit_from_vector(Scheme_Object *vec, intptr_t start, int count)
{
  return make_digit_from_fields(count,
                                (count > 0) ? SCHEME_VEC_ELS(vec)[start] : NULL,
                                (count > 1) ? SCHEME_VEC_ELS(vec)[start + 1] : NULL,
                                (count > 2) ? SCHEME_VEC_ELS(vec)[start + 2] : NULL,
                                (count > 3) ? SCHEME_VEC_ELS(vec)[start + 3] : NULL);
}

static Scheme_Object *
make_digit_with_replaced(Scheme_Object *digit_obj, int index, Scheme_Object *value)
{
  Scheme_PVector_Digit *old_digit = (Scheme_PVector_Digit *)digit_obj;
  int count = old_digit->count;

  return make_digit_from_fields(count,
                                (index == 0) ? value : old_digit->els[0],
                                (index == 1) ? value : old_digit->els[1],
                                (index == 2) ? value : old_digit->els[2],
                                (index == 3) ? value : old_digit->els[3]);
}

/* a digit of up to three items with `value` inserted before `index` */
static Scheme_Object *
make_digit_with_inserted(Scheme_Object *digit_obj, int index, Scheme_Object *value)
{
  Scheme_PVector_Digit *old_digit = (Scheme_PVector_Digit *)digit_obj;
  Scheme_Object *els[4];
  int count = old_digit->count, i, pos = 0;

  for (i = 0; i <= count; i++) {
    if (i == index) {
      els[i] = value;
    } else {
      els[i] = old_digit->els[pos];
      pos++;
    }
  }

  return make_digit_from_array(els, 0, count + 1);
}

/* a digit of two or more items without the one at `index` */
static Scheme_Object *
make_digit_without(Scheme_Object *digit_obj, int index)
{
  Scheme_PVector_Digit *old_digit = (Scheme_PVector_Digit *)digit_obj;
  Scheme_Object *els[4];
  int count = old_digit->count, i, pos = 0;

  for (i = 0; i < count; i++) {
    if (i != index) {
      els[pos] = old_digit->els[i];
      pos++;
    }
  }

  return make_digit_from_array(els, 0, count - 1);
}

/* a digit's items as a contiguous prefix of `out` (which holds at least four) */
XFORM_NONGCING static int
digit_items(Scheme_Object *digit_obj, Scheme_Object **out, int start)
{
  Scheme_PVector_Digit *digit = (Scheme_PVector_Digit *)digit_obj;
  int i;

  for (i = 0; i < digit->count; i++) {
    out[start + i] = digit->els[i];
  }

  return digit->count;
}

/* ------------------------------------------------------------ */
/* Nodes                                                         */

XFORM_NONGCING static int
is_tree_node(Scheme_Object *v)
{
  return (SCHEME_PVECTOR_NODEP(v)
          && (SCHEME_PVECTOR_NODE_KIND(v) == SCHEME_PVECTOR_NODE_TREE));
}

/* the measure of an item: an element counts one, a node its cached count */
XFORM_NONGCING static intptr_t
item_measure(Scheme_Object *v)
{
  if (is_tree_node(v)) {
    return SCHEME_PVECTOR_NODE_MEASURE(v);
  } else {
    return 1;
  }
}

static Scheme_Object *
make_node2(int level, Scheme_Object *a, Scheme_Object *b)
{
  Scheme_PVector_Node *node;

  node = (Scheme_PVector_Node *)scheme_malloc_tagged(sizeof(Scheme_PVector_Node));
  node->so.type = scheme_pvector_node_type;
  node->kind = SCHEME_PVECTOR_NODE_TREE;
  node->arity = 2;
  node->level = level;
  node->measure = item_measure(a) + item_measure(b);
  node->a = a;
  node->b = b;
  node->c = NULL;

  return (Scheme_Object *)node;
}

static Scheme_Object *
make_node3(int level, Scheme_Object *a, Scheme_Object *b, Scheme_Object *c)
{
  Scheme_PVector_Node *node;

  node = (Scheme_PVector_Node *)scheme_malloc_tagged(sizeof(Scheme_PVector_Node));
  node->so.type = scheme_pvector_node_type;
  node->kind = SCHEME_PVECTOR_NODE_TREE;
  node->arity = 3;
  node->level = level;
  node->measure = item_measure(a) + item_measure(b) + item_measure(c);
  node->a = a;
  node->b = b;
  node->c = c;

  return (Scheme_Object *)node;
}

XFORM_NONGCING static Scheme_Object *
node_child(Scheme_Object *node_obj, int index)
{
  if (index == 0) {
    return SCHEME_PVECTOR_NODE_A(node_obj);
  } else if (index == 1) {
    return SCHEME_PVECTOR_NODE_B(node_obj);
  } else {
    return SCHEME_PVECTOR_NODE_C(node_obj);
  }
}

/* the element at `index` below a node */
static Scheme_Object *
node_ref(Scheme_Object *node_obj, intptr_t index)
{
  Scheme_PVector_Node *node = (Scheme_PVector_Node *)node_obj;
  intptr_t a_measure, b_measure;

  while (1) {
    if (node->level == 0) {
      if (index == 0) {
        return node->a;
      } else if (index == 1) {
        return node->b;
      } else {
        return node->c;
      }
    }
    a_measure = SCHEME_PVECTOR_NODE_MEASURE(node->a);
    if (index < a_measure) {
      node = (Scheme_PVector_Node *)node->a;
    } else {
      index -= a_measure;
      b_measure = SCHEME_PVECTOR_NODE_MEASURE(node->b);
      if ((node->arity == 2) || (index < b_measure)) {
        node = (Scheme_PVector_Node *)node->b;
      } else {
        index -= b_measure;
        node = (Scheme_PVector_Node *)node->c;
      }
    }
  }
}

static Scheme_Object *
node_set(Scheme_Object *node_obj, intptr_t index, Scheme_Object *value)
{
  Scheme_PVector_Node *node = (Scheme_PVector_Node *)node_obj;
  Scheme_Object *a, *b, *c, *new_child;
  intptr_t a_measure, b_measure;

  a = node->a;
  b = node->b;
  c = node->c;
  if (node->level == 0) {
    if (index == 0) {
      if (SAME_OBJ(a, value)) return node_obj;
      a = value;
    } else if (index == 1) {
      if (SAME_OBJ(b, value)) return node_obj;
      b = value;
    } else {
      if (SAME_OBJ(c, value)) return node_obj;
      c = value;
    }
  } else {
    a_measure = SCHEME_PVECTOR_NODE_MEASURE(a);
    if (index < a_measure) {
      new_child = node_set(a, index, value);
      if (SAME_OBJ(new_child, a)) return node_obj;
      a = new_child;
    } else {
      index -= a_measure;
      b_measure = SCHEME_PVECTOR_NODE_MEASURE(b);
      if ((node->arity == 2) || (index < b_measure)) {
        new_child = node_set(b, index, value);
        if (SAME_OBJ(new_child, b)) return node_obj;
        b = new_child;
      } else {
        new_child = node_set(c, index - b_measure, value);
        if (SAME_OBJ(new_child, c)) return node_obj;
        c = new_child;
      }
    }
  }

  if (node->arity == 2) {
    return make_node2(node->level, a, b);
  } else {
    return make_node3(node->level, a, b, c);
  }
}

/* ------------------------------------------------------------ */
/* Trees                                                         */

XFORM_NONGCING static int
ft_is_empty(Scheme_Object *ft)
{
  return (SCHEME_FALSEP(ft)
          || (SCHEME_PVECTORP(ft) && (SCHEME_PVECTOR_SHAPE(ft) == SCHEME_PVECTOR_EMPTY)));
}

XFORM_NONGCING static int
ft_is_deep(Scheme_Object *ft)
{
  return (SCHEME_PVECTORP(ft) && (SCHEME_PVECTOR_SHAPE(ft) == SCHEME_PVECTOR_DEEP));
}

XFORM_NONGCING static int
ft_is_single(Scheme_Object *ft)
{
  return (is_tree_node(ft)
          || (SCHEME_PVECTORP(ft) && (SCHEME_PVECTOR_SHAPE(ft) == SCHEME_PVECTOR_SINGLE)));
}

XFORM_NONGCING static Scheme_Object *
ft_single_item(Scheme_Object *ft)
{
  if (is_tree_node(ft)) {
    return ft;
  } else {
    return SCHEME_PVECTOR_A(ft);
  }
}

static Scheme_Object *
ft_make_empty(int level)
{
  return level ? scheme_false : core_pvector_empty;
}

static Scheme_Object *
ft_make_single(Scheme_Object *item, int level)
{
  return level ? item : make_single_pvector(item);
}

XFORM_NONGCING static intptr_t
ft_measure(Scheme_Object *ft)
{
  if (SCHEME_FALSEP(ft)) {
    return 0;
  } else if (SCHEME_PVECTORP(ft)) {
    return SCHEME_PVECTOR_LENGTH(ft);
  } else {
    return SCHEME_PVECTOR_NODE_MEASURE(ft);
  }
}

XFORM_NONGCING static intptr_t
digit_measure(Scheme_Object *digit_obj)
{
  Scheme_PVector_Digit *digit = (Scheme_PVector_Digit *)digit_obj;
  intptr_t m = 0;
  int i;

  for (i = 0; i < digit->count; i++) {
    m += item_measure(digit->els[i]);
  }

  return m;
}

XFORM_NONGCING static intptr_t
items_measure(Scheme_Object **items, int start, int count)
{
  intptr_t m = 0;
  int i;

  for (i = 0; i < count; i++) {
    m += item_measure(items[start + i]);
  }

  return m;
}

/* a digit whose items are nodes belongs to an inner tree; elements are
   never nodes, since nodes are internal objects */
XFORM_NONGCING static int
digit_holds_nodes(Scheme_Object *digit_obj)
{
  return is_tree_node(SCHEME_PVECTOR_DIGIT_ELS(digit_obj)[0]);
}

static Scheme_Object *
make_digit_from_node(Scheme_Object *node_obj)
{
  if (SCHEME_PVECTOR_NODE_ARITY(node_obj) == 2) {
    return make_digit_from_fields(2,
                                  SCHEME_PVECTOR_NODE_A(node_obj),
                                  SCHEME_PVECTOR_NODE_B(node_obj),
                                  NULL, NULL);
  } else {
    return make_digit_from_fields(3,
                                  SCHEME_PVECTOR_NODE_A(node_obj),
                                  SCHEME_PVECTOR_NODE_B(node_obj),
                                  SCHEME_PVECTOR_NODE_C(node_obj),
                                  NULL);
  }
}

/* a tree over zero to eight items at `level` */
static Scheme_Object *
ft_from_items(Scheme_Object **items, int start, int count, int level)
{
  Scheme_Object *prefix, *suffix;
  intptr_t len;
  int plen;

  if (count == 0) {
    return ft_make_empty(level);
  } else if (count == 1) {
    return ft_make_single(items[start], level);
  }

  len = items_measure(items, start, count);
  plen = count / 2;
  prefix = make_digit_from_array(items, start, plen);
  suffix = make_digit_from_array(items, start + plen, count - plen);
  return make_deep_pvector(len, prefix, scheme_false, suffix, plen, count - plen);
}

/* one digit of a Deep as a tree of measure `len` */
static Scheme_Object *
ft_from_digit(Scheme_Object *digit_obj, intptr_t len, int level)
{
  Scheme_Object *els[4];
  Scheme_Object *prefix, *suffix;
  int count, plen;

  count = digit_items(digit_obj, els, 0);
  if (count == 1) {
    return ft_make_single(els[0], level);
  }

  plen = count / 2;
  prefix = make_digit_from_array(els, 0, plen);
  suffix = make_digit_from_array(els, plen, count - plen);
  return make_deep_pvector(len, prefix, scheme_false, suffix, plen, count - plen);
}

/* ---- cons at either end */

static Scheme_Object *
ft_cons_left(Scheme_Object *ft, Scheme_Object *item, int level)
{
  Scheme_Object *a, *prefix, *suffix, *middle, *node;
  Scheme_Object *els[4];
  intptr_t len;
  int plen;

  if (ft_is_empty(ft)) {
    return ft_make_single(item, level);
  } else if (ft_is_single(ft)) {
    a = ft_single_item(ft);
    len = item_measure(item) + item_measure(a);
    prefix = make_digit_from_fields(1, item, NULL, NULL, NULL);
    suffix = make_digit_from_fields(1, a, NULL, NULL, NULL);
    return make_deep_pvector(len, prefix, scheme_false, suffix, 1, 1);
  }

  len = SCHEME_PVECTOR_LENGTH(ft) + item_measure(item);
  plen = digit_items(SCHEME_PVECTOR_A(ft), els, 0);
  if (plen < 4) {
    prefix = make_digit_from_fields(plen + 1, item, els[0], els[1], els[2]);
    return make_deep_pvector(len, prefix, SCHEME_PVECTOR_B(ft), SCHEME_PVECTOR_C(ft),
                             plen + 1, SCHEME_PVECTOR_SUFFIX_LEN(ft));
  }

  /* a full digit [a b c d] becomes [item a] with a node of [b c d]
     pushed onto the middle */
  node = make_node3(level, els[1], els[2], els[3]);
  middle = ft_cons_left(SCHEME_PVECTOR_B(ft), node, level + 1);
  prefix = make_digit_from_fields(2, item, els[0], NULL, NULL);
  return make_deep_pvector(len, prefix, middle, SCHEME_PVECTOR_C(ft),
                           2, SCHEME_PVECTOR_SUFFIX_LEN(ft));
}

static Scheme_Object *
ft_cons_right(Scheme_Object *ft, Scheme_Object *item, int level)
{
  Scheme_Object *a, *prefix, *suffix, *middle, *node;
  Scheme_Object *els[4];
  intptr_t len;
  int slen;

  if (ft_is_empty(ft)) {
    return ft_make_single(item, level);
  } else if (ft_is_single(ft)) {
    a = ft_single_item(ft);
    len = item_measure(a) + item_measure(item);
    prefix = make_digit_from_fields(1, a, NULL, NULL, NULL);
    suffix = make_digit_from_fields(1, item, NULL, NULL, NULL);
    return make_deep_pvector(len, prefix, scheme_false, suffix, 1, 1);
  }

  len = SCHEME_PVECTOR_LENGTH(ft) + item_measure(item);
  slen = digit_items(SCHEME_PVECTOR_C(ft), els, 0);
  if (slen < 4) {
    els[slen] = item;
    suffix = make_digit_from_array(els, 0, slen + 1);
    return make_deep_pvector(len, SCHEME_PVECTOR_A(ft), SCHEME_PVECTOR_B(ft), suffix,
                             SCHEME_PVECTOR_PREFIX_LEN(ft), slen + 1);
  }

  node = make_node3(level, els[0], els[1], els[2]);
  middle = ft_cons_right(SCHEME_PVECTOR_B(ft), node, level + 1);
  suffix = make_digit_from_fields(2, els[3], item, NULL, NULL);
  return make_deep_pvector(len, SCHEME_PVECTOR_A(ft), middle, suffix,
                           SCHEME_PVECTOR_PREFIX_LEN(ft), 2);
}

/* ---- views: remove the item at either end of a non-empty tree */

static void
ft_view_left(Scheme_Object *ft, int level,
             Scheme_Object **out_item, Scheme_Object **out_rest)
{
  Scheme_Object *item, *rest, *middle, *node, *middle_rest, *prefix;
  Scheme_Object *els[4];
  intptr_t len;
  int plen;

  if (ft_is_single(ft)) {
    item = ft_single_item(ft);
    rest = ft_make_empty(level);
    *out_item = item;
    *out_rest = rest;
    return;
  }

  plen = digit_items(SCHEME_PVECTOR_A(ft), els, 0);
  item = els[0];
  len = SCHEME_PVECTOR_LENGTH(ft) - item_measure(item);
  if (plen > 1) {
    prefix = make_digit_from_array(els, 1, plen - 1);
    rest = make_deep_pvector(len, prefix, SCHEME_PVECTOR_B(ft), SCHEME_PVECTOR_C(ft),
                             plen - 1, SCHEME_PVECTOR_SUFFIX_LEN(ft));
  } else {
    middle = SCHEME_PVECTOR_B(ft);
    if (ft_is_empty(middle)) {
      rest = ft_from_digit(SCHEME_PVECTOR_C(ft), len, level);
    } else {
      /* reload the prefix from the middle's first node */
      node = NULL;
      middle_rest = NULL;
      ft_view_left(middle, level + 1, &node, &middle_rest);
      prefix = make_digit_from_node(node);
      rest = make_deep_pvector(len, prefix, middle_rest, SCHEME_PVECTOR_C(ft),
                               SCHEME_PVECTOR_NODE_ARITY(node),
                               SCHEME_PVECTOR_SUFFIX_LEN(ft));
    }
  }

  *out_item = item;
  *out_rest = rest;
}

static void
ft_view_right(Scheme_Object *ft, int level,
              Scheme_Object **out_rest, Scheme_Object **out_item)
{
  Scheme_Object *item, *rest, *middle, *node, *middle_rest, *suffix;
  Scheme_Object *els[4];
  intptr_t len;
  int slen;

  if (ft_is_single(ft)) {
    item = ft_single_item(ft);
    rest = ft_make_empty(level);
    *out_item = item;
    *out_rest = rest;
    return;
  }

  slen = digit_items(SCHEME_PVECTOR_C(ft), els, 0);
  item = els[slen - 1];
  len = SCHEME_PVECTOR_LENGTH(ft) - item_measure(item);
  if (slen > 1) {
    suffix = make_digit_from_array(els, 0, slen - 1);
    rest = make_deep_pvector(len, SCHEME_PVECTOR_A(ft), SCHEME_PVECTOR_B(ft), suffix,
                             SCHEME_PVECTOR_PREFIX_LEN(ft), slen - 1);
  } else {
    middle = SCHEME_PVECTOR_B(ft);
    if (ft_is_empty(middle)) {
      rest = ft_from_digit(SCHEME_PVECTOR_A(ft), len, level);
    } else {
      node = NULL;
      middle_rest = NULL;
      ft_view_right(middle, level + 1, &middle_rest, &node);
      suffix = make_digit_from_node(node);
      rest = make_deep_pvector(len, SCHEME_PVECTOR_A(ft), middle_rest, suffix,
                               SCHEME_PVECTOR_PREFIX_LEN(ft),
                               SCHEME_PVECTOR_NODE_ARITY(node));
    }
  }

  *out_item = item;
  *out_rest = rest;
}

/* deepL/deepR: a Deep from a possibly empty prefix (suffix) item list,
   a middle, and the other digit of `pv`; `len` is the result's measure */
static Scheme_Object *
ft_deep_l(Scheme_Object **items, int start, int count, Scheme_Object *middle,
          Scheme_Object *pv, intptr_t len, int level)
{
  Scheme_Object *node, *middle_rest, *prefix;

  if (count > 0) {
    prefix = make_digit_from_array(items, start, count);
    return make_deep_pvector(len, prefix, middle, SCHEME_PVECTOR_C(pv),
                             count, SCHEME_PVECTOR_SUFFIX_LEN(pv));
  } else if (ft_is_empty(middle)) {
    return ft_from_digit(SCHEME_PVECTOR_C(pv), len, level);
  } else {
    node = NULL;
    middle_rest = NULL;
    ft_view_left(middle, level + 1, &node, &middle_rest);
    prefix = make_digit_from_node(node);
    return make_deep_pvector(len, prefix, middle_rest, SCHEME_PVECTOR_C(pv),
                             SCHEME_PVECTOR_NODE_ARITY(node),
                             SCHEME_PVECTOR_SUFFIX_LEN(pv));
  }
}

static Scheme_Object *
ft_deep_r(Scheme_Object *pv, Scheme_Object *middle, Scheme_Object **items, int count,
          intptr_t len, int level)
{
  Scheme_Object *node, *middle_rest, *suffix;

  if (count > 0) {
    suffix = make_digit_from_array(items, 0, count);
    return make_deep_pvector(len, SCHEME_PVECTOR_A(pv), middle, suffix,
                             SCHEME_PVECTOR_PREFIX_LEN(pv), count);
  } else if (ft_is_empty(middle)) {
    return ft_from_digit(SCHEME_PVECTOR_A(pv), len, level);
  } else {
    node = NULL;
    middle_rest = NULL;
    ft_view_right(middle, level + 1, &middle_rest, &node);
    suffix = make_digit_from_node(node);
    return make_deep_pvector(len, SCHEME_PVECTOR_A(pv), middle_rest, suffix,
                             SCHEME_PVECTOR_PREFIX_LEN(pv),
                             SCHEME_PVECTOR_NODE_ARITY(node));
  }
}

/* ---- concatenation */

/* two to twelve items grouped into nodes one level up: threes, with a
   final two or two-two when the count is not a multiple of three */
static int
group_into_nodes(Scheme_Object **items, int count, int level, Scheme_Object **out_nodes)
{
  Scheme_Object *node;
  int i = 0, n = 0, remaining;

  while (i < count) {
    remaining = count - i;
    if ((remaining == 2) || (remaining == 4)) {
      node = make_node2(level, items[i], items[i + 1]);
      i += 2;
    } else {
      node = make_node3(level, items[i], items[i + 1], items[i + 2]);
      i += 3;
    }
    out_nodes[n] = node;
    n++;
  }

  return n;
}

/* the elements of ft1, then the items, then the elements of ft2 */
static Scheme_Object *
ft_app3(Scheme_Object *ft1, Scheme_Object **items, int item_count,
        Scheme_Object *ft2, int level)
{
  Scheme_Object *mid[12], *nodes[4], *middle;
  intptr_t len;
  int i, n, node_count;

  if (ft_is_empty(ft1)) {
    for (i = item_count - 1; i >= 0; i--) {
      ft2 = ft_cons_left(ft2, items[i], level);
    }
    return ft2;
  } else if (ft_is_empty(ft2)) {
    for (i = 0; i < item_count; i++) {
      ft1 = ft_cons_right(ft1, items[i], level);
    }
    return ft1;
  } else if (ft_is_single(ft1)) {
    for (i = item_count - 1; i >= 0; i--) {
      ft2 = ft_cons_left(ft2, items[i], level);
    }
    return ft_cons_left(ft2, ft_single_item(ft1), level);
  } else if (ft_is_single(ft2)) {
    for (i = 0; i < item_count; i++) {
      ft1 = ft_cons_right(ft1, items[i], level);
    }
    return ft_cons_right(ft1, ft_single_item(ft2), level);
  }

  n = digit_items(SCHEME_PVECTOR_C(ft1), mid, 0);
  for (i = 0; i < item_count; i++) {
    mid[n++] = items[i];
  }
  n += digit_items(SCHEME_PVECTOR_A(ft2), mid, n);
  node_count = group_into_nodes(mid, n, level, nodes);

  len = (SCHEME_PVECTOR_LENGTH(ft1)
         + items_measure(items, 0, item_count)
         + SCHEME_PVECTOR_LENGTH(ft2));
  middle = ft_app3(SCHEME_PVECTOR_B(ft1), nodes, node_count, SCHEME_PVECTOR_B(ft2),
                   level + 1);
  return make_deep_pvector(len, SCHEME_PVECTOR_A(ft1), middle, SCHEME_PVECTOR_C(ft2),
                           SCHEME_PVECTOR_PREFIX_LEN(ft1), SCHEME_PVECTOR_SUFFIX_LEN(ft2));
}

static Scheme_Object *
ft_append(Scheme_Object *ft1, Scheme_Object *ft2, int level)
{
  return ft_app3(ft1, NULL, 0, ft2, level);
}

/* ---- splitting by element index */

/* the items of a digit around the one holding `index`: the offset within
   that item, the items before it, and the items after it */
XFORM_NONGCING static int
split_items(Scheme_Object **items, int count, intptr_t index,
            intptr_t *out_sub, int *out_before_count, Scheme_Object **out_item)
{
  intptr_t m;
  int i;

  for (i = 0; i < count; i++) {
    m = item_measure(items[i]);
    if ((index < m) || (i == count - 1)) {
      *out_sub = index;
      *out_before_count = i;
      *out_item = items[i];
      return i;
    }
    index -= m;
  }

  return count - 1;
}

/* the tree split around the item holding element `index`: the items
   before it, the item, the index within the item, and the items after
   it; the tree is non-empty and the index is within its measure */
static void
ft_split(Scheme_Object *ft, intptr_t index, int level,
         Scheme_Object **out_left, Scheme_Object **out_item,
         intptr_t *out_sub, Scheme_Object **out_right)
{
  Scheme_Object *els[4], *children[3];
  Scheme_Object *item, *left, *right, *middle, *ml, *mr, *node;
  intptr_t pm, mm, sub, len, before_measure, after_measure, left_len, rest_len;
  int count, i, before_count, after_count;

  if (ft_is_single(ft)) {
    left = ft_make_empty(level);
    right = ft_make_empty(level);
    *out_left = left;
    *out_item = ft_single_item(ft);
    *out_sub = index;
    *out_right = right;
    return;
  }

  len = SCHEME_PVECTOR_LENGTH(ft);
  count = digit_items(SCHEME_PVECTOR_A(ft), els, 0);
  pm = items_measure(els, 0, count);
  if (index < pm) {
    i = split_items(els, count, index, &sub, &before_count, &item);
    after_count = count - i - 1;
    before_measure = items_measure(els, 0, before_count);
    rest_len = len - before_measure - item_measure(item);
    left = ft_from_items(els, 0, before_count, level);
    right = ft_deep_l(els, i + 1, after_count, SCHEME_PVECTOR_B(ft), ft, rest_len, level);
    *out_left = left;
    *out_item = item;
    *out_sub = sub;
    *out_right = right;
    return;
  }

  index -= pm;
  middle = SCHEME_PVECTOR_B(ft);
  mm = ft_measure(middle);
  if (index < mm) {
    ml = NULL;
    mr = NULL;
    node = NULL;
    sub = 0;
    ft_split(middle, index, level + 1, &ml, &node, &sub, &mr);
    children[0] = SCHEME_PVECTOR_NODE_A(node);
    children[1] = SCHEME_PVECTOR_NODE_B(node);
    children[2] = SCHEME_PVECTOR_NODE_C(node);
    count = SCHEME_PVECTOR_NODE_ARITY(node);
    i = split_items(children, count, sub, &sub, &before_count, &item);
    after_count = count - i - 1;
    before_measure = items_measure(children, 0, before_count);
    after_measure = items_measure(children, i + 1, after_count);
    left_len = pm + ft_measure(ml) + before_measure;
    rest_len = after_measure + ft_measure(mr) + digit_measure(SCHEME_PVECTOR_C(ft));
    left = ft_deep_r(ft, ml, children, before_count, left_len, level);
    right = ft_deep_l(children, i + 1, after_count, mr, ft, rest_len, level);
    *out_left = left;
    *out_item = item;
    *out_sub = sub;
    *out_right = right;
    return;
  }

  index -= mm;
  count = digit_items(SCHEME_PVECTOR_C(ft), els, 0);
  i = split_items(els, count, index, &sub, &before_count, &item);
  after_count = count - i - 1;
  before_measure = items_measure(els, 0, before_count);
  left_len = pm + mm + before_measure;
  left = ft_deep_r(ft, middle, els, before_count, left_len, level);
  right = ft_from_items(els, i + 1, after_count, level);
  *out_left = left;
  *out_item = item;
  *out_sub = sub;
  *out_right = right;
}

/* ---- indexed access at node levels (items are nodes) */

static Scheme_Object *
ft_ref(Scheme_Object *ft, intptr_t index)
{
  Scheme_PVector_Digit *digit;
  Scheme_Object *middle;
  intptr_t m;
  int i;

  while (1) {
    if (is_tree_node(ft)) {
      return node_ref(ft, index);
    }
    digit = (Scheme_PVector_Digit *)SCHEME_PVECTOR_A(ft);
    for (i = 0; i < digit->count; i++) {
      m = SCHEME_PVECTOR_NODE_MEASURE(digit->els[i]);
      if (index < m) {
        return node_ref(digit->els[i], index);
      }
      index -= m;
    }
    middle = SCHEME_PVECTOR_B(ft);
    m = ft_measure(middle);
    if (index < m) {
      ft = middle;
      continue;
    }
    index -= m;
    digit = (Scheme_PVector_Digit *)SCHEME_PVECTOR_C(ft);
    for (i = 0; i < digit->count; i++) {
      m = SCHEME_PVECTOR_NODE_MEASURE(digit->els[i]);
      if (index < m) {
        return node_ref(digit->els[i], index);
      }
      index -= m;
    }
    scheme_signal_error("internal error: pvector ref missed all tree fields");
    return NULL;
  }
}

static Scheme_Object *
ft_set(Scheme_Object *ft, intptr_t index, Scheme_Object *value)
{
  Scheme_PVector_Digit *digit;
  Scheme_Object *middle, *new_item, *new_digit, *new_middle;
  intptr_t m;
  int i;

  if (is_tree_node(ft)) {
    return node_set(ft, index, value);
  }

  digit = (Scheme_PVector_Digit *)SCHEME_PVECTOR_A(ft);
  for (i = 0; i < digit->count; i++) {
    m = SCHEME_PVECTOR_NODE_MEASURE(digit->els[i]);
    if (index < m) {
      new_item = node_set(digit->els[i], index, value);
      if (SAME_OBJ(new_item, digit->els[i])) return ft;
      new_digit = make_digit_with_replaced((Scheme_Object *)digit, i, new_item);
      return make_deep_pvector(SCHEME_PVECTOR_LENGTH(ft), new_digit, SCHEME_PVECTOR_B(ft),
                               SCHEME_PVECTOR_C(ft), SCHEME_PVECTOR_PREFIX_LEN(ft),
                               SCHEME_PVECTOR_SUFFIX_LEN(ft));
    }
    index -= m;
  }
  middle = SCHEME_PVECTOR_B(ft);
  m = ft_measure(middle);
  if (index < m) {
    new_middle = ft_set(middle, index, value);
    if (SAME_OBJ(new_middle, middle)) return ft;
    return make_deep_pvector(SCHEME_PVECTOR_LENGTH(ft), SCHEME_PVECTOR_A(ft), new_middle,
                             SCHEME_PVECTOR_C(ft), SCHEME_PVECTOR_PREFIX_LEN(ft),
                             SCHEME_PVECTOR_SUFFIX_LEN(ft));
  }
  index -= m;
  digit = (Scheme_PVector_Digit *)SCHEME_PVECTOR_C(ft);
  for (i = 0; i < digit->count; i++) {
    m = SCHEME_PVECTOR_NODE_MEASURE(digit->els[i]);
    if (index < m) {
      new_item = node_set(digit->els[i], index, value);
      if (SAME_OBJ(new_item, digit->els[i])) return ft;
      new_digit = make_digit_with_replaced((Scheme_Object *)digit, i, new_item);
      return make_deep_pvector(SCHEME_PVECTOR_LENGTH(ft), SCHEME_PVECTOR_A(ft),
                               SCHEME_PVECTOR_B(ft), new_digit,
                               SCHEME_PVECTOR_PREFIX_LEN(ft), SCHEME_PVECTOR_SUFFIX_LEN(ft));
    }
    index -= m;
  }

  scheme_signal_error("internal error: pvector set missed all tree fields");
  return NULL;
}

/* ---- bulk construction from an array of items */

/* the edge digit lengths for `count` items: halves up to eight, and
   otherwise lengths that leave a multiple of three in the middle, so
   that the nodes built there are all threes */
XFORM_NONGCING static void
deep_edge_lengths(intptr_t count, int *_prefix_len, int *_suffix_len)
{
  intptr_t remainder;

  if (count <= 8) {
    *_prefix_len = (int)(count / 2);
    *_suffix_len = (int)(count - *_prefix_len);
  } else {
    remainder = count % 3;
    if (remainder == 1) {
      *_prefix_len = 2;
      *_suffix_len = 2;
    } else if (remainder == 2) {
      *_prefix_len = 3;
      *_suffix_len = 2;
    } else {
      *_prefix_len = 3;
      *_suffix_len = 3;
    }
  }
}

static Scheme_Object **
make_object_array(intptr_t count)
{
  Scheme_Object **objs;
  intptr_t i;

  objs = MALLOC_N(Scheme_Object *, count);
  for (i = 0; i < count; i++) {
    objs[i] = NULL;
  }

  return objs;
}

/* a tree over items[start, start+count) at `level` with total measure
   `total`; a one-item tree is a Single */
static Scheme_Object *
build_ft_from_array(Scheme_Object **items, intptr_t start, intptr_t count,
                    intptr_t total, int level)
{
  Scheme_Object **nodes;
  Scheme_Object *prefix, *suffix, *middle;
  intptr_t mid_start, mid_end, mid_count, mid_total, groups, pos, remaining, node_index;
  int prefix_len, suffix_len;

  if (count == 0) {
    return ft_make_empty(level);
  } else if (count == 1) {
    return ft_make_single(items[start], level);
  }

  deep_edge_lengths(count, &prefix_len, &suffix_len);
  if (count <= 8) {
    prefix = make_digit_from_array(items, start, prefix_len);
    suffix = make_digit_from_array(items, start + prefix_len, suffix_len);
    return make_deep_pvector(total, prefix, scheme_false, suffix, prefix_len, suffix_len);
  }

  mid_start = start + prefix_len;
  mid_end = start + count - suffix_len;
  mid_count = mid_end - mid_start;
  mid_total = total;
  for (pos = start; pos < mid_start; pos++) {
    mid_total -= item_measure(items[pos]);
  }
  for (pos = mid_end; pos < start + count; pos++) {
    mid_total -= item_measure(items[pos]);
  }

  /* mid_count is a multiple of three */
  groups = mid_count / 3;
  nodes = make_object_array(groups);
  node_index = 0;
  pos = mid_start;
  remaining = mid_count;
  while (remaining > 0) {
    Scheme_Object *node;
    node = make_node3(level, items[pos], items[pos + 1], items[pos + 2]);
    nodes[node_index++] = node;
    pos += 3;
    remaining -= 3;
  }

  middle = build_ft_from_array(nodes, 0, groups, mid_total, level + 1);
  prefix = make_digit_from_array(items, start, prefix_len);
  suffix = make_digit_from_array(items, mid_end, suffix_len);
  return make_deep_pvector(total, prefix, middle, suffix, prefix_len, suffix_len);
}

/* ------------------------------------------------------------ */
/* Traversal.  Each walker handles a tree at any level: a tree is
   empty, a Single pvector, a bare node, or a Deep; a digit item is an
   element or a node. */

static intptr_t
fill_node(Scheme_Object *node_obj, Scheme_Object *vec, intptr_t pos)
{
  int arity, level;

  arity = SCHEME_PVECTOR_NODE_ARITY(node_obj);
  level = SCHEME_PVECTOR_NODE_LEVEL(node_obj);
  if (level == 0) {
    SCHEME_VEC_ELS(vec)[pos++] = SCHEME_PVECTOR_NODE_A(node_obj);
    SCHEME_VEC_ELS(vec)[pos++] = SCHEME_PVECTOR_NODE_B(node_obj);
    if (arity == 3) {
      SCHEME_VEC_ELS(vec)[pos++] = SCHEME_PVECTOR_NODE_C(node_obj);
    }
  } else {
    pos = fill_node(SCHEME_PVECTOR_NODE_A(node_obj), vec, pos);
    pos = fill_node(SCHEME_PVECTOR_NODE_B(node_obj), vec, pos);
    if (arity == 3) {
      pos = fill_node(SCHEME_PVECTOR_NODE_C(node_obj), vec, pos);
    }
  }

  return pos;
}

static intptr_t
fill_item(Scheme_Object *item, Scheme_Object *vec, intptr_t pos)
{
  if (is_tree_node(item)) {
    return fill_node(item, vec, pos);
  } else {
    SCHEME_VEC_ELS(vec)[pos] = item;
    return pos + 1;
  }
}

static intptr_t
fill_digit(Scheme_Object *digit_obj, Scheme_Object *vec, intptr_t pos)
{
  int count, i;

  count = SCHEME_PVECTOR_DIGIT_COUNT(digit_obj);
  for (i = 0; i < count; i++) {
    pos = fill_item(SCHEME_PVECTOR_DIGIT_ELS(digit_obj)[i], vec, pos);
  }

  return pos;
}

static intptr_t
fill_tree(Scheme_Object *ft, Scheme_Object *vec, intptr_t pos)
{
  if (ft_is_empty(ft)) {
    return pos;
  } else if (ft_is_single(ft)) {
    return fill_item(ft_single_item(ft), vec, pos);
  }

  pos = fill_digit(SCHEME_PVECTOR_A(ft), vec, pos);
  pos = fill_tree(SCHEME_PVECTOR_B(ft), vec, pos);
  return fill_digit(SCHEME_PVECTOR_C(ft), vec, pos);
}

static Scheme_Object *
pvector_to_vector_unsafe(Scheme_Object *pv_obj)
{
  Scheme_Object *vec;

  vec = (Scheme_Object *)scheme_make_vector(SCHEME_PVECTOR_LENGTH(pv_obj), NULL);
  fill_tree(pv_obj, vec, 0);
  return vec;
}

/* for the printer: a fresh vector of the elements */
Scheme_Object *
scheme_pvector_to_vector(Scheme_Object *pv_obj)
{
  return pvector_to_vector_unsafe(pv_obj);
}

/* Compiled-code marshaling (print.c and read.c): a pvector is encoded
   as a flat sequence of items whose grammar is positional, so the
   reader knows whether an item is a structure code (a fixnum) or an
   element.  The shape is kept, as the CS fasl encoding keeps it:

     pvector := 0                              empty
              | 1 elem                         single
              | 2 plen slen elem*plen middle elem*slen
     middle  := 0                              none
              | 1 node                         single node
              | 2 plen slen node*plen middle node*slen
     node    := arity child*arity              arity is 2 or 3

   A node's children are elements under a top-level Deep's middle and
   nodes one level down under a deeper middle, so levels follow from
   position.  Sharing of inner trees between pvectors is not kept. */

static void compact_items_push(Scheme_Object *acc, Scheme_Object *v)
{
  /* acc is a pair of (list-in-reverse . count) kept in a box-like vector */
  Scheme_Object *lst;

  lst = scheme_make_pair(v, SCHEME_VEC_ELS(acc)[0]);
  SCHEME_VEC_ELS(acc)[0] = lst;
  SCHEME_VEC_ELS(acc)[1] = scheme_make_integer(SCHEME_INT_VAL(SCHEME_VEC_ELS(acc)[1]) + 1);
}

static void compact_items_node(Scheme_Object *acc, Scheme_Object *node)
{
  Scheme_Object *child;
  int arity, i;

  arity = SCHEME_PVECTOR_NODE_ARITY(node);
  compact_items_push(acc, scheme_make_integer(arity));
  for (i = 0; i < arity; i++) {
    child = node_child(node, i);
    if (is_tree_node(child))
      compact_items_node(acc, child);
    else
      compact_items_push(acc, child);
  }
}

static void compact_items_digit(Scheme_Object *acc, Scheme_Object *digit)
{
  Scheme_Object *item;
  int count, i;

  count = SCHEME_PVECTOR_DIGIT_COUNT(digit);
  for (i = 0; i < count; i++) {
    item = SCHEME_PVECTOR_DIGIT_ELS(digit)[i];
    if (is_tree_node(item))
      compact_items_node(acc, item);
    else
      compact_items_push(acc, item);
  }
}

static void compact_items_tree(Scheme_Object *acc, Scheme_Object *ft)
{
  if (SCHEME_FALSEP(ft)) {
    compact_items_push(acc, scheme_make_integer(0));
  } else if (is_tree_node(ft)) {
    compact_items_push(acc, scheme_make_integer(1));
    compact_items_node(acc, ft);
  } else {
    compact_items_push(acc, scheme_make_integer(2));
    compact_items_push(acc, scheme_make_integer(SCHEME_PVECTOR_PREFIX_LEN(ft)));
    compact_items_push(acc, scheme_make_integer(SCHEME_PVECTOR_SUFFIX_LEN(ft)));
    compact_items_digit(acc, SCHEME_PVECTOR_A(ft));
    compact_items_tree(acc, SCHEME_PVECTOR_B(ft));
    compact_items_digit(acc, SCHEME_PVECTOR_C(ft));
  }
}

Scheme_Object *
scheme_pvector_to_compact_items(Scheme_Object *pv_obj)
{
  Scheme_Object *acc, *vec, *lst;
  intptr_t count, i;

  acc = scheme_make_vector(2, scheme_null);
  SCHEME_VEC_ELS(acc)[1] = scheme_make_integer(0);
  switch (SCHEME_PVECTOR_SHAPE(pv_obj)) {
  case SCHEME_PVECTOR_EMPTY:
    compact_items_push(acc, scheme_make_integer(0));
    break;
  case SCHEME_PVECTOR_SINGLE:
    compact_items_push(acc, scheme_make_integer(1));
    compact_items_push(acc, SCHEME_PVECTOR_A(pv_obj));
    break;
  default:
    compact_items_tree(acc, pv_obj);
    break;
  }
  count = SCHEME_INT_VAL(SCHEME_VEC_ELS(acc)[1]);
  vec = scheme_make_vector(count, NULL);
  lst = SCHEME_VEC_ELS(acc)[0];
  for (i = count - 1; i >= 0; i--, lst = SCHEME_CDR(lst)) {
    SCHEME_VEC_ELS(vec)[i] = SCHEME_CAR(lst);
  }
  return vec;
}

/* decoding: `pos` is a one-element fixnum vector holding the next
   index into `items`; a malformed sequence raises an error */

static Scheme_Object *compact_items_next(Scheme_Object *items, Scheme_Object *pos)
{
  intptr_t i;

  i = SCHEME_INT_VAL(SCHEME_VEC_ELS(pos)[0]);
  if (i >= SCHEME_VEC_SIZE(items)) {
    scheme_raise_exn(MZEXN_FAIL_READ, scheme_null,
                     "read (compiled): ill-formed pvector in compiled code");
    return NULL;
  }
  SCHEME_VEC_ELS(pos)[0] = scheme_make_integer(i + 1);
  return SCHEME_VEC_ELS(items)[i];
}

static intptr_t compact_items_next_code(Scheme_Object *items, Scheme_Object *pos, intptr_t lo, intptr_t hi)
{
  Scheme_Object *v;

  v = compact_items_next(items, pos);
  if (!SCHEME_INTP(v) || (SCHEME_INT_VAL(v) < lo) || (SCHEME_INT_VAL(v) > hi)) {
    scheme_raise_exn(MZEXN_FAIL_READ, scheme_null,
                     "read (compiled): ill-formed pvector in compiled code");
    return 0;
  }
  return SCHEME_INT_VAL(v);
}

/* an item at `level`: an element at level 0, otherwise a node whose
   children are items at level - 1 */
static Scheme_Object *compact_items_read_item(Scheme_Object *items, Scheme_Object *pos, int level)
{
  Scheme_Object *a, *b, *c;
  intptr_t arity;

  if (level == 0)
    return compact_items_next(items, pos);
  arity = compact_items_next_code(items, pos, 2, 3);
  a = compact_items_read_item(items, pos, level - 1);
  b = compact_items_read_item(items, pos, level - 1);
  if (arity == 2)
    return make_node2(level - 1, a, b);
  c = compact_items_read_item(items, pos, level - 1);
  return make_node3(level - 1, a, b, c);
}

/* a digit of `count` items at `level`, through a fresh vector */
static Scheme_Object *compact_items_read_digit(Scheme_Object *items, Scheme_Object *pos, int level, intptr_t count)
{
  Scheme_Object *vec, *item;
  intptr_t i;

  vec = scheme_make_vector(count, scheme_false);
  for (i = 0; i < count; i++) {
    item = compact_items_read_item(items, pos, level);
    SCHEME_VEC_ELS(vec)[i] = item;
  }
  return make_digit_from_vector(vec, 0, (int)count);
}

/* a tree whose items are at `level`: false, a bare node, or a Deep */
static Scheme_Object *compact_items_read_tree(Scheme_Object *items, Scheme_Object *pos, int level, int top)
{
  Scheme_Object *prefix, *middle, *suffix, *item;
  intptr_t kind, plen, slen, len, i;

  kind = compact_items_next_code(items, pos, 0, 2);
  if (kind == 0) {
    return top ? core_pvector_empty : scheme_false;
  } else if (kind == 1) {
    item = compact_items_read_item(items, pos, level);
    return top ? make_single_pvector(item) : item;
  } else {
    plen = compact_items_next_code(items, pos, 1, 4);
    slen = compact_items_next_code(items, pos, 1, 4);
    prefix = compact_items_read_digit(items, pos, level, plen);
    middle = compact_items_read_tree(items, pos, level + 1, 0);
    suffix = compact_items_read_digit(items, pos, level, slen);
    len = ft_measure(middle);
    for (i = 0; i < plen; i++) {
      len += item_measure(SCHEME_PVECTOR_DIGIT_ELS(prefix)[i]);
    }
    for (i = 0; i < slen; i++) {
      len += item_measure(SCHEME_PVECTOR_DIGIT_ELS(suffix)[i]);
    }
    return make_deep_pvector(len, prefix, middle, suffix, (int)plen, (int)slen);
  }
}

Scheme_Object *
scheme_pvector_from_compact_items(Scheme_Object *items)
{
  Scheme_Object *pos, *pv;

  pos = scheme_make_vector(1, scheme_make_integer(0));
  pv = compact_items_read_tree(items, pos, 0, 1);
  if (SCHEME_INT_VAL(SCHEME_VEC_ELS(pos)[0]) != SCHEME_VEC_SIZE(items)) {
    scheme_raise_exn(MZEXN_FAIL_READ, scheme_null,
                     "read (compiled): ill-formed pvector in compiled code");
    return NULL;
  }
  return pv;
}

/* lists are built from the right */

static Scheme_Object *
list_node(Scheme_Object *node_obj, Scheme_Object *tail)
{
  int arity, level;

  arity = SCHEME_PVECTOR_NODE_ARITY(node_obj);
  level = SCHEME_PVECTOR_NODE_LEVEL(node_obj);
  if (level == 0) {
    if (arity == 3) {
      tail = scheme_make_pair(SCHEME_PVECTOR_NODE_C(node_obj), tail);
    }
    tail = scheme_make_pair(SCHEME_PVECTOR_NODE_B(node_obj), tail);
    return scheme_make_pair(SCHEME_PVECTOR_NODE_A(node_obj), tail);
  } else {
    if (arity == 3) {
      tail = list_node(SCHEME_PVECTOR_NODE_C(node_obj), tail);
    }
    tail = list_node(SCHEME_PVECTOR_NODE_B(node_obj), tail);
    return list_node(SCHEME_PVECTOR_NODE_A(node_obj), tail);
  }
}

static Scheme_Object *
list_item(Scheme_Object *item, Scheme_Object *tail)
{
  if (is_tree_node(item)) {
    return list_node(item, tail);
  } else {
    return scheme_make_pair(item, tail);
  }
}

static Scheme_Object *
list_digit(Scheme_Object *digit_obj, Scheme_Object *tail)
{
  int i;

  for (i = SCHEME_PVECTOR_DIGIT_COUNT(digit_obj) - 1; i >= 0; i--) {
    tail = list_item(SCHEME_PVECTOR_DIGIT_ELS(digit_obj)[i], tail);
  }

  return tail;
}

static Scheme_Object *
list_tree(Scheme_Object *ft, Scheme_Object *tail)
{
  if (ft_is_empty(ft)) {
    return tail;
  } else if (ft_is_single(ft)) {
    return list_item(ft_single_item(ft), tail);
  }

  tail = list_digit(SCHEME_PVECTOR_C(ft), tail);
  tail = list_tree(SCHEME_PVECTOR_B(ft), tail);
  return list_digit(SCHEME_PVECTOR_A(ft), tail);
}

static Scheme_Object *
pvector_to_list_unsafe(Scheme_Object *pv_obj)
{
  return list_tree(pv_obj, scheme_null);
}

/* for-each and fold-left call the procedure in element order */

static void
for_each_elem(Scheme_Object *proc, Scheme_Object *elem)
{
  Scheme_Object *arg[1];

  arg[0] = elem;
  (void)_scheme_apply_multi(proc, 1, arg);
}

static void
for_each_node(Scheme_Object *node_obj, Scheme_Object *proc)
{
  int arity, level;

  arity = SCHEME_PVECTOR_NODE_ARITY(node_obj);
  level = SCHEME_PVECTOR_NODE_LEVEL(node_obj);
  if (level == 0) {
    for_each_elem(proc, SCHEME_PVECTOR_NODE_A(node_obj));
    for_each_elem(proc, SCHEME_PVECTOR_NODE_B(node_obj));
    if (arity == 3) {
      for_each_elem(proc, SCHEME_PVECTOR_NODE_C(node_obj));
    }
  } else {
    for_each_node(SCHEME_PVECTOR_NODE_A(node_obj), proc);
    for_each_node(SCHEME_PVECTOR_NODE_B(node_obj), proc);
    if (arity == 3) {
      for_each_node(SCHEME_PVECTOR_NODE_C(node_obj), proc);
    }
  }
}

static void
for_each_item(Scheme_Object *item, Scheme_Object *proc)
{
  if (is_tree_node(item)) {
    for_each_node(item, proc);
  } else {
    for_each_elem(proc, item);
  }
}

static void
for_each_digit(Scheme_Object *digit_obj, Scheme_Object *proc)
{
  int count, i;

  count = SCHEME_PVECTOR_DIGIT_COUNT(digit_obj);
  for (i = 0; i < count; i++) {
    for_each_item(SCHEME_PVECTOR_DIGIT_ELS(digit_obj)[i], proc);
  }
}

static void
for_each_tree(Scheme_Object *ft, Scheme_Object *proc)
{
  if (ft_is_empty(ft)) {
    return;
  } else if (ft_is_single(ft)) {
    for_each_item(ft_single_item(ft), proc);
    return;
  }

  for_each_digit(SCHEME_PVECTOR_A(ft), proc);
  for_each_tree(SCHEME_PVECTOR_B(ft), proc);
  for_each_digit(SCHEME_PVECTOR_C(ft), proc);
}

static Scheme_Object *
fold_elem(Scheme_Object *proc, Scheme_Object *acc, Scheme_Object *elem)
{
  Scheme_Object *args[2];

  args[0] = acc;
  args[1] = elem;
  return _scheme_apply(proc, 2, args);
}

static Scheme_Object *
fold_node(Scheme_Object *node_obj, Scheme_Object *acc, Scheme_Object *proc)
{
  int arity, level;

  arity = SCHEME_PVECTOR_NODE_ARITY(node_obj);
  level = SCHEME_PVECTOR_NODE_LEVEL(node_obj);
  if (level == 0) {
    acc = fold_elem(proc, acc, SCHEME_PVECTOR_NODE_A(node_obj));
    acc = fold_elem(proc, acc, SCHEME_PVECTOR_NODE_B(node_obj));
    if (arity == 3) {
      acc = fold_elem(proc, acc, SCHEME_PVECTOR_NODE_C(node_obj));
    }
  } else {
    acc = fold_node(SCHEME_PVECTOR_NODE_A(node_obj), acc, proc);
    acc = fold_node(SCHEME_PVECTOR_NODE_B(node_obj), acc, proc);
    if (arity == 3) {
      acc = fold_node(SCHEME_PVECTOR_NODE_C(node_obj), acc, proc);
    }
  }

  return acc;
}

static Scheme_Object *
fold_item(Scheme_Object *item, Scheme_Object *acc, Scheme_Object *proc)
{
  if (is_tree_node(item)) {
    return fold_node(item, acc, proc);
  } else {
    return fold_elem(proc, acc, item);
  }
}

static Scheme_Object *
fold_digit(Scheme_Object *digit_obj, Scheme_Object *acc, Scheme_Object *proc)
{
  int count, i;

  count = SCHEME_PVECTOR_DIGIT_COUNT(digit_obj);
  for (i = 0; i < count; i++) {
    acc = fold_item(SCHEME_PVECTOR_DIGIT_ELS(digit_obj)[i], acc, proc);
  }

  return acc;
}

static Scheme_Object *
fold_tree(Scheme_Object *ft, Scheme_Object *acc, Scheme_Object *proc)
{
  if (ft_is_empty(ft)) {
    return acc;
  } else if (ft_is_single(ft)) {
    return fold_item(ft_single_item(ft), acc, proc);
  }

  acc = fold_digit(SCHEME_PVECTOR_A(ft), acc, proc);
  acc = fold_tree(SCHEME_PVECTOR_B(ft), acc, proc);
  return fold_digit(SCHEME_PVECTOR_C(ft), acc, proc);
}

/* shape-preserving map: the result has the tree of the input, with
   the procedure applied to the elements in order */

static Scheme_Object *
map_elem(Scheme_Object *proc, Scheme_Object *elem)
{
  Scheme_Object *arg[1];

  arg[0] = elem;
  return _scheme_apply(proc, 1, arg);
}

static Scheme_Object *
map_node(Scheme_Object *node_obj, Scheme_Object *proc)
{
  Scheme_Object *a, *b, *c = NULL;
  int arity, level;

  arity = SCHEME_PVECTOR_NODE_ARITY(node_obj);
  level = SCHEME_PVECTOR_NODE_LEVEL(node_obj);
  if (level == 0) {
    a = map_elem(proc, SCHEME_PVECTOR_NODE_A(node_obj));
    b = map_elem(proc, SCHEME_PVECTOR_NODE_B(node_obj));
    if (arity == 3) {
      c = map_elem(proc, SCHEME_PVECTOR_NODE_C(node_obj));
    }
  } else {
    a = map_node(SCHEME_PVECTOR_NODE_A(node_obj), proc);
    b = map_node(SCHEME_PVECTOR_NODE_B(node_obj), proc);
    if (arity == 3) {
      c = map_node(SCHEME_PVECTOR_NODE_C(node_obj), proc);
    }
  }

  if (arity == 2) {
    return make_node2(level, a, b);
  } else {
    return make_node3(level, a, b, c);
  }
}

static Scheme_Object *
map_item(Scheme_Object *item, Scheme_Object *proc)
{
  if (is_tree_node(item)) {
    return map_node(item, proc);
  } else {
    return map_elem(proc, item);
  }
}

static Scheme_Object *
map_digit(Scheme_Object *digit_obj, Scheme_Object *proc)
{
  Scheme_Object *els[4];
  int count, i;

  count = digit_items(digit_obj, els, 0);
  for (i = 0; i < count; i++) {
    Scheme_Object *v;
    v = map_item(els[i], proc);
    els[i] = v;
  }

  return make_digit_from_array(els, 0, count);
}

static Scheme_Object *
map_tree(Scheme_Object *ft, Scheme_Object *proc, int level)
{
  Scheme_Object *prefix, *middle, *suffix;

  if (ft_is_empty(ft)) {
    return ft;
  } else if (ft_is_single(ft)) {
    return ft_make_single(map_item(ft_single_item(ft), proc), level);
  }

  prefix = map_digit(SCHEME_PVECTOR_A(ft), proc);
  middle = map_tree(SCHEME_PVECTOR_B(ft), proc, level + 1);
  suffix = map_digit(SCHEME_PVECTOR_C(ft), proc);
  return make_deep_pvector(SCHEME_PVECTOR_LENGTH(ft), prefix, middle, suffix,
                           SCHEME_PVECTOR_PREFIX_LEN(ft), SCHEME_PVECTOR_SUFFIX_LEN(ft));
}

/* shape-preserving map for `make-reader-graph`: like map_tree(), with
   `resolve` (resolve_references() of "read.c", which takes the
   arguments that are passed along here) in place of a procedure, except
   that a node, digit or tree whose elements all resolve to themselves
   is returned as it is, and that the result for each node, each digit
   and each middle tree is recorded in `dht`, so one that is shared,
   within a pvector or among the pvectors of the value, is resolved
   once. The work is then proportional to the number of distinct nodes
   and not to the length: a pvector appended to itself k times has 2^k
   times the length and O(k) more nodes. Nodes, digits and middle trees
   are not values, so as keys of `dht` they cannot be confused with the
   values that resolve_references() records there.

   `resolve` can come back to a node that is being resolved, through an
   element that reaches another pvector with that node; the node is
   then resolved again from there, and either result stands for it. */

static Scheme_Object *
resolve_item(Scheme_Object *item, Scheme_PVector_Resolve_Proc resolve,
             Scheme_Object *top, Scheme_Hash_Table *dht, Scheme_Hash_Table *tht,
             Scheme_Hash_Table *self_contained_ht, int clone, int tail_depth);

static Scheme_Object *
resolve_node(Scheme_Object *node_obj, Scheme_PVector_Resolve_Proc resolve,
             Scheme_Object *top, Scheme_Hash_Table *dht, Scheme_Hash_Table *tht,
             Scheme_Hash_Table *self_contained_ht, int clone, int tail_depth)
{
  Scheme_Object *a, *b, *c = NULL, *new_a, *new_b, *new_c = NULL, *r;
  int arity, level;

  r = scheme_hash_get(dht, node_obj);
  if (r) return r;

  arity = SCHEME_PVECTOR_NODE_ARITY(node_obj);
  level = SCHEME_PVECTOR_NODE_LEVEL(node_obj);

  a = SCHEME_PVECTOR_NODE_A(node_obj);
  new_a = resolve_item(a, resolve, top, dht, tht, self_contained_ht, clone, tail_depth);
  b = SCHEME_PVECTOR_NODE_B(node_obj);
  new_b = resolve_item(b, resolve, top, dht, tht, self_contained_ht, clone, tail_depth);
  if (arity == 3) {
    c = SCHEME_PVECTOR_NODE_C(node_obj);
    new_c = resolve_item(c, resolve, top, dht, tht, self_contained_ht, clone, tail_depth);
  }

  if (SAME_OBJ(a, new_a) && SAME_OBJ(b, new_b) && SAME_OBJ(c, new_c)) {
    r = node_obj;
  } else if (arity == 2) {
    r = make_node2(level, new_a, new_b);
  } else {
    r = make_node3(level, new_a, new_b, new_c);
  }

  scheme_hash_set(dht, node_obj, r);

  return r;
}

static Scheme_Object *
resolve_item(Scheme_Object *item, Scheme_PVector_Resolve_Proc resolve,
             Scheme_Object *top, Scheme_Hash_Table *dht, Scheme_Hash_Table *tht,
             Scheme_Hash_Table *self_contained_ht, int clone, int tail_depth)
{
  if (is_tree_node(item)) {
    return resolve_node(item, resolve, top, dht, tht, self_contained_ht, clone, tail_depth);
  } else {
    return resolve(item, top, dht, tht, self_contained_ht, clone, tail_depth);
  }
}

static Scheme_Object *
resolve_digit(Scheme_Object *digit_obj, Scheme_PVector_Resolve_Proc resolve,
              Scheme_Object *top, Scheme_Hash_Table *dht, Scheme_Hash_Table *tht,
              Scheme_Hash_Table *self_contained_ht, int clone, int tail_depth)
{
  Scheme_Object *els[4], *r, *v;
  int count, i, diff = 0;

  r = scheme_hash_get(dht, digit_obj);
  if (r) return r;

  els[0] = NULL;
  els[1] = NULL;
  els[2] = NULL;
  els[3] = NULL;

  count = SCHEME_PVECTOR_DIGIT_COUNT(digit_obj);
  for (i = 0; i < count; i++) {
    v = SCHEME_PVECTOR_DIGIT_ELS(digit_obj)[i];
    v = resolve_item(v, resolve, top, dht, tht, self_contained_ht, clone, tail_depth);
    if (!SAME_OBJ(v, SCHEME_PVECTOR_DIGIT_ELS(digit_obj)[i]))
      diff = 1;
    els[i] = v;
  }

  if (diff) {
    r = make_digit_from_array(els, 0, count);
  } else {
    r = digit_obj;
  }

  scheme_hash_set(dht, digit_obj, r);

  return r;
}

static Scheme_Object *
resolve_tree(Scheme_Object *ft, int level, Scheme_PVector_Resolve_Proc resolve,
             Scheme_Object *top, Scheme_Hash_Table *dht, Scheme_Hash_Table *tht,
             Scheme_Hash_Table *self_contained_ht, int clone, int tail_depth)
{
  Scheme_Object *prefix, *middle, *suffix, *new_prefix, *new_middle, *new_suffix, *r;

  if (ft_is_empty(ft)) {
    return ft;
  } else if (ft_is_single(ft)) {
    prefix = ft_single_item(ft);
    new_prefix = resolve_item(prefix, resolve, top, dht, tht, self_contained_ht, clone, tail_depth);
    if (SAME_OBJ(prefix, new_prefix)) {
      return ft;
    } else {
      return ft_make_single(new_prefix, level);
    }
  }

  /* the level-0 tree is the pvector itself, which the caller records */
  if (level) {
    r = scheme_hash_get(dht, ft);
    if (r) return r;
  }

  prefix = SCHEME_PVECTOR_A(ft);
  new_prefix = resolve_digit(prefix, resolve, top, dht, tht, self_contained_ht, clone, tail_depth);
  middle = SCHEME_PVECTOR_B(ft);
  new_middle = resolve_tree(middle, level + 1, resolve, top, dht, tht, self_contained_ht, clone, tail_depth);
  suffix = SCHEME_PVECTOR_C(ft);
  new_suffix = resolve_digit(suffix, resolve, top, dht, tht, self_contained_ht, clone, tail_depth);

  if (SAME_OBJ(prefix, new_prefix) && SAME_OBJ(middle, new_middle) && SAME_OBJ(suffix, new_suffix)) {
    r = ft;
  } else {
    r = make_deep_pvector(SCHEME_PVECTOR_LENGTH(ft), new_prefix, new_middle, new_suffix,
                          SCHEME_PVECTOR_PREFIX_LEN(ft), SCHEME_PVECTOR_SUFFIX_LEN(ft));
  }

  if (level)
    scheme_hash_set(dht, ft, r);

  return r;
}

/* For `make-reader-graph`: the pvector with each element replaced by
   its resolved value, in the same shape, or `pv` itself when every
   element resolves to itself. */
Scheme_Object *
scheme_pvector_resolve_elements(Scheme_Object *pv, Scheme_PVector_Resolve_Proc resolve,
                                Scheme_Object *top, Scheme_Hash_Table *dht, Scheme_Hash_Table *tht,
                                Scheme_Hash_Table *self_contained_ht, int clone, int tail_depth)
{
  return resolve_tree(pv, 0, resolve, top, dht, tht, self_contained_ht, clone, tail_depth);
}

/* mirror reversal: every node and digit is rebuilt with its items in
   the opposite order, and a Deep swaps its digits */

static Scheme_Object *
reverse_node(Scheme_Object *node_obj)
{
  Scheme_Object *a, *b, *c = NULL;
  int arity, level;

  arity = SCHEME_PVECTOR_NODE_ARITY(node_obj);
  level = SCHEME_PVECTOR_NODE_LEVEL(node_obj);
  if (level == 0) {
    a = SCHEME_PVECTOR_NODE_A(node_obj);
    b = SCHEME_PVECTOR_NODE_B(node_obj);
    c = SCHEME_PVECTOR_NODE_C(node_obj);
  } else {
    a = reverse_node(SCHEME_PVECTOR_NODE_A(node_obj));
    b = reverse_node(SCHEME_PVECTOR_NODE_B(node_obj));
    if (arity == 3) {
      c = reverse_node(SCHEME_PVECTOR_NODE_C(node_obj));
    }
  }

  if (arity == 2) {
    return make_node2(level, b, a);
  } else {
    return make_node3(level, c, b, a);
  }
}

static Scheme_Object *
reverse_item(Scheme_Object *item)
{
  if (is_tree_node(item)) {
    return reverse_node(item);
  } else {
    return item;
  }
}

static Scheme_Object *
reverse_digit(Scheme_Object *digit_obj)
{
  Scheme_Object *els[4], *out[4];
  int count, i;

  count = digit_items(digit_obj, els, 0);
  for (i = 0; i < count; i++) {
    out[i] = NULL;
  }
  for (i = 0; i < count; i++) {
    Scheme_Object *v;
    v = reverse_item(els[count - 1 - i]);
    out[i] = v;
  }

  return make_digit_from_array(out, 0, count);
}

static Scheme_Object *
reverse_tree(Scheme_Object *ft, int level)
{
  Scheme_Object *prefix, *middle, *suffix;

  if (ft_is_empty(ft)) {
    return ft;
  } else if (ft_is_single(ft)) {
    return ft_make_single(reverse_item(ft_single_item(ft)), level);
  }

  prefix = reverse_digit(SCHEME_PVECTOR_C(ft));
  middle = reverse_tree(SCHEME_PVECTOR_B(ft), level + 1);
  suffix = reverse_digit(SCHEME_PVECTOR_A(ft));
  return make_deep_pvector(SCHEME_PVECTOR_LENGTH(ft), prefix, middle, suffix,
                           SCHEME_PVECTOR_SUFFIX_LEN(ft), SCHEME_PVECTOR_PREFIX_LEN(ft));
}

/* equality walks the left tree while indexing the right */

static int
equal_elem(Scheme_Object *left, Scheme_Object *right_obj, intptr_t *index, void *cycle_data)
{
  Scheme_Object *right;

  SCHEME_USE_FUEL(1);
  right = pvector_ref_unsafe(right_obj, *index);
  if (!scheme_recur_equal(left, right, cycle_data)) {
    return 0;
  }
  (*index)++;
  return 1;
}

static int
equal_node(Scheme_Object *node_obj, Scheme_Object *right_obj, intptr_t *index, void *cycle_data)
{
  int arity, level, i;

  arity = SCHEME_PVECTOR_NODE_ARITY(node_obj);
  level = SCHEME_PVECTOR_NODE_LEVEL(node_obj);
  for (i = 0; i < arity; i++) {
    if (level == 0) {
      if (!equal_elem(node_child(node_obj, i), right_obj, index, cycle_data)) return 0;
    } else {
      if (!equal_node(node_child(node_obj, i), right_obj, index, cycle_data)) return 0;
    }
  }

  return 1;
}

static int
equal_item(Scheme_Object *item, Scheme_Object *right_obj, intptr_t *index, void *cycle_data)
{
  if (is_tree_node(item)) {
    return equal_node(item, right_obj, index, cycle_data);
  } else {
    return equal_elem(item, right_obj, index, cycle_data);
  }
}

static int
equal_digit(Scheme_Object *digit_obj, Scheme_Object *right_obj, intptr_t *index, void *cycle_data)
{
  int count, i;

  count = SCHEME_PVECTOR_DIGIT_COUNT(digit_obj);
  for (i = 0; i < count; i++) {
    if (!equal_item(SCHEME_PVECTOR_DIGIT_ELS(digit_obj)[i], right_obj, index, cycle_data)) {
      return 0;
    }
  }

  return 1;
}

static int
equal_tree(Scheme_Object *ft, Scheme_Object *right_obj, intptr_t *index, void *cycle_data)
{
  if (ft_is_empty(ft)) {
    return 1;
  } else if (ft_is_single(ft)) {
    return equal_item(ft_single_item(ft), right_obj, index, cycle_data);
  }

  if (!equal_digit(SCHEME_PVECTOR_A(ft), right_obj, index, cycle_data)) return 0;
  if (!equal_tree(SCHEME_PVECTOR_B(ft), right_obj, index, cycle_data)) return 0;
  return equal_digit(SCHEME_PVECTOR_C(ft), right_obj, index, cycle_data);
}

static int
pvector_equal(Scheme_Object *left_obj, Scheme_Object *right_obj, void *cycle_data)
{
  intptr_t index = 0;

  if (SCHEME_PVECTOR_LENGTH(left_obj) != SCHEME_PVECTOR_LENGTH(right_obj)) {
    return 0;
  }

  return equal_tree(left_obj, right_obj, &index, cycle_data);
}

/* hashing folds over the elements; `secondary` selects the second hash */

static uintptr_t
hash_elem(Scheme_Object *elem, uintptr_t hash, int secondary, void *cycle_data)
{
  intptr_t elem_hash;

  SCHEME_USE_FUEL(1);
  if (secondary) {
    return hash + scheme_recur_equal_hash_key2(elem, cycle_data);
  } else {
    elem_hash = scheme_recur_equal_hash_key(elem, cycle_data);
    return (hash << 5) + hash + elem_hash;
  }
}

static uintptr_t
hash_node(Scheme_Object *node_obj, uintptr_t hash, int secondary, void *cycle_data)
{
  int arity, level, i;

  arity = SCHEME_PVECTOR_NODE_ARITY(node_obj);
  level = SCHEME_PVECTOR_NODE_LEVEL(node_obj);
  for (i = 0; i < arity; i++) {
    if (level == 0) {
      hash = hash_elem(node_child(node_obj, i), hash, secondary, cycle_data);
    } else {
      hash = hash_node(node_child(node_obj, i), hash, secondary, cycle_data);
    }
  }

  return hash;
}

static uintptr_t
hash_item(Scheme_Object *item, uintptr_t hash, int secondary, void *cycle_data)
{
  if (is_tree_node(item)) {
    return hash_node(item, hash, secondary, cycle_data);
  } else {
    return hash_elem(item, hash, secondary, cycle_data);
  }
}

static uintptr_t
hash_digit(Scheme_Object *digit_obj, uintptr_t hash, int secondary, void *cycle_data)
{
  int count, i;

  count = SCHEME_PVECTOR_DIGIT_COUNT(digit_obj);
  for (i = 0; i < count; i++) {
    hash = hash_item(SCHEME_PVECTOR_DIGIT_ELS(digit_obj)[i], hash, secondary, cycle_data);
  }

  return hash;
}

static uintptr_t
hash_tree(Scheme_Object *ft, uintptr_t hash, int secondary, void *cycle_data)
{
  if (ft_is_empty(ft)) {
    return hash;
  } else if (ft_is_single(ft)) {
    return hash_item(ft_single_item(ft), hash, secondary, cycle_data);
  }

  hash = hash_digit(SCHEME_PVECTOR_A(ft), hash, secondary, cycle_data);
  hash = hash_tree(SCHEME_PVECTOR_B(ft), hash, secondary, cycle_data);
  return hash_digit(SCHEME_PVECTOR_C(ft), hash, secondary, cycle_data);
}

static intptr_t
pvector_hash1(Scheme_Object *pv_obj, intptr_t base, void *cycle_data)
{
  if (!SCHEME_PVECTOR_LENGTH(pv_obj)) {
    return base + 1;
  }

  return hash_tree(pv_obj, base, 0, cycle_data);
}

static intptr_t
pvector_hash2(Scheme_Object *pv_obj, void *cycle_data)
{
  return hash_tree(pv_obj, 0, 1, cycle_data);
}

/* shape statistics */

static void
count_node(Scheme_Object *node_obj, intptr_t *_nodes, intptr_t *_node2, intptr_t *_node3)
{
  int arity, level, i;

  arity = SCHEME_PVECTOR_NODE_ARITY(node_obj);
  level = SCHEME_PVECTOR_NODE_LEVEL(node_obj);
  (*_nodes)++;
  if (arity == 2) (*_node2)++; else (*_node3)++;
  if (level > 0) {
    for (i = 0; i < arity; i++) {
      count_node(node_child(node_obj, i), _nodes, _node2, _node3);
    }
  }
}

static void
count_digit(Scheme_Object *digit_obj, intptr_t *_nodes, intptr_t *_node2, intptr_t *_node3)
{
  int count, i;

  count = SCHEME_PVECTOR_DIGIT_COUNT(digit_obj);
  for (i = 0; i < count; i++) {
    Scheme_Object *item = SCHEME_PVECTOR_DIGIT_ELS(digit_obj)[i];
    if (is_tree_node(item)) {
      count_node(item, _nodes, _node2, _node3);
    }
  }
}

static void
count_tree(Scheme_Object *ft, intptr_t *_nodes, intptr_t *_node2, intptr_t *_node3)
{
  if (ft_is_empty(ft)) {
    return;
  } else if (ft_is_single(ft)) {
    if (is_tree_node(ft)) {
      count_node(ft, _nodes, _node2, _node3);
    }
    return;
  }

  count_digit(SCHEME_PVECTOR_A(ft), _nodes, _node2, _node3);
  count_tree(SCHEME_PVECTOR_B(ft), _nodes, _node2, _node3);
  count_digit(SCHEME_PVECTOR_C(ft), _nodes, _node2, _node3);
}

/* the number of tree levels, counting the element level */
XFORM_NONGCING static int
tree_depth(Scheme_Object *ft)
{
  int depth = 0;

  while (1) {
    if (ft_is_empty(ft)) {
      return depth;
    } else if (!ft_is_deep(ft)) {
      return depth + 1;
    }
    depth++;
    ft = SCHEME_PVECTOR_B(ft);
  }
}

/* ------------------------------------------------------------ */
/* Cursors, with the protocol of the Chez Scheme runtime: a cursor
   stands on an element, `next` moves it and returns the cursor or #f
   past the end, and `value+next` reads then moves.

   The cursor holds a leaf -- a digit of elements or a leaf node --
   with an offset into it, and a stack of pending containers: a Deep
   (its parts are the prefix digit, the middle, and the suffix digit),
   a digit of nodes, or a node above the leaves.  Each stack entry
   records the index of its next part. */

#define PV_CURSOR_DONE 0
#define PV_CURSOR_SINGLE 1
#define PV_CURSOR_LEAF 2

static Scheme_Object *
cursor_int(int v)
{
  return scheme_make_integer(v);
}

static void
cursor_set_done(Scheme_PVector_Cursor *cursor)
{
  cursor->segment = PV_CURSOR_DONE;
  cursor->leaf = scheme_false;
  cursor->offset = 0;
  cursor->count = 0;
  cursor->depth = 0;
}

static void
cursor_push(Scheme_PVector_Cursor *cursor, Scheme_Object *container, int next_index)
{
  Scheme_Object *idx;
  int depth = cursor->depth;

  idx = cursor_int(next_index);
  SCHEME_VEC_ELS(cursor->stack)[depth] = container;
  SCHEME_VEC_ELS(cursor->stack_indexes)[depth] = idx;
  cursor->depth = depth + 1;
}

/* the number of parts of a container, and its part at `index` */
XFORM_NONGCING static int
container_count(Scheme_Object *container)
{
  if (SCHEME_PVECTORP(container)) {
    return 3;
  } else if (SCHEME_PVECTOR_NODE_KIND(container) == SCHEME_PVECTOR_NODE_DIGIT) {
    return SCHEME_PVECTOR_DIGIT_COUNT(container);
  } else {
    return SCHEME_PVECTOR_NODE_ARITY(container);
  }
}

XFORM_NONGCING static Scheme_Object *
container_part(Scheme_Object *container, int index)
{
  if (SCHEME_PVECTORP(container)) {
    if (index == 0) {
      return SCHEME_PVECTOR_A(container);
    } else if (index == 1) {
      return SCHEME_PVECTOR_B(container);
    } else {
      return SCHEME_PVECTOR_C(container);
    }
  } else if (SCHEME_PVECTOR_NODE_KIND(container) == SCHEME_PVECTOR_NODE_DIGIT) {
    return SCHEME_PVECTOR_DIGIT_ELS(container)[index];
  } else {
    return node_child(container, index);
  }
}

/* a leaf is a digit of elements or a level-0 node; a Deep's empty
   middle (#f) is skipped by the caller */
XFORM_NONGCING static int
is_leaf_container(Scheme_Object *v)
{
  if (SCHEME_PVECTORP(v)) {
    return 0;
  } else if (SCHEME_PVECTOR_NODE_KIND(v) == SCHEME_PVECTOR_NODE_DIGIT) {
    return !digit_holds_nodes(v);
  } else {
    return SCHEME_PVECTOR_NODE_LEVEL(v) == 0;
  }
}

/* descend from a part to its first (or last) leaf, pushing the
   containers passed on the way */
static void
cursor_descend(Scheme_PVector_Cursor *cursor, Scheme_Object *part, int reverse)
{
  int count;

  while (!is_leaf_container(part)) {
    count = container_count(part);
    if (reverse) {
      cursor_push(cursor, part, count - 2);
      part = container_part(part, count - 1);
      /* a Deep's last part is its suffix digit, never #f */
    } else {
      cursor_push(cursor, part, 1);
      part = container_part(part, 0);
    }
  }

  count = container_count(part);
  cursor->segment = PV_CURSOR_LEAF;
  cursor->leaf = part;
  cursor->count = count;
  cursor->offset = reverse ? (count - 1) : 0;
}

/* move to the next leaf after the current one is exhausted */
static void
cursor_advance(Scheme_PVector_Cursor *cursor)
{
  Scheme_Object *container, *part, *idx;
  int depth, next, count, reverse;

  reverse = cursor->reverse;
  if (cursor->segment == PV_CURSOR_SINGLE) {
    cursor_set_done(cursor);
    return;
  }

  depth = cursor->depth;
  while (depth > 0) {
    container = SCHEME_VEC_ELS(cursor->stack)[depth - 1];
    next = SCHEME_INT_VAL(SCHEME_VEC_ELS(cursor->stack_indexes)[depth - 1]);
    count = container_count(container);
    while (reverse ? (next >= 0) : (next < count)) {
      part = container_part(container, next);
      next = reverse ? (next - 1) : (next + 1);
      if (SCHEME_FALSEP(part)) {
        continue; /* an empty middle */
      }
      idx = cursor_int(next);
      SCHEME_VEC_ELS(cursor->stack_indexes)[depth - 1] = idx;
      cursor->depth = depth;
      cursor_descend(cursor, part, reverse);
      return;
    }
    --depth;
  }

  cursor_set_done(cursor);
}

static Scheme_Object *
pvector_make_cursor(Scheme_Object *pv_obj, int reverse)
{
  Scheme_PVector_Cursor *cursor;
  Scheme_Object *stack, *indexes;
  int shape, stack_len;

  shape = SCHEME_PVECTOR_SHAPE(pv_obj);
  if (shape == SCHEME_PVECTOR_EMPTY) {
    return scheme_false;
  }

  /* each Deep level holds at most a Deep entry and a digit entry, and
     each node level one entry; the tree depth bounds both */
  stack_len = 3 * tree_depth(pv_obj) + 4;
  stack = scheme_make_vector(stack_len, scheme_false);
  indexes = scheme_make_vector(stack_len, scheme_make_integer(0));

  cursor = (Scheme_PVector_Cursor *)scheme_malloc_tagged(sizeof(Scheme_PVector_Cursor));
  cursor->so.type = scheme_pvector_node_type;
  cursor->kind = SCHEME_PVECTOR_NODE_CURSOR;
  cursor->segment = PV_CURSOR_DONE;
  cursor->offset = 0;
  cursor->count = 0;
  cursor->depth = 0;
  cursor->pv = pv_obj;
  cursor->leaf = scheme_false;
  cursor->stack = stack;
  cursor->stack_indexes = indexes;
  cursor->reverse = reverse ? 1 : 0;

  if (shape == SCHEME_PVECTOR_SINGLE) {
    cursor->segment = PV_CURSOR_SINGLE;
    cursor->leaf = pv_obj;
    cursor->offset = 0;
    cursor->count = 1;
  } else {
    cursor_descend(cursor, pv_obj, reverse);
  }

  return (Scheme_Object *)cursor;
}

static Scheme_Object *
cursor_value(Scheme_PVector_Cursor *cursor)
{
  Scheme_Object *leaf = cursor->leaf;

  if (cursor->segment == PV_CURSOR_SINGLE) {
    return SCHEME_PVECTOR_A(leaf);
  } else if (SCHEME_PVECTOR_NODE_KIND(leaf) == SCHEME_PVECTOR_NODE_DIGIT) {
    return SCHEME_PVECTOR_DIGIT_ELS(leaf)[cursor->offset];
  } else {
    return node_child(leaf, cursor->offset);
  }
}

/* the cursor after moving one element, or #f past the end */
static Scheme_Object *
cursor_next(Scheme_PVector_Cursor *cursor)
{
  int offset = cursor->offset;

  if (cursor->segment == PV_CURSOR_DONE) {
    return scheme_false;
  } else if (cursor->reverse ? (offset == 0) : (offset + 1 == cursor->count)) {
    cursor_advance(cursor);
    return (cursor->segment == PV_CURSOR_DONE) ? scheme_false : (Scheme_Object *)cursor;
  } else {
    cursor->offset = cursor->reverse ? (offset - 1) : (offset + 1);
    return (Scheme_Object *)cursor;
  }
}

static Scheme_Object *
checked_pvector(const char *who, int argc, Scheme_Object **argv)
{
  if (!SCHEME_PVECTORP(argv[0])) {
    scheme_wrong_contract(who, "pvector?", 0, argc, argv);
    return NULL;
  }

  return argv[0];
}

static Scheme_Object *
checked_pvector_value(const char *who, Scheme_Object *value)
{
  Scheme_Object *argv[1];

  if (!SCHEME_PVECTORP(value)) {
    argv[0] = value;
    scheme_wrong_contract(who, "pvector?", 0, 1, argv);
    return NULL;
  }

  return value;
}

static intptr_t
checked_pvector_index_contract(const char *who, int argc, Scheme_Object **argv,
                               int pos, int *too_large)
{
  Scheme_Object *index_obj = argv[pos];

  *too_large = 0;

  if (SCHEME_INTP(index_obj)) {
    intptr_t index = SCHEME_INT_VAL(index_obj);
    if (index >= 0) {
      return index;
    }
  } else if (SCHEME_BIGNUMP(index_obj) && SCHEME_BIGPOS(index_obj)) {
    *too_large = 1;
    return 0;
  }

  scheme_wrong_contract(who, "exact-nonnegative-integer?", pos, argc, argv);
  return 0;
}
static intptr_t
checked_pvector_index(const char *who, int argc, Scheme_Object **argv,
                      Scheme_Object *pv)
{
  intptr_t len, index;
  int too_large;

  index = checked_pvector_index_contract(who, argc, argv, 1, &too_large);
  len = SCHEME_PVECTOR_LENGTH(pv);

  if (too_large || (index >= len)) {
    scheme_out_of_range(who, "pvector", "", argv[1], pv, 0, len - 1);
    return 0;
  }

  return index;
}

static intptr_t
checked_pvector_index_after_contract(const char *who, int argc,
                                     Scheme_Object **argv, int pos,
                                     Scheme_Object *pv, intptr_t index,
                                     int too_large)
{
  intptr_t len;

  len = SCHEME_PVECTOR_LENGTH(pv);
  if (too_large || (index >= len)) {
    scheme_out_of_range(who, "pvector", "", argv[pos], pv, 0, len - 1);
    return 0;
  }

  return index;
}

static intptr_t
checked_pvector_index_value(const char *who, Scheme_Object *pv,
                            Scheme_Object *index_obj)
{
  Scheme_Object *argv[2];

  argv[0] = pv;
  argv[1] = index_obj;
  return checked_pvector_index(who, 2, argv, pv);
}

static intptr_t
checked_pvector_position(const char *who, int pos, int argc, Scheme_Object **argv,
                         Scheme_Object *pv)
{
  intptr_t len, index;
  int too_large;

  index = checked_pvector_index_contract(who, argc, argv, pos, &too_large);
  len = SCHEME_PVECTOR_LENGTH(pv);
  if (too_large || (index > len)) {
    scheme_out_of_range(who, "pvector", "", argv[pos], pv, 0, len);
    return 0;
  }

  return index;
}

static intptr_t
checked_pvector_position_after_contract(const char *who, int pos, int argc,
                                        Scheme_Object **argv,
                                        Scheme_Object *pv, intptr_t index,
                                        int too_large)
{
  intptr_t len;

  len = SCHEME_PVECTOR_LENGTH(pv);
  if (too_large || (index > len)) {
    scheme_out_of_range(who, "pvector", "", argv[pos], pv, 0, len);
    return 0;
  }

  return index;
}

static void
checked_pvector_range(const char *who, int argc, Scheme_Object **argv,
                      Scheme_Object *pv, intptr_t *start, intptr_t *end)
{
  intptr_t len, start_pos, end_pos;

  len = SCHEME_PVECTOR_LENGTH(pv);
  start_pos = scheme_extract_index(who, 1, argc, argv, len + 1, 0);
  end_pos = scheme_extract_index(who, 2, argc, argv, len + 1, 0);
  if (start_pos > len) {
    scheme_out_of_range(who, "pvector", "starting ", argv[1], pv, 0, len);
  }
  if ((end_pos < start_pos) || (end_pos > len)) {
    scheme_out_of_range(who, "pvector", "ending ", argv[2], pv, start_pos, len);
  }
  *start = start_pos;
  *end = end_pos;
}
static Scheme_Object *
pvector_from_small_fields(int count,
                          Scheme_Object *a, Scheme_Object *b,
                          Scheme_Object *c, Scheme_Object *d)
{
  if (count == 0) {
    return core_pvector_empty;
  } else if (count == 1) {
    return make_single_pvector(a);
  } else if (count == 2) {
    return make_deep_pvector(2,
                             make_digit_from_fields(1, a, NULL, NULL, NULL),
                             scheme_false,
                             make_digit_from_fields(1, b, NULL, NULL, NULL),
                             1, 1);
  } else if (count == 3) {
    return make_deep_pvector(3,
                             make_digit_from_fields(1, a, NULL, NULL, NULL),
                             scheme_false,
                             make_digit_from_fields(2, b, c, NULL, NULL),
                             1, 2);
  } else if (count == 4) {
    return make_deep_pvector(4,
                             make_digit_from_fields(2, a, b, NULL, NULL),
                             scheme_false,
                             make_digit_from_fields(2, c, d, NULL, NULL),
                             2, 2);
  } else {
    scheme_signal_error("internal error: small pvector arity is not 0..4");
    return NULL;
  }
}
/* ------------------------------------------------------------ */
/* Element access                                                 */

static Scheme_Object *
pvector_ref_unsafe(Scheme_Object *pv_obj, intptr_t index)
{
  Scheme_PVector *pv = (Scheme_PVector *)pv_obj;
  Scheme_PVector_Digit *prefix, *suffix;
  intptr_t suffix_start;

  if (pv->shape == SCHEME_PVECTOR_SINGLE) {
    return pv->a;
  } else if (pv->shape == SCHEME_PVECTOR_DEEP) {
    prefix = (Scheme_PVector_Digit *)pv->a;
    if (index < prefix->count) {
      return prefix->els[index];
    }
    suffix = (Scheme_PVector_Digit *)pv->c;
    suffix_start = pv->length - suffix->count;
    if (index >= suffix_start) {
      return suffix->els[index - suffix_start];
    } else {
      return ft_ref(pv->b, index - prefix->count);
    }
  } else {
    scheme_signal_error("internal error: empty pvector has no element");
    return NULL;
  }
}

static Scheme_Object *
pvector_view_left_unsafe(Scheme_Object *pv_obj)
{
  Scheme_PVector *pv = (Scheme_PVector *)pv_obj;

  if (pv->shape == SCHEME_PVECTOR_SINGLE) {
    return pv->a;
  } else if (pv->shape == SCHEME_PVECTOR_DEEP) {
    Scheme_PVector_Digit *prefix = (Scheme_PVector_Digit *)pv->a;
    return prefix->els[0];
  } else {
    scheme_signal_error("internal error: empty pvector has no left view");
    return NULL;
  }
}

static Scheme_Object *
pvector_view_right_unsafe(Scheme_Object *pv_obj)
{
  Scheme_PVector *pv = (Scheme_PVector *)pv_obj;

  if (pv->shape == SCHEME_PVECTOR_SINGLE) {
    return pv->a;
  } else if (pv->shape == SCHEME_PVECTOR_DEEP) {
    Scheme_PVector_Digit *suffix = (Scheme_PVector_Digit *)pv->c;
    return suffix->els[suffix->count - 1];
  } else {
    scheme_signal_error("internal error: empty pvector has no right view");
    return NULL;
  }
}

Scheme_Object *
scheme_unsafe_pvector_ref(Scheme_Object *pv, Scheme_Object *index)
{
  return pvector_ref_unsafe(pv, SCHEME_INT_VAL(index));
}

static Scheme_Object *
pvector_set_unsafe(Scheme_Object *pv_obj, intptr_t index, Scheme_Object *value)
{
  Scheme_PVector *pv = (Scheme_PVector *)pv_obj;
  Scheme_Object *prefix, *middle, *suffix;
  intptr_t suffix_start;

  if (pv->shape == SCHEME_PVECTOR_SINGLE) {
    if (SAME_OBJ(pv->a, value)) {
      return pv_obj;
    }
    return make_single_pvector(value);
  }

  suffix_start = pv->length - pv->suffix_len;
  if (index < pv->prefix_len) {
    if (SAME_OBJ(SCHEME_PVECTOR_DIGIT_ELS(pv->a)[index], value)) {
      return pv_obj;
    }
    prefix = make_digit_with_replaced(pv->a, (int)index, value);
    return make_deep_pvector(pv->length, prefix, pv->b, pv->c,
                             pv->prefix_len, pv->suffix_len);
  } else if (index >= suffix_start) {
    if (SAME_OBJ(SCHEME_PVECTOR_DIGIT_ELS(pv->c)[index - suffix_start], value)) {
      return pv_obj;
    }
    suffix = make_digit_with_replaced(pv->c, (int)(index - suffix_start), value);
    return make_deep_pvector(pv->length, pv->a, pv->b, suffix,
                             pv->prefix_len, pv->suffix_len);
  } else {
    middle = ft_set(pv->b, index - pv->prefix_len, value);
    if (SAME_OBJ(middle, pv->b)) {
      return pv_obj;
    }
    return make_deep_pvector(pv->length, pv->a, middle, pv->c,
                             pv->prefix_len, pv->suffix_len);
  }
}

/* ------------------------------------------------------------ */
/* Construction from sequences                                    */

static Scheme_Object *
pvector_from_array(Scheme_Object **items, intptr_t len)
{
  if (len <= 4) {
    return pvector_from_small_fields((int)len,
                                     (len > 0) ? items[0] : NULL,
                                     (len > 1) ? items[1] : NULL,
                                     (len > 2) ? items[2] : NULL,
                                     (len > 3) ? items[3] : NULL);
  }

  return build_ft_from_array(items, 0, len, len, 0);
}

static Scheme_Object *
pvector_from_constant(intptr_t len, Scheme_Object *value)
{
  Scheme_Object **items;
  intptr_t i;

  if (len <= 4) {
    return pvector_from_small_fields((int)len, value, value, value, value);
  }

  items = make_object_array(len);
  for (i = 0; i < len; i++) {
    items[i] = value;
  }

  return build_ft_from_array(items, 0, len, len, 0);
}

static Scheme_Object *
pvector_from_vector(Scheme_Object *vec)
{
  Scheme_Object **items;
  intptr_t len, i;

  len = SCHEME_VEC_SIZE(vec);
  if (len <= 4) {
    return pvector_from_small_fields((int)len,
                                     (len > 0) ? SCHEME_VEC_ELS(vec)[0] : NULL,
                                     (len > 1) ? SCHEME_VEC_ELS(vec)[1] : NULL,
                                     (len > 2) ? SCHEME_VEC_ELS(vec)[2] : NULL,
                                     (len > 3) ? SCHEME_VEC_ELS(vec)[3] : NULL);
  }

  items = make_object_array(len);
  for (i = 0; i < len; i++) {
    items[i] = SCHEME_VEC_ELS(vec)[i];
  }

  return build_ft_from_array(items, 0, len, len, 0);
}

static Scheme_Object *
pvector_from_list(Scheme_Object *list)
{
  Scheme_Object **items;
  Scheme_Object *orig, *cursor;
  intptr_t len, i;

  orig = list;
  len = scheme_proper_list_length(list);
  if (len < 0) {
    scheme_wrong_contract("list->pvector", "list?", 0, 1, &orig);
    return NULL;
  }

  items = make_object_array(len);
  cursor = list;
  for (i = 0; i < len; i++) {
    items[i] = SCHEME_CAR(cursor);
    cursor = SCHEME_CDR(cursor);
  }

  return pvector_from_array(items, len);
}

/* ------------------------------------------------------------ */
/* Primitives                                                     */

static Scheme_Object *
checked_vector_arg(const char *who, int argc, Scheme_Object **argv)
{
  Scheme_Object *vec = argv[0];

  if (SCHEME_NP_CHAPERONEP(vec)) {
    vec = SCHEME_CHAPERONE_VAL(vec);
  }

  if (!SCHEME_VECTORP(vec)) {
    scheme_wrong_contract(who, "vector?", 0, argc, argv);
    return NULL;
  }

  return vec;
}

static void
hash_set_sym(Scheme_Hash_Table *ht, const char *key, Scheme_Object *val)
{
  scheme_hash_set(ht, scheme_intern_symbol(key), val);
}

static Scheme_Object *
core_pvector_p(int argc, Scheme_Object *argv[])
{
  return (SCHEME_PVECTORP(argv[0]) ? scheme_true : scheme_false);
}

static Scheme_Object *
core_pvector_empty_prim(int argc, Scheme_Object *argv[])
{
  return core_pvector_empty;
}

static Scheme_Object *
core_pvector_empty_p(int argc, Scheme_Object *argv[])
{
  /* a predicate on any value, as on the CS runtime: a non-pvector is
     not an empty pvector */
  if (!SCHEME_PVECTORP(argv[0]))
    return scheme_false;
  return ((SCHEME_PVECTOR_SHAPE(argv[0]) == SCHEME_PVECTOR_EMPTY) ? scheme_true : scheme_false);
}

static Scheme_Object *
core_pvector_length_prim(int argc, Scheme_Object *argv[])
{
  Scheme_Object *pv_obj;

  pv_obj = checked_pvector("pvector-length", argc, argv);
  return scheme_make_integer(SCHEME_PVECTOR_LENGTH(pv_obj));
}

static Scheme_Object *
core_pvector_shape_stats(int argc, Scheme_Object *argv[])
{
  Scheme_Object *pv_obj;
  Scheme_Hash_Table *ht;
  intptr_t nodes = 0, node2 = 0, node3 = 0, middle_measure;
  int shape, depth;

  pv_obj = checked_pvector("pvector-shape-stats", argc, argv);
  ht = scheme_make_hash_table(SCHEME_hash_ptr);
  shape = SCHEME_PVECTOR_SHAPE(pv_obj);

  hash_set_sym(ht, "backend", scheme_intern_symbol("bc-native"));
  hash_set_sym(ht, "chunked-tree?", scheme_false);
  hash_set_sym(ht, "chunk-index-vectors", scheme_make_integer(0));
  hash_set_sym(ht, "chunk-index-slots", scheme_make_integer(0));
  hash_set_sym(ht, "ref-cache?", scheme_false);
  hash_set_sym(ht, "length", scheme_make_integer(SCHEME_PVECTOR_LENGTH(pv_obj)));

  if (shape == SCHEME_PVECTOR_EMPTY) {
    hash_set_sym(ht, "representation", scheme_intern_symbol("empty"));
    hash_set_sym(ht, "empty", scheme_make_integer(1));
  } else if (shape == SCHEME_PVECTOR_SINGLE) {
    hash_set_sym(ht, "representation", scheme_intern_symbol("single"));
    hash_set_sym(ht, "single", scheme_make_integer(1));
  } else {
    count_tree(pv_obj, &nodes, &node2, &node3);
    hash_set_sym(ht, "representation", scheme_intern_symbol("large-finger"));
    hash_set_sym(ht, "large-finger", scheme_make_integer(1));
    hash_set_sym(ht, "digit-storage", scheme_intern_symbol("objects"));
    hash_set_sym(ht, "inline-digits", scheme_make_integer(0));
    hash_set_sym(ht, "digit-vectors", scheme_make_integer(2));
    hash_set_sym(ht, "prefix-length", scheme_make_integer(SCHEME_PVECTOR_PREFIX_LEN(pv_obj)));
    hash_set_sym(ht, "suffix-length", scheme_make_integer(SCHEME_PVECTOR_SUFFIX_LEN(pv_obj)));
    middle_measure = ft_measure(SCHEME_PVECTOR_B(pv_obj));
    depth = tree_depth(pv_obj);
    hash_set_sym(ht, "middle-measure", scheme_make_integer(middle_measure));
    hash_set_sym(ht, "finger-depth", scheme_make_integer(depth));
    hash_set_sym(ht, "finger-nodes", scheme_make_integer(nodes));
    hash_set_sym(ht, "node2", scheme_make_integer(node2));
    hash_set_sym(ht, "node3", scheme_make_integer(node3));
    hash_set_sym(ht, "payload-vectors", scheme_make_integer(0));
  }

  return (Scheme_Object *)ht;
}

static Scheme_Object *
core_vector_to_pvector(int argc, Scheme_Object *argv[])
{
  Scheme_Object *vec;

  vec = checked_vector_arg("vector->pvector", argc, argv);
  return pvector_from_vector(vec);
}

static Scheme_Object *
core_immutable_vector_to_pvector(int argc, Scheme_Object *argv[])
{
  Scheme_Object *vec;

  vec = checked_vector_arg("immutable-vector->pvector", argc, argv);
  return pvector_from_vector(vec);
}

static Scheme_Object *
core_fresh_vector_to_pvector(int argc, Scheme_Object *argv[])
{
  Scheme_Object *vec;

  vec = checked_vector_arg("fresh-vector->pvector", argc, argv);
  return pvector_from_vector(vec);
}

static Scheme_Object *
core_list_to_pvector(int argc, Scheme_Object *argv[])
{
  return pvector_from_list(argv[0]);
}

static Scheme_Object *
core_make_single_pvector(int argc, Scheme_Object *argv[])
{
  return make_single_pvector(argv[0]);
}

static Scheme_Object *
core_make_deep2_pvector(int argc, Scheme_Object *argv[])
{
  return pvector_from_small_fields(2, argv[0], argv[1], NULL, NULL);
}

static Scheme_Object *
core_make_deep3_pvector(int argc, Scheme_Object *argv[])
{
  return pvector_from_small_fields(3, argv[0], argv[1], argv[2], NULL);
}

static Scheme_Object *
core_make_deep4_pvector(int argc, Scheme_Object *argv[])
{
  return pvector_from_small_fields(4, argv[0], argv[1], argv[2], argv[3]);
}

static Scheme_Object *
core_make_pvector(int argc, Scheme_Object *argv[])
{
  intptr_t len;

  /* `scheme_extract_index` does not report a positive bignum as too
     large, so check for one first */
  if (SCHEME_BIGNUMP(argv[0]) && SCHEME_BIGPOS(argv[0])) {
    scheme_contract_error("make-pvector", "length exceeds the maximum pvector length",
                          "length", 1, argv[0],
                          "maximum", 1, scheme_make_integer_value(PVECTOR_MAX_LENGTH),
                          NULL);
    return NULL;
  }

  len = scheme_extract_index("make-pvector", 0, argc, argv, -1, 0);
  if (len > PVECTOR_MAX_LENGTH) {
    scheme_contract_error("make-pvector", "length exceeds the maximum pvector length",
                          "length", 1, scheme_make_integer_value(len),
                          "maximum", 1, scheme_make_integer_value(PVECTOR_MAX_LENGTH),
                          NULL);
    return NULL;
  }
  return pvector_from_constant(len, argv[1]);
}

static Scheme_Object *
core_pvector_to_vector(int argc, Scheme_Object *argv[])
{
  Scheme_Object *pv_obj;

  pv_obj = checked_pvector("pvector->vector", argc, argv);
  return pvector_to_vector_unsafe(pv_obj);
}

static Scheme_Object *
core_pvector_to_list(int argc, Scheme_Object *argv[])
{
  Scheme_Object *pv_obj;

  pv_obj = checked_pvector("pvector->list", argc, argv);
  return pvector_to_list_unsafe(pv_obj);
}

static Scheme_Object *
core_pvector_ref_prim(int argc, Scheme_Object *argv[])
{
  Scheme_Object *pv_obj;
  intptr_t index;
  int too_large;

  index = checked_pvector_index_contract("pvector-ref", argc, argv, 1, &too_large);
  pv_obj = checked_pvector("pvector-ref", argc, argv);
  index = checked_pvector_index_after_contract("pvector-ref", argc, argv, 1,
                                               pv_obj, index, too_large);
  return pvector_ref_unsafe(pv_obj, index);
}

static Scheme_Object *
core_unsafe_pvector_length_prim(int argc, Scheme_Object *argv[])
{
  return scheme_make_integer(SCHEME_PVECTOR_LENGTH(argv[0]));
}

static Scheme_Object *
core_unsafe_pvector_ref_prim(int argc, Scheme_Object *argv[])
{
  return pvector_ref_unsafe(argv[0], SCHEME_INT_VAL(argv[1]));
}

static Scheme_Object *
core_unsafe_pvector_view_left_prim(int argc, Scheme_Object *argv[])
{
  return pvector_view_left_unsafe(argv[0]);
}

static Scheme_Object *
core_unsafe_pvector_view_right_prim(int argc, Scheme_Object *argv[])
{
  return pvector_view_right_unsafe(argv[0]);
}

/* in-range index, as from a walk of the pvector's elements */
Scheme_Object *
scheme_pvector_set(Scheme_Object *pv, intptr_t i, Scheme_Object *v)
{
  return pvector_set_unsafe(pv, i, v);
}

static Scheme_Object *
core_pvector_set_prim(int argc, Scheme_Object *argv[])
{
  Scheme_Object *pv_obj;
  intptr_t index;
  int too_large;

  index = checked_pvector_index_contract("pvector-set", argc, argv, 1, &too_large);
  pv_obj = checked_pvector("pvector-set", argc, argv);
  index = checked_pvector_index_after_contract("pvector-set", argc, argv, 1,
                                               pv_obj, index, too_large);
  return pvector_set_unsafe(pv_obj, index, argv[2]);
}

static Scheme_Object *
core_pvector_cons_left_prim(int argc, Scheme_Object *argv[])
{
  Scheme_Object *pv_obj;

  pv_obj = checked_pvector("pvector-cons-left", argc, argv);
  check_pvector_growth("pvector-cons-left", SCHEME_PVECTOR_LENGTH(pv_obj));
  return ft_cons_left(pv_obj, argv[1], 0);
}

static Scheme_Object *
core_pvector_cons_right_prim(int argc, Scheme_Object *argv[])
{
  Scheme_Object *pv_obj;

  pv_obj = checked_pvector("pvector-cons-right", argc, argv);
  check_pvector_growth("pvector-cons-right", SCHEME_PVECTOR_LENGTH(pv_obj));
  return ft_cons_right(pv_obj, argv[1], 0);
}

static Scheme_Object *
core_pvector_pop_left_prim(int argc, Scheme_Object *argv[])
{
  Scheme_Object *pv_obj, *vals[2];

  pv_obj = checked_pvector("pvector-pop-left", argc, argv);
  if (SCHEME_PVECTOR_SHAPE(pv_obj) == SCHEME_PVECTOR_EMPTY) {
    scheme_signal_error("pvector-pop-left: empty pvector");
    return NULL;
  }
  vals[0] = NULL;
  vals[1] = NULL;
  ft_view_left(pv_obj, 0, &vals[0], &vals[1]);
  return scheme_values(2, vals);
}

static Scheme_Object *
core_pvector_pop_right_prim(int argc, Scheme_Object *argv[])
{
  Scheme_Object *pv_obj, *vals[2];

  pv_obj = checked_pvector("pvector-pop-right", argc, argv);
  if (SCHEME_PVECTOR_SHAPE(pv_obj) == SCHEME_PVECTOR_EMPTY) {
    scheme_signal_error("pvector-pop-right: empty pvector");
    return NULL;
  }
  vals[0] = NULL;
  vals[1] = NULL;
  ft_view_right(pv_obj, 0, &vals[1], &vals[0]);
  return scheme_values(2, vals);
}

static Scheme_Object *
core_pvector_append_prim(int argc, Scheme_Object *argv[])
{
  Scheme_Object *left_obj, *right_obj;

  left_obj = checked_pvector("pvector-append", argc, argv);
  if (!SCHEME_PVECTORP(argv[1])) {
    scheme_wrong_contract("pvector-append", "pvector?", 1, argc, argv);
    return NULL;
  }
  right_obj = argv[1];
  check_pvector_append_length(SCHEME_PVECTOR_LENGTH(left_obj) + SCHEME_PVECTOR_LENGTH(right_obj));

  return ft_append(left_obj, right_obj, 0);
}

static Scheme_Object *
core_pvector_map_prim(int argc, Scheme_Object *argv[])
{
  Scheme_Object *pv_obj, *proc;

  pv_obj = checked_pvector("pvector-map", argc, argv);
  proc = argv[1];

  if (SAME_OBJ(proc, scheme_values_proc)) {
    return pv_obj;
  } else if (SAME_OBJ(proc, scheme_void_proc)) {
    return pvector_from_constant(SCHEME_PVECTOR_LENGTH(pv_obj), scheme_void);
  }

  scheme_check_proc_arity("pvector-map", 1, 1, argc, argv);
  return map_tree(pv_obj, proc, 0);
}

static Scheme_Object *
core_pvector_for_each_prim(int argc, Scheme_Object *argv[])
{
  Scheme_Object *pv_obj, *proc;

  pv_obj = checked_pvector("pvector-for-each", argc, argv);
  proc = argv[1];

  if (SAME_OBJ(proc, scheme_values_proc)
      || SAME_OBJ(proc, scheme_void_proc)) {
    return scheme_void;
  }

  scheme_check_proc_arity("pvector-for-each", 1, 1, argc, argv);
  for_each_tree(pv_obj, proc);
  return scheme_void;
}

static Scheme_Object *
core_unsafe_pvector_for_each_prim(int argc, Scheme_Object *argv[])
{
  Scheme_Object *proc = argv[1];

  if (!SAME_OBJ(proc, scheme_values_proc)
      && !SAME_OBJ(proc, scheme_void_proc)) {
    for_each_tree(argv[0], proc);
  }
  return scheme_void;
}

static Scheme_Object *
core_pvector_fold_left_prim(int argc, Scheme_Object *argv[])
{
  Scheme_Object *pv_obj;

  pv_obj = checked_pvector("pvector-fold-left", argc, argv);
  scheme_check_proc_arity("pvector-fold-left", 2, 2, argc, argv);
  return fold_tree(pv_obj, argv[1], argv[2]);
}

static Scheme_Object *
core_unsafe_pvector_fold_left_prim(int argc, Scheme_Object *argv[])
{
  return fold_tree(argv[0], argv[1], argv[2]);
}

static Scheme_Object *
core_pvector_reverse_prim(int argc, Scheme_Object *argv[])
{
  Scheme_Object *pv_obj;

  pv_obj = checked_pvector("pvector-reverse", argc, argv);
  return reverse_tree(pv_obj, 0);
}

/* the elements before `pos` (0 < pos < len) */
static Scheme_Object *
pvector_take_unsafe(Scheme_Object *pv_obj, intptr_t pos)
{
  Scheme_Object *left = NULL, *item = NULL, *right = NULL;
  intptr_t sub = 0;

  ft_split(pv_obj, pos, 0, &left, &item, &sub, &right);
  return left;
}

/* the elements from `pos` on (0 < pos < len) */
static Scheme_Object *
pvector_drop_unsafe(Scheme_Object *pv_obj, intptr_t pos)
{
  Scheme_Object *left = NULL, *item = NULL, *right = NULL;
  intptr_t sub = 0;

  ft_split(pv_obj, pos, 0, &left, &item, &sub, &right);
  return ft_cons_left(right, item, 0);
}

static void
pvector_split_at_unsafe(Scheme_Object *pv_obj, intptr_t pos,
                        Scheme_Object **out_left, Scheme_Object **out_right)
{
  Scheme_Object *left = NULL, *item = NULL, *right = NULL;
  intptr_t sub = 0, len;

  len = SCHEME_PVECTOR_LENGTH(pv_obj);
  if (pos <= 0) {
    *out_left = core_pvector_empty;
    *out_right = pv_obj;
  } else if (pos >= len) {
    *out_left = pv_obj;
    *out_right = core_pvector_empty;
  } else {
    ft_split(pv_obj, pos, 0, &left, &item, &sub, &right);
    right = ft_cons_left(right, item, 0);
    *out_left = left;
    *out_right = right;
  }
}

static Scheme_Object *
core_pvector_split_at_prim(int argc, Scheme_Object *argv[])
{
  Scheme_Object *pv_obj, *vals[2];
  intptr_t pos;
  int too_large;

  pos = checked_pvector_index_contract("pvector-split-at", argc, argv, 1, &too_large);
  pv_obj = checked_pvector("pvector-split-at", argc, argv);
  pos = checked_pvector_position_after_contract("pvector-split-at", 1, argc, argv,
                                                pv_obj, pos, too_large);
  vals[0] = NULL;
  vals[1] = NULL;
  pvector_split_at_unsafe(pv_obj, pos, &vals[0], &vals[1]);
  return scheme_values(2, vals);
}

/* the last `pos` elements, then the elements before them */
static Scheme_Object *
core_pvector_split_at_right_prim(int argc, Scheme_Object *argv[])
{
  Scheme_Object *pv_obj, *vals[2];
  Scheme_Object *left = NULL, *right = NULL;
  intptr_t pos, len;
  int too_large;

  pos = checked_pvector_index_contract("pvector-split-at-right", argc, argv, 1, &too_large);
  pv_obj = checked_pvector("pvector-split-at-right", argc, argv);
  pos = checked_pvector_position_after_contract("pvector-split-at-right", 1, argc, argv,
                                                pv_obj, pos, too_large);
  len = SCHEME_PVECTOR_LENGTH(pv_obj);
  pvector_split_at_unsafe(pv_obj, len - pos, &left, &right);
  vals[0] = right;
  vals[1] = left;
  return scheme_values(2, vals);
}

static Scheme_Object *
core_pvector_split_prim(int argc, Scheme_Object *argv[])
{
  Scheme_Object *pv_obj, *vals[3];
  intptr_t index, sub = 0;
  int too_large;

  index = checked_pvector_index_contract("pvector-split", argc, argv, 1, &too_large);
  pv_obj = checked_pvector("pvector-split", argc, argv);
  index = checked_pvector_index_after_contract("pvector-split", argc, argv, 1,
                                               pv_obj, index, too_large);
  vals[0] = NULL;
  vals[1] = NULL;
  vals[2] = NULL;
  ft_split(pv_obj, index, 0, &vals[0], &vals[1], &sub, &vals[2]);
  return scheme_values(3, vals);
}

static Scheme_Object *
core_pvector_insert_prim(int argc, Scheme_Object *argv[])
{
  Scheme_Object *pv_obj, *left = NULL, *item = NULL, *right = NULL, *digit;
  intptr_t index, len, sub = 0, suffix_start;
  int too_large, plen, slen;

  index = checked_pvector_index_contract("pvector-insert", argc, argv, 1, &too_large);
  pv_obj = checked_pvector("pvector-insert", argc, argv);
  index = checked_pvector_position_after_contract("pvector-insert", 1, argc, argv,
                                                  pv_obj, index, too_large);
  len = SCHEME_PVECTOR_LENGTH(pv_obj);
  check_pvector_growth("pvector-insert", len);

  if (index == 0) {
    return ft_cons_left(pv_obj, argv[2], 0);
  } else if (index == len) {
    return ft_cons_right(pv_obj, argv[2], 0);
  }

  /* strictly inside a Deep: a digit with room takes the element in
     place; otherwise split and rejoin */
  plen = SCHEME_PVECTOR_PREFIX_LEN(pv_obj);
  slen = SCHEME_PVECTOR_SUFFIX_LEN(pv_obj);
  suffix_start = len - slen;
  if ((index <= plen) && (plen < 4)) {
    digit = make_digit_with_inserted(SCHEME_PVECTOR_A(pv_obj), (int)index, argv[2]);
    return make_deep_pvector(len + 1, digit, SCHEME_PVECTOR_B(pv_obj), SCHEME_PVECTOR_C(pv_obj),
                             plen + 1, slen);
  } else if ((index >= suffix_start) && (slen < 4)) {
    digit = make_digit_with_inserted(SCHEME_PVECTOR_C(pv_obj), (int)(index - suffix_start), argv[2]);
    return make_deep_pvector(len + 1, SCHEME_PVECTOR_A(pv_obj), SCHEME_PVECTOR_B(pv_obj), digit,
                             plen, slen + 1);
  }

  ft_split(pv_obj, index, 0, &left, &item, &sub, &right);
  left = ft_cons_right(left, argv[2], 0);
  right = ft_cons_left(right, item, 0);
  return ft_append(left, right, 0);
}

static Scheme_Object *
core_pvector_delete_prim(int argc, Scheme_Object *argv[])
{
  Scheme_Object *pv_obj, *vals[2], *digit;
  Scheme_Object *left = NULL, *item = NULL, *right = NULL;
  intptr_t index, len, sub = 0, suffix_start;
  int too_large, plen, slen;

  index = checked_pvector_index_contract("pvector-delete", argc, argv, 1, &too_large);
  pv_obj = checked_pvector("pvector-delete", argc, argv);
  index = checked_pvector_index_after_contract("pvector-delete", argc, argv, 1,
                                               pv_obj, index, too_large);
  len = SCHEME_PVECTOR_LENGTH(pv_obj);

  if (SCHEME_PVECTOR_SHAPE(pv_obj) == SCHEME_PVECTOR_SINGLE) {
    vals[0] = core_pvector_empty;
    vals[1] = SCHEME_PVECTOR_A(pv_obj);
    return scheme_values(2, vals);
  }

  /* an element in a digit of two or more leaves the digit in place;
     otherwise split around it and rejoin */
  plen = SCHEME_PVECTOR_PREFIX_LEN(pv_obj);
  slen = SCHEME_PVECTOR_SUFFIX_LEN(pv_obj);
  suffix_start = len - slen;
  if ((index < plen) && (plen > 1)) {
    vals[1] = SCHEME_PVECTOR_DIGIT_ELS(SCHEME_PVECTOR_A(pv_obj))[index];
    digit = make_digit_without(SCHEME_PVECTOR_A(pv_obj), (int)index);
    vals[0] = make_deep_pvector(len - 1, digit, SCHEME_PVECTOR_B(pv_obj), SCHEME_PVECTOR_C(pv_obj),
                                plen - 1, slen);
    return scheme_values(2, vals);
  } else if ((index >= suffix_start) && (slen > 1)) {
    vals[1] = SCHEME_PVECTOR_DIGIT_ELS(SCHEME_PVECTOR_C(pv_obj))[index - suffix_start];
    digit = make_digit_without(SCHEME_PVECTOR_C(pv_obj), (int)(index - suffix_start));
    vals[0] = make_deep_pvector(len - 1, SCHEME_PVECTOR_A(pv_obj), SCHEME_PVECTOR_B(pv_obj), digit,
                                plen, slen - 1);
    return scheme_values(2, vals);
  }

  ft_split(pv_obj, index, 0, &left, &item, &sub, &right);
  vals[0] = ft_append(left, right, 0);
  vals[1] = item;
  return scheme_values(2, vals);
}

static Scheme_Object *
core_pvector_take_prim(int argc, Scheme_Object *argv[])
{
  Scheme_Object *pv_obj;
  intptr_t pos, len;
  int too_large;

  pos = checked_pvector_index_contract("pvector-take", argc, argv, 1, &too_large);
  pv_obj = checked_pvector("pvector-take", argc, argv);
  pos = checked_pvector_position_after_contract("pvector-take", 1, argc, argv,
                                                pv_obj, pos, too_large);
  len = SCHEME_PVECTOR_LENGTH(pv_obj);
  if (pos == 0) return core_pvector_empty;
  if (pos == len) return pv_obj;
  return pvector_take_unsafe(pv_obj, pos);
}

static Scheme_Object *
core_pvector_drop_prim(int argc, Scheme_Object *argv[])
{
  Scheme_Object *pv_obj;
  intptr_t pos, len;
  int too_large;

  pos = checked_pvector_index_contract("pvector-drop", argc, argv, 1, &too_large);
  pv_obj = checked_pvector("pvector-drop", argc, argv);
  pos = checked_pvector_position_after_contract("pvector-drop", 1, argc, argv,
                                                pv_obj, pos, too_large);
  len = SCHEME_PVECTOR_LENGTH(pv_obj);
  if (pos == 0) return pv_obj;
  if (pos == len) return core_pvector_empty;
  return pvector_drop_unsafe(pv_obj, pos);
}

static Scheme_Object *
core_pvector_take_right_prim(int argc, Scheme_Object *argv[])
{
  Scheme_Object *pv_obj;
  intptr_t pos, len;
  int too_large;

  pos = checked_pvector_index_contract("pvector-take-right", argc, argv, 1, &too_large);
  pv_obj = checked_pvector("pvector-take-right", argc, argv);
  pos = checked_pvector_position_after_contract("pvector-take-right", 1, argc, argv,
                                                pv_obj, pos, too_large);
  len = SCHEME_PVECTOR_LENGTH(pv_obj);
  if (pos == 0) return core_pvector_empty;
  if (pos == len) return pv_obj;
  return pvector_drop_unsafe(pv_obj, len - pos);
}

static Scheme_Object *
core_pvector_drop_right_prim(int argc, Scheme_Object *argv[])
{
  Scheme_Object *pv_obj;
  intptr_t pos, len;
  int too_large;

  pos = checked_pvector_index_contract("pvector-drop-right", argc, argv, 1, &too_large);
  pv_obj = checked_pvector("pvector-drop-right", argc, argv);
  pos = checked_pvector_position_after_contract("pvector-drop-right", 1, argc, argv,
                                                pv_obj, pos, too_large);
  len = SCHEME_PVECTOR_LENGTH(pv_obj);
  if (pos == 0) return pv_obj;
  if (pos == len) return core_pvector_empty;
  return pvector_take_unsafe(pv_obj, len - pos);
}

static Scheme_Object *
core_pvector_copy_prim(int argc, Scheme_Object *argv[])
{
  Scheme_Object *pv_obj;
  intptr_t len, start, end;
  int start_too_large, end_too_large;

  start = checked_pvector_index_contract("pvector-copy", argc, argv, 1,
                                         &start_too_large);
  end = checked_pvector_index_contract("pvector-copy", argc, argv, 2,
                                       &end_too_large);
  pv_obj = checked_pvector("pvector-copy", argc, argv);
  len = SCHEME_PVECTOR_LENGTH(pv_obj);
  if (start_too_large || (start > len)) {
    scheme_out_of_range("pvector-copy", "pvector", "starting ",
                        argv[1], pv_obj, 0, len);
  }
  if (end_too_large || (end < start) || (end > len)) {
    scheme_out_of_range("pvector-copy", "pvector", "ending ",
                        argv[2], pv_obj, start, len);
  }

  if (start == end) return core_pvector_empty;
  if ((start == 0) && (end == len)) return pv_obj;
  if (start == 0) return pvector_take_unsafe(pv_obj, end);
  if (end == len) return pvector_drop_unsafe(pv_obj, start);
  return pvector_take_unsafe(pvector_drop_unsafe(pv_obj, start), end - start);
}

/* cursors */

static Scheme_Object *
core_pvector_cursor_start_prim(int argc, Scheme_Object *argv[])
{
  Scheme_Object *pv_obj;

  pv_obj = checked_pvector("pvector-cursor-start", argc, argv);
  return pvector_make_cursor(pv_obj, SCHEME_TRUEP(argv[1]));
}

static Scheme_PVector_Cursor *
checked_cursor(const char *who, int argc, Scheme_Object **argv)
{
  Scheme_Object *cursor_obj = argv[0];
  Scheme_PVector_Cursor *cursor;

  if (!SCHEME_PVECTOR_CURSORP(cursor_obj)) {
    scheme_wrong_contract(who, "pvector cursor?", 0, argc, argv);
    return NULL;
  }

  cursor = (Scheme_PVector_Cursor *)cursor_obj;
  if (!SCHEME_PVECTORP(cursor->pv)) {
    scheme_wrong_contract(who, "pvector cursor?", 0, argc, argv);
    return NULL;
  }

  return cursor;
}

static Scheme_Object *
core_pvector_cursor_value_prim(int argc, Scheme_Object *argv[])
{
  Scheme_PVector_Cursor *cursor;

  cursor = checked_cursor("pvector-cursor-value", argc, argv);
  return cursor_value(cursor);
}

static Scheme_Object *
core_pvector_cursor_next_prim(int argc, Scheme_Object *argv[])
{
  Scheme_PVector_Cursor *cursor;

  cursor = checked_cursor("pvector-cursor-next", argc, argv);
  return cursor_next(cursor);
}

static Scheme_Object *
core_pvector_cursor_value_next_prim(int argc, Scheme_Object *argv[])
{
  Scheme_PVector_Cursor *cursor;
  Scheme_Object *vals[2];

  cursor = checked_cursor("pvector-cursor-value+next", argc, argv);
  vals[0] = cursor_value(cursor);
  vals[1] = cursor_next(cursor);
  return scheme_values(2, vals);
}

/* The reader's `#pvector` literal: the expanded form ((element ...) #f)
   and the raw form (root-id-or-Empty defs), parsed with the same
   grammar and invariant checks as the CS runtime (rumble/pvector.ss).
   A definition table entry is a node, a pvector (a Single, or a Deep
   over elements or over nodes), or a digit, kept as a vector whose
   first element is the symbol Digit or Digit/val. */

#define LIT_KIND_PVECTOR   0x01
#define LIT_KIND_INNER     0x02
#define LIT_KIND_NODE      0x04
#define LIT_KIND_DIGIT_VAL 0x08
#define LIT_KIND_DIGIT     0x10

#define LIT_WHO "pvector-literal->pvector: "

/* bound on the nesting of on-demand definition parsing in the
   forward-reference form; valid literals need at most about 112 (see
   `lit_ref`), so this leaves a wide margin */
#define LIT_MAX_REF_DEPTH 1024

XFORM_NONGCING static const char *lit_kind_name(int kind)
{
  switch (kind) {
  case LIT_KIND_PVECTOR: return "pvector";
  case LIT_KIND_INNER: return "inner";
  case LIT_KIND_NODE: return "node";
  case LIT_KIND_DIGIT_VAL: return "digit/val";
  case LIT_KIND_DIGIT: return "digit";
  case (LIT_KIND_NODE | LIT_KIND_INNER): return "(node inner)";
  default: return "#f";
  }
}

static int lit_symbol_p(Scheme_Object *v, const char *name)
{
  return SCHEME_SYMBOLP(v) && SAME_OBJ(v, scheme_intern_symbol(name));
}

XFORM_NONGCING static int lit_id_p(Scheme_Object *v)
{
  return SCHEME_INTP(v) && (SCHEME_INT_VAL(v) >= 0);
}

static int lit_object_kind(Scheme_Object *v)
{
  Scheme_Object *first;

  if (SCHEME_PVECTORP(v)) {
    if (ft_is_deep(v) && (SCHEME_PVECTOR_PREFIX_LEN(v) > 0)) {
      first = SCHEME_PVECTOR_DIGIT_ELS(SCHEME_PVECTOR_A(v))[0];
      return is_tree_node(first) ? LIT_KIND_INNER : LIT_KIND_PVECTOR;
    }
    return LIT_KIND_PVECTOR;
  } else if (is_tree_node(v)) {
    return LIT_KIND_NODE;
  } else if (SCHEME_VECTORP(v) && (SCHEME_VEC_SIZE(v) > 0)) {
    if (lit_symbol_p(SCHEME_VEC_ELS(v)[0], "Digit/val"))
      return LIT_KIND_DIGIT_VAL;
    if (lit_symbol_p(SCHEME_VEC_ELS(v)[0], "Digit"))
      return LIT_KIND_DIGIT;
  }
  return 0;
}

static void lit_check_kind(intptr_t id, Scheme_Object *v, int expected)
{
  int kind;
  const char *kind_name, *expected_name;

  kind = lit_object_kind(v);
  if (!(kind & expected)) {
    kind_name = lit_kind_name(kind);
    expected_name = lit_kind_name(expected);
    scheme_raise_exn(MZEXN_FAIL,
                     LIT_WHO "reference id %ld has kind %s, expected %s",
                     id, kind_name, expected_name);
  }
}

static void lit_check_proper_list(const char *who, Scheme_Object *v)
{
  if (scheme_proper_list_length(v) < 0) {
    scheme_raise_exn(MZEXN_FAIL, LIT_WHO "%s is not a proper list: %V", who, v);
  }
}

static void lit_check_size(const char *variant, Scheme_Object *size, intptr_t expected)
{
  if (!SCHEME_INTP(size) || (SCHEME_INT_VAL(size) != expected)) {
    scheme_raise_exn(MZEXN_FAIL, LIT_WHO "%s size mismatch: expected %ld, got %V",
                     variant, expected, size);
  }
}

static void lit_check_digit_arity(const char *variant, int len)
{
  if ((len < 1) || (len > 4)) {
    scheme_raise_exn(MZEXN_FAIL, LIT_WHO "%s expects 1 to 4 elements, got %d", variant, len);
  }
}

static void lit_check_node_arity(const char *variant, int len)
{
  if ((len != 2) && (len != 3)) {
    scheme_raise_exn(MZEXN_FAIL, LIT_WHO "%s expects 2 or 3 elements, got %d", variant, len);
  }
}

/* the common level of the nodes in `vec` from `start`, with an error
   when two differ */
static int lit_items_level(const char *variant, Scheme_Object *vec, int start)
{
  int i, level, other, count = SCHEME_VEC_SIZE(vec);

  level = SCHEME_PVECTOR_NODE_LEVEL(SCHEME_VEC_ELS(vec)[start]);
  for (i = start + 1; i < count; i++) {
    other = SCHEME_PVECTOR_NODE_LEVEL(SCHEME_VEC_ELS(vec)[i]);
    if (other != level) {
      scheme_raise_exn(MZEXN_FAIL, LIT_WHO "%s holds nodes at different levels: %d and %d",
                       variant, level, other);
    }
  }
  return level;
}

XFORM_NONGCING static intptr_t lit_nodes_measure(Scheme_Object *vec, int start)
{
  int i, count = SCHEME_VEC_SIZE(vec);
  intptr_t measure = 0;

  for (i = start; i < count; i++) {
    measure += SCHEME_PVECTOR_NODE_MEASURE(SCHEME_VEC_ELS(vec)[i]);
  }
  return measure;
}

/* `inner` is a middle (false, a node or a Deep); its nodes must sit one
   level above the digits whose node level is `level` (-1 for digits
   of elements) */
static void lit_check_inner(const char *variant, Scheme_Object *inner, int level)
{
  int inner_level;

  if (!SCHEME_FALSEP(inner)) {
    /* item levels: an element is 0 and a node is its level + 1 */
    inner_level = middle_item_level(inner);
    if (inner_level != level + 2) {
      scheme_raise_exn(MZEXN_FAIL, LIT_WHO "%s middle holds level-%d nodes, expected level %d",
                       variant, inner_level - 1, level + 1);
    }
  }
}

/* resolves a reference in a definition table.  In the sequential mode
   (`values` is NULL) `table` holds parsed objects and only ids below
   `limit`, the id being defined, are visible.  In the forward mode
   `table` holds raw definition values, `values` the parsed objects and
   `state` a fixnum per id: 0 untouched, 1 visiting, 2 done. */
static Scheme_Object *lit_parse_def_value(Scheme_Object *val,
                                          Scheme_Object *table, Scheme_Object *values,
                                          Scheme_Object *state, intptr_t limit);

static Scheme_Object *lit_ref(Scheme_Object *id_obj, int expected,
                              Scheme_Object *table, Scheme_Object *values,
                              Scheme_Object *state, intptr_t limit)
{
  Scheme_Object *v, *raw;
  intptr_t id;

  if (!lit_id_p(id_obj) || (SCHEME_INT_VAL(id_obj) >= limit)) {
    scheme_raise_exn(MZEXN_FAIL, LIT_WHO "invalid reference id: %V", id_obj);
    return NULL;
  }
  id = SCHEME_INT_VAL(id_obj);

  if (!values) {
    v = SCHEME_VEC_ELS(table)[id];
    if (SCHEME_FALSEP(v)) {
      scheme_raise_exn(MZEXN_FAIL, LIT_WHO "reference id is not defined before use: %ld", id);
      return NULL;
    }
    lit_check_kind(id, v, expected);
    return v;
  }

  switch (SCHEME_INT_VAL(SCHEME_VEC_ELS(state)[id])) {
  case 2:
    v = SCHEME_VEC_ELS(values)[id];
    lit_check_kind(id, v, expected);
    return v;
  case 1:
    scheme_raise_exn(MZEXN_FAIL, LIT_WHO "cyclic reference id: %ld", id);
    return NULL;
  default:
    raw = SCHEME_VEC_ELS(table)[id];
    if (SAME_OBJ(raw, scheme_undefined)) {
      scheme_raise_exn(MZEXN_FAIL, LIT_WHO "definition id missing: %ld", id);
      return NULL;
    }
    {
      /* Parsing a definition on demand recurses in C once per
         reference in a chain, so the chain length must be bounded
         before the size checks that run on the way back. In a valid
         literal a chain is at most about 112 long: node levels and
         spine depths are each at most 54, since a level-L node
         measures at least 2^(L+1) and a pvector at most 2^54-1. */
      intptr_t depth_slot = SCHEME_VEC_SIZE(state) - 1;
      intptr_t depth = SCHEME_INT_VAL(SCHEME_VEC_ELS(state)[depth_slot]);
      if (depth >= LIT_MAX_REF_DEPTH) {
        scheme_raise_exn(MZEXN_FAIL, LIT_WHO "definition references nest too deeply at id: %ld", id);
        return NULL;
      }
      SCHEME_VEC_ELS(state)[depth_slot] = scheme_make_integer(depth + 1);
      SCHEME_VEC_ELS(state)[id] = scheme_make_integer(1);
      v = lit_parse_def_value(raw, table, values, state, limit);
      SCHEME_VEC_ELS(state)[depth_slot] = scheme_make_integer(depth);
    }
    SCHEME_VEC_ELS(values)[id] = v;
    SCHEME_VEC_ELS(state)[id] = scheme_make_integer(2);
    lit_check_kind(id, v, expected);
    return v;
  }
}

static Scheme_Object *lit_inner_ref(Scheme_Object *id_obj,
                                    Scheme_Object *table, Scheme_Object *values,
                                    Scheme_Object *state, intptr_t limit)
{
  if (lit_symbol_p(id_obj, "Empty"))
    return scheme_false;
  return lit_ref(id_obj, LIT_KIND_NODE | LIT_KIND_INNER, table, values, state, limit);
}

/* a vector of the items of a proper list `lst`, each resolved as a
   node when `as_nodes`, after a tag symbol in slot 0 when `tag` */
static Scheme_Object *lit_items_vector(const char *tag, Scheme_Object *lst, int as_nodes,
                                       Scheme_Object *table, Scheme_Object *values,
                                       Scheme_Object *state, intptr_t limit)
{
  Scheme_Object *vec, *item;
  int start = tag ? 1 : 0, i, count;

  count = scheme_proper_list_length(lst);
  vec = scheme_make_vector(count + start, scheme_false);
  if (tag) {
    item = scheme_intern_symbol(tag);
    SCHEME_VEC_ELS(vec)[0] = item;
  }
  for (i = 0; i < count; i++, lst = SCHEME_CDR(lst)) {
    if (as_nodes) {
      item = lit_ref(SCHEME_CAR(lst), LIT_KIND_NODE, table, values, state, limit);
    } else {
      item = SCHEME_CAR(lst);
    }
    SCHEME_VEC_ELS(vec)[start + i] = item;
  }
  return vec;
}

static Scheme_Object *lit_make_deep(const char *variant, Scheme_Object *size,
                                    Scheme_Object *left, Scheme_Object *inner, Scheme_Object *right,
                                    int level)
{
  Scheme_Object *prefix, *suffix;
  intptr_t expected;
  int plen, slen;

  plen = SCHEME_VEC_SIZE(left) - 1;
  slen = SCHEME_VEC_SIZE(right) - 1;
  if (level < 0) {
    expected = plen + ft_measure(inner) + slen;
  } else {
    expected = lit_nodes_measure(left, 1) + ft_measure(inner) + lit_nodes_measure(right, 1);
  }
  lit_check_size(variant, size, expected);
  check_pvector_measure("pvector-literal->pvector", expected);
  lit_check_inner(variant, inner, level);
  prefix = make_digit_from_vector(left, 1, plen);
  suffix = make_digit_from_vector(right, 1, slen);
  return make_deep_pvector(expected, prefix, inner, suffix, plen, slen);
}

static Scheme_Object *lit_parse_def_value(Scheme_Object *val,
                                          Scheme_Object *table, Scheme_Object *values,
                                          Scheme_Object *state, intptr_t limit)
{
  Scheme_Object *variant, *args, *size, *vec, *left, *right, *inner, *result;
  int len, level, left_level, right_level;
  intptr_t measure;

  lit_check_proper_list("definition-value", val);
  if (!SCHEME_PAIRP(val)) {
    scheme_raise_exn(MZEXN_FAIL, LIT_WHO "empty definition value");
    return NULL;
  }
  variant = SCHEME_CAR(val);
  args = SCHEME_CDR(val);
  len = scheme_proper_list_length(args);

  if (lit_symbol_p(variant, "Single/val")) {
    if (len != 1) {
      scheme_raise_exn(MZEXN_FAIL, LIT_WHO "Single/val expects one element");
      return NULL;
    }
    return make_single_pvector(SCHEME_CAR(args));
  } else if (lit_symbol_p(variant, "Digit/val")) {
    if (len < 1) {
      scheme_raise_exn(MZEXN_FAIL, LIT_WHO "Digit/val expects a size");
      return NULL;
    }
    size = SCHEME_CAR(args);
    lit_check_digit_arity("Digit/val", len - 1);
    lit_check_size("Digit/val", size, len - 1);
    return lit_items_vector("Digit/val", SCHEME_CDR(args), 0, table, values, state, limit);
  } else if (lit_symbol_p(variant, "Node/val")) {
    if (len < 1) {
      scheme_raise_exn(MZEXN_FAIL, LIT_WHO "Node/val expects a size");
      return NULL;
    }
    size = SCHEME_CAR(args);
    lit_check_node_arity("Node/val", len - 1);
    lit_check_size("Node/val", size, len - 1);
    vec = lit_items_vector(NULL, SCHEME_CDR(args), 0, table, values, state, limit);
    if (len == 3)
      return make_node2(0, SCHEME_VEC_ELS(vec)[0], SCHEME_VEC_ELS(vec)[1]);
    else
      return make_node3(0, SCHEME_VEC_ELS(vec)[0], SCHEME_VEC_ELS(vec)[1], SCHEME_VEC_ELS(vec)[2]);
  } else if (lit_symbol_p(variant, "Single")) {
    if (len != 1) {
      scheme_raise_exn(MZEXN_FAIL, LIT_WHO "Single expects one node id");
      return NULL;
    }
    return lit_ref(SCHEME_CAR(args), LIT_KIND_NODE, table, values, state, limit);
  } else if (lit_symbol_p(variant, "One/val")) {
    scheme_raise_exn(MZEXN_FAIL, LIT_WHO "obsolete definition variant: One/val; use Single/val");
    return NULL;
  } else if (lit_symbol_p(variant, "One")) {
    scheme_raise_exn(MZEXN_FAIL, LIT_WHO "obsolete definition variant: One; use Single");
    return NULL;
  } else if (lit_symbol_p(variant, "Digit")) {
    if (len < 1) {
      scheme_raise_exn(MZEXN_FAIL, LIT_WHO "Digit expects a size");
      return NULL;
    }
    size = SCHEME_CAR(args);
    vec = lit_items_vector("Digit", SCHEME_CDR(args), 1, table, values, state, limit);
    lit_check_digit_arity("Digit", len - 1);
    measure = lit_nodes_measure(vec, 1);
    lit_check_size("Digit", size, measure);
    lit_items_level("Digit", vec, 1);
    return vec;
  } else if (lit_symbol_p(variant, "Node")) {
    if (len < 1) {
      scheme_raise_exn(MZEXN_FAIL, LIT_WHO "Node expects a size");
      return NULL;
    }
    size = SCHEME_CAR(args);
    vec = lit_items_vector(NULL, SCHEME_CDR(args), 1, table, values, state, limit);
    lit_check_node_arity("Node", len - 1);
    measure = lit_nodes_measure(vec, 0);
    lit_check_size("Node", size, measure);
    check_pvector_measure("pvector-literal->pvector", measure);
    level = lit_items_level("Node", vec, 0);
    if (len == 3)
      return make_node2(level + 1, SCHEME_VEC_ELS(vec)[0], SCHEME_VEC_ELS(vec)[1]);
    else
      return make_node3(level + 1, SCHEME_VEC_ELS(vec)[0], SCHEME_VEC_ELS(vec)[1], SCHEME_VEC_ELS(vec)[2]);
  } else if (lit_symbol_p(variant, "Deep/val")) {
    if (len != 4) {
      scheme_raise_exn(MZEXN_FAIL, LIT_WHO "Deep/val expects size, left digit id, right digit id, and inner id");
      return NULL;
    }
    size = SCHEME_CAR(args);
    left = lit_ref(SCHEME_CADR(args), LIT_KIND_DIGIT_VAL, table, values, state, limit);
    right = lit_ref(SCHEME_CADR(SCHEME_CDR(args)), LIT_KIND_DIGIT_VAL, table, values, state, limit);
    inner = lit_inner_ref(SCHEME_CADR(SCHEME_CDR(SCHEME_CDR(args))), table, values, state, limit);
    result = lit_make_deep("Deep/val", size, left, inner, right, -1);
    return result;
  } else if (lit_symbol_p(variant, "Deep")) {
    if (len != 4) {
      scheme_raise_exn(MZEXN_FAIL, LIT_WHO "Deep expects size, left digit id, right digit id, and inner id");
      return NULL;
    }
    size = SCHEME_CAR(args);
    left = lit_ref(SCHEME_CADR(args), LIT_KIND_DIGIT, table, values, state, limit);
    right = lit_ref(SCHEME_CADR(SCHEME_CDR(args)), LIT_KIND_DIGIT, table, values, state, limit);
    inner = lit_inner_ref(SCHEME_CADR(SCHEME_CDR(SCHEME_CDR(args))), table, values, state, limit);
    left_level = lit_items_level("Deep", left, 1);
    right_level = lit_items_level("Deep", right, 1);
    if (left_level != right_level) {
      scheme_raise_exn(MZEXN_FAIL, LIT_WHO "Deep holds nodes at different levels: %d and %d",
                       left_level, right_level);
      return NULL;
    }
    result = lit_make_deep("Deep", size, left, inner, right, left_level);
    return result;
  } else {
    scheme_raise_exn(MZEXN_FAIL, LIT_WHO "unknown definition variant: %V", variant);
    return NULL;
  }
}

/* a definition is (id value); returns the id, which is checked
   against `limit` when `limit` is not negative */
static intptr_t lit_check_def(Scheme_Object *def, intptr_t limit)
{
  Scheme_Object *id;

  lit_check_proper_list("definition", def);
  if (scheme_proper_list_length(def) != 2) {
    scheme_raise_exn(MZEXN_FAIL, LIT_WHO "definition must have an id and a value: %V", def);
    return 0;
  }
  id = SCHEME_CAR(def);
  if (!lit_id_p(id) || ((limit >= 0) && (SCHEME_INT_VAL(id) >= limit))) {
    scheme_raise_exn(MZEXN_FAIL, LIT_WHO "invalid definition id: %V", id);
    return 0;
  }
  return SCHEME_INT_VAL(id);
}

static Scheme_Object *lit_root(Scheme_Object *root,
                               Scheme_Object *table, Scheme_Object *values,
                               Scheme_Object *state, intptr_t limit)
{
  if (lit_symbol_p(root, "Empty"))
    return core_pvector_empty;
  return lit_ref(root, LIT_KIND_PVECTOR, table, values, state, limit);
}

/* defs in order: ids are dense and ascending, each definition refers
   only to earlier ids */
static Scheme_Object *lit_raw_to_pvector(Scheme_Object *root, Scheme_Object *defs)
{
  Scheme_Object *table, *v;
  intptr_t len, id, expected;

  lit_check_proper_list("definition-list", defs);
  len = scheme_proper_list_length(defs);
  table = scheme_make_vector(len, scheme_false);
  for (expected = 0; expected < len; expected++, defs = SCHEME_CDR(defs)) {
    id = lit_check_def(SCHEME_CAR(defs), -1);
    if (id != expected) {
      scheme_raise_exn(MZEXN_FAIL, LIT_WHO "definition id must be dense and ascending: expected %ld, got %ld",
                       expected, id);
      return NULL;
    }
    v = lit_parse_def_value(SCHEME_CADR(SCHEME_CAR(defs)), table, NULL, NULL, id);
    SCHEME_VEC_ELS(table)[id] = v;
  }
  return lit_root(root, table, NULL, NULL, len);
}

/* defs with #:allow-forward-refs: ids are dense and unique in any
   order; definitions are parsed on demand, and a cycle is an error */
static Scheme_Object *lit_forward_raw_to_pvector(Scheme_Object *root, Scheme_Object *defs)
{
  Scheme_Object *table, *values, *state, *zero;
  intptr_t len, id, i;

  lit_check_proper_list("definition-list", defs);
  len = scheme_proper_list_length(defs);
  /* the raw table holds definition values, which can be any datum,
     so a missing one is marked with the unreadable undefined value */
  table = scheme_make_vector(len, scheme_undefined);
  values = scheme_make_vector(len, scheme_false);
  zero = scheme_make_integer(0);
  /* one slot per id, plus a last slot that holds the nesting depth of
     on-demand parsing (see `lit_ref`) */
  state = scheme_make_vector(len + 1, zero);
  for (i = 0; i < len; i++, defs = SCHEME_CDR(defs)) {
    id = lit_check_def(SCHEME_CAR(defs), len);
    if (!SAME_OBJ(SCHEME_VEC_ELS(table)[id], scheme_undefined)) {
      scheme_raise_exn(MZEXN_FAIL, LIT_WHO "duplicate definition id: %ld", id);
      return NULL;
    }
    SCHEME_VEC_ELS(table)[id] = SCHEME_CADR(SCHEME_CAR(defs));
  }
  for (i = 0; i < len; i++) {
    if (SAME_OBJ(SCHEME_VEC_ELS(table)[i], scheme_undefined)) {
      scheme_raise_exn(MZEXN_FAIL, LIT_WHO "definition id missing: %ld", i);
      return NULL;
    }
  }
  return lit_root(root, table, values, state, len);
}

/* The literal form that a two-element `#pvector` body (e1 e2) reads
   as: `elements` for ((element ...) #f), `raw` for the structural
   forms (root ((id form) ...)), (root (#:allow-forward-refs ((id form)
   ...))) and (Empty ()), and `plain` for two elements; the reader
   classifies with this (as `core-pvector-literal-body-shape`) and the
   printer escapes the two non-plain shapes, so that write and read
   agree */
static int literal_defs_shape(Scheme_Object *defs)
{
  if (!SCHEME_PAIRP(defs) || (scheme_proper_list_length(defs) < 0))
    return 0;
  for (; SCHEME_PAIRP(defs); defs = SCHEME_CDR(defs)) {
    Scheme_Object *def = SCHEME_CAR(defs);
    if (!SCHEME_PAIRP(def)
        || !SCHEME_PAIRP(SCHEME_CDR(def))
        || !SCHEME_NULLP(SCHEME_CDR(SCHEME_CDR(def))))
      return 0;
  }
  return 1;
}

static int is_allow_forward_refs_keyword(Scheme_Object *v)
{
  return SAME_OBJ(v, scheme_intern_exact_keyword("allow-forward-refs", 18));
}

int scheme_pvector_literal_body_shape(Scheme_Object *e1, Scheme_Object *e2)
{
  if (SCHEME_FALSEP(e2) && (scheme_proper_list_length(e1) >= 0))
    return SCHEME_PVECTOR_LITERAL_ELEMENTS;
  if (literal_defs_shape(e2)
      || (SCHEME_NULLP(e2)
          && SAME_OBJ(e1, scheme_intern_symbol("Empty")))
      || (SCHEME_PAIRP(e2)
          && SCHEME_PAIRP(SCHEME_CDR(e2))
          && SCHEME_NULLP(SCHEME_CDR(SCHEME_CDR(e2)))
          && is_allow_forward_refs_keyword(SCHEME_CAR(e2))
          && literal_defs_shape(SCHEME_CAR(SCHEME_CDR(e2)))))
    return SCHEME_PVECTOR_LITERAL_RAW;
  return SCHEME_PVECTOR_LITERAL_PLAIN;
}

static Scheme_Object *
core_pvector_literal_body_shape_prim(int argc, Scheme_Object *argv[])
{
  switch (scheme_pvector_literal_body_shape(argv[0], argv[1])) {
  case SCHEME_PVECTOR_LITERAL_ELEMENTS:
    return scheme_intern_symbol("elements");
  case SCHEME_PVECTOR_LITERAL_RAW:
    return scheme_intern_symbol("raw");
  default:
    return scheme_intern_symbol("plain");
  }
}

static Scheme_Object *
core_pvector_literal_to_pvector_prim(int argc, Scheme_Object *argv[])
{
  Scheme_Object *datum = argv[0], *head, *tail, *option;

  lit_check_proper_list("literal", datum);
  if (scheme_proper_list_length(datum) != 2) {
    scheme_raise_exn(MZEXN_FAIL, LIT_WHO "literal must be ((element ...) #f) or (root-id definitions): %V",
                     datum);
    return NULL;
  }
  head = SCHEME_CAR(datum);
  tail = SCHEME_CADR(datum);
  if (SCHEME_FALSEP(tail)) {
    lit_check_proper_list("expanded element list", head);
    return pvector_from_list(head);
  }
  if (SCHEME_PAIRP(tail) && SCHEME_KEYWORDP(SCHEME_CAR(tail))) {
    option = scheme_intern_exact_keyword("allow-forward-refs", 18);
    if (SAME_OBJ(SCHEME_CAR(tail), option)) {
      lit_check_proper_list("forward-reference-option", tail);
      if (scheme_proper_list_length(tail) != 2) {
        scheme_raise_exn(MZEXN_FAIL, LIT_WHO "forward-reference option expects one definition list: %V",
                         tail);
        return NULL;
      }
      return lit_forward_raw_to_pvector(head, SCHEME_CADR(tail));
    }
  }
  return lit_raw_to_pvector(head, tail);
}

Scheme_Object *
scheme_list_to_pvector(Scheme_Object *list)
{
  return pvector_from_list(list);
}

Scheme_Object *
scheme_vector_to_pvector(Scheme_Object *vec)
{
  return pvector_from_vector(vec);
}

/* A shell is an empty-looking pvector that later takes over the
   content of another pvector, so that a pvector that reaches itself
   through its elements can be built: the shell is what the elements
   refer to. scheme_pvector_shell_sync() makes the shell the same
   pvector as `src` by copying the top-level record, which has the
   same size for every pvector. Used by `make-reader-graph` and by the
   place-message copier. */
Scheme_Object *
scheme_make_pvector_shell(void)
{
  Scheme_PVector *pv;

  pv = (Scheme_PVector *)scheme_malloc_tagged(sizeof(Scheme_PVector));
  pv->iso.so.type = scheme_pvector_type;
  pv->length = 0;
  pv->shape = SCHEME_PVECTOR_EMPTY;

  return (Scheme_Object *)pv;
}

void
scheme_pvector_shell_sync(Scheme_Object *shell, Scheme_Object *src)
{
  Scheme_PVector *d = (Scheme_PVector *)shell, *s = (Scheme_PVector *)src;

  d->length = s->length;
  d->shape = s->shape;
  d->prefix_len = s->prefix_len;
  d->suffix_len = s->suffix_len;
  d->reserved = s->reserved;
  d->a = s->a;
  d->b = s->b;
  d->c = s->c;
  d->d = s->d;
}

/* The public layer installs struct properties on the pvector
   representation; this runtime's pvector is not a struct, so only the
   custom writer is kept, for print.c, and the other properties, whose
   behavior the runtime provides directly, are accepted and ignored. */
static Scheme_Object *
core_pvector_install_struct_property_prim(int argc, Scheme_Object *argv[])
{
  Scheme_Struct_Property *prop;

  if (!SAME_TYPE(SCHEME_TYPE(argv[0]), scheme_struct_property_type)) {
    scheme_wrong_contract("pvector-install-struct-property!", "struct-type-property?",
                          0, argc, argv);
    return NULL;
  }
  prop = (Scheme_Struct_Property *)argv[0];
  if (!strcmp(SCHEME_SYM_VAL(prop->name), "custom-write")) {
    if (!SCHEME_PROCP(argv[1])) {
      scheme_wrong_contract("pvector-install-struct-property!", "procedure?",
                            1, argc, argv);
      return NULL;
    }
    if (!scheme_pvector_custom_writer)
      scheme_pvector_custom_writer = argv[1];
  }
  return scheme_void;
}

/* A reader-graph placeholder for a `#pvector` literal whose elements
   hold graph references: a table placeholder of the pvector kind,
   which `make-reader-graph` resolves to a pvector of the resolved
   elements (see resolve_references in "read.c"). */
static Scheme_Object *
make_pvector_placeholder_prim(int argc, Scheme_Object *argv[])
{
  Scheme_Object *ph;

  if (scheme_proper_list_length(argv[0]) < 0) {
    scheme_wrong_contract("make-pvector-placeholder", "list?", 0, argc, argv);
    return NULL;
  }

  ph = scheme_alloc_object();
  ph->type = scheme_table_placeholder_type;
  SCHEME_IPTR_VAL(ph) = argv[0];
  SCHEME_PINT_VAL(ph) = SCHEME_PVECTOR_PLACEHOLDER_KIND;

  return ph;
}

/* ------------------------------------------------------------ */
/* The `#%pvector-structure` table, through which `racket/fasl` takes a
   pvector apart and rebuilds it.  Item levels here count elements as
   level 0 and a node as its `level` field plus one, matching the
   level discipline of the tree: a Deep's middle holds items one level
   above its digits. */

static Scheme_Object *
checked_deep(const char *who, int argc, Scheme_Object **argv)
{
  if (!SCHEME_PVECTORP(argv[0]) || (SCHEME_PVECTOR_SHAPE(argv[0]) != SCHEME_PVECTOR_DEEP)) {
    scheme_wrong_contract(who, "(and/c pvector? (lambda (pv) (>= (pvector-length pv) 2)))",
                          0, argc, argv);
    return NULL;
  }
  return argv[0];
}

static Scheme_Object *
checked_node(const char *who, int pos, int argc, Scheme_Object **argv)
{
  if (!is_tree_node(argv[pos])) {
    scheme_wrong_contract(who, "pvector-node?", pos, argc, argv);
    return NULL;
  }
  return argv[pos];
}

XFORM_NONGCING static int
item_level(Scheme_Object *v)
{
  return is_tree_node(v) ? (SCHEME_PVECTOR_NODE_LEVEL(v) + 1) : 0;
}

/* the item level of a non-empty middle: a Single node's own item
   level, or the item level of a Deep's first prefix item; -1 when the
   middle is not a tree of nodes */
XFORM_NONGCING static int
middle_item_level(Scheme_Object *middle)
{
  Scheme_Object *first;

  if (is_tree_node(middle)) {
    return item_level(middle);
  } else if (ft_is_deep(middle) && (SCHEME_PVECTOR_PREFIX_LEN(middle) > 0)) {
    first = SCHEME_PVECTOR_DIGIT_ELS(SCHEME_PVECTOR_A(middle))[0];
    return is_tree_node(first) ? item_level(first) : -1;
  } else {
    return -1;
  }
}

static Scheme_Object *
struct_pvector_deep_middle(int argc, Scheme_Object *argv[])
{
  Scheme_Object *pv;

  pv = checked_deep("pvector-deep-middle", argc, argv);
  return SCHEME_PVECTOR_B(pv);
}

static Scheme_Object *
struct_pvector_deep_edge_length(int argc, Scheme_Object *argv[])
{
  Scheme_Object *pv;

  pv = checked_deep("pvector-deep-edge-length", argc, argv);
  return scheme_make_integer(SCHEME_TRUEP(argv[1])
                             ? SCHEME_PVECTOR_PREFIX_LEN(pv)
                             : SCHEME_PVECTOR_SUFFIX_LEN(pv));
}

static Scheme_Object *
struct_pvector_deep_edge_ref(int argc, Scheme_Object *argv[])
{
  Scheme_Object *pv, *digit;
  int count;

  pv = checked_deep("pvector-deep-edge-ref", argc, argv);
  digit = SCHEME_TRUEP(argv[1]) ? SCHEME_PVECTOR_A(pv) : SCHEME_PVECTOR_C(pv);
  count = SCHEME_PVECTOR_DIGIT_COUNT(digit);
  if (!SCHEME_INTP(argv[2]) || (SCHEME_INT_VAL(argv[2]) < 0) || (SCHEME_INT_VAL(argv[2]) >= count)) {
    scheme_wrong_contract("pvector-deep-edge-ref", "index within the edge digit", 2, argc, argv);
    return NULL;
  }
  return SCHEME_PVECTOR_DIGIT_ELS(digit)[SCHEME_INT_VAL(argv[2])];
}

static Scheme_Object *
struct_pvector_node_p(int argc, Scheme_Object *argv[])
{
  return is_tree_node(argv[0]) ? scheme_true : scheme_false;
}

/* a node's kind is its arity plus 4 for a leaf node, whose children
   are elements rather than nodes: 2, 3, 6, or 7 */
static Scheme_Object *
struct_pvector_node_kind(int argc, Scheme_Object *argv[])
{
  Scheme_Object *node;

  node = checked_node("pvector-node-kind", 0, argc, argv);
  return scheme_make_integer(SCHEME_PVECTOR_NODE_ARITY(node)
                             + ((SCHEME_PVECTOR_NODE_LEVEL(node) == 0) ? 4 : 0));
}

static Scheme_Object *
struct_pvector_node_children(int argc, Scheme_Object *argv[])
{
  Scheme_Object *node, *vals[3];

  node = checked_node("pvector-node-children", 0, argc, argv);
  vals[0] = SCHEME_PVECTOR_NODE_A(node);
  vals[1] = SCHEME_PVECTOR_NODE_B(node);
  vals[2] = SCHEME_PVECTOR_NODE_C(node);
  return scheme_values(SCHEME_PVECTOR_NODE_ARITY(node), vals);
}

static Scheme_Object *
struct_make_pvector_leaf_node(int argc, Scheme_Object *argv[])
{
  int i;

  /* Elements are told apart from nodes by type, so a node given as an
     element would be expanded by traversals that count it as one
     element. */
  for (i = 0; i < argc; i++) {
    if (is_tree_node(argv[i])) {
      scheme_contract_error("make-pvector-leaf-node",
                            "a pvector node cannot be an element",
                            "element", 1, argv[i],
                            NULL);
      return NULL;
    }
  }

  if (argc == 2) {
    return make_node2(0, argv[0], argv[1]);
  } else {
    return make_node3(0, argv[0], argv[1], argv[2]);
  }
}

static Scheme_Object *
struct_make_pvector_link_node(int argc, Scheme_Object *argv[])
{
  int i, level;
  intptr_t measure;

  for (i = 0; i < argc; i++) {
    checked_node("make-pvector-link-node", i, argc, argv);
  }
  level = SCHEME_PVECTOR_NODE_LEVEL(argv[0]);
  for (i = 1; i < argc; i++) {
    if (SCHEME_PVECTOR_NODE_LEVEL(argv[i]) != level) {
      scheme_contract_error("make-pvector-link-node",
                            "child nodes must be at one level",
                            "children", 1, scheme_build_list(argc, argv),
                            NULL);
      return NULL;
    }
  }
  measure = 0;
  for (i = 0; i < argc; i++) {
    measure += SCHEME_PVECTOR_NODE_MEASURE(argv[i]);
  }
  check_pvector_measure("make-pvector-link-node", measure);
  if (argc == 2) {
    return make_node2(level + 1, argv[0], argv[1]);
  } else {
    return make_node3(level + 1, argv[0], argv[1], argv[2]);
  }
}

/* the common item level of a digit vector of one to four items */
static int
checked_edge_vector(const char *who, int pos, int argc, Scheme_Object **argv)
{
  Scheme_Object *vec = argv[pos];
  intptr_t len, i;
  int level;

  if (!SCHEME_VECTORP(vec) || (SCHEME_VEC_SIZE(vec) < 1) || (SCHEME_VEC_SIZE(vec) > 4)) {
    scheme_wrong_contract(who, "(and/c vector? (lambda (v) (<= 1 (vector-length v) 4)))",
                          pos, argc, argv);
    return 0;
  }
  len = SCHEME_VEC_SIZE(vec);
  level = item_level(SCHEME_VEC_ELS(vec)[0]);
  for (i = 1; i < len; i++) {
    if (item_level(SCHEME_VEC_ELS(vec)[i]) != level) {
      scheme_contract_error(who, "digit items must be at one level",
                            "digit", 1, vec,
                            NULL);
      return 0;
    }
  }
  return level;
}

static Scheme_Object *
struct_make_pvector_deep(int argc, Scheme_Object *argv[])
{
  Scheme_Object *prefix, *middle, *suffix, *item;
  intptr_t len, i;
  int level, middle_level, plen, slen;

  level = checked_edge_vector("make-pvector-deep", 0, argc, argv);
  if (level != checked_edge_vector("make-pvector-deep", 2, argc, argv)) {
    scheme_contract_error("make-pvector-deep", "edge digits must hold items at one level",
                          "prefix", 1, argv[0],
                          "suffix", 1, argv[2],
                          NULL);
    return NULL;
  }
  middle = argv[1];
  if (!SCHEME_FALSEP(middle)) {
    middle_level = middle_item_level(middle);
    if (middle_level != level + 1) {
      scheme_contract_error("make-pvector-deep",
                            "middle must be #f or a tree of nodes one level above the digits",
                            "middle", 1, middle,
                            NULL);
      return NULL;
    }
  }

  plen = (int)SCHEME_VEC_SIZE(argv[0]);
  slen = (int)SCHEME_VEC_SIZE(argv[2]);
  len = ft_measure(middle);
  for (i = 0; i < plen; i++) {
    item = SCHEME_VEC_ELS(argv[0])[i];
    len += item_measure(item);
  }
  for (i = 0; i < slen; i++) {
    item = SCHEME_VEC_ELS(argv[2])[i];
    len += item_measure(item);
  }
  check_pvector_measure("make-pvector-deep", len);
  prefix = make_digit_from_vector(argv[0], 0, plen);
  suffix = make_digit_from_vector(argv[2], 0, slen);
  return make_deep_pvector(len, prefix, middle, suffix, plen, slen);
}

static void
add_structure_entry(Scheme_Startup_Env *env, const char *name, Scheme_Object *proc)
{
  scheme_hash_set(env->current_table, scheme_intern_symbol(name), proc);
}

static Scheme_Object *
pvector_view_left_checked(const char *who, Scheme_Object *pv)
{
  pv = checked_pvector_value(who, pv);
  if (SCHEME_PVECTOR_LENGTH(pv) == 0) {
    scheme_signal_error("%s: empty pvector", who);
    return NULL;
  }

  return pvector_view_left_unsafe(pv);
}

static Scheme_Object *
pvector_view_right_checked(const char *who, Scheme_Object *pv)
{
  pv = checked_pvector_value(who, pv);
  if (SCHEME_PVECTOR_LENGTH(pv) == 0) {
    scheme_signal_error("%s: empty pvector", who);
    return NULL;
  }

  return pvector_view_right_unsafe(pv);
}

static Scheme_Object *
core_pvector_view_left(int argc, Scheme_Object *argv[])
{
  return pvector_view_left_checked("pvector-first", argv[0]);
}

static Scheme_Object *
core_pvector_view_right(int argc, Scheme_Object *argv[])
{
  return pvector_view_right_checked("pvector-last", argv[0]);
}

void
scheme_init_pvector(Scheme_Startup_Env *env)
{
  Scheme_PVector *empty;
  Scheme_Object *p;

  REGISTER_SO(core_pvector_empty);

  if (!core_pvector_empty) {
    empty = (Scheme_PVector *)scheme_malloc_eternal_tagged(sizeof(Scheme_PVector));
    empty->iso.so.type = scheme_pvector_type;
    empty->length = 0;
    empty->shape = SCHEME_PVECTOR_EMPTY;
    empty->prefix_len = 0;
    empty->suffix_len = 0;
    empty->reserved = 0;
    empty->a = NULL;
    empty->b = NULL;
    empty->c = NULL;
    empty->d = NULL;
    core_pvector_empty = (Scheme_Object *)empty;
    scheme_pvector_empty = core_pvector_empty;
  } else {
    scheme_pvector_empty = core_pvector_empty;
  }

  scheme_set_type_equality(scheme_pvector_type,
                           pvector_equal,
                           pvector_hash1,
                           pvector_hash2);

  p = scheme_make_folding_prim(core_pvector_p, "core-pvector?", 1, 1, 1);
  SCHEME_PRIM_PROC_FLAGS(p) |= scheme_intern_prim_opt_flags(SCHEME_PRIM_IS_OMITABLE
                                                            | SCHEME_PRIM_PRODUCES_BOOL);
  scheme_addto_prim_instance("core-pvector?", p, env);

  p = scheme_make_immed_prim(core_pvector_empty_prim, "core-pvector-empty", 0, 0);
  SCHEME_PRIM_PROC_FLAGS(p) |= scheme_intern_prim_opt_flags(SCHEME_PRIM_IS_OMITABLE);
  scheme_addto_prim_instance("core-pvector-empty", p, env);

  p = scheme_make_folding_prim(core_pvector_empty_p, "core-pvector-empty?", 1, 1, 1);
  SCHEME_PRIM_PROC_FLAGS(p) |= scheme_intern_prim_opt_flags(SCHEME_PRIM_IS_OMITABLE
                                                            | SCHEME_PRIM_PRODUCES_BOOL);
  scheme_addto_prim_instance("core-pvector-empty?", p, env);

  p = scheme_make_folding_prim(core_pvector_length_prim, "core-pvector-length", 1, 1, 1);
  SCHEME_PRIM_PROC_FLAGS(p) |= scheme_intern_prim_opt_flags(SCHEME_PRIM_PRODUCES_FIXNUM);
  scheme_addto_prim_instance("core-pvector-length", p, env);

  scheme_addto_prim_instance("core-pvector-shape-stats",
                             scheme_make_immed_prim(core_pvector_shape_stats,
                                                    "core-pvector-shape-stats",
                                                    1, 1),
                             env);
  scheme_addto_prim_instance("core-vector->pvector",
                             scheme_make_immed_prim(core_vector_to_pvector,
                                                    "core-vector->pvector",
                                                    1, 1),
                             env);
  /* Operations that skip argument checks, take ownership of their
     argument, or change shared record types are protected: they are
     in '#%unsafe. Registering them in place keeps the builtin
     reference numbers of every primitive unchanged. */
  scheme_switch_prim_instance(env, "#%unsafe");
  scheme_addto_prim_instance("core-immutable-vector->pvector",
                             scheme_make_immed_prim(core_immutable_vector_to_pvector,
                                                    "core-immutable-vector->pvector",
                                                    1, 1),
                             env);
  scheme_addto_prim_instance("core-fresh-vector->pvector",
                             scheme_make_immed_prim(core_fresh_vector_to_pvector,
                                                    "core-fresh-vector->pvector",
                                                    1, 1),
                             env);
  scheme_restore_prim_instance(env);
  scheme_addto_prim_instance("core-list->pvector",
                             scheme_make_immed_prim(core_list_to_pvector,
                                                    "core-list->pvector",
                                                    1, 1),
                             env);
  p = scheme_make_immed_prim(core_make_single_pvector,
                             "core-make-single-pvector",
                             1, 1);
  SCHEME_PRIM_PROC_FLAGS(p) |= scheme_intern_prim_opt_flags(SCHEME_PRIM_IS_OMITABLE_ALLOCATION);
  scheme_addto_prim_instance("core-make-single-pvector", p, env);

  p = scheme_make_immed_prim(core_make_deep2_pvector,
                             "core-make-deep2-pvector",
                             2, 2);
  SCHEME_PRIM_PROC_FLAGS(p) |= scheme_intern_prim_opt_flags(SCHEME_PRIM_IS_OMITABLE_ALLOCATION);
  scheme_addto_prim_instance("core-make-deep2-pvector", p, env);

  p = scheme_make_immed_prim(core_make_deep3_pvector,
                             "core-make-deep3-pvector",
                             3, 3);
  SCHEME_PRIM_PROC_FLAGS(p) |= scheme_intern_prim_opt_flags(SCHEME_PRIM_IS_OMITABLE_ALLOCATION);
  scheme_addto_prim_instance("core-make-deep3-pvector", p, env);

  p = scheme_make_immed_prim(core_make_deep4_pvector,
                             "core-make-deep4-pvector",
                             4, 4);
  SCHEME_PRIM_PROC_FLAGS(p) |= scheme_intern_prim_opt_flags(SCHEME_PRIM_IS_OMITABLE_ALLOCATION);
  scheme_addto_prim_instance("core-make-deep4-pvector", p, env);
  scheme_addto_prim_instance("core-make-pvector",
                             scheme_make_immed_prim(core_make_pvector,
                                                    "core-make-pvector",
                                                    2, 2),
                             env);
  scheme_addto_prim_instance("core-pvector->vector",
                             scheme_make_immed_prim(core_pvector_to_vector,
                                                    "core-pvector->vector",
                                                    1, 1),
                             env);
  scheme_addto_prim_instance("core-pvector->list",
                             scheme_make_immed_prim(core_pvector_to_list,
                                                    "core-pvector->list",
                                                    1, 1),
                             env);
  p = scheme_make_noncm_prim(core_pvector_ref_prim,
                             "core-pvector-ref",
                             2, 2);
  scheme_addto_prim_instance("core-pvector-ref", p, env);
  scheme_switch_prim_instance(env, "#%unsafe");
  p = scheme_make_immed_prim(core_unsafe_pvector_length_prim,
                             "core-unsafe-pvector-length",
                             1, 1);
  SCHEME_PRIM_PROC_FLAGS(p) |= scheme_intern_prim_opt_flags(SCHEME_PRIM_IS_UNSAFE_FUNCTIONAL
                                                            | SCHEME_PRIM_PRODUCES_FIXNUM);
  scheme_addto_prim_instance("core-unsafe-pvector-length", p, env);

  p = scheme_make_immed_prim(core_unsafe_pvector_ref_prim,
                             "core-unsafe-pvector-ref",
                             2, 2);
  SCHEME_PRIM_PROC_FLAGS(p) |= scheme_intern_prim_opt_flags(SCHEME_PRIM_IS_UNSAFE_FUNCTIONAL);
  scheme_addto_prim_instance("core-unsafe-pvector-ref", p, env);

  p = scheme_make_immed_prim(core_unsafe_pvector_view_left_prim,
                             "core-unsafe-pvector-view-left",
                             1, 1);
  SCHEME_PRIM_PROC_FLAGS(p) |= scheme_intern_prim_opt_flags(SCHEME_PRIM_IS_UNSAFE_FUNCTIONAL);
  scheme_addto_prim_instance("core-unsafe-pvector-view-left", p, env);

  p = scheme_make_immed_prim(core_unsafe_pvector_view_right_prim,
                             "core-unsafe-pvector-view-right",
                             1, 1);
  SCHEME_PRIM_PROC_FLAGS(p) |= scheme_intern_prim_opt_flags(SCHEME_PRIM_IS_UNSAFE_FUNCTIONAL);
  scheme_addto_prim_instance("core-unsafe-pvector-view-right", p, env);

  p = scheme_make_immed_prim(core_unsafe_pvector_view_left_prim,
                             "core-unsafe-pvector-first",
                             1, 1);
  SCHEME_PRIM_PROC_FLAGS(p) |= scheme_intern_prim_opt_flags(SCHEME_PRIM_IS_UNSAFE_FUNCTIONAL);
  scheme_addto_prim_instance("core-unsafe-pvector-first", p, env);

  p = scheme_make_immed_prim(core_unsafe_pvector_view_right_prim,
                             "core-unsafe-pvector-last",
                             1, 1);
  SCHEME_PRIM_PROC_FLAGS(p) |= scheme_intern_prim_opt_flags(SCHEME_PRIM_IS_UNSAFE_FUNCTIONAL);
  scheme_addto_prim_instance("core-unsafe-pvector-last", p, env);
  scheme_restore_prim_instance(env);

  scheme_addto_prim_instance("core-pvector-set",
                             scheme_make_noncm_prim(core_pvector_set_prim,
                                                    "core-pvector-set",
                                                    3, 3),
                             env);
  p = scheme_make_noncm_prim(core_pvector_cons_left_prim,
                             "core-pvector-cons-left",
                             2, 2);
  scheme_addto_prim_instance("core-pvector-cons-left", p, env);

  p = scheme_make_noncm_prim(core_pvector_cons_right_prim,
                             "core-pvector-cons-right",
                             2, 2);
  scheme_addto_prim_instance("core-pvector-cons-right", p, env);
  scheme_addto_prim_instance("core-pvector-pop-left",
                             /* returns 2 values, so not a noncm primitive,
                                which the optimizer and the JIT treat as single-valued */
                             scheme_make_prim_w_arity2(core_pvector_pop_left_prim,
                                                       "core-pvector-pop-left",
                                                       1, 1, 2, 2),
                             env);
  scheme_addto_prim_instance("core-pvector-pop-right",
                             /* returns 2 values, so not a noncm primitive,
                                which the optimizer and the JIT treat as single-valued */
                             scheme_make_prim_w_arity2(core_pvector_pop_right_prim,
                                                       "core-pvector-pop-right",
                                                       1, 1, 2, 2),
                             env);
  scheme_addto_prim_instance("core-pvector-append",
                             scheme_make_noncm_prim(core_pvector_append_prim,
                                                    "core-pvector-append",
                                                    2, 2),
                             env);
  scheme_addto_prim_instance("core-pvector-map",
                             scheme_make_noncm_prim(core_pvector_map_prim,
                                                    "core-pvector-map",
                                                    2, 2),
                             env);
  scheme_addto_prim_instance("core-pvector-for-each",
                             scheme_make_noncm_prim(core_pvector_for_each_prim,
                                                    "core-pvector-for-each",
                                                    2, 2),
                             env);
  scheme_addto_prim_instance("core-pvector-split-at",
                             /* returns 2 values, so not a noncm primitive,
                                which the optimizer and the JIT treat as single-valued */
                             scheme_make_prim_w_arity2(core_pvector_split_at_prim,
                                                       "core-pvector-split-at",
                                                       2, 2, 2, 2),
                             env);
  scheme_addto_prim_instance("core-pvector-split-at-right",
                             /* returns 2 values, so not a noncm primitive,
                                which the optimizer and the JIT treat as single-valued */
                             scheme_make_prim_w_arity2(core_pvector_split_at_right_prim,
                                                       "core-pvector-split-at-right",
                                                       2, 2, 2, 2),
                             env);
  scheme_addto_prim_instance("core-pvector-split",
                             /* returns 3 values, so not a noncm primitive,
                                which the optimizer and the JIT treat as single-valued */
                             scheme_make_prim_w_arity2(core_pvector_split_prim,
                                                       "core-pvector-split",
                                                       2, 2, 3, 3),
                             env);
  scheme_addto_prim_instance("core-pvector-insert",
                             scheme_make_noncm_prim(core_pvector_insert_prim,
                                                    "core-pvector-insert",
                                                    3, 3),
                             env);
  scheme_addto_prim_instance("core-pvector-delete",
                             /* returns 2 values, so not a noncm primitive,
                                which the optimizer and the JIT treat as single-valued */
                             scheme_make_prim_w_arity2(core_pvector_delete_prim,
                                                       "core-pvector-delete",
                                                       2, 2, 2, 2),
                             env);
  scheme_addto_prim_instance("core-pvector-take",
                             scheme_make_noncm_prim(core_pvector_take_prim,
                                                    "core-pvector-take",
                                                    2, 2),
                             env);
  scheme_addto_prim_instance("core-pvector-drop",
                             scheme_make_noncm_prim(core_pvector_drop_prim,
                                                    "core-pvector-drop",
                                                    2, 2),
                             env);
  scheme_addto_prim_instance("core-pvector-take-right",
                             scheme_make_noncm_prim(core_pvector_take_right_prim,
                                                    "core-pvector-take-right",
                                                    2, 2),
                             env);
  scheme_addto_prim_instance("core-pvector-drop-right",
                             scheme_make_noncm_prim(core_pvector_drop_right_prim,
                                                    "core-pvector-drop-right",
                                                    2, 2),
                             env);
  scheme_addto_prim_instance("core-pvector-copy",
                             scheme_make_noncm_prim(core_pvector_copy_prim,
                                                    "core-pvector-copy",
                                                    3, 3),
                             env);
  p = scheme_make_immed_prim(core_pvector_view_left,
                             "core-pvector-view-left",
                             1, 1);
  scheme_addto_prim_instance("core-pvector-view-left", p, env);

  p = scheme_make_immed_prim(core_pvector_view_right,
                             "core-pvector-view-right",
                             1, 1);
  scheme_addto_prim_instance("core-pvector-view-right", p, env);
}

void
scheme_init_pvector_late(Scheme_Startup_Env *env)
{
  /* Append new kernel primitives after existing primitives so compiled
     startup indices for older names stay stable. */
  scheme_addto_prim_instance("core-pvector-cursor-start",
                             scheme_make_immed_prim(core_pvector_cursor_start_prim,
                                                    "core-pvector-cursor-start",
                                                    2, 2),
                             env);

  scheme_addto_prim_instance("core-pvector-cursor-next",
                             scheme_make_immed_prim(core_pvector_cursor_next_prim,
                                                    "core-pvector-cursor-next",
                                                    1, 1),
                             env);
  scheme_addto_prim_instance("core-pvector-cursor-value",
                             scheme_make_immed_prim(core_pvector_cursor_value_prim,
                                                    "core-pvector-cursor-value",
                                                    1, 1),
                             env);
  scheme_addto_prim_instance("core-pvector-cursor-value+next",
                             scheme_make_prim_w_arity2(core_pvector_cursor_value_next_prim,
                                                       "core-pvector-cursor-value+next",
                                                       1, 1, 2, 2),
                             env);
  scheme_addto_prim_instance("core-pvector-fold-left",
                             scheme_make_noncm_prim(core_pvector_fold_left_prim,
                                                    "core-pvector-fold-left",
                                                    3, 3),
                             env);
  scheme_switch_prim_instance(env, "#%unsafe");
  scheme_addto_prim_instance("core-unsafe-pvector-fold-left",
                             scheme_make_noncm_prim(core_unsafe_pvector_fold_left_prim,
                                                    "core-unsafe-pvector-fold-left",
                                                    3, 3),
                             env);
  scheme_addto_prim_instance("core-unsafe-pvector-for-each",
                             scheme_make_noncm_prim(core_unsafe_pvector_for_each_prim,
                                                    "core-unsafe-pvector-for-each",
                                                    2, 2),
                             env);
  scheme_restore_prim_instance(env);
  scheme_addto_prim_instance("core-pvector-reverse",
                             scheme_make_immed_prim(core_pvector_reverse_prim,
                                                    "core-pvector-reverse",
                                                    1, 1),
                             env);
  scheme_addto_prim_instance("core-pvector-literal->pvector",
                             scheme_make_immed_prim(core_pvector_literal_to_pvector_prim,
                                                    "core-pvector-literal->pvector",
                                                    1, 1),
                             env);
  scheme_addto_prim_instance("core-pvector-literal-body-shape",
                             scheme_make_immed_prim(core_pvector_literal_body_shape_prim,
                                                    "core-pvector-literal-body-shape",
                                                    2, 2),
                             env);
  scheme_switch_prim_instance(env, "#%unsafe");
  scheme_addto_prim_instance("core-pvector-install-struct-property!",
                             scheme_make_immed_prim(core_pvector_install_struct_property_prim,
                                                    "core-pvector-install-struct-property!",
                                                    2, 2),
                             env);
  scheme_restore_prim_instance(env);
  scheme_addto_prim_instance("make-pvector-placeholder",
                             scheme_make_immed_prim(make_pvector_placeholder_prim,
                                                    "make-pvector-placeholder",
                                                    1, 1),
                             env);

  /* The structure table is an unsafe interface, like '#%unsafe:
     `primitive-table` is protected, and a node it returns must not be
     used as an element of another pvector (`make-pvector-leaf-node`
     rejects one, but other uses are not checked).

     The structure table is a primitive instance of its own.  Its
     entries are added to the instance table directly rather than as
     named primitives: the startup linklet defines variables with these
     names (in `racket/fasl`), and a named primitive would make them
     undefinable. */
  scheme_switch_prim_instance(env, "#%pvector-structure");
  add_structure_entry(env, "pvector-deep-middle",
                      scheme_make_immed_prim(struct_pvector_deep_middle,
                                             "pvector-deep-middle", 1, 1));
  add_structure_entry(env, "pvector-deep-edge-length",
                      scheme_make_immed_prim(struct_pvector_deep_edge_length,
                                             "pvector-deep-edge-length", 2, 2));
  add_structure_entry(env, "pvector-deep-edge-ref",
                      scheme_make_immed_prim(struct_pvector_deep_edge_ref,
                                             "pvector-deep-edge-ref", 3, 3));
  add_structure_entry(env, "pvector-node?",
                      scheme_make_immed_prim(struct_pvector_node_p,
                                             "pvector-node?", 1, 1));
  add_structure_entry(env, "pvector-node-kind",
                      scheme_make_immed_prim(struct_pvector_node_kind,
                                             "pvector-node-kind", 1, 1));
  add_structure_entry(env, "pvector-node-children",
                      scheme_make_prim_w_arity2(struct_pvector_node_children,
                                                "pvector-node-children", 1, 1, 2, 3));
  add_structure_entry(env, "make-pvector-leaf-node",
                      scheme_make_immed_prim(struct_make_pvector_leaf_node,
                                             "make-pvector-leaf-node", 2, 3));
  add_structure_entry(env, "make-pvector-link-node",
                      scheme_make_immed_prim(struct_make_pvector_link_node,
                                             "make-pvector-link-node", 2, 3));
  add_structure_entry(env, "make-pvector-deep",
                      scheme_make_immed_prim(struct_make_pvector_deep,
                                             "make-pvector-deep", 3, 3));
  scheme_restore_prim_instance(env);
}
