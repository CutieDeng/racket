// recbench: per-record AEAD cost, rktcrypto (TLS record seal/open) vs OpenSSL EVP AES-128-GCM, small vs large payloads
#include "rktcrypto.h"
#include <openssl/evp.h>
#include <stdio.h>
#include <string.h>
#include <time.h>
#include <stdint.h>
static double now(void){ struct timespec ts; clock_gettime(CLOCK_MONOTONIC_RAW,&ts); return ts.tv_sec+ts.tv_nsec*1e-9; }
int main(void){
    int aead = RKTCRYPTO_AEAD_AES128_GCM;
    printf("rktcrypto AES128-GCM expanded_key_size = %ld (0 => key schedule + GHASH key recomputed per call)\n", (long)rktcrypto_aead_expanded_key_size(aead));
    unsigned char key[16]={1}, iv[12]={2}, xkey[1024]; intptr_t xs=rktcrypto_aead_expanded_key_size(aead); if(xs>0) rktcrypto_aead_expand_key(aead,key,16,xkey,xs);
    static unsigned char pt[17000], rec[17100], out[17100];
    size_t sizes[]={64,128,512,16384};
    for(int si=0;si<4;si++){ size_t n=sizes[si]; int iters = n<1000? 200000 : 20000;
        // rktcrypto record seal + open (raw key)
        double t0=now(); for(int i=0;i<iters;i++){ pt[n]=23; intptr_t rl=rktcrypto_tls13_record_seal(aead,key,16,iv,12,(uint64_t)i,pt,(intptr_t)n+1,rec); rktcrypto_tls13_record_open(aead,key,16,iv,12,(uint64_t)i,rec,rl,out);} double t1=now();
        double rk_raw=(t1-t0)/iters*1e6;
        double rk_x=-1; if(xs>0){ t0=now(); for(int i=0;i<iters;i++){ pt[n]=23; intptr_t rl=rktcrypto_tls13_record_seal(aead,xkey,xs,iv,12,(uint64_t)i,pt,(intptr_t)n+1,rec); rktcrypto_tls13_record_open(aead,xkey,xs,iv,12,(uint64_t)i,rec,rl,out);} t1=now(); rk_x=(t1-t0)/iters*1e6; }
        // OpenSSL EVP: encrypt+decrypt with 5-byte AAD, reusing ctx (as libssl does)
        EVP_CIPHER_CTX *e=EVP_CIPHER_CTX_new(), *d=EVP_CIPHER_CTX_new(); EVP_EncryptInit_ex(e,EVP_aes_128_gcm(),NULL,key,iv); EVP_DecryptInit_ex(d,EVP_aes_128_gcm(),NULL,key,iv);
        unsigned char aad[5]={23,3,3,0,0}, tag[16]; int ol;
        t0=now(); for(int i=0;i<iters;i++){ EVP_EncryptInit_ex(e,NULL,NULL,NULL,iv); EVP_EncryptUpdate(e,NULL,&ol,aad,5); EVP_EncryptUpdate(e,rec,&ol,pt,(int)n+1); EVP_EncryptFinal_ex(e,rec+ol,&ol); EVP_CIPHER_CTX_ctrl(e,EVP_CTRL_GCM_GET_TAG,16,tag);
            EVP_DecryptInit_ex(d,NULL,NULL,NULL,iv); EVP_DecryptUpdate(d,NULL,&ol,aad,5); EVP_DecryptUpdate(d,out,&ol,rec,(int)n+1); EVP_CIPHER_CTX_ctrl(d,EVP_CTRL_GCM_SET_TAG,16,tag); EVP_DecryptFinal_ex(d,out+ol,&ol);} t1=now();
        double os=(t1-t0)/iters*1e6;
        printf("payload %6zu B: seal+open  rktcrypto raw-key %7.3f us  expanded-key %7.3f us  | OpenSSL EVP %7.3f us\n", n, rk_raw, rk_x, os);
        EVP_CIPHER_CTX_free(e); EVP_CIPHER_CTX_free(d);
    }
    return 0;
}
