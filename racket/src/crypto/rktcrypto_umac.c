/* UMAC (RFC 4418) with AES-128 as its block cipher: the umac-64 and umac-128 message authentication
   codes that SSH uses (OpenSSH PROTOCOL, "umac-64-etm@openssh.com" and "umac-128-etm@openssh.com").

   The RFC's structure, with its own names:
     KDF(K, index, n)   n bytes of ENCIPHER(K, index(8 bytes) || counter(8 bytes)), counter from 1
     UHASH              iters = taglen/4 independent streams, each L1-HASH then L2-HASH then L3-HASH
     L1-HASH            NH over 1024-byte chunks, each result added to the chunk's bit length
     L2-HASH            a polynomial over the prime 2^64-59, and over 2^128-159 past 2^17 bytes of it
     L3-HASH            an inner product modulo 2^36-5, cut to 32 bits and XORed with a 4-byte key
     Tag                UHASH XOR PDF(K, nonce)

   Every conversion between bytes and integers is big-endian (§2.3), except that NH reads the message
   after ENDIAN-SWAP, which is the same as reading each of its 4-byte words little-endian.

   Nothing branches on the message's own bytes or on the keys: the polynomial's rare-word case (§5.3.2)
   is computed both ways and selected by a mask, which is what §6.6 asks for, since the word it tests is
   a hash of the message, and every reduction does the same number of steps. How many chunks there are,
   and which polynomial runs, follow the length, which is public. */

#include "rktcrypto_private.h"
#include "rktcrypto_cipher.h"
#include <string.h>
#include <stdint.h>

typedef unsigned __int128 u128;

#define UMAC_BLOCK 16          /* AES's block, and the length of its key */
#define L1_KEY_LEN 1024        /* the NH key one stream uses */
#define L1_CHUNK   1024        /* and the chunk of the message it covers */
#define MAX_ITERS  4           /* taglen 16 / 4 */
#define P64_OFFSET 59u         /* the prime is 2^64 - 59 */
#define P128_OFFSET 159u       /* and 2^128 - 159 */
#define P36 (((uint64_t)1 << 36) - 5)
#define L2_SPLIT_WORDS (1 << 14)   /* 2^17 bytes of L1 output, where the RFC splits L2-HASH */

static uint32_t be32(const unsigned char *p) {
  return ((uint32_t)p[0] << 24) | ((uint32_t)p[1] << 16) | ((uint32_t)p[2] << 8) | p[3];
}
static uint32_t le32(const unsigned char *p) {
  return ((uint32_t)p[3] << 24) | ((uint32_t)p[2] << 16) | ((uint32_t)p[1] << 8) | p[0];
}
static uint64_t be64(const unsigned char *p) {
  return ((uint64_t)be32(p) << 32) | be32(p + 4);
}
static void put_be64(unsigned char *p, uint64_t v) {
  int i;
  for (i = 0; i < 8; i++) p[i] = (unsigned char)(v >> (56 - 8 * i));
}
static void put_be32(unsigned char *p, uint32_t v) {
  int i;
  for (i = 0; i < 4; i++) p[i] = (unsigned char)(v >> (24 - 8 * i));
}
static void wipe(void *p, size_t n) { rktcrypto_wipe(p, n); }
/* all ones when c is 1, 0 when it is 0 */
static uint64_t mask64(int c) { return rktcrypto_ct_barrier((uint64_t)0 - (uint64_t)c); }
static u128 mask128(int c) { uint64_t m = mask64(c); return ((u128)m << 64) | m; }

/* ================================ the key derivation function (§3.2.1) */

static void umac_kdf(const unsigned char rk[240], int nr, uint64_t index,
                     unsigned char *out, size_t numbytes) {
  unsigned char in[UMAC_BLOCK], blk[UMAC_BLOCK];
  size_t done = 0, take;
  uint64_t counter;
  memset(in, 0, sizeof in);
  put_be64(in, index);
  for (counter = 1; done < numbytes; counter++) {
    put_be64(in + 8, counter);
    rktcrypto_aes_enc_block(rk, nr, in, blk);
    take = numbytes - done < UMAC_BLOCK ? numbytes - done : (size_t)UMAC_BLOCK;
    memcpy(out + done, blk, take);
    done += take;
  }
  wipe(blk, sizeof blk);
}

/* ================================ NH (§5.2.2)

   One 8-byte result over a message whose length is a multiple of 32 bytes. The message's words are
   read little-endian (the RFC swaps them first), the key's big-endian. */

static uint64_t nh(const unsigned char *key, const unsigned char *msg, size_t len) {
  uint64_t y = 0;
  size_t i;
  int j;
  for (i = 0; i + 32 <= len; i += 32) {
    const unsigned char *m = msg + i, *k = key + i;
    for (j = 0; j < 4; j++) {
      uint32_t a = le32(m + 4 * j) + be32(k + 4 * j);
      uint32_t b = le32(m + 16 + 4 * j) + be32(k + 16 + 4 * j);
      y += (uint64_t)a * b;
    }
  }
  return y;
}

/* ================================ arithmetic modulo 2^64-59 and 2^128-159

   Both primes are 2^bits - offset, so a product reduces by folding its upper half with offset. The
   polynomial keys have their top 7 bits clear (poly_init), which bounds the upper halves; the other
   operand is a residue. */

static uint64_t p64(void) { return (uint64_t)0 - P64_OFFSET; }
static u128 p128(void) { return (u128)0 - P128_OFFSET; }

/* r < 2^64 < 2p, reduced */
static uint64_t final64(uint64_t r) { return r - (p64() & mask64(r >= p64())); }
static u128 final128(u128 r) { return r - (p128() & mask128(r >= p128())); }

/* k < 2^57 */
static uint64_t mulmod64(uint64_t k, uint64_t y) {
  u128 z = (u128)k * y;
  z = (z >> 64) * P64_OFFSET + (uint64_t)z;     /* 2^64 == 59 (mod p); under 2^63 + 2^64 */
  return final64((uint64_t)(z >> 64) * P64_OFFSET + (uint64_t)z);   /* no carry: after one, z's lower half is under 2^63 */
}
/* a < p, b any word */
static uint64_t addmod64(uint64_t a, uint64_t b) {
  uint64_t r = a + b;
  return final64(r + (P64_OFFSET & mask64(r < a)));   /* a sum past 2^64 lost 2^64, which is 59 mod p */
}

/* lo + hi * 159, as a 128-bit value and the carry above it */
static u128 fold128(u128 lo, u128 hi, u128 *carry_out) {
  uint64_t h0 = (uint64_t)hi, h1 = (uint64_t)(hi >> 64);
  u128 t0 = (u128)h0 * P128_OFFSET;              /* under 2^72 */
  u128 t1 = (u128)h1 * P128_OFFSET;
  u128 acc = lo + t0;
  u128 carry = (acc < lo) ? 1 : 0;
  u128 shifted = t1 << 64;
  u128 acc2 = acc + shifted;
  carry += (acc2 < acc) ? 1 : 0;
  carry += t1 >> 64;                             /* what t1 << 64 pushed past 128 bits */
  *carry_out = carry;
  return acc2;
}
/* k < 2^121 */
static u128 mulmod128(u128 k, u128 y) {
  uint64_t a0 = (uint64_t)k, a1 = (uint64_t)(k >> 64);
  uint64_t b0 = (uint64_t)y, b1 = (uint64_t)(y >> 64);
  u128 p00 = (u128)a0 * b0, p01 = (u128)a0 * b1, p10 = (u128)a1 * b0, p11 = (u128)a1 * b1;
  uint64_t z[4];
  u128 t, lo, hi;
  t = p00;
  z[0] = (uint64_t)t;
  t = (t >> 64) + (u128)(uint64_t)p01 + (uint64_t)p10;
  z[1] = (uint64_t)t;
  t = (t >> 64) + (p01 >> 64) + (p10 >> 64) + (u128)(uint64_t)p11;
  z[2] = (uint64_t)t;
  z[3] = (uint64_t)((t >> 64) + (p11 >> 64));
  lo = ((u128)z[1] << 64) | z[0];
  hi = ((u128)z[3] << 64) | z[2];
  lo = fold128(lo, hi, &hi);                     /* 2^128 == 159 (mod p); the carry is at most 2 */
  t = lo + (uint64_t)hi * P128_OFFSET;
  t += P128_OFFSET & mask128(t < lo);            /* the second fold can carry once more */
  return final128(t);
}
static u128 addmod128(u128 a, u128 b) {
  u128 r = a + b;
  return final128(r + (P128_OFFSET & mask128(r < a)));
}

/* ================================ L2-HASH, over the stream of NH results (§5.3.1)

   The RFC hands L2-HASH the whole L1 output. Here its words arrive one at a time, and the switch to
   the 128-bit polynomial happens where the RFC splits the input: after 2^17 bytes, that is 2^14 words. */

struct poly_state {
  uint64_t k64;
  u128 k128;
  uint64_t y64;
  u128 y128;
  int wide;                     /* the 128-bit polynomial has taken over */
  size_t words;                 /* 8-byte words taken in */
  unsigned char tail[16];       /* a 16-byte word of the second part, being filled */
  size_t taillen;
};

static void poly_init(struct poly_state *s, const unsigned char key[24]) {
  unsigned char k[24];
  int i;
  /* the key's mask (§5.3.1) is 01 FF FF FF repeated: it clears the top 7 bits of every fourth byte */
  for (i = 0; i < 24; i++) k[i] = key[i] & ((i % 4) == 0 ? 0x01 : 0xff);
  s->k64 = be64(k);
  s->k128 = ((u128)be64(k + 8) << 64) | be64(k + 16);
  s->y64 = 1;
  s->y128 = 1;
  s->wide = 0;
  s->words = 0;
  s->taillen = 0;
  wipe(k, sizeof k);
}

static void poly64_step(struct poly_state *s, uint64_t m) {
  const uint64_t maxwordrange = ~(uint64_t)0 - ((uint64_t)1 << 32) + 1;   /* 2^64 - 2^32 */
  uint64_t rare = mask64(m >= maxwordrange);
  uint64_t first = ((p64() - 1) & rare) | (m & ~rare);   /* the marker is p-1 */
  uint64_t y2;
  s->y64 = addmod64(mulmod64(s->k64, s->y64), first);
  y2 = addmod64(mulmod64(s->k64, s->y64), m - P64_OFFSET);
  s->y64 = (y2 & rare) | (s->y64 & ~rare);       /* the rare word takes the second step as well */
}
static void poly128_step(struct poly_state *s, u128 m) {
  const u128 maxwordrange = ~(u128)0 - ((u128)1 << 96) + 1;               /* 2^128 - 2^96 */
  u128 rare = mask128(m >= maxwordrange);
  u128 first = ((p128() - 1) & rare) | (m & ~rare);
  u128 y2;
  s->y128 = addmod128(mulmod128(s->k128, s->y128), first);
  y2 = addmod128(mulmod128(s->k128, s->y128), m - P128_OFFSET);
  s->y128 = (y2 & rare) | (s->y128 & ~rare);
}

static void poly_wide_bytes(struct poly_state *s, const unsigned char *b, size_t n) {
  size_t i;
  for (i = 0; i < n; i++) {
    s->tail[s->taillen++] = b[i];
    if (s->taillen == 16) {
      poly128_step(s, ((u128)be64(s->tail) << 64) | be64(s->tail + 8));
      s->taillen = 0;
    }
  }
}

static void poly_word(struct poly_state *s, uint64_t m) {
  if (!s->wide && s->words == L2_SPLIT_WORDS) {
    /* the second part begins: the 128-bit polynomial takes the first part's value as its first word */
    uint64_t first = s->y64;
    s->wide = 1;
    s->y128 = 1;
    poly128_step(s, (u128)first);
  }
  if (s->wide) {
    unsigned char w[8];
    put_be64(w, m);
    poly_wide_bytes(s, w, 8);
  } else {
    poly64_step(s, m);
  }
  s->words++;
}

/* -> the 16 bytes L2-HASH gives */
static void poly_final(struct poly_state *s, unsigned char out[16]) {
  if (s->wide) {
    unsigned char pad = 0x80, zeros[16];
    poly_wide_bytes(s, &pad, 1);                 /* the second part ends with 0x80, then zeros */
    if (s->taillen) {
      memset(zeros, 0, sizeof zeros);
      poly_wide_bytes(s, zeros, 16 - s->taillen);
    }
    put_be64(out, (uint64_t)(s->y128 >> 64));
    put_be64(out + 8, (uint64_t)s->y128);
  } else {
    memset(out, 0, 8);
    put_be64(out + 8, s->y64);
  }
}

/* ================================ L3-HASH (§5.4.1) */

/* v mod 2^36-5: 2^36 == 5, so the bits above the 36th fold with 5 */
static uint64_t mod36(uint64_t v) {
  const uint64_t low = ((uint64_t)1 << 36) - 1;
  v = (v & low) + (v >> 36) * 5;                 /* under 2^36 + 2^31 */
  v = (v & low) + (v >> 36) * 5;                 /* under 2^36 */
  return v - (P36 & mask64(v >= P36));
}

static void l3_hash(const unsigned char key1[64], const unsigned char key2[4],
                    const unsigned char m[16], unsigned char out[4]) {
  uint64_t y = 0;
  int i;
  for (i = 0; i < 8; i++) {
    uint64_t k = mod36(be64(key1 + 8 * i));
    uint64_t w = ((uint64_t)m[2 * i] << 8) | m[2 * i + 1];
    y = mod36(y + k * w);
  }
  put_be32(out, (uint32_t)y);
  for (i = 0; i < 4; i++) out[i] ^= key2[i];
}

/* ================================ the whole thing */

struct umac_keys {
  unsigned char l1[L1_KEY_LEN + (MAX_ITERS - 1) * 16];
  unsigned char l2[MAX_ITERS * 24];
  unsigned char l3a[MAX_ITERS * 64];
  unsigned char l3b[MAX_ITERS * 4];
  unsigned char pdf[UMAC_BLOCK];
};

/* PDF (§3.3.1): the pad the tag is XORed with. For a 4- or 8-byte tag the nonce's low bits pick which
   part of one enciphered block to take, so neighbouring sequence numbers share a block. */
static void umac_pdf(const struct umac_keys *k, const unsigned char *nonce, size_t noncelen,
                     int taglen, unsigned char *out) {
  unsigned char rk[240], in[UMAC_BLOCK], t[UMAC_BLOCK];
  int nr = rktcrypto_aes_expand_key(k->pdf, UMAC_BLOCK, rk);
  size_t index = 0;
  memset(in, 0, sizeof in);
  memcpy(in, nonce, noncelen);
  if (taglen == 4 || taglen == 8) {
    index = in[noncelen - 1] % (size_t)(UMAC_BLOCK / taglen);
    in[noncelen - 1] ^= (unsigned char)index;
  }
  rktcrypto_aes_enc_block(rk, nr, in, t);
  memcpy(out, t + index * (size_t)taglen, (size_t)taglen);
  wipe(rk, sizeof rk);
  wipe(t, sizeof t);
}

/* bits: 32, 64, 96 or 128 (SSH uses 64 and 128). key: 16 bytes. nonce: 1 to 16 bytes (SSH sends the
   8-byte sequence number). out: bits/8 bytes. Returns 1, or 0 for an argument it will not take. */
int rktcrypto_umac(int bits, const unsigned char *key, intptr_t keylen,
                   const unsigned char *nonce, intptr_t noncelen,
                   const unsigned char *msg, intptr_t msglen, unsigned char *out)
{
  int taglen = bits / 8;
  int iters = taglen / 4;
  struct umac_keys k;
  unsigned char rk[240], hash[MAX_ITERS * 4], pad[UMAC_BLOCK];
  int nr, i;

  if (bits != 32 && bits != 64 && bits != 96 && bits != 128) return 0;
  /* the key is AES-128's, so its length is the block's and nothing else */
  if (keylen != UMAC_BLOCK) return 0;
  if (noncelen < 1 || noncelen > UMAC_BLOCK || msglen < 0) return 0;

  nr = rktcrypto_aes_expand_key(key, UMAC_BLOCK, rk);
  umac_kdf(rk, nr, 0, k.pdf, UMAC_BLOCK);
  umac_kdf(rk, nr, 1, k.l1, (size_t)(L1_KEY_LEN + (iters - 1) * 16));
  umac_kdf(rk, nr, 2, k.l2, (size_t)(iters * 24));
  umac_kdf(rk, nr, 3, k.l3a, (size_t)(iters * 64));
  umac_kdf(rk, nr, 4, k.l3b, (size_t)(iters * 4));
  wipe(rk, sizeof rk);

  for (i = 0; i < iters; i++) {
    const unsigned char *l1key = k.l1 + i * 16;
    unsigned char b[16], last[L1_CHUNK];
    intptr_t at = 0, n, padded;
    uint64_t a;
    struct poly_state poly;

    poly_init(&poly, k.l2 + i * 24);
    /* L1-HASH (§5.2.1): every chunk before the last, which is padded to a multiple of 32 bytes */
    while (msglen - at > L1_CHUNK) {
      poly_word(&poly, nh(l1key, msg + at, L1_CHUNK) + (uint64_t)(L1_CHUNK * 8));
      at += L1_CHUNK;
    }
    n = msglen - at;                              /* 0 to 1024; 0 only for an empty message */
    padded = (n + 31) / 32 * 32;
    if (padded < 32) padded = 32;
    memcpy(last, msg + at, (size_t)n);
    memset(last + n, 0, (size_t)(padded - n));
    a = nh(l1key, last, (size_t)padded) + (uint64_t)n * 8;
    wipe(last, (size_t)padded);

    if (msglen <= L1_CHUNK) {
      /* one chunk: L2-HASH is skipped and its place is taken by zeroes (§5.1) */
      memset(b, 0, 8);
      put_be64(b + 8, a);
    } else {
      poly_word(&poly, a);
      poly_final(&poly, b);
    }
    l3_hash(k.l3a + i * 64, k.l3b + i * 4, b, hash + i * 4);
    wipe(&poly, sizeof poly);
    wipe(b, sizeof b);
  }

  umac_pdf(&k, nonce, (size_t)noncelen, taglen, pad);
  for (i = 0; i < taglen; i++) out[i] = (unsigned char)(hash[i] ^ pad[i]);

  wipe(&k, sizeof k);
  wipe(hash, sizeof hash);
  wipe(pad, sizeof pad);
  return 1;
}
