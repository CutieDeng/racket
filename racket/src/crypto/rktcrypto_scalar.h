/* Shared by rktcrypto_ecc.c and rktcrypto_p521rr.c: carry chains, and the forms a secret
   scalar is brought into before a scalar multiplication. */
#ifndef RKTCRYPTO_SCALAR_H
#define RKTCRYPTO_SCALAR_H
#include <stdint.h>
#include "rktcrypto_private.h"

#define SCALAR_MAXL 9     /* limbs of the widest curve */

/* One step of a carry chain; *c is 0 or 1. GCC on x86-64 and Clang form an add-with-carry
   chain only from the intrinsics. */
#if defined(__x86_64__)
# include <immintrin.h>
static inline uint64_t addc(uint64_t a,uint64_t b,uint64_t *c){ unsigned long long r; *c=_addcarry_u64((unsigned char)*c,a,b,&r); return r; }
static inline uint64_t subb(uint64_t a,uint64_t b,uint64_t *c){ unsigned long long r; *c=_subborrow_u64((unsigned char)*c,a,b,&r); return r; }
#elif defined(__clang__)
static inline uint64_t addc(uint64_t a,uint64_t b,uint64_t *c){ unsigned long long o; a=__builtin_addcll(a,b,*c,&o); *c=o; return a; }
static inline uint64_t subb(uint64_t a,uint64_t b,uint64_t *c){ unsigned long long o; a=__builtin_subcll(a,b,*c,&o); *c=o; return a; }
#else
static inline uint64_t addc(uint64_t a,uint64_t b,uint64_t *c){ unsigned __int128 s=(unsigned __int128)a+b+*c; *c=(uint64_t)(s>>64); return (uint64_t)s; }
static inline uint64_t subb(uint64_t a,uint64_t b,uint64_t *c){ unsigned __int128 s=(unsigned __int128)a-b-*c; *c=(uint64_t)(s>>64)&1; return (uint64_t)s; }
#endif

/* The scalar multiplications go through a scalar of a fixed shape, so that they add as many
   points whatever k is; a leading (or trailing) zero digit would otherwise leave the sum at
   the identity for one more step. k < n, both forms are k modulo n up to the sign.
   scalar_odd: k, or n - k when k is even (returned as a mask): the last digit is not 0.
   scalar_long: k + n or k + 2n, whichever has nbits + 1 bits: the first digit is not 0. */
static inline uint64_t scalar_odd(uint64_t *r,const uint64_t *k,const uint64_t *n,int nl){
  uint64_t br=0,even=rktcrypto_ct_barrier((k[0]&1)-1); int i;
  for(i=0;i<nl;i++){ uint64_t d=subb(n[i],k[i],&br); r[i]=k[i]^((k[i]^d)&even); }
  for(;i<SCALAR_MAXL;i++) r[i]=0;
  return even;
}
static inline void scalar_long(uint64_t *r,const uint64_t *k,const uint64_t *n,int nl,int nbits){
  uint64_t a[SCALAR_MAXL+1],b[SCALAR_MAXL+1],c=0,d=0,m; int i;
  for(i=0;i<nl;i++) a[i]=addc(k[i],n[i],&c);
  a[nl]=c;
  for(i=0;i<nl;i++) b[i]=addc(a[i],n[i],&d);
  b[nl]=a[nl]+d;
  m=rktcrypto_ct_barrier(0-((a[nbits/64]>>(nbits%64))&1));
  for(i=0;i<=nl&&i<SCALAR_MAXL;i++) r[i]=b[i]^((a[i]^b[i])&m);
  for(;i<SCALAR_MAXL;i++) r[i]=0;
}

#endif
