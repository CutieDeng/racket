#!/bin/sh
# rktasm wrapper: GNU-input .asm -> Apple/Mach-O .s
# usage: rktasm.sh in.asm out.s [extra rktasm flags]
# NOTE: rktasm resolves config/abi.rktd relative to cwd, so we cd into it.
set -eu
RKTASM="${RKTASM:-/Users/cutiedeng/Y2026/M11/D02/racket-rgc-new/racket/src/rktasm}"
abs() { case "$1" in /*) printf '%s\n' "$1";; *) printf '%s/%s\n' "$PWD" "$1";; esac; }
in="$(abs "$1")"; out="$(abs "$2")"; shift 2
cd "$RKTASM"
exec racket cli/as.rkt --gnu-input --apple --allow-sp-writes "$@" -o "$out" "$in"
