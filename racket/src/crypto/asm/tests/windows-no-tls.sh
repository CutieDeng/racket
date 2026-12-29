#!/bin/bash
# windows-no-tls.sh — no file of the library may use thread-local storage of the compiler
# on Windows. A DLL that `raco exe --embed-dlls` embeds can be loaded from memory
# (start/MemoryModule.c; every one up to v9.3, those of embedding mode 1 since v9.4), which
# gives it no TLS index, so a __thread variable there is storage of another module.
# Compiles every C file for both Windows targets with zig and looks for the reference to
# _tls_index that each such access needs.
#
#   asm/tests/windows-no-tls.sh           # skipped where zig is not installed
set -uo pipefail
cd "$(dirname "$0")/../.."               # crypto/ root
command -v zig >/dev/null || { echo "WINDOWS-NO-TLS SKIP — no zig here"; exit 0; }
tmp=$(mktemp -d); rc=0
names=$(sed -n '/define src-names/,/define objs/p' build.zuo | grep -oE '"rktcrypto_[A-Za-z0-9_]+\.c"' | tr -d '"')
echo '__thread int x; int f(void) { return x; }' > "$tmp/probe.c"
for t in x86_64-windows-gnu aarch64-windows-gnu; do
  zig cc -target $t -O2 -c "$tmp/probe.c" -o "$tmp/probe.obj" && grep -q _tls_index "$tmp/probe.obj" || { echo "$t: the check does not see a __thread variable"; rc=1; continue; }
  n=0
  for f in $names; do
    if ! zig cc -target $t -O2 -fno-sanitize=undefined -w -include rktcrypto.h -I. -c "$f" -o "$tmp/x.obj" 2>"$tmp/err"; then
      echo "$t: $f does not compile"; head -3 "$tmp/err"; rc=1; continue
    fi
    if grep -q _tls_index "$tmp/x.obj"; then echo "$t: $f uses thread-local storage"; rc=1; fi
    n=$((n+1))
  done
  echo "$t: $n files"
done
find "$tmp" -type f -delete; rmdir "$tmp"
[ $rc -eq 0 ] && echo "WINDOWS-NO-TLS OK" || echo "WINDOWS-NO-TLS FAIL"
exit $rc
