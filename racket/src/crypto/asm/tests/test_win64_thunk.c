/* Checks the means regen-x86.sh gate-win64 tests with, before it is used on the kernels:
     1. the thunk (win64_thunk.S) passes six arguments the way the compiler's own Microsoft x64
        callee reads them (w64_probe_args__w64 is C with __attribute__((ms_abi)));
     2. the thunk notices a callee that changes registers the convention keeps
        (w64_probe_clobber__w64 changes rsi and xmm9 and nothing else);
     3. kernels with arguments on the stack give the same output called through the thunk and
        called by the compiler through an ms_abi prototype (five arguments:
        rktcrypto_poly1305_blocks_x86; six: rktcrypto_aes_ctr_vaes and
        rktcrypto_chacha20poly1305_units_ssse3), each where the CPU has the kernel's ISA.
   x86-64 Linux; linked with the win64-in-ELF kernels (functions renamed NAME__w64), their
   thunks, and the two probe thunks made by the gate. */
#include <stdio.h>
#include <string.h>
#include <stdint.h>
#include "rktcrypto_cpu.h"
#include "rktcrypto_x86.h"

struct win64_thunk_record { const char *name; uint64_t calls; uint64_t changed; };
extern struct win64_thunk_record __start_win64_thunk_records[], __stop_win64_thunk_records[];
extern uint64_t win64_thunk_violations;

#define MS __attribute__((ms_abi))

/* 1 */
MS uint64_t w64_probe_args__w64(uint64_t a, uint64_t b, uint64_t c, uint64_t d, uint64_t e, uint64_t f);
MS __attribute__((noinline)) uint64_t w64_probe_args__w64(uint64_t a, uint64_t b, uint64_t c, uint64_t d, uint64_t e, uint64_t f)
{
  return a + 3 * b + 5 * c + 7 * d + 11 * e + 13 * f;
}
uint64_t w64_probe_args(uint64_t a, uint64_t b, uint64_t c, uint64_t d, uint64_t e, uint64_t f);   /* the thunk */

/* 2 */
__asm__(".text\n"
        ".globl w64_probe_clobber__w64\n"
        ".type w64_probe_clobber__w64, @function\n"
        "w64_probe_clobber__w64:\n"
        "  xorl %esi, %esi\n"
        "  pxor %xmm9, %xmm9\n"
        "  ret\n"
        ".size w64_probe_clobber__w64, .-w64_probe_clobber__w64\n");
void w64_probe_clobber(void);   /* the thunk */

/* 3 */
MS void rktcrypto_poly1305_blocks_x86__w64(uint64_t h[3], const uint64_t r[3], const unsigned char *m, intptr_t nblk, uint64_t hibit);
MS void rktcrypto_aes_ctr_vaes__w64(const unsigned char *rk, int nr_inc32, unsigned char ctr[16],
                                    const unsigned char *in, unsigned char *out, intptr_t len);
MS void rktcrypto_chacha20poly1305_units_ssse3__w64(uint32_t state[16], const unsigned char *in, unsigned char *out,
                                                    intptr_t units, const unsigned char *mac, uint64_t hr[6]);

static uint64_t st = 0x6a09e667f3bcc908ULL;
static uint64_t rnd64(void) { st = st * 6364136223846793005ULL + 1442695040888963407ULL; return st ^ (st >> 29); }
static void fill(void *p, size_t n) { unsigned char *b = p; size_t i; for (i = 0; i < n; i++) b[i] = (unsigned char)(rnd64() >> 24); }

static struct win64_thunk_record *record(const char *name)
{
  struct win64_thunk_record *r;
  for (r = __start_win64_thunk_records; r < __stop_win64_thunk_records; r++) if (!strcmp(r->name, name)) return r;
  return 0;
}

int main(void)
{
  long bad = 0, tot = 0; int t;
  for (t = 0; t < 1000; t++) {
    uint64_t a = rnd64(), b = rnd64(), c = rnd64(), d = rnd64(), e = rnd64(), f = rnd64();
    tot++; if (w64_probe_args(a, b, c, d, e, f) != a + 3 * b + 5 * c + 7 * d + 11 * e + 13 * f) { bad++; if (bad <= 5) printf("ARGUMENT MISMATCH t=%d\n", t); }
  }
  tot++; if (win64_thunk_violations != 0) { bad++; printf("a violation before the clobbering probe\n"); }
  w64_probe_clobber();
  { struct win64_thunk_record *r = record("w64_probe_clobber");
    const uint64_t want = (1u << 3) | (1u << 11);   /* rsi, xmm9 (W64_RSI, W64_XMM6 + 3) */
    tot++;
    if (win64_thunk_violations != 1 || !r || r->calls != 1 || r->changed != want) {
      bad++; printf("CLOBBER NOT REPORTED AS EXPECTED: violations %llu, mask %llx (want 1, %llx)\n",
                    (unsigned long long)win64_thunk_violations, r ? (unsigned long long)r->changed : 0ull, (unsigned long long)want);
    } else printf("clobbering probe: reported rsi and xmm9, as it should be\n");
    /* the expected violation is not a failure of this program */
    win64_thunk_violations = 0; if (r) r->changed = 0; }

  if (rktcrypto_cpu_has(RKTCRYPTO_CPU_X86_BMI2ADX)) {
    for (t = 0; t < 500; t++) {
      uint64_t h1[3], h2[3], r[3]; unsigned char m[16 * 9]; intptr_t n = (intptr_t)(rnd64() % 9); uint64_t hibit = rnd64() & 1;
      fill(h1, sizeof h1); h1[2] &= 7; memcpy(h2, h1, sizeof h1);
      fill(r, sizeof r); r[0] &= 0x0ffffffc0fffffffULL; r[1] &= 0x0ffffffc0ffffffcULL; r[2] = r[1] + (r[1] >> 2);
      fill(m, sizeof m);
      rktcrypto_poly1305_blocks_x86(h1, r, m, n, hibit);
      rktcrypto_poly1305_blocks_x86__w64(h2, r, m, n, hibit);
      tot++; if (memcmp(h1, h2, sizeof h1)) { bad++; if (bad <= 5) printf("poly1305_blocks_x86: thunk and ms_abi call differ, t=%d\n", t); }
    }
    printf("rktcrypto_poly1305_blocks_x86 (5 arguments): thunk against ms_abi call, 500 cases\n");
  } else printf("skipped rktcrypto_poly1305_blocks_x86: no BMI2/ADX\n");
  if (rktcrypto_cpu_has(RKTCRYPTO_CPU_X86_VAES) && rktcrypto_cpu_has(RKTCRYPTO_CPU_X86_AVX512)) {
    for (t = 0; t < 500; t++) {
      unsigned char rk[240], c1[16], c2[16], in[64 * 6], o1[64 * 6], o2[64 * 6];
      intptr_t len = 64 * (intptr_t)(1 + rnd64() % 6); int nr = 10 + 2 * (int)(rnd64() % 3), flags = nr | ((rnd64() & 1) ? 0x100 : 0);
      fill(rk, sizeof rk); fill(c1, 16); memcpy(c2, c1, 16); fill(in, sizeof in);
      memset(o1, 0, sizeof o1); memset(o2, 0, sizeof o2);
      rktcrypto_aes_ctr_vaes(rk, flags, c1, in, o1, len);
      rktcrypto_aes_ctr_vaes__w64(rk, flags, c2, in, o2, len);
      tot++; if (memcmp(o1, o2, sizeof o1) || memcmp(c1, c2, 16)) { bad++; if (bad <= 5) printf("aes_ctr_vaes: thunk and ms_abi call differ, t=%d\n", t); }
    }
    printf("rktcrypto_aes_ctr_vaes (6 arguments): thunk against ms_abi call, 500 cases\n");
  } else printf("skipped rktcrypto_aes_ctr_vaes: no VAES/AVX-512\n");
  if (rktcrypto_cpu_has(RKTCRYPTO_CPU_X86_BMI2ADX) && rktcrypto_cpu_has(RKTCRYPTO_CPU_X86_SSSE3)) {
    for (t = 0; t < 300; t++) {
      uint32_t s1[16], s2[16]; uint64_t hr1[6], hr2[6]; unsigned char in[512 * 3], mac[512 * 3], o1[512 * 3], o2[512 * 3];
      intptr_t units = (intptr_t)(1 + rnd64() % 3);
      fill(s1, sizeof s1); memcpy(s2, s1, sizeof s1);
      fill(hr1, sizeof hr1); hr1[2] &= 7;
      hr1[3] &= 0x0ffffffc0fffffffULL; hr1[4] &= 0x0ffffffc0ffffffcULL; hr1[5] = hr1[4] + (hr1[4] >> 2);
      memcpy(hr2, hr1, sizeof hr1);
      fill(in, sizeof in); fill(mac, sizeof mac);
      memset(o1, 0, sizeof o1); memset(o2, 0, sizeof o2);
      rktcrypto_chacha20poly1305_units_ssse3(s1, in, o1, units, mac, hr1);
      rktcrypto_chacha20poly1305_units_ssse3__w64(s2, in, o2, units, mac, hr2);
      tot++; if (memcmp(o1, o2, sizeof o1) || memcmp(s1, s2, sizeof s1) || memcmp(hr1, hr2, sizeof hr1)) { bad++; if (bad <= 5) printf("chacha20poly1305_units_ssse3: thunk and ms_abi call differ, t=%d\n", t); }
    }
    printf("rktcrypto_chacha20poly1305_units_ssse3 (6 arguments): thunk against ms_abi call, 300 cases\n");
  } else printf("skipped rktcrypto_chacha20poly1305_units_ssse3: no BMI2/ADX\n");
  printf("%ld/%ld mismatches\n%s\n", bad, tot, bad ? "FAIL" : "PASS");
  return bad ? 1 : 0;
}
