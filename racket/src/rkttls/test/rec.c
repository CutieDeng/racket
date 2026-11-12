// rec.c -- the record-layer kernels in src/rkttls_rec_asm.S (AArch64/Apple) give the same results
// as the portable C versions in src/rkttls_rec.c, on random and edge-case inputs.
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
int      rkttls_ct_eq(const void *a, const void *b, size_t n);
long     rkttls_inner_strip(const uint8_t *inner, size_t n);
uint32_t rkttls_rec_hdr(const uint8_t *p);
int      rkttls_ct_eq_portable(const void *a, const void *b, size_t n);
long     rkttls_inner_strip_portable(const uint8_t *inner, size_t n);
uint32_t rkttls_rec_hdr_portable(const uint8_t *p);

#if defined(__aarch64__) && defined(__APPLE__)
int main(void) {
    uint8_t a[300], b[300]; long fails = 0, checks = 0;
    srand(12345);
    for (int iter = 0; iter < 200000; iter++) {
        size_t n = (size_t)(rand() % 300);
        for (size_t i = 0; i < n; i++) a[i] = (uint8_t)rand();
        memcpy(b, a, n);
        if (n && rand() % 2) b[rand() % n] ^= (uint8_t)(1 + rand() % 255);
        // trailing zero padding of random length, sometimes all zero
        size_t z = n ? (size_t)(rand() % (n + 1)) : 0; memset(a + n - z, 0, z);
        checks += 3;
        if (rkttls_ct_eq(a, b, n) != rkttls_ct_eq_portable(a, b, n)) fails++;
        if (rkttls_inner_strip(a, n) != rkttls_inner_strip_portable(a, n)) fails++;
        if (n >= 5 && rkttls_rec_hdr(a) != rkttls_rec_hdr_portable(a)) fails++;
    }
    uint8_t h[5] = { 0x17, 0x03, 0x03, 0x40, 0x11 };
    checks += 2;
    if (rkttls_rec_hdr(h) != 0x174011u || rkttls_rec_hdr_portable(h) != 0x174011u) fails++;
    if (rkttls_inner_strip(h, 0) != -1 || rkttls_ct_eq(a, b, 0) != 1) fails++;
    printf("rec: %ld checks, %ld mismatches\n", checks, fails);
    return fails != 0;
}
#else
int main(void) { printf("rec: skipped, no assembled kernels on this target (src/rkttls_rec.c is used)\n"); return 0; }
#endif
