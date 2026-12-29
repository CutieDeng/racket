/* Generic NIST prime-curve engine for P-384 (secp384r1) and P-521
   (secp521r1): variable-width Montgomery field/scalar arithmetic plus the
   Renes-Costello-Batina complete addition formulas for a = -3 (no
   exceptional cases, so the scalar ladder is uniform), ECDH and
   ECDSA. P-256 keeps its dedicated hardware path; these two reuse a
   portable engine. From scratch, no external code. */

#include "rktcrypto_private.h"
#include "rktcrypto_scalar.h"
#include <string.h>
#include <stdint.h>

typedef uint64_t u64;
typedef unsigned __int128 u128;
#define MAXL SCALAR_MAXL
#define INLINE static inline __attribute__((always_inline))
/* the widths of the curves with their loop counts known to the compiler */
#define BY_WIDTH(nl,CALL) do{ switch(nl){ case 4: CALL(4); break; case 6: CALL(6); break; case 8: CALL(8); break; default: CALL(9); } }while(0)

typedef struct {
  int nl, nbytes, pbits, nbits;
  int hash_alg;               /* digest for ECDSA (SHA-384 / SHA-512) */
  int fast;                   /* 521 or 384 = special-prime reduction; 0 = Montgomery */
  int a_m3;                   /* 1 = curve coefficient a == -3 (NIST); 0 = general a (brainpool) */
  u64 p[MAXL], n[MAXL], b[MAXL], gx[MAXL], gy[MAXL];
  u64 rr_p[MAXL], rr_n[MAXL], amont[MAXL], b3mont[MAXL], bmont[MAXL], n0_p, n0_n;
  void *comb;                 /* per-curve fixed-base comb table (jpt[topnib][16]) */
} curve;

/* ---- generic fixed-MAXL bignum (only low nl limbs are significant) ---- */
static void bn_zero(u64 *a){ int i; for(i=0;i<MAXL;i++) a[i]=0; }
static void bn_cpy(u64 *r,const u64 *a){ int i; for(i=0;i<MAXL;i++) r[i]=a[i]; }
static int bn_cmp(const u64 *a,const u64 *b,int nl){ int i; for(i=nl-1;i>=0;i--){ if(a[i]<b[i])return -1; if(a[i]>b[i])return 1; } return 0; }
static int bn_iszero(const u64 *a,int nl){ int i; u64 x=0; for(i=0;i<nl;i++) x|=a[i]; return x==0; }
static u64 bn_add(u64 *r,const u64 *a,const u64 *b,int nl){ int i; u64 c=0; for(i=0;i<nl;i++){ u128 s=(u128)a[i]+b[i]+c; r[i]=(u64)s; c=(u64)(s>>64); } return c; }
static u64 bn_sub(u64 *r,const u64 *a,const u64 *b,int nl){ int i; u64 br=0; for(i=0;i<nl;i++){ u128 d=(u128)a[i]-b[i]-br; r[i]=(u64)d; br=(u64)((d>>64)&1); } return br; }
/* r = (top:s) - m if that is not negative, else s; (top:s) < 2m, no branch on the values */
INLINE void sub_final(u64 *r,const u64 *s,u64 top,const u64 *m,int nl){
  u64 t[MAXL],br=0,keep; int i;
  for(i=0;i<nl;i++) t[i]=subb(s[i],m[i],&br);
  keep=rktcrypto_ct_barrier((u64)0-(br&(top^1)));
  for(i=0;i<nl;i++) r[i]=t[i]^((s[i]^t[i])&keep);
}
INLINE void add_mod(u64 *r,const u64 *a,const u64 *b,const u64 *m,int nl){
  u64 s[MAXL],c=0; int i;
  for(i=0;i<nl;i++) s[i]=addc(a[i],b[i],&c);
  sub_final(r,s,c,m,nl);
}
INLINE void sub_mod(u64 *r,const u64 *a,const u64 *b,const u64 *m,int nl){
  u64 s[MAXL],c=0,br=0,add; int i;
  for(i=0;i<nl;i++) s[i]=subb(a[i],b[i],&br);
  add=rktcrypto_ct_barrier((u64)0-br);
  for(i=0;i<nl;i++) r[i]=addc(s[i],m[i]&add,&c);
}

/* 1 when 0 < k < n, without a trace of where k and n differ */
static int scalar_in_range(const u64 *k,const u64 *n,int nl){
  u64 br=0,x=0; int i;
  for(i=0;i<nl;i++){ (void)subb(k[i],n[i],&br); x|=k[i]; }
  return (int)(br&((x|(0-x))>>63));
}
static void bytes_to_limbs(u64 *a,const unsigned char *s,int nbytes,int nl){
  int i; bn_zero(a);
  for(i=0;i<nbytes;i++){ int bit=(nbytes-1-i)*8; a[bit/64]|=(u64)s[i]<<(bit%64); }
  (void)nl;
}
static void limbs_to_bytes(unsigned char *s,const u64 *a,int nbytes){
  int i; for(i=0;i<nbytes;i++){ int bit=(nbytes-1-i)*8; s[i]=(unsigned char)(a[bit/64]>>(bit%64)); }
}

/* Montgomery CIOS multiply: r = a*b*R^-1 mod m, R = 2^(64*nl). */
#if defined(__aarch64__) && defined(__APPLE__)
/* Generic-width CIOS Montgomery multiply in rktasm (rktcrypto_mont_cios_asm.S):
   the fp_mul kernel for the generic-prime curves (brainpool nl=4/6/8). */
extern void mont_cios_asm(u64 *r,const u64 *a,const u64 *b,const u64 *m,
                          u64 n0,u64 nl,u64 *t);
static void montmul(u64 *r,const u64 *a,const u64 *b,const u64 *m,u64 n0,int nl){
  u64 t[MAXL+2]; int k;
  mont_cios_asm(r,a,b,m,n0,(u64)nl,t);
  for(k=nl;k<MAXL;k++) r[k]=0;
}
#else
INLINE void montmul_n(u64 *r,const u64 *a,const u64 *b,const u64 *m,u64 n0,int nl){
  u64 t[MAXL+1]; int i,j; for(i=0;i<=nl;i++) t[i]=0;
  for(i=0;i<nl;i++){            /* t = (t + a*b[i] + q*m) / 2^64, a carry for each product */
    u128 x=(u128)a[0]*b[i]+t[0],y; u64 q=(u64)x*n0,c=(u64)(x>>64),d;
    y=(u128)q*m[0]+(u64)x; d=(u64)(y>>64);
    for(j=1;j<nl;j++){
      x=(u128)a[j]*b[i]+t[j]+c; c=(u64)(x>>64);
      y=(u128)q*m[j]+(u64)x+d; d=(u64)(y>>64);
      t[j-1]=(u64)y;
    }
    x=(u128)t[nl]+c+d; t[nl-1]=(u64)x; t[nl]=(u64)(x>>64);
  }
  sub_final(r,t,t[nl],m,nl);
  for(i=nl;i<MAXL;i++) r[i]=0;
}
static void montmul(u64 *r,const u64 *a,const u64 *b,const u64 *m,u64 n0,int nl){
#define CALL(K) montmul_n(r,a,b,m,n0,K)
  BY_WIDTH(nl,CALL);
#undef CALL
}
#endif
static u64 mont_n0(u64 m0){ u64 x=1; int i; for(i=0;i<6;i++) x*=2-m0*x; return (u64)(0-x); }
static void compute_rr(u64 *rr,const u64 *m,int nl){
  u64 t[MAXL]; int i; bn_zero(t); t[0]=1;   /* t = 1; double 2*nl*64 times mod m */
  for(i=0;i<2*64*nl;i++){ u64 c=bn_add(t,t,t,nl); if(c || bn_cmp(t,m,nl)>=0) bn_sub(t,t,m,nl); }
  bn_cpy(rr,t);
}
static void to_mont(u64 *r,const u64 *a,const u64 *m,const u64 *rr,u64 n0,int nl){ montmul(r,a,rr,m,n0,nl); }
static void from_mont(u64 *r,const u64 *a,const u64 *m,u64 n0,int nl){ u64 one[MAXL]; bn_zero(one); one[0]=1; montmul(r,a,one,m,n0,nl); }

#if defined(__aarch64__)
/* Operand-scanning asm multiplies (rktcrypto_ecc_asm.S): 7.7 ns (6-limb, P-384)
   and 16.2 ns (9-limb, P-521) vs the C Comba's 18.9 / 37.7 ns. */
extern void mul_plain6(u64 *r,const u64 *a,const u64 *b);
extern void mul_plain9(u64 *r,const u64 *a,const u64 *b);
#endif
/* Product-scanning (Comba) wide multiply: prod[0..2nl-1] = a*b. Each column is
   an independent set of products accumulated into a 3-word register carry
   (c0,c1,c2), which exposes more instruction-level parallelism than the
   row-schoolbook carry chain. */
INLINE void mul_wide_n(u64 *prod,const u64 *a,const u64 *b,int nl){
  u64 c0=0,c1=0,c2=0; int k,i;
  for(k=0;k<2*nl-1;k++){
    int lo=(k<nl)?0:k-nl+1, hi=(k<nl)?k:nl-1;
    for(i=lo;i<=hi;i++){
      u128 m=(u128)a[i]*b[k-i]; u64 ml=(u64)m,mh=(u64)(m>>64);
      u128 s=(u128)c0+ml; c0=(u64)s; { u64 cc=(u64)(s>>64);
        s=(u128)c1+mh+cc; c1=(u64)s; c2+=(u64)(s>>64); }
    }
    prod[k]=c0; c0=c1; c1=c2; c2=0;
  }
  prod[2*nl-1]=c0;
}
static void mul_wide(u64 *prod,const u64 *a,const u64 *b,int nl){
#if defined(__aarch64__)
  if(nl==6){ mul_plain6(prod,a,b); return; }
  if(nl==9){ mul_plain9(prod,a,b); return; }
#endif
  if(nl==6) mul_wide_n(prod,a,b,6); else mul_wide_n(prod,a,b,nl);
}
/* P-521 reduction mod 2^521-1 (Mersenne). prod has 18 significant limbs.
   prod = A*2^521 + B, and 2^521 == 1, so result = A + B (mod p). */
static const u64 P521_PL[9]={~0ULL,~0ULL,~0ULL,~0ULL,~0ULL,~0ULL,~0ULL,~0ULL,0x1ffULL};
static void reduce_p521(u64 *r,const u64 *prod){
  u64 t[9],hi[9],extra,cc; int i;
  for(i=0;i<8;i++) t[i]=prod[i];
  t[8]=prod[8]&0x1ffULL;                        /* B = low 521 bits */
  for(i=0;i<9;i++){                             /* A = prod >> 521 (=>> (512+9)) */
    u64 lo=prod[8+i]>>9;
    u64 up=(9+i<18)?(prod[9+i]<<55):0ULL;
    hi[i]=lo|up;
  }
  { u64 c=bn_add(t,t,hi,9);                      /* t = A + B (< 2^522) */
    extra=(t[8]>>9)|(c<<55); t[8]&=0x1ffULL; }   /* fold bits >= 521 back (2^521==1) */
  { u128 s=(u128)t[0]+extra; t[0]=(u64)s; cc=(u64)(s>>64);
    for(i=1;i<9;i++){ u128 s2=(u128)t[i]+cc; t[i]=(u64)s2; cc=(u64)(s2>>64); } }
  sub_final(t,t,0,P521_PL,9);
  for(i=0;i<9;i++) r[i]=t[i];
}
/* P-384 reduction: p = 2^384 - c, c = 2^128 + 2^96 - 2^32 + 1. Fold hi*c into
   lo, but since c is a sum of powers of two, H*c = H + H<<128 + H<<96 - H<<32 is
   MULTIPLY-FREE (shift-and-add). Fold until the value is below 2p, then subtract p. */
static const u64 P384_PL[6]={0x00000000ffffffffULL,0xffffffff00000000ULL,0xfffffffffffffffeULL,~0ULL,~0ULL,~0ULL};
/* Single-pass fold v = lo + hi*c (hi = prod[6..11]) with a signed 128-bit
   accumulator: each output limb sums the *1 / *2^128 / *2^96 / -*2^32
   contributions of hi at once, then one carry. A second fold takes the ~130-bit
   remainder below 2p, then one masked subtraction of p. */
static void __attribute__((unused)) reduce_p384(u64 *r,const u64 *prod){  /* asm reduce_p384_asm routed on aarch64+apple; kept as oracle + portable fallback */
  const u64 *hi=prod+6; u64 v[9]; __int128 acc=0; int i;
  for(i=0;i<9;i++){
    if(i<6)           acc += (__int128)prod[i] + (__int128)hi[i] - (__int128)(hi[i]<<32);
    if(i>=2&&i-2<6)   acc += (__int128)hi[i-2] + (__int128)(hi[i-2]>>32);
    if(i>=1&&i-1<6)   acc += (__int128)(hi[i-1]<<32) - (__int128)(hi[i-1]>>32);
    v[i]=(u64)acc; acc>>=64;
  }
  { u64 H[3]; __int128 a2=0;                       /* v < 2^514: hi has at most 130 bits */
    for(i=0;i<3;i++) H[i]=v[6+i];
    for(i=0;i<7;i++){
      if(i<6)         a2 += (__int128)v[i];
      if(i<3)         a2 += (__int128)H[i] - (__int128)(H[i]<<32);
      if(i>=2&&i-2<3) a2 += (__int128)H[i-2] + (__int128)(H[i-2]>>32);
      if(i>=1&&i-1<3) a2 += (__int128)(H[i-1]<<32) - (__int128)(H[i-1]>>32);
      v[i]=(u64)a2; a2>>=64;
    }
  }
  sub_final(v,v,v[6],P384_PL,6);                   /* v < 2^384 + 2^260 < 2p */
  for(i=0;i<6;i++) r[i]=v[i];
}
#if defined(__aarch64__)
/* Multiply-free Solinas reduction, ~2x the C reduce_p384 (asm/reduce_p384.asm,
   in rktcrypto_ecc_asm.S). Bit-exact with reduce_p384 (asm/tests/test_reduce_p384.c
   differential); the field-mul reduce is P-384's dominant cost, so this lifts all
   P-384 point arithmetic. */
extern void reduce_p384_asm(u64 *r,const u64 *prod);
#endif
static void fp_reduce(u64 *r,const u64 *prod,const curve *cv){
  if(cv->fast==521) reduce_p521(r,prod);
#if defined(__aarch64__)
  else reduce_p384_asm(r,prod);
#else
  else reduce_p384(r,prod);
#endif
}

/* field ops mod p (Montgomery domain for mul; plain reps for add/sub) */
static void fp_add(u64 *r,const u64 *a,const u64 *b,const curve *cv){
#define CALL(K) add_mod(r,a,b,cv->p,K)
  BY_WIDTH(cv->nl,CALL);
#undef CALL
}
static void fp_sub(u64 *r,const u64 *a,const u64 *b,const curve *cv){
#define CALL(K) sub_mod(r,a,b,cv->p,K)
  BY_WIDTH(cv->nl,CALL);
#undef CALL
}
static void fp_mul(u64 *r,const u64 *a,const u64 *b,const curve *cv){
  if(cv->fast){ u64 prod[2*MAXL]; mul_wide(prod,a,b,cv->nl); fp_reduce(r,prod,cv); }
  else montmul(r,a,b,cv->p,cv->n0_p,cv->nl);
}
/* p-domain conversions: identity for fast (plain) curves, Montgomery otherwise. */
static void fp_to_mont(u64 *r,const u64 *a,const curve *cv){
  if(cv->fast) bn_cpy(r,a); else to_mont(r,a,cv->p,cv->rr_p,cv->n0_p,cv->nl);
}
static void fp_from_mont(u64 *r,const u64 *a,const curve *cv){
  if(cv->fast) bn_cpy(r,a); else from_mont(r,a,cv->p,cv->n0_p,cv->nl);
}
/* Fermat inverse a^(p-2) by 4-bit fixed-window exponentiation. The exponent p-2
   is public, so the per-window table entry is indexed directly (no cmov). ~4
   squarings + 1 mul per nibble instead of a mul on every set bit. */
static void fp_inv(u64 *r,const u64 *a,const curve *cv){
  u64 e[MAXL],tbl[16][MAXL],acc[MAXL],one[MAXL]; int i,ni,nib,topnib;
  bn_zero(one); one[0]=1;
  { u64 two[MAXL]; bn_zero(two); two[0]=2; bn_sub(e,cv->p,two,cv->nl); }
  fp_to_mont(tbl[0],one,cv); bn_cpy(tbl[1],a);
  for(i=2;i<16;i++) fp_mul(tbl[i],tbl[i-1],a,cv);
  bn_cpy(acc,tbl[0]);
  topnib=(cv->pbits+3)/4;
  for(ni=topnib-1;ni>=0;ni--){
    fp_mul(acc,acc,acc,cv); fp_mul(acc,acc,acc,cv); fp_mul(acc,acc,acc,cv); fp_mul(acc,acc,acc,cv);
    nib=(int)((e[(4*ni)/64]>>((4*ni)%64))&0xf);
    fp_mul(acc,acc,tbl[nib],cv);
  }
  bn_cpy(r,acc);
}

/* ---- Jacobian points (X:Y:Z), affine = (X/Z^2, Y/Z^3); identity is Z=0. Same
   non-complete formulas as the P-256 path: jac_double ~4M+4S, mixed_add ~8M+3S
   -- much cheaper than the RCB complete formulas. The addition has the standard
   P=Q / P=-Q / identity special cases. They are branches, but with the scalars of
   scalar_odd and scalar_long below a secret scalar meets one only with negligible
   probability, so which way they go is the same for all secrets. */
typedef struct { u64 X[MAXL],Y[MAXL],Z[MAXL]; } jpt;
static void pt_set_id(jpt *R){ bn_zero(R->X); bn_zero(R->Y); bn_zero(R->Z); R->X[0]=1; R->Y[0]=1; }
static void jac_double(jpt *r,const jpt *p,const curve *cv){   /* dbl-2001-b, a=-3 */
  u64 YY[MAXL],ZZ[MAXL],S[MAXL],M[MAXL],X3[MAXL],Y3[MAXL],Z3[MAXL],t[MAXL],Y4[MAXL],xm[MAXL],xp[MAXL],prod[MAXL];
  if(bn_iszero(p->Z,cv->nl)){ *r=*p; return; }
  fp_mul(YY,p->Y,p->Y,cv); fp_mul(ZZ,p->Z,p->Z,cv); fp_mul(Z3,p->Y,p->Z,cv);
  fp_mul(S,p->X,YY,cv); fp_mul(Y4,YY,YY,cv);
  fp_add(S,S,S,cv); fp_add(S,S,S,cv);                        /* S = 4XY^2 */
  if(cv->a_m3){
    fp_sub(xm,p->X,ZZ,cv); fp_add(xp,p->X,ZZ,cv); fp_mul(prod,xm,xp,cv);
    fp_add(M,prod,prod,cv); fp_add(M,M,prod,cv);             /* M = 3(X-ZZ)(X+ZZ) = 3X^2 - 3ZZ^2 */
  } else {
    u64 XX[MAXL],ZZ2[MAXL],aZ[MAXL];
    fp_mul(XX,p->X,p->X,cv); fp_mul(ZZ2,ZZ,ZZ,cv); fp_mul(aZ,cv->amont,ZZ2,cv);
    fp_add(M,XX,XX,cv); fp_add(M,M,XX,cv); fp_add(M,M,aZ,cv); /* M = 3X^2 + a*Z^4 */
  }
  fp_add(Y4,Y4,Y4,cv); fp_add(Y4,Y4,Y4,cv); fp_add(Y4,Y4,Y4,cv); /* 8Y^4 */
  fp_mul(X3,M,M,cv); fp_sub(X3,X3,S,cv); fp_sub(X3,X3,S,cv);  /* X3 = M^2 - 2S */
  fp_sub(t,S,X3,cv); fp_mul(t,M,t,cv); fp_sub(Y3,t,Y4,cv);    /* Y3 = M(S-X3) - 8Y^4 */
  fp_add(Z3,Z3,Z3,cv);                                        /* Z3 = 2YZ */
  bn_cpy(r->X,X3); bn_cpy(r->Y,Y3); bn_cpy(r->Z,Z3);
}
static void jac_add(jpt *r,const jpt *p,const jpt *q,const curve *cv){   /* add-2007-bl */
  u64 Z1Z1[MAXL],Z2Z2[MAXL],U1[MAXL],U2[MAXL],S1[MAXL],S2[MAXL],H[MAXL],Rr[MAXL],HH[MAXL],HHH[MAXL],t[MAXL],t2[MAXL],tt[MAXL],X3[MAXL],ZZ[MAXL];
  if(bn_iszero(p->Z,cv->nl)){ *r=*q; return; }
  if(bn_iszero(q->Z,cv->nl)){ *r=*p; return; }
  fp_mul(Z1Z1,p->Z,p->Z,cv); fp_mul(Z2Z2,q->Z,q->Z,cv);
  fp_mul(U1,p->X,Z2Z2,cv); fp_mul(U2,q->X,Z1Z1,cv);
  fp_mul(S1,p->Y,q->Z,cv); fp_mul(S2,q->Y,p->Z,cv);
  fp_mul(S1,S1,Z2Z2,cv); fp_mul(S2,S2,Z1Z1,cv);
  fp_sub(H,U2,U1,cv); fp_sub(Rr,S2,S1,cv);
  if(bn_iszero(H,cv->nl)){ if(bn_iszero(Rr,cv->nl)){ jac_double(r,p,cv); return; } pt_set_id(r); return; }
  fp_mul(HH,H,H,cv); fp_mul(X3,Rr,Rr,cv);
  fp_mul(HHH,HH,H,cv); fp_mul(t,U1,HH,cv);
  fp_sub(X3,X3,HHH,cv); fp_sub(X3,X3,t,cv); fp_sub(X3,X3,t,cv);
  fp_mul(ZZ,p->Z,q->Z,cv); fp_mul(tt,S1,HHH,cv);
  fp_sub(t2,t,X3,cv); fp_mul(t2,Rr,t2,cv); fp_sub(r->Y,t2,tt,cv);
  fp_mul(r->Z,ZZ,H,cv); bn_cpy(r->X,X3);
}
static void mixed_add(jpt *r,const jpt *p,const jpt *q,const curve *cv){ /* q affine (Z2=1) */
  u64 Z1Z1[MAXL],U2[MAXL],S2[MAXL],H[MAXL],Rr[MAXL],HH[MAXL],HHH[MAXL],t[MAXL],t2[MAXL],tt[MAXL],X3[MAXL],Z3[MAXL];
  if(bn_iszero(p->Z,cv->nl)){ *r=*q; return; }
  fp_mul(Z1Z1,p->Z,p->Z,cv); fp_mul(S2,q->Y,p->Z,cv);
  fp_mul(U2,q->X,Z1Z1,cv); fp_mul(S2,S2,Z1Z1,cv);
  fp_sub(H,U2,p->X,cv); fp_sub(Rr,S2,p->Y,cv);
  if(bn_iszero(H,cv->nl)){ if(bn_iszero(Rr,cv->nl)){ jac_double(r,p,cv); return; } pt_set_id(r); return; }
  fp_mul(HH,H,H,cv); fp_mul(X3,Rr,Rr,cv);
  fp_mul(HHH,HH,H,cv); fp_mul(t,p->X,HH,cv);
  fp_sub(X3,X3,HHH,cv); fp_sub(X3,X3,t,cv); fp_sub(X3,X3,t,cv);
  fp_mul(tt,p->Y,HHH,cv); fp_mul(Z3,p->Z,H,cv);
  fp_sub(t2,t,X3,cv); fp_mul(t2,Rr,t2,cv); fp_sub(t2,t2,tt,cv);
  bn_cpy(r->X,X3); bn_cpy(r->Y,t2); bn_cpy(r->Z,Z3);
}
static void pt_cmov(jpt *R,const jpt *A,u64 b,int nl){
  u64 mask=0-b; int i;
  for(i=0;i<nl;i++){ R->X[i]^=mask&(R->X[i]^A->X[i]); R->Y[i]^=mask&(R->Y[i]^A->Y[i]); R->Z[i]^=mask&(R->Z[i]^A->Z[i]); }
}
/* Batch Jacobian->affine (Z=1) via Montgomery's trick: one inversion for n. */
static void batch_affine(jpt *pts,int n,const curve *cv){
  u64 prefix[16][MAXL],inv[MAXL],zi[MAXL],zi2[MAXL],zi3[MAXL],one[MAXL]; int i;
  bn_zero(one); one[0]=1;
  bn_cpy(prefix[0],pts[0].Z);
  for(i=1;i<n;i++) fp_mul(prefix[i],prefix[i-1],pts[i].Z,cv);
  fp_inv(inv,prefix[n-1],cv);
  for(i=n-1;i>=0;i--){
    if(i>0){ fp_mul(zi,inv,prefix[i-1],cv); fp_mul(inv,inv,pts[i].Z,cv); } else bn_cpy(zi,inv);
    fp_mul(zi2,zi,zi,cv); fp_mul(zi3,zi2,zi,cv);
    fp_mul(pts[i].X,pts[i].X,zi2,cv); fp_mul(pts[i].Y,pts[i].Y,zi3,cv);
    fp_to_mont(pts[i].Z,one,cv);
  }
}
/* Variable-base k*P: width-4 window. Precompute i*P (i=1..15), batch-normalize
   to affine, then per window 4 doublings + one cmov-selected mixed_add. The first
   digit, which is not 0, is the start value. */
static void scalar_mul(jpt *R,const u64 *k,const jpt *P,const curve *cv){
  jpt T[16],acc,sel; int i,d,nb=cv->nbits; u64 e[MAXL];
  pt_set_id(&T[0]); T[1]=*P;
  for(i=2;i<16;i++) jac_add(&T[i],&T[i-1],P,cv);
  batch_affine(&T[1],15,cv);                        /* T[1..15] -> affine */
  scalar_long(e,k,cv->n,cv->nl,nb);
  i=nb/4*4;
  { int nib=(int)((e[i/64]>>(i%64))&15); acc=T[1];
    for(d=2;d<16;d++) pt_cmov(&acc,&T[d],(u64)(d==nib),cv->nl); }
  for(i-=4;i>=0;i-=4){
    int nib=(int)((e[i/64]>>(i%64))&15); jpt tmp; u64 m;
    jac_double(&acc,&acc,cv); jac_double(&acc,&acc,cv);
    jac_double(&acc,&acc,cv); jac_double(&acc,&acc,cv);
    sel=T[1];
    for(d=2;d<16;d++){ m=(u64)((d^nib)==0); pt_cmov(&sel,&T[d],m,cv->nl); }
    mixed_add(&tmp,&acc,&sel,cv);
    m=(u64)(nib!=0); pt_cmov(&acc,&tmp,m,cv->nl);   /* skip add when nibble is 0 */
  }
  *R=acc;
  RKTCRYPTO_WIPE(acc); RKTCRYPTO_WIPE(sel); RKTCRYPTO_WIPE(e);
}
/* Fixed-base comb for k*G: COMB[i][d] = d * 2^(4i) * G, so k*G = sum over
   4-bit windows of COMB[i][nibble_i(k)] with ZERO online doublings. The table
   is precomputed once per curve at init. The scalar is made odd, and the point of its
   lowest digit is the start value. Used for the generator-based scalar
   mults (pubkey, sign, and verify's u1*G); variable-base stays on scalar_mul. */
static jpt COMB384[96][16], COMB521[131][16];
static jpt COMB_BP256[64][16], COMB_BP384[96][16], COMB_BP512[128][16];
static void scalar_mul_base(jpt *R,const u64 *k,const curve *cv){
  jpt (*comb)[16]=(jpt(*)[16])cv->comb;
  int nwin=(cv->nbits+3)/4, i,d; jpt acc,sel,tmp; u64 m,e[MAXL],y[MAXL],even;
  even=scalar_odd(e,k,cv->n,cv->nl);
  acc=comb[0][1];
  for(d=2;d<16;d++) pt_cmov(&acc,&comb[0][d],(u64)(d==(int)(e[0]&15)),cv->nl);
  for(i=1;i<nwin;i++){
    int nib=(int)((e[i/16]>>(i%16*4))&15);
    sel=comb[i][1];
    for(d=2;d<16;d++){ m=(u64)((d^nib)==0); pt_cmov(&sel,&comb[i][d],m,cv->nl); }
    mixed_add(&tmp,&acc,&sel,cv);                   /* comb entries are affine */
    m=(u64)(nib!=0); pt_cmov(&acc,&tmp,m,cv->nl);   /* skip add when nibble is 0 */
  }
  bn_zero(y); fp_sub(y,y,acc.Y,cv);
  for(i=0;i<cv->nl;i++) acc.Y[i]^=(acc.Y[i]^y[i])&even;
  *R=acc;
  RKTCRYPTO_WIPE(acc); RKTCRYPTO_WIPE(sel); RKTCRYPTO_WIPE(tmp); RKTCRYPTO_WIPE(e);
}
static void pt_to_affine(u64 *x,u64 *y,const jpt *P,const curve *cv){
  u64 zi[MAXL],zi2[MAXL],zi3[MAXL],xm[MAXL],ym[MAXL];
  fp_inv(zi,P->Z,cv);
  fp_mul(zi2,zi,zi,cv); fp_mul(zi3,zi2,zi,cv);      /* x = X/Z^2, y = Y/Z^3 */
  fp_mul(xm,P->X,zi2,cv); fp_mul(ym,P->Y,zi3,cv);
  fp_from_mont(x,xm,cv); fp_from_mont(y,ym,cv);
}
static void set_generator(jpt *G,const curve *cv){
  u64 one[MAXL]; bn_zero(one); one[0]=1;
  fp_to_mont(G->X,cv->gx,cv);
  fp_to_mont(G->Y,cv->gy,cv);
  fp_to_mont(G->Z,one,cv);
}
static void build_comb(const curve *cv){
  jpt (*comb)[16]=(jpt(*)[16])cv->comb;
  int nwin=(cv->nbits+3)/4, i,d; jpt base;
  set_generator(&base,cv);
  for(i=0;i<nwin;i++){
    pt_set_id(&comb[i][0]); comb[i][1]=base;
    for(d=2;d<16;d++) jac_add(&comb[i][d],&comb[i][d-1],&base,cv);
    batch_affine(&comb[i][1],15,cv);                /* normalize window to affine */
    if(i+1<nwin){ jac_double(&base,&base,cv); jac_double(&base,&base,cv);
                  jac_double(&base,&base,cv); jac_double(&base,&base,cv); }  /* base *= 2^4 */
  }
}

/* ---- scalar field mod n ---- */
static void fn_mul(u64 *r,const u64 *a,const u64 *b,const curve *cv){ montmul(r,a,b,cv->n,cv->n0_n,cv->nl); }
static void fn_add(u64 *r,const u64 *a,const u64 *b,const curve *cv){ add_mod(r,a,b,cv->n,cv->nl); }
static void fn_inv(u64 *r,const u64 *a,const curve *cv){   /* a^(n-2) mod n, 4-bit window */
  u64 e[MAXL],tbl[16][MAXL],acc[MAXL],one[MAXL],am[MAXL]; int i,ni,nib,topnib;
  bn_zero(one); one[0]=1; { u64 two[MAXL]; bn_zero(two); two[0]=2; bn_sub(e,cv->n,two,cv->nl); }
  to_mont(am,a,cv->n,cv->rr_n,cv->n0_n,cv->nl);
  to_mont(tbl[0],one,cv->n,cv->rr_n,cv->n0_n,cv->nl); bn_cpy(tbl[1],am);
  for(i=2;i<16;i++) fn_mul(tbl[i],tbl[i-1],am,cv);
  bn_cpy(acc,tbl[0]);
  topnib=(cv->nbits+3)/4;
  for(ni=topnib-1;ni>=0;ni--){
    fn_mul(acc,acc,acc,cv); fn_mul(acc,acc,acc,cv); fn_mul(acc,acc,acc,cv); fn_mul(acc,acc,acc,cv);
    nib=(int)((e[(4*ni)/64]>>((4*ni)%64))&0xf);
    fn_mul(acc,acc,tbl[nib],cv);
  }
  from_mont(r,acc,cv->n,cv->n0_n,cv->nl);
  RKTCRYPTO_WIPE(am); RKTCRYPTO_WIPE(tbl); RKTCRYPTO_WIPE(acc);
}
/* z = leftmost nbits of hash, reduced mod n. */
static void hash_to_scalar(u64 *z,const unsigned char *h,int hlen,const curve *cv){
  u64 t[MAXL]; int hbits=hlen*8;
  bytes_to_limbs(t,h,hlen,cv->nl);
  if(hbits>cv->nbits){ int sh=hbits-cv->nbits,i; /* shift right by sh bits */
    for(i=0;i<cv->nl;i++){ int b=i*64+sh; u64 v=0; if(b/64<MAXL) v=t[b/64]>>(b%64); if((b%64)&&(b/64+1<MAXL)) v|=t[b/64+1]<<(64-(b%64)); z[i]=v; }
    for(i=cv->nl;i<MAXL;i++) z[i]=0;
  } else bn_cpy(z,t);
  if(bn_cmp(z,cv->n,cv->nl)>=0) bn_sub(z,z,cv->n,cv->nl);
}

/* ---- curve tables ---- */
static const unsigned char P384_P[48]={0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xfe,0xff,0xff,0xff,0xff,0x00,0x00,0x00,0x00,0x00,0x00,0x00,0x00,0xff,0xff,0xff,0xff};
static const unsigned char P384_N[48]={0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xc7,0x63,0x4d,0x81,0xf4,0x37,0x2d,0xdf,0x58,0x1a,0x0d,0xb2,0x48,0xb0,0xa7,0x7a,0xec,0xec,0x19,0x6a,0xcc,0xc5,0x29,0x73};
static const unsigned char P384_B[48]={0xb3,0x31,0x2f,0xa7,0xe2,0x3e,0xe7,0xe4,0x98,0x8e,0x05,0x6b,0xe3,0xf8,0x2d,0x19,0x18,0x1d,0x9c,0x6e,0xfe,0x81,0x41,0x12,0x03,0x14,0x08,0x8f,0x50,0x13,0x87,0x5a,0xc6,0x56,0x39,0x8d,0x8a,0x2e,0xd1,0x9d,0x2a,0x85,0xc8,0xed,0xd3,0xec,0x2a,0xef};
static const unsigned char P384_GX[48]={0xaa,0x87,0xca,0x22,0xbe,0x8b,0x05,0x37,0x8e,0xb1,0xc7,0x1e,0xf3,0x20,0xad,0x74,0x6e,0x1d,0x3b,0x62,0x8b,0xa7,0x9b,0x98,0x59,0xf7,0x41,0xe0,0x82,0x54,0x2a,0x38,0x55,0x02,0xf2,0x5d,0xbf,0x55,0x29,0x6c,0x3a,0x54,0x5e,0x38,0x72,0x76,0x0a,0xb7};
static const unsigned char P384_GY[48]={0x36,0x17,0xde,0x4a,0x96,0x26,0x2c,0x6f,0x5d,0x9e,0x98,0xbf,0x92,0x92,0xdc,0x29,0xf8,0xf4,0x1d,0xbd,0x28,0x9a,0x14,0x7c,0xe9,0xda,0x31,0x13,0xb5,0xf0,0xb8,0xc0,0x0a,0x60,0xb1,0xce,0x1d,0x7e,0x81,0x9d,0x7a,0x43,0x1d,0x7c,0x90,0xea,0x0e,0x5f};

static const unsigned char P521_P[66]={0x01,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff};
static const unsigned char P521_N[66]={0x01,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0xfa,0x51,0x86,0x87,0x83,0xbf,0x2f,0x96,0x6b,0x7f,0xcc,0x01,0x48,0xf7,0x09,0xa5,0xd0,0x3b,0xb5,0xc9,0xb8,0x89,0x9c,0x47,0xae,0xbb,0x6f,0xb7,0x1e,0x91,0x38,0x64,0x09};
static const unsigned char P521_B[66]={0x00,0x51,0x95,0x3e,0xb9,0x61,0x8e,0x1c,0x9a,0x1f,0x92,0x9a,0x21,0xa0,0xb6,0x85,0x40,0xee,0xa2,0xda,0x72,0x5b,0x99,0xb3,0x15,0xf3,0xb8,0xb4,0x89,0x91,0x8e,0xf1,0x09,0xe1,0x56,0x19,0x39,0x51,0xec,0x7e,0x93,0x7b,0x16,0x52,0xc0,0xbd,0x3b,0xb1,0xbf,0x07,0x35,0x73,0xdf,0x88,0x3d,0x2c,0x34,0xf1,0xef,0x45,0x1f,0xd4,0x6b,0x50,0x3f,0x00};
static const unsigned char P521_GX[66]={0x00,0xc6,0x85,0x8e,0x06,0xb7,0x04,0x04,0xe9,0xcd,0x9e,0x3e,0xcb,0x66,0x23,0x95,0xb4,0x42,0x9c,0x64,0x81,0x39,0x05,0x3f,0xb5,0x21,0xf8,0x28,0xaf,0x60,0x6b,0x4d,0x3d,0xba,0xa1,0x4b,0x5e,0x77,0xef,0xe7,0x59,0x28,0xfe,0x1d,0xc1,0x27,0xa2,0xff,0xa8,0xde,0x33,0x48,0xb3,0xc1,0x85,0x6a,0x42,0x9b,0xf9,0x7e,0x7e,0x31,0xc2,0xe5,0xbd,0x66};
static const unsigned char P521_GY[66]={0x01,0x18,0x39,0x29,0x6a,0x78,0x9a,0x3b,0xc0,0x04,0x5c,0x8a,0x5f,0xb4,0x2c,0x7d,0x1b,0xd9,0x98,0xf5,0x44,0x49,0x57,0x9b,0x44,0x68,0x17,0xaf,0xbd,0x17,0x27,0x3e,0x66,0x2c,0x97,0xee,0x72,0x99,0x5e,0xf4,0x26,0x40,0xc5,0x50,0xb9,0x01,0x3f,0xad,0x07,0x61,0x35,0x3c,0x70,0x86,0xa2,0x72,0xc2,0x40,0x88,0xbe,0x94,0x76,0x9f,0xd1,0x66,0x50};

static curve C384, C521, C_BP256, C_BP384, C_BP512; static rktcrypto_once_t inited;
/* brainpoolP256r1 (RFC 5639): general-a curve (a != -3), generic Montgomery. */
static const unsigned char BP256_P[32]={0xa9,0xfb,0x57,0xdb,0xa1,0xee,0xa9,0xbc,0x3e,0x66,0x0a,0x90,0x9d,0x83,0x8d,0x72,0x6e,0x3b,0xf6,0x23,0xd5,0x26,0x20,0x28,0x20,0x13,0x48,0x1d,0x1f,0x6e,0x53,0x77};
static const unsigned char BP256_A[32]={0x7d,0x5a,0x09,0x75,0xfc,0x2c,0x30,0x57,0xee,0xf6,0x75,0x30,0x41,0x7a,0xff,0xe7,0xfb,0x80,0x55,0xc1,0x26,0xdc,0x5c,0x6c,0xe9,0x4a,0x4b,0x44,0xf3,0x30,0xb5,0xd9};
static const unsigned char BP256_B[32]={0x26,0xdc,0x5c,0x6c,0xe9,0x4a,0x4b,0x44,0xf3,0x30,0xb5,0xd9,0xbb,0xd7,0x7c,0xbf,0x95,0x84,0x16,0x29,0x5c,0xf7,0xe1,0xce,0x6b,0xcc,0xdc,0x18,0xff,0x8c,0x07,0xb6};
static const unsigned char BP256_N[32]={0xa9,0xfb,0x57,0xdb,0xa1,0xee,0xa9,0xbc,0x3e,0x66,0x0a,0x90,0x9d,0x83,0x8d,0x71,0x8c,0x39,0x7a,0xa3,0xb5,0x61,0xa6,0xf7,0x90,0x1e,0x0e,0x82,0x97,0x48,0x56,0xa7};
static const unsigned char BP256_GX[32]={0x8b,0xd2,0xae,0xb9,0xcb,0x7e,0x57,0xcb,0x2c,0x4b,0x48,0x2f,0xfc,0x81,0xb7,0xaf,0xb9,0xde,0x27,0xe1,0xe3,0xbd,0x23,0xc2,0x3a,0x44,0x53,0xbd,0x9a,0xce,0x32,0x62};
static const unsigned char BP256_GY[32]={0x54,0x7e,0xf8,0x35,0xc3,0xda,0xc4,0xfd,0x97,0xf8,0x46,0x1a,0x14,0x61,0x1d,0xc9,0xc2,0x77,0x45,0x13,0x2d,0xed,0x8e,0x54,0x5c,0x1d,0x54,0xc7,0x2f,0x04,0x69,0x97};

/* brainpoolP384r1 / P512r1 (RFC 5639), general-a. */
static const unsigned char BP384_P[48]={0x8c,0xb9,0x1e,0x82,0xa3,0x38,0x6d,0x28,0x0f,0x5d,0x6f,0x7e,0x50,0xe6,0x41,0xdf,0x15,0x2f,0x71,0x09,0xed,0x54,0x56,0xb4,0x12,0xb1,0xda,0x19,0x7f,0xb7,0x11,0x23,0xac,0xd3,0xa7,0x29,0x90,0x1d,0x1a,0x71,0x87,0x47,0x00,0x13,0x31,0x07,0xec,0x53};
static const unsigned char BP384_A[48]={0x7b,0xc3,0x82,0xc6,0x3d,0x8c,0x15,0x0c,0x3c,0x72,0x08,0x0a,0xce,0x05,0xaf,0xa0,0xc2,0xbe,0xa2,0x8e,0x4f,0xb2,0x27,0x87,0x13,0x91,0x65,0xef,0xba,0x91,0xf9,0x0f,0x8a,0xa5,0x81,0x4a,0x50,0x3a,0xd4,0xeb,0x04,0xa8,0xc7,0xdd,0x22,0xce,0x28,0x26};
static const unsigned char BP384_B[48]={0x04,0xa8,0xc7,0xdd,0x22,0xce,0x28,0x26,0x8b,0x39,0xb5,0x54,0x16,0xf0,0x44,0x7c,0x2f,0xb7,0x7d,0xe1,0x07,0xdc,0xd2,0xa6,0x2e,0x88,0x0e,0xa5,0x3e,0xeb,0x62,0xd5,0x7c,0xb4,0x39,0x02,0x95,0xdb,0xc9,0x94,0x3a,0xb7,0x86,0x96,0xfa,0x50,0x4c,0x11};
static const unsigned char BP384_N[48]={0x8c,0xb9,0x1e,0x82,0xa3,0x38,0x6d,0x28,0x0f,0x5d,0x6f,0x7e,0x50,0xe6,0x41,0xdf,0x15,0x2f,0x71,0x09,0xed,0x54,0x56,0xb3,0x1f,0x16,0x6e,0x6c,0xac,0x04,0x25,0xa7,0xcf,0x3a,0xb6,0xaf,0x6b,0x7f,0xc3,0x10,0x3b,0x88,0x32,0x02,0xe9,0x04,0x65,0x65};
static const unsigned char BP384_GX[48]={0x1d,0x1c,0x64,0xf0,0x68,0xcf,0x45,0xff,0xa2,0xa6,0x3a,0x81,0xb7,0xc1,0x3f,0x6b,0x88,0x47,0xa3,0xe7,0x7e,0xf1,0x4f,0xe3,0xdb,0x7f,0xca,0xfe,0x0c,0xbd,0x10,0xe8,0xe8,0x26,0xe0,0x34,0x36,0xd6,0x46,0xaa,0xef,0x87,0xb2,0xe2,0x47,0xd4,0xaf,0x1e};
static const unsigned char BP384_GY[48]={0x8a,0xbe,0x1d,0x75,0x20,0xf9,0xc2,0xa4,0x5c,0xb1,0xeb,0x8e,0x95,0xcf,0xd5,0x52,0x62,0xb7,0x0b,0x29,0xfe,0xec,0x58,0x64,0xe1,0x9c,0x05,0x4f,0xf9,0x91,0x29,0x28,0x0e,0x46,0x46,0x21,0x77,0x91,0x81,0x11,0x42,0x82,0x03,0x41,0x26,0x3c,0x53,0x15};
static const unsigned char BP512_P[64]={0xaa,0xdd,0x9d,0xb8,0xdb,0xe9,0xc4,0x8b,0x3f,0xd4,0xe6,0xae,0x33,0xc9,0xfc,0x07,0xcb,0x30,0x8d,0xb3,0xb3,0xc9,0xd2,0x0e,0xd6,0x63,0x9c,0xca,0x70,0x33,0x08,0x71,0x7d,0x4d,0x9b,0x00,0x9b,0xc6,0x68,0x42,0xae,0xcd,0xa1,0x2a,0xe6,0xa3,0x80,0xe6,0x28,0x81,0xff,0x2f,0x2d,0x82,0xc6,0x85,0x28,0xaa,0x60,0x56,0x58,0x3a,0x48,0xf3};
static const unsigned char BP512_A[64]={0x78,0x30,0xa3,0x31,0x8b,0x60,0x3b,0x89,0xe2,0x32,0x71,0x45,0xac,0x23,0x4c,0xc5,0x94,0xcb,0xdd,0x8d,0x3d,0xf9,0x16,0x10,0xa8,0x34,0x41,0xca,0xea,0x98,0x63,0xbc,0x2d,0xed,0x5d,0x5a,0xa8,0x25,0x3a,0xa1,0x0a,0x2e,0xf1,0xc9,0x8b,0x9a,0xc8,0xb5,0x7f,0x11,0x17,0xa7,0x2b,0xf2,0xc7,0xb9,0xe7,0xc1,0xac,0x4d,0x77,0xfc,0x94,0xca};
static const unsigned char BP512_B[64]={0x3d,0xf9,0x16,0x10,0xa8,0x34,0x41,0xca,0xea,0x98,0x63,0xbc,0x2d,0xed,0x5d,0x5a,0xa8,0x25,0x3a,0xa1,0x0a,0x2e,0xf1,0xc9,0x8b,0x9a,0xc8,0xb5,0x7f,0x11,0x17,0xa7,0x2b,0xf2,0xc7,0xb9,0xe7,0xc1,0xac,0x4d,0x77,0xfc,0x94,0xca,0xdc,0x08,0x3e,0x67,0x98,0x40,0x50,0xb7,0x5e,0xba,0xe5,0xdd,0x28,0x09,0xbd,0x63,0x80,0x16,0xf7,0x23};
static const unsigned char BP512_N[64]={0xaa,0xdd,0x9d,0xb8,0xdb,0xe9,0xc4,0x8b,0x3f,0xd4,0xe6,0xae,0x33,0xc9,0xfc,0x07,0xcb,0x30,0x8d,0xb3,0xb3,0xc9,0xd2,0x0e,0xd6,0x63,0x9c,0xca,0x70,0x33,0x08,0x70,0x55,0x3e,0x5c,0x41,0x4c,0xa9,0x26,0x19,0x41,0x86,0x61,0x19,0x7f,0xac,0x10,0x47,0x1d,0xb1,0xd3,0x81,0x08,0x5d,0xda,0xdd,0xb5,0x87,0x96,0x82,0x9c,0xa9,0x00,0x69};
static const unsigned char BP512_GX[64]={0x81,0xae,0xe4,0xbd,0xd8,0x2e,0xd9,0x64,0x5a,0x21,0x32,0x2e,0x9c,0x4c,0x6a,0x93,0x85,0xed,0x9f,0x70,0xb5,0xd9,0x16,0xc1,0xb4,0x3b,0x62,0xee,0xf4,0xd0,0x09,0x8e,0xff,0x3b,0x1f,0x78,0xe2,0xd0,0xd4,0x8d,0x50,0xd1,0x68,0x7b,0x93,0xb9,0x7d,0x5f,0x7c,0x6d,0x50,0x47,0x40,0x6a,0x5e,0x68,0x8b,0x35,0x22,0x09,0xbc,0xb9,0xf8,0x22};
static const unsigned char BP512_GY[64]={0x7d,0xde,0x38,0x5d,0x56,0x63,0x32,0xec,0xc0,0xea,0xbf,0xa9,0xcf,0x78,0x22,0xfd,0xf2,0x09,0xf7,0x00,0x24,0xa5,0x7b,0x1a,0xa0,0x00,0xc5,0x5b,0x88,0x1f,0x81,0x11,0xb2,0xdc,0xde,0x49,0x4a,0x5f,0x48,0x5e,0x5b,0xca,0x4b,0xd8,0x8a,0x27,0x63,0xae,0xd1,0xca,0x2b,0x2f,0xa8,0xf0,0x54,0x06,0x78,0xcd,0x1e,0x0f,0x3a,0xd8,0x08,0x92};

static void init_curve(curve *cv,int nbytes,int pbits,int nbits,int halg,int fast,
  const unsigned char*p,const unsigned char*n,const unsigned char*b,const unsigned char*gx,const unsigned char*gy,
  const unsigned char*a /* NULL => a = -3 (NIST); else the curve's a (brainpool) */, void *comb){
  cv->comb=comb;
  cv->nbytes=nbytes; cv->pbits=pbits; cv->nbits=nbits; cv->hash_alg=halg; cv->fast=fast;
  cv->nl=(nbytes+7)/8;
  bytes_to_limbs(cv->p,p,nbytes,cv->nl); bytes_to_limbs(cv->n,n,nbytes,cv->nl);
  bytes_to_limbs(cv->b,b,nbytes,cv->nl); bytes_to_limbs(cv->gx,gx,nbytes,cv->nl); bytes_to_limbs(cv->gy,gy,nbytes,cv->nl);
  cv->n0_p=mont_n0(cv->p[0]); cv->n0_n=mont_n0(cv->n[0]);
  compute_rr(cv->rr_p,cv->p,cv->nl); compute_rr(cv->rr_n,cv->n,cv->nl);
  { u64 am[MAXL],three[MAXL],b3[MAXL];
    if(a){ bytes_to_limbs(am,a,nbytes,cv->nl); cv->a_m3=0; }
    else { bn_zero(three); three[0]=3; bn_sub(am,cv->p,three,cv->nl); cv->a_m3=1; }  /* a = -3 mod p */
    fp_to_mont(cv->amont,am,cv);
    { u64 t[MAXL],c; c=bn_add(t,cv->b,cv->b,cv->nl); if(c||bn_cmp(t,cv->p,cv->nl)>=0) bn_sub(t,t,cv->p,cv->nl);
      c=bn_add(b3,t,cv->b,cv->nl); if(c||bn_cmp(b3,cv->p,cv->nl)>=0) bn_sub(b3,b3,cv->p,cv->nl); }
    fp_to_mont(cv->b3mont,b3,cv);
  }
  fp_to_mont(cv->bmont,cv->b,cv);
  build_comb(cv);
}
static void ecc_init_tables(void){
  init_curve(&C384,48,384,384,RKTCRYPTO_SHA384,384,P384_P,P384_N,P384_B,P384_GX,P384_GY,0,COMB384);
  init_curve(&C521,66,521,521,RKTCRYPTO_SHA512,521,P521_P,P521_N,P521_B,P521_GX,P521_GY,0,COMB521);
  init_curve(&C_BP256,32,256,256,RKTCRYPTO_SHA256,0,BP256_P,BP256_N,BP256_B,BP256_GX,BP256_GY,BP256_A,COMB_BP256);
  init_curve(&C_BP384,48,384,384,RKTCRYPTO_SHA384,0,BP384_P,BP384_N,BP384_B,BP384_GX,BP384_GY,BP384_A,COMB_BP384);
  init_curve(&C_BP512,64,512,512,RKTCRYPTO_SHA512,0,BP512_P,BP512_N,BP512_B,BP512_GX,BP512_GY,BP512_A,COMB_BP512);
}
static void ecc_init(void){ rktcrypto_once(&inited,ecc_init_tables); }

/* Reduced-radix 9x58-bit P-521 fast path (rktcrypto_p521rr.c). Canonical inputs/
   outputs are 9x64-bit little-endian limbs -- exactly what bytes_to_limbs makes. */
extern int p521rr_base_affine(u64 *x,u64 *y,const u64 *k);
extern int p521rr_var_affine(u64 *x,u64 *y,const u64 *k,const u64 *px,const u64 *py);
extern int p521rr_double_affine(u64 *x,u64 *y,const u64 *u1,const u64 *u2,const u64 *qx,const u64 *qy);

/* ---- public per-curve entry points ---- */
static int ecc_pubkey(const curve *cv,unsigned char *out,const unsigned char *priv){
  u64 d[MAXL],x[MAXL],y[MAXL]; jpt R;
  bytes_to_limbs(d,priv,cv->nbytes,cv->nl);
  if(!scalar_in_range(d,cv->n,cv->nl)) return 0;
  if(cv->fast==521){ int ok=p521rr_base_affine(x,y,d); RKTCRYPTO_WIPE(d); if(!ok) return 0;
    out[0]=4; limbs_to_bytes(out+1,x,cv->nbytes); limbs_to_bytes(out+1+cv->nbytes,y,cv->nbytes); return 1; }
  scalar_mul_base(&R,d,cv); RKTCRYPTO_WIPE(d);
  if(bn_iszero(R.Z,cv->nl)) return 0;
  pt_to_affine(x,y,&R,cv);
  out[0]=4; limbs_to_bytes(out+1,x,cv->nbytes); limbs_to_bytes(out+1+cv->nbytes,y,cv->nbytes); return 1;
}
/* x and y are below p and (x, y) satisfies y^2 = x^3 + a*x + b for the curve's a and b.
   A point off the curve would have the scalar multiplication run on another curve. */
static int point_on_curve(const curve *cv,const u64 *x,const u64 *y){
  u64 X[MAXL],Y[MAXL],l[MAXL],r[MAXL],t[MAXL];
  if(bn_cmp(x,cv->p,cv->nl)>=0||bn_cmp(y,cv->p,cv->nl)>=0) return 0;
  fp_to_mont(X,x,cv); fp_to_mont(Y,y,cv);
  fp_mul(l,Y,Y,cv);
  fp_mul(t,X,X,cv); fp_mul(r,t,X,cv);
  fp_mul(t,cv->amont,X,cv); fp_add(r,r,t,cv);
  fp_add(r,r,cv->bmont,cv);
  return bn_cmp(l,r,cv->nl)==0;
}
static int ecc_ecdh(const curve *cv,unsigned char *out,const unsigned char *scalar,const unsigned char *point){
  u64 d[MAXL],x[MAXL],y[MAXL]; jpt P,R; u64 one[MAXL];
  if(point[0]!=4) return 0;
  bytes_to_limbs(d,scalar,cv->nbytes,cv->nl);
  if(!scalar_in_range(d,cv->n,cv->nl)) return 0;
  bytes_to_limbs(x,point+1,cv->nbytes,cv->nl); bytes_to_limbs(y,point+1+cv->nbytes,cv->nbytes,cv->nl);
  /* the point must lie on the curve: a point off the curve would let a peer run the
     scalar multiplication on a weaker curve and learn bits of the scalar
     (invalid-curve attack) */
  if(!point_on_curve(cv,x,y)){ RKTCRYPTO_WIPE(d); return 0; }
  if(cv->fast==521){ u64 rx[MAXL],ry[MAXL]; int ok=p521rr_var_affine(rx,ry,d,x,y);
    if(ok) limbs_to_bytes(out,rx,cv->nbytes);
    RKTCRYPTO_WIPE(d); RKTCRYPTO_WIPE(rx); RKTCRYPTO_WIPE(ry); return ok; }
  bn_zero(one); one[0]=1;
  fp_to_mont(P.X,x,cv); fp_to_mont(P.Y,y,cv);
  fp_to_mont(P.Z,one,cv);
  scalar_mul(&R,d,&P,cv); RKTCRYPTO_WIPE(d);
  if(bn_iszero(R.Z,cv->nl)) return 0;
  pt_to_affine(x,y,&R,cv); limbs_to_bytes(out,x,cv->nbytes);
  RKTCRYPTO_WIPE(R); RKTCRYPTO_WIPE(x); RKTCRYPTO_WIPE(y); return 1;
}
static int ecc_sign(const curve *cv,unsigned char *sig,const unsigned char *msg,intptr_t mlen,const unsigned char *priv){
  unsigned char h[64]; int hlen=(int)rktcrypto_digest_size(cv->hash_alg);
  u64 d[MAXL],z[MAXL],k[MAXL],x[MAXL],y[MAXL],r[MAXL],s[MAXL],kinv[MAXL],tmp[MAXL]; jpt R;
  int tries;
  rktcrypto_digest_oneshot(cv->hash_alg,msg,0,mlen,h,0,hlen);
  hash_to_scalar(z,h,hlen,cv);
  bytes_to_limbs(d,priv,cv->nbytes,cv->nl);
  for(tries=0;tries<64;tries++){
    unsigned char kb[66];
    if(!rktcrypto_random_bytes(kb,0,cv->nbytes)){ RKTCRYPTO_WIPE(d); return 0; }
    bytes_to_limbs(k,kb,cv->nbytes,cv->nl);
    if(cv->nbits%8){ int excess=8-(cv->nbits%8); k[cv->nl-1]&=(~(u64)0)>>(64-((cv->nbits-1)%64+1)); (void)excess; }
    if(!scalar_in_range(k,cv->n,cv->nl)) continue;
    if(cv->fast==521){ if(!p521rr_base_affine(x,y,k)) continue; }
    else { scalar_mul_base(&R,k,cv); if(bn_iszero(R.Z,cv->nl)) continue; pt_to_affine(x,y,&R,cv); }
    bn_zero(r); sub_final(r,x,0,cv->n,cv->nl);
    if(bn_iszero(r,cv->nl)) continue;
    fn_inv(kinv,k,cv);
    /* tmp = r*d mod n (plain modular multiply via Montgomery round-trip) */
    { u64 rm[MAXL],dm[MAXL],pm[MAXL]; to_mont(rm,r,cv->n,cv->rr_n,cv->n0_n,cv->nl); to_mont(dm,d,cv->n,cv->rr_n,cv->n0_n,cv->nl); fn_mul(pm,rm,dm,cv); from_mont(tmp,pm,cv->n,cv->n0_n,cv->nl); RKTCRYPTO_WIPE(dm); RKTCRYPTO_WIPE(pm); }
    fn_add(tmp,z,tmp,cv);      /* z + r*d */
    { u64 km[MAXL],tm[MAXL],pm[MAXL]; to_mont(km,kinv,cv->n,cv->rr_n,cv->n0_n,cv->nl); to_mont(tm,tmp,cv->n,cv->rr_n,cv->n0_n,cv->nl); fn_mul(pm,km,tm,cv); from_mont(s,pm,cv->n,cv->n0_n,cv->nl); RKTCRYPTO_WIPE(km); RKTCRYPTO_WIPE(tm); }
    if(bn_iszero(s,cv->nl)) continue;
    limbs_to_bytes(sig,r,cv->nbytes); limbs_to_bytes(sig+cv->nbytes,s,cv->nbytes);
    RKTCRYPTO_WIPE(d); RKTCRYPTO_WIPE(k); RKTCRYPTO_WIPE(kb); RKTCRYPTO_WIPE(kinv); RKTCRYPTO_WIPE(tmp); RKTCRYPTO_WIPE(R); return 1;
  }
  return 0;
}
static int ecc_verify_h(const curve *cv,const unsigned char *sig,const unsigned char *h,intptr_t hlen,const unsigned char *pub){
  u64 r[MAXL],s[MAXL],z[MAXL],w[MAXL],u1[MAXL],u2[MAXL],qx[MAXL],qy[MAXL],x[MAXL],y[MAXL],one[MAXL],v[MAXL];
  jpt Q,R1,R2,R;
  if(pub[0]!=4) return 0;
  bytes_to_limbs(r,sig,cv->nbytes,cv->nl); bytes_to_limbs(s,sig+cv->nbytes,cv->nbytes,cv->nl);
  if(bn_iszero(r,cv->nl)||bn_cmp(r,cv->n,cv->nl)>=0||bn_iszero(s,cv->nl)||bn_cmp(s,cv->n,cv->nl)>=0) return 0;
  hash_to_scalar(z,h,(int)hlen,cv);
  fn_inv(w,s,cv);
  { u64 zm[MAXL],wm[MAXL],pm[MAXL]; to_mont(zm,z,cv->n,cv->rr_n,cv->n0_n,cv->nl); to_mont(wm,w,cv->n,cv->rr_n,cv->n0_n,cv->nl); fn_mul(pm,zm,wm,cv); from_mont(u1,pm,cv->n,cv->n0_n,cv->nl); }
  { u64 rm[MAXL],wm[MAXL],pm[MAXL]; to_mont(rm,r,cv->n,cv->rr_n,cv->n0_n,cv->nl); to_mont(wm,w,cv->n,cv->rr_n,cv->n0_n,cv->nl); fn_mul(pm,rm,wm,cv); from_mont(u2,pm,cv->n,cv->n0_n,cv->nl); }
  bytes_to_limbs(qx,pub+1,cv->nbytes,cv->nl); bytes_to_limbs(qy,pub+1+cv->nbytes,cv->nbytes,cv->nl);
  /* a public key is a point of the curve; for (0, 0) and other points off the curve a
     signature can be made without a private key */
  if(!point_on_curve(cv,qx,qy)) return 0;
  bn_zero(one); one[0]=1;
  if(cv->fast==521){ if(!p521rr_double_affine(x,y,u1,u2,qx,qy)) return 0; }
  else {
    fp_to_mont(Q.X,qx,cv); fp_to_mont(Q.Y,qy,cv); fp_to_mont(Q.Z,one,cv);
    scalar_mul_base(&R1,u1,cv); scalar_mul(&R2,u2,&Q,cv);
    jac_add(&R,&R1,&R2,cv);
    if(bn_iszero(R.Z,cv->nl)) return 0;
    pt_to_affine(x,y,&R,cv);
  }
  bn_cpy(v,x); if(bn_cmp(v,cv->n,cv->nl)>=0) bn_sub(v,v,cv->n,cv->nl);
  return bn_cmp(v,r,cv->nl)==0;
}
static int ecc_verify(const curve *cv,const unsigned char *sig,const unsigned char *msg,intptr_t mlen,const unsigned char *pub){
  unsigned char h[64]; int hlen=(int)rktcrypto_digest_size(cv->hash_alg);
  rktcrypto_digest_oneshot(cv->hash_alg,msg,0,mlen,h,0,hlen);
  return ecc_verify_h(cv,sig,h,hlen,pub);
}

int rktcrypto_p384_pubkey(unsigned char *out,const unsigned char *priv){ ecc_init(); return ecc_pubkey(&C384,out,priv); }
int rktcrypto_p384_ecdh(unsigned char *out,const unsigned char *scalar,const unsigned char *point){ ecc_init(); return ecc_ecdh(&C384,out,scalar,point); }
int rktcrypto_p384_ecdsa_sign(unsigned char *sig,const unsigned char *msg,intptr_t mlen,const unsigned char *priv){ ecc_init(); return ecc_sign(&C384,sig,msg,mlen,priv); }
int rktcrypto_p384_ecdsa_verify(const unsigned char *sig,const unsigned char *msg,intptr_t mlen,const unsigned char *pub){ ecc_init(); return ecc_verify(&C384,sig,msg,mlen,pub); }
int rktcrypto_p521_pubkey(unsigned char *out,const unsigned char *priv){ ecc_init(); return ecc_pubkey(&C521,out,priv); }
int rktcrypto_p521_ecdh(unsigned char *out,const unsigned char *scalar,const unsigned char *point){ ecc_init(); return ecc_ecdh(&C521,out,scalar,point); }
int rktcrypto_p521_ecdsa_sign(unsigned char *sig,const unsigned char *msg,intptr_t mlen,const unsigned char *priv){ ecc_init(); return ecc_sign(&C521,sig,msg,mlen,priv); }
int rktcrypto_p521_ecdsa_verify(const unsigned char *sig,const unsigned char *msg,intptr_t mlen,const unsigned char *pub){ ecc_init(); return ecc_verify(&C521,sig,msg,mlen,pub); }
int rktcrypto_brainpoolP256_pubkey(unsigned char *out,const unsigned char *priv){ ecc_init(); return ecc_pubkey(&C_BP256,out,priv); }
int rktcrypto_brainpoolP256_ecdh(unsigned char *out,const unsigned char *scalar,const unsigned char *point){ ecc_init(); return ecc_ecdh(&C_BP256,out,scalar,point); }
int rktcrypto_brainpoolP256_ecdsa_sign(unsigned char *sig,const unsigned char *msg,intptr_t mlen,const unsigned char *priv){ ecc_init(); return ecc_sign(&C_BP256,sig,msg,mlen,priv); }
int rktcrypto_brainpoolP256_ecdsa_verify(const unsigned char *sig,const unsigned char *msg,intptr_t mlen,const unsigned char *pub){ ecc_init(); return ecc_verify(&C_BP256,sig,msg,mlen,pub); }
int rktcrypto_brainpoolP384_pubkey(unsigned char *out,const unsigned char *priv){ ecc_init(); return ecc_pubkey(&C_BP384,out,priv); }
int rktcrypto_brainpoolP384_ecdh(unsigned char *out,const unsigned char *scalar,const unsigned char *point){ ecc_init(); return ecc_ecdh(&C_BP384,out,scalar,point); }
int rktcrypto_brainpoolP384_ecdsa_sign(unsigned char *sig,const unsigned char *msg,intptr_t mlen,const unsigned char *priv){ ecc_init(); return ecc_sign(&C_BP384,sig,msg,mlen,priv); }
int rktcrypto_brainpoolP384_ecdsa_verify(const unsigned char *sig,const unsigned char *msg,intptr_t mlen,const unsigned char *pub){ ecc_init(); return ecc_verify(&C_BP384,sig,msg,mlen,pub); }
int rktcrypto_brainpoolP512_pubkey(unsigned char *out,const unsigned char *priv){ ecc_init(); return ecc_pubkey(&C_BP512,out,priv); }
int rktcrypto_brainpoolP512_ecdh(unsigned char *out,const unsigned char *scalar,const unsigned char *point){ ecc_init(); return ecc_ecdh(&C_BP512,out,scalar,point); }
int rktcrypto_brainpoolP512_ecdsa_sign(unsigned char *sig,const unsigned char *msg,intptr_t mlen,const unsigned char *priv){ ecc_init(); return ecc_sign(&C_BP512,sig,msg,mlen,priv); }
int rktcrypto_brainpoolP512_ecdsa_verify(const unsigned char *sig,const unsigned char *msg,intptr_t mlen,const unsigned char *pub){ ecc_init(); return ecc_verify(&C_BP512,sig,msg,mlen,pub); }
/* Precomputed-digest variants for X.509 chains whose signature digest does
   not match the curve's TLS pairing (e.g. ecdsa-with-SHA256 on a P-384 CA). */
int rktcrypto_p384_ecdsa_verify_h(const unsigned char *sig,const unsigned char *h,intptr_t hlen,const unsigned char *pub){
  ecc_init(); if(hlen<20||hlen>64) return 0; return ecc_verify_h(&C384,sig,h,hlen,pub); }
int rktcrypto_p521_ecdsa_verify_h(const unsigned char *sig,const unsigned char *h,intptr_t hlen,const unsigned char *pub){
  ecc_init(); if(hlen<20||hlen>64) return 0; return ecc_verify_h(&C521,sig,h,hlen,pub); }
