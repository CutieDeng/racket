// rkttls_rec.c -- portable C versions of the record-layer kernels in asm/rkttls_rec.asm.
// On AArch64/Apple the assembled kernels (src/rkttls_rec_asm.S) define these symbols and this
// file compiles to nothing (unless RKTTLS_REC_C is defined); elsewhere these definitions are used. test/rec.c checks that both
// give the same results (RKTTLS_REC_PORTABLE_NAMES renames these so both can be linked together).
#include <stddef.h>
#include <stdint.h>

#if defined(RKTTLS_REC_PORTABLE_NAMES)
# define REC(name) name##_portable
#elif defined(RKTTLS_REC_C) || !(defined(__aarch64__) && defined(__APPLE__))   // RKTTLS_REC_C: C on every target
# define REC(name) name
#endif

#ifdef REC
// 1 when a[0..n) == b[0..n); time depends only on n
int REC(rkttls_ct_eq)(const void *a, const void *b, size_t n) {
    const volatile uint8_t *x = a, *y = b; uint8_t d = 0;
    for (size_t i = 0; i < n; i++) d |= x[i] ^ y[i];
    return d == 0;
}
// index of the last nonzero byte of a TLSInnerPlaintext (its content type), -1 if all zero
long REC(rkttls_inner_strip)(const uint8_t *inner, size_t n) {
    while (n > 0) { n--; if (inner[n]) return (long)n; }
    return -1;
}
// TLS record header: content type << 16 | length
uint32_t REC(rkttls_rec_hdr)(const uint8_t *p) {
    return (uint32_t)p[0] << 16 | (uint32_t)p[3] << 8 | p[4];
}
#endif
