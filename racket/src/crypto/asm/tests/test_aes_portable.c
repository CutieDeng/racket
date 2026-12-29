/* The AES modes over pseudo-random (key, iv, length, key size): prints one line per
   operation. portable-check.sh compares the output of the archive with the output of the
   same files compiled for a processor that need not have the AES instructions. Every
   ciphertext is also decrypted again here, and every operation is repeated with in == out;
   a failure of either is printed and is the exit status. */
#include <stdio.h>
#include <string.h>
#include <stdint.h>
#include "rktcrypto.h"
#include "rktcrypto_cipher.h"
static uint64_t st=0x1234567890abcdefULL;
static unsigned rnd(void){ st=st*6364136223846793005ULL+1; return (unsigned)(st>>33); }
static void fill(unsigned char*b,int n){ for(int i=0;i<n;i++) b[i]=(unsigned char)rnd(); }
static int bad=0;
static void show(const char*op,int kl,const unsigned char*b,int n){ printf("%s %d ",op,kl); for(int i=0;i<n;i++) printf("%02x",b[i]); printf("\n"); }
static void same(const char*op,const unsigned char*a,const unsigned char*b,int n){ if(memcmp(a,b,(size_t)n)){ bad++; printf("%s: does not decrypt\n",op); } }
/* call(b,b) must give what the call with a separate output gave */
#define IN_PLACE(op,src,want,n,call) do{ memcpy(b,src,(size_t)(n)); call; if(memcmp(b,want,(size_t)(n))){ bad++; printf("%s: differs in place, length %d\n",op,(int)(n)); } }while(0)
int main(void){
  int ks[3]={16,24,32};
  for(int t=0;t<4000;t++){
    int kl=ks[rnd()%3]; unsigned char key[64],iv[16],in[600],a[600],b[600]; fill(key,64); fill(iv,16);
    int len=(int)(rnd()%512)+1,blk; fill(in,len); blk=(len/16)*16;
    if(t%4==0) memset(iv+8,0xff,8);        /* the counter carries */
    rktcrypto_aes_ctr(key,kl,iv,in,a,len); show("ctr",kl,a,len); rktcrypto_aes_ctr(key,kl,iv,a,b,len); same("ctr",b,in,len);
    IN_PLACE("ctr",in,a,len,rktcrypto_aes_ctr(key,kl,iv,b,b,len));
    if(blk>=16){ rktcrypto_aes_cbc_encrypt(key,kl,iv,in,a,blk); show("cbc",kl,a,blk); rktcrypto_aes_cbc_decrypt(key,kl,iv,a,b,blk); same("cbc",b,in,blk);
      IN_PLACE("cbc encrypt",in,a,blk,rktcrypto_aes_cbc_encrypt(key,kl,iv,b,b,blk)); IN_PLACE("cbc decrypt",a,in,blk,rktcrypto_aes_cbc_decrypt(key,kl,iv,b,b,blk)); }
    rktcrypto_aes_cmac(key,kl,in,len,a); show("cmac",kl,a,16);
    if((kl==16||kl==32)&&len>=16){         /* the two keys are key[0..2kl) */
      rktcrypto_aes_xts(key,kl,iv,in,a,len,1); show("xts",kl,a,len); rktcrypto_aes_xts(key,kl,iv,a,b,len,0); same("xts",b,in,len);
      IN_PLACE("xts encrypt",in,a,len,rktcrypto_aes_xts(key,kl,iv,b,b,len,1)); IN_PLACE("xts decrypt",a,in,len,rktcrypto_aes_xts(key,kl,iv,b,b,len,0)); }
  }
  return bad!=0;
}
