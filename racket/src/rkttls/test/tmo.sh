#!/bin/sh
# tmo.sh SECONDS cmd... (macOS has no timeout(1))
exec perl -e 'alarm shift; exec @ARGV' "$@"
