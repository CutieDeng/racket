#!/bin/bash
# portable-check.sh — verify that the software paths of the AES modes / GMAC / GCM / CCM
# and the ARMv8 paths picked at run time are bit-identical to the archive. The build on Apple
# Silicon compiles only the hardware path, so neither of the two would run there. Here
# the files are compiled for plain armv8-a, where the path is picked at run time from
# rktcrypto_cpu.c, and with __APPLE__ undefined, which leaves out the assembly kernels, and
# compared with the archive once with all features turned off and once as detected. A
# program that still contains an assembly kernel would compare the archive with itself, so
# it counts as a failure.
#
#   asm/tests/portable-check.sh
#
# Needs the in-tree librktcrypto.a (run `make in-place` first) for the NEON side.

set -uo pipefail
cd "$(dirname "$0")/../.."                       # crypto/ root
LIB=${LIB:-$(ls ../build/cs/c/rktcrypto/librktcrypto.a 2>/dev/null || true)}
if [ -z "$LIB" ] || [ ! -f "$LIB" ]; then echo "librktcrypto.a not found — run 'make in-place'"; exit 2; fi
tmp=$(mktemp -d); rc=0

# Each check is two programs with the same random inputs, one with the archive alone, one
# with the files compiled for plain armv8-a in front of it.
cp asm/tests/test_aes_portable.c "$tmp/modes_vec.c"
cp asm/tests/test_aes_aead.c "$tmp/aead_vec.c"
cat > "$tmp/gmac_vec.c" <<'EOF'
#include <stdio.h>
#include <stdint.h>
void rktcrypto_aes_gmac(const unsigned char*,intptr_t,const unsigned char[12],const unsigned char*,intptr_t,unsigned char[16]);
static uint64_t st=0xabcdef1234567ULL; static unsigned r(){st=st*6364136223846793005ULL+1;return(unsigned)(st>>33);}
int main(){int ks[3]={16,24,32};for(int t=0;t<3000;t++){int kl=ks[r()%3];unsigned char k[32],iv[12],m[300],tag[16];
 for(int i=0;i<kl;i++)k[i]=r();for(int i=0;i<12;i++)iv[i]=r();int len=r()%257;for(int i=0;i<len;i++)m[i]=r();
 rktcrypto_aes_gmac(k,kl,iv,m,len,tag);for(int i=0;i<16;i++)printf("%02x",tag[i]);printf("\n");}return 0;}
EOF
diff_two() { # name | files compiled for plain armv8-a
  local name="$1" mode extra ok; shift
  cc -O2 -I. -o "$tmp/${name}_lib" "$tmp/${name}_vec.c" "$LIB" 2>/dev/null && "$tmp/${name}_lib" > "$tmp/${name}_n.txt" 2>&1 || { echo "$name archive: FAIL"; rc=1; }
  for mode in soft detected; do
    extra=; [ $mode = soft ] && extra=asm/tests/soft_mode.c
    if cc -O2 -I. -march=armv8-a -U__APPLE__ -o "$tmp/${name}_port" "$tmp/${name}_vec.c" "$@" $extra "$LIB"; then
      if nm "$tmp/${name}_port" | grep '_asm$'; then echo "$name $mode: FAIL (uses the kernel of the archive)"; rc=1; continue; fi
      "$tmp/${name}_port" > "$tmp/${name}_p.txt" 2>&1; ok=$?
      if [ $ok -eq 0 ] && [ -s "$tmp/${name}_n.txt" ] && diff -q "$tmp/${name}_n.txt" "$tmp/${name}_p.txt" >/dev/null; then echo "$name $mode: PASS ($(wc -l <"$tmp/${name}_n.txt" | tr -d ' ') vectors)"; else echo "$name $mode: FAIL"; rc=1; fi
    else echo "$name $mode: BUILD-FAIL"; rc=1; fi
  done
}
diff_two modes rktcrypto_aes_modes.c rktcrypto_aes.c
diff_two gmac rktcrypto_gcm.c rktcrypto_aes_modes.c rktcrypto_aes.c
diff_two aead rktcrypto_ccm.c rktcrypto_gcm.c rktcrypto_aes_modes.c rktcrypto_aes.c

rm -rf "$tmp"
echo "----"
[ $rc -eq 0 ] && echo "PORTABLE OK — AES modes / GMAC / GCM / CCM match in software and with run-time detection" || echo "PORTABLE FAIL"
exit $rc
