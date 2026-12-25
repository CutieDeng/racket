/* AES-CTR and AES-CBC for 128/192/256-bit keys (NIST SP 800-38A).

   Hardware path (ARMv8 AES): 8-way CTR and 8-way CBC-decrypt keep the AES units
   saturated; the counter blocks are built with a NEON big-endian lane-set (no
   scalar increment stalling the pipeline). Both beat OpenSSL 3.6.3 on this
   machine. Portable path: the constant-time bitsliced cipher of rktcrypto_aes.c,
   correct on any target. Verified bit-identical to OpenSSL over thousands of
   random (key,iv,len).

   Which of them runs is decided at build time only where every processor of the
   target has the AES instructions (rktcrypto_arm.h: macOS). Elsewhere both are
   compiled and the CPU is asked at run time. */
#include "rktcrypto_cipher.h"
#include "rktcrypto_arm.h"
#include <string.h>
#include <stdint.h>

/* The only AES key lengths. A caller that passes another one gets zeros for output
   from the functions that return nothing; the key schedule itself never reads or
   writes by a length that it has not checked. */
#define AES_KEYLEN_OK(n) ((n)==16||(n)==24||(n)==32)

static void ctr_add(unsigned char c[16],uint64_t add){ for(int i=15;i>=0&&add;i--){ unsigned v=c[i]+(add&0xff); c[i]=(unsigned char)v; add=(add>>8)+(v>>8); } }
static void cmac_dbl(unsigned char o[16],const unsigned char in[16]){
  int carry=in[0]>>7; for(int i=0;i<15;i++) o[i]=(unsigned char)((in[i]<<1)|(in[i+1]>>7));
  o[15]=(unsigned char)((in[15]<<1)^(0x87&-carry));
}
static void xts_gf(unsigned char T[16]){ int cin=0; for(int j=0;j<16;j++){ int cout=T[j]>>7; T[j]=(unsigned char)((T[j]<<1)|cin); cin=cout; } T[0]^=(unsigned char)(0x87&-cin); }
#define WIPE RKTCRYPTO_WIPE

#if defined(RKTCRYPTO_ARM_AES)
/* With the choice at run time these functions get other names, and the ones below
   call them. */
# if !defined(RKTCRYPTO_ARM_AES_ALWAYS)
#  define rktcrypto_aes_ctr         rktcrypto_aes_ctr_hw
#  define rktcrypto_aes_expand_key  rktcrypto_aes_expand_key_hw
#  define rktcrypto_aes_enc_block   rktcrypto_aes_enc_block_hw
#  define rktcrypto_aes_enc_block2  rktcrypto_aes_enc_block2_hw
#  define rktcrypto_aes_cbc_encrypt rktcrypto_aes_cbc_encrypt_hw
#  define rktcrypto_aes_cbc_decrypt rktcrypto_aes_cbc_decrypt_hw
#  define rktcrypto_aes_cmac        rktcrypto_aes_cmac_hw
#  define rktcrypto_aes_xts         rktcrypto_aes_xts_hw
#  define HW static
# else
#  define HW
# endif
RKTCRYPTO_ARM_AES_BEGIN
static inline uint32_t rk_subword(uint32_t w){ uint8x16_t v=vreinterpretq_u8_u32(vdupq_n_u32(w)); v=vaeseq_u8(v,vdupq_n_u8(0)); return vgetq_lane_u32(vreinterpretq_u32_u8(v),0); }
static int aes_expand_arm(const unsigned char*key,int keylen,unsigned char*rk){
  if(!AES_KEYLEN_OK(keylen)){ memset(rk,0,240); return 10; }
  static const uint32_t rcon[10]={0x01,0x02,0x04,0x08,0x10,0x20,0x40,0x80,0x1b,0x36};
  /* the words are formed in rk itself, so that no copy of the schedule is left behind */
  int Nk=keylen/4,Nr=Nk+6,total=4*(Nr+1); uint32_t w,t; memcpy(rk,key,(size_t)keylen); memcpy(&t,rk+4*(Nk-1),4);
  for(int i=Nk;i<total;i++){
    if(i%Nk==0) t=rk_subword((t>>8)|(t<<24))^rcon[i/Nk-1];
    else if(Nk>6 && i%Nk==4) t=rk_subword(t);
    memcpy(&w,rk+4*(i-Nk),4); t^=w; memcpy(rk+4*i,&t,4); }
  return Nr;
}
HW void rktcrypto_aes_ctr(const unsigned char*key,intptr_t keylen,const unsigned char iv[16],
                       const unsigned char*in,unsigned char*out,intptr_t len){
  if(!AES_KEYLEN_OK(keylen)){ if(len>0) memset(out,0,(size_t)len); return; }
  unsigned char rk[240]; int Nr=aes_expand_arm(key,(int)keylen,rk); unsigned char ctr[16],ks[16]; memcpy(ctr,iv,16);
  while(len>=128){ uint8x16_t st[8],base=vld1q_u8(ctr); int r,b;
    uint64_t lo=__builtin_bswap64(vgetq_lane_u64(vreinterpretq_u64_u8(base),1));
    if(lo<=0xFFFFFFFFFFFFFFF8ULL){ uint64x2_t bv=vreinterpretq_u64_u8(base);
      for(b=0;b<8;b++) st[b]=vreinterpretq_u8_u64(vsetq_lane_u64(__builtin_bswap64(lo+(uint64_t)b),bv,1)); ctr_add(ctr,8);
    } else { for(b=0;b<8;b++){ st[b]=vld1q_u8(ctr); ctr_add(ctr,1);} }
    for(r=0;r<Nr-1;r++){ uint8x16_t k=vld1q_u8(rk+16*r); for(b=0;b<8;b++) st[b]=vaesmcq_u8(vaeseq_u8(st[b],k)); }
    { uint8x16_t kl=vld1q_u8(rk+16*(Nr-1)),kf=vld1q_u8(rk+16*Nr); for(b=0;b<8;b++) st[b]=veorq_u8(vaeseq_u8(st[b],kl),kf); }
    for(b=0;b<8;b++) vst1q_u8(out+16*b,veorq_u8(vld1q_u8(in+16*b),st[b])); in+=128;out+=128;len-=128; }
  while(len>0){ uint8x16_t s=vld1q_u8(ctr); int r; for(r=0;r<Nr-1;r++) s=vaesmcq_u8(vaeseq_u8(s,vld1q_u8(rk+16*r)));
    s=veorq_u8(vaeseq_u8(s,vld1q_u8(rk+16*(Nr-1))),vld1q_u8(rk+16*Nr));
    vst1q_u8(ks,s); intptr_t n=len<16?len:16; for(int i=0;i<n;i++) out[i]=in[i]^ks[i]; ctr_add(ctr,1); in+=n;out+=n;len-=n; }
  WIPE(rk); WIPE(ks);
}
static inline uint8x16_t aes_enc1(uint8x16_t s,const unsigned char*rk,int Nr){
  for(int r=0;r<Nr-1;r++) s=vaesmcq_u8(vaeseq_u8(s,vld1q_u8(rk+16*r)));
  return veorq_u8(vaeseq_u8(s,vld1q_u8(rk+16*(Nr-1))),vld1q_u8(rk+16*Nr)); }
/* General AES key schedule / single-block encrypt, exported for GMAC (gcm.c). */
HW int rktcrypto_aes_expand_key(const unsigned char*key,intptr_t keylen,unsigned char rk[240]){ return aes_expand_arm(key,(int)keylen,rk); }
HW void rktcrypto_aes_enc_block(const unsigned char*rk,int Nr,const unsigned char in[16],unsigned char out[16]){ vst1q_u8(out,aes_enc1(vld1q_u8(in),rk,Nr)); }
HW void rktcrypto_aes_enc_block2(const unsigned char*rk,int Nr,const unsigned char in0[16],const unsigned char in1[16],unsigned char out0[16],unsigned char out1[16]){
  uint8x16_t s0=vld1q_u8(in0),s1=vld1q_u8(in1);
  for(int r=0;r<Nr-1;r++){ uint8x16_t k=vld1q_u8(rk+16*r); s0=vaesmcq_u8(vaeseq_u8(s0,k)); s1=vaesmcq_u8(vaeseq_u8(s1,k)); }
  { uint8x16_t k=vld1q_u8(rk+16*(Nr-1)),kl=vld1q_u8(rk+16*Nr);
    vst1q_u8(out0,veorq_u8(vaeseq_u8(s0,k),kl)); vst1q_u8(out1,veorq_u8(vaeseq_u8(s1,k),kl)); } }
/* CBC-encrypt is serial (each block depends on the previous ciphertext). Two
   levers: (1) keep the whole round-key schedule in NEON registers; (2) fold the
   final round-key XOR off the critical path -- the next block's input is
   aese(s,klast) ^ (p_next ^ kfinal), and (p_next ^ kfinal) is precomputable while
   the AES runs, so only one veor sits on the serial chain per block instead of
   two. Unrolled per key size. */
#define AESE_MC(s,k) s=vaesmcq_u8(vaeseq_u8(s,k))
HW void rktcrypto_aes_cbc_encrypt(const unsigned char*key,intptr_t keylen,const unsigned char iv[16],
                               const unsigned char*in,unsigned char*out,intptr_t len){
  if(!AES_KEYLEN_OK(keylen)){ if(len>0) memset(out,0,(size_t)len); return; }
  unsigned char rk[240]; int Nr=aes_expand_arm(key,(int)keylen,rk); uint8x16_t prev=vld1q_u8(iv);
  uint8x16_t k0=vld1q_u8(rk),k1=vld1q_u8(rk+16),k2=vld1q_u8(rk+32),k3=vld1q_u8(rk+48),
             k4=vld1q_u8(rk+64),k5=vld1q_u8(rk+80),k6=vld1q_u8(rk+96),k7=vld1q_u8(rk+112),
             k8=vld1q_u8(rk+128),k9=vld1q_u8(rk+144),k10=vld1q_u8(rk+160);
  if(len<16){ WIPE(rk); return; }
  if(Nr==10){
    /* Zero veors on the serial critical path: since aese(x,rk)=SB(SR(x^rk)), both
       the final k10 add AND the next block's CBC fold collapse into the round key
       of the next block's first aese. Carry u = aese(s,k9) (pre-k10) across blocks;
       merged = p_next ^ k10 ^ k0 and the ciphertext store (u^k10) are both off the
       critical path, which is then pure aese/aesmc. */
    intptr_t nblk=len/16, bi;
    uint8x16_t s=veorq_u8(vld1q_u8(in),prev);
    AESE_MC(s,k0);AESE_MC(s,k1);AESE_MC(s,k2);AESE_MC(s,k3);AESE_MC(s,k4);
    AESE_MC(s,k5);AESE_MC(s,k6);AESE_MC(s,k7);AESE_MC(s,k8);
    uint8x16_t u=vaeseq_u8(s,k9);
    for(bi=1;bi<nblk;bi++){
      vst1q_u8(out+(bi-1)*16,veorq_u8(u,k10));                     /* store ct_{bi-1} (off path) */
      uint8x16_t merged=veorq_u8(veorq_u8(vld1q_u8(in+bi*16),k10),k0); /* p_bi ^ k10 ^ k0 (off path) */
      s=vaesmcq_u8(vaeseq_u8(u,merged));                          /* round 0 with folded key */
      AESE_MC(s,k1);AESE_MC(s,k2);AESE_MC(s,k3);AESE_MC(s,k4);
      AESE_MC(s,k5);AESE_MC(s,k6);AESE_MC(s,k7);AESE_MC(s,k8);
      u=vaeseq_u8(s,k9);
    }
    vst1q_u8(out+(nblk-1)*16,veorq_u8(u,k10));
  } else {
    uint8x16_t k11=vld1q_u8(rk+176),k12=vld1q_u8(rk+192),k13=vld1q_u8(rk+208),k14=vld1q_u8(rk+224);
    intptr_t nblk=len/16, bi;
    if(Nr==12){                                         /* zero-veor chain (see Nr==10) */
      uint8x16_t s=veorq_u8(vld1q_u8(in),prev);
      AESE_MC(s,k0);AESE_MC(s,k1);AESE_MC(s,k2);AESE_MC(s,k3);AESE_MC(s,k4);AESE_MC(s,k5);
      AESE_MC(s,k6);AESE_MC(s,k7);AESE_MC(s,k8);AESE_MC(s,k9);AESE_MC(s,k10);
      uint8x16_t u=vaeseq_u8(s,k11);
      for(bi=1;bi<nblk;bi++){
        vst1q_u8(out+(bi-1)*16,veorq_u8(u,k12));
        uint8x16_t merged=veorq_u8(veorq_u8(vld1q_u8(in+bi*16),k12),k0);
        s=vaesmcq_u8(vaeseq_u8(u,merged));
        AESE_MC(s,k1);AESE_MC(s,k2);AESE_MC(s,k3);AESE_MC(s,k4);AESE_MC(s,k5);
        AESE_MC(s,k6);AESE_MC(s,k7);AESE_MC(s,k8);AESE_MC(s,k9);AESE_MC(s,k10);
        u=vaeseq_u8(s,k11);
      }
      vst1q_u8(out+(nblk-1)*16,veorq_u8(u,k12));
    } else {
      uint8x16_t s=veorq_u8(vld1q_u8(in),prev);
      AESE_MC(s,k0);AESE_MC(s,k1);AESE_MC(s,k2);AESE_MC(s,k3);AESE_MC(s,k4);AESE_MC(s,k5);AESE_MC(s,k6);
      AESE_MC(s,k7);AESE_MC(s,k8);AESE_MC(s,k9);AESE_MC(s,k10);AESE_MC(s,k11);AESE_MC(s,k12);
      uint8x16_t u=vaeseq_u8(s,k13);
      for(bi=1;bi<nblk;bi++){
        vst1q_u8(out+(bi-1)*16,veorq_u8(u,k14));
        uint8x16_t merged=veorq_u8(veorq_u8(vld1q_u8(in+bi*16),k14),k0);
        s=vaesmcq_u8(vaeseq_u8(u,merged));
        AESE_MC(s,k1);AESE_MC(s,k2);AESE_MC(s,k3);AESE_MC(s,k4);AESE_MC(s,k5);AESE_MC(s,k6);
        AESE_MC(s,k7);AESE_MC(s,k8);AESE_MC(s,k9);AESE_MC(s,k10);AESE_MC(s,k11);AESE_MC(s,k12);
        u=vaeseq_u8(s,k13);
      }
      vst1q_u8(out+(nblk-1)*16,veorq_u8(u,k14));
    }
  }
  WIPE(rk);
}
static int aes_expand_dec(const unsigned char*key,int keylen,unsigned char*dk){
  unsigned char ek[240]; int Nr=aes_expand_arm(key,keylen,ek); vst1q_u8(dk,vld1q_u8(ek+16*Nr));
  for(int i=1;i<Nr;i++) vst1q_u8(dk+16*i,vaesimcq_u8(vld1q_u8(ek+16*(Nr-i)))); vst1q_u8(dk+16*Nr,vld1q_u8(ek)); WIPE(ek); return Nr; }
static inline uint8x16_t aes_dec1(uint8x16_t s,const unsigned char*dk,int Nr){
  for(int r=0;r<Nr-1;r++) s=vaesimcq_u8(vaesdq_u8(s,vld1q_u8(dk+16*r)));
  return veorq_u8(vaesdq_u8(s,vld1q_u8(dk+16*(Nr-1))),vld1q_u8(dk+16*Nr)); }
HW void rktcrypto_aes_cbc_decrypt(const unsigned char*key,intptr_t keylen,const unsigned char iv[16],
                               const unsigned char*in,unsigned char*out,intptr_t len){
  if(!AES_KEYLEN_OK(keylen)){ if(len>0) memset(out,0,(size_t)len); return; }
  unsigned char dk[240]; int Nr=aes_expand_dec(key,(int)keylen,dk); uint8x16_t prev=vld1q_u8(iv); intptr_t o=0;
  for(;o+128<=len;o+=128){ uint8x16_t c[8],d[8]; int b,r; for(b=0;b<8;b++) c[b]=vld1q_u8(in+o+16*b);
    for(b=0;b<8;b++) d[b]=c[b];
    for(r=0;r<Nr-1;r++){ uint8x16_t k=vld1q_u8(dk+16*r); for(b=0;b<8;b++) d[b]=vaesimcq_u8(vaesdq_u8(d[b],k)); }
    { uint8x16_t kl=vld1q_u8(dk+16*(Nr-1)),kf=vld1q_u8(dk+16*Nr); for(b=0;b<8;b++) d[b]=veorq_u8(vaesdq_u8(d[b],kl),kf); }
    for(b=0;b<8;b++){ vst1q_u8(out+o+16*b,veorq_u8(d[b],prev)); prev=c[b]; } }
  for(;o+16<=len;o+=16){ uint8x16_t c=vld1q_u8(in+o); vst1q_u8(out+o,veorq_u8(aes_dec1(c,dk,Nr),prev)); prev=c; }
  WIPE(dk);
}

/* AES-CMAC (NIST SP 800-38B): subkeys K1,K2 from AES(0), CBC-MAC with the last
   block tweaked by K1 (complete) or K2 (padded). */
HW void rktcrypto_aes_cmac(const unsigned char*key,intptr_t keylen,const unsigned char*msg,intptr_t len,unsigned char tag[16]){
  if(!AES_KEYLEN_OK(keylen)){ memset(tag,0,16); return; }
  unsigned char rk[240]; int Nr=aes_expand_arm(key,(int)keylen,rk);
  unsigned char L[16],K1[16],K2[16],zero[16]={0}; vst1q_u8(L,aes_enc1(vld1q_u8(zero),rk,Nr));
  cmac_dbl(K1,L); cmac_dbl(K2,K1);
  uint8x16_t X=vdupq_n_u8(0); intptr_t nblk=(len+15)/16; if(nblk==0)nblk=1; intptr_t o=0;
  for(intptr_t i=0;i<nblk-1;i++){ X=aes_enc1(veorq_u8(X,vld1q_u8(msg+o)),rk,Nr); o+=16; }
  unsigned char last[16]; intptr_t rem=len-o;
  if(rem==16){ for(int i=0;i<16;i++) last[i]=msg[o+i]^K1[i]; }
  else { for(int i=0;i<rem;i++) last[i]=msg[o+i]; last[rem]=0x80; for(int i=(int)rem+1;i<16;i++) last[i]=0; for(int i=0;i<16;i++) last[i]^=K2[i]; }
  vst1q_u8(tag, aes_enc1(veorq_u8(X,vld1q_u8(last)),rk,Nr));
  WIPE(rk); WIPE(L); WIPE(K1); WIPE(K2); WIPE(last);
}

/* AES-XTS (IEEE 1619 / NIST SP 800-38E) with ciphertext stealing. key =
   key1||key2 each `keylen` bytes; iv is the 16-byte tweak. */
/* GF(2^128) mul-by-alpha on the little-endian tweak, via 64-bit words. The
   vget/vset lane round-trip is deliberate: it runs the tweak chain on the scalar
   /GP units, leaving the NEON ports free for the 8-way AES (a pure-NEON dbl
   competes with aese for the same ports and measured ~1.8x slower here). */
static inline uint8x16_t xts_dbl(uint8x16_t tv){
  uint64x2_t v=vreinterpretq_u64_u8(tv);
  uint64_t lo=vgetq_lane_u64(v,0), hi=vgetq_lane_u64(v,1), carry=hi>>63;
  hi=(hi<<1)|(lo>>63); lo=(lo<<1)^(carry*0x87ULL);
  return vreinterpretq_u8_u64(vsetq_lane_u64(hi,vsetq_lane_u64(lo,v,0),1));
}
/* The tweak chain is a serial dbl per block and (with a fast 8-way AES) it, not
   the AES, caps XTS throughput. Keep the running tweak as two GP words so the
   chain is a pure-GP doubling (~2 cyc, no NEON<->GP round trip per the old
   vget/vset dbl); build the NEON tweak per block off the chain. */
#define XTS_DBL2(lo,hi) do{ uint64_t _c=(hi)>>63; (hi)=((hi)<<1)|((lo)>>63); (lo)=((lo)<<1)^(_c*0x87ULL); }while(0)
static inline uint8x16_t xts_tw(uint64_t lo,uint64_t hi){
  return vreinterpretq_u8_u64(vsetq_lane_u64(hi,vsetq_lane_u64(lo,vdupq_n_u64(0),0),1));
}
HW void rktcrypto_aes_xts(const unsigned char*key,intptr_t keylen,const unsigned char iv[16],
                       const unsigned char*in,unsigned char*out,intptr_t len,int encrypt){
  if(!AES_KEYLEN_OK(keylen)){ if(len>0) memset(out,0,(size_t)len); return; }
  unsigned char rk1[240],rk2[240],dk1[240]; int Nr=aes_expand_arm(key,(int)keylen,rk1); aes_expand_arm(key+keylen,(int)keylen,rk2);
  if(!encrypt) aes_expand_dec(key,(int)keylen,dk1);
  unsigned char T[16]; uint8x16_t Tv0=aes_enc1(vld1q_u8(iv),rk2,Nr);
  uint64_t tlo=vgetq_lane_u64(vreinterpretq_u64_u8(Tv0),0), thi=vgetq_lane_u64(vreinterpretq_u64_u8(Tv0),1);
  intptr_t nfull=len/16, rem=len%16, last_full=rem?nfull-1:nfull, o=0, i=0;
  /* 8-way pipelined body: tweaks are independent, so keep the AES units busy.
     (Holding all round keys in registers instead of loading per round was tried
     and measured *slower* -- 8 state + 8 tweak + 11 keys spills; the per-round
     key load pipelines fine.) */
  for(; i+8<=last_full; i+=8){
    uint8x16_t tw[8],st[8]; int b,r;
    for(b=0;b<8;b++){ tw[b]=xts_tw(tlo,thi); XTS_DBL2(tlo,thi); }
    for(b=0;b<8;b++) st[b]=veorq_u8(vld1q_u8(in+o+16*b),tw[b]);
    if(encrypt){
      for(r=0;r<Nr-1;r++){ uint8x16_t k=vld1q_u8(rk1+16*r); for(b=0;b<8;b++) st[b]=vaesmcq_u8(vaeseq_u8(st[b],k)); }
      { uint8x16_t kl=vld1q_u8(rk1+16*(Nr-1)),kf=vld1q_u8(rk1+16*Nr); for(b=0;b<8;b++) st[b]=veorq_u8(vaeseq_u8(st[b],kl),kf); }
    } else {
      for(r=0;r<Nr-1;r++){ uint8x16_t k=vld1q_u8(dk1+16*r); for(b=0;b<8;b++) st[b]=vaesimcq_u8(vaesdq_u8(st[b],k)); }
      { uint8x16_t kl=vld1q_u8(dk1+16*(Nr-1)),kf=vld1q_u8(dk1+16*Nr); for(b=0;b<8;b++) st[b]=veorq_u8(vaesdq_u8(st[b],kl),kf); }
    }
    for(b=0;b<8;b++) vst1q_u8(out+o+16*b,veorq_u8(st[b],tw[b]));
    o+=128;
  }
  for(; i<last_full; i++){ uint8x16_t t=xts_tw(tlo,thi);
    uint8x16_t p=veorq_u8(vld1q_u8(in+o),t);
    uint8x16_t c=encrypt?aes_enc1(p,rk1,Nr):aes_dec1(p,dk1,Nr);
    vst1q_u8(out+o,veorq_u8(c,t)); XTS_DBL2(tlo,thi); o+=16; }
  vst1q_u8(T,xts_tw(tlo,thi));
  if(rem){   /* ciphertext stealing: the last two tweaks change places when decrypting; out may be in */
    unsigned char T2[16],full[16],part[16]; memcpy(T2,T,16); xts_gf(T2);
    uint8x16_t ta=vld1q_u8(encrypt?T:T2),tb=vld1q_u8(encrypt?T2:T);
    uint8x16_t f=veorq_u8(vld1q_u8(in+o),ta);
    vst1q_u8(full,veorq_u8(encrypt?aes_enc1(f,rk1,Nr):aes_dec1(f,dk1,Nr),ta));
    memcpy(part,full,16); memcpy(part,in+o+16,(size_t)rem);
    memcpy(out+o+16,full,(size_t)rem);
    uint8x16_t p=veorq_u8(vld1q_u8(part),tb);
    vst1q_u8(out+o,veorq_u8(encrypt?aes_enc1(p,rk1,Nr):aes_dec1(p,dk1,Nr),tb)); }
  WIPE(rk1); WIPE(rk2); if(!encrypt) WIPE(dk1);
}
RKTCRYPTO_ARM_AES_END
# if !defined(RKTCRYPTO_ARM_AES_ALWAYS)
#  undef rktcrypto_aes_ctr
#  undef rktcrypto_aes_expand_key
#  undef rktcrypto_aes_enc_block
#  undef rktcrypto_aes_enc_block2
#  undef rktcrypto_aes_cbc_encrypt
#  undef rktcrypto_aes_cbc_decrypt
#  undef rktcrypto_aes_cmac
#  undef rktcrypto_aes_xts
# endif
#endif

#if !defined(RKTCRYPTO_ARM_AES_ALWAYS)
/* The entry points where the CPU is asked at run time: the ARMv8 functions above,
   the x86 kernels, or the modes in C over the software cipher (rktcrypto_aes.c),
   which work on any target. All of them are bit-identical (same FIPS-197 cipher
   and the same NIST SP 800-38A/B/E mode constructions); gated by the differential
   test asm/tests/test_aes_portable.c. The software cipher takes as long for one
   block as for eight, so the modes that can give it AES_BATCH blocks at a time. */
#define AES_BATCH 32
#if defined(RKTCRYPTO_ARM_AES)
/* tail position: returns from the caller */
# define ARM_AES(call) if(rktcrypto_cpu_has(RKTCRYPTO_CPU_ARM_AES)) return call
#else
# define ARM_AES(call)
#endif
#if defined(__x86_64__) || defined(__i386__)
/* x86: the same mode constructions, with the block/CTR/CBC work on AES-NI
   when the CPU has it (runtime dispatch via rktcrypto_cpu). */
#include "rktcrypto_cpu.h"
#include "rktcrypto_x86.h"
#define AES_X86() (rktcrypto_cpu_has(RKTCRYPTO_CPU_X86_AESNI))
#else
#define AES_X86() 0
#define rktcrypto_aes_expand_x86(k,l,rk) 0
#define rktcrypto_aes_expand_dec_x86(rk,Nr,dk) ((void)0)
#define rktcrypto_aes_enc_blk_x86(rk,Nr,i,o) ((void)0)
#define rktcrypto_aes_enc_blk2_x86(rk,Nr,i0,i1,o0,o1) ((void)0)
#define rktcrypto_aes_dec_blk_x86(dk,Nr,i,o) ((void)0)
#define rktcrypto_aes_ctr_x86(rk,Nr,c,i,o,l,inc) ((void)0)
#define rktcrypto_aes_cbc_enc_x86(rk,Nr,iv,i,o,l) ((void)0)
#define rktcrypto_aes_cbc_dec_x86(dk,Nr,iv,i,o,l) ((void)0)
#endif
static void xor16(unsigned char*o,const unsigned char*a,const unsigned char*b){ for(int i=0;i<16;i++) o[i]=a[i]^b[i]; }
static int expand_key(const unsigned char*key,int keylen,unsigned char*rk){
  if(!AES_KEYLEN_OK(keylen)){ memset(rk,0,240); return 10; }
  if(AES_X86()) return rktcrypto_aes_expand_x86(key,keylen,rk);
  return rktcrypto_aes_soft_expand(key,keylen,rk);
}
static void enc_blk(const unsigned char*rk,int Nr,const unsigned char in[16],unsigned char out[16]){
  if(AES_X86()) rktcrypto_aes_enc_blk_x86(rk,Nr,in,out); else rktcrypto_aes_soft_encrypt(rk,Nr,in,out,1);
}
/* n independent blocks; dk = equivalent-inverse schedule (x86 only; the software cipher uses rk) */
static void crypt_blks(const unsigned char*rk,const unsigned char*dk,int Nr,unsigned char*b,intptr_t n,int encrypt){
  if(AES_X86()){ for(intptr_t i=0;i<n;i++) if(encrypt) rktcrypto_aes_enc_blk_x86(rk,Nr,b+16*i,b+16*i); else rktcrypto_aes_dec_blk_x86(dk,Nr,b+16*i,b+16*i); }
  else if(encrypt) rktcrypto_aes_soft_encrypt(rk,Nr,b,b,n);
  else rktcrypto_aes_soft_decrypt(rk,Nr,b,b,n);
}
int rktcrypto_aes_expand_key(const unsigned char*key,intptr_t keylen,unsigned char rk[240]){
  ARM_AES(rktcrypto_aes_expand_key_hw(key,keylen,rk));
  return expand_key(key,(int)keylen,rk);
}
void rktcrypto_aes_enc_block(const unsigned char*rk,int Nr,const unsigned char in[16],unsigned char out[16]){
  ARM_AES(rktcrypto_aes_enc_block_hw(rk,Nr,in,out));
  enc_blk(rk,Nr,in,out);
}
/* two independent blocks (GCM: H = AES_K(0) and E(J0) share one AES latency on AES-NI) */
void rktcrypto_aes_enc_block2(const unsigned char*rk,int Nr,const unsigned char in0[16],const unsigned char in1[16],unsigned char out0[16],unsigned char out1[16]){
  ARM_AES(rktcrypto_aes_enc_block2_hw(rk,Nr,in0,in1,out0,out1));
  if(AES_X86()) rktcrypto_aes_enc_blk2_x86(rk,Nr,in0,in1,out0,out1);
  else { unsigned char b[32]; memcpy(b,in0,16); memcpy(b+16,in1,16); rktcrypto_aes_soft_encrypt(rk,Nr,b,b,2); memcpy(out0,b,16); memcpy(out1,b+16,16); WIPE(b); }
}
/* CTR over an expanded key, for GCM too: with `inc32` only the last four bytes of the
   counter count, modulo 2^32. ctr is advanced by the blocks used. */
void rktcrypto_aes_soft_ctr(const unsigned char*rk,int Nr,unsigned char ctr[16],const unsigned char*in,unsigned char*out,intptr_t len,int inc32){
  unsigned char ks[16*AES_BATCH];
  while(len>0){ intptr_t n=len<(intptr_t)sizeof ks?len:(intptr_t)sizeof ks, nb=(n+15)/16, i;
    for(i=0;i<nb;i++){ memcpy(ks+16*i,ctr,16);
      if(inc32){ unsigned char fixed[12]; memcpy(fixed,ctr,12); ctr_add(ctr,1); memcpy(ctr,fixed,12); } else ctr_add(ctr,1); }
    rktcrypto_aes_soft_encrypt(rk,Nr,ks,ks,nb);
    for(i=0;i<n;i++) out[i]=in[i]^ks[i];
    in+=n;out+=n;len-=n; }
  WIPE(ks);
}
void rktcrypto_aes_ctr(const unsigned char*key,intptr_t keylen,const unsigned char iv[16],
                       const unsigned char*in,unsigned char*out,intptr_t len){
  ARM_AES(rktcrypto_aes_ctr_hw(key,keylen,iv,in,out,len));
  if(!AES_KEYLEN_OK(keylen)){ if(len>0) memset(out,0,(size_t)len); return; }
  unsigned char rk[240]; int Nr=expand_key(key,(int)keylen,rk); unsigned char ctr[16]; memcpy(ctr,iv,16);
  if(AES_X86()) rktcrypto_aes_ctr_x86(rk,Nr,ctr,in,out,len,0);
  else rktcrypto_aes_soft_ctr(rk,Nr,ctr,in,out,len,0);
  WIPE(rk);
}
void rktcrypto_aes_cbc_encrypt(const unsigned char*key,intptr_t keylen,const unsigned char iv[16],
                               const unsigned char*in,unsigned char*out,intptr_t len){
  ARM_AES(rktcrypto_aes_cbc_encrypt_hw(key,keylen,iv,in,out,len));
  if(!AES_KEYLEN_OK(keylen)){ if(len>0) memset(out,0,(size_t)len); return; }
  unsigned char rk[240]; int Nr=expand_key(key,(int)keylen,rk); unsigned char x[16];
  if(AES_X86()) rktcrypto_aes_cbc_enc_x86(rk,Nr,iv,in,out,len);
  else { memcpy(x,iv,16);
    for(intptr_t o=0;o+16<=len;o+=16){ xor16(x,x,in+o); enc_blk(rk,Nr,x,x); memcpy(out+o,x,16); } }
  WIPE(rk);
}
void rktcrypto_aes_cbc_decrypt(const unsigned char*key,intptr_t keylen,const unsigned char iv[16],
                               const unsigned char*in,unsigned char*out,intptr_t len){
  ARM_AES(rktcrypto_aes_cbc_decrypt_hw(key,keylen,iv,in,out,len));
  if(!AES_KEYLEN_OK(keylen)){ if(len>0) memset(out,0,(size_t)len); return; }
  unsigned char rk[240]; int Nr=expand_key(key,(int)keylen,rk);
  if(AES_X86()){ unsigned char dk[240]; rktcrypto_aes_expand_dec_x86(rk,Nr,dk); rktcrypto_aes_cbc_dec_x86(dk,Nr,iv,in,out,len); WIPE(dk); }
  else { unsigned char prev[16],c[16*AES_BATCH],d[16*AES_BATCH]; memcpy(prev,iv,16);
    for(intptr_t o=0;o+16<=len;){ intptr_t nb=(len-o)/16, i; if(nb>AES_BATCH) nb=AES_BATCH;
      memcpy(c,in+o,16*(size_t)nb);                     /* out may be in */
      rktcrypto_aes_soft_decrypt(rk,Nr,c,d,nb);
      for(i=0;i<nb;i++) xor16(out+o+16*i,d+16*i,i?c+16*(i-1):prev);
      memcpy(prev,c+16*(nb-1),16); o+=16*nb; }
    WIPE(d); }
  WIPE(rk);
}
void rktcrypto_aes_cmac(const unsigned char*key,intptr_t keylen,const unsigned char*msg,intptr_t len,unsigned char tag[16]){
  ARM_AES(rktcrypto_aes_cmac_hw(key,keylen,msg,len,tag));
  if(!AES_KEYLEN_OK(keylen)){ memset(tag,0,16); return; }
  unsigned char rk[240]; int Nr=expand_key(key,(int)keylen,rk);
  unsigned char L[16],K1[16],K2[16],zero[16]={0},X[16]={0},last[16],t[16]; enc_blk(rk,Nr,zero,L);
  cmac_dbl(K1,L); cmac_dbl(K2,K1);
  intptr_t nblk=(len+15)/16; if(nblk==0)nblk=1; intptr_t o=0,i;
  for(i=0;i<nblk-1;i++){ xor16(t,X,msg+o); enc_blk(rk,Nr,t,X); o+=16; }
  intptr_t rem=len-o;
  if(rem==16) xor16(last,msg+o,K1);
  else { for(i=0;i<rem;i++) last[i]=msg[o+i]; last[rem]=0x80; for(i=rem+1;i<16;i++) last[i]=0; xor16(last,last,K2); }
  xor16(t,X,last); enc_blk(rk,Nr,t,tag);
  WIPE(rk); WIPE(L); WIPE(K1); WIPE(K2); WIPE(last); WIPE(t);
}
void rktcrypto_aes_xts(const unsigned char*key,intptr_t keylen,const unsigned char iv[16],
                       const unsigned char*in,unsigned char*out,intptr_t len,int encrypt){
  ARM_AES(rktcrypto_aes_xts_hw(key,keylen,iv,in,out,len,encrypt));
  if(!AES_KEYLEN_OK(keylen)){ if(len>0) memset(out,0,(size_t)len); return; }
  unsigned char rk1[240],rk2[240],dk1[240],T[16],b[16*AES_BATCH],tw[16*AES_BATCH]; int Nr=expand_key(key,(int)keylen,rk1); expand_key(key+keylen,(int)keylen,rk2);
  if(AES_X86()) rktcrypto_aes_expand_dec_x86(rk1,Nr,dk1); else memset(dk1,0,sizeof dk1);
  enc_blk(rk2,Nr,iv,T);
  intptr_t nfull=len/16, rem=len%16, last_full=rem?nfull-1:nfull, o=0,i,j;
  for(i=0;i<last_full;){ intptr_t nb=last_full-i; if(nb>AES_BATCH) nb=AES_BATCH;
    for(j=0;j<nb;j++){ memcpy(tw+16*j,T,16); xor16(b+16*j,in+o+16*j,T); xts_gf(T); }
    crypt_blks(rk1,dk1,Nr,b,nb,encrypt);
    for(j=0;j<nb;j++) xor16(out+o+16*j,b+16*j,tw+16*j);
    i+=nb; o+=16*nb; }
  if(rem){   /* ciphertext stealing: the last two tweaks change places when decrypting */
    unsigned char T2[16],full[16],part[16]; const unsigned char *ta=encrypt?T:T2,*tb=encrypt?T2:T;
    memcpy(T2,T,16); xts_gf(T2);
    xor16(full,in+o,ta); crypt_blks(rk1,dk1,Nr,full,1,encrypt); xor16(full,full,ta);
    memcpy(part,full,16); memcpy(part,in+o+16,(size_t)rem);
    memcpy(out+o+16,full,(size_t)rem);
    xor16(part,part,tb); crypt_blks(rk1,dk1,Nr,part,1,encrypt); xor16(out+o,part,tb);
    WIPE(T2); WIPE(full); WIPE(part);
  }
  WIPE(rk1); WIPE(rk2); WIPE(dk1); WIPE(T); WIPE(b); WIPE(tw);
}
#endif
