/* Prints what the win64 thunks (win64_thunk.S) recorded, when the program ends: per kernel
   function the number of calls made through its thunk, and the registers of the Microsoft x64
   callee-saved set that came back changed. The line "WIN64 registers kept: all" is what
   regen-x86.sh gate-win64 requires; any violation turns the exit status into 3. */
#include <stdint.h>
#include <stdio.h>
#include <unistd.h>

struct win64_thunk_record { const char *name; uint64_t calls; uint64_t changed; };
extern struct win64_thunk_record __start_win64_thunk_records[], __stop_win64_thunk_records[];
extern uint64_t win64_thunk_violations;

static const char *const reg_names[18] = {
  "rbx", "rbp", "rdi", "rsi", "r12", "r13", "r14", "r15",
  "xmm6", "xmm7", "xmm8", "xmm9", "xmm10", "xmm11", "xmm12", "xmm13", "xmm14", "xmm15" };

__attribute__((destructor)) static void win64_thunk_report(void)
{
  struct win64_thunk_record *r;
  uint64_t total = 0;
  for (r = __start_win64_thunk_records; r < __stop_win64_thunk_records; r++) {
    if (!r->calls) continue;
    total += r->calls;
    printf("WIN64 %s: %llu checked calls", r->name, (unsigned long long)r->calls);
    if (r->changed) {
      int i;
      printf(", CHANGED:");
      for (i = 0; i < 18; i++) if (r->changed >> i & 1) printf(" %s", reg_names[i]);
    }
    printf("\n");
  }
  if (win64_thunk_violations)
    printf("WIN64 registers kept: NO, %llu of %llu calls changed a callee-saved register\n",
           (unsigned long long)win64_thunk_violations, (unsigned long long)total);
  else
    printf("WIN64 registers kept: all (%llu calls)\n", (unsigned long long)total);
  fflush(stdout);
  if (win64_thunk_violations) _exit(3);
}
