/* The blinding of the RSA private-key operation. This file has its own random number
   generator in place of the library's, which can be made to fail or to repeat itself:
     nonrandom  without random numbers there is no signature, and the output is not written
     used       a signature draws random numbers, and they do not change the result
     retry      an unusable blinding value (0) is not used
   Prints "ALL PASS" or "FAILURES" and exits nonzero on a failure. */
#include <stdio.h>
#include <string.h>
#include "rktcrypto.h"
#include "rsa_test_keys.h"

static int fails = 0, calls = 0, fail_after = -1, zeros = 0;
static uint64_t state = 1;
int rktcrypto_random_bytes(unsigned char *out, intptr_t start, intptr_t end) {
  intptr_t i;
  if (fail_after >= 0 && calls >= fail_after) return 0;
  calls++;
  for (i = start; i < end; i++) { state ^= state << 13; state ^= state >> 7; state ^= state << 17; out[i] = zeros > 0 ? 0 : (unsigned char)(state >> 24); }
  if (zeros > 0) zeros--;
  return 1;
}
#define CHECK(c, m) do { if (!(c)) { fails++; printf("FAIL: %s\n", m); } } while (0)

static int hexv(int c) { return c <= '9' ? c - '0' : c - 'a' + 10; }
int main(void) {
  static unsigned char der[4000], a[384], b[384], blank[384];
  intptr_t n = (intptr_t)strlen(rsa3072_der) / 2, i; int k, per_signature;
  for (i = 0; i < n; i++) der[i] = (unsigned char)(hexv(rsa3072_der[2 * i]) << 4 | hexv(rsa3072_der[2 * i + 1]));
#define SIGN(out) rktcrypto_rsa_sign_msg(0, RKTCRYPTO_SHA256, der, n, der, 20, out)
  CHECK(SIGN(a) == 384, "signature");
  per_signature = calls;
  CHECK(per_signature > 0, "used: a PKCS#1 signature draws no random numbers: not blinded");
  for (k = 0; k < 20; k++) { CHECK(SIGN(b) == 384 && !memcmp(a, b, 384), "used: the blinding value changes the signature"); }
  for (k = 0; k < per_signature; k++) {
    calls = 0; fail_after = k; memset(b, 0, 384);
    CHECK(SIGN(b) == 0, "nonrandom: a signature without random numbers");
    CHECK(!memcmp(b, blank, 384), "nonrandom: output written");
  }
  fail_after = -1; calls = 0; zeros = 1;
  CHECK(SIGN(b) == 384 && !memcmp(a, b, 384), "retry: result");
  CHECK(calls > per_signature, "retry: 0 used as blinding value");
  zeros = 1000000;
  CHECK(SIGN(b) == 0, "retry: a generator that returns only zeros gives a signature");
  puts(fails ? "FAILURES" : "ALL PASS");
  return fails != 0;
}
