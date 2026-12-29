#ifndef __RKTCRYPTO_ARM_H__
#define __RKTCRYPTO_ARM_H__

/* The ARMv8 AES and PMULL instructions in C (arm_neon.h).

   RKTCRYPTO_ARM_AES         code with these instructions can be compiled
   RKTCRYPTO_ARM_AES_ALWAYS  and every processor of the target has them, so that no
                             other path is compiled (Apple)

   A compiler for generic aarch64 (Linux, Windows) must not emit them on its own, but
   takes them in functions that are marked for it: the functions between
   RKTCRYPTO_ARM_AES_BEGIN and RKTCRYPTO_ARM_AES_END. Such a function may run only when
   rktcrypto_cpu_has(RKTCRYPTO_CPU_ARM_AES) (and ARM_PMULL, for the products of GCM). */

#include "rktcrypto_cpu.h"

#if defined(__ARM_FEATURE_AES) || defined(__ARM_FEATURE_CRYPTO)
# define RKTCRYPTO_ARM_AES
# define RKTCRYPTO_ARM_AES_ALWAYS
# define RKTCRYPTO_ARM_AES_BEGIN
# define RKTCRYPTO_ARM_AES_END
# include <arm_neon.h>
#elif defined(__aarch64__) && defined(__clang__)
/* before version 16 arm_neon.h declares the intrinsics only when the whole file is
   compiled for the instructions */
# if __clang_major__ >= 16
#  define RKTCRYPTO_ARM_AES
#  define RKTCRYPTO_ARM_AES_BEGIN _Pragma("clang attribute push(__attribute__((target(\"aes\"))), apply_to = function)")
#  define RKTCRYPTO_ARM_AES_END _Pragma("clang attribute pop")
#  include <arm_neon.h>
# endif
#elif defined(__aarch64__) && defined(__GNUC__)
# define RKTCRYPTO_ARM_AES
# define RKTCRYPTO_ARM_AES_BEGIN _Pragma("GCC push_options") _Pragma("GCC target (\"+crypto\")")
# define RKTCRYPTO_ARM_AES_END _Pragma("GCC pop_options")
# include <arm_neon.h>
#endif

#endif
