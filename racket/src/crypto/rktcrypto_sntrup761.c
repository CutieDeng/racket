/* Streamlined NTRU Prime sntrup761 (NTRU Prime round 3 specification), the KEM of the SSH key exchange
   sntrup761x25519-sha512 (draft-ietf-sshm-ntruprime-ssh). Written from the specification; the byte formats, the
   hashes and the way random bytes are turned into polynomials follow it, so that keys, ciphertexts and secrets
   agree with other implementations of it (OpenSSH's), which the tests check.

   R = Z[x]/(x^p - x - 1), p = 761; Rq = R mod q, q = 4591, with coefficients kept in [-(q-1)/2, (q-1)/2];
   R3 = R mod 3, coefficients in {-1, 0, 1}. A "short" polynomial has exactly w = 286 nonzero coefficients.

   Everything that depends on a secret runs in time that does not depend on it: no branches or memory
   indexes on secrets. */

#include "rktcrypto.h"
#include <string.h>
#include <stdint.h>

#define P 761
#define Q 4591
#define W 286
#define Q12 ((Q - 1) / 2)

#define SMALL_BYTES ((P + 3) / 4)                        /* 191 */
#define RQ_BYTES 1158
#define ROUNDED_BYTES 1007
#define HASH_BYTES 32
#define PK_BYTES RQ_BYTES
#define SK_BYTES (2 * SMALL_BYTES + PK_BYTES + SMALL_BYTES + HASH_BYTES)   /* 1763 */
#define CT_BYTES (ROUNDED_BYTES + HASH_BYTES)            /* 1039 */
#define COIN_WORDS (P * 4)                               /* random bytes for one polynomial */

typedef int8_t small;
typedef int16_t Fq;

/* ================================ masks, without branches

   A mask is arithmetic on purpose, but the compiler can prove its value is 0 or -1 and then compile the code it
   guards as two paths with a branch between them: at -O3 clang did exactly that to decapsulation's weight check and
   to the substitution that implements implicit rejection, which turns a mask into the timing oracle the mask is
   there to deny. opaque() hides the value from that analysis -- the compiler must keep it in a register it knows
   nothing about -- so the mask stays data. The same device as the reference's crypto_int*_optblocker.

   It is applied at the two places where that happened, not inside the mask functions: a value that has been
   through it cannot be vectorized with the rest of a loop, and in the divsteps, whose masks the compiler cannot
   fold anyway, that costs key generation a factor of three. Whether any other mask has turned into a branch is a
   question about the object file, and was asked of both targets at -O3; README.md records what was checked. */

#if defined(__GNUC__) || defined(__clang__)
static inline int32_t opaque(int32_t x) { __asm__("" : "+r"(x)); return x; }
#else
/* a volatile read cannot be folded away, whatever the compiler knows the value to be; it stays in this file, so
   it adds no symbol to the library */
static volatile int32_t optblocker = 0;
static inline int32_t opaque(int32_t x) { return x ^ optblocker; }
#endif

/* -1 if x != 0, else 0 */
static inline int32_t nonzero_mask(int32_t x) {
  uint32_t u = (uint32_t)x;
  return -(int32_t)((u | (0u - u)) >> 31);
}
/* -1 if x < 0, else 0 */
static inline int32_t negative_mask(int32_t x) { return (int32_t)((uint32_t)x >> 31) * -1; }

/* ================================ arithmetic mod 3 and mod q */

/* x mod 3 in {-1, 0, 1}, for |x| < 2^15 */
static inline small F3_freeze(int32_t x) {
  int32_t r = x - 3 * ((x * 21846 + 32768) >> 16);
  r += 3 & negative_mask(r + 1);                         /* r < -1 */
  r -= 3 & negative_mask(1 - r);                         /* r > 1 */
  return (small)r;
}

/* x mod q in [-Q12, Q12], for |x| < 2^24. Two Barrett steps in 32 bits, so that loops of it vectorize. */
static inline Fq Fq_freeze(int32_t x) {
  int32_t r = x - Q * ((x * 114) >> 19);                 /* |r| < 2^16 */
  r -= Q * ((r * 29235 + (1 << 26)) >> 27);              /* off by at most one q */
  r += Q & negative_mask(r + Q12);                       /* r < -Q12 */
  r -= Q & negative_mask(Q12 - r);                       /* r > Q12 */
  return (Fq)r;
}

/* 1/a mod q, a nonzero: a^(q-2), the exponent public */
static Fq Fq_recip(Fq a) {
  int32_t result = 1, base = a;
  for (unsigned e = Q - 2; e; e >>= 1) {
    if (e & 1) result = Fq_freeze(result * base);
    base = Fq_freeze(base * base);
  }
  return (Fq)result;
}

/* ================================ polynomials */

/* The products below take four coefficients of g per pass over the accumulator, so that one load and one
   store of fg[i + j] serve four multiplications; the plain one-coefficient loop spends its time on that
   traffic rather than on the arithmetic. The sum is the same, in the same order per output coefficient. */
#define MULT_BODY(ACC, PROD)                                                            \
  int j = 0;                                                                            \
  for (; j + 3 < P; j += 4) {                                                           \
    ACC g0 = g[j], g1 = g[j + 1], g2 = g[j + 2], g3 = g[j + 3];                         \
    ACC *a = fg + j;                                                                    \
    a[0] += PROD(f[0] * g0);                                                            \
    a[1] += PROD(f[1] * g0 + f[0] * g1);                                                \
    a[2] += PROD(f[2] * g0 + f[1] * g1 + f[0] * g2);                                    \
    for (int i = 3; i < P; ++i)                                                         \
      a[i] += PROD(f[i] * g0 + f[i - 1] * g1 + f[i - 2] * g2 + f[i - 3] * g3);           \
    a[P] += PROD(f[P - 1] * g1 + f[P - 2] * g2 + f[P - 3] * g3);                        \
    a[P + 1] += PROD(f[P - 1] * g2 + f[P - 2] * g3);                                    \
    a[P + 2] += PROD(f[P - 1] * g3);                                                    \
  }                                                                                     \
  for (; j < P; ++j) {                                                                  \
    ACC gj = g[j];                                                                      \
    for (int i = 0; i < P; ++i) fg[i + j] += PROD(f[i] * gj);                           \
  }                                                                                     \
  /* x^p = x + 1 */                                                                     \
  for (int i = 2 * P - 2; i >= P; --i) { fg[i - P] += fg[i]; fg[i - P + 1] += fg[i]; }

#define AS_IS(x) (x)
#define AS_INT16(x) ((int16_t)(x))

/* h = f g in Rq, g small */
static void Rq_mult_small(Fq *h, const Fq *f, const small *g) {
  int32_t fg[2 * P - 1];
  memset(fg, 0, sizeof fg);
  MULT_BODY(int32_t, AS_IS)
  for (int i = 0; i < P; ++i) h[i] = Fq_freeze(fg[i]);
  /* the accumulator is a function of both factors, so it is as secret as they are */
  rktcrypto_secure_clear((unsigned char *)fg, 0, sizeof fg);
}

/* h = f g in R3 */
static void R3_mult(small *h, const small *f, const small *g) {
  int16_t fg[2 * P - 1];
  memset(fg, 0, sizeof fg);
  MULT_BODY(int16_t, AS_INT16)
  for (int i = 0; i < P; ++i) h[i] = F3_freeze(fg[i]);
  rktcrypto_secure_clear((unsigned char *)fg, 0, sizeof fg);
}

/* Inverses by the constant-time extended gcd of Bernstein and Yang ("safegcd", divsteps), on the
   polynomials reversed: f starts as x^p - x - 1, g as the input, and 2p - 1 steps leave f a constant and v the
   inverse up to that constant. delta ends at 0 exactly when the input is invertible. */

/* out = 1/in in R3: returns 0, or -1 when in is not invertible */
static int R3_recip(small *out, const small *in) {
  /* g drops its constant term each step and v gains a factor x. Rather than copy them, each is a window of
     P + 1 that slides through a buffer of 3P: the slot that enters the window was never written, hence zero. */
  small f[P + 1], r[P + 1], gbuf[3 * P], vbuf[3 * P];
  small *g = gbuf, *v = vbuf + (2 * P - 1);
  int32_t delta = 1;
  memset(f, 0, sizeof f); memset(r, 0, sizeof r); memset(gbuf, 0, sizeof gbuf); memset(vbuf, 0, sizeof vbuf);
  r[0] = 1;
  f[0] = 1; f[P - 1] = -1; f[P] = -1;
  for (int i = 0; i < P; ++i) g[P - 1 - i] = in[i];
  for (int loop = 0; loop < 2 * P - 1; ++loop) {
    --v;                                                 /* v = x v */
    int32_t swap = negative_mask(-delta) & nonzero_mask(g[0]);
    delta ^= swap & (delta ^ -delta);
    delta += 1;
    small s = (small)swap;
    for (int i = 0; i < P + 1; ++i) {
      small t = s & (f[i] ^ g[i]); f[i] ^= t; g[i] ^= t;
      t = s & (v[i] ^ r[i]); v[i] ^= t; r[i] ^= t;
    }
    /* in F3, 1/f0 = f0: g - (g0/f0) f = f0 (f0 g - g0 f), and the factor f0 cancels in the end */
    small f0 = f[0], g0 = g[0];
    for (int i = 0; i < P + 1; ++i) {
      int32_t x = f0 * g[i] - g0 * f[i];                 /* both in [-2, 2] */
      int32_t y = f0 * r[i] - g0 * v[i];
      g[i] = (small)(x - (3 & negative_mask(1 - x)) + (3 & negative_mask(x + 1)));
      r[i] = (small)(y - (3 & negative_mask(1 - y)) + (3 & negative_mask(y + 1)));
    }
    ++g;                                                 /* g = (g - g[0]) / x */
  }
  small sign = f[0];
  for (int i = 0; i < P; ++i) out[i] = (small)(sign * v[P - 1 - i]);
  int result = nonzero_mask(delta);
  rktcrypto_secure_clear((unsigned char *)f, 0, sizeof f); rktcrypto_secure_clear((unsigned char *)r, 0, sizeof r);
  rktcrypto_secure_clear((unsigned char *)gbuf, 0, sizeof gbuf); rktcrypto_secure_clear((unsigned char *)vbuf, 0, sizeof vbuf);
  return result;
}

/* out = 1/(3 in) in Rq; in is short, hence invertible, as q is prime and x^p - x - 1 irreducible mod q */
static void Rq_recip3(Fq *out, const small *in) {
  Fq f[P + 1], r[P + 1], gbuf[3 * P], vbuf[3 * P];      /* windows that slide, as in R3_recip */
  Fq *g = gbuf, *v = vbuf + (2 * P - 1);
  int32_t delta = 1;
  memset(f, 0, sizeof f); memset(r, 0, sizeof r); memset(gbuf, 0, sizeof gbuf); memset(vbuf, 0, sizeof vbuf);
  r[0] = Fq_recip(3);
  f[0] = 1; f[P - 1] = -1; f[P] = -1;
  for (int i = 0; i < P; ++i) g[P - 1 - i] = in[i];
  for (int loop = 0; loop < 2 * P - 1; ++loop) {
    --v;
    int32_t swap = negative_mask(-delta) & nonzero_mask(g[0]);
    delta ^= swap & (delta ^ -delta);
    delta += 1;
    Fq s = (Fq)swap;
    for (int i = 0; i < P + 1; ++i) {
      Fq t = s & (f[i] ^ g[i]); f[i] ^= t; g[i] ^= t;
      t = s & (v[i] ^ r[i]); v[i] ^= t; r[i] ^= t;
    }
    int32_t f0 = f[0], g0 = g[0];
    for (int i = 0; i < P + 1; ++i) {
      Fq gi = Fq_freeze(f0 * g[i] - g0 * f[i]);
      r[i] = Fq_freeze(f0 * r[i] - g0 * v[i]);
      g[i] = gi;
    }
    ++g;
  }
  int32_t scale = Fq_recip(f[0]);
  for (int i = 0; i < P; ++i) out[i] = Fq_freeze(scale * v[P - 1 - i]);
  rktcrypto_secure_clear((unsigned char *)f, 0, sizeof f); rktcrypto_secure_clear((unsigned char *)r, 0, sizeof r);
  rktcrypto_secure_clear((unsigned char *)gbuf, 0, sizeof gbuf); rktcrypto_secure_clear((unsigned char *)vbuf, 0, sizeof vbuf);
}

/* ================================ sorting, for random short polynomials */

static inline void minmax(uint32_t *a, uint32_t *b) {
  uint32_t x = *a, y = *b;
  uint32_t m = (uint32_t)(((uint64_t)y - (uint64_t)x) >> 63) * 0xffffffffu;   /* all ones when y < x */
  uint32_t t = (x ^ y) & m;
  *a = x ^ t; *b = y ^ t;
}

/* ascending, by Batcher's merge exchange (Knuth, TAOCP 5.2.2, algorithm M): the comparisons depend on n only */
static void sort_u32(uint32_t *x, long n) {
  if (n < 2) return;
  long top = 1;
  while (top < n - top) top += top;
  for (long p = top; p > 0; p >>= 1) {
    for (long i = 0; i < n - p; ++i) if (!(i & p)) minmax(&x[i], &x[i + p]);
    for (long q = top; q > p; q >>= 1)
      for (long i = 0; i < n - q; ++i) if (!(i & p)) minmax(&x[i + p], &x[i + q]);
  }
}

/* ================================ random polynomials */

/* Random bytes from coins given by the caller (for known answers), or from the system's generator */
struct coins { const unsigned char *bytes; intptr_t length, used; };

static int take(struct coins *c, unsigned char *out, intptr_t n) {
  if (!c->bytes) return rktcrypto_random_bytes(out, 0, n);
  if (c->length - c->used < n) return 0;
  memcpy(out, c->bytes + c->used, n);
  c->used += n;
  return 1;
}

static int take_words(struct coins *c, uint32_t *L) {
  unsigned char b[COIN_WORDS];
  if (!take(c, b, sizeof b)) return 0;
  for (int i = 0; i < P; ++i)
    L[i] = (uint32_t)b[4 * i] | (uint32_t)b[4 * i + 1] << 8 | (uint32_t)b[4 * i + 2] << 16 | (uint32_t)b[4 * i + 3] << 24;
  rktcrypto_secure_clear(b, 0, sizeof b);
  return 1;
}

/* w coefficients in {-1, 1}, the rest 0, at places the sort of random words decides */
static int Short_random(small *out, struct coins *c) {
  uint32_t L[P];
  if (!take_words(c, L)) return 0;
  for (int i = 0; i < W; ++i) L[i] &= (uint32_t)-2;
  for (int i = W; i < P; ++i) L[i] = (L[i] & (uint32_t)-3) | 1;
  sort_u32(L, P);
  for (int i = 0; i < P; ++i) out[i] = (small)((L[i] & 3) - 1);
  rktcrypto_secure_clear((unsigned char *)L, 0, sizeof L);
  return 1;
}

static int Small_random(small *out, struct coins *c) {
  uint32_t L[P];
  if (!take_words(c, L)) return 0;
  for (int i = 0; i < P; ++i) out[i] = (small)((((L[i] & 0x3fffffff) * 3) >> 30) - 1);
  rktcrypto_secure_clear((unsigned char *)L, 0, sizeof L);
  return 1;
}

/* ================================ encodings */

static void Small_encode(unsigned char *s, const small *f) {
  for (int i = 0; i < P / 4; ++i) {
    const small *x = f + 4 * i;
    *s++ = (unsigned char)((x[0] + 1) | (x[1] + 1) << 2 | (x[2] + 1) << 4 | (x[3] + 1) << 6);
  }
  *s = (unsigned char)(f[P - 1] + 1);
}

static void Small_decode(small *f, const unsigned char *s) {
  for (int i = 0; i < P / 4; ++i) {
    unsigned char x = *s++;
    f[4 * i] = (small)((x & 3) - 1); f[4 * i + 1] = (small)((x >> 2 & 3) - 1);
    f[4 * i + 2] = (small)((x >> 4 & 3) - 1); f[4 * i + 3] = (small)((x >> 6 & 3) - 1);
  }
  f[P - 1] = (small)((*s & 3) - 1);
}

/* The specification's Encode: R[i] in [0, M[i]), M[i] <= 2^14. Pairs are joined to one number below
   M[i] M[i+1], whose low bytes go out while the bound stays at 2^14 or more; then the pairs, likewise. */
static unsigned char *encode(unsigned char *out, const uint16_t *R, const uint16_t *M, long len) {
  if (len == 0) return out;
  if (len == 1) {
    uint32_t r = R[0], m = M[0];
    while (m > 1) { *out++ = (unsigned char)r; r >>= 8; m = (m + 255) >> 8; }
    return out;
  }
  uint16_t R2[(P + 1) / 2], M2[(P + 1) / 2];
  long i;
  for (i = 0; i + 1 < len; i += 2) {
    uint32_t m = (uint32_t)M[i] * M[i + 1], r = R[i] + (uint32_t)M[i] * R[i + 1];
    while (m >= 16384) { *out++ = (unsigned char)r; r >>= 8; m = (m + 255) >> 8; }
    R2[i / 2] = (uint16_t)r; M2[i / 2] = (uint16_t)m;
  }
  if (i < len) { R2[i / 2] = R[i]; M2[i / 2] = M[i]; }
  return encode(out, R2, M2, (len + 1) / 2);
}

/* x = quotient m + remainder, m public in [1, 2^14] */
static void divmod(uint32_t *quotient, uint16_t *remainder, uint32_t x, uint16_t m) {
  uint32_t v = 0x80000000u / m, qt = 0, t;
  t = (uint32_t)(((uint64_t)x * v) >> 31); x -= t * m; qt += t;       /* x < 3m */
  t = (uint32_t)(((uint64_t)x * v) >> 31); x -= t * m; qt += t;       /* x < 2m */
  t = 0u - ((x - m) >> 31 ^ 1);                                         /* all ones when x >= m */
  x -= m & t; qt += 1 & t;
  *quotient = qt; *remainder = (uint16_t)x;
}

/* The specification's Decode: the inverse of encode for valid input; every input gives R[i] in [0, M[i]) */
static void decode(uint16_t *out, const unsigned char *S, const uint16_t *M, long len) {
  if (len == 0) return;
  if (len == 1) {
    if (M[0] == 1) out[0] = 0;
    else {
      uint32_t r = S[0];
      if (M[0] > 256) r |= (uint32_t)S[1] << 8;
      uint32_t qt; divmod(&qt, &out[0], r, M[0]);
    }
    return;
  }
  uint16_t R2[(P + 1) / 2], M2[(P + 1) / 2];
  uint32_t bottom[(P + 1) / 2], top[(P + 1) / 2];
  long i, k = 0;
  for (i = 0; i + 1 < len; i += 2) {
    uint32_t m = (uint32_t)M[i] * M[i + 1], r = 0, t = 1;
    while (m >= 16384) { r += (uint32_t)S[k++] * t; t <<= 8; m = (m + 255) >> 8; }
    bottom[i / 2] = r; top[i / 2] = t; M2[i / 2] = (uint16_t)m;
  }
  if (i < len) M2[i / 2] = M[i];
  decode(R2, S + k, M2, (len + 1) / 2);
  for (i = 0; i + 1 < len; i += 2) {
    uint32_t r = bottom[i / 2] + top[i / 2] * R2[i / 2], hi; uint16_t lo, hi2;
    divmod(&hi, &lo, r, M[i]);
    uint32_t ignored; divmod(&ignored, &hi2, hi, M[i + 1]);
    out[i] = lo; out[i + 1] = hi2;
  }
  if (i < len) out[i] = R2[i / 2];
}

static void Rq_encode(unsigned char *s, const Fq *r) {
  uint16_t R[P], M[P];
  for (int i = 0; i < P; ++i) { R[i] = (uint16_t)(r[i] + Q12); M[i] = Q; }
  encode(s, R, M, P);
}

static void Rq_decode(Fq *r, const unsigned char *s) {
  uint16_t R[P], M[P];
  for (int i = 0; i < P; ++i) M[i] = Q;
  decode(R, s, M, P);
  for (int i = 0; i < P; ++i) r[i] = (Fq)(R[i] - Q12);
}

/* rounded coefficients are multiples of 3 */
static void Rounded_encode(unsigned char *s, const Fq *r) {
  uint16_t R[P], M[P];
  for (int i = 0; i < P; ++i) { R[i] = (uint16_t)(((r[i] + Q12) * 10923) >> 15); M[i] = (Q + 2) / 3; }
  encode(s, R, M, P);
}

static void Rounded_decode(Fq *r, const unsigned char *s) {
  uint16_t R[P], M[P];
  for (int i = 0; i < P; ++i) M[i] = (Q + 2) / 3;
  decode(R, s, M, P);
  for (int i = 0; i < P; ++i) r[i] = (Fq)(R[i] * 3 - Q12);
}

/* ================================ hashes: the first 32 bytes of SHA-512 of a prefix byte and the input */

static void Hash_prefix(unsigned char *out, int b, const unsigned char *in, int inlen) {
  unsigned char x[1 + PK_BYTES], h[64];
  x[0] = (unsigned char)b;
  memcpy(x + 1, in, inlen);
  rktcrypto_digest_oneshot(RKTCRYPTO_SHA512, x, 0, inlen + 1, h, 0, 64);
  memcpy(out, h, HASH_BYTES);
  rktcrypto_secure_clear(x, 0, inlen + 1); rktcrypto_secure_clear(h, 0, sizeof h);
}

static void HashConfirm(unsigned char *h, const unsigned char *r_enc, const unsigned char *cache) {
  unsigned char x[2 * HASH_BYTES];
  Hash_prefix(x, 3, r_enc, SMALL_BYTES);
  memcpy(x + HASH_BYTES, cache, HASH_BYTES);
  Hash_prefix(h, 2, x, sizeof x);
  rktcrypto_secure_clear(x, 0, sizeof x);
}

static void HashSession(unsigned char *k, int b, const unsigned char *r_enc, const unsigned char *ct) {
  unsigned char x[HASH_BYTES + CT_BYTES];
  Hash_prefix(x, 3, r_enc, SMALL_BYTES);
  memcpy(x + HASH_BYTES, ct, CT_BYTES);
  Hash_prefix(k, b, x, sizeof x);
  rktcrypto_secure_clear(x, 0, sizeof x);
}

/* ================================ the KEM */

static int keypair(unsigned char *pk, unsigned char *sk, struct coins *c) {
  small g[P], ginv[P], f[P];
  Fq finv[P], h[P];
  int ok = 0;
  for (;;) {
    if (!Small_random(g, c)) goto done;
    if (R3_recip(ginv, g) == 0) break;                   /* whether g is invertible is not secret */
  }
  if (!Short_random(f, c)) goto done;
  Rq_recip3(finv, f);
  Rq_mult_small(h, finv, g);                           /* h = g / (3 f) */
  Rq_encode(pk, h);
  Small_encode(sk, f);
  Small_encode(sk + SMALL_BYTES, ginv);
  memcpy(sk + 2 * SMALL_BYTES, pk, PK_BYTES);
  if (!take(c, sk + 2 * SMALL_BYTES + PK_BYTES, SMALL_BYTES)) goto done;     /* rho */
  Hash_prefix(sk + 2 * SMALL_BYTES + PK_BYTES + SMALL_BYTES, 4, pk, PK_BYTES);
  ok = 1;
 done:
  rktcrypto_secure_clear((unsigned char *)g, 0, sizeof g); rktcrypto_secure_clear((unsigned char *)ginv, 0, sizeof ginv);
  rktcrypto_secure_clear((unsigned char *)f, 0, sizeof f); rktcrypto_secure_clear((unsigned char *)finv, 0, sizeof finv);
  if (!ok) rktcrypto_secure_clear(sk, 0, SK_BYTES);
  return ok;
}

/* ct = the rounded h r, then the confirmation hash; r_enc = r encoded */
static void Hide(unsigned char *ct, unsigned char *r_enc, const small *r, const unsigned char *pk, const unsigned char *cache) {
  Fq h[P], hr[P];
  Small_encode(r_enc, r);
  Rq_decode(h, pk);
  Rq_mult_small(hr, h, r);
  for (int i = 0; i < P; ++i) hr[i] = (Fq)(hr[i] - F3_freeze(hr[i]));      /* Round */
  Rounded_encode(ct, hr);
  HashConfirm(ct + ROUNDED_BYTES, r_enc, cache);
  rktcrypto_secure_clear((unsigned char *)hr, 0, sizeof hr);
}

static int encaps(unsigned char *ct, unsigned char *ss, const unsigned char *pk, struct coins *c) {
  small r[P];
  unsigned char r_enc[SMALL_BYTES], cache[HASH_BYTES];
  if (!Short_random(r, c)) return 0;
  Hash_prefix(cache, 4, pk, PK_BYTES);
  Hide(ct, r_enc, r, pk, cache);
  HashSession(ss, 1, r_enc, ct);
  rktcrypto_secure_clear((unsigned char *)r, 0, sizeof r); rktcrypto_secure_clear(r_enc, 0, sizeof r_enc);
  return 1;
}

int rktcrypto_sntrup761_keypair(unsigned char *pk, unsigned char *sk) {
  struct coins c = { NULL, 0, 0 };
  return keypair(pk, sk, &c);
}

int rktcrypto_sntrup761_keypair_derand(unsigned char *pk, unsigned char *sk, const unsigned char *coins, intptr_t len) {
  struct coins c = { coins, len, 0 };
  return keypair(pk, sk, &c);
}

int rktcrypto_sntrup761_encaps(unsigned char *ct, unsigned char *ss, const unsigned char *pk) {
  struct coins c = { NULL, 0, 0 };
  return encaps(ct, ss, pk, &c);
}

int rktcrypto_sntrup761_enc_derand(unsigned char *ct, unsigned char *ss, const unsigned char *pk, const unsigned char *coins) {
  struct coins c = { coins, COIN_WORDS, 0 };
  return encaps(ct, ss, pk, &c);
}

int rktcrypto_sntrup761_decaps(unsigned char *ss, const unsigned char *ct, const unsigned char *sk) {
  const unsigned char *pk = sk + 2 * SMALL_BYTES, *rho = pk + PK_BYTES, *cache = rho + SMALL_BYTES;
  small f[P], v[P], e[P], ev[P], r[P];
  Fq c[P], cf[P];
  unsigned char r_enc[SMALL_BYTES], cnew[CT_BYTES];
  Small_decode(f, sk);
  Small_decode(v, sk + SMALL_BYTES);
  Rounded_decode(c, ct);
  /* e = 3 c f in R3; r = e / g, if it has weight w */
  Rq_mult_small(cf, c, f);
  for (int i = 0; i < P; ++i) e[i] = F3_freeze(Fq_freeze(3 * cf[i]));
  R3_mult(ev, e, v);
  int32_t weight = 0;
  for (int i = 0; i < P; ++i) weight += ev[i] & 1;
  small bad = (small)opaque(nonzero_mask(weight - W));
  for (int i = 0; i < W; ++i) r[i] = (small)(((ev[i] ^ 1) & ~bad) ^ 1);
  for (int i = W; i < P; ++i) r[i] = (small)(ev[i] & ~bad);
  /* the ciphertext again from r: when it differs, the secret comes from rho instead (implicit rejection) */
  Hide(cnew, r_enc, r, pk, cache);
  uint32_t diff = 0;
  for (int i = 0; i < CT_BYTES; ++i) diff |= ct[i] ^ cnew[i];
  unsigned char mask = (unsigned char)opaque(nonzero_mask((int32_t)diff));
  for (int i = 0; i < SMALL_BYTES; ++i) r_enc[i] ^= mask & (r_enc[i] ^ rho[i]);
  HashSession(ss, 1 + (int8_t)mask, r_enc, ct);
  rktcrypto_secure_clear((unsigned char *)f, 0, sizeof f); rktcrypto_secure_clear((unsigned char *)v, 0, sizeof v);
  rktcrypto_secure_clear((unsigned char *)e, 0, sizeof e); rktcrypto_secure_clear((unsigned char *)ev, 0, sizeof ev);
  rktcrypto_secure_clear((unsigned char *)r, 0, sizeof r); rktcrypto_secure_clear((unsigned char *)cf, 0, sizeof cf);
  rktcrypto_secure_clear(r_enc, 0, sizeof r_enc); rktcrypto_secure_clear(cnew, 0, sizeof cnew);
  return 1;
}
