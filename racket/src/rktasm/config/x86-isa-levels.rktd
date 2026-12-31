;; The instruction sets a function of the x86-64 back end may use without the allocator
;; noting it (read by x86/component/spec.rkt; x86/util/regalloc.rkt notes the suspicious
;; category isa-beyond-simd-level for a form whose instruction set is not listed here).
;; The names are the isa-set names of the XED-derived table (x86/data/xed-x86.rktd).
;;
;;   (level NAME ISA-SET ...)   what the .simd level NAME adds to the level before it
;;   (extension ISA-SET ...)    sets outside the levels that the callers test for at run time
;;
;; The levels follow the microarchitecture levels of the x86-64 psABI: sse is x86-64-v2 (the
;; baseline with x87, MMX, SSE and SSE2, then SSE3, SSSE3, SSE4.1, SSE4.2, POPCNT, CMPXCHG16B,
;; LAHF), avx2 is x86-64-v3 (AVX, AVX2, BMI1, BMI2, F16C, FMA, LZCNT, MOVBE, XSAVE), avx512 is
;; x86-64-v4 (AVX512F, BW, CD, DQ; VL is the 128- and 256-bit sets of each).
;;
;; The extensions are instruction sets whose presence the caller of a kernel tests at run time
;; before it calls it. For the rktcrypto kernels that test is in racket/src/crypto/rktcrypto_cpu.c
;; (RKTCRYPTO_CPU_X86_AESNI, _PCLMUL, _SHA, _VAES, _VPCLMULQDQ, _BMI2ADX, _IFMA, _BF16); a caller
;; outside rktcrypto does its own. Adding a set here says "a caller tests for this", nothing
;; more: it does not add the test, and the back end never emits a CPUID check of its own. So add
;; a set here only together with the run-time test in whatever calls the kernel.
;;   AVX512_BF16_128/256/512 (VDPBF16PS, VCVTNE2PS2BF16, VCVTNEPS2BF16 - the whole AVX512-BF16
;;   set, CPUID.(EAX=07H,ECX=1):EAX[5]) is tested by RKTCRYPTO_CPU_X86_BF16, added on 2026-12-25
;;   for callers outside rktcrypto; rktcrypto itself has no bf16 kernel yet.
;;   AVX10.2's bf16 sets (AVX10_2_BF16_*: VADDBF16, VMULBF16, ...) are NOT this set and stay out.
;;
;; .simd chooses the vector register pool of a function; it does not declare the instruction
;; sets of its body (kernels at the default level use AVX-512 instructions on zmm0-zmm15, and
;; their callers test the CPU). So a form is accepted when its set is in any level or is an
;; extension, whatever the function's own level; the levels are kept apart here for the day a
;; function can declare what it needs. Every other set of the table (AVX10.2, APX, AMX,
;; AVX512_VBMI/VNNI/FP16/BITALG/..., GFNI, SHA512, SM3/SM4, XOP, the system instruction
;; sets, ...) is outside: the allocator notes the instruction and the diagnostic policy decides.
(level sse
   I86 I186 I386 I486 I486REAL PENTIUMREAL
   PPRO PPRO_UD0_LONG PPRO_UD0_SHORT CMOV FAT_NOP LONGMODE
   LAHF CMPXCHG16B PAUSE CLFSH RDPMC X87
   FCMOV FCOMI PENTIUMMMX FXSAVE FXSAVE64 SSE
   SSEMXCSR SSE_PREFETCH SSE2 SSE2MMX SSE3 SSE3X87
   SSSE3 SSSE3MMX SSE4 SSE42 POPCNT)
(level avx2
   AVX AVX2 AVX2GATHER BMI1 BMI2 F16C
   FMA LZCNT MOVBE XSAVE)
(level avx512
   AVX512BW_128 AVX512BW_128N AVX512BW_256 AVX512BW_512 AVX512BW_KOPD AVX512BW_KOPQ
   AVX512CD_128 AVX512CD_256 AVX512CD_512 AVX512DQ_128 AVX512DQ_128N AVX512DQ_256
   AVX512DQ_512 AVX512DQ_KOPB AVX512DQ_KOPW AVX512DQ_SCALAR AVX512F_128 AVX512F_128N
   AVX512F_256 AVX512F_512 AVX512F_KOPW AVX512F_SCALAR)
(extension
   AES PCLMULQDQ SHA ADOX_ADCX AVXAES VAES
   VPCLMULQDQ AVX512_IFMA_128 AVX512_IFMA_256 AVX512_IFMA_512 AVX512_VAES_128 AVX512_VAES_256
   AVX512_VAES_512 AVX512_VPCLMULQDQ_128 AVX512_VPCLMULQDQ_256 AVX512_VPCLMULQDQ_512
   AVX512_BF16_128 AVX512_BF16_256 AVX512_BF16_512)
