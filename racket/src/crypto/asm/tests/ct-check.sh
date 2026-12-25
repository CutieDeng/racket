#!/bin/bash
# ct-check.sh — constant-time check of the secret-key operations with valgrind's memcheck
# (test_const_time.c says how). Needs valgrind with its headers, so it runs on Linux; both
# the hardware and the software paths are checked, with the compiler and the flags given.
#
#   asm/tests/ct-check.sh                 # CC=cc, CFLAGS="-O2 -O3" (as build.zuo)
#   CT_LIB=<librktcrypto.a> asm/tests/ct-check.sh # an archive that exists; it must be built
#                                         # with -g, as the suppressions name inlined functions
set -uo pipefail
cd "$(dirname "$0")/../.."               # crypto/ root
CC=${CC:-cc}; CFLAGS=${CFLAGS:--O2 -O3}
if ! command -v valgrind >/dev/null || ! echo '#include <valgrind/memcheck.h>' | $CC -E - >/dev/null 2>&1; then
  echo "CT-CHECK SKIP — no valgrind here"; exit 0
fi
tmp=$(mktemp -d); rc=0
LIB=${CT_LIB:-}
if [ -z "$LIB" ]; then
  LIB=$tmp/librktcrypto.a
  names=$(sed -n '/define src-names/,/define objs/p' build.zuo | grep -oE '"rktcrypto_[A-Za-z0-9_]+\.[cS]"' | tr -d '"')
  export CC CFLAGS tmp
  printf '%s\n' $names | xargs -P "${JOBS:-4}" -I{} sh -c '$CC -g $CFLAGS -w -I. -c {} -o $tmp/$(echo {} | tr . _).o' || { echo "CT-CHECK FAIL — build"; exit 1; }
  ar rc "$LIB" "$tmp"/*.o
fi
build() { $CC -g -O2 -w "$@" -I. asm/tests/test_const_time.c "$LIB" -o "$tmp/t" -lm; }
# where valgrind cannot start a dynamic executable (no symbols in ld.so), use a static one
{ if valgrind -q /bin/true >/dev/null 2>&1; then build; else build -static; fi; } || { echo "CT-CHECK FAIL — build"; exit 1; }
for mode in hw soft; do
  echo "== $mode"
  timeout "${CT_LIMIT:-900}" valgrind -q --error-limit=no --suppressions=asm/tests/const-time.supp \
    --log-file="$tmp/$mode.log" "$tmp/t" $mode || { rc=1; echo "log:"; grep -A5 -E "Conditional|Use of|Syscall" "$tmp/$mode.log" | grep -E "Conditional|Use of|Syscall|at 0x|by 0x" | grep -B1 -A4 rktcrypto_ | head -${CT_LINES:-60}; }
done
find "$tmp" -type f -delete; rmdir "$tmp"
[ $rc -eq 0 ] && echo "CT-CHECK OK" || echo "CT-CHECK FAIL"
exit $rc
