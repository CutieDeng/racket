#ifndef RKTCRYPTO_RSA_H
#define RKTCRYPTO_RSA_H
#include "rktcrypto_bn.h"
/* klen: modulus bytes, at most RKTCRYPTO_RSA_MAX_BYTES (rktcrypto.h) */
typedef struct { int klen; BN n,e,d,p,q,dP,dQ,qInv;
  uint64_t n0_n; BN rr_n; } rsa_key;
void rsa_key_precompute(rsa_key*k);
/* out = in^e mod n. Variable-time: the public operation. */
void rsa_public(unsigned char*out,const unsigned char*in,const rsa_key*k);
/* out = in^d mod n, constant-time and blinded, checked against the public exponent.
   Returns 1, or 0 with nothing written. The functions below that use it return its 0. */
int rsa_private_crt(unsigned char*out,const unsigned char*in,const rsa_key*k);
int rsa_pkcs1_sha256_sign(unsigned char*sig,const unsigned char*hash,const rsa_key*k);
int rsa_pkcs1_sha256_verify(const unsigned char*sig,const unsigned char*hash,const rsa_key*k);
/* RSASSA-PSS (SHA-256 / MGF1-SHA256). mHash is the 32-byte SHA-256 of the
   message. _sign draws a fresh 32-byte salt (sLen=hLen); _salt takes one. */
int rsa_pss_sha256_sign(unsigned char*sig,const unsigned char*mHash,const rsa_key*k);
int rsa_pss_sha256_sign_salt(unsigned char*sig,const unsigned char*mHash,const unsigned char*salt,int slen,const rsa_key*k);
int rsa_pss_sha256_verify(const unsigned char*sig,const unsigned char*mHash,int slen,const rsa_key*k);
/* RSAES-OAEP (SHA-256 / MGF1-SHA256, empty label). _encrypt draws a fresh
   32-byte seed; _seed takes one. decrypt writes the plaintext length to *mlen. */
int rsa_oaep_sha256_encrypt(unsigned char*out,const unsigned char*msg,int mlen,const rsa_key*k);
int rsa_oaep_sha256_encrypt_seed(unsigned char*out,const unsigned char*msg,int mlen,const unsigned char*seed,const rsa_key*k);
int rsa_oaep_sha256_decrypt(unsigned char*msg,int*mlen,const unsigned char*in,const rsa_key*k);
/* RSAES-PKCS1-v1_5 encryption. msg up to klen-11 bytes. */
int rsa_pkcs1_v15_encrypt(unsigned char*out,const unsigned char*msg,int mlen,const rsa_key*k);
int rsa_pkcs1_v15_decrypt(unsigned char*msg,int*mlen,const unsigned char*in,const rsa_key*k);
/* Generate an RSA key of klen bytes with public exponent e (e.g. 65537).
   Fills every field of k and precomputes Montgomery contexts. Returns 1 on
   success, 0 on failure (klen odd, below 64 or above RSA_KEYGEN_MAX_BYTES, or no
   random numbers). Uses Miller-Rabin probable primes. */
#define RSA_KEYGEN_MAX_BYTES 1024
int rsa_keygen(rsa_key*k,int klen,uint64_t e);
#endif
