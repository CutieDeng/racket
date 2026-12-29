/* Secrets left on the C stack. Each call runs on a thread whose stack was painted before;
   after it returns, the stack is searched for the secret inputs, for values that give them
   away, and for secret results. Nothing may be found. The search is for whole values in
   memory order, so it does not see partial or differently packed copies.
   Prints "ALL PASS" or "FAILURES" and exits nonzero on a failure. */
#include "../../rktcrypto_mldsa44.c"     /* for unpack_sk and the NTT */
#include "rktcrypto_cipher.h"
#include "rktcrypto_ffc.h"
#include "rsa_test_keys.h"
#include <stdio.h>
#include <stdlib.h>
#include <pthread.h>

#define SZ (2 << 20)
static unsigned char *stk;
static unsigned char pk[4000], sk[8000], sig[8000], out[8000], text[600], seed[64], key[64], iv[16];
static unsigned char P[256], priv[80], pub[256], peer[256], pt[160], ct[2000], ss[64], der[4000];
static intptr_t privlen, derlen;
static int fails;

typedef void (*fn)(void);
static void *run(void *f) { (*(fn *)f)(); return 0; }
static void call(fn f) {
  pthread_attr_t a; pthread_t t;
  memset(stk, 0x5c, SZ);
  pthread_attr_init(&a);
  if (pthread_attr_setstack(&a, stk, SZ) || pthread_create(&t, &a, run, &f)) { puts("no thread"); exit(1); }
  pthread_join(t, 0);
}
static int find(const void *p, long n) {
  const unsigned char *b = p; long i; int c = 0;
  for (i = 0; i + n <= SZ; i++) if (stk[i] == b[0] && !memcmp(stk + i, b, (size_t)n)) c++;
  return c;
}
/* in the byte order given and in the other one, as limbs keep it */
static int both(const unsigned char *p, int n) {
  unsigned char r[256]; int i;
  for (i = 0; i < n; i++) r[i] = p[n - 1 - i];
  return find(p, n) + find(r, n);
}
/* without the ends, which clamping changes */
static int inner(const unsigned char *p, int n) { return both(p + 8, n - 16); }
static void none(const char *what, int c) { if (c) { fails++; printf("FAIL: %s: %d on the stack\n", what, c); } }

#define FN(name, body) static void name(void) { body; }
FN(nothing, ;)
FN(mldsa_key, rktcrypto_mldsa44_keypair_derand(pk, sk, seed))
FN(mldsa_sign, rktcrypto_mldsa44_sign_ctx(sig, text, 100, text, 3, sk))
FN(ctr, rktcrypto_aes_ctr(key, 32, iv, text, out, 600))
FN(cbc, rktcrypto_aes_cbc_encrypt(key, 32, iv, text, out, 592))
FN(cbcd, rktcrypto_aes_cbc_decrypt(key, 32, iv, text, out, 592))
FN(xts, rktcrypto_aes_xts(key, 32, iv, text, out, 592, 1))
FN(cmac, rktcrypto_aes_cmac(key, 32, text, 600, out))
FN(gcm, rktcrypto_aes256gcm_seal(key, iv, text, 0, 20, text, 0, 600, out, 0))
FN(ccm, rktcrypto_aes256ccm_seal(key, iv, text, 0, 20, text, 0, 600, out, 0))
FN(umac, rktcrypto_umac(64, key, 16, iv, 8, text, 600, out))
FN(chacha, rktcrypto_chacha20_xor(key, iv, 1, text, out, 600))
FN(chachapoly, rktcrypto_ssh_chachapoly_seal(key, 7, text, 0, 600, out, 0))
FN(dhkey, rktcrypto_dh_keygen(P, 256, (const unsigned char *)"\2", 1, 225, priv, &privlen, pub))
FN(dh, rktcrypto_dh_derive(P, 256, priv, privlen, peer, 256, out))
FN(rsa, rktcrypto_rsa_sign_msg(0, RKTCRYPTO_SHA256, der, derlen, text, 100, sig))
FN(x25519, rktcrypto_x25519(out, priv, peer))
FN(x448, rktcrypto_x448(out, priv, peer))
FN(ed25519, rktcrypto_ed25519_sign(sig, text, 100, priv))
FN(p256, rktcrypto_p256_ecdh(out, priv, pt))
FN(p256s, rktcrypto_p256_ecdsa_sign(sig, text, 100, priv))
FN(p384, rktcrypto_p384_ecdh(out, priv, pt))
FN(p384s, rktcrypto_p384_ecdsa_sign(sig, text, 100, priv))
FN(p521, rktcrypto_p521_ecdh(out, priv, pt))
FN(p521s, rktcrypto_p521_ecdsa_sign(sig, text, 100, priv))
FN(kem_key, rktcrypto_mlkem768_keypair_derand(pk, sk, seed))
FN(kem_enc, rktcrypto_mlkem768_enc_derand(ct, ss, pk, seed))
FN(kem_dec, rktcrypto_mlkem768_decaps(ss, ct, sk))

static int hexv(int c) { return c <= '9' ? c - '0' : c - 'a' + 10; }

static void round_(void) {
  unsigned char h[64], o[80]; int i;
  rktcrypto_random_bytes(seed, 0, 64); rktcrypto_random_bytes(key, 0, 64); rktcrypto_random_bytes(text, 0, 600);

  call(mldsa_key);
  none("mldsa44 keypair: seed", find(seed, 32));
  none("mldsa44 keypair: K", find(sk + 32, 32));
  { static unsigned char rho[32], tr[64], kk[32]; static polyveck t0, s2; static polyvecl s1;
    unpack_sk(rho, tr, kk, &t0, &s1, &s2, sk);
    none("mldsa44 keypair: s1", find(&s1.vec[0], sizeof s1.vec[0]));
    none("mldsa44 keypair: s2", find(&s2.vec[0], sizeof s2.vec[0]));
    polyvecl_ntt(&s1); polyveck_ntt(&s2); polyveck_ntt(&t0);
    call(mldsa_sign);
    none("mldsa44 sign: K", find(sk + 32, 32));
    none("mldsa44 sign: s1", find(&s1, sizeof s1)); none("mldsa44 sign: s2", find(&s2, sizeof s2));
    none("mldsa44 sign: t0", find(&t0, sizeof t0)); }

  { static const struct { const char *n; fn f; int off, len; } sym[] = {
      { "aes-ctr key", ctr, 0, 32 }, { "aes-cbc key", cbc, 0, 32 }, { "aes-cbc decrypt key", cbcd, 0, 32 },
      { "aes-xts key", xts, 0, 32 }, { "aes-cmac key", cmac, 0, 32 }, { "aes256-gcm key", gcm, 0, 32 },
      { "aes256-ccm key", ccm, 0, 32 }, { "umac key", umac, 0, 16 }, { "chacha20 key", chacha, 0, 32 },
      { "ssh chachapoly text key", chachapoly, 0, 32 }, { "ssh chachapoly length key", chachapoly, 32, 32 } };
    for (i = 0; i < (int)(sizeof sym / sizeof sym[0]); i++) { call(sym[i].f); none(sym[i].n, find(key + sym[i].off, sym[i].len)); } }

  memset(P, 255, 256); rktcrypto_random_bytes(peer, 0, 256); peer[0] &= 127;
  call(dhkey); none("dh keygen: exponent", both(priv, (int)privlen));
  call(dh); none("dh derive: exponent", both(priv, (int)privlen)); none("dh derive: shared secret", both(out, 256));

  derlen = (intptr_t)strlen(rsa3072_der) / 2;
  for (i = 0; i < derlen; i++) der[i] = (unsigned char)(hexv(rsa3072_der[2 * i]) << 4 | hexv(rsa3072_der[2 * i + 1]));
  call(rsa);
  { unsigned char *p = der + 4; intptr_t n; int f; static const char *nm[] = { "", "", "", "rsa: d", "rsa: p", "rsa: q", "rsa: dP", "rsa: dQ", "rsa: qInv" };
    for (f = 0; f < 9; f++) {
      int k; p++; if (*p < 0x80) n = *p++; else for (k = *p++ & 0x7f, n = 0; k > 0; k--) n = n << 8 | *p++;
      if (f >= 3) { int z = *p == 0, m = n - z > 256 ? 256 : (int)(n - z); none(nm[f], both(p + n - m, m)); }
      p += n; } }

  rktcrypto_random_bytes(priv, 0, 80); rktcrypto_random_bytes(peer, 0, 56);
  call(x25519); none("x25519: scalar", inner(priv, 32)); none("x25519: result", both(out, 32));
  call(x448); none("x448: scalar", inner(priv, 56));
  call(ed25519); none("ed25519: seed", both(priv, 32));
  rktcrypto_digest_oneshot(RKTCRYPTO_SHA512, priv, 0, 32, h, 0, 64);
  none("ed25519: scalar", inner(h, 32)); none("ed25519: prefix", find(h + 32, 32));
  priv[0] = 0; rktcrypto_random_bytes(o, 0, 80); o[0] = 0;
  rktcrypto_p256_pubkey(pt, o); call(p256); none("p256 ecdh: scalar", both(priv, 32)); none("p256 ecdh: result", both(out, 32));
  call(p256s); none("p256 sign: scalar", both(priv, 32));
  rktcrypto_p384_pubkey(pt, o); call(p384); none("p384 ecdh: scalar", both(priv, 48));
  call(p384s); none("p384 sign: scalar", both(priv, 48));
  rktcrypto_p521_pubkey(pt, o); call(p521); none("p521 ecdh: scalar", both(priv, 64));
  call(p521s); none("p521 sign: scalar", both(priv, 64));

  call(kem_key); none("mlkem768 keypair: seed", find(seed, 32) + find(seed + 32, 32));
  call(kem_enc); none("mlkem768 encaps: message", find(seed, 32)); none("mlkem768 encaps: secret", find(ss, 32));
  call(kem_dec); none("mlkem768 decaps: message", find(seed, 32)); none("mlkem768 decaps: secret", find(ss, 32));
  none("mlkem768 decaps: z", find(seed + 32, 32));
}

int main(void) {
  int i;
  if (posix_memalign((void **)&stk, 65536, SZ)) return 1;
  /* several rounds: which copies remain can depend on the last digit of an exponent */
  for (i = 0; i < 12; i++) round_();
  call(nothing); none("control", find(key, 32) + find(priv, 32));
  puts(fails ? "FAILURES" : "ALL PASS");
  return fails != 0;
}
