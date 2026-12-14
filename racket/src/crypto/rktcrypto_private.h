#ifndef __RKTCRYPTO_PRIVATE_H__
#define __RKTCRYPTO_PRIVATE_H__

#include "rktcrypto.h"

#if defined(_WIN32) || defined(_WIN64)
# define RKTCRYPTO_OS_WINDOWS 1
#elif defined(__APPLE__)
# define RKTCRYPTO_OS_MACOS 1
#elif defined(__linux__)
# define RKTCRYPTO_OS_LINUX 1
#elif defined(__FreeBSD__) || defined(__OpenBSD__) || defined(__NetBSD__) || defined(__DragonFly__)
# define RKTCRYPTO_OS_BSD 1
#endif

/* The rktasm/x86 kernels (the .S files generated from asm/x86/, see asm/x86/regen-x86.sh):
   each file holds the System V variant in ELF and the Microsoft x64 variant in COFF, so the
   kernels exist where the compiler is a GNU-style one for x86-64 (__x86_64__; MSVC's own
   compiler does not define it and cannot assemble a .S) and the object format is one of
   the two. Everything that selects a kernel tests this one macro. */
#if defined(__x86_64__) && (defined(__ELF__) || defined(_WIN32))
# define RKTCRYPTO_X86_KERNELS 1
#endif

/* One-time setup of a static table. Any function of the library may run in several
   threads at once, and the first uses of a table can coincide: `rktcrypto_once` runs
   `fn` in exactly one of them and returns in the others after it has finished. A
   waiting thread spins; the setups take well under a second. State: 0 not started,
   1 running, 2 done. */
#if defined(_MSC_VER) && !defined(__clang__)
# include <intrin.h>
typedef volatile long rktcrypto_once_t;
static __inline void rktcrypto_once(rktcrypto_once_t *st, void (*fn)(void))
{
  for (;;) {
    long was = _InterlockedCompareExchange(st, 1, 0);
    if (was == 2) return;
    if (was == 0) { fn(); _InterlockedExchange(st, 2); return; }
    _mm_pause();
  }
}
#else
typedef int rktcrypto_once_t;
static inline void rktcrypto_once(rktcrypto_once_t *st, void (*fn)(void))
{
  if (__atomic_load_n(st, __ATOMIC_ACQUIRE) == 2) return;
  for (;;) {
    int was = 0;
    if (__atomic_compare_exchange_n(st, &was, 1, 0, __ATOMIC_ACQUIRE, __ATOMIC_ACQUIRE)) {
      fn();
      __atomic_store_n(st, 2, __ATOMIC_RELEASE);
      return;
    }
    if (was == 2) return;
  }
}
#endif

#endif
