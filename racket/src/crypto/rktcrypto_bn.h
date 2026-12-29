#ifndef RKTCRYPTO_BN_H
#define RKTCRYPTO_BN_H
#include <stdint.h>
#include <string.h>
/* Fixed-max bignum: little-endian 64-bit limbs. BN_LIMBS covers the products
   of the widest modulus in use: an 8192-bit Diffie-Hellman group (128 limbs)
   squares to 256, and Montgomery multiplication keeps two limbs more, so 288
   leaves headroom. A 16384-bit RSA modulus fits (256 limbs), its square does
   not: only Montgomery multiplication may be used at that width.
   top = number of significant limbs. */
#define BN_LIMBS 288
typedef struct { uint64_t d[BN_LIMBS]; int top; } BN;
typedef unsigned __int128 u128;

void bn_zero(BN*); void bn_copy(BN*,const BN*); void bn_set_u64(BN*,uint64_t);
int  bn_is_zero(const BN*); int bn_cmp(const BN*,const BN*);
void bn_from_be(BN*,const unsigned char*,int); void bn_to_be(unsigned char*,int,const BN*);
int  bn_bits(const BN*); int bn_getbit(const BN*,int);
void bn_add(BN*,const BN*,const BN*); void bn_sub(BN*,const BN*,const BN*); void bn_mul(BN*,const BN*,const BN*);
void bn_shl(BN*,const BN*,int); void bn_mod(BN*,const BN*,const BN*);
uint64_t bn_mont_n0(const BN*); void bn_mont_rr(BN*,const BN*);
void bn_mont_setup(uint64_t*,BN*,const BN*);
void bn_montmul(BN*,const BN*,const BN*,const BN*,uint64_t);
void bn_montsqr(BN*,const BN*,const BN*,uint64_t);
/* VARIABLE-TIME exponentiation: public base and exponent only (verification).
   A secret exponent or base goes to bn_modexp_secret. */
void bn_modexp_pre(BN*,const BN*,const BN*,const BN*,uint64_t,const BN*);
void bn_modexp_public(BN*,const BN*,const BN*,const BN*);
/* r = a^ea * b^eb mod m: simultaneous sliding-window exponentiation over a
   shared squaring chain. VARIABLE-TIME -- public inputs only (signature
   verification), never for private exponents. */
void bn_modexp2_pre(BN*,const BN*,const BN*,const BN*,const BN*,const BN*,uint64_t,const BN*);

/* ---- fixed-width arithmetic for secret operands (rktcrypto_bn_ct.c) ----
   Numbers are arrays of exactly M->k limbs, below the modulus. Time and memory
   access depend on the widths, not on the values. r may be any of the operands. */
#define BNC_LIMBS 256             /* the widest modulus: 16384 bits */
#define BNC_WINDOW_MAX 5
/* the table of an exponentiation: a 5-bit window up to 128 limbs, 4 bits above */
#define BNC_TABLE_LIMBS (128 << BNC_WINDOW_MAX)
typedef struct {
  int k;                          /* limbs of the modulus */
  uint64_t n0;                    /* -m^-1 mod 2^64 */
  uint64_t m[BNC_LIMBS], one[BNC_LIMBS], rr[BNC_LIMBS];   /* m, R mod m, R^2 mod m; R = 2^(64k) */
} bnc_mod;
int  bnc_mod_init(bnc_mod*,const BN*);     /* 0: not an odd number from 3 to 2^16384 */
void bnc_mul(uint64_t*r,const uint64_t*a,const uint64_t*b,const bnc_mod*);   /* a*b/R; a may be any k limbs */
void bnc_sqr(uint64_t*r,const uint64_t*a,const bnc_mod*);
void bnc_add(uint64_t*r,const uint64_t*a,const uint64_t*b,const bnc_mod*);
void bnc_sub(uint64_t*r,const uint64_t*a,const uint64_t*b,const bnc_mod*);
void bnc_from_mont(uint64_t*r,const uint64_t*a,const bnc_mod*);
void bnc_reduce(uint64_t*r,const uint64_t*a,int an,const bnc_mod*);          /* to Montgomery form, any width an */
void bnc_pow(uint64_t*r,const uint64_t*a,const uint64_t*e,int ebits,const bnc_mod*);   /* Montgomery form */
void bnc_pow_public(uint64_t*r,const uint64_t*a,const BN*e,const bnc_mod*);  /* the exponent is public */
int  bnc_inverse_vartime(uint64_t*r,const uint64_t*a,const bnc_mod*);
int  bnc_blind_new(uint64_t*f,uint64_t*fi,const bnc_mod*);
/* r = base^exp mod m, scanning `ebits` bits of exp (a public bound on its length).
   Returns 0 when m is not an odd number from 3 to 2^16384. */
int bn_modexp_secret(BN*r,const BN*base,const BN*exp,int ebits,const BN*m);
#endif
