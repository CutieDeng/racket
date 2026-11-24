/* AES-256-GCM (NIST SP 800-38D), built on the constant-time AES-256
   block cipher.

   From-scratch public-domain-style implementation. GHASH uses a
   constant-time bit-by-bit GF(2^128) multiply (no tables), so the
   authenticator has no data-dependent timing. Suitable as the AES-GCM
   construction alongside ChaCha20-Poly1305; on hardware without AES
   acceleration, prefer ChaCha20-Poly1305 for speed. */

#include "rktcrypto.h"
#include "rktcrypto_cipher.h"
#if defined(__x86_64__) || defined(__i386__)
# include "rktcrypto_cpu.h"
# include "rktcrypto_x86.h"
#endif
#include <string.h>

static void inc32(unsigned char ctr[16]);   /* forward decl for the pipelined path */

#if defined(__ARM_FEATURE_AES) || defined(__ARM_FEATURE_CRYPTO)
#include <arm_neon.h>

/* Hardware GHASH via ARMv8 PMULL (vmull_p64).

   GHASH's bit convention (block byte 0 bit 7 is x^0) is the reverse of
   the polynomial order PMULL multiplies in, so each operand is turned
   into normal order (bit j = x^j) with a single vrbitq_u8. Then a
   Karatsuba 128x128 -> 256 carryless multiply composes directly, and
   the product is reduced modulo x^128+x^7+x^2+x+1 with the folding
   constant 0x87. H is reversed once per message and the accumulator
   stays in normal order across every block, reversed back only at the
   end. Verified bit-exact against the portable multiply over 2e5 random
   inputs. */
static inline poly128_t gcm_cl(uint64_t a, uint64_t b)
{
  return vmull_p64((poly64_t)a, (poly64_t)b);
}
static inline uint64x2_t gcm_clmul_reduce(uint64_t a0, uint64_t a1, uint64_t h0, uint64_t h1)
{
  uint64x2_t lo  = vreinterpretq_u64_p128(gcm_cl(a0, h0));
  uint64x2_t hi  = vreinterpretq_u64_p128(gcm_cl(a1, h1));
  uint64x2_t mid = vreinterpretq_u64_p128(gcm_cl(a0 ^ a1, h0 ^ h1));
  uint64_t mlo, mhi, X0_0, X0_1, X1_0, X1_1, R0, R1, R2, S0;
  uint64x2_t rlo, rhi, res;
  mid = veorq_u64(mid, veorq_u64(lo, hi));
  mlo = vgetq_lane_u64(mid, 0); mhi = vgetq_lane_u64(mid, 1);
  X0_0 = vgetq_lane_u64(lo, 0);        X0_1 = vgetq_lane_u64(lo, 1) ^ mlo;
  X1_0 = vgetq_lane_u64(hi, 0) ^ mhi;  X1_1 = vgetq_lane_u64(hi, 1);
  /* reduce the high 128 bits (X1_1:X1_0) by folding with 0x87, twice */
  rlo = vreinterpretq_u64_p128(gcm_cl(X1_0, 0x87));
  rhi = vreinterpretq_u64_p128(gcm_cl(X1_1, 0x87));
  R0 = vgetq_lane_u64(rlo, 0);
  R1 = vgetq_lane_u64(rlo, 1) ^ vgetq_lane_u64(rhi, 0);
  R2 = vgetq_lane_u64(rhi, 1);
  S0 = vgetq_lane_u64(vreinterpretq_u64_p128(gcm_cl(R2, 0x87)), 0);
  res = vdupq_n_u64(0);
  res = vsetq_lane_u64(X0_0 ^ R0 ^ S0, res, 0);
  res = vsetq_lane_u64(X0_1 ^ R1, res, 1);
  return res;
}
/* Full GHASH: s = GHASH_H(aad || 0* || ct || 0* || len(aad)||len(ct)). */
static void gcm_ghash_hw(const uint64_t h[2],
                         const unsigned char *aad, intptr_t aad_len,
                         const unsigned char *ct, intptr_t ct_len,
                         unsigned char s[16])
{
  unsigned char hb[16], blk[16];
  uint64x2_t acc;
  uint64_t h0, h1;
  int i;
  for (i = 0; i < 8; i++) { hb[i] = (unsigned char)(h[0] >> (56 - 8*i)); hb[8+i] = (unsigned char)(h[1] >> (56 - 8*i)); }
  { uint64x2_t hv = vreinterpretq_u64_u8(vrbitq_u8(vld1q_u8(hb)));
    h0 = vgetq_lane_u64(hv, 0); h1 = vgetq_lane_u64(hv, 1); }
  acc = vdupq_n_u64(0);

#define GCM_GH_REGION(DATA, LEN) do {                                        \
    intptr_t _l = (LEN); const unsigned char *_d = (DATA); uint64x2_t _bn;   \
    while (_l >= 16) {                                                       \
      _bn = vreinterpretq_u64_u8(vrbitq_u8(vld1q_u8(_d)));                   \
      acc = veorq_u64(acc, _bn);                                            \
      acc = gcm_clmul_reduce(vgetq_lane_u64(acc,0), vgetq_lane_u64(acc,1), h0, h1); \
      _d += 16; _l -= 16;                                                    \
    }                                                                       \
    if (_l > 0) {                                                           \
      memset(blk, 0, 16);                                                   \
      for (i = 0; i < _l; i++) blk[i] = _d[i];                              \
      _bn = vreinterpretq_u64_u8(vrbitq_u8(vld1q_u8(blk)));                  \
      acc = veorq_u64(acc, _bn);                                            \
      acc = gcm_clmul_reduce(vgetq_lane_u64(acc,0), vgetq_lane_u64(acc,1), h0, h1); \
    }                                                                       \
  } while (0)

  GCM_GH_REGION(aad, aad_len);
  GCM_GH_REGION(ct, ct_len);
#undef GCM_GH_REGION

  { uint64_t abits = (uint64_t)aad_len << 3, cbits = (uint64_t)ct_len << 3;
    for (i = 0; i < 8; i++) blk[i]     = (unsigned char)(abits >> (56 - 8*i));
    for (i = 0; i < 8; i++) blk[8 + i] = (unsigned char)(cbits >> (56 - 8*i)); }
  { uint64x2_t bn = vreinterpretq_u64_u8(vrbitq_u8(vld1q_u8(blk)));
    acc = veorq_u64(acc, bn);
    acc = gcm_clmul_reduce(vgetq_lane_u64(acc,0), vgetq_lane_u64(acc,1), h0, h1); }

  vst1q_u8(s, vrbitq_u8(vreinterpretq_u8_u64(acc)));
}

/* ---- pipelined AES-GCM: 4-way AES-CTR fused with aggregated GHASH ----
   The GHASH of four blocks c0..c3 with subkey powers H^4..H^1 is
   (acc^c0)*H^4 ^ c1*H^3 ^ c2*H^2 ^ c3*H^1, computed as four
   carryless multiplies summed as 256-bit products with a SINGLE final
   reduction (instead of four). Verified bit-exact against the portable
   GHASH over 2e4 random multi-block inputs. */
static inline uint64x2_t gcm_mk2(uint64_t a, uint64_t b)
{
  return vsetq_lane_u64(b, vdupq_n_u64(a), 1);
}
/* Three-way XOR: one eor3 (SHA3 extension, simd port) where available, else two
   eors. Used for the GHASH Karatsuba mid-term fold and product accumulation. */
#if defined(__ARM_FEATURE_SHA3)
static inline uint64x2_t gcm_veor3(uint64x2_t a, uint64x2_t b, uint64x2_t c)
{ return vreinterpretq_u64_u8(veor3q_u8(vreinterpretq_u8_u64(a),
                                        vreinterpretq_u8_u64(b), vreinterpretq_u8_u64(c))); }
#else
static inline uint64x2_t gcm_veor3(uint64x2_t a, uint64x2_t b, uint64x2_t c)
{ return veorq_u64(veorq_u64(a, b), c); }
#endif

/* 128x128 -> 256 carryless multiply (Karatsuba), vector-native: operands and the
   result stay in vector lanes -- no vgetq_lane extraction / gcm_mk2
   reconstruction -- and the mid-term fold is one eor3. The scalar-extraction form
   this replaces emitted a pile of mov/eor on the simd port that failed to hide
   under the crypto-port-bound AES/PMULL work. lo/hi = low/high 128 bits of the
   product (same layout gcm_reduce256 consumes). */
static inline void gcm_clmul128(uint64x2_t a, uint64x2_t h, uint64x2_t *lo, uint64x2_t *hi)
{
  uint64x2_t z  = vdupq_n_u64(0);
  uint64x2_t l  = vreinterpretq_u64_p128(vmull_p64((poly64_t)vgetq_lane_u64(a,0),
                                                   (poly64_t)vgetq_lane_u64(h,0)));
  uint64x2_t hh = vreinterpretq_u64_p128(vmull_high_p64(vreinterpretq_p64_u64(a),
                                                        vreinterpretq_p64_u64(h)));
  uint64x2_t am = veorq_u64(a, vextq_u64(a, a, 1));    /* a0^a1 in the low lane */
  uint64x2_t hm = veorq_u64(h, vextq_u64(h, h, 1));
  uint64x2_t md = vreinterpretq_u64_p128(vmull_p64((poly64_t)vgetq_lane_u64(am,0),
                                                   (poly64_t)vgetq_lane_u64(hm,0)));
  md = gcm_veor3(md, l, hh);
  *lo = veorq_u64(l,  vextq_u64(z,  md, 1));           /* lo ^ (md_low  << 64) */
  *hi = veorq_u64(hh, vextq_u64(md, z,  1));           /* hi ^ (md_high >> 64) */
}
static inline uint64x2_t gcm_reduce256(uint64x2_t X0, uint64x2_t X1)
{
  uint64_t X1_0 = vgetq_lane_u64(X1, 0), X1_1 = vgetq_lane_u64(X1, 1);
  uint64x2_t rlo = vreinterpretq_u64_p128(gcm_cl(X1_0, 0x87));
  uint64x2_t rhi = vreinterpretq_u64_p128(gcm_cl(X1_1, 0x87));
  uint64_t R0 = vgetq_lane_u64(rlo, 0);
  uint64_t R1 = vgetq_lane_u64(rlo, 1) ^ vgetq_lane_u64(rhi, 0);
  uint64_t R2 = vgetq_lane_u64(rhi, 1);
  uint64_t S0 = vgetq_lane_u64(vreinterpretq_u64_p128(gcm_cl(R2, 0x87)), 0);
  return gcm_mk2(vgetq_lane_u64(X0, 0) ^ R0 ^ S0, vgetq_lane_u64(X0, 1) ^ R1);
}
static inline uint64x2_t gcm_revbits(uint64x2_t v)
{
  return vreinterpretq_u64_u8(vrbitq_u8(vreinterpretq_u8_u64(v)));
}
static inline uint64x2_t gcm_gfmul_n(uint64x2_t a, uint64x2_t hh)
{
  uint64x2_t lo, hi;
  gcm_clmul128(a, hh, &lo, &hi);
  return gcm_reduce256(lo, hi);
}
static inline uint64x2_t gcm_agg4(uint64x2_t acc, uint64x2_t c0, uint64x2_t c1, uint64x2_t c2, uint64x2_t c3,
                                  uint64x2_t H1, uint64x2_t H2, uint64x2_t H3, uint64x2_t H4)
{
  uint64x2_t lo, hi, lo1, hi1;
  gcm_clmul128(veorq_u64(acc, c0), H4, &lo, &hi);
  gcm_clmul128(c1, H3, &lo1, &hi1); lo=veorq_u64(lo,lo1); hi=veorq_u64(hi,hi1);
  gcm_clmul128(c2, H2, &lo1, &hi1); lo=veorq_u64(lo,lo1); hi=veorq_u64(hi,hi1);
  gcm_clmul128(c3, H1, &lo1, &hi1); lo=veorq_u64(lo,lo1); hi=veorq_u64(hi,hi1);
  return gcm_reduce256(lo, hi);
}
static inline uint64x2_t gcm_ghash1(uint64x2_t acc, uint64x2_t crev, uint64_t h0, uint64_t h1)
{
  acc = veorq_u64(acc, crev);
  return gcm_clmul_reduce(vgetq_lane_u64(acc,0), vgetq_lane_u64(acc,1), h0, h1);
}
/* Eight-block aggregation: (acc^c0)*H^8 ^ c1*H^7 ^ ... ^ c7*H^1, one reduction. */
static inline uint64x2_t gcm_agg8(uint64x2_t acc, const uint64x2_t c[8], const uint64x2_t Hp[8])
{
  /* Hp[k] = H^(k+1); the block that acc folds into uses the highest power. */
  uint64x2_t lo, hi, lo1, hi1;
  int j;
  gcm_clmul128(veorq_u64(acc, c[0]), Hp[7], &lo, &hi);
  for (j = 1; j < 8; j++) {
    gcm_clmul128(c[j], Hp[7-j], &lo1, &hi1);
    lo = veorq_u64(lo, lo1); hi = veorq_u64(hi, hi1);
  }
  return gcm_reduce256(lo, hi);
}

/* Full seal (encrypt=1) or open (encrypt=0) core: encrypts/decrypts and
   authenticates in a single pass, four blocks at a time. `tag` gets the
   16-byte authenticator (the caller compares it on open). */
static inline __attribute__((always_inline))
void gcm_hw(const unsigned char rk[240], const uint64_t h[2],
                   const unsigned char nonce[12],
                   const unsigned char *aad, intptr_t aad_len,
                   const unsigned char *in, unsigned char *out, intptr_t len,
                   int encrypt, unsigned char tag[16], const int Nr)
{
  unsigned char hb[16], blk[16], ctr[16], j0[16], ej0[16], s[16];
  uint64x2_t H1, H2, H3, H4, Hp[8], acc;
  uint64_t h0, h1;
  intptr_t l;
  int i;

  for (i = 0; i < 8; i++) { hb[i] = (unsigned char)(h[0] >> (56 - 8*i)); hb[8+i] = (unsigned char)(h[1] >> (56 - 8*i)); }
  H1 = gcm_revbits(vreinterpretq_u64_u8(vld1q_u8(hb)));
  H2 = gcm_gfmul_n(H1, H1); H3 = gcm_gfmul_n(H2, H1); H4 = gcm_gfmul_n(H3, H1);
  Hp[0]=H1; Hp[1]=H2; Hp[2]=H3; Hp[3]=H4;
  Hp[4]=gcm_gfmul_n(H4,H1); Hp[5]=gcm_gfmul_n(Hp[4],H1);
  Hp[6]=gcm_gfmul_n(Hp[5],H1); Hp[7]=gcm_gfmul_n(Hp[6],H1);
  h0 = vgetq_lane_u64(H1, 0); h1 = vgetq_lane_u64(H1, 1);
  acc = vdupq_n_u64(0);

  /* GHASH the AAD (aggregated 4-block, then 16-byte blocks, then partial). */
  l = aad_len;
  while (l >= 64) {
    acc = gcm_agg4(acc,
                   gcm_revbits(vreinterpretq_u64_u8(vld1q_u8(aad))),
                   gcm_revbits(vreinterpretq_u64_u8(vld1q_u8(aad+16))),
                   gcm_revbits(vreinterpretq_u64_u8(vld1q_u8(aad+32))),
                   gcm_revbits(vreinterpretq_u64_u8(vld1q_u8(aad+48))),
                   H1, H2, H3, H4);
    aad += 64; l -= 64;
  }
  while (l >= 16) { acc = gcm_ghash1(acc, gcm_revbits(vreinterpretq_u64_u8(vld1q_u8(aad))), h0, h1); aad += 16; l -= 16; }
  if (l > 0) { memset(blk, 0, 16); for (i = 0; i < l; i++) blk[i] = aad[i];
    acc = gcm_ghash1(acc, gcm_revbits(vreinterpretq_u64_u8(vld1q_u8(blk))), h0, h1); }

  memcpy(ctr, nonce, 12); ctr[12]=0; ctr[13]=0; ctr[14]=0; ctr[15]=2;

  l = len;
  /* Stitched 8-way: GHASH the previous block-set while the current set's AES is
     in flight. GHASH(prev) reads only already-stored ciphertext, so it is
     independent of AES(current); the wide OoO core issues the PMULL chain and
     the AES chain to their separate units concurrently -- roughly max(AES,GHASH)
     per iteration rather than AES+GHASH. */
  {
    uint64x2_t cg[8];
    int have_prev = 0;
    while (l >= 128) {
      uint8x16_t st8[8], k, iv8[8], ov8[8];
      uint32x4_t bv = vreinterpretq_u32_u8(vld1q_u8(ctr));
      uint32_t c0 = __builtin_bswap32(vgetq_lane_u32(bv, 3));   /* big-endian counter */
      int r, b;
      for (b = 0; b < 8; b++)
        st8[b] = vreinterpretq_u8_u32(vsetq_lane_u32(__builtin_bswap32(c0 + (uint32_t)b), bv, 3));
      for (r = 0; r < Nr-1; r++) { k = vld1q_u8(rk+16*r);
        for (b = 0; b < 8; b++) st8[b] = vaesmcq_u8(vaeseq_u8(st8[b], k)); }
      { uint8x16_t klast1=vld1q_u8(rk+16*(Nr-1)), klast=vld1q_u8(rk+16*Nr);
        for (b = 0; b < 8; b++) st8[b] = veorq_u8(vaeseq_u8(st8[b], klast1), klast); }
      if (have_prev) acc = gcm_agg8(acc, cg, Hp);   /* fold prev, overlaps AES above */
      for (b = 0; b < 8; b++) {
        iv8[b] = vld1q_u8(in+16*b);
        ov8[b] = veorq_u8(iv8[b], st8[b]);
        vst1q_u8(out+16*b, ov8[b]);
        cg[b] = gcm_revbits(vreinterpretq_u64_u8(encrypt ? ov8[b] : iv8[b]));
      }
      have_prev = 1;
      vst1q_u8(ctr, vreinterpretq_u8_u32(vsetq_lane_u32(__builtin_bswap32(c0 + 8u), bv, 3)));
      in += 128; out += 128; l -= 128;
    }
    if (have_prev) acc = gcm_agg8(acc, cg, Hp);      /* final set */
  }
  while (l >= 64) {
    uint8x16_t s0, s1, s2, s3, k, i0, i1, i2, i3, o0, o1, o2, o3, g0, g1, g2, g3;
    uint32x4_t bv = vreinterpretq_u32_u8(vld1q_u8(ctr));
    uint32_t c0 = __builtin_bswap32(vgetq_lane_u32(bv, 3));
    int r;
    s0=vreinterpretq_u8_u32(vsetq_lane_u32(__builtin_bswap32(c0),    bv, 3));
    s1=vreinterpretq_u8_u32(vsetq_lane_u32(__builtin_bswap32(c0+1u), bv, 3));
    s2=vreinterpretq_u8_u32(vsetq_lane_u32(__builtin_bswap32(c0+2u), bv, 3));
    s3=vreinterpretq_u8_u32(vsetq_lane_u32(__builtin_bswap32(c0+3u), bv, 3));
    for (r=0;r<Nr-1;r++){ k=vld1q_u8(rk+16*r);
      s0=vaesmcq_u8(vaeseq_u8(s0,k)); s1=vaesmcq_u8(vaeseq_u8(s1,k));
      s2=vaesmcq_u8(vaeseq_u8(s2,k)); s3=vaesmcq_u8(vaeseq_u8(s3,k)); }
    { uint8x16_t klast1=vld1q_u8(rk+16*(Nr-1)), klast=vld1q_u8(rk+16*Nr);
      s0=veorq_u8(vaeseq_u8(s0,klast1),klast); s1=veorq_u8(vaeseq_u8(s1,klast1),klast);
      s2=veorq_u8(vaeseq_u8(s2,klast1),klast); s3=veorq_u8(vaeseq_u8(s3,klast1),klast); }
    i0=vld1q_u8(in); i1=vld1q_u8(in+16); i2=vld1q_u8(in+32); i3=vld1q_u8(in+48);
    o0=veorq_u8(i0,s0); o1=veorq_u8(i1,s1); o2=veorq_u8(i2,s2); o3=veorq_u8(i3,s3);
    vst1q_u8(out,o0); vst1q_u8(out+16,o1); vst1q_u8(out+32,o2); vst1q_u8(out+48,o3);
    g0 = encrypt?o0:i0; g1 = encrypt?o1:i1; g2 = encrypt?o2:i2; g3 = encrypt?o3:i3;
    acc = gcm_agg4(acc,
                   gcm_revbits(vreinterpretq_u64_u8(g0)), gcm_revbits(vreinterpretq_u64_u8(g1)),
                   gcm_revbits(vreinterpretq_u64_u8(g2)), gcm_revbits(vreinterpretq_u64_u8(g3)),
                   H1, H2, H3, H4);
    vst1q_u8(ctr, vreinterpretq_u8_u32(vsetq_lane_u32(__builtin_bswap32(c0+4u), bv, 3)));
    in += 64; out += 64; l -= 64;
  }
  while (l > 0) {
    intptr_t n = l < 16 ? l : 16;
    unsigned char ks[16], ob[16];
    rktcrypto_aes_enc_block(rk, Nr, ctr, ks);
    for (i = 0; i < n; i++) ob[i] = in[i] ^ ks[i];
    for (i = 0; i < n; i++) out[i] = ob[i];
    memset(blk, 0, 16);
    for (i = 0; i < n; i++) blk[i] = encrypt ? ob[i] : in[i];
    acc = gcm_ghash1(acc, gcm_revbits(vreinterpretq_u64_u8(vld1q_u8(blk))), h0, h1);
    inc32(ctr);
    in += n; out += n; l -= n;
  }

  { uint64_t abits=(uint64_t)aad_len<<3, cbits=(uint64_t)len<<3;
    for (i=0;i<8;i++) blk[i]=(unsigned char)(abits>>(56-8*i));
    for (i=0;i<8;i++) blk[8+i]=(unsigned char)(cbits>>(56-8*i)); }
  acc = gcm_ghash1(acc, gcm_revbits(vreinterpretq_u64_u8(vld1q_u8(blk))), h0, h1);

  vst1q_u8(s, vrbitq_u8(vreinterpretq_u8_u64(acc)));
  memcpy(j0, nonce, 12); j0[12]=0;j0[13]=0;j0[14]=0;j0[15]=1;
  rktcrypto_aes_enc_block(rk, Nr, j0, ej0);
  for (i=0;i<16;i++) tag[i] = s[i] ^ ej0[i];
}

/* AES-GMAC (SP 800-38D): the GCM authenticator over `msg` treated entirely as
   AAD, with empty plaintext and a 12-byte IV, for AES-128/192/256. Only two
   block encryptions run (H and E(J0)); the cost is the GHASH over msg, which
   reuses the same aggregated hardware path as the AEAD. */
void rktcrypto_aes_gmac(const unsigned char *key, intptr_t keylen, const unsigned char iv[12],
                        const unsigned char *msg, intptr_t len, unsigned char tag[16])
{
  unsigned char rk[240], zero[16], hb[16], blk[16], j0[16], ej0[16], s[16];
  uint64x2_t H1, H2, H3, H4, acc;
  uint64_t h0, h1;
  intptr_t l = len;
  int Nr, i;

  if (keylen != 16 && keylen != 24 && keylen != 32) { memset(tag, 0, 16); return; }
  Nr = rktcrypto_aes_expand_key(key, keylen, rk);
  memset(zero, 0, 16);
  rktcrypto_aes_enc_block(rk, Nr, zero, hb);           /* H = AES_K(0) */
  H1 = gcm_revbits(vreinterpretq_u64_u8(vld1q_u8(hb)));
  H2 = gcm_gfmul_n(H1, H1); H3 = gcm_gfmul_n(H2, H1); H4 = gcm_gfmul_n(H3, H1);
  h0 = vgetq_lane_u64(H1, 0); h1 = vgetq_lane_u64(H1, 1);
  acc = vdupq_n_u64(0);

  while (l >= 64) {
    acc = gcm_agg4(acc,
                   gcm_revbits(vreinterpretq_u64_u8(vld1q_u8(msg))),
                   gcm_revbits(vreinterpretq_u64_u8(vld1q_u8(msg+16))),
                   gcm_revbits(vreinterpretq_u64_u8(vld1q_u8(msg+32))),
                   gcm_revbits(vreinterpretq_u64_u8(vld1q_u8(msg+48))),
                   H1, H2, H3, H4);
    msg += 64; l -= 64;
  }
  while (l >= 16) { acc = gcm_ghash1(acc, gcm_revbits(vreinterpretq_u64_u8(vld1q_u8(msg))), h0, h1); msg += 16; l -= 16; }
  if (l > 0) { memset(blk, 0, 16); for (i = 0; i < l; i++) blk[i] = msg[i];
    acc = gcm_ghash1(acc, gcm_revbits(vreinterpretq_u64_u8(vld1q_u8(blk))), h0, h1); }

  { uint64_t abits = (uint64_t)len << 3;                /* len(aad) || len(ct)=0 */
    for (i=0;i<8;i++) blk[i]=(unsigned char)(abits>>(56-8*i));
    for (i=8;i<16;i++) blk[i]=0; }
  acc = gcm_ghash1(acc, gcm_revbits(vreinterpretq_u64_u8(vld1q_u8(blk))), h0, h1);

  vst1q_u8(s, vrbitq_u8(vreinterpretq_u8_u64(acc)));
  memcpy(j0, iv, 12); j0[12]=0;j0[13]=0;j0[14]=0;j0[15]=1;
  rktcrypto_aes_enc_block(rk, Nr, j0, ej0);
  for (i=0;i<16;i++) tag[i] = s[i] ^ ej0[i];
}

#else  /* portable, constant-time bit-by-bit GHASH */

/* GF(2^128) multiply z = x * h, NIST bit ordering (block byte 0 bit 7
   is the most significant). Represented as two big-endian uint64_t. */
static void ghash_mul(uint64_t z[2], const uint64_t h[2], const unsigned char x[16])
{
  uint64_t vh = h[0], vl = h[1];
  uint64_t zh = 0, zl = 0;
  int i;

  for (i = 0; i < 128; i++) {
    /* bit i of x, from the most significant bit of byte 0 */
    uint64_t bit = (uint64_t)((x[i >> 3] >> (7 - (i & 7))) & 1);
    uint64_t mask = 0 - bit;
    uint64_t lsb, rmask;

    zh ^= vh & mask;
    zl ^= vl & mask;

    /* v >>= 1 (128-bit), with reduction by R = 0xe1||0^120 if LSB set */
    lsb = vl & 1;
    vl = (vl >> 1) | (vh << 63);
    vh = vh >> 1;
    rmask = 0 - lsb;
    vh ^= 0xe100000000000000ULL & rmask;
  }
  z[0] = zh; z[1] = zl;
}

static void be_store128(unsigned char out[16], const uint64_t z[2])
{
  int i;
  for (i = 0; i < 8; i++) out[i]     = (unsigned char)(z[0] >> (56 - 8 * i));
  for (i = 0; i < 8; i++) out[8 + i] = (unsigned char)(z[1] >> (56 - 8 * i));
}

/* GHASH state update: acc = (acc ^ block) * H. */
static void ghash_block(uint64_t acc[2], const uint64_t h[2], const unsigned char *block)
{
  unsigned char x[16];
  uint64_t z[2];
  int i;
  be_store128(x, acc);
  for (i = 0; i < 16; i++) x[i] ^= block[i];
  ghash_mul(z, h, x);
  acc[0] = z[0]; acc[1] = z[1];
}

static void ghash_bytes(uint64_t acc[2], const uint64_t h[2],
                        const unsigned char *data, intptr_t len)
{
  unsigned char block[16];
  intptr_t i;
  while (len >= 16) {
    ghash_block(acc, h, data);
    data += 16; len -= 16;
  }
  if (len > 0) {
    memset(block, 0, 16);
    for (i = 0; i < len; i++) block[i] = data[i];
    ghash_block(acc, h, block);
  }
}
/* Portable GMAC (GCM auth over msg-as-AAD, empty ciphertext) — same FIPS
   construction as the NEON path, over the portable bit-by-bit GHASH. */
void rktcrypto_aes_gmac(const unsigned char *key, intptr_t keylen, const unsigned char iv[12],
                        const unsigned char *msg, intptr_t len, unsigned char tag[16])
{
  unsigned char rk[240], zero[16], hblock[16], lenblock[16], s[16], j0[16], ej0[16];
  uint64_t h[2], acc[2] = {0, 0};
  int Nr, i;
  if (keylen != 16 && keylen != 24 && keylen != 32) { memset(tag, 0, 16); return; }
  Nr = rktcrypto_aes_expand_key(key, keylen, rk);
  memset(zero, 0, 16);
  rktcrypto_aes_enc_block(rk, Nr, zero, hblock);            /* H = AES_K(0^128) */
  h[0] = 0; h[1] = 0;
  for (i = 0; i < 8; i++)  h[0] = (h[0] << 8) | hblock[i];
  for (i = 8; i < 16; i++) h[1] = (h[1] << 8) | hblock[i];
  ghash_bytes(acc, h, msg, len);                            /* msg authenticated as AAD */
  { uint64_t abits = (uint64_t)len << 3;                    /* len(aad) || len(ct)=0 */
    for (i = 0; i < 8; i++) lenblock[i]     = (unsigned char)(abits >> (56 - 8 * i));
    for (i = 8; i < 16; i++) lenblock[i] = 0; }
  ghash_block(acc, h, lenblock);
  be_store128(s, acc);
  memcpy(j0, iv, 12); j0[12] = 0; j0[13] = 0; j0[14] = 0; j0[15] = 1;
  rktcrypto_aes_enc_block(rk, Nr, j0, ej0);
  for (i = 0; i < 16; i++) tag[i] = s[i] ^ ej0[i];
}
#endif

static void inc32(unsigned char ctr[16])
{
  uint32_t c = ((uint32_t)ctr[12] << 24) | ((uint32_t)ctr[13] << 16)
             | ((uint32_t)ctr[14] << 8) | (uint32_t)ctr[15];
  c++;
  ctr[12] = (unsigned char)(c >> 24); ctr[13] = (unsigned char)(c >> 16);
  ctr[14] = (unsigned char)(c >> 8);  ctr[15] = (unsigned char)c;
}

/* CTR-mode keystream XOR, starting from counter block `ctr`. The AES
   block itself uses the hardware path; the CTR latency is not the
   AES-GCM bottleneck (GHASH's serial reduction and the two-pass memory
   traffic are), so a wider pipeline here did not help in practice. */
static void __attribute__((unused))
gctr(const unsigned char rk[240], unsigned char ctr[16],
                 const unsigned char *in, unsigned char *out, intptr_t len, int Nr)
{
  unsigned char ks[16];
#if defined(__x86_64__) || defined(__i386__)
  if (rktcrypto_cpu_has(RKTCRYPTO_CPU_X86_AESNI)) {
    rktcrypto_aes_ctr_x86(rk, Nr, ctr, in, out, len, 1);   /* eight blocks in flight */
    return;
  }
#endif
  while (len > 0) {
    intptr_t n = (len < 16) ? len : 16, i;
    rktcrypto_aes_enc_block(rk, Nr, ctr, ks);
    for (i = 0; i < n; i++) out[i] = in[i] ^ ks[i];
    inc32(ctr);
    in += n; out += n; len -= n;
  }
}

/* Computes J0 (12-byte nonce only), the GHASH over aad/ct/lens, and the tag. `tag` receives
   16 bytes; ej0_pre = E(J0) when the caller computed it alongside H (NULL: computed here). */
static void __attribute__((unused))
gcm_tag(const unsigned char rk[240], const unsigned char *ej0_pre, const unsigned char nonce[12],
                    const unsigned char *aad, intptr_t aad_len,
                    const unsigned char *ct, intptr_t ct_len,
                    const uint64_t h[2], unsigned char tag[16], int Nr)
{
  unsigned char j0[16], ej0[16], s[16];
  int i;

  /* J0 = nonce || 0x00000001; issued first so that its AES chain overlaps the GHASH */
  if (ej0_pre) memcpy(ej0, ej0_pre, 16);
  else {
    memcpy(j0, nonce, 12);
    j0[12] = 0; j0[13] = 0; j0[14] = 0; j0[15] = 1;
    rktcrypto_aes_enc_block(rk, Nr, j0, ej0);
  }

#if defined(__ARM_FEATURE_AES) || defined(__ARM_FEATURE_CRYPTO)
  gcm_ghash_hw(h, aad, aad_len, ct, ct_len, s);
#else
# if defined(__x86_64__) || defined(__i386__)
  if (rktcrypto_cpu_has(RKTCRYPTO_CPU_X86_PCLMUL)) {
    rktcrypto_ghash_x86(h, aad, aad_len, ct, ct_len, s);
  } else
# endif
  {
    uint64_t acc[2] = {0, 0};
    unsigned char lenblock[16];
    ghash_bytes(acc, h, aad, aad_len);
    ghash_bytes(acc, h, ct, ct_len);
    /* len(AAD) || len(C) in bits, each 64-bit big-endian */
    {
      uint64_t abits = (uint64_t)aad_len << 3, cbits = (uint64_t)ct_len << 3;
      for (i = 0; i < 8; i++) lenblock[i]     = (unsigned char)(abits >> (56 - 8 * i));
      for (i = 0; i < 8; i++) lenblock[8 + i] = (unsigned char)(cbits >> (56 - 8 * i));
    }
    ghash_block(acc, h, lenblock);
    be_store128(s, acc);
  }
#endif

  for (i = 0; i < 16; i++) tag[i] = s[i] ^ ej0[i];
}

/* the schedule, H = AES_K(0^128) and E(J0) = AES_K(nonce || 1) in one go: the two block encryptions
   are independent, so an interleaved pass costs one AES latency instead of two (ej0 may be NULL) */
static int gcm_setup(const unsigned char *key, intptr_t keylen, const unsigned char nonce[12],
                     unsigned char rk[240], uint64_t h[2], unsigned char *ej0)
{
  unsigned char zero[16], hblock[16], j0[16];
  int Nr, i;
  Nr = rktcrypto_aes_expand_key(key, keylen, rk);
  memset(zero, 0, 16);
  if (ej0) {
    memcpy(j0, nonce, 12);
    j0[12] = 0; j0[13] = 0; j0[14] = 0; j0[15] = 1;
    rktcrypto_aes_enc_block2(rk, Nr, zero, j0, hblock, ej0);
  } else
    rktcrypto_aes_enc_block(rk, Nr, zero, hblock);
  h[0] = 0; h[1] = 0;
  for (i = 0; i < 8; i++) h[0] = (h[0] << 8) | hblock[i];
  for (i = 8; i < 16; i++) h[1] = (h[1] << 8) | hblock[i];
  return Nr;
}

#if defined(__x86_64__) && defined(__ELF__)
/* Fused VAES + VPCLMULQDQ path (rktasm/x86 kernels): GHASH of the aad, then one sweep that
   encrypts or decrypts 256-byte chunks while folding the ciphertext into the GHASH
   accumulator, then the sub-256-byte tails on the CTR and GHASH paths, the lengths block
   and the tag. Mirrors gcm_hw. Returns 0 (nothing done) when the CPU lacks the extensions
   or the message is shorter than one chunk; the caller then takes the two-pass path. */
/* 3: the VAES/VPCLMULQDQ/AVX-512 kernel; 2: AES-NI/PCLMULQDQ with AVX2 (VEX); 1: the same on SSSE3
   (legacy encodings, aligned copies of the schedule and table); 0: no fused kernel */
static int gcm_x86_fused_ready(void)
{
  if (rktcrypto_cpu_has(RKTCRYPTO_CPU_X86_VAES) && rktcrypto_cpu_has(RKTCRYPTO_CPU_X86_VPCLMULQDQ) &&
      rktcrypto_cpu_has(RKTCRYPTO_CPU_X86_AVX512)) return 3;
  if (!(rktcrypto_cpu_has(RKTCRYPTO_CPU_X86_AESNI) && rktcrypto_cpu_has(RKTCRYPTO_CPU_X86_PCLMUL))) return 0;
  if (rktcrypto_cpu_has(RKTCRYPTO_CPU_X86_AVX2)) return 2;
  if (rktcrypto_cpu_has(RKTCRYPTO_CPU_X86_SSSE3)) return 1;
  return 0;
}
/* htab_pre: the table of an expanded key, or NULL to build it here; ej0_pre: E(J0) when the caller
   computed it alongside H, or NULL */
static int gcm_x86_fused(const unsigned char rk[240], const uint64_t h[2], const unsigned char *htab_pre,
                         const unsigned char *ej0_pre, const unsigned char nonce[12],
                         const unsigned char *aad, intptr_t aad_len,
                         const unsigned char *in, unsigned char *out, intptr_t len,
                         int encrypt, unsigned char tag[16], int Nr)
{
  unsigned char htab_local[1280] __attribute__((aligned(64))), rk_local[240] __attribute__((aligned(16)));
  unsigned char acc[16], ctr[16], j0[16], ej0[16], lenblock[16];
  const unsigned char *htab = htab_pre ? htab_pre : htab_local;
  struct rktcrypto_gcm_vaes_ctx c;
  intptr_t done;
  int i, tier = gcm_x86_fused_ready();
  /* below 256 bytes the table build outweighs the fused kernels on every tier (Zen 5, cycles per
     seal call: 128 B 792 vs 976-1026 fused, 192 B 913 vs 1110-1140; at 256 B the tiers tie or win
     (tier 3: 988 vs 1259 two-pass), at 384 B tier 3 is 20% ahead) */
  if (!tier || len < 256) return 0;
  if (!htab_pre) rktcrypto_gcm_vaes_setup(h, htab_local);
  if (tier == 1) {   /* the SSE kernel reads the schedule and the table with aligned legacy operands */
    if (htab_pre) { memcpy(htab_local, htab_pre, 1280); htab = htab_local; }
    memcpy(rk_local, rk, 240); rk = rk_local;
  }
  if (ej0_pre) memcpy(ej0, ej0_pre, 16);
  else {   /* issued before the bulk so that its AES chain overlaps the GHASH/CTR work */
    memcpy(j0, nonce, 12);
    j0[12] = 0; j0[13] = 0; j0[14] = 0; j0[15] = 1;
    rktcrypto_aes_enc_block(rk, Nr, j0, ej0);
  }
  memset(acc, 0, 16);
  rktcrypto_ghash_region_x86(htab + 1024, acc, aad, aad_len);
  memcpy(ctr, nonce, 12);
  ctr[12] = 0; ctr[13] = 0; ctr[14] = 0; ctr[15] = 2;
  c.rk = rk; c.htab = htab; c.ctr = ctr; c.acc = acc; c.nr = Nr; c.enc = encrypt;
  done = tier == 3 ? rktcrypto_gcm_crypt_vaes(&c, in, out, len)
       : tier == 2 ? rktcrypto_gcm_crypt_aesni(&c, in, out, len)
       : rktcrypto_gcm_crypt_aesni_sse(&c, in, out, len);
  if (done < len) {
    /* the ciphertext is GHASHed before it is overwritten when decrypting in place */
    if (encrypt) {
      rktcrypto_aes_ctr_x86(rk, Nr, ctr, in + done, out + done, len - done, 1);
      rktcrypto_ghash_region_x86(htab + 1024, acc, out + done, len - done);
    } else {
      rktcrypto_ghash_region_x86(htab + 1024, acc, in + done, len - done);
      rktcrypto_aes_ctr_x86(rk, Nr, ctr, in + done, out + done, len - done, 1);
    }
  }
  { uint64_t abits = (uint64_t)aad_len << 3, cbits = (uint64_t)len << 3;
    for (i = 0; i < 8; i++) lenblock[i]     = (unsigned char)(abits >> (56 - 8 * i));
    for (i = 0; i < 8; i++) lenblock[8 + i] = (unsigned char)(cbits >> (56 - 8 * i)); }
  rktcrypto_ghash_region_x86(htab + 1024, acc, lenblock, 16);
  for (i = 0; i < 16; i++) tag[i] = acc[15 - i] ^ ej0[i];   /* acc is byte-reversed */
  return 1;
}
#endif

/* Shared AES-GCM seal/open cores over a variable key length (16/24/32). Nr is
   passed as a literal (14 for AES-256, 10 for AES-128) so the always-inlined
   gcm_hw specializes its round loops per suite -- AES-256 codegen is unchanged. */
/* seal over a prepared key schedule (htab: the fused kernel's table when already built, else NULL) */
static int gcm_seal_rk(const unsigned char rk[240], const uint64_t h[2], const unsigned char *htab,
                       const unsigned char *ej0, const unsigned char nonce[12],
                       const unsigned char *aad, intptr_t aad_start, intptr_t aad_end,
                       const unsigned char *pt, intptr_t pt_start, intptr_t pt_end,
                       unsigned char *out, intptr_t out_start, int Nr)
{
  intptr_t pt_len = pt_end - pt_start, aad_len = aad_end - aad_start;
  unsigned char *ct = out + out_start;

  if (pt_len < 0 || aad_len < 0) return 0;
  (void)htab; (void)ej0;
#if defined(__ARM_FEATURE_AES) || defined(__ARM_FEATURE_CRYPTO)
  gcm_hw(rk, h, nonce, aad + aad_start, aad_len, pt + pt_start, ct, pt_len, 1, ct + pt_len, Nr);
#else
# if defined(__x86_64__) && defined(__ELF__)
  if (gcm_x86_fused(rk, h, htab, ej0, nonce, aad + aad_start, aad_len, pt + pt_start, ct, pt_len, 1, ct + pt_len, Nr))
    return 1;
# endif
  { unsigned char ctr[16];
    memcpy(ctr, nonce, 12);
    ctr[12] = 0; ctr[13] = 0; ctr[14] = 0; ctr[15] = 2;
    gctr(rk, ctr, pt + pt_start, ct, pt_len, Nr);
    gcm_tag(rk, ej0, nonce, aad + aad_start, aad_len, ct, pt_len, h, ct + pt_len, Nr); }
#endif
  return 1;
}

static int gcm_seal_core(const unsigned char *key, intptr_t keylen, const unsigned char nonce[12],
                         const unsigned char *aad, intptr_t aad_start, intptr_t aad_end,
                         const unsigned char *pt, intptr_t pt_start, intptr_t pt_end,
                         unsigned char *out, intptr_t out_start, int Nr)
{
  unsigned char rk[240], ej0[16];
  uint64_t h[2];
  gcm_setup(key, keylen, nonce, rk, h, ej0);
  return gcm_seal_rk(rk, h, NULL, ej0, nonce, aad, aad_start, aad_end, pt, pt_start, pt_end, out, out_start, Nr);
}

static int gcm_open_rk(const unsigned char rk[240], const uint64_t h[2], const unsigned char *htab,
                       const unsigned char *ej0, const unsigned char nonce[12],
                       const unsigned char *aad, intptr_t aad_start, intptr_t aad_end,
                       const unsigned char *ct, intptr_t ct_start, intptr_t ct_end,
                       unsigned char *out, intptr_t out_start, int Nr)
{
  unsigned char tag[16];
  intptr_t total = ct_end - ct_start, aad_len = aad_end - aad_start, ct_len;
  const unsigned char *cbody = ct + ct_start;

  if (total < 16 || aad_len < 0) return 0;
  ct_len = total - 16;
  (void)htab; (void)ej0;
#if defined(__ARM_FEATURE_AES) || defined(__ARM_FEATURE_CRYPTO)
  gcm_hw(rk, h, nonce, aad + aad_start, aad_len, cbody, out + out_start, ct_len, 0, tag, Nr);
  if (!rktcrypto_ct_bytes_equal(tag, 0, cbody + ct_len, 0, 16)) {
    memset(out + out_start, 0, (size_t)ct_len);
    return 0;
  }
  return 1;
#else
# if defined(__x86_64__) && defined(__ELF__)
  if (gcm_x86_fused(rk, h, htab, ej0, nonce, aad + aad_start, aad_len, cbody, out + out_start, ct_len, 0, tag, Nr)) {
    if (!rktcrypto_ct_bytes_equal(tag, 0, cbody + ct_len, 0, 16)) {
      memset(out + out_start, 0, (size_t)ct_len);   /* decrypted before the check: wipe */
      return 0;
    }
    return 1;
  }
# endif
  gcm_tag(rk, ej0, nonce, aad + aad_start, aad_len, cbody, ct_len, h, tag, Nr);
  if (!rktcrypto_ct_bytes_equal(tag, 0, cbody + ct_len, 0, 16))
    return 0;
  { unsigned char ctr[16];
    memcpy(ctr, nonce, 12);
    ctr[12] = 0; ctr[13] = 0; ctr[14] = 0; ctr[15] = 2;
    gctr(rk, ctr, cbody, out + out_start, ct_len, Nr); }
  return 1;
#endif
}

static int gcm_open_core(const unsigned char *key, intptr_t keylen, const unsigned char nonce[12],
                         const unsigned char *aad, intptr_t aad_start, intptr_t aad_end,
                         const unsigned char *ct, intptr_t ct_start, intptr_t ct_end,
                         unsigned char *out, intptr_t out_start, int Nr)
{
  unsigned char rk[240], ej0[16];
  uint64_t h[2];
  gcm_setup(key, keylen, nonce, rk, h, ej0);
  return gcm_open_rk(rk, h, NULL, ej0, nonce, aad, aad_start, aad_end, ct, ct_start, ct_end, out, out_start, Nr);
}

/* ---- expanded keys: the schedule, the hash key and (x86-64 ELF, fused path available) its table ---- */
int rktcrypto_aesgcm_expand_key(const unsigned char *key, intptr_t keylen, struct rktcrypto_aead_xkey *k)
{
  k->nr = (uint32_t)gcm_setup(key, keylen, NULL, k->rk, k->h, NULL);
  k->htab_valid = 0;
#if defined(__x86_64__) && defined(__ELF__)
  if (gcm_x86_fused_ready()) { rktcrypto_gcm_vaes_setup(k->h, k->htab); k->htab_valid = 1; }
#endif
  return 1;
}
int rktcrypto_aesgcm_seal_x(const struct rktcrypto_aead_xkey *k, const unsigned char nonce[12],
                            const unsigned char *aad, intptr_t aad_start, intptr_t aad_end,
                            const unsigned char *pt, intptr_t pt_start, intptr_t pt_end,
                            unsigned char *out, intptr_t out_start)
{
  const unsigned char *htab = k->htab_valid ? k->htab : NULL;
  return k->nr == 14
    ? gcm_seal_rk(k->rk, k->h, htab, NULL, nonce, aad, aad_start, aad_end, pt, pt_start, pt_end, out, out_start, 14)
    : gcm_seal_rk(k->rk, k->h, htab, NULL, nonce, aad, aad_start, aad_end, pt, pt_start, pt_end, out, out_start, 10);
}
int rktcrypto_aesgcm_open_x(const struct rktcrypto_aead_xkey *k, const unsigned char nonce[12],
                            const unsigned char *aad, intptr_t aad_start, intptr_t aad_end,
                            const unsigned char *ct, intptr_t ct_start, intptr_t ct_end,
                            unsigned char *out, intptr_t out_start)
{
  const unsigned char *htab = k->htab_valid ? k->htab : NULL;
  return k->nr == 14
    ? gcm_open_rk(k->rk, k->h, htab, NULL, nonce, aad, aad_start, aad_end, ct, ct_start, ct_end, out, out_start, 14)
    : gcm_open_rk(k->rk, k->h, htab, NULL, nonce, aad, aad_start, aad_end, ct, ct_start, ct_end, out, out_start, 10);
}

int rktcrypto_aes256gcm_seal(const unsigned char key[32], const unsigned char nonce[12],
                             const unsigned char *aad, intptr_t aad_start, intptr_t aad_end,
                             const unsigned char *pt, intptr_t pt_start, intptr_t pt_end,
                             unsigned char *out, intptr_t out_start)
{ return gcm_seal_core(key, 32, nonce, aad, aad_start, aad_end, pt, pt_start, pt_end, out, out_start, 14); }

int rktcrypto_aes256gcm_open(const unsigned char key[32], const unsigned char nonce[12],
                             const unsigned char *aad, intptr_t aad_start, intptr_t aad_end,
                             const unsigned char *ct, intptr_t ct_start, intptr_t ct_end,
                             unsigned char *out, intptr_t out_start)
{ return gcm_open_core(key, 32, nonce, aad, aad_start, aad_end, ct, ct_start, ct_end, out, out_start, 14); }

int rktcrypto_aes128gcm_seal(const unsigned char key[16], const unsigned char nonce[12],
                             const unsigned char *aad, intptr_t aad_start, intptr_t aad_end,
                             const unsigned char *pt, intptr_t pt_start, intptr_t pt_end,
                             unsigned char *out, intptr_t out_start)
{ return gcm_seal_core(key, 16, nonce, aad, aad_start, aad_end, pt, pt_start, pt_end, out, out_start, 10); }

int rktcrypto_aes128gcm_open(const unsigned char key[16], const unsigned char nonce[12],
                             const unsigned char *aad, intptr_t aad_start, intptr_t aad_end,
                             const unsigned char *ct, intptr_t ct_start, intptr_t ct_end,
                             unsigned char *out, intptr_t out_start)
{ return gcm_open_core(key, 16, nonce, aad, aad_start, aad_end, ct, ct_start, ct_end, out, out_start, 10); }
