/* Inputs that a caller or a peer controls and that used to reach a fixed-size buffer, a
   loop bound or an index without a check. Each case calls a public entry point with such
   an input and requires a plain failure (or, where the function returns nothing, a
   return). Run it under AddressSanitizer to see reads and writes out of bounds that a
   plain build survives:

     cc -fsanitize=address,undefined -g -O1 -I. -o /tmp/t asm/tests/test_untrusted_inputs.c librktcrypto.a

   Cases:
     der      malformed certificates and CMS messages for rktcrypto_x509_verify_selfsigned
              and rktcrypto_cms_verify, and every prefix of each
     aeskey   AES-CBC/CTR/CMAC/GMAC with a key length that AES does not have
     digest   an incremental digest context with position fields out of range, and a
              BLAKE3 context with a chunk count out of range
     argon2   lane and cost parameters outside RFC 9106
     xkey     an expanded AEAD key with another round count
     scrypt   r * p beyond RFC 7914
     kdf      HKDF and the SP 800 KDFs with an unknown algorithm or a pure XOF
     bnmod    a modulus for which the quotient digit estimate does not fit a limb
     offcurve ECDSA verification with a public key that is not a point of the curve
     ecdh     brainpool ECDH with a point of another curve
     inplace  AEAD open with the output over the ciphertext

   Prints "ALL PASS" or "FAILURES" and exits nonzero on a failure. */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "rktcrypto.h"
#include "rktcrypto_cipher.h"
#include "rktcrypto_bn.h"
#include "rktcrypto_ffc.h"
#include "rktcrypto_digest.h"

static int fails = 0;
#define CHECK(c, ...) do { if (!(c)) { fails++; printf("FAIL: " __VA_ARGS__); printf("\n"); } } while (0)

/* ---------------- DER construction ---------------- */
typedef struct { unsigned char *p; size_t n; } bytes;
static bytes cat(int count, ...);
#include <stdarg.h>
static bytes mk(const unsigned char *d, size_t n) { bytes b; b.p = malloc(n ? n : 1); memcpy(b.p, d, n); b.n = n; return b; }
static bytes fill(unsigned char v, size_t n) { bytes b; b.p = malloc(n ? n : 1); memset(b.p, v, n); b.n = n; return b; }
static bytes cat(int count, ...) {
  va_list ap; bytes r; int i; r.p = malloc(1); r.n = 0;
  va_start(ap, count);
  for (i = 0; i < count; i++) { bytes b = va_arg(ap, bytes); r.p = realloc(r.p, r.n + b.n + 1); memcpy(r.p + r.n, b.p, b.n); r.n += b.n; free(b.p); }
  va_end(ap);
  return r;
}
static bytes tlv(int tag, bytes c) {
  unsigned char h[4]; size_t hn;
  h[0] = (unsigned char)tag;
  if (c.n < 0x80) { h[1] = (unsigned char)c.n; hn = 2; }
  else if (c.n < 0x100) { h[1] = 0x81; h[2] = (unsigned char)c.n; hn = 3; }
  else { h[1] = 0x82; h[2] = (unsigned char)(c.n >> 8); h[3] = (unsigned char)c.n; hn = 4; }
  return cat(2, mk(h, hn), c);
}
static bytes empty(void) { return mk((const unsigned char *)"", 0); }
static bytes seq0(void) { return tlv(0x30, empty()); }
static const unsigned char OID_RSA_SHA256[] = {0x2a,0x86,0x48,0x86,0xf7,0x0d,0x01,0x01,0x0b};
static const unsigned char OID_ECDSA_SHA256[] = {0x2a,0x86,0x48,0xce,0x3d,0x04,0x03,0x02};
static bytes oid(int ec) { return tlv(6, ec ? mk(OID_ECDSA_SHA256, sizeof OID_ECDSA_SHA256) : mk(OID_RSA_SHA256, sizeof OID_RSA_SHA256)); }
static bytes bits(bytes c) { return tlv(3, cat(2, fill(0, 1), c)); }
static bytes cert(int ec, bytes spk, bytes sig) {
  bytes tbs = tlv(0x30, cat(6, tlv(2, fill(1, 1)), tlv(0x30, oid(ec)), seq0(), seq0(), seq0(),
                            tlv(0x30, cat(2, seq0(), bits(spk)))));
  return tlv(0x30, cat(3, tbs, tlv(0x30, oid(ec)), bits(sig)));
}
static bytes rsa_key(size_t nlen) {
  static const unsigned char e[] = {1, 0, 1};
  return tlv(0x30, cat(2, tlv(2, cat(2, fill(0, 1), fill(0xc1, nlen))), tlv(2, mk(e, 3))));
}
static bytes ec_point(void) { return cat(2, fill(4, 1), fill(0x11, 64)); }
static bytes ec_sig(size_t rlen) { return tlv(0x30, cat(2, tlv(2, fill(0x41, rlen)), tlv(2, fill(1, 1)))); }
static bytes cms(bytes c, int ec, bytes sig) {
  static const unsigned char o[] = {0x2a};
  bytes eci = tlv(0x30, cat(2, tlv(6, mk(o, 1)), tlv(0xA0, tlv(4, mk((const unsigned char *)"content", 7)))));
  bytes si = tlv(0x30, cat(5, tlv(2, fill(1, 1)), seq0(), seq0(), tlv(0x30, oid(ec)), tlv(4, sig)));
  bytes sd = tlv(0x30, cat(5, tlv(2, fill(1, 1)), tlv(0x31, empty()), eci, tlv(0xA0, c), tlv(0x31, si)));
  return tlv(0x30, cat(2, tlv(6, mk(o, 1)), tlv(0xA0, sd)));
}
/* one call on a heap copy of exactly the input's size */
static int call_der(int is_cms, const unsigned char *d, size_t n) {
  unsigned char *b = malloc(n ? n : 1); int r;
  memcpy(b, d, n);
  r = is_cms ? rktcrypto_cms_verify(b, (intptr_t)n) : rktcrypto_x509_verify_selfsigned(b, (intptr_t)n);
  free(b);
  return r;
}
static void der_case(const char *name, int is_cms, bytes in) {
  size_t k;
  CHECK(call_der(is_cms, in.p, in.n) == 0, "der %s accepted", name);
  for (k = 0; k < in.n; k++) CHECK(call_der(is_cms, in.p, k) == 0, "der %s prefix %lu accepted", name, (unsigned long)k);
  free(in.p);
}
static void test_der(void) {
  der_case("one byte", 0, fill(0x30, 1));
  der_case("ecdsa r of 200 bytes", 0, cert(1, ec_point(), ec_sig(200)));
  der_case("ecdsa r of 33 bytes", 0, cert(1, ec_point(), ec_sig(33)));
  der_case("rsa modulus of 16 bytes", 0, cert(0, rsa_key(16), fill(0x22, 16)));
  der_case("rsa modulus of 127 bytes", 0, cert(0, rsa_key(127), fill(0x22, 127)));
  der_case("rsa modulus of 600 bytes", 0, cert(0, rsa_key(600), fill(0x22, 600)));
  der_case("rsa modulus of 1400 bytes", 0, cert(0, rsa_key(1400), fill(0x22, 1400)));
  der_case("rsa signature shorter than the modulus", 0, cert(0, rsa_key(256), fill(0x22, 4)));
  der_case("rsa signature longer than the modulus", 0, cert(0, rsa_key(256), fill(0x22, 300)));
  der_case("empty signature bit string", 0, tlv(0x30, cat(3, tlv(0x30, empty()), tlv(0x30, oid(0)), tlv(3, empty()))));
  der_case("cms ecdsa r of 200 bytes", 1, cms(cert(1, ec_point(), empty()), 1, ec_sig(200)));
  der_case("cms rsa modulus of 600 bytes", 1, cms(cert(0, rsa_key(600), empty()), 0, fill(0x22, 600)));
  der_case("cms rsa modulus of 16 bytes", 1, cms(cert(0, rsa_key(16), empty()), 0, fill(0x22, 16)));
  der_case("cms rsa signature shorter than the modulus", 1, cms(cert(0, rsa_key(256), empty()), 0, fill(0x22, 4)));
  /* a certificate set whose length runs past the SignedData */
  { static const unsigned char o[] = {0x2a}; static const unsigned char bad[] = {0xA0, 0x82, 0x7f, 0xff, 0x30, 0x00};
    bytes eci = tlv(0x30, cat(2, tlv(6, mk(o, 1)), tlv(0xA0, tlv(4, mk((const unsigned char *)"content", 7)))));
    bytes sd = tlv(0x30, cat(4, tlv(2, fill(1, 1)), tlv(0x31, empty()), eci, mk(bad, sizeof bad)));
    der_case("cms certificate set with a bad length", 1, tlv(0x30, cat(2, tlv(6, mk(o, 1)), tlv(0xA0, sd)))); }
}

/* ---------------- symmetric ---------------- */
static void test_aeskey(void) {
  static const intptr_t lens[] = {0, 1, 15, 17, 31, 33, 40, 64, 240, 241, 1000};
  unsigned char key[1024], iv[16], in[64], out[64], tag[16]; size_t i, j;
  memset(key, 7, sizeof key); memset(iv, 0, sizeof iv); memset(in, 9, sizeof in);
  for (i = 0; i < sizeof lens / sizeof lens[0]; i++) {
    memset(out, 0xaa, sizeof out); rktcrypto_aes_cbc_decrypt(key, lens[i], iv, in, out, 64);
    for (j = 0; j < 64; j++) if (out[j]) break;
    CHECK(j == 64, "aes_cbc_decrypt with a %ld-byte key wrote data", (long)lens[i]);
    memset(out, 0xaa, sizeof out); rktcrypto_aes_cbc_encrypt(key, lens[i], iv, in, out, 64);
    for (j = 0; j < 64; j++) if (out[j]) break;
    CHECK(j == 64, "aes_cbc_encrypt with a %ld-byte key wrote data", (long)lens[i]);
    memset(out, 0xaa, sizeof out); rktcrypto_aes_ctr(key, lens[i], iv, in, out, 64);
    for (j = 0; j < 64; j++) if (out[j]) break;
    CHECK(j == 64, "aes_ctr with a %ld-byte key wrote data", (long)lens[i]);
    memset(tag, 0xaa, sizeof tag); rktcrypto_aes_cmac(key, lens[i], in, 64, tag);
    for (j = 0; j < 16; j++) if (tag[j]) break;
    CHECK(j == 16, "aes_cmac with a %ld-byte key wrote a tag", (long)lens[i]);
    memset(tag, 0xaa, sizeof tag); rktcrypto_aes_gmac(key, lens[i], iv, in, 64, tag);
    for (j = 0; j < 16; j++) if (tag[j]) break;
    CHECK(j == 16, "aes_gmac with a %ld-byte key wrote a tag", (long)lens[i]);
  }
  /* the three real key lengths still round-trip */
  { static const intptr_t ok[] = {16, 24, 32}; unsigned char ct[64], pt[64];
    for (i = 0; i < 3; i++) { rktcrypto_aes_cbc_encrypt(key, ok[i], iv, in, ct, 64); rktcrypto_aes_cbc_decrypt(key, ok[i], iv, ct, pt, 64);
      CHECK(memcmp(pt, in, 64) == 0, "aes_cbc round trip with a %ld-byte key", (long)ok[i]); } }
}
static void test_digest(void) {
  int alg; intptr_t off; static const intptr_t vals[] = {-1, -4096, 65, 129, 1025, 0x7fffffff0000};
  for (alg = 1; alg <= 19; alg++) {
    intptr_t cs = rktcrypto_digest_ctx_size(alg), ds = rktcrypto_digest_size(alg), ol = ds > 0 ? ds : 32;
    unsigned char *ctx = malloc(cs), *data = malloc(2000), out[64]; size_t v; int f;
    memset(data, 7, 2000);
    /* every byte the same value: returns, whatever it returns */
    for (f = 0; f < 256; f += 51) { memset(ctx, f, cs); rktcrypto_digest_update(alg, ctx, cs, data, 0, 300);
                                    memset(ctx, f, cs); rktcrypto_digest_final(alg, ctx, cs, out, 0, ol); }
    /* one word of a live context overwritten */
    for (off = 0; off + 8 <= cs; off += 8)
      for (v = 0; v < sizeof vals / sizeof vals[0]; v++) {
        rktcrypto_digest_init(alg, ctx, cs, ol); rktcrypto_digest_update(alg, ctx, cs, data, 0, 3);
        memcpy(ctx + off, &vals[v], 8);
        if (rktcrypto_digest_update(alg, ctx, cs, data, 0, 2000)) rktcrypto_digest_final(alg, ctx, cs, out, 0, ol);
      }
    free(ctx); free(data);
  }
  /* the position of a SHA-3 context: an error, not a use as an index */
  { unsigned char ctx[RKTCRYPTO_DIGEST_CTX_MAXSIZE]; intptr_t cs = rktcrypto_digest_ctx_size(RKTCRYPTO_SHA3_256), pos = 0x7fffffff0000;
    unsigned char out[32];
    rktcrypto_digest_init(RKTCRYPTO_SHA3_256, ctx, cs, 32); memcpy(ctx + 208, &pos, 8);
    CHECK(rktcrypto_digest_update(RKTCRYPTO_SHA3_256, ctx, cs, (const unsigned char *)"x", 0, 1) == 0, "sha3 update with a bad position accepted");
    CHECK(rktcrypto_digest_final(RKTCRYPTO_SHA3_256, ctx, cs, out, 0, 32) == 0, "sha3 final with a bad position accepted"); }
  /* a BLAKE3 context whose chunk count and stack length agree with each other: with the
     set bits at the top of the count, the third chunk from here would be pushed past the
     end of the stack */
  { unsigned char ctx[RKTCRYPTO_DIGEST_CTX_MAXSIZE], out[32], *data = malloc(5000); rktcrypto_blake3_ctx_t b;
    intptr_t cs = rktcrypto_digest_ctx_size(RKTCRYPTO_BLAKE3); size_t i;
    static const struct { uint64_t count; int len; int ok; } cases[] = {
      { 0xFFFFFFFFFFFFFC00ull, 54, 0 },          /* 54 set bits, from bit 10 up */
      { 0xFFFFFFFFFFFFFFFFull, 64, 0 },
      { (uint64_t)1 << 54, 1, 0 },               /* the first count that is out of range */
      { ((uint64_t)1 << 63) | 1, 2, 0 },
      { ((uint64_t)1 << 54) - 8, 51, 1 },        /* in range, also after the 4 chunks added here */
      { 3, 2, 1 } };
    memset(data, 7, 5000);
    for (i = 0; i < sizeof cases / sizeof cases[0]; i++) {
      rktcrypto_digest_init(RKTCRYPTO_BLAKE3, ctx, cs, 32);
      memcpy(&b, ctx, sizeof b); b.chunk_counter = cases[i].count; b.cv_stack_len = (uint8_t)cases[i].len; memcpy(ctx, &b, sizeof b);
      CHECK(rktcrypto_digest_update(RKTCRYPTO_BLAKE3, ctx, cs, data, 0, 5000) == cases[i].ok,
            "blake3 update with chunk count %llx and %d stack entries: expected %d", (unsigned long long)cases[i].count, cases[i].len, cases[i].ok);
      CHECK(rktcrypto_digest_final(RKTCRYPTO_BLAKE3, ctx, cs, out, 0, 32) == cases[i].ok,
            "blake3 final with chunk count %llx and %d stack entries: expected %d", (unsigned long long)cases[i].count, cases[i].len, cases[i].ok);
    }
    free(data); }
  /* the keyed and derive-key contexts of BLAKE3 */
  { static const unsigned char key[33] = "whats the Elvish word for friend"; static const int modes[] = {RKTCRYPTO_BLAKE3_MODE_KEYED, RKTCRYPTO_BLAKE3_MODE_DERIVE_KEY};
    static const uint32_t badflags[] = {RKTCRYPTO_BLAKE3_DERIVE_KEY_CONTEXT, 0x80, 0x30, 0x50, 0xffffffffu};
    unsigned char ctx[RKTCRYPTO_DIGEST_CTX_MAXSIZE], out[32], *data = malloc(2000); rktcrypto_blake3_ctx_t b;
    intptr_t cs = rktcrypto_digest_ctx_size(RKTCRYPTO_BLAKE3); size_t m, v, i;
    memset(data, 7, 2000);
    for (m = 0; m < 2; m++) {
      /* one word of a live context overwritten: returns, whatever it returns */
      for (off = 0; off + 8 <= cs; off += 8)
        for (v = 0; v < sizeof vals / sizeof vals[0]; v++) {
          rktcrypto_blake3_init(ctx, cs, modes[m], key, 0, 32); rktcrypto_digest_update(RKTCRYPTO_BLAKE3, ctx, cs, data, 0, 3);
          memcpy(ctx + off, &vals[v], 8);
          if (rktcrypto_digest_update(RKTCRYPTO_BLAKE3, ctx, cs, data, 0, 2000)) rktcrypto_digest_final(RKTCRYPTO_BLAKE3, ctx, cs, out, 0, 32);
        }
      /* a mode flag that no context has */
      for (i = 0; i < sizeof badflags / sizeof badflags[0]; i++) {
        CHECK(rktcrypto_blake3_init(ctx, cs, modes[m], key, 0, 32) == 1, "blake3 init in mode %d refused", modes[m]);
        memcpy(&b, ctx, sizeof b); b.flags = badflags[i]; memcpy(ctx, &b, sizeof b);
        CHECK(rktcrypto_digest_update(RKTCRYPTO_BLAKE3, ctx, cs, data, 0, 2000) == 0, "blake3 update with the mode flag %x accepted", (unsigned)badflags[i]);
        CHECK(rktcrypto_digest_final(RKTCRYPTO_BLAKE3, ctx, cs, out, 0, 32) == 0, "blake3 final with the mode flag %x accepted", (unsigned)badflags[i]);
      }
    }
    /* arguments of rktcrypto_blake3_init */
    CHECK(rktcrypto_blake3_init(ctx, cs, RKTCRYPTO_BLAKE3_MODE_KEYED, key, 0, 0) == 0, "blake3 keyed init with an empty key accepted");
    CHECK(rktcrypto_blake3_init(ctx, cs, RKTCRYPTO_BLAKE3_MODE_KEYED, key, 0, 31) == 0, "blake3 keyed init with a 31-byte key accepted");
    CHECK(rktcrypto_blake3_init(ctx, cs, RKTCRYPTO_BLAKE3_MODE_KEYED, key, 0, 33) == 0, "blake3 keyed init with a 33-byte key accepted");
    CHECK(rktcrypto_blake3_init(ctx, cs, RKTCRYPTO_BLAKE3_MODE_KEYED, key, 1, 33) == 1, "blake3 keyed init with a key at an offset refused");
    CHECK(rktcrypto_blake3_init(ctx, cs, 0, key, 0, 32) == 0, "blake3 init with mode 0 accepted");
    CHECK(rktcrypto_blake3_init(ctx, cs, 3, key, 0, 32) == 0, "blake3 init with mode 3 accepted");
    CHECK(rktcrypto_blake3_init(ctx, cs - 1, RKTCRYPTO_BLAKE3_MODE_KEYED, key, 0, 32) == 0, "blake3 init with a short context accepted");
    CHECK(rktcrypto_blake3_init(ctx, cs, RKTCRYPTO_BLAKE3_MODE_DERIVE_KEY, key, 8, 4) == 0, "blake3 init with end before start accepted");
    CHECK(rktcrypto_blake3_init(ctx, cs, RKTCRYPTO_BLAKE3_MODE_DERIVE_KEY, key, 0, 0) == 1, "blake3 derive-key init with an empty context string refused");
    free(data); }
}
static void test_argon2(void) {
  unsigned char out[32];
  static const intptr_t ps[] = {0, -1, (intptr_t)1 << 24, (intptr_t)1 << 29, (intptr_t)1 << 30, (intptr_t)1 << 32};
  size_t i;
  for (i = 0; i < sizeof ps / sizeof ps[0]; i++)
    CHECK(rktcrypto_argon2id((const unsigned char *)"pw", 2, (const unsigned char *)"saltsaltsaltsalt", 16, 0, 0, 0, 0, 1, 64, ps[i], out, 32) == 0,
          "argon2id with parallelism %ld accepted", (long)ps[i]);
  CHECK(rktcrypto_argon2id((const unsigned char *)"pw", 2, (const unsigned char *)"saltsaltsaltsalt", 16, 0, 0, 0, 0, (intptr_t)1 << 32, 64, 1, out, 32) == 0, "argon2id with 2^32 passes accepted");
  CHECK(rktcrypto_argon2id((const unsigned char *)"pw", 2, (const unsigned char *)"saltsaltsaltsalt", 16, 0, 0, 0, 0, 1, 64, 1, out, 3) == 0, "argon2id with a 3-byte tag accepted");
  CHECK(rktcrypto_argon2id((const unsigned char *)"pw", 2, (const unsigned char *)"saltsaltsaltsalt", 16, 0, 0, 0, 0, 1, 64, 1, out, 32) == 1, "argon2id with small parameters failed");
}
static void test_xkey(void) {
  static const int algs[] = {RKTCRYPTO_AEAD_AES128_CCM, RKTCRYPTO_AEAD_AES256_CCM, RKTCRYPTO_AEAD_AES128_GCM, RKTCRYPTO_AEAD_AES256_GCM};
  static const unsigned int nrs[] = {0, 1, 9, 11, 12, 13, 15, 255, 0x0fffffffu, 0xffffffffu};
  unsigned char key[32], nonce[12], pt[64], out[128]; size_t a, i;
  memset(key, 1, sizeof key); memset(nonce, 0, sizeof nonce); memset(pt, 2, sizeof pt);
  for (a = 0; a < 4; a++) {
    intptr_t xs = rktcrypto_aead_expanded_key_size(algs[a]), ks = rktcrypto_aead_key_size(algs[a]);
    unsigned char *xk = malloc(xs);
    for (i = 0; i < sizeof nrs / sizeof nrs[0]; i++) {
      CHECK(rktcrypto_aead_expand_key(algs[a], key, ks, xk, xs) == 1, "expand_key alg %d", algs[a]);
      memcpy(xk + 8, &nrs[i], 4);
      CHECK(rktcrypto_aead_seal(algs[a], xk, xs, nonce, 12, pt, 0, 0, pt, 0, 64, out, 0) == 0, "seal alg %d with round count %u accepted", algs[a], nrs[i]);
      CHECK(rktcrypto_aead_open(algs[a], xk, xs, nonce, 12, pt, 0, 0, pt, 0, 64, out, 0) == 0, "open alg %d with round count %u accepted", algs[a], nrs[i]);
    }
    free(xk);
  }
}
static void test_scrypt(void) {
  unsigned char dk[32];
  CHECK(rktcrypto_scrypt((const unsigned char *)"pw", 2, (const unsigned char *)"salt", 4, 2, 1u << 28, 1u << 29, dk, 32) == 0, "scrypt r=2^28 p=2^29 accepted");
  CHECK(rktcrypto_scrypt((const unsigned char *)"pw", 2, (const unsigned char *)"salt", 4, 2, 1u << 15, 1u << 15, dk, 32) == 0, "scrypt r*p=2^30 accepted");
  CHECK(rktcrypto_scrypt((const unsigned char *)"pw", 2, (const unsigned char *)"salt", 4, 16, 1, 1, dk, 32) == 1, "scrypt with small parameters failed");
}
static void test_kdf(void) {
  static const int bad[] = {0, -1, 9999, RKTCRYPTO_SHAKE128, RKTCRYPTO_SHAKE256};
  unsigned char out[64], prk[64]; size_t i;
  for (i = 0; i < sizeof bad / sizeof bad[0]; i++) {
    CHECK(rktcrypto_hkdf(bad[i], (const unsigned char *)"ikm", 3, 0, 0, 0, 0, out, 32) == 0, "hkdf alg %d accepted", bad[i]);
    CHECK(rktcrypto_hkdf_expand(bad[i], prk, 32, 0, 0, out, 32) == 0, "hkdf_expand alg %d accepted", bad[i]);
    CHECK(rktcrypto_kbkdf_hmac(bad[i], (const unsigned char *)"key", 3, (const unsigned char *)"l", 1, (const unsigned char *)"c", 1, out, 32) == 0, "kbkdf alg %d accepted", bad[i]);
    CHECK(rktcrypto_sskdf(bad[i], (const unsigned char *)"z", 1, 0, 0, out, 32) == 0, "sskdf alg %d accepted", bad[i]);
    CHECK(rktcrypto_x963kdf(bad[i], (const unsigned char *)"z", 1, 0, 0, out, 32) == 0, "x963kdf alg %d accepted", bad[i]);
    rktcrypto_hkdf_extract(bad[i], (const unsigned char *)"ikm", 3, 0, 0, prk);   /* returns */
  }
  CHECK(rktcrypto_hkdf(RKTCRYPTO_SHA256, (const unsigned char *)"ikm", 3, 0, 0, 0, 0, out, 32) == 1, "hkdf sha256 failed");
}

/* ---------------- public key ---------------- */
static void test_bnmod(void) {
  /* (B-1)*B^2 mod (B^2-1) = B-1, with B = 2^64: the top limbs of the remainder and of the divisor are equal */
  BN a, m, r; unsigned char ab[24], mb[16], rb[16], want[16];
  memset(ab, 0, sizeof ab); memset(ab, 0xff, 8); memset(mb, 0xff, sizeof mb);
  memset(want, 0, sizeof want); memset(want + 8, 0xff, 8);
  bn_from_be(&a, ab, 24); bn_from_be(&m, mb, 16); bn_mod(&r, &a, &m); bn_to_be(rb, 16, &r);
  CHECK(memcmp(rb, want, 16) == 0, "bn_mod (B-1)*B^2 mod (B^2-1)");
  /* through a public entry point: 2^x mod an odd p is never 0 */
  { unsigned char p[33], g[1] = {2}, priv[64], pub[33]; intptr_t privlen = 0; int i, z = 1;
    memset(p, 0, sizeof p); p[0] = 1; p[32] = 1; p[32 - 8] = 2;   /* 2^256 + 2^65 + 1 */
    if (rktcrypto_dh_keygen(p, 33, g, 1, 128, priv, &privlen, pub)) { for (i = 0; i < 33; i++) if (pub[i]) z = 0; CHECK(!z, "dh_keygen gave a zero public value"); } }
}
static const unsigned char N256[32]={0xff,0xff,0xff,0xff,0x00,0x00,0x00,0x00,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xbc,0xe6,0xfa,0xad,0xa7,0x17,0x9e,0x84,0xf3,0xb9,0xca,0xc2,0xfc,0x63,0x25,0x51};
static const unsigned char N384[48]={0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xc7,0x63,0x4d,0x81,0xf4,0x37,0x2d,0xdf,0x58,0x1a,0x0d,0xb2,0x48,0xb0,0xa7,0x7a,0xec,0xec,0x19,0x6a,0xcc,0xc5,0x29,0x73};
static void inv(BN *r, const BN *a, const BN *n) { BN e, two; bn_set_u64(&two, 2); bn_sub(&e, n, &two); bn_modexp_public(r, a, &e, n); }
static void mulmod(BN *r, const BN *a, const BN *b, const BN *n) { BN t; bn_mul(&t, a, b); bn_mod(r, &t, n); }
/* With the key (0, 0), which is on neither curve, signatures can be made without a private
   key: r = x(k*G), s = z/k, for a k that makes the low window of u2 = r/s zero. None of
   them may verify. Returns the number of candidates tried. */
static int offcurve(int fb, const char *text) {
  unsigned char msg[64], h[64], kb[48], kG[97], sig[96], pub[97]; BN n, z, k, r, s, kinv, sinv, u2; int tries, tried = 0;
  size_t ml = strlen(text); memcpy(msg, text, ml);
  rktcrypto_digest_oneshot(fb == 32 ? RKTCRYPTO_SHA256 : RKTCRYPTO_SHA384, msg, 0, (intptr_t)ml, h, 0, fb);
  bn_from_be(&n, fb == 32 ? N256 : N384, fb); bn_from_be(&z, h, fb); bn_mod(&z, &z, &n);
  memset(pub, 0, sizeof pub); pub[0] = 4;
  for (tries = 1; tries < 3000; tries++) {
    memset(kb, 0, sizeof kb); kb[fb - 1] = (unsigned char)tries; kb[fb - 2] = (unsigned char)(tries >> 8); kb[0] = 0x12;
    if (!(fb == 32 ? rktcrypto_p256_pubkey(kG, kb) : rktcrypto_p384_pubkey(kG, kb))) continue;
    bn_from_be(&k, kb, fb); bn_from_be(&r, kG + 1, fb); bn_mod(&r, &r, &n); if (bn_is_zero(&r)) continue;
    inv(&kinv, &k, &n); mulmod(&s, &z, &kinv, &n); if (bn_is_zero(&s)) continue;
    inv(&sinv, &s, &n); mulmod(&u2, &r, &sinv, &n);
    if (u2.d[0] & (fb == 32 ? 31 : 15)) continue;
    bn_to_be(sig, fb, &r); bn_to_be(sig + fb, fb, &s); tried++;
    CHECK((fb == 32 ? rktcrypto_p256_ecdsa_verify(sig, msg, (intptr_t)ml, pub) : rktcrypto_p384_ecdsa_verify(sig, msg, (intptr_t)ml, pub)) == 0,
          "P-%d signature verified under the key (0, 0)", fb * 8);
  }
  return tried;
}
static void test_offcurve(void) {
  unsigned char priv[66], pub[133], sig[132]; const unsigned char *msg = (const unsigned char *)"message";
  CHECK(offcurve(32, "pay 1000 to mallory") > 0, "no P-256 candidate was tried");
  CHECK(offcurve(48, "pay 1000 to mallory") > 0, "no P-384 candidate was tried");
  /* a real key verifies; the same key with a changed coordinate, or with bits above the
     field size set (P-521 has 7 of them in its first byte), does not */
  memset(priv, 0, sizeof priv); priv[65] = 7;
  CHECK(rktcrypto_p256_pubkey(pub, priv + 34) && rktcrypto_p256_ecdsa_sign(sig, msg, 7, priv + 34), "p256 sign");
  CHECK(rktcrypto_p256_ecdsa_verify(sig, msg, 7, pub) == 1, "p256 verify");
  pub[64] ^= 1; CHECK(rktcrypto_p256_ecdsa_verify(sig, msg, 7, pub) == 0, "p256 verify with a point off the curve");
  CHECK(rktcrypto_p384_pubkey(pub, priv + 18) && rktcrypto_p384_ecdsa_sign(sig, msg, 7, priv + 18), "p384 sign");
  CHECK(rktcrypto_p384_ecdsa_verify(sig, msg, 7, pub) == 1, "p384 verify");
  pub[96] ^= 1; CHECK(rktcrypto_p384_ecdsa_verify(sig, msg, 7, pub) == 0, "p384 verify with a point off the curve");
  CHECK(rktcrypto_p521_pubkey(pub, priv) && rktcrypto_p521_ecdsa_sign(sig, msg, 7, priv), "p521 sign");
  CHECK(rktcrypto_p521_ecdsa_verify(sig, msg, 7, pub) == 1, "p521 verify");
  pub[1] ^= 0x80; CHECK(rktcrypto_p521_ecdsa_verify(sig, msg, 7, pub) == 0, "p521 verify with a coordinate of p or more");
  pub[1] ^= 0x80; pub[132] ^= 1; CHECK(rktcrypto_p521_ecdsa_verify(sig, msg, 7, pub) == 0, "p521 verify with a point off the curve");
}
static void test_ecdh(void) {
  /* brainpoolP256r1: a real public point is accepted; with a changed coordinate it is not */
  unsigned char a[32], b[32], pa[65], pb[65], s1[32], s2[32];
  memset(a, 0, 32); a[31] = 5; memset(b, 0, 32); b[31] = 9;
  CHECK(rktcrypto_brainpoolP256_pubkey(pa, a) && rktcrypto_brainpoolP256_pubkey(pb, b), "brainpool pubkey");
  CHECK(rktcrypto_brainpoolP256_ecdh(s1, a, pb) == 1 && rktcrypto_brainpoolP256_ecdh(s2, b, pa) == 1, "brainpool ecdh with real points failed");
  CHECK(memcmp(s1, s2, 32) == 0, "brainpool ecdh secrets differ");
  pb[64] ^= 1; CHECK(rktcrypto_brainpoolP256_ecdh(s1, a, pb) == 0, "brainpool ecdh with a point off the curve accepted");
}
static void test_inplace(void) {
  static const int algs[] = {RKTCRYPTO_AEAD_CHACHA20_POLY1305, RKTCRYPTO_AEAD_XCHACHA20_POLY1305, RKTCRYPTO_AEAD_AES128_GCM,
                             RKTCRYPTO_AEAD_AES256_GCM, RKTCRYPTO_AEAD_AES128_CCM, RKTCRYPTO_AEAD_AES256_CCM};
  static const intptr_t lens[] = {0, 1, 15, 16, 17, 63, 64, 65, 127, 128, 129, 511, 512, 513, 1024, 1025, 4097};
  static const intptr_t shifts[] = {0, 1, 16, 100};
  unsigned char key[32], nonce[24]; size_t a, l, s; intptr_t i;
  memset(key, 3, sizeof key); memset(nonce, 4, sizeof nonce);
  for (a = 0; a < sizeof algs / sizeof algs[0]; a++) {
    intptr_t ks = rktcrypto_aead_key_size(algs[a]), ns = rktcrypto_aead_nonce_size(algs[a]), ts = rktcrypto_aead_tag_size(algs[a]);
    for (l = 0; l < sizeof lens / sizeof lens[0]; l++) {
      intptr_t n = lens[l];
      unsigned char *pt = malloc(n + 1), *ct = malloc(n + ts), *buf = malloc(n + ts + 200);
      for (i = 0; i < n; i++) pt[i] = (unsigned char)(i * 7 + l);
      CHECK(rktcrypto_aead_seal(algs[a], key, ks, nonce, ns, pt, 0, 0, pt, 0, n, ct, 0) == 1, "seal alg %d len %ld", algs[a], (long)n);
      /* open with the output `shift` bytes after the start of the ciphertext, and before it */
      for (s = 0; s < sizeof shifts / sizeof shifts[0]; s++) {
        intptr_t sh = shifts[s];
        memcpy(buf, ct, n + ts);
        CHECK(rktcrypto_aead_open(algs[a], key, ks, nonce, ns, pt, 0, 0, buf, 0, n + ts, buf, sh) == 1 && memcmp(buf + sh, pt, n) == 0,
              "open alg %d len %ld with the output %ld bytes into the ciphertext", algs[a], (long)n, (long)sh);
        memcpy(buf + sh, ct, n + ts);
        CHECK(rktcrypto_aead_open(algs[a], key, ks, nonce, ns, pt, 0, 0, buf, sh, sh + n + ts, buf, 0) == 1 && memcmp(buf, pt, n) == 0,
              "open alg %d len %ld with the ciphertext %ld bytes into the output", algs[a], (long)n, (long)sh);
        /* seal with the output over the plaintext */
        memcpy(buf + sh, pt, n);
        CHECK(rktcrypto_aead_seal(algs[a], key, ks, nonce, ns, pt, 0, 0, buf, sh, sh + n, buf, 0) == 1 && memcmp(buf, ct, n + ts) == 0,
              "seal alg %d len %ld with the plaintext %ld bytes into the output", algs[a], (long)n, (long)sh);
      }
      free(pt); free(ct); free(buf);
    }
  }
}

int main(void) {
  test_der();
  test_aeskey();
  test_digest();
  test_argon2();
  test_xkey();
  test_scrypt();
  test_kdf();
  test_bnmod();
  test_offcurve();
  test_ecdh();
  test_inplace();
  printf(fails ? "FAILURES: %d\n" : "ALL PASS\n", fails);
  return fails ? 1 : 0;
}
