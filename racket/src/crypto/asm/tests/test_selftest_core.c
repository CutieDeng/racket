/* Runs the known-answer self-test of librktcrypto and nothing else. It is the first
   check of a new toolchain or platform: it needs only the library's own sources.
   Build (from racket/src/crypto):
     cc -O2 -I. -o /tmp/test_selftest_core asm/tests/test_selftest_core.c \
        rktcrypto_*.c rktcrypto_*.S && /tmp/test_selftest_core
   Exit status is zero iff the self-test passes. */
#include <stdio.h>
#include "rktcrypto.h"

int main(void)
{
  int r = rktcrypto_selftest_core();
  printf("rktcrypto_selftest_core: %d (%s)\n", r, r == 1 ? "pass" : "FAIL");
  return r == 1 ? 0 : 1;
}
