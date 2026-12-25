/* RSA with moduli up to RKTCRYPTO_RSA_MAX_BYTES through the public entry points, and what a
   private-key operation does with a damaged key:
     sign       3072, 8192 and 16384 bits, PKCS#1 v1.5 and PSS: signs, and the signature
                verifies; a changed signature or message does not
     bounds     nothing is written past the length of the modulus, by the signature or by
                OAEP encryption
     limit      a modulus of one byte more is refused, not cut off
     fault      with a wrong CRT parameter no signature is returned: one that is wrong
                modulo one prime gives away the factors of the modulus
     blinding   PKCS#1 signatures are deterministic: the blinding does not change them
     stack      a signature works on a thread with a stack of 512 KB
   Prints "ALL PASS" or "FAILURES" and exits nonzero on a failure. */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <pthread.h>
#include "rktcrypto.h"
#include "rsa_test_keys.h"

#define RSA_BUF 2048                     /* RKTCRYPTO_RSA_MAX_BYTES */

static int fails = 0;
#define CHECK(c, ...) do { if (!(c)) { fails++; printf("FAIL: " __VA_ARGS__); printf("\n"); } } while (0)

static unsigned char der[12000];
static intptr_t derlen;
typedef struct { unsigned char *p; intptr_t n; } num;
static num part[9];                      /* version n e d p q dP dQ qInv, with leading zeros */

static int hexv(int c) { return c <= '9' ? c - '0' : c - 'a' + 10; }
static unsigned char *head(unsigned char *p, intptr_t *n) {
  int k;
  p++;
  if (*p < 0x80) { *n = *p++; return p; }
  for (k = *p++ & 0x7f, *n = 0; k > 0; k--) *n = *n << 8 | *p++;
  return p;
}
static void load(const char *h) {
  unsigned char *p; intptr_t n; int i;
  derlen = (intptr_t)strlen(h) / 2;
  for (i = 0; i < derlen; i++) der[i] = (unsigned char)(hexv(h[2 * i]) << 4 | hexv(h[2 * i + 1]));
  p = head(der, &n);
  for (i = 0; i < 9; i++) { part[i].p = p = head(p, &part[i].n); p += part[i].n; }
}
#define MARK 64
static unsigned char sig[RSA_BUF + MARK], sig2[RSA_BUF + MARK];
static int marked(const unsigned char *b, intptr_t n) { int i; for (i = 0; i < MARK; i++) if (b[n + i] != 0xa5) return 0; return 1; }

static void test_size(const char *name, const char *h) {
  static const int algs[] = { RKTCRYPTO_SHA256, RKTCRYPTO_SHA384, RKTCRYPTO_SHA512 };
  static const unsigned char msg[] = "message to sign";
  const unsigned char *n, *e; intptr_t nl, el, got; int pss, i;
  load(h);
  n = part[1].p; nl = part[1].n; if (!*n) { n++; nl--; }
  e = part[2].p; el = part[2].n;
  for (pss = 0; pss < 2; pss++) for (i = 0; i < 3; i++) {
    if (nl > 1100 && i) continue;        /* one hash is enough for the slow size */
    memset(sig, 0xa5, sizeof sig);
    got = rktcrypto_rsa_sign_msg(pss, algs[i], der, derlen, msg, 15, sig);
    CHECK(got == nl, "%s: sign pss=%d hash %d returns %ld", name, pss, i, (long)got);
    if (got != nl) continue;
    CHECK(marked(sig, nl), "%s: the signature is written past its end", name);
    CHECK(rktcrypto_rsa_verify_msg(pss, algs[i], n, nl, e, el, msg, 15, sig, nl) == 1, "%s: verify pss=%d hash %d", name, pss, i);
    CHECK(rktcrypto_rsa_verify_msg(pss, algs[i], n, nl, e, el, msg, 14, sig, nl) != 1, "%s: another message is accepted", name);
    sig[nl / 2] ^= 1;
    CHECK(rktcrypto_rsa_verify_msg(pss, algs[i], n, nl, e, el, msg, 15, sig, nl) != 1, "%s: a changed signature is accepted", name);
    sig[nl / 2] ^= 1;
    if (!pss) {
      rktcrypto_rsa_sign_msg(0, algs[i], der, derlen, msg, 15, sig2);
      CHECK(!memcmp(sig, sig2, (size_t)nl), "%s: two PKCS#1 signatures differ", name);
    }
  }
  memset(sig, 0xa5, sizeof sig);
  got = rktcrypto_rsa_oaep_encrypt_pub(n, nl, e, el, msg, 15, sig);
  CHECK(got == nl, "%s: OAEP returns %ld", name, (long)got);
  CHECK(marked(sig, nl), "%s: OAEP writes past its end", name);
}

static void test_limit(void) {
  static unsigned char n[RSA_BUF + 1], s[RSA_BUF + 1]; static const unsigned char e[] = { 1, 0, 1 };
  memset(n, 0xff, sizeof n); memset(s, 0x11, sizeof s); memset(sig, 0xa5, sizeof sig);
  CHECK(rktcrypto_rsa_verify_msg(0, RKTCRYPTO_SHA256, n, sizeof n, e, 3, n, 8, s, sizeof s) != 1, "limit: verify");
  CHECK(rktcrypto_rsa_oaep_encrypt_pub(n, sizeof n, e, 3, n, 8, sig) == 0, "limit: OAEP");
  CHECK(marked(sig, 0) && marked(sig, RSA_BUF), "limit: OAEP writes");
}

static void test_fault(void) {
  int i;
  for (i = 3; i < 9; i++) {              /* d is not used by the CRT: a change may go unnoticed */
    static const char *nm[] = { 0, 0, 0, "d", "p", "q", "dP", "dQ", "qInv" };
    intptr_t got;
    load(rsa3072_der);
    part[i].p[part[i].n / 2] ^= 0x10;
    memset(sig, 0xa5, sizeof sig);
    got = rktcrypto_rsa_sign_msg(0, RKTCRYPTO_SHA256, der, derlen, der, 15, sig);
    if (i == 3) continue;
    CHECK(got == 0, "fault: a signature with a wrong %s is returned", nm[i]);
    CHECK(marked(sig, 0) && marked(sig, 200), "fault: a failed signature writes its output (%s)", nm[i]);
  }
}

static void *signer(void *r) { *(intptr_t *)r = rktcrypto_rsa_sign_msg(0, RKTCRYPTO_SHA256, der, derlen, der, 15, sig); return 0; }
static void test_stack(void) {
  pthread_attr_t a; pthread_t t; intptr_t r = 0;
  load(rsa16384_der);
  pthread_attr_init(&a); pthread_attr_setstacksize(&a, 512 * 1024);
  if (pthread_create(&t, &a, signer, &r)) { CHECK(0, "stack: no thread"); return; }
  pthread_join(t, 0);
  CHECK(r == 2048, "stack: signature on a 512 KB stack returns %ld", (long)r);
}

int main(void) {
  test_size("3072", rsa3072_der);
  test_size("8192", rsa8192_der);
  test_size("16384", rsa16384_der);
  test_limit();
  test_fault();
  test_stack();
  puts(fails ? "FAILURES" : "ALL PASS");
  return fails != 0;
}
