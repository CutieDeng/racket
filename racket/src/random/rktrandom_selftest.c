/* Known-answer self-tests for the rktrandom generators.

   The vectors were produced by an offline differential harness that
   first verified every generator bit-exact against its reference
   implementation (Vigna's xoshiro/xoroshiro C for the xoshiro
   family, NumPy's random/src for SFC64, PCG64-DXSM, and Philox4x64),
   including jump/advance functions and fill/next consistency; the
   values below therefore pin both our full-256-bit seeding convention
   and the reference-checked streams. */

#include "rktrandom_private.h"
#include <string.h>

typedef struct {
  int gen;
  uint64_t first[4];      /* init_u64(gen, 42, 0), first 4 outputs */
  uint64_t post_jump[2];  /* after rktrandom_jump, 2 outputs; 0s if no jump */
} rktrandom_kat;

static const rktrandom_kat kats[] = {
  { RKTRANDOM_XOSHIRO256PP,
    { UINT64_C(0xf08ee810b06b8f82), UINT64_C(0x0e25fe820cdd423a), UINT64_C(0x99b7792183aae613), UINT64_C(0xb72b894319cffe66) },
    { UINT64_C(0x38ef2817f5e83c6f), UINT64_C(0x7ac8e3314845a416) } },
  { RKTRANDOM_XOSHIRO256SS,
    { UINT64_C(0x3886bb5945a0ee4b), UINT64_C(0xeaa336a6ccfbc54a), UINT64_C(0x91628125d0e55778), UINT64_C(0xe0cdbd36ed375012) },
    { UINT64_C(0xb8f296c7f1f68a78), UINT64_C(0x14eabf3721f9461e) } },
  { RKTRANDOM_XOROSHIRO128PP,
    { UINT64_C(0x3a6af554e6ebac6e), UINT64_C(0x022f8b2eea6f444f), UINT64_C(0x3bff4a70eb142dcd), UINT64_C(0xecb4b41d03ecf531) },
    { UINT64_C(0xb73176a1afdccadb), UINT64_C(0x73239c4658d5293e) } },
  { RKTRANDOM_SFC64,
    { UINT64_C(0xfb7bd9e5e10690c6), UINT64_C(0xedd071b4abad55f7), UINT64_C(0x9efefc91e7b8dc94), UINT64_C(0x56ec6d8c9563b444) },
    { UINT64_C(0), UINT64_C(0) } },
  { RKTRANDOM_PCG64DXSM,
    { UINT64_C(0xf3f0bcefcff7fccd), UINT64_C(0xae5912f3b441fbfc), UINT64_C(0x2004703b3bdc7bbd), UINT64_C(0xfb71fcb9f328983a) },
    { UINT64_C(0x89b823b73841accd), UINT64_C(0xee3aad4d01924864) } },
  { RKTRANDOM_PHILOX4X64,
    { UINT64_C(0xa12bce93f4dbc386), UINT64_C(0x7ed883000d480a15), UINT64_C(0x08aaefcc2ee085fb), UINT64_C(0xc4374b1f82140610) },
    { UINT64_C(0x36aa50b537faefc9), UINT64_C(0x094e0aec5920dbaf) } },
};

int rktrandom_selftest(void) {
  unsigned char st[RKTRANDOM_STATE_SIZE], st2[RKTRANDOM_STATE_SIZE];
  unsigned char sd1[32], sd2[32];
  unsigned char buf[64];
  int t, i;

  for (t = 0; t < (int)(sizeof kats / sizeof kats[0]); t++) {
    const rktrandom_kat *k = &kats[t];
    int jumps = 0;

    if (!rktrandom_init_u64(k->gen, st, 42, 0))
      return 0;
    memcpy(st2, st, sizeof st);

    for (i = 0; i < 4; i++)
      if (rktrandom_next64(k->gen, st) != k->first[i])
        return 0;

    jumps = rktrandom_jump(k->gen, st);
    if (jumps) {
      for (i = 0; i < 2; i++)
        if (rktrandom_next64(k->gen, st) != k->post_jump[i])
          return 0;
    } else if (k->post_jump[0] || k->post_jump[1]) {
      return 0;
    }

    /* fill must serialize the same stream (33 = 4 words + 1 tail byte) */
    if (!rktrandom_fill(k->gen, st2, buf, 0, 33))
      return 0;
    for (i = 0; i < 4; i++) {
      uint64_t v = 0;
      int b;
      for (b = 7; b >= 0; b--) v = (v << 8) | buf[8 * i + b];
      if (v != k->first[i])
        return 0;
    }
  }

  /* tail check: byte 32 of a 33-byte fill is the low byte of the 5th draw */
  for (t = 0; t < (int)(sizeof kats / sizeof kats[0]); t++) {
    const rktrandom_kat *k = &kats[t];
    uint64_t fifth;
    rktrandom_init_u64(k->gen, st, 42, 0);
    for (i = 0; i < 4; i++) (void)rktrandom_next64(k->gen, st);
    fifth = rktrandom_next64(k->gen, st);
    rktrandom_init_u64(k->gen, st2, 42, 0);
    rktrandom_fill(k->gen, st2, buf, 0, 33);
    if (buf[32] != (unsigned char)fifth)
      return 0;
  }

  /* Philox jump after a partial block must discard buffered words (no overlap) */
  rktrandom_init_u64(RKTRANDOM_PHILOX4X64, st, 42, 0);
  (void)rktrandom_next64(RKTRANDOM_PHILOX4X64, st); /* leaves 3 words buffered */
  memcpy(st2, st, sizeof st);
  if (!rktrandom_jump(RKTRANDOM_PHILOX4X64, st))
    return 0;
  for (i = 0; i < 2; i++) {
    uint64_t jumped = rktrandom_next64(RKTRANDOM_PHILOX4X64, st);
    uint64_t child = rktrandom_next64(RKTRANDOM_PHILOX4X64, st2);
    if (jumped == child || jumped != kats[5].post_jump[i])
      return 0;
  }

  /* High seed bytes (24..31) must produce distinct streams for every generator */
  memset(sd1, 0, sizeof sd1);
  memset(sd2, 0, sizeof sd2);
  sd1[25] = 1; /* 2^200 */
  sd2[25] = 2; /* 2^201 */
  for (t = 0; t < (int)(sizeof kats / sizeof kats[0]); t++) {
    const rktrandom_kat *k = &kats[t];
    int differs = 0;
    rktrandom_init(k->gen, st, sd1, 0, 0);
    rktrandom_init(k->gen, st2, sd2, 0, 0);
    for (i = 0; i < 4; i++) {
      if (rktrandom_next64(k->gen, st) != rktrandom_next64(k->gen, st2))
        differs = 1;
    }
    if (!differs)
      return 0;
  }

  return 1;
}
