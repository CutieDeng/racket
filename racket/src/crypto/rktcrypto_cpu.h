#ifndef __RKTCRYPTO_CPU_H__
#define __RKTCRYPTO_CPU_H__

/* Runtime CPU feature detection. The flags are resolved once (on the
   first call) from cpuid on x86 or the OS feature interface on ARM, then
   cached, so the hot paths pay no per-call dispatch cost -- they read a
   cached word and branch to the best available implementation. This is
   what makes a single binary use hardware acceleration when the CPU has
   it and fall back to the portable code when it does not, rather than
   baking the decision in at compile time. */

enum {
  RKTCRYPTO_CPU_X86_AESNI  = 1u << 0,
  RKTCRYPTO_CPU_X86_PCLMUL = 1u << 1,
  RKTCRYPTO_CPU_X86_SHA    = 1u << 2,
  RKTCRYPTO_CPU_X86_AVX2   = 1u << 3,
  RKTCRYPTO_CPU_X86_AVX512 = 1u << 4,   /* F+DQ+BW+VL with ZMM/opmask state enabled by the OS */
  RKTCRYPTO_CPU_X86_VAES   = 1u << 5,
  RKTCRYPTO_CPU_X86_VPCLMULQDQ = 1u << 6,
  RKTCRYPTO_CPU_X86_BMI2ADX = 1u << 7,   /* MULX + ADCX/ADOX */
  RKTCRYPTO_CPU_X86_IFMA   = 1u << 8,   /* AVX512_IFMA (with the AVX-512 state) */
  RKTCRYPTO_CPU_X86_BF16   = 1u << 9,   /* AVX512_BF16 (with the AVX-512 state) */
  RKTCRYPTO_CPU_X86_SSSE3  = 1u << 14,  /* pshufb and friends (the SSE tier of the kernels) */
  RKTCRYPTO_CPU_X86_SSE2   = 1u << 15,  /* always set on x86-64; a bit so the harnesses can switch the SSE2 kernels off */
  RKTCRYPTO_CPU_X86_SSE41  = 1u << 16,  /* pblendw in the SHA-NI kernel */
  RKTCRYPTO_CPU_X86_BMI1   = 1u << 17,  /* andn in the scalar Keccak kernel */
  RKTCRYPTO_CPU_ARM_AES    = 1u << 8,
  RKTCRYPTO_CPU_ARM_PMULL  = 1u << 9,
  RKTCRYPTO_CPU_ARM_SHA2   = 1u << 10,
  RKTCRYPTO_CPU_ARM_SHA512 = 1u << 11,
  RKTCRYPTO_CPU_ARM_SHA1   = 1u << 12,
  RKTCRYPTO_CPU_ARM_SHA3   = 1u << 13
};

/* Returns the cached feature bitmask (detects on first call). */
unsigned rktcrypto_cpu_features(void);

/* Test-only: force the cached bitmask to `features` (enable = 1) so a
   differential harness can run the portable and the hardware paths in
   one process; enable = 0 returns to detection on the next query. */
void rktcrypto_cpu_override_features(unsigned features, int enable);

/* Convenience predicate. */
static inline int rktcrypto_cpu_has(unsigned feature)
{
  return (rktcrypto_cpu_features() & feature) != 0;
}

#endif
