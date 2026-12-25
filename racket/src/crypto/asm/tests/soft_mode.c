/* Linked into a test, turns every processor feature off before main: the portable paths run
   wherever the library picks a path at run time. */
#include "rktcrypto_cpu.h"
__attribute__((constructor)) static void soft_mode(void) { rktcrypto_cpu_override_features(0, 1); }
