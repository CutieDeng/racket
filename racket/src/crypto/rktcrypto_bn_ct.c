/* Fixed-width modular arithmetic for secret operands: RSA private operations,
   Diffie-Hellman, DSA signing and RSA key generation. From scratch.

   rktcrypto_bn.c normalizes its numbers, skips zero windows and branches in the
   final subtraction, so it is for public values only. Here a number is an array
   of exactly k limbs, where k is the width of the modulus; the widths, the bit
   length of the modulus and the scanned length of an exponent are public, and
   nothing else decides a branch, a loop count or an address:

     - Montgomery multiplication and squaring end with a subtraction that is
       always computed and then selected by a mask;
     - exponentiation uses a fixed window, multiplies for a zero window too, and
       reads the whole table for every selection;
     - reduction modulo a secret modulus goes through Montgomery multiplication,
       not through a division.

   The one exception is bnc_inverse_vartime, which a caller may only give values
   that tell nothing about a secret (see bnc_blind_new). */

#include "rktcrypto_private.h"
#include "rktcrypto_bn.h"

#if defined(__aarch64__)
extern void bn_mul_mont_op16(uint64_t *r, const uint64_t *a, const uint64_t *b, const uint64_t *m, uint64_t n0);
extern void bn_mul_mont_fips32(uint64_t *r, const uint64_t *a, const uint64_t *b, const uint64_t *m, uint64_t n0);
extern void bn_sqr_mont_8w(uint64_t *r, const uint64_t *a, const uint64_t *n, const uint64_t *n0p, int num);
/* The squaring kernel takes a multiple of 8 limbs and a stack frame of 16 bytes for
   each of them; the bound keeps the frame below one page, which Windows requires of
   code that does not probe the stack. */
# define SQR_8W_MAX 128
#endif

typedef __int128 i128;

/* r = (t[k]:t) - m if that is not negative, else t; t < 2m */
static inline void final_sub(uint64_t *r, const uint64_t *t, uint64_t top, const uint64_t *m, int k)
{
  uint64_t d[BNC_LIMBS], keep;
  u128 br = 0;
  int i;
  for (i = 0; i < k; i++) {
    u128 s = (u128)t[i] - m[i] - br;
    d[i] = (uint64_t)s;
    br = (s >> 64) & 1;
  }
  keep = rktcrypto_ct_barrier(0 - ((uint64_t)br & (top ^ 1)));   /* all ones: t < m */
  for (i = 0; i < k; i++) r[i] = (t[i] & keep) | (d[i] & ~keep);
}

/* One pass for each limb of a, adding a[i]*b and the multiple of m that clears the
   lowest limb, with a carry for each. Accepts a < R and b < m. */
static inline __attribute__((always_inline))
void mul_words(uint64_t *r, const uint64_t *a, const uint64_t *b, const uint64_t *m, uint64_t n0, int k)
{
  uint64_t t[BNC_LIMBS + 1];
  int i, j;
  for (i = 0; i <= k; i++) t[i] = 0;
  for (i = 0; i < k; i++) {
    uint64_t ai = a[i], q, c1, c2;
    u128 s = (u128)ai * b[0] + t[0], u;
    q = (uint64_t)s * n0;
    c1 = (uint64_t)(s >> 64);
    u = (u128)q * m[0] + (uint64_t)s;
    c2 = (uint64_t)(u >> 64);
    for (j = 1; j < k; j++) {
      s = (u128)ai * b[j] + t[j] + c1;
      c1 = (uint64_t)(s >> 64);
      u = (u128)q * m[j] + (uint64_t)s + c2;
      t[j - 1] = (uint64_t)u;
      c2 = (uint64_t)(u >> 64);
    }
    s = (u128)t[k] + c1 + c2;
    t[k - 1] = (uint64_t)s;
    t[k] = (uint64_t)(s >> 64);
  }
  final_sub(r, t, t[k], m, k);
}

/* The square in 2k limbs (each product of two different limbs once, doubled), then the
   reduction row by row. */
static inline __attribute__((always_inline))
void sqr_words(uint64_t *r, const uint64_t *a, const uint64_t *m, uint64_t n0, int k)
{
  uint64_t z[2 * BNC_LIMBS], c, hi;
  u128 s;
  int i, j;
  for (i = 0; i < 2 * k; i++) z[i] = 0;
  for (i = 0; i < k - 1; i++) {
    uint64_t ai = a[i];
    c = 0;
    for (j = i + 1; j < k; j++) {
      s = (u128)ai * a[j] + z[i + j] + c;
      z[i + j] = (uint64_t)s;
      c = (uint64_t)(s >> 64);
    }
    z[i + k] = c;
  }
  c = 0; hi = 0;                          /* c: the carry of the sums, hi: the bit shifted out */
  for (i = 0; i < k; i++) {
    uint64_t z0 = z[2 * i], z1 = z[2 * i + 1];
    u128 q = (u128)a[i] * a[i];
    s = (u128)((z0 << 1) | hi) + (uint64_t)q + c;
    z[2 * i] = (uint64_t)s;
    s = (u128)((z1 << 1) | (z0 >> 63)) + (uint64_t)(q >> 64) + (uint64_t)(s >> 64);
    z[2 * i + 1] = (uint64_t)s;
    c = (uint64_t)(s >> 64);
    hi = z1 >> 63;
  }
  hi = 0;                                 /* the carry above z[i+k] */
  for (i = 0; i < k; i++) {
    uint64_t q = z[i] * n0;
    c = 0;
    for (j = 0; j < k; j++) {
      s = (u128)q * m[j] + z[i + j] + c;
      z[i + j] = (uint64_t)s;
      c = (uint64_t)(s >> 64);
    }
    s = (u128)z[i + k] + c + hi;
    z[i + k] = (uint64_t)s;
    hi = (uint64_t)(s >> 64);
  }
  final_sub(r, z + k, hi, m, k);
}

/* the widths of RSA-2048, 3072 and 4096 with their loop counts known to the compiler */
#define FIXED(K) \
static __attribute__((noinline)) void mul_words_##K(uint64_t *r, const uint64_t *a, const uint64_t *b, const uint64_t *m, uint64_t n0) \
{ mul_words(r, a, b, m, n0, K); } \
static __attribute__((noinline)) void sqr_words_##K(uint64_t *r, const uint64_t *a, const uint64_t *m, uint64_t n0) \
{ sqr_words(r, a, m, n0, K); }
#if !defined(__aarch64__)
FIXED(16)
FIXED(32)
#endif
FIXED(24)
static __attribute__((noinline)) void mul_words_any(uint64_t *r, const uint64_t *a, const uint64_t *b, const uint64_t *m, uint64_t n0, int k)
{ mul_words(r, a, b, m, n0, k); }
static __attribute__((noinline)) void sqr_words_any(uint64_t *r, const uint64_t *a, const uint64_t *m, uint64_t n0, int k)
{ sqr_words(r, a, m, n0, k); }

void bnc_mul(uint64_t *r, const uint64_t *a, const uint64_t *b, const bnc_mod *M)
{
  switch (M->k) {
#if defined(__aarch64__)
    case 16: bn_mul_mont_op16(r, a, b, M->m, M->n0); return;
    case 32: bn_mul_mont_fips32(r, a, b, M->m, M->n0); return;
#else
    case 16: mul_words_16(r, a, b, M->m, M->n0); return;
    case 32: mul_words_32(r, a, b, M->m, M->n0); return;
#endif
    case 24: mul_words_24(r, a, b, M->m, M->n0); return;
    default: mul_words_any(r, a, b, M->m, M->n0, M->k);
  }
}

void bnc_sqr(uint64_t *r, const uint64_t *a, const bnc_mod *M)
{
#if defined(__aarch64__)
  if (M->k % 8 == 0 && M->k <= SQR_8W_MAX) { bn_sqr_mont_8w(r, a, M->m, &M->n0, M->k); return; }
#endif
  switch (M->k) {
#if !defined(__aarch64__)
    case 16: sqr_words_16(r, a, M->m, M->n0); return;
    case 32: sqr_words_32(r, a, M->m, M->n0); return;
#endif
    case 24: sqr_words_24(r, a, M->m, M->n0); return;
    default: sqr_words_any(r, a, M->m, M->n0, M->k);
  }
}

/* r = a + b mod m; a, b < m */
void bnc_add(uint64_t *r, const uint64_t *a, const uint64_t *b, const bnc_mod *M)
{
  uint64_t t[BNC_LIMBS];
  u128 c = 0;
  int i;
  for (i = 0; i < M->k; i++) { c += (u128)a[i] + b[i]; t[i] = (uint64_t)c; c >>= 64; }
  final_sub(r, t, (uint64_t)c, M->m, M->k);
}

/* r = a - b mod m; a, b < m */
void bnc_sub(uint64_t *r, const uint64_t *a, const uint64_t *b, const bnc_mod *M)
{
  u128 br = 0, c = 0;
  uint64_t mask;
  int i;
  for (i = 0; i < M->k; i++) {
    u128 s = (u128)a[i] - b[i] - br;
    r[i] = (uint64_t)s;
    br = (s >> 64) & 1;
  }
  mask = rktcrypto_ct_barrier(0 - (uint64_t)br);
  for (i = 0; i < M->k; i++) { c += (u128)r[i] + (M->m[i] & mask); r[i] = (uint64_t)c; c >>= 64; }
}

/* out of Montgomery form */
void bnc_from_mont(uint64_t *r, const uint64_t *a, const bnc_mod *M)
{
  uint64_t one[BNC_LIMBS];
  int i;
  for (i = 0; i < M->k; i++) one[i] = 0;
  one[0] = 1;
  bnc_mul(r, a, one, M);
  bnc_mul(one, one, one, M);      /* writes over the result in the stack frame of the multiplication */
}

/* r = the Montgomery form of a mod m, for a of any width `an`: Horner's rule over
   groups of k limbs, X = X*R + group, where X*R is a multiplication by R^2 */
void bnc_reduce(uint64_t *r, const uint64_t *a, int an, const bnc_mod *M)
{
  uint64_t x[BNC_LIMBS], g[BNC_LIMBS];
  int k = M->k, i, at = (an + k - 1) / k * k;
  for (i = 0; i < k; i++) x[i] = 0;
  while (at > 0) {
    at -= k;
    for (i = 0; i < k; i++) g[i] = at + i < an ? a[at + i] : 0;
    bnc_mul(g, g, M->rr, M);
    bnc_mul(x, x, M->rr, M);
    bnc_add(x, x, g, M);
  }
  for (i = 0; i < k; i++) r[i] = x[i];
  rktcrypto_wipe(x, sizeof(uint64_t) * k);
  rktcrypto_wipe(g, sizeof(uint64_t) * k);
}

/* Prepares arithmetic modulo m. The bit length of m is public, its value is not.
   Returns 0 when m is even, below 3 or wider than BNC_LIMBS. */
int bnc_mod_init(bnc_mod *M, const BN *m)
{
  int bits = bn_bits(m), k = m->top, i;
  uint64_t y;
  if (bits < 2 || k > BNC_LIMBS || !(m->d[0] & 1)) return 0;
  M->k = k;
  for (i = 0; i < k; i++) M->m[i] = m->d[i];
  y = m->d[0];                            /* m0 * m0 = 1 mod 8: 3 bits, doubled by each step */
  for (i = 0; i < 5; i++) y *= 2 - m->d[0] * y;
  M->n0 = 0 - y;
  /* R mod m from 2^(bits-1) < m by doubling; k more doublings give the Montgomery form
     of 2^k, and six squarings raise that to the 64th power: the form of R, R^2 mod m */
  for (i = 0; i < k; i++) M->one[i] = 0;
  M->one[(bits - 1) / 64] = (uint64_t)1 << ((bits - 1) % 64);
  for (i = bits - 1; i < 64 * k; i++) bnc_add(M->one, M->one, M->one, M);
  for (i = 0; i < k; i++) M->rr[i] = M->one[i];
  for (i = 0; i < k; i++) bnc_add(M->rr, M->rr, M->rr, M);
  for (i = 0; i < 6; i++) bnc_sqr(M->rr, M->rr, M);
  return 1;
}

/* r = tbl[d], reading all n entries of k limbs */
static void select_entry(uint64_t *r, const uint64_t *tbl, int n, int k, uint64_t d)
{
  typedef uint64_t v2 __attribute__((vector_size(16), aligned(8), may_alias));
  v2 mask[1 << BNC_WINDOW_MAX];
  int i, j;
  for (i = 0; i < n; i++) {
    uint64_t x = (uint64_t)i ^ d, e = rktcrypto_ct_barrier(((x | (0 - x)) >> 63) - 1);
    mask[i][0] = e; mask[i][1] = e;
  }
  for (j = 0; j + 8 <= k; j += 8) {
    v2 a0 = {0, 0}, a1 = {0, 0}, a2 = {0, 0}, a3 = {0, 0};
    const uint64_t *t = tbl + j;
    for (i = 0; i < n; i++, t += k) {
      const v2 *p = (const v2 *)t;
      a0 |= p[0] & mask[i]; a1 |= p[1] & mask[i];
      a2 |= p[2] & mask[i]; a3 |= p[3] & mask[i];
    }
    ((v2 *)(r + j))[0] = a0; ((v2 *)(r + j))[1] = a1;
    ((v2 *)(r + j))[2] = a2; ((v2 *)(r + j))[3] = a3;
  }
  for (; j < k; j++) {
    uint64_t a = 0;
    for (i = 0; i < n; i++) a |= tbl[(size_t)i * k + j] & mask[i][0];
    r[j] = a;
  }
}

/* r = a^e in Montgomery form. The low `ebits` bits of e are scanned, whatever they are. */
void bnc_pow(uint64_t *r, const uint64_t *a, const uint64_t *e, int ebits, const bnc_mod *M)
{
  uint64_t tbl[BNC_TABLE_LIMBS], acc[BNC_LIMBS], pick[BNC_LIMBS];
  int k = M->k, w, n, i, j, at;
  w = ebits <= 32 ? 2 : ebits <= 256 ? 4 : BNC_WINDOW_MAX;
  while ((k << w) > BNC_TABLE_LIMBS) w--;
  n = 1 << w;
  for (i = 0; i < k; i++) { tbl[i] = M->one[i]; tbl[k + i] = a[i]; }
  for (i = 2; i < n; i++) {
    if (i & 1) bnc_mul(tbl + (size_t)i * k, tbl + (size_t)(i - 1) * k, tbl + k, M);
    else bnc_sqr(tbl + (size_t)i * k, tbl + (size_t)(i / 2) * k, M);
  }
  for (i = 0; i < k; i++) acc[i] = M->one[i];
  for (at = (ebits + w - 1) / w * w - w; at >= 0; at -= w) {
    int take = ebits - at < w ? ebits - at : w, sh = at % 64;
    uint64_t d = e[at / 64] >> sh;
    if (sh + take > 64) d |= e[at / 64 + 1] << (64 - sh);
    d &= ((uint64_t)1 << take) - 1;
    for (j = 0; j < w; j++) bnc_sqr(acc, acc, M);
    select_entry(pick, tbl, n, k, d);
    bnc_mul(acc, acc, pick, M);
  }
  for (i = 0; i < k; i++) r[i] = acc[i];
  rktcrypto_wipe(tbl, sizeof(uint64_t) * n * k);
  rktcrypto_wipe(acc, sizeof(uint64_t) * k);
  rktcrypto_wipe(pick, sizeof(uint64_t) * k);
  bnc_mul(pick, pick, pick, M);   /* these write over the last values in the stack frames of the kernels */
  bnc_sqr(pick, pick, M);
}

/* r = a^e in Montgomery form for a secret base and a public exponent */
void bnc_pow_public(uint64_t *r, const uint64_t *a, const BN *e, const bnc_mod *M)
{
  uint64_t acc[BNC_LIMBS];
  int i, j, k = M->k;
  for (j = 0; j < k; j++) acc[j] = M->one[j];
  for (i = bn_bits(e) - 1; i >= 0; i--) {
    if (i < bn_bits(e) - 1) bnc_sqr(acc, acc, M);
    if (bn_getbit(e, i)) bnc_mul(acc, acc, a, M);
  }
  for (j = 0; j < k; j++) r[j] = acc[j];
  rktcrypto_wipe(acc, sizeof(uint64_t) * k);
}

int bn_modexp_secret(BN *r, const BN *base, const BN *exp, int ebits, const BN *m)
{
  bnc_mod M;
  uint64_t a[BNC_LIMBS];
  int i;
  bn_zero(r);
  if (ebits < 1 || ebits > 64 * BN_LIMBS || !bnc_mod_init(&M, m)) return 0;
  bnc_reduce(a, base->d, base->top, &M);
  bnc_pow(a, a, exp->d, ebits, &M);
  bnc_from_mont(r->d, a, &M);
  for (i = M.k; i > 0 && r->d[i - 1] == 0; i--) ;
  r->top = i;
  RKTCRYPTO_WIPE(a);
  RKTCRYPTO_WIPE(M);
  return 1;
}

/* ---- inversion, in variable time ----

   Division steps from the low end (Bernstein and Yang): with f odd,
     (delta, f, g) -> (1-delta, g, (g-f)/2)           if delta > 0 and g is odd
                      (1+delta, f, (g + (g mod 2) f)/2) otherwise
   keeps gcd(f, g) and reaches g = 0. The steps depend on the low bits only, so 62 of
   them are done on one limb and collected in a matrix, which is then applied to the
   whole numbers f, g and, modulo m, to the cofactors d, e with d*a = f and e*a = g. */

#define STEPS 62
typedef struct { int64_t u, v, q, r; } step_matrix;

static int64_t run_steps(int64_t delta, uint64_t f, uint64_t g, step_matrix *t)
{
  int64_t u = 1, v = 0, q = 0, r = 1;
  int left = STEPS;
  while (left > 0) {
    if (!(g & 1)) {
      int z = g ? __builtin_ctzll(g) : 64;
      if (z > left) z = left;
      g >>= z; u = (int64_t)((uint64_t)u << z); v = (int64_t)((uint64_t)v << z);
      delta += z; left -= z;
    } else if (delta > 0) {
      uint64_t f0 = f; int64_t u0 = u, v0 = v;
      delta = 1 - delta;
      f = g; g = (g - f0) >> 1;           /* only the low `left` bits matter from here on */
      u = (int64_t)((uint64_t)q << 1); v = (int64_t)((uint64_t)r << 1);
      q -= u0; r -= v0;
      left--;
    } else {
      delta++;
      g = (g + f) >> 1;
      q += u; r += v;
      u = (int64_t)((uint64_t)u << 1); v = (int64_t)((uint64_t)v << 1);
      left--;
    }
  }
  t->u = u; t->v = v; t->q = q; t->r = r;
  return delta;
}

/* (a, b) = matrix * (a, b) / 2^62 for signed numbers of n limbs, of which the top one is
   signed; m is NULL when the division is exact, otherwise a multiple of m makes it so */
static void apply_matrix(uint64_t *a, uint64_t *b, int n, const step_matrix *t, const uint64_t *m, uint64_t n0)
{
  int64_t cm = 0, cn = 0;
  i128 x, y;
  uint64_t px, py;
  int i;
  if (m) {
    /* the multiples in [-2^61, 2^61) that clear the low 62 bits */
    cm = (int64_t)((((uint64_t)t->u * a[0] + (uint64_t)t->v * b[0]) * n0) << 2) >> 2;
    cn = (int64_t)((((uint64_t)t->q * a[0] + (uint64_t)t->r * b[0]) * n0) << 2) >> 2;
  }
#define LIMB(z, i) ((i) == n - 1 ? (i128)(int64_t)(z)[i] : (i128)(u128)(z)[i])
#define MLIMB(i) (m && (i) < n - 1 ? (i128)(u128)m[i] : (i128)0)
  x = t->u * LIMB(a, 0) + t->v * LIMB(b, 0) + cm * MLIMB(0);
  y = t->q * LIMB(a, 0) + t->r * LIMB(b, 0) + cn * MLIMB(0);
  px = (uint64_t)x; py = (uint64_t)y;
  x >>= 64; y >>= 64;
  for (i = 1; i < n; i++) {
    i128 ai = LIMB(a, i), bi = LIMB(b, i);
    x += t->u * ai + t->v * bi + cm * MLIMB(i);
    y += t->q * ai + t->r * bi + cn * MLIMB(i);
    a[i - 1] = (px >> 62) | ((uint64_t)x << 2); px = (uint64_t)x;
    b[i - 1] = (py >> 62) | ((uint64_t)y << 2); py = (uint64_t)y;
    x >>= 64; y >>= 64;
  }
  a[n - 1] = (px >> 62) | ((uint64_t)x << 2);
  b[n - 1] = (py >> 62) | ((uint64_t)y << 2);
#undef LIMB
#undef MLIMB
}

/* r = the Montgomery form of a^-1 mod m, for a < m. Returns 0 when a has no inverse.
   Time and memory access depend on a. */
int bnc_inverse_vartime(uint64_t *r, const uint64_t *a, const bnc_mod *M)
{
  uint64_t f[BNC_LIMBS + 1], g[BNC_LIMBS + 1], d[BNC_LIMBS + 1], e[BNC_LIMBS + 1];
  int k = M->k, n = k + 1, len = n, i, round, neg;
  int64_t delta = 1;
  uint64_t any;
  step_matrix t;
  u128 c;
  for (i = 0; i < k; i++) { f[i] = M->m[i]; g[i] = a[i]; d[i] = 0; e[i] = 0; }
  f[k] = g[k] = d[k] = e[k] = 0;
  e[0] = 1;
  /* (49*bits + 57)/17 steps are always enough */
  for (round = (49 * 64 * k + 57) / 17 / STEPS + 1; ; round--) {
    for (any = 0, i = 0; i < len; i++) any |= g[i];
    if (!any) break;
    if (round == 0) return 0;
    delta = run_steps(delta, f[0], g[0], &t);
    apply_matrix(f, g, len, &t, NULL, 0);
    /* |d| and |e| grow by at most m/2 in each round, fewer than 2^10 rounds: the
       spare limb holds that without a reduction */
    apply_matrix(d, e, n, &t, M->m, M->n0);
    while (len > 1 && f[len - 1] == 0 - (f[len - 2] >> 63) && g[len - 1] == 0 - (g[len - 2] >> 63)) len--;
  }
  /* f is 1 or -1 when a is invertible */
  neg = (int)(f[len - 1] >> 63);
  if (neg) { if (f[0] != ~(uint64_t)0) return 0; } else if (f[0] != 1) return 0;
  for (i = 1; i < len; i++) if (f[i] != 0 - (uint64_t)neg) return 0;
  /* d (negated when f is -1) + 2^10 m is positive and has k+1 limbs */
  c = (u128)(uint64_t)neg;
  for (i = 0; i < n; i++) {
    c += (u128)(neg ? ~d[i] : d[i]) + (i < k ? M->m[i] << 10 : 0) + (i > 0 ? M->m[i - 1] >> 54 : 0);
    d[i] = (uint64_t)c;
    c >>= 64;
  }
  bnc_reduce(r, d, n, M);
  return 1;
}

/* A random pair for blinding: f and fi = f^-1, both in Montgomery form. The inversion is
   given f*s for a second random s, so what its timing shows is a random number that is
   independent of f. Returns 0 when no random numbers can be had. */
int bnc_blind_new(uint64_t *f, uint64_t *fi, const bnc_mod *M)
{
  unsigned char buf[8 * (BNC_LIMBS + 2)];
  uint64_t w[BNC_LIMBS + 2], s[BNC_LIMBS], p[BNC_LIMBS];
  int k = M->k, tries, ok = 0;
  intptr_t nb = 8 * (k + 2);              /* 128 bits more than m: the bias of the reduction is negligible */
  for (tries = 0; tries < 8 && !ok; tries++) {
    if (!rktcrypto_random_bytes(buf, 0, nb)) break;
    memcpy(w, buf, (size_t)nb);
    bnc_reduce(f, w, k + 2, M);
    if (!rktcrypto_random_bytes(buf, 0, nb)) break;
    memcpy(w, buf, (size_t)nb);
    bnc_reduce(s, w, k + 2, M);
    bnc_mul(p, f, s, M);
    bnc_from_mont(p, p, M);
    if (!bnc_inverse_vartime(p, p, M)) continue;   /* shares a factor with m, or is 0 */
    bnc_mul(fi, p, s, M);
    ok = 1;
  }
  RKTCRYPTO_WIPE(buf);
  RKTCRYPTO_WIPE(w);
  RKTCRYPTO_WIPE(s);
  RKTCRYPTO_WIPE(p);
  return ok;
}
