/* rktcrypto functions for SSH: bcrypt_pbkdf known answers, the OpenSSH
   chacha20-poly1305 packet cipher (round trip, tampering, bounds, agreement
   with the primitives it is defined by), AES-CTR (SP 800-38A F.5.5 and
   splitting). Prints ALL PASS or FAILURES. */
#include <stdio.h>
#include <string.h>
#include "rktcrypto.h"
#include "rktcrypto_cipher.h"
static int fails;
#define CHECK(c) do{ if(!(c)){ fails++; printf("FAIL line %d: %s\n",__LINE__,#c);} }while(0)
static void hex(const char*h,unsigned char*o){ unsigned v; while(*h){ sscanf(h,"%2x",&v); *o++=(unsigned char)v; h+=2; } }
static void kdf(const char*p,const char*s,int r,const char*want){
  unsigned char w[128],o[129]; intptr_t n=(intptr_t)strlen(want)/2; hex(want,w); o[n]=0xA5;
  CHECK(rktcrypto_bcrypt_pbkdf((const unsigned char*)p,(intptr_t)strlen(p),(const unsigned char*)s,(intptr_t)strlen(s),r,o,n)==1);
  CHECK(memcmp(o,w,(size_t)n)==0); CHECK(o[n]==0xA5);
}
int main(void){
  unsigned char key[64],pkt[2100],enc[2130],dec[2100],o[64]; int i,len;
  /* OpenBSD regress/lib/libutil/bcrypt_pbkdf */
  kdf("password","salt",4,"5bbf0cc293587f1c3635555c27796598d47e579071bf427e9d8fbe842aba34d9");
  CHECK(!rktcrypto_bcrypt_pbkdf(key,0,key,8,1,o,32)); CHECK(!rktcrypto_bcrypt_pbkdf(key,8,key,0,1,o,32));
  CHECK(!rktcrypto_bcrypt_pbkdf(key,8,key,8,0,o,32)); CHECK(!rktcrypto_bcrypt_pbkdf(key,8,key,8,1,o,0));
  CHECK(!rktcrypto_bcrypt_pbkdf(key,8,key,8,1,o,1025)); CHECK(!rktcrypto_bcrypt_pbkdf(key,8,key,1025,1,o,32));
  for(i=0;i<64;i++) key[i]=(unsigned char)(i*7+1);
  for(i=0;i<2100;i++) pkt[i]=(unsigned char)(i*31+5);
  for(len=4;len<=2050;len+=(len<300?1:173)){
    uint32_t seq=(uint32_t)len*2654435761u; unsigned char n[12]={0},b[64],l[4],t[16]; rktcrypto_poly1305_ctx_t p;
    memset(enc,0xEE,sizeof enc); memset(dec,0xDD,sizeof dec);
    CHECK(rktcrypto_ssh_chachapoly_seal(key,seq,pkt,3,3+len,enc,5)==1);
    CHECK(enc[4]==0xEE && enc[5+len+16]==0xEE);
    n[8]=seq>>24;n[9]=seq>>16;n[10]=seq>>8;n[11]=seq;
    rktcrypto_chacha20_block(key+32,n,0,b); for(i=0;i<4;i++) CHECK(enc[5+i]==(pkt[3+i]^b[i]));
    rktcrypto_chacha20_block(key,n,0,b); rktcrypto_poly1305_init(&p,b); rktcrypto_poly1305_update(&p,enc+5,len); rktcrypto_poly1305_final(&p,t);
    CHECK(memcmp(t,enc+5+len,16)==0);
    rktcrypto_ssh_chachapoly_length(key,seq,enc,5,l); CHECK(memcmp(l,pkt+3,4)==0);
    CHECK(rktcrypto_ssh_chachapoly_open(key,seq,enc,5,5+len+16,dec,2)==1);
    CHECK(memcmp(dec+2,pkt+7,(size_t)(len-4))==0); CHECK(dec[1]==0xDD && dec[2+len-4]==0xDD);
    for(i=0;i<len+16;i+=(len<40?1:97)){ enc[5+i]^=0x40; memset(dec,0xDD,sizeof dec);
      CHECK(rktcrypto_ssh_chachapoly_open(key,seq,enc,5,5+len+16,dec,0)==0); CHECK(dec[0]==0xDD); enc[5+i]^=0x40; }
    CHECK(rktcrypto_ssh_chachapoly_open(key,seq+1,enc,5,5+len+16,dec,0)==0);
  }
  CHECK(!rktcrypto_ssh_chachapoly_seal(key,0,pkt,0,3,enc,0)); CHECK(!rktcrypto_ssh_chachapoly_open(key,0,enc,0,19,dec,0));
  { unsigned char k[32],iv[16],pt[64],ct[64],a[64],iv2[16];
    hex("603deb1015ca71be2b73aef0857d77811f352c073b6108d72d9810a30914dff4",k); hex("f0f1f2f3f4f5f6f7f8f9fafbfcfdfeff",iv);
    hex("6bc1bee22e409f96e93d7e117393172aae2d8a571e03ac9c9eb76fac45af8e5130c81c46a35ce411e5fbc1191a0a52eff69f2445df4f9b17ad2b417be66c3710",pt);
    hex("601ec313775789a5b7a7f504bbf3d228f443e3ca4d62b59aca84e990cacaf5c52b0930daa23de94ce87017ba2d84988ddfc9c58db67aada613c2dd08457941a6",ct);
    rktcrypto_aes_ctr(k,32,iv,pt,a,64); CHECK(memcmp(a,ct,64)==0);
    memcpy(iv2,iv,16); iv2[15]=0x01; iv2[14]=0xff; /* iv + 2 carries out of the last byte */
    iv2[15]=(unsigned char)(iv[15]+2); iv2[14]=(unsigned char)(iv[14]+1);
    rktcrypto_aes_ctr(k,32,iv2,pt+32,a,32); CHECK(memcmp(a,ct+32,32)==0); }
  printf(fails?"FAILURES %d\n":"ALL PASS\n",fails); return fails!=0;
}
