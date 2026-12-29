/* AES-GCM and AES-CCM against their definitions (SP 800-38D, SP 800-38C), written here one
   block at a time on top of rktcrypto_aes_enc_block, over pseudo-random inputs. Whatever
   path the library takes (kernel, intrinsics, portable loop) is thereby compared with code
   that it does not share, on every platform. The block cipher itself is checked with the
   vectors of FIPS 197, and the two definitions with fixed vectors. Every message is also
   sealed and opened in place, and opened with a changed tag.

   portable-check.sh also runs this test with the files compiled for the portable paths and
   compares the printed output. The exit status is nonzero iff something failed. */
#include <stdio.h>
#include <string.h>
#include <stdint.h>
#include "rktcrypto.h"
#include "rktcrypto_cipher.h"

#define MAXLEN 9000
#define MAXAAD 66000
#define OFF 40            /* room for the start offsets */

static uint64_t st = 0x5eed5eed12345ULL;
static unsigned rnd(void) { st = st * 6364136223846793005ULL + 1; return (unsigned)(st >> 33); }
static void fill(unsigned char *b, int n) { int i; for (i = 0; i < n; i++) b[i] = (unsigned char)rnd(); }
static int bad = 0;
static void fail(const char *what, int kl, int alen, int len) {
  bad++; printf("FAIL %s: key %d, aad %d, length %d\n", what, kl, alen, len);
}

/* ---- the definitions ---- */
typedef struct { unsigned char rk[240]; int nr; } aes;
static void enc(const aes *k, const unsigned char in[16], unsigned char out[16]) { rktcrypto_aes_enc_block(k->rk, k->nr, in, out); }
static void xor_into(unsigned char *x, const unsigned char *b, int n) { int i; for (i = 0; i < n; i++) x[i] ^= b[i]; }

/* counter mode from the counter value c, in the last n bytes of the block */
static void ref_ctr(const aes *k, const unsigned char block[16], int n, uint64_t c, const unsigned char *in, unsigned char *out, int len) {
  int i, j;
  for (i = 0; i < len; i += 16, c++) {
    unsigned char a[16], s[16];
    memcpy(a, block, 16);
    for (j = 0; j < n; j++) a[15 - j] = (unsigned char)(c >> (8 * j));
    enc(k, a, s);
    for (j = 0; j < 16 && i + j < len; j++) out[i + j] = in[i + j] ^ s[j];
  }
}

static void ref_ccm(const aes *k, const unsigned char *nonce, const unsigned char *aad, int alen,
                    const unsigned char *in, int len, unsigned char *out) {
  unsigned char b[16], x[16], a0[16], hdr[6]; int i, n, pos;
  b[0] = (unsigned char)((alen ? 64 : 0) + 8 * ((16 - 2) / 2) + (3 - 1));
  memcpy(b + 1, nonce, 12); b[13] = (unsigned char)(len >> 16); b[14] = (unsigned char)(len >> 8); b[15] = (unsigned char)len;
  enc(k, b, x);
  if (alen) {
    if (alen < 0xff00) { hdr[0] = (unsigned char)(alen >> 8); hdr[1] = (unsigned char)alen; n = 2; }
    else { hdr[0] = 0xff; hdr[1] = 0xfe; for (i = 0; i < 4; i++) hdr[2 + i] = (unsigned char)(alen >> (24 - 8 * i)); n = 6; }
    for (i = 0; i < n + alen; i++) {
      x[i % 16] ^= i < n ? hdr[i] : aad[i - n];
      if (i % 16 == 15 || i == n + alen - 1) enc(k, x, x);
    }
  }
  for (pos = 0; pos < len; pos += 16) { xor_into(x, in + pos, len - pos < 16 ? len - pos : 16); enc(k, x, x); }
  memset(a0, 0, 16); a0[0] = 3 - 1; memcpy(a0 + 1, nonce, 12);
  ref_ctr(k, a0, 3, 1, in, out, len);
  ref_ctr(k, a0, 3, 0, x, out + len, 16);
}

static void ghash_block(unsigned char y[16], const unsigned char h[16]) {   /* y = y * h */
  unsigned char z[16], v[16]; int i, j;
  memset(z, 0, 16); memcpy(v, h, 16);
  for (i = 0; i < 128; i++) {
    int carry = v[15] & 1;
    if ((y[i / 8] >> (7 - i % 8)) & 1) xor_into(z, v, 16);
    for (j = 15; j > 0; j--) v[j] = (unsigned char)((v[j] >> 1) | (v[j - 1] << 7));
    v[0] >>= 1; if (carry) v[0] ^= 0xe1;
  }
  memcpy(y, z, 16);
}
static void ghash(unsigned char y[16], const unsigned char h[16], const unsigned char *d, int len) {
  int pos; for (pos = 0; pos < len; pos += 16) { xor_into(y, d + pos, len - pos < 16 ? len - pos : 16); ghash_block(y, h); }
}
static void ref_gcm(const aes *k, const unsigned char *nonce, const unsigned char *aad, int alen,
                    const unsigned char *in, int len, unsigned char *out) {
  unsigned char h[16] = {0}, j0[16] = {0}, y[16] = {0}, l[16] = {0}; int i;
  enc(k, h, h); memcpy(j0, nonce, 12);
  ref_ctr(k, j0, 4, 2, in, out, len);
  ghash(y, h, aad, alen); ghash(y, h, out, len);
  for (i = 0; i < 8; i++) { l[7 - i] = (unsigned char)(((uint64_t)alen * 8) >> (8 * i)); l[15 - i] = (unsigned char)(((uint64_t)len * 8) >> (8 * i)); }
  ghash(y, h, l, 16);
  ref_ctr(k, j0, 4, 1, y, out + len, 16);
}

/* ---- the library against them ---- */
typedef int crypt_t(const unsigned char *, const unsigned char *, const unsigned char *, intptr_t, intptr_t,
                    const unsigned char *, intptr_t, intptr_t, unsigned char *, intptr_t);
typedef void ref_t(const aes *, const unsigned char *, const unsigned char *, int, const unsigned char *, int, unsigned char *);
static const struct { const char *name; int kl; crypt_t *seal, *open; ref_t *ref; } alg[4] = {
  {"ccm", 16, rktcrypto_aes128ccm_seal, rktcrypto_aes128ccm_open, ref_ccm},
  {"ccm", 32, rktcrypto_aes256ccm_seal, rktcrypto_aes256ccm_open, ref_ccm},
  {"gcm", 16, rktcrypto_aes128gcm_seal, rktcrypto_aes128gcm_open, ref_gcm},
  {"gcm", 32, rktcrypto_aes256gcm_seal, rktcrypto_aes256gcm_open, ref_gcm}};

static unsigned char aad[MAXAAD + OFF], in[MAXLEN + OFF], want[MAXLEN + 16], buf[MAXLEN + 16 + OFF];

static void check(int a, const unsigned char *key, const unsigned char *nonce, int ao, int alen, int io, int oo, int len) {
  int kl = alg[a].kl, i; aes k;
  char what[40];
#define FAIL_IF(c, w) do { if (c) { snprintf(what, sizeof what, "%s %s", alg[a].name, w); fail(what, kl, alen, len); } } while (0)
  k.nr = rktcrypto_aes_expand_key(key, kl, k.rk);
  alg[a].ref(&k, nonce, aad + ao, alen, in + io, len, want);
  memset(buf, 0, sizeof buf);
  FAIL_IF(!alg[a].seal(key, nonce, aad, ao, ao + alen, in, io, io + len, buf, oo) || memcmp(buf + oo, want, (size_t)len + 16), "seal");
  printf("%s %d ", alg[a].name, kl); for (i = 0; i < len + 16; i++) printf("%02x", buf[oo + i]); printf("\n");
  memset(buf, 0, sizeof buf);
  FAIL_IF(!alg[a].open(key, nonce, aad, ao, ao + alen, want, 0, len + 16, buf, oo) || memcmp(buf + oo, in + io, (size_t)len), "open");
  memcpy(buf + oo, in + io, (size_t)len);
  FAIL_IF(!alg[a].seal(key, nonce, aad, ao, ao + alen, buf, oo, oo + len, buf, oo) || memcmp(buf + oo, want, (size_t)len + 16), "seal in place");
  memcpy(buf + oo, want, (size_t)len + 16);
  FAIL_IF(!alg[a].open(key, nonce, aad, ao, ao + alen, buf, oo, oo + len + 16, buf, oo) || memcmp(buf + oo, in + io, (size_t)len), "open in place");
  i = len + (int)(rnd() % 16);
  want[i] ^= (unsigned char)(1 << (rnd() % 8));
  FAIL_IF(alg[a].open(key, nonce, aad, ao, ao + alen, want, 0, len + 16, buf, oo), "open with a changed tag");
}

/* key = 00 01 .., nonce = a0 a1 .., aad = 20 bytes 50 51 .., message = 35 bytes 80 81 ..;
   the output was computed with OpenSSL */
static const char *const fixed[4] = {
  "2e32ea5221ba4c065a4f8a7616bd576cdb66bd5a251e4c97174eaa9739b1765a8c4eca82d41e0c8c88015b6aa77e51e0eb75d4",
  "ef15c0d3147960e3c2d1a2a9eb023c5ea45521d62a2beedf673b5f1d264a04944e1f0b2e20632450ecbff66ca029db67dd88e1",
  "2a07ba38fa0cb58d02f13f8bca9f3eefc37fb19b1782ab38bd89eb00de1011373a02e7905e02838c7e5314911f317955da197f",
  "6699feaec14e8438eaec0d588bf74e51e03dcb830622d4fb0497bc1de336eb9e72d7e52913e78bf090cd290791feb3296b249e"};
static void hex(char *s, const unsigned char *b, int n) { int i; for (i = 0; i < n; i++) sprintf(s + 2 * i, "%02x", b[i]); }

int main(void) {
  static const unsigned char fips[2][16] = {   /* FIPS 197, appendix C.1 and C.3 */
    {0x69,0xc4,0xe0,0xd8,0x6a,0x7b,0x04,0x30,0xd8,0xcd,0xb7,0x80,0x70,0xb4,0xc5,0x5a},
    {0x8e,0xa2,0xb7,0xca,0x51,0x67,0x45,0xbf,0xea,0xfc,0x49,0x90,0x4b,0x49,0x60,0x89}};
  unsigned char key[32], nonce[12], b[16], o[51], a20[20], m[35]; int t, i, a, ao, io, oo; char s[103]; aes k;
  for (i = 0; i < 32; i++) key[i] = (unsigned char)i;
  for (i = 0; i < 12; i++) nonce[i] = (unsigned char)(0xa0 + i);
  for (i = 0; i < 20; i++) a20[i] = (unsigned char)(0x50 + i);
  for (i = 0; i < 35; i++) m[i] = (unsigned char)(0x80 + i);
  for (i = 0; i < 2; i++) {
    int j; for (j = 0; j < 16; j++) b[j] = (unsigned char)(0x11 * j);
    k.nr = rktcrypto_aes_expand_key(key, i ? 32 : 16, k.rk); enc(&k, b, b);
    if (memcmp(b, fips[i], 16)) fail("FIPS 197 vector", i ? 32 : 16, 0, 16);
  }
  for (a = 0; a < 4; a++) {
    k.nr = rktcrypto_aes_expand_key(key, alg[a].kl, k.rk);
    alg[a].ref(&k, nonce, a20, 20, m, 35, o); hex(s, o, 51);
    if (strcmp(s, fixed[a])) fail("fixed vector, definition", alg[a].kl, 20, 35);
    if (!alg[a].seal(key, nonce, a20, 0, 20, m, 0, 35, o, 0)) fail("fixed vector, refused", alg[a].kl, 20, 35);
    hex(s, o, 51); if (strcmp(s, fixed[a])) fail("fixed vector, library", alg[a].kl, 20, 35);
  }

  fill(aad, sizeof aad);
  for (t = 0; t < 3000; t++) {
    /* mostly short; some past 256 blocks, where the second byte of the counter changes */
    int len = (int)(rnd() % (t % 40 ? 700 : MAXLEN + 1)), alen = t % 3 ? (int)(rnd() % 90) : 0;
    if (t % 500 == 0) alen = 0xff00 - 2 + (int)(rnd() % 4);   /* the length of the aad takes 6 bytes from ff00 */
    fill(key, 32); fill(nonce, 12); fill(in, len + OFF);
    /* one draw per statement: the order in which arguments are evaluated is unspecified */
    ao = (int)(rnd() % OFF); io = (int)(rnd() % OFF); oo = (int)(rnd() % OFF);
    check(t % 4, key, nonce, ao, alen, io, oo, len);
  }
  /* every length up to a few blocks, and the lengths of the aad around ff00 */
  for (a = 0; a < 4; a++) {
    for (t = 0; t <= 130; t++) check(a, key, nonce, 0, t % 35, 0, 0, t);
    for (t = 0xff00 - 1; t <= 0xff00 + 1; t++) check(a, key, nonce, 0, t, 0, 0, 33);
  }
  puts(bad ? "FAILURES" : "ALL PASS");
  return bad != 0;
}
