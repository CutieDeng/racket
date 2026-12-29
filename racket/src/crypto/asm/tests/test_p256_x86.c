/* Differential + BENCH for the P-256 kernels of rktcrypto_p256_mul_x86.S (field multiply,
   field square, generic multiply, point double, mixed add):
   - the multiply kernels bit-exact against a u128 CIOS reference in this file on random and
     edge inputs;
   - mont_sqr_p256_x86, jac_double_x86 and mixed_add_x86 bit-exact against the portable C of
     rktcrypto_p256.c (compiled a second time into this file, see below) on uniform inputs,
     structured inputs (words of all ones / all zeros / a single high bit, values near p and
     near 2^256) and, for the point kernels, points of the curve; more than 1000000 cases each;
   - the public P-256 API (pubkey, ECDH, ECDSA sign/verify) with the BMI2/ADX bit cleared as
     the oracle, and ECDH vectors with known secrets.
   Any mismatch fails. Build (from racket/src/crypto, on BMI2+ADX hardware; this is what
   asm/x86/regen-x86.sh gate p256_mul_x86 runs):
     gcc -O2 -I. -o /tmp/test_p256_x86 asm/tests/test_p256_x86.c rktcrypto_*.S rktcrypto_*.c */
#include <stdio.h>
#include <string.h>
#include <stdint.h>
#include <time.h>
#include "rktcrypto.h"
#include "rktcrypto_cpu.h"

/* The portable oracle: rktcrypto_p256.c once more, in this translation unit, with every kernel
   off (RKTCRYPTO_P256_NO_ASM) and its five exported functions renamed, so that its static
   functions (mont_mul_portable, jac_double_portable, mixed_add, fp_inv, ...) are callable
   here next to the library's own copy, which is linked as usual and uses the kernels. A new
   exported function in rktcrypto_p256.c shows up as a duplicate symbol at link time: add it
   to this list. */
#define RKTCRYPTO_P256_NO_ASM 1
#define rktcrypto_p256_ecdh oracle_p256_ecdh
#define rktcrypto_p256_pubkey oracle_p256_pubkey
#define rktcrypto_p256_ecdsa_sign oracle_p256_ecdsa_sign
#define rktcrypto_p256_ecdsa_verify oracle_p256_ecdsa_verify
#define rktcrypto_p256_ecdsa_verify_h oracle_p256_ecdsa_verify_h
#include "rktcrypto_p256.c"
#undef rktcrypto_p256_ecdh
#undef rktcrypto_p256_pubkey
#undef rktcrypto_p256_ecdsa_sign
#undef rktcrypto_p256_ecdsa_verify
#undef rktcrypto_p256_ecdsa_verify_h
/* from here on P, N, compute_n0, FP, jac, mont_add, mont_sub, fp_mul, fp_sqr, ... are the
   oracle's (portable) definitions */

void mont_mul_p256_x86(uint64_t r[4], const uint64_t a[4], const uint64_t b[4]);
void mont_sqr_p256_x86(uint64_t r[4], const uint64_t a[4]);
void p256_mul3_x86(uint64_t r[4], const uint64_t a[4], const uint64_t b[4], const uint64_t c[4]);
typedef struct { uint64_t m[4]; uint64_t n0; uint64_t rr[4]; } mont_ctx_t;
void mont_mul_x86(uint64_t r[4], const uint64_t a[4], const uint64_t b[4], const mont_ctx_t *ctx);
void jac_double_x86(void *r, const void *p);
int mixed_add_x86(void *r, const void *p, const void *q);
/* generic CIOS with modulus M and n0 */
static void ref_mont_mul_gen(uint64_t r[4], const uint64_t a[4], const uint64_t b[4], const uint64_t M[4], uint64_t n0)
{
  uint64_t t[6] = {0, 0, 0, 0, 0, 0}; int i, j;
  for (i = 0; i < 4; i++) {
    unsigned __int128 c = 0; uint64_t m;
    for (j = 0; j < 4; j++) { c += (unsigned __int128)t[j] + (unsigned __int128)a[i] * b[j]; t[j] = (uint64_t)c; c >>= 64; }
    c += t[4]; t[4] = (uint64_t)c; t[5] = (uint64_t)(c >> 64);
    m = t[0] * n0;
    c = 0;
    for (j = 0; j < 4; j++) { c += (unsigned __int128)t[j] + (unsigned __int128)m * M[j]; t[j] = (uint64_t)c; c >>= 64; }
    c += t[4]; t[4] = (uint64_t)c; c >>= 64; t[5] += (uint64_t)c;
    for (j = 0; j < 5; j++) t[j] = t[j + 1];
    t[5] = 0;
  }
  { uint64_t s[4]; unsigned __int128 br = 0; int k;
    for (k = 0; k < 4; k++) { unsigned __int128 x = (unsigned __int128)t[k] - M[k] - br; s[k] = (uint64_t)x; br = (x >> 64) & 1; }
    if (t[4] || !br) memcpy(r, s, 32); else memcpy(r, t, 32); }
}

static uint64_t st = 0x9b05688c2b3e6c1fULL;
static uint64_t rnd64(void) { st = st * 6364136223846793005ULL + 1442695040888963407ULL; return st ^ (st >> 29); }
static double now(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return t.tv_sec + t.tv_nsec * 1e-9; }

/* CIOS Montgomery multiplication, R = 2^256, n0 = 1 (p = -1 mod 2^64) */
static void ref_mont_mul(uint64_t r[4], const uint64_t a[4], const uint64_t b[4])
{
  uint64_t t[6] = {0, 0, 0, 0, 0, 0}; int i, j;
  for (i = 0; i < 4; i++) {
    unsigned __int128 c = 0; uint64_t m;
    for (j = 0; j < 4; j++) { c += (unsigned __int128)t[j] + (unsigned __int128)a[i] * b[j]; t[j] = (uint64_t)c; c >>= 64; }
    c += t[4]; t[4] = (uint64_t)c; t[5] = (uint64_t)(c >> 64);
    m = t[0];
    c = 0;
    for (j = 0; j < 4; j++) { c += (unsigned __int128)t[j] + (unsigned __int128)m * P[j]; t[j] = (uint64_t)c; c >>= 64; }
    c += t[4]; t[4] = (uint64_t)c; c >>= 64; t[5] += (uint64_t)c;
    for (j = 0; j < 5; j++) t[j] = t[j + 1];
    t[5] = 0;
  }
  { uint64_t s[4]; unsigned __int128 br = 0; int k;
    for (k = 0; k < 4; k++) { unsigned __int128 x = (unsigned __int128)t[k] - P[k] - br; s[k] = (uint64_t)x; br = (x >> 64) & 1; }
    if (t[4] || !br) memcpy(r, s, 32); else memcpy(r, t, 32); }
}
static void special(uint64_t x[4], int kind)
{
  int i;
  switch (kind % 8) {
    case 0: for (i = 0; i < 4; i++) x[i] = rnd64(); x[3] &= 0xfffffffeffffffffULL; break;   /* < p (almost surely) */
    case 1: memcpy(x, P, 32); x[0] -= 1 + (rnd64() % 3); break;                                    /* p - small */
    case 2: memset(x, 0, 32); x[0] = rnd64() % 5; break;                                           /* tiny */
    case 3: memset(x, 0xff, 32); x[3] = 0xffffffff00000000ULL; break;                              /* p - 1 pattern */
    case 4: memset(x, 0, 32); x[rnd64() % 4] = 1ULL << (rnd64() % 64); break;                      /* single bit */
    case 5: for (i = 0; i < 4; i++) x[i] = 0xffffffff00000000ULL; break;
    case 6: for (i = 0; i < 4; i++) x[i] = 0x00000000ffffffffULL; break;
    default: for (i = 0; i < 4; i++) x[i] = rnd64(); x[3] = 0xffffffff00000000ULL; break;          /* near the top */
  }
}
/* Each word is one of a few extreme values or random: inputs where a carry runs through whole
   words, which uniformly random inputs reach with probability about 2^-64. Reduced below p by
   clearing the top word's high half when needed. */
static void structured(uint64_t x[4])
{
  int i;
  for (i = 0; i < 4; i++) {
    uint64_t v = rnd64();
    switch (rnd64() % 8) {
      case 0: x[i] = 0; break;
      case 1: x[i] = ~0ULL; break;
      case 2: x[i] = 1; break;
      case 3: x[i] = 1ULL << 63; break;
      case 4: x[i] = 0xffffffffULL; break;
      case 5: x[i] = ~0ULL - 1; break;
      case 6: x[i] = v | 0xffffffff00000000ULL; break;
      default: x[i] = v; break;
    }
  }
  if (x[3] >= 0xffffffff00000000ULL) x[3] &= 0x00000000ffffffffULL;
}
static void unhex(unsigned char *o, const char *s, int n)
{
  int i; unsigned v;
  for (i = 0; i < n; i++) { sscanf(s + 2 * i, "%2x", &v); o[i] = (unsigned char)v; }
}
/* Points on the curve with a coordinate whose Montgomery form makes a square carry through a
   whole word, and the ECDH secret with the private key k[i] = 0x11 + 7*i. */
static const char *const ecdh_vectors[][3] = {
  {"131f55c9c2a0ad94e6001478c734381dee807fd9fd836acd62087438e12692b1", "00000002fffffffd0000000100000002fffffffc0000000300000001fffffffa", "af16cf5cf4cac70115f7891b7113844bcb221c28a9f5d522c0b2c671ec49bb1d"},
  {"8bcec27922be8bacf8282df4eb8e71a6a7301cc0aa8aa013e18cda50855a216c", "bd675324cae0b6cd29ab22459d2825721df758718887acd8cfff9964351c5391", "9e79896fa9ead43415371dd7ed7972b3efaca4b1280da3cdf691aa2f4c7c743f"},
  {"9c67569775fd7b15cba47c53dc37e416eed4de3f5bd56b863c8d24048ec1b004", "4b41b4e503b59488fc4a6b774ef7496dffffffff4b41b4e64ef7496cffffffff", "f03715c5d63283706a9f7266c03409504a750e9b137be94552e0545c858ec541"},
  {"99ac4d3a9b58df9093fb7f966305b329f3c440a828068607d34c3b68d896f38d", "0000000000000001fffffffd00000002fffffffffffffffe00000003ffffffff", "9630b77f9f488d54801b08eeaad79cccb3742f1f5b378c013978acb6e15422ac"},
  {"375f1a12fb69414fd349858b08e36da6d0c5b70e91acbc755552c6b38c2dd621", "418d4c1f0b4da86cf4b257934cdaf48bffffffff418d4c204cdaf48affffffff", "ce2ec0c591dbcd2187eb70a380dfc73902a50c208ae1739d17727da6d8cad712"},
  {"35400adadb17719f3c5a310822ac905a7e1f52d9551083ad0cfe368317c2c878", "00000002fffffffd0000000200000001fffffffd0000000400000000fffffffc", "696f8fa1030ce40742aa9d55e1bfc40a7e62ea8a48b5d1f5c503d1f363f7b06f"},
  {"0e474d9ca058bf4d80d64e94974200304d03e226145c641213afaa0902fe46b0", "a4927e5801b5866efe4a79910b5f05452ccba43f77c6da189d41aa022ccba43e", "1b721fe942eeb8bcd9bb72caf7d449d60ab5cbab4262defe0ecb9924c6722f5c"},
  {"2dea7362377e1c810f0d0bc1b969f6f714fe2c46edd04276c1b03a2a6abe6f10", "00000001384617de265b3660d9a4c99e96e76622265b365d11eae181bd429c7c", "81407a0392aed81762464d3030dcf8788a7e9200a97cd67c79ca27a227d1bfe3"},
};

/* ---- mont_sqr_p256_x86, jac_double_x86, mixed_add_x86 against the portable C ---------------
   The kernels and the portable code compute the same sequence of operations, each of which
   (Montgomery product with one conditional subtraction of p, add with one conditional
   subtraction, subtract with one conditional addition) is defined for any 256-bit words, so
   the comparison is bit-exact for inputs at or above p as well. */
static long sqr_cases, sqr_bad, dbl_cases, dbl_bad, add_cases, add_bad, add_code[3];
static void put4(const char *tag, const uint64_t x[4])
{
  printf(" %s=%016llx%016llx%016llx%016llx", tag, (unsigned long long)x[3], (unsigned long long)x[2], (unsigned long long)x[1], (unsigned long long)x[0]);
}
static void uniform(uint64_t x[4]) { int i; for (i = 0; i < 4; i++) x[i] = rnd64(); }
#define NWORDS 12
static const uint64_t WORDS[NWORDS] = {0, 1, 2, ~0ULL, ~0ULL - 1, 1ULL << 63, (1ULL << 63) - 1, 0xffffffffULL,
                                       0xffffffff00000000ULL, 0x100000000ULL, 0xffffffff00000001ULL, 0xfffffffeULL};
/* each word one of WORDS (3 times in 4) or random; not reduced below p */
static void extreme(uint64_t x[4])
{
  int i;
  for (i = 0; i < 4; i++) { uint64_t v = rnd64(), s = rnd64() % 16; x[i] = s < NWORDS ? WORDS[s] : v; }
}
/* p - d, p + d, 2^256 - d and d itself, for d small, one word, a single bit, or just above one word */
static void near_edge(uint64_t x[4])
{
  uint64_t d[4] = {0, 0, 0, 0}, z[4] = {0, 0, 0, 0}; unsigned __int128 c = 0; int i;
  switch (rnd64() % 4) {
    case 0: d[0] = rnd64() % 9; break;
    case 1: d[0] = rnd64(); break;
    case 2: d[rnd64() % 4] = 1ULL << (rnd64() % 64); break;
    default: d[0] = rnd64(); d[1] = rnd64() % 3; break;
  }
  switch (rnd64() % 4) {
    case 0: bn_sub(x, P, d); break;
    case 1: for (i = 0; i < 4; i++) { c += (unsigned __int128)P[i] + d[i]; x[i] = (uint64_t)c; c >>= 64; } break;
    case 2: bn_sub(x, z, d); break;
    default: memcpy(x, d, 32); break;
  }
}
static void any_fe(uint64_t x[4])
{
  switch (rnd64() % 4) { case 0: uniform(x); break; case 1: extreme(x); break; case 2: structured(x); break; default: near_edge(x); break; }
}
static void check_sqr(const uint64_t a[4])
{
  uint64_t want[4], ref[4], got[4], al[4];
  mont_mul_portable(want, a, a, &FP);
  ref_mont_mul(ref, a, a);
  mont_sqr_p256_x86(got, a);
  memcpy(al, a, 32); mont_sqr_p256_x86(al, al);            /* r aliases a, as in fp_sqrn */
  sqr_cases++;
  if (memcmp(want, got, 32) || memcmp(want, ref, 32) || memcmp(want, al, 32)) {
    if (sqr_bad++ < 3) { printf("SQR KERNEL MISMATCH"); put4("a", a); put4("got", got); put4("want", want); printf("\n"); } }
}
static void run_sqr_cases(void)
{
  uint64_t a[4]; int t, i0, i1, i2, i3;
  memset(a, 0xff, 32); a[3] = 0xffffffffULL; check_sqr(a);                       /* 2^224 - 1 */
  for (i0 = 0; i0 < NWORDS; i0++) for (i1 = 0; i1 < NWORDS; i1++) for (i2 = 0; i2 < NWORDS; i2++) for (i3 = 0; i3 < NWORDS; i3++) {
    a[0] = WORDS[i0]; a[1] = WORDS[i1]; a[2] = WORDS[i2]; a[3] = WORDS[i3]; check_sqr(a); }
  for (t = 0; t < 400000; t++) { uniform(a); check_sqr(a); }
  for (t = 0; t < 400000; t++) { extreme(a); check_sqr(a); }
  for (t = 0; t < 200000; t++) { structured(a); check_sqr(a); }
  for (t = 0; t < 200000; t++) { near_edge(a); check_sqr(a); }
}

/* points of the curve: TAB[k] = k*G for k = 1..NTAB, affine, Montgomery form, built with the
   portable code; VEC[] = the ECDH vector points (a coordinate whose square carries through a
   whole word) */
#define NTAB 64
#define NVEC ((int)(sizeof(ecdh_vectors) / sizeof(ecdh_vectors[0])))
static aff TAB[NTAB + 1], VEC[sizeof(ecdh_vectors) / sizeof(ecdh_vectors[0])];
static uint64_t ONE_M[4];
static void build_points(void)
{
  jac acc, g, n; uint64_t one[4] = {1, 0, 0, 0}, t[4]; unsigned char b[32]; int k;
  to_mont(ONE_M, one, &FP);
  base_point(&g); acc = g;
  for (k = 1; k <= NTAB; k++) {
    affine_normalize(&n, &acc); memcpy(TAB[k].X, n.X, 32); memcpy(TAB[k].Y, n.Y, 32);
    mixed_add(&acc, &acc, &g);                     /* k = 1: the doubling case of the portable code */
  }
  for (k = 0; k < NVEC; k++) {
    unhex(b, ecdh_vectors[k][0], 32); bytes_to_bn(t, b); to_mont(VEC[k].X, t, &FP);
    unhex(b, ecdh_vectors[k][1], 32); bytes_to_bn(t, b); to_mont(VEC[k].Y, t, &FP);
  }
}
/* q = the affine point a, negated when neg, as a jac with Z = 1 */
static void as_jac(jac *q, const aff *a, int neg)
{
  uint64_t z[4] = {0, 0, 0, 0};
  memcpy(q->X, a->X, 32); memcpy(q->Y, a->Y, 32); memcpy(q->Z, ONE_M, 32);
  if (neg) mont_sub(q->Y, z, a->Y, FP.m);
}
/* the same point in Jacobian coordinates with Z = l: (X l^2, Y l^3, l); l by kind: 1, uniform, extreme words */
static void rescaled(jac *o, const aff *a, int neg)
{
  uint64_t l[4], l2[4], l3[4]; jac q;
  as_jac(&q, a, neg);
  switch (rnd64() % 4) { case 0: *o = q; return; case 1: extreme(l); break; default: uniform(l); break; }
  fp_mul(l, l, ONE_M);                                    /* reduced below p */
  if (fp_iszero(l)) memcpy(l, ONE_M, 32);
  fp_sqr(l2, l); fp_mul(l3, l2, l);
  fp_mul(o->X, q.X, l2); fp_mul(o->Y, q.Y, l3); memcpy(o->Z, l, 32);
}
static const aff *some_point(void)
{
  if (rnd64() % 16 == 0) return &VEC[rnd64() % NVEC];
  return &TAB[1 + rnd64() % ((rnd64() & 1) ? NTAB : 8)];   /* half of them among the 8 smallest multiples */
}
static void put_jac(const char *tag, const jac *p) { printf("\n  %s:", tag); put4("X", p->X); put4("Y", p->Y); put4("Z", p->Z); }

static void check_dbl(const jac *p)
{
  jac want, got, al;
  if (fp_iszero(p->Z)) return;                             /* the kernel's precondition; the caller handles Z = 0 */
  jac_double_portable(&want, p);
  memset(&got, 0x5a, sizeof(got)); jac_double_x86(&got, p);
  al = *p; jac_double_x86(&al, &al);                       /* r aliases p */
  dbl_cases++;
  if (memcmp(&want, &got, sizeof(jac)) || memcmp(&want, &al, sizeof(jac))) {
    if (dbl_bad++ < 3) { printf("DOUBLE KERNEL MISMATCH"); put_jac("p", p); put_jac("got", &got); put_jac("want", &want); printf("\n"); } }
}
static void run_dbl_cases(void)
{
  jac p; int t, k;
  for (t = 0; t < 350000; t++) { uniform(p.X); uniform(p.Y); uniform(p.Z); check_dbl(&p); }
  for (t = 0; t < 400000; t++) {                           /* structured coordinates, not on the curve */
    any_fe(p.X); any_fe(p.Y); any_fe(p.Z);
    if (t % 16 == 1) memset(p.X, 0, 32);
    if (t % 16 == 2) memset(p.Y, 0, 32);
    if (t % 16 == 3) memcpy(p.Z, ONE_M, 32);
    check_dbl(&p); }
  for (k = 1; k <= NTAB; k++) { as_jac(&p, &TAB[k], 0); check_dbl(&p); as_jac(&p, &TAB[k], 1); check_dbl(&p); }
  for (k = 0; k < NVEC; k++) { as_jac(&p, &VEC[k], 0); check_dbl(&p); as_jac(&p, &VEC[k], 1); check_dbl(&p); }
  for (t = 0; t < 200000; t++) { rescaled(&p, some_point(), (int)(rnd64() & 1)); check_dbl(&p); }
  for (t = 0; t < 100000; t++) {                           /* chains of doublings: Z as the formulas leave it */
    if (t % 500 == 0) rescaled(&p, some_point(), (int)(rnd64() & 1));
    check_dbl(&p); jac_double_portable(&p, &p); }
}

/* what mixed_add_x86 must return: 1 when H = 0 and R = 0, 2 when H = 0 and R != 0, else 0 */
static int oracle_add_code(const jac *p, const jac *q)
{
  uint64_t Z1Z1[4], U2[4], S2[4], H[4], Rr[4];
  fp_sqr(Z1Z1, p->Z); fp_mul(S2, q->Y, p->Z); fp_mul(U2, q->X, Z1Z1); fp_mul(S2, S2, Z1Z1);
  mont_sub(H, U2, p->X, FP.m); mont_sub(Rr, S2, p->Y, FP.m);
  return fp_iszero(H) ? (fp_iszero(Rr) ? 1 : 2) : 0;
}
static void check_add(const jac *p, const jac *q)
{
  jac want, got, fill, al; int code, wc, ok;
  if (fp_iszero(p->Z)) return;                             /* the kernel's precondition; the caller handles Z = 0 */
  wc = oracle_add_code(p, q);
  mixed_add(&want, p, q);                                  /* portable: the sum, the double, or the identity */
  memset(&fill, 0x5a, sizeof(fill)); got = fill;
  code = mixed_add_x86(&got, p, q);
  ok = (code == wc);
  if (ok && code == 0) {
    ok = !memcmp(&got, &want, sizeof(jac));
    al = *p; ok = ok && mixed_add_x86(&al, &al, q) == 0 && !memcmp(&al, &want, sizeof(jac));   /* r aliases p */
    al = *q; ok = ok && mixed_add_x86(&al, p, &al) == 0 && !memcmp(&al, &want, sizeof(jac));   /* r aliases q */
  } else if (ok) {
    ok = !memcmp(&got, &fill, sizeof(jac));                /* r is not written */
    if (code == 1) { jac_double_x86(&got, p); ok = ok && !memcmp(&got, &want, sizeof(jac)); }   /* what the caller does */
  }
  add_cases++; if (code >= 0 && code <= 2) add_code[code]++;
  if (!ok) { if (add_bad++ < 3) { printf("MIXED ADD KERNEL MISMATCH return=%d want=%d", code, wc); put_jac("p", p); put_jac("q", q); put_jac("got", &got); put_jac("want", &want); printf("\n"); } }
}
static void run_add_cases(void)
{
  jac p, q; int t, k; const aff *a;
  for (t = 0; t < 350000; t++) { uniform(p.X); uniform(p.Y); uniform(p.Z); uniform(q.X); uniform(q.Y); uniform(q.Z); check_add(&p, &q); }
  for (t = 0; t < 400000; t++) {                           /* structured coordinates, not on the curve */
    any_fe(p.X); any_fe(p.Y); any_fe(p.Z); any_fe(q.X); any_fe(q.Y); any_fe(q.Z);
    if (t % 16 == 1) memset(p.X, 0, 32);
    if (t % 16 == 2) memset(q.Y, 0, 32);
    if (t % 16 == 3) memcpy(p.Z, ONE_M, 32);
    check_add(&p, &q); }
  for (t = 0; t < 50000; t++) {                            /* H = 0 off the curve: same X with Z = 1; R = 0 or not */
    structured(p.X); structured(p.Y); memcpy(p.Z, ONE_M, 32);
    q = p; if (t & 1) structured(q.Y);
    check_add(&p, &q); }
  for (k = 1; k <= NTAB; k++) {                            /* k*G + k*G, k*G - k*G, k*G + G, with Z = 1 */
    as_jac(&p, &TAB[k], 0);
    as_jac(&q, &TAB[k], 0); check_add(&p, &q);
    as_jac(&q, &TAB[k], 1); check_add(&p, &q);
    as_jac(&q, &TAB[1], 0); check_add(&p, &q); }
  for (t = 0; t < 150000; t++) {                           /* two points of the curve; equal or opposite about 1 time in 20 */
    rescaled(&p, some_point(), (int)(rnd64() & 1)); as_jac(&q, some_point(), (int)(rnd64() & 1)); check_add(&p, &q); }
  for (t = 0; t < 50000; t++) {                            /* the same point (return 1) or its negative (return 2), any Z */
    a = some_point(); rescaled(&p, a, 0); as_jac(&q, a, t & 1); check_add(&p, &q); }
  for (t = 0; t < 100000; t++) {                           /* running sums: Z as the formulas leave it */
    if (t % 500 == 0 || fp_iszero(p.Z)) rescaled(&p, some_point(), (int)(rnd64() & 1));
    as_jac(&q, some_point(), (int)(rnd64() & 1));
    check_add(&p, &q); mixed_add(&p, &p, &q); }
}

static void kernel(int on)
{
  if (on) rktcrypto_cpu_override_features(0, 0);
  else rktcrypto_cpu_override_features(rktcrypto_cpu_features() & ~RKTCRYPTO_CPU_X86_BMI2ADX, 1);
}

int main(void)
{
  long bad = 0, tot = 0; int t, i;
  if (!rktcrypto_cpu_has(RKTCRYPTO_CPU_X86_BMI2ADX)) { printf("no BMI2/ADX\n"); return 2; }
  p256_init(); build_points();                             /* the oracle's tables */
  for (t = 0; t < 200000; t++) {
    uint64_t a[4], b[4], r1[4], r2[4];
    special(a, (int)(rnd64() % 8)); special(b, (int)(rnd64() % 8));
    if (t & 1) memcpy(b, a, 32);   /* squarings */
    ref_mont_mul(r1, a, b);
    mont_mul_p256_x86(r2, a, b);
    tot++; if (memcmp(r1, r2, 32)) { bad++; if (bad <= 5) printf("MUL MISMATCH t=%d a=%016llx.. b=%016llx..\n", t, (unsigned long long)a[3], (unsigned long long)b[3]); }
  }
  /* the .call probe: (a*b)*c through two calls of the multiply kernel */
  for (t = 0; t < 20000; t++) {
    uint64_t a[4], b[4], c[4], r1[4], r2[4];
    special(a, (int)(rnd64() % 8)); special(b, (int)(rnd64() % 8)); special(c, (int)(rnd64() % 8));
    ref_mont_mul(r1, a, b); ref_mont_mul(r1, r1, c);
    p256_mul3_x86(r2, a, b, c);
    tot++; if (memcmp(r1, r2, 32)) { bad++; if (bad <= 5) printf("CALL PROBE MISMATCH t=%d\n", t); }
  }
  /* structured inputs through the multiply kernel, half of them squarings: this is the path
     that the library uses for both */
  for (t = 0; t < 400000; t++) {
    uint64_t a[4], b[4], r1[4], r2[4];
    structured(a); structured(b);
    if (t & 1) memcpy(b, a, 32);
    ref_mont_mul(r1, a, b);
    mont_mul_p256_x86(r2, a, b);
    tot++; if (memcmp(r1, r2, 32)) { bad++; if (bad <= 5) printf("STRUCTURED MUL MISMATCH t=%d\n", t); }
  }
  /* ECDH on points that make a square carry through a whole word: with the kernels, without,
     and the expected secret */
  for (t = 0; t < (int)(sizeof(ecdh_vectors) / sizeof(ecdh_vectors[0])); t++) {
    unsigned char k[32], pt[65], want[32], sa[32], sb[32]; int ra, rb;
    for (i = 0; i < 32; i++) k[i] = (unsigned char)(0x11 + 7 * i);
    pt[0] = 4; unhex(pt + 1, ecdh_vectors[t][0], 32); unhex(pt + 33, ecdh_vectors[t][1], 32); unhex(want, ecdh_vectors[t][2], 32);
    kernel(1); ra = rktcrypto_p256_ecdh(sa, k, pt);
    kernel(0); rb = rktcrypto_p256_ecdh(sb, k, pt); kernel(1);
    tot++; if (ra != 1 || rb != 1 || memcmp(sa, want, 32) || memcmp(sb, want, 32)) {
      bad++; printf("ECDH VECTOR MISMATCH t=%d kernel=%s portable=%s\n", t, memcmp(sa, want, 32) ? "wrong" : "ok", memcmp(sb, want, 32) ? "wrong" : "ok"); }
  }
  /* the squaring kernel and the two point kernels against the portable C */
  run_sqr_cases(); run_dbl_cases(); run_add_cases();
  printf("KERNEL mont_sqr_p256_x86: %ld cases, %ld mismatches\n", sqr_cases, sqr_bad);
  printf("KERNEL jac_double_x86: %ld cases, %ld mismatches\n", dbl_cases, dbl_bad);
  printf("KERNEL mixed_add_x86: %ld cases, %ld mismatches (return 0/1/2: %ld/%ld/%ld)\n", add_cases, add_bad, add_code[0], add_code[1], add_code[2]);
  tot += sqr_cases + dbl_cases + add_cases; bad += sqr_bad + dbl_bad + add_bad;
  if (sqr_cases < 1000000 || dbl_cases < 1000000 || add_cases < 1000000 || !add_code[1] || !add_code[2]) { bad++; printf("TOO FEW KERNEL CASES\n"); }
  /* dedicated squaring against the reference multiply */
  for (t = 0; t < 100000; t++) {
    uint64_t a[4], r1[4], r2[4];
    special(a, (int)(rnd64() % 8));
    ref_mont_mul(r1, a, a);
    mont_sqr_p256_x86(r2, a);
    tot++; if (memcmp(r1, r2, 32)) { bad++; if (bad <= 5) printf("SQR MISMATCH t=%d a=%016llx..\n", t, (unsigned long long)a[3]); }
  }
  /* generic kernel against the generic reference, modulus n (and p through the generic path) */
  { mont_ctx_t cn, cp; memcpy(cn.m, N, 32); cn.n0 = compute_n0(N[0]); memcpy(cp.m, P, 32); cp.n0 = compute_n0(P[0]);
    for (t = 0; t < 100000; t++) {
      uint64_t a[4], b[4], r1[4], r2[4]; const mont_ctx_t *c = (t & 4) ? &cp : &cn;
      special(a, (int)(rnd64() % 8)); special(b, (int)(rnd64() % 8));
      if (c == &cn) { a[3] &= 0xfffffffeffffffffULL; b[3] &= 0xfffffffeffffffffULL; }   /* keep below n */
      if (t & 1) memcpy(b, a, 32);
      ref_mont_mul_gen(r1, a, b, c->m, c->n0);
      mont_mul_x86(r2, a, b, c);
      tot++; if (memcmp(r1, r2, 32)) { bad++; if (bad <= 5) printf("GENERIC MUL MISMATCH t=%d ctx=%s\n", t, c == &cn ? "n" : "p"); }
    } }
  /* public API: pubkey / ECDH / ECDSA with the kernel vs without */
  for (t = 0; t < 300; t++) {
    unsigned char priv[32], priv2[32], pub_a[65], pub_b[65], pub2[65], sh_a[32], sh_b[32], sig[64], msg[48]; int ra, rb;
    for (i = 0; i < 32; i++) { priv[i] = (unsigned char)rnd64(); priv2[i] = (unsigned char)rnd64(); }
    for (i = 0; i < 48; i++) msg[i] = (unsigned char)rnd64();
    priv[0] &= 0x7f; priv2[0] &= 0x7f;
    kernel(1); ra = rktcrypto_p256_pubkey(pub_a, priv);
    kernel(0); rb = rktcrypto_p256_pubkey(pub_b, priv); kernel(1);
    tot++; if (ra != 1 || rb != 1 || memcmp(pub_a, pub_b, 65)) { bad++; if (bad <= 5) printf("PUBKEY MISMATCH t=%d\n", t); continue; }
    rktcrypto_p256_pubkey(pub2, priv2);
    kernel(1); ra = rktcrypto_p256_ecdh(sh_a, priv, pub2);
    kernel(0); rb = rktcrypto_p256_ecdh(sh_b, priv, pub2); kernel(1);
    tot++; if (ra != 1 || rb != 1 || memcmp(sh_a, sh_b, 32)) { bad++; if (bad <= 5) printf("ECDH MISMATCH t=%d\n", t); continue; }
    kernel(1); ra = rktcrypto_p256_ecdsa_sign(sig, msg, 48, priv);
    kernel(0); rb = rktcrypto_p256_ecdsa_verify(sig, msg, 48, pub_a); kernel(1);
    tot++; if (ra != 1 || rb != 1) { bad++; if (bad <= 5) printf("SIGN(kernel)/VERIFY(plain) t=%d %d/%d\n", t, ra, rb); continue; }
    kernel(0); ra = rktcrypto_p256_ecdsa_sign(sig, msg, 48, priv); kernel(1);
    rb = rktcrypto_p256_ecdsa_verify(sig, msg, 48, pub_a);
    tot++; if (ra != 1 || rb != 1) { bad++; if (bad <= 5) printf("SIGN(plain)/VERIFY(kernel) t=%d %d/%d\n", t, ra, rb); continue; }
    sig[5] ^= 1;
    tot++; if (rktcrypto_p256_ecdsa_verify(sig, msg, 48, pub_a) != 0) { bad++; if (bad <= 5) printf("TAMPERED SIG ACCEPTED t=%d\n", t); }
  }
  /* BENCH: field multiplications per second and pubkey (fixed-base scalar mult) ops, kernel vs portable */
  { uint64_t a[4], b[4]; unsigned char priv[32], pub[65], sh[32], sig[64], msg[32]; int r; double ma = 0, mb = 0, sq = 0, pa = 0, pb = 0, ea = 0, sa = 0, va = 0;
    special(a, 0); special(b, 0); for (i = 0; i < 32; i++) { priv[i] = (unsigned char)(i + 1); msg[i] = (unsigned char)(3 * i + 5); }
    rktcrypto_p256_pubkey(pub, priv); rktcrypto_p256_ecdsa_sign(sig, msg, 32, priv);
    for (r = 0; r < 5; r++) {
      double t0, t1, v;
      t0 = now(); for (i = 0; i < 2000000; i++) mont_mul_p256_x86(a, a, b); t1 = now();
      v = 2000000.0 / (t1 - t0) / 1e6; if (v > ma) ma = v;
      t0 = now(); for (i = 0; i < 2000000; i++) ref_mont_mul(a, a, b); t1 = now();
      v = 2000000.0 / (t1 - t0) / 1e6; if (v > mb) mb = v;
      t0 = now(); for (i = 0; i < 2000000; i++) mont_sqr_p256_x86(a, a); t1 = now();
      v = 2000000.0 / (t1 - t0) / 1e6; if (v > sq) sq = v;
      kernel(1); t0 = now(); for (i = 0; i < 2000; i++) rktcrypto_p256_pubkey(pub, priv); t1 = now();
      v = 2000.0 / (t1 - t0) / 1e3; if (v > pa) pa = v;
      kernel(0); t0 = now(); for (i = 0; i < 2000; i++) rktcrypto_p256_pubkey(pub, priv); t1 = now(); kernel(1);
      v = 2000.0 / (t1 - t0) / 1e3; if (v > pb) pb = v;
      t0 = now(); for (i = 0; i < 2000; i++) rktcrypto_p256_ecdh(sh, priv, pub); t1 = now();
      v = 2000.0 / (t1 - t0) / 1e3; if (v > ea) ea = v;
      t0 = now(); for (i = 0; i < 2000; i++) rktcrypto_p256_ecdsa_sign(sig, msg, 32, priv); t1 = now();
      v = 2000.0 / (t1 - t0) / 1e3; if (v > sa) sa = v;
      t0 = now(); for (i = 0; i < 2000; i++) rktcrypto_p256_ecdsa_verify(sig, msg, 32, pub); t1 = now();
      v = 2000.0 / (t1 - t0) / 1e3; if (v > va) va = v;
    }
    printf("BENCH p256-mont-mul-x86: %.1f Mops/s\nBENCH p256-mont-sqr-x86: %.1f Mops/s\nBENCH p256-mont-mul-ref: %.1f Mops/s\nBENCH p256-pubkey-x86: %.1f kops/s\nBENCH p256-pubkey-portable: %.1f kops/s\n", ma, sq, mb, pa, pb);
    printf("BENCH p256-ecdh-x86: %.1f kops/s\nBENCH p256-sign-x86: %.1f kops/s\nBENCH p256-verify-x86: %.1f kops/s\n", ea, sa, va); }
  printf("%ld/%ld mismatches\n%s\n", bad, tot, bad ? "FAIL" : "PASS");
  return bad ? 1 : 0;
}
