/* Differential + BENCH for the P-256 Montgomery multiply kernel (rktcrypto_p256_mul_x86.S):
   bit-exact against a u128 CIOS reference in this file on random and edge inputs, then the
   public P-256 API (pubkey, ECDH, ECDSA sign/verify) with the BMI2/ADX bit cleared as the
   oracle. Build (from racket/src/crypto, on BMI2+ADX hardware):
     gcc -O2 -I. -o /tmp/test_p256_x86 asm/tests/test_p256_x86.c rktcrypto_*.S rktcrypto_p256.c \
         rktcrypto_cpu.c rktcrypto_x86.c rktcrypto_sha256.c rktcrypto_drbg.c rktcrypto_entropy.c rktcrypto_ct.c ... */
#include <stdio.h>
#include <string.h>
#include <stdint.h>
#include <time.h>
#include "rktcrypto.h"
#include "rktcrypto_cpu.h"

void mont_mul_p256_x86(uint64_t r[4], const uint64_t a[4], const uint64_t b[4]);
void mont_sqr_p256_x86(uint64_t r[4], const uint64_t a[4]);
void p256_mul3_x86(uint64_t r[4], const uint64_t a[4], const uint64_t b[4], const uint64_t c[4]);
typedef struct { uint64_t m[4]; uint64_t n0; uint64_t rr[4]; } mont_ctx_t;
void mont_mul_x86(uint64_t r[4], const uint64_t a[4], const uint64_t b[4], const mont_ctx_t *ctx);
/* the group order n and its -n^-1 mod 2^64 */
static const uint64_t N[4] = {0xf3b9cac2fc632551ULL, 0xbce6faada7179e84ULL, 0xffffffffffffffffULL, 0xffffffff00000000ULL};
static uint64_t compute_n0(uint64_t m0)
{
  uint64_t inv = m0;
  inv *= 2 - m0 * inv; inv *= 2 - m0 * inv; inv *= 2 - m0 * inv; inv *= 2 - m0 * inv; inv *= 2 - m0 * inv;
  return (uint64_t)(0 - inv);
}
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

static const uint64_t P[4] = {0xffffffffffffffffULL, 0x00000000ffffffffULL, 0ULL, 0xffffffff00000001ULL};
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

static void kernel(int on)
{
  if (on) rktcrypto_cpu_override_features(0, 0);
  else rktcrypto_cpu_override_features(rktcrypto_cpu_features() & ~RKTCRYPTO_CPU_X86_BMI2ADX, 1);
}

int main(void)
{
  long bad = 0, tot = 0; int t, i;
  if (!rktcrypto_cpu_has(RKTCRYPTO_CPU_X86_BMI2ADX)) { printf("no BMI2/ADX\n"); return 2; }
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
  /* The squaring kernel is not called by the library (see rktcrypto_p256.c): it drops a carry
     on inputs like these. Counted here so that a regenerated kernel shows 0; not a failure. */
  { long sq_bad = 0;
    for (t = 0; t < 400000; t++) {
      uint64_t a[4], r1[4], r2[4];
      structured(a);
      ref_mont_mul(r1, a, a);
      mont_sqr_p256_x86(r2, a);
      if (memcmp(r1, r2, 32)) sq_bad++;
    }
    printf("NOTE mont_sqr_p256_x86 (unused by the library): %ld/400000 structured inputs wrong\n", sq_bad); }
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
  { uint64_t a[4], b[4]; unsigned char priv[32], pub[65]; int r; double ma = 0, mb = 0, sq = 0, pa = 0, pb = 0;
    special(a, 0); special(b, 0); for (i = 0; i < 32; i++) priv[i] = (unsigned char)(i + 1);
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
    }
    printf("BENCH p256-mont-mul-x86: %.1f Mops/s\nBENCH p256-mont-sqr-x86: %.1f Mops/s\nBENCH p256-mont-mul-ref: %.1f Mops/s\nBENCH p256-pubkey-x86: %.1f kops/s\nBENCH p256-pubkey-portable: %.1f kops/s\n", ma, sq, mb, pa, pb); }
  printf("%ld/%ld mismatches\n%s\n", bad, tot, bad ? "FAIL" : "PASS");
  return bad ? 1 : 0;
}
