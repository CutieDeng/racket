/* test_argon2.c -- Argon2id block addressing and tags.
 *
 * Build (from the crypto dir):
 *   cc -O2 -I. -o /tmp/ta asm/tests/test_argon2.c ../build/cs/c/rktcrypto/librktcrypto.a
 *   /tmp/ta
 *
 * The source is included, not linked, to reach the static block_word_offset();
 * BLAKE2b and rktcrypto_secure_clear come from the archive.
 *
 * Cases:
 *   offset   the position of a block in the memory array for block indexes
 *            up to 2^32-1. From block 2^25 on the position in 64-bit words
 *            is 2^32 or more, so it has to be formed in more than 32 bits.
 *            A run that reaches such a block needs 32 GiB or more, so only
 *            the offset arithmetic is exercised here.
 *   tags     the RFC 9106 section 5.3 vector, and tags for several lane and
 *            pass counts with password "password", salt "saltsaltsaltsalt",
 *            no secret, no associated data. Expected bytes for the latter
 *            are from python `cryptography` 49 Argon2id (OpenSSL).
 *
 * Prints "ALL PASS" or "FAILURES" and exits nonzero on a failure. */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "../../rktcrypto_argon2.c"

static int fails = 0;
#define CHECK(c, ...) do { if (!(c)) { fails++; printf("FAIL: " __VA_ARGS__); printf("\n"); } } while (0)

static void test_offset(void) {
  static const uint32_t small[] = {0, 1, 2, 31, 4096, 0x1FFFFFFu};
  size_t i;
  for (i = 0; i < sizeof small / sizeof small[0]; i++)
    CHECK((uint64_t)block_word_offset(small[i]) == (uint64_t)small[i] * 128,
          "word offset of block %lu is %llu", (unsigned long)small[i],
          (unsigned long long)block_word_offset(small[i]));
#if SIZE_MAX > 0xFFFFFFFFu
  {
    static const uint32_t large[] = {0x2000000u, 0x2000001u, 0x3FFFFFFu, 0x4000000u,
                                     0x80000000u, 0xFFFFFFFEu, 0xFFFFFFFFu};
    for (i = 0; i < sizeof large / sizeof large[0]; i++)
      CHECK((uint64_t)block_word_offset(large[i]) == (uint64_t)large[i] * 128,
            "word offset of block %lu is %llu", (unsigned long)large[i],
            (unsigned long long)block_word_offset(large[i]));
    /* consecutive blocks do not overlap across the 2^32-word boundary */
    CHECK(block_word_offset(0x2000000u) - block_word_offset(0x1FFFFFFu) == 128,
          "blocks 2^25-1 and 2^25 are not 128 words apart");
  }
#else
  {
    /* a memory size that the address space cannot hold is a parameter error */
    unsigned char out[32];
    CHECK(rktcrypto_argon2id((const unsigned char *)"password", 8, (const unsigned char *)"saltsaltsaltsalt", 16,
                             0, 0, 0, 0, 1, (intptr_t)(INTPTR_MAX / 1024) + 4, 1, out, 32) == 0,
          "argon2id with a memory size beyond the address space accepted");
  }
#endif
}

static int unhex(const char *s, unsigned char *out) {
  int n = 0;
  unsigned int b;
  while (s[0] && s[1] && sscanf(s, "%2x", &b) == 1) { out[n++] = (unsigned char)b; s += 2; }
  return n;
}

static void test_tags(void) {
  /* RFC 9106 section 5.3 */
  {
    unsigned char pwd[32], salt[16], secret[8], ad[12], out[32], want[32];
    memset(pwd, 1, 32); memset(salt, 2, 16); memset(secret, 3, 8); memset(ad, 4, 12);
    unhex("0d640df58d78766c08c037a34a8b53c9d01ef0452d75b65eb52520e96b01e659", want);
    CHECK(rktcrypto_argon2id(pwd, 32, salt, 16, secret, 8, ad, 12, 3, 32, 4, out, 32) == 1
          && memcmp(out, want, 32) == 0,
          "RFC 9106 Argon2id vector");
  }
  {
    static const struct { intptr_t m, t, p; const char *tag; } cases[] = {
      {8, 2, 1, "6f40fe9a8c5a691f4905633868da3bd4b22b19bf194f46cefe0adad19570a8ad"},
      {11, 1, 1, "1c4ab0b35254283a1b1f8d136ae5758bcc3cb030bfd769ce9a294bbbf763df46"},
      {36, 3, 3, "a98345ac57b6eddb28864c6a3fe90d8146c0e37ddaf29ea3032e7183832e64e2"},
      {64, 4, 8, "b6f1f90f925f86575902eb82638ab74e4e73959b5077ccc7febaae1e301b374f"},
      {95, 2, 8, "a7c5db95324e666184a59f468681668bea8a197584e0879ca586117421c8a680"
                 "0be88549e0d3ffb5e450312730946274"},
      /* segments of three or more blocks: the first segment of a lane
         starts at index 2 of its address block */
      {4096, 2, 1, "0bfa4e44162570149e0b1d7815c3ee6bb929786e437400c84fa45af13a290038"},
      {1024, 1, 8, "17a7d7e53c1e496caa9e8be1d8573b1292c68ca897ce7121b5c9440d7f07454f"},
      {19456, 2, 1, "4fde6aed2db4e6d7fd588e078583990c842630c01b9ed69c1974c892ed205d3f"},
      {1029, 2, 2, "0df963edc968bc883ec6b762ade687a5e89368a54c33104fc20b4b4876df4d3c"
                   "1dd1bb1198c34168941028523eb0e8e7"},
    };
    size_t i;
    for (i = 0; i < sizeof cases / sizeof cases[0]; i++) {
      unsigned char out[64], want[64];
      int n = unhex(cases[i].tag, want);
      CHECK(rktcrypto_argon2id((const unsigned char *)"password", 8, (const unsigned char *)"saltsaltsaltsalt", 16,
                               0, 0, 0, 0, cases[i].t, cases[i].m, cases[i].p, out, n) == 1
            && memcmp(out, want, (size_t)n) == 0,
            "argon2id m=%ld t=%ld p=%ld", (long)cases[i].m, (long)cases[i].t, (long)cases[i].p);
    }
  }
}

int main(void) {
  test_offset();
  test_tags();
  printf(fails ? "FAILURES: %d\n" : "ALL PASS\n", fails);
  return fails ? 1 : 0;
}
