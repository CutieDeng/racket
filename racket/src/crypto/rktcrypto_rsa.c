/* RSA (RSAES/RSASSA) on top of rktcrypto_bn. CRT private operation, public
   operation, PKCS#1 v1.5 SHA-256 signatures, plus RSASSA-PSS and RSAES-OAEP
   (both with SHA-256 and MGF1-SHA256). Verified against OpenSSL 3.6.3: v1.5
   signatures are bit-identical, and PSS/OAEP interoperate bidirectionally
   (our output verifies/decrypts under OpenSSL and vice versa). Keys are
   imported by component (n,e,d,p,q,dP,dQ,qInv); keygen is a follow-up. */
#include "rktcrypto_private.h"
#include "rktcrypto_bn.h"
#include "rktcrypto_rsa.h"
#include <string.h>

/* Every buffer that holds a value of the modulus's width has this size. */
#define KMAX RKTCRYPTO_RSA_MAX_BYTES

/* Public: out = in^e mod n */
void rsa_key_precompute(rsa_key*k){ bn_mont_setup(&k->n0_n,&k->rr_n,&k->n); }
void rsa_public(unsigned char*out,const unsigned char*in,const rsa_key*k){
  BN c,m; bn_from_be(&c,in,k->klen); bn_modexp_pre(&m,&c,&k->e,&k->n,k->n0_n,&k->rr_n); bn_to_be(out,k->klen,&m);
}
static void limbs_from_be(uint64_t *a, int k, const unsigned char *p, int len)
{
  int i;
  for (i = 0; i < k; i++) a[i] = 0;
  for (i = 0; i < len; i++) a[i / 8] |= (uint64_t)p[len - 1 - i] << (8 * (i % 8));
}
static void limbs_to_be(unsigned char *p, int len, const uint64_t *a)
{
  int i;
  for (i = 0; i < len; i++) p[len - 1 - i] = (unsigned char)(a[i / 8] >> (8 * (i % 8)));
}
/* how many bits of a CRT exponent to scan: the width of its prime, which is public;
   an exponent that was not reduced and is wider costs more */
static int crt_ebits(const BN *d, const BN *prime)
{
  return 64 * (d->top <= prime->top ? prime->top : d->top);
}

/* Private via CRT: out = in^d mod n; in and out are klen bytes.

   The arithmetic is constant-time (rktcrypto_bn_ct.c), and the input is blinded besides:
   the exponentiations see in * f^e for a fresh random f, and their result is multiplied
   by f^-1. The result is checked with the public exponent before it is written, because
   a wrong result of one half (a fault, an inconsistent key) would give a factor of n away.
   Returns 1, or 0 with nothing written when the key is unusable, the input is not below n,
   no random numbers can be had, or the check fails. */
int rsa_private_crt(unsigned char*out,const unsigned char*in,const rsa_key*k)
{
  bnc_mod N, F;                                    /* F: arithmetic modulo q, then modulo p */
  uint64_t c[BNC_LIMBS], f[BNC_LIMBS], fi[BNC_LIMBS], x[BNC_LIMBS], y[BNC_LIMBS], m2[BNC_LIMBS];
  uint64_t w[2 * BNC_LIMBS];
  int kn = k->n.top, kp = k->p.top, kq = k->q.top, i, j, ok = 0;

  if (k->klen < 1 || k->klen > RKTCRYPTO_RSA_MAX_BYTES || (k->klen + 7) / 8 != kn) return 0;
  if (!bnc_mod_init(&N, &k->n)) return 0;
  limbs_from_be(c, kn, in, k->klen);

  if (!bnc_blind_new(f, fi, &N)) goto done;
  bnc_pow_public(x, f, &k->e, &N);
  bnc_mul(x, c, x, &N);                            /* the blinded input, not in Montgomery form */

  if (!bnc_mod_init(&F, &k->q)) goto done;
  bnc_reduce(y, x, kn, &F);
  bnc_pow(y, y, k->dQ.d, crt_ebits(&k->dQ, &k->q), &F);
  bnc_from_mont(m2, y, &F);

  if (!bnc_mod_init(&F, &k->p)) goto done;
  bnc_reduce(y, x, kn, &F);
  bnc_pow(y, y, k->dP.d, crt_ebits(&k->dP, &k->p), &F);
  bnc_reduce(x, m2, kq, &F);
  bnc_sub(y, y, x, &F);
  bnc_reduce(x, k->qInv.d, k->qInv.top, &F);
  bnc_mul(y, y, x, &F);
  bnc_from_mont(y, y, &F);                         /* h = qInv * (m1 - m2) mod p */

  for (i = 0; i < 2 * BNC_LIMBS; i++) w[i] = i < kq ? m2[i] : 0;
  for (i = 0; i < kp; i++) {                       /* w = m2 + h * q */
    u128 s = 0;
    for (j = 0; j < kq; j++) {
      s += (u128)y[i] * k->q.d[j] + w[i + j];
      w[i + j] = (uint64_t)s;
      s >>= 64;
    }
    w[i + kq] = (uint64_t)s;
  }

  bnc_mul(x, w, N.rr, &N);
  bnc_mul(x, x, fi, &N);                           /* the unblinded result, in Montgomery form */
  bnc_pow_public(y, x, &k->e, &N);
  bnc_from_mont(y, y, &N);
  if (!rktcrypto_ct_bytes_equal((unsigned char *)y, 0, (unsigned char *)c, 0, 8 * (intptr_t)kn)) goto done;
  bnc_from_mont(x, x, &N);
  limbs_to_be(out, k->klen, x);
  ok = 1;
 done:
  RKTCRYPTO_WIPE(F);
  RKTCRYPTO_WIPE(f); RKTCRYPTO_WIPE(fi);
  RKTCRYPTO_WIPE(x); RKTCRYPTO_WIPE(y);
  RKTCRYPTO_WIPE(m2); RKTCRYPTO_WIPE(w);
  return ok;
}
/* PKCS#1 v1.5 signature encoding for SHA-256 (DigestInfo prefix + digest) */
static const unsigned char SHA256_DI[19]={0x30,0x31,0x30,0x0d,0x06,0x09,0x60,0x86,0x48,0x01,0x65,0x03,0x04,0x02,0x01,0x05,0x00,0x04,0x20};
static void pkcs1_v15_sign_encode(unsigned char*em,int klen,const unsigned char*hash){
  int tlen=19+32; em[0]=0;em[1]=1; int ps=klen-tlen-3;
  memset(em+2,0xff,ps); em[2+ps]=0; memcpy(em+3+ps,SHA256_DI,19); memcpy(em+3+ps+19,hash,32);
}
int rsa_pkcs1_sha256_sign(unsigned char*sig,const unsigned char*hash,const rsa_key*k){
  unsigned char em[KMAX]; pkcs1_v15_sign_encode(em,k->klen,hash); return rsa_private_crt(sig,em,k);
}
int rsa_pkcs1_sha256_verify(const unsigned char*sig,const unsigned char*hash,const rsa_key*k){
  unsigned char em[KMAX],exp[KMAX]; rsa_public(em,sig,k); pkcs1_v15_sign_encode(exp,k->klen,hash);
  return memcmp(em,exp,k->klen)==0;
}

/* ---- MGF1-SHA256 and the SHA-256/MGF1 PSS + OAEP schemes ---- */
static void rsa_sha256(const unsigned char*in,intptr_t n,unsigned char out[32]){
  rktcrypto_digest_oneshot(RKTCRYPTO_SHA256,in,0,n,out,0,32);
}
static void mgf1_sha256(unsigned char*mask,int masklen,const unsigned char*seed,int seedlen){
  unsigned char buf[KMAX+4],h[32]; int off=0; uint32_t c=0;
  memcpy(buf,seed,seedlen);
  while(off<masklen){
    buf[seedlen]=(unsigned char)(c>>24); buf[seedlen+1]=(unsigned char)(c>>16);
    buf[seedlen+2]=(unsigned char)(c>>8); buf[seedlen+3]=(unsigned char)c;
    rsa_sha256(buf,seedlen+4,h); { int n=masklen-off; if(n>32)n=32; memcpy(mask+off,h,n); off+=n; } c++;
  }
}

/* EMSA-PSS-ENCODE with an explicit salt (mHash is the 32-byte SHA-256 of M). */
int rsa_pss_sha256_sign_salt(unsigned char*sig,const unsigned char*mHash,
                             const unsigned char*salt,int slen,const rsa_key*k){
  int embits=bn_bits(&k->n)-1, emlen=(embits+7)/8, hlen=32, dblen=emlen-hlen-1, i, zerobits, pad;
  unsigned char mp[8+32+64], H[32], db[KMAX], dbmask[KMAX], em[KMAX], emfull[KMAX];
  if(emlen<hlen+slen+2 || slen>64) return 0;
  memset(mp,0,8); memcpy(mp+8,mHash,32); memcpy(mp+40,salt,slen);
  rsa_sha256(mp,40+slen,H);
  memset(db,0,dblen); db[dblen-slen-1]=0x01; memcpy(db+dblen-slen,salt,slen);
  mgf1_sha256(dbmask,dblen,H,32);
  for(i=0;i<dblen;i++) db[i]^=dbmask[i];
  zerobits=8*emlen-embits; db[0]&=(unsigned char)(0xFF>>zerobits);
  memcpy(em,db,dblen); memcpy(em+dblen,H,32); em[emlen-1]=0xbc;
  pad=k->klen-emlen; memset(emfull,0,pad); memcpy(emfull+pad,em,emlen);
  return rsa_private_crt(sig,emfull,k);
}
/* Hedged PSS: a fresh 32-byte random salt (sLen = hLen), OpenSSL's default. */
int rsa_pss_sha256_sign(unsigned char*sig,const unsigned char*mHash,const rsa_key*k){
  unsigned char salt[32]; if(!rktcrypto_random_bytes(salt,0,32)) return 0;
  return rsa_pss_sha256_sign_salt(sig,mHash,salt,32,k);
}
int rsa_pss_sha256_verify(const unsigned char*sig,const unsigned char*mHash,int slen,const rsa_key*k){
  int embits=bn_bits(&k->n)-1, emlen=(embits+7)/8, hlen=32, dblen=emlen-hlen-1, i, zerobits;
  unsigned char m[KMAX], db[KMAX], dbmask[KMAX], mp[8+32+64], H2[32];
  const unsigned char *em, *H, *salt;
  if(emlen<hlen+slen+2 || slen>64) return 0;
  rsa_public(m,sig,k); em=m+(k->klen-emlen);
  if(em[emlen-1]!=0xbc) return 0;
  H=em+dblen; zerobits=8*emlen-embits;
  if(em[0]&(unsigned char)(0xFF<<(8-zerobits))) return 0;
  mgf1_sha256(dbmask,dblen,H,32);
  for(i=0;i<dblen;i++) db[i]=em[i]^dbmask[i];
  db[0]&=(unsigned char)(0xFF>>zerobits);
  i=0; while(i<dblen-slen-1 && db[i]==0) i++;
  if(i!=dblen-slen-1 || db[i]!=0x01) return 0;
  salt=db+dblen-slen;
  memset(mp,0,8); memcpy(mp+8,mHash,32); memcpy(mp+40,salt,slen);
  rsa_sha256(mp,40+slen,H2); return memcmp(H,H2,32)==0;
}

/* RSAES-OAEP-ENCRYPT with an explicit seed and an empty label. */
int rsa_oaep_sha256_encrypt_seed(unsigned char*out,const unsigned char*msg,int mlen,
                                 const unsigned char*seed,const rsa_key*k){
  int hlen=32, K=k->klen, dblen=K-hlen-1, i, pslen;
  unsigned char lHash[32], em[KMAX], db[KMAX], dbmask[KMAX], smask[32];
  unsigned char *maskedSeed=em+1, *maskedDB=em+1+hlen;
  if(mlen>K-2*hlen-2 || mlen<0) return 0;
  rsa_sha256((const unsigned char*)"",0,lHash);
  em[0]=0;
  memcpy(db,lHash,32); pslen=K-mlen-2*hlen-2; memset(db+32,0,pslen); db[32+pslen]=1; memcpy(db+33+pslen,msg,mlen);
  mgf1_sha256(dbmask,dblen,seed,hlen); for(i=0;i<dblen;i++) maskedDB[i]=db[i]^dbmask[i];
  mgf1_sha256(smask,hlen,maskedDB,dblen); for(i=0;i<hlen;i++) maskedSeed[i]=seed[i]^smask[i];
  rsa_public(out,em,k); return 1;
}
int rsa_oaep_sha256_encrypt(unsigned char*out,const unsigned char*msg,int mlen,const rsa_key*k){
  unsigned char seed[32]; if(!rktcrypto_random_bytes(seed,0,32)) return 0;
  return rsa_oaep_sha256_encrypt_seed(out,msg,mlen,seed,k);
}
/* The checks of the padding are combined without a branch, so that a failure does not show
   which of them it was (the first byte alone would be an oracle for the plaintext). */
int rsa_oaep_sha256_decrypt(unsigned char*msg,int*mlen,const unsigned char*in,const rsa_key*k){
  int hlen=32, K=k->klen, dblen=K-hlen-1, i, ok=0;
  unsigned char em[KMAX], lHash[32], smask[32], seed[32], dbmask[KMAX], db[KMAX];
  unsigned char *maskedSeed=em+1, *maskedDB=em+1+hlen;
  uint64_t bad, seen=0, at=0;
  if(K<2*hlen+2 || K>KMAX) return 0;
  if(!rsa_private_crt(em,in,k)) return 0;
  rsa_sha256((const unsigned char*)"",0,lHash);
  mgf1_sha256(smask,hlen,maskedDB,dblen); for(i=0;i<hlen;i++) seed[i]=maskedSeed[i]^smask[i];
  mgf1_sha256(dbmask,dblen,seed,hlen); for(i=0;i<dblen;i++) db[i]=maskedDB[i]^dbmask[i];
  bad=em[0]; for(i=0;i<32;i++) bad|=db[i]^lHash[i];
  for(i=32;i<dblen;i++){                       /* at = the position of the first nonzero byte */
    uint64_t nz=rktcrypto_ct_barrier(0-(((uint64_t)0-db[i])>>63)), first=nz&~seen;
    at|=(uint64_t)i&first; bad|=(uint64_t)(db[i]^1)&first; seen|=nz;
  }
  bad|=~seen;
  if(!rktcrypto_ct_barrier(bad)){ i=(int)at+1; *mlen=dblen-i; memcpy(msg,db+i,*mlen); ok=1; }
  RKTCRYPTO_WIPE(em); RKTCRYPTO_WIPE(db);
  RKTCRYPTO_WIPE(seed); RKTCRYPTO_WIPE(dbmask);
  return ok;
}

/* RSAES-PKCS1-v1_5 (RFC 8017 sec 7.2): EM = 0x00 || 0x02 || PS || 0x00 || M,
   where PS is >= 8 nonzero random bytes. The result of the decryption tells whether the
   padding was right, which is an oracle: a caller must not let it show. */
int rsa_pkcs1_v15_encrypt(unsigned char*out,const unsigned char*msg,int mlen,const rsa_key*k){
  int K=k->klen, pslen=K-mlen-3, i; unsigned char em[KMAX];
  if(mlen>K-11 || mlen<0) return 0;
  em[0]=0; em[1]=2;
  if(!rktcrypto_random_bytes(em+2,0,pslen)) return 0;
  for(i=2;i<2+pslen;i++) while(em[i]==0){ if(!rktcrypto_random_bytes(em+i,0,1)) return 0; }  /* PS must be nonzero */
  em[2+pslen]=0; memcpy(em+3+pslen,msg,mlen);
  rsa_public(out,em,k); return 1;
}
int rsa_pkcs1_v15_decrypt(unsigned char*msg,int*mlen,const unsigned char*in,const rsa_key*k){
  int K=k->klen, i, ok; unsigned char em[KMAX];
  if(K<11 || K>KMAX || !rsa_private_crt(em,in,k)) return 0;
  i=2; while(i<K && em[i]!=0) i++;
  ok = em[0]==0 && em[1]==2 && i>=10 && i<K;   /* PS must be >= 8 bytes and terminator present */
  if(ok){ i++; *mlen=K-i; memcpy(msg,em+i,*mlen); }
  RKTCRYPTO_WIPE(em); return ok;
}
