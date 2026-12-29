/* Constant time, checked with valgrind's memcheck: every secret is marked undefined, and
   memcheck reports a branch, a table index or a system call that depends on it. Keys,
   private exponents, nonces, blinding factors and everything computed from them count as
   secret. The places where such a value may decide something are in const-time.supp, with
   the reason. Run by asm/tests/ct-check.sh.

     test_const_time          all operations with the processor's features
     test_const_time soft     the software paths (AES, GHASH)
   Prints one line per operation, then "ALL PASS" or "FAILURES". */
#include <stdio.h>
#include <string.h>
#include <valgrind/memcheck.h>
#include "rktcrypto.h"
#include "rktcrypto_cipher.h"
#include "rktcrypto_ffc.h"
#include "rktcrypto_cpu.h"
#include "rsa_test_keys.h"

#define SECRET(p, n) VALGRIND_MAKE_MEM_UNDEFINED(p, n)
#define PUBLIC(p, n) VALGRIND_MAKE_MEM_DEFINED(p, n)

/* Takes the place of the library's generator: reproducible, and marked as secret. */
static uint64_t state = 0x9e3779b97f4a7c15ULL;
int rktcrypto_random_bytes(unsigned char *out, intptr_t start, intptr_t end) {
  intptr_t i;
  for (i = start; i < end; i++) { state ^= state << 13; state ^= state >> 7; state ^= state << 17; out[i] = (unsigned char)(state >> 32); }
  SECRET(out + start, end - start);
  return 1;
}

static int fails;
static unsigned long before;
#define RUN(name, secret, nsecret, call) do { \
    unsigned long n_; SECRET(secret, nsecret); before = VALGRIND_COUNT_ERRORS; call; n_ = VALGRIND_COUNT_ERRORS - before; \
    PUBLIC(secret, nsecret); PUBLIC(out, sizeof out); if (n_) fails++; \
    printf("  %-24s %s", name, n_ ? "FAIL" : "ok\n"); if (n_) printf(" (%lu reports)\n", n_); fflush(stdout); } while (0)

static unsigned char in[8192], out[9000], key[80], other[80], iv[16] = { 1 }, pt[160], der[4000], pub[1024], priv[64];
static int hexv(int c) { return c <= '9' ? c - '0' : c - 'a' + 10; }

static void rsa(const char *name, const char *hex) {
  intptr_t len = (intptr_t)strlen(hex) / 2, n; int i, k; unsigned char *p = der + 4;
  for (i = 0; i < len; i++) der[i] = (unsigned char)(hexv(hex[2 * i]) << 4 | hexv(hex[2 * i + 1]));
  for (i = 0; i < 9; i++) {
    p++; if (*p < 0x80) n = *p++; else for (k = *p++ & 0x7f, n = 0; k > 0; k--) n = n << 8 | *p++;
    if (i >= 3) SECRET(p + 2, n - 2);    /* the lengths of the numbers are public, so their first bytes are */
    p += n;
  }
  RUN(name, der, 0, rktcrypto_rsa_sign_msg(0, RKTCRYPTO_SHA256, der, len, in, 32, out));
  PUBLIC(der, sizeof der);
}

#define CURVE(label, c) \
  rktcrypto_##c##_pubkey(pt, other); PUBLIC(pt, sizeof pt); \
  RUN(label " ecdh", key, 80, rktcrypto_##c##_ecdh(out, key, pt)); \
  RUN(label " ecdsa sign", key, 80, rktcrypto_##c##_ecdsa_sign(out, in, 32, key)); \
  RUN(label " public key", key, 80, rktcrypto_##c##_pubkey(out, key));

int main(int argc, char **argv) {
  int i; intptr_t pl;
  if (!RUNNING_ON_VALGRIND) { puts("not under valgrind: nothing checked"); return 2; }
  if (argc > 1 && !strcmp(argv[1], "soft")) rktcrypto_cpu_override_features(0, 1);
  printf("cpu features %#x\n", rktcrypto_cpu_features());
  for (i = 0; i < (int)sizeof in; i++) in[i] = (unsigned char)(i * 7);
  for (i = 0; i < 80; i++) { key[i] = (unsigned char)(i * 31 + 7); other[i] = (unsigned char)(i * 17 + 5); }

  RUN("aes128-ctr", key, 64, rktcrypto_aes_ctr(key, 16, iv, in, out, 1000));
  RUN("aes192-ctr", key, 64, rktcrypto_aes_ctr(key, 24, iv, in, out, 1000));
  RUN("aes256-ctr", key, 64, rktcrypto_aes_ctr(key, 32, iv, in, out, 1000));
  RUN("aes-cbc encrypt", key, 64, rktcrypto_aes_cbc_encrypt(key, 32, iv, in, out, 256));
  RUN("aes-cbc decrypt", key, 64, rktcrypto_aes_cbc_decrypt(key, 32, iv, in, out, 256));
  RUN("aes-xts", key, 64, rktcrypto_aes_xts(key, 32, iv, in, out, 500, 1));
  RUN("aes-cmac", key, 64, rktcrypto_aes_cmac(key, 32, in, 200, out));
  RUN("aes-gmac", key, 64, rktcrypto_aes_gmac(key, 32, iv, in, 200, out));
  RUN("aes128-gcm", key, 64, rktcrypto_aes128gcm_seal(key, iv, in, 0, 13, in, 0, 1000, out, 0));
  RUN("aes256-gcm", key, 64, rktcrypto_aes256gcm_seal(key, iv, in, 0, 13, in, 0, 1000, out, 0));
  RUN("aes256-ccm", key, 64, rktcrypto_aes256ccm_seal(key, iv, in, 0, 13, in, 0, 1000, out, 0));
  RUN("umac64", key, 64, rktcrypto_umac(64, key, 16, iv, 8, in, 8000, out));
  RUN("umac128", key, 64, rktcrypto_umac(128, key, 16, iv, 8, in, 8000, out));
  RUN("ssh chachapoly", key, 64, rktcrypto_ssh_chachapoly_seal(key, 5, in, 0, 1000, out, 0));
  rsa("rsa3072 sign", rsa3072_der);

  rktcrypto_ffdhe_keygen(2048, priv, &pl, pub); PUBLIC(priv, sizeof priv); PUBLIC(pub, sizeof pub); PUBLIC(&pl, sizeof pl);
  RUN("ffdhe2048 derive", priv, pl, rktcrypto_ffdhe_derive(2048, priv, pl, pub, 256, out));
  rktcrypto_ffdhe_keygen(3072, priv, &pl, pub); PUBLIC(priv, sizeof priv); PUBLIC(pub, sizeof pub); PUBLIC(&pl, sizeof pl);
  RUN("ffdhe3072 derive", priv, pl, rktcrypto_ffdhe_derive(3072, priv, pl, pub, 384, out));

  key[0] = 0; other[0] = 0;              /* below every group order */
  CURVE("p256", p256)
  CURVE("p384", p384)
  CURVE("p521", p521)
  CURVE("brainpoolP256", brainpoolP256)
  CURVE("brainpoolP384", brainpoolP384)
  CURVE("brainpoolP512", brainpoolP512)
  RUN("x25519", key, 80, rktcrypto_x25519(out, key, other));
  RUN("x448", key, 80, rktcrypto_x448(out, key, other));
  RUN("ed25519 sign", key, 80, rktcrypto_ed25519_sign(out, in, 32, key));
  rktcrypto_ed448_pubkey(pt, key);
  RUN("ed448 sign", key, 80, rktcrypto_ed448_sign(out, in, 32, key, pt));
  { static unsigned char pk[1184], sk[2400], ct[1088];
    rktcrypto_mlkem768_keypair_derand(pk, sk, in); rktcrypto_mlkem768_enc_derand(ct, out, pk, in);
    SECRET(sk, 1152);
    RUN("mlkem768 decaps", sk + 2368, 32, rktcrypto_mlkem768_decaps(out, ct, sk)); }
  puts(fails ? "FAILURES" : "ALL PASS");
  return fails != 0;
}
