#!/bin/sh
# rktasm/x86 kernel maintenance (x86-64 kernels under asm/x86/*.asm). Every rktcrypto_<kernel>.S
# holds two variants of its kernel, each under its own preprocessor condition: the System V
# calling convention in ELF (Linux, the BSDs) and the Microsoft x64 convention in COFF (Windows).
# Both come from the one .asm source; regen and check cover the whole file, so both variants.
#   regen-x86.sh regen <kernel>    regenerate rktcrypto_<kernel>_x86.S from asm/x86/<kernel>.asm (Mac or Linux)
#   regen-x86.sh check [kernel]    regenerate to a temp file and require a byte-identical committed .S
#   regen-x86.sh gate  [kernel]    x86-64 Linux (or a Windows shell, see the gate case below): build the C harness against the committed .S,
#                                  run the differential/KAT, print the BENCH lines (fails on any mismatch).
#                                  A harness that finds the CPU without the kernel's ISA (it prints
#                                  "no <ISA>" and exits 2) gives "gate(<kernel>): SKIP", not a failure.
#                                  Known coverage gap: rows that share a harness are skipped by the
#                                  harness's strongest ISA check, so on a CPU without AVX-512 / SHA-NI /
#                                  VAES the fallback kernels chacha20_ssse3, chacha20_ssse3_4,
#                                  chacha20_avx2, sha256_avx2, gcm_aesni, gcm_aesni_sse and
#                                  keccak_scalar are not tested either.
#   regen-x86.sh gate-win64 [kernel]
#                                  x86-64 Linux only: the Microsoft x64 variant of every kernel,
#                                  generated in ELF (the convention and the container are separate
#                                  choices of the generator), run under the same harnesses. The C
#                                  code calls each kernel through a thunk (asm/tests/win64_thunk.S)
#                                  that passes the arguments the Microsoft way, fills the registers
#                                  that convention keeps (rbx rbp rdi rsi r12-r15, xmm6-xmm15) with
#                                  known values and checks them after the return; a harness passes
#                                  only with no mismatch and no register changed. Prints the number
#                                  of checked calls per kernel function. What this does not cover:
#                                  the COFF directives and unwind data (assembled and inspected with
#                                  a Windows-targeting assembler), and execution on Windows itself.
#   regen-x86.sh gensrc [--write] emitted .asm sources (GENSRC table): regenerate from their Racket
#                                  emitter and require a byte-identical committed .asm (--write: rewrite it)
#   regen-x86.sh list
# RKTASM_FLAGS: extra options for the generator (driver/x86-as.rkt), e.g. what to do with the
# allocator's suspicious records: RKTASM_FLAGS="--suspicious-default error" makes check and regen
# fail on any of them, RKTASM_FLAGS="--suspicious callee-saved-entry-read=ignore" silences one category.
# The generator runs on any host (clang cross round trip of every variant is optional: RT=1); the gate needs the
# target ISA (SHA-NI/AES-NI/...) on the running CPU, i.e. lan-11-class hardware.
set -eu
ROOT=$(cd "$(dirname "$0")/../.." && pwd)        # racket/src/crypto
RKTASM="$ROOT/../rktasm/driver/x86-as.rkt"
RACKET=${RACKET:-racket}
CC=${CC:-cc}
# kernel | .S output | harness | extra harness sources (every kernel .S of the table is linked into every gate,
# because the dispatchers in rktcrypto_x86.c reference all of them)
TABLE='
sha256|rktcrypto_sha256_x86.S|asm/tests/test_sha256_x86.c|rktcrypto_x86.c rktcrypto_cpu.c
sha256_avx2|rktcrypto_sha256_avx2.S|asm/tests/test_sha256_x86.c|rktcrypto_x86.c rktcrypto_cpu.c
aes_ctr_vaes|rktcrypto_aes_ctr_vaes.S|asm/tests/test_aes_ctr_vaes.c|rktcrypto_x86.c rktcrypto_cpu.c
ghash_vpclmul|rktcrypto_ghash_vpclmul.S|asm/tests/test_ghash_vpclmul.c|rktcrypto_x86.c rktcrypto_cpu.c
gcm_vaes|rktcrypto_gcm_vaes.S|asm/tests/test_gcm_vaes.c|rktcrypto_x86.c rktcrypto_cpu.c rktcrypto_gcm.c rktcrypto_aes_modes.c rktcrypto_ccm.c rktcrypto_ct.c
gcm_aesni|rktcrypto_gcm_aesni.S|asm/tests/test_gcm_vaes.c|rktcrypto_x86.c rktcrypto_cpu.c rktcrypto_gcm.c rktcrypto_aes_modes.c rktcrypto_ccm.c rktcrypto_ct.c
gcm_aesni_sse|rktcrypto_gcm_aesni_sse.S|asm/tests/test_gcm_vaes.c|rktcrypto_x86.c rktcrypto_cpu.c rktcrypto_gcm.c rktcrypto_aes_modes.c rktcrypto_ccm.c rktcrypto_ct.c
chacha20_avx2|rktcrypto_chacha20_avx2.S|asm/tests/test_chacha20_avx512.c|rktcrypto_chacha20.c rktcrypto_poly1305.c rktcrypto_aead.c rktcrypto_cpu.c rktcrypto_x86.c rktcrypto_gcm.c rktcrypto_aes_modes.c rktcrypto_ccm.c rktcrypto_ct.c
chacha20_ssse3|rktcrypto_chacha20_ssse3.S|asm/tests/test_chacha20_avx512.c|rktcrypto_chacha20.c rktcrypto_poly1305.c rktcrypto_aead.c rktcrypto_cpu.c rktcrypto_x86.c rktcrypto_gcm.c rktcrypto_aes_modes.c rktcrypto_ccm.c rktcrypto_ct.c
chacha20_ssse3_4|rktcrypto_chacha20_ssse3_4.S|asm/tests/test_chacha20_avx512.c|rktcrypto_chacha20.c rktcrypto_poly1305.c rktcrypto_aead.c rktcrypto_cpu.c rktcrypto_x86.c rktcrypto_gcm.c rktcrypto_aes_modes.c rktcrypto_ccm.c rktcrypto_ct.c
chacha20_avx512|rktcrypto_chacha20_avx512.S|asm/tests/test_chacha20_avx512.c|rktcrypto_chacha20.c rktcrypto_cpu.c rktcrypto_x86.c rktcrypto_aead.c rktcrypto_poly1305.c rktcrypto_gcm.c rktcrypto_aes_modes.c rktcrypto_ccm.c rktcrypto_ct.c
poly1305_x86|rktcrypto_poly1305_x86.S|asm/tests/test_poly1305_x86.c|rktcrypto_poly1305.c rktcrypto_chacha20.c rktcrypto_cpu.c rktcrypto_x86.c rktcrypto_aead.c rktcrypto_gcm.c rktcrypto_aes_modes.c rktcrypto_ccm.c rktcrypto_ct.c
chacha20poly1305_x86|rktcrypto_chacha20poly1305_x86.S|asm/tests/test_chacha20poly1305_x86.c|rktcrypto_poly1305.c rktcrypto_chacha20.c rktcrypto_cpu.c rktcrypto_x86.c rktcrypto_aead.c rktcrypto_gcm.c rktcrypto_aes_modes.c rktcrypto_ccm.c rktcrypto_ct.c
chacha20poly1305_avx2|rktcrypto_chacha20poly1305_avx2.S|asm/tests/test_chacha20poly1305_x86.c|rktcrypto_poly1305.c rktcrypto_chacha20.c rktcrypto_cpu.c rktcrypto_x86.c rktcrypto_aead.c rktcrypto_gcm.c rktcrypto_aes_modes.c rktcrypto_ccm.c rktcrypto_ct.c
chacha20poly1305_ssse3|rktcrypto_chacha20poly1305_ssse3.S|asm/tests/test_chacha20poly1305_x86.c|rktcrypto_poly1305.c rktcrypto_chacha20.c rktcrypto_cpu.c rktcrypto_x86.c rktcrypto_aead.c rktcrypto_gcm.c rktcrypto_aes_modes.c rktcrypto_ccm.c rktcrypto_ct.c
p256_mul_x86|rktcrypto_p256_mul_x86.S|asm/tests/test_p256_x86.c|rktcrypto_*.c
keccak_avx512|rktcrypto_keccak_avx512.S|asm/tests/test_keccak_x86.c|rktcrypto_cpu.c rktcrypto_x86.c
keccak_scalar|rktcrypto_keccak_scalar.S|asm/tests/test_keccak_x86.c|rktcrypto_cpu.c rktcrypto_x86.c
sha512_x86|rktcrypto_sha512_x86.S|asm/tests/test_sha512_x86.c|rktcrypto_sha512.c rktcrypto_cpu.c rktcrypto_x86.c
sha512_avx512|rktcrypto_sha512_avx512.S|asm/tests/test_sha512_x86.c|rktcrypto_sha512.c rktcrypto_cpu.c rktcrypto_x86.c
ed25519_x86|rktcrypto_x25519_x86.S|asm/tests/test_ed25519_x86.c|rktcrypto_ed25519.c rktcrypto_sha512.c rktcrypto_cpu.c rktcrypto_x86.c|asm/x86/x25519_x86.asm
x25519_x86|rktcrypto_x25519_x86.S|asm/tests/test_x25519_x86.c|rktcrypto_x25519.c rktcrypto_cpu.c rktcrypto_x86.c
poly1305_sse2|rktcrypto_poly1305_sse2.S|asm/tests/test_poly1305_x86.c|rktcrypto_poly1305.c rktcrypto_chacha20.c rktcrypto_cpu.c rktcrypto_x86.c rktcrypto_aead.c rktcrypto_gcm.c rktcrypto_aes_modes.c rktcrypto_ccm.c rktcrypto_ct.c
poly1305_avx2|rktcrypto_poly1305_avx2.S|asm/tests/test_poly1305_x86.c|rktcrypto_poly1305.c rktcrypto_chacha20.c rktcrypto_cpu.c rktcrypto_x86.c rktcrypto_aead.c rktcrypto_gcm.c rktcrypto_aes_modes.c rktcrypto_ccm.c rktcrypto_ct.c
poly1305_ifma|rktcrypto_poly1305_ifma.S|asm/tests/test_poly1305_x86.c|rktcrypto_poly1305.c rktcrypto_chacha20.c rktcrypto_cpu.c rktcrypto_x86.c rktcrypto_aead.c rktcrypto_gcm.c rktcrypto_aes_modes.c rktcrypto_ccm.c rktcrypto_ct.c
'
rows() { echo "$TABLE" | grep -v '^$' | { if [ -n "${1:-}" ]; then grep "^$1|"; else cat; fi; }; }
NL='
'
# the variants of a committed kernel file: the first by --abi/--format, the others by --also.
# Kernels whose signature names a physical register (rdx as the third argument, where System V
# passes it) get a move at the entry of their win64 variant, where that argument arrives in r8:
# the allocator records each such move as physical-argument-moved. For the win64 variants the
# record is expected - it is what lets one source serve both conventions, and gate-win64 runs
# the result - so it is printed (report) whatever RKTASM_FLAGS says for the other categories;
# the sysv variant keeps the action of RKTASM_FLAGS and the data file, and has no such record.
W64_POLICY="--suspicious-in win64:physical-argument-moved=report"
VARIANTS=${VARIANTS:---abi sysv --format elf --also win64:coff $W64_POLICY}
gen() { # $1=kernel $2=out  (a row's fifth column names the .asm when it is not asm/x86/<kernel>.asm)
  src=$(rows "$1" | head -1 | cut -d'|' -f5); [ -n "$src" ] || src="asm/x86/$1.asm"
  ( cd "$ROOT" && "$RACKET" "$RKTASM" ${RT:+--roundtrip} ${RKTASM_FLAGS:-} $VARIANTS -o "$2" "$src" )
}
cmd=${1:-}; k=${2:-}
# emitted .asm sources: kernel | emitter (run from racket/src/crypto, output path as its argument)
GENSRC="gcm_vaes|asm/gen/gcm-vaes-x86.rkt
gcm_aesni|asm/gen/gcm-aesni-x86.rkt
gcm_aesni_sse|asm/gen/gcm-aesni-x86.rkt --sse"

case "$cmd" in
  list) rows | cut -d'|' -f1 ;;
  gensrc)
    rc=0
    IFS=$NL; for row in $GENSRC; do IFS=" 	$NL"
      kk=$(echo "$row" | cut -d'|' -f1); emitter=$(echo "$row" | cut -d'|' -f2); src="asm/x86/$kk.asm"
      if [ "$k" = "--write" ]; then ( cd "$ROOT" && "$RACKET" $emitter "$src" ) && echo "gensrc($kk): wrote $src"; continue; fi
      tmp=$(mktemp "${TMPDIR:-/tmp}/rktasm-x86-gensrc.XXXXXX")
      if ( cd "$ROOT" && "$RACKET" $emitter "$tmp" ) && cmp -s "$tmp" "$ROOT/$src"; then echo "gensrc($kk): byte-identical $src"
      else echo "gensrc($kk): DIFFERS from committed $src (emitter $emitter)"; rc=1; fi
      rm -f "$tmp"
    done; exit $rc ;;
  regen)
    [ -n "$k" ] || { echo "regen needs a kernel"; exit 2; }
    row=$(rows "$k"); [ -n "$row" ] || { echo "unknown kernel $k"; exit 2; }
    out=$(echo "$row" | cut -d'|' -f2)
    gen "$k" "$ROOT/$out" && echo "regen($k): wrote $out" ;;
  check)
    rc=0
    IFS=$NL; for row in $(rows "$k"); do IFS=" 	$NL"
      kk=$(echo "$row" | cut -d'|' -f1); out=$(echo "$row" | cut -d'|' -f2)
      tmp=$(mktemp "${TMPDIR:-/tmp}/rktasm-x86-check.XXXXXX")
      if gen "$kk" "$tmp" && cmp -s "$tmp" "$ROOT/$out"; then echo "check($kk): byte-identical $out"
      else echo "check($kk): DIFFERS from committed $out"; rc=1; fi
      rm -f "$tmp"
    done; exit $rc ;;
  gate)
    # x86-64 Linux runs the ELF branch of each .S; an x86-64 Windows shell (MSYS, MinGW: Git Bash) with
    # CC="zig cc -target x86_64-windows-gnu" GATE_LIBS=-lbcrypt runs the Win64 branch
    X=
    case "$(uname -s)-$(uname -m)" in
      Linux-x86_64) ;;
      MINGW*-x86_64|MSYS*-x86_64) X=.exe ;;
      *) echo "gate: needs x86-64 Linux or an x86-64 Windows shell (got $(uname -s)-$(uname -m))"; exit 2 ;;
    esac
    rc=0
    IFS=$NL; for row in $(rows "$k"); do IFS=" 	$NL"
      kk=$(echo "$row" | cut -d'|' -f1); out=$(echo "$row" | cut -d'|' -f2)
      h=$(echo "$row" | cut -d'|' -f3); deps=$(echo "$row" | cut -d'|' -f4)
      bin=$(mktemp "${TMPDIR:-/tmp}/rktasm-x86-gate.XXXXXX")
      alls=$(rows | cut -d'|' -f2 | sort -u | tr '\n' ' ')   # two rows may share one .S
      if ( cd "$ROOT" && $CC -O2 -I. -o "$bin$X" "$h" $alls $deps ${GATE_LIBS:-} ); then
        hrc=0; "$bin$X" > "$bin.txt" 2>&1 || hrc=$?
        # exit 2 + "no <ISA>": the harnesses' CPU-feature check (test_*_x86.c), not a result
        if [ "$hrc" -eq 0 ]; then
          echo "gate($kk): PASS  $(grep -c '^BENCH' "$bin.txt") BENCH line(s)"; grep '^BENCH\|mismatches' "$bin.txt" | sed 's/^/  /'
        elif [ "$hrc" -eq 2 ] && grep -q '^no ' "$bin.txt"; then
          echo "gate($kk): SKIP  CPU: $(grep -m1 '^no ' "$bin.txt")"
        else echo "gate($kk): FAIL  exit $hrc"; sed 's/^/  /' "$bin.txt" | tail -8; rc=1; fi
      else echo "gate($kk): FAIL  build"; rc=1; fi
      rm -f "$bin" "$bin.txt" ${X:+"$bin$X"}
    done; exit $rc ;;
  gate-win64)
    case "$(uname -s)-$(uname -m)" in Linux-x86_64) ;; *) echo "gate-win64: needs x86-64 Linux (got $(uname -s)-$(uname -m))"; exit 2 ;; esac
    # W64DIR: a directory with the win64-in-ELF variant of every kernel file, named as the
    # committed ones (made where the generator runs: VARIANTS="--abi win64 --format elf" regen-x86.sh win64-elf DIR)
    [ -d "${W64DIR:-}" ] || { echo "gate-win64: set W64DIR to the directory written by regen-x86.sh win64-elf"; exit 2; }
    work=$(mktemp -d "${TMPDIR:-/tmp}/rktasm-x86-w64.XXXXXX")
    cleanup() { for f in "$work"/*; do rm -f "$f"; done; rmdir "$work"; }
    objs=""; : > "$work/thunks.S"
    echo '#include "asm/tests/win64_thunk.S"' >> "$work/thunks.S"
    for s in $(rows | cut -d'|' -f2 | sort -u); do
      o="$work/${s%.S}.o"
      $CC -c -o "$o" "$W64DIR/$s" || { echo "gate-win64: FAIL  assembling $s"; cleanup; exit 1; }
      # every function the kernel file exports gets the suffix __w64; the thunk takes its name
      for sym in $(nm -g --defined-only "$o" | awk '$2 == "T" { print $3 }'); do
        echo "$sym ${sym}__w64" >> "$work/rename.txt"; echo "WIN64_THUNK $sym" >> "$work/thunks.S"
      done
      objcopy --redefine-syms="$work/rename.txt" "$o"; objs="$objs $o"
    done
    ( cd "$ROOT" && $CC -c -I. -o "$work/thunks.o" "$work/thunks.S" && $CC -O2 -c -o "$work/report.o" asm/tests/win64_thunk_report.c ) || { echo "gate-win64: FAIL  thunks"; cleanup; exit 1; }
    rc=0
    # the thunk itself first: argument passing against the compiler's ms_abi, a callee that
    # changes kept registers is noticed, kernels with stack arguments agree with ms_abi calls
    { echo '#define WIN64_THUNK_SHARED_COUNTER'; echo '#include "asm/tests/win64_thunk.S"'; echo 'WIN64_THUNK w64_probe_args'; echo 'WIN64_THUNK w64_probe_clobber'; } > "$work/probes.S"
    bin="$work/gate-thunk"
    if ( cd "$ROOT" && $CC -c -I. -o "$work/probes.o" "$work/probes.S" &&
         $CC -O2 -I. -o "$bin" asm/tests/test_win64_thunk.c $objs "$work/thunks.o" "$work/probes.o" "$work/report.o" rktcrypto_cpu.c ) &&
       "$bin" > "$bin.txt" 2>&1 && grep -q '^WIN64 registers kept: all' "$bin.txt"; then
      echo "gate-win64(thunk): PASS"; grep -v '^WIN64 [a-z]' "$bin.txt" | grep -v '^PASS' | sed 's/^/  /'
    else echo "gate-win64(thunk): FAIL"; [ -f "$bin.txt" ] && sed 's/^/  /' "$bin.txt" | tail -12; cleanup; exit 1; fi
    IFS=$NL; for row in $(rows "$k"); do IFS=" 	$NL"
      kk=$(echo "$row" | cut -d'|' -f1)
      h=$(echo "$row" | cut -d'|' -f3); deps=$(echo "$row" | cut -d'|' -f4)
      bin="$work/gate-$kk"
      if ( cd "$ROOT" && $CC -O2 -I. -o "$bin" "$h" $objs "$work/thunks.o" "$work/report.o" $deps ); then
        hrc=0; "$bin" > "$bin.txt" 2>&1 || hrc=$?
        if [ "$hrc" -eq 0 ] && grep -q '^WIN64 registers kept: all' "$bin.txt"; then
          echo "gate-win64($kk): PASS"; grep '^WIN64\|mismatches' "$bin.txt" | sed 's/^/  /'
        elif [ "$hrc" -eq 2 ] && grep -q '^no ' "$bin.txt"; then
          echo "gate-win64($kk): SKIP  CPU: $(grep -m1 '^no ' "$bin.txt")"
        else echo "gate-win64($kk): FAIL  exit $hrc"; grep -v '^BENCH' "$bin.txt" | sed 's/^/  /' | tail -12; rc=1; fi
      else echo "gate-win64($kk): FAIL  build"; rc=1; fi
    done
    cleanup
    exit $rc ;;
  win64-elf)
    [ -n "$k" ] || { echo "win64-elf needs an output directory"; exit 2; }
    mkdir -p "$k"; rc=0
    for s in $(rows | cut -d'|' -f2 | sort -u); do
      kk=$(rows | grep "|$s|" | head -1 | cut -d'|' -f1)
      VARIANTS="--abi win64 --format elf $W64_POLICY" gen "$kk" "$k/$s" && echo "win64-elf($kk): wrote $k/$s" || rc=1
    done; exit $rc ;;
  *) echo "usage: regen-x86.sh {regen <kernel> | check [kernel] | gate [kernel] | win64-elf <dir> | gate-win64 [kernel] | gensrc [--write] | list}"; exit 2 ;;
esac
