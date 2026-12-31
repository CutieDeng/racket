#!/bin/sh
# Regenerate the two committed XED-derived tables of this directory from the pinned Intel XED
# release. This is the one recorded command behind xed-x86.rktd and xed-decode.rktd.
#
#   sh x86/data/prepare-xed.sh fetch     clone/update the cache to the pinned commit, check the sha256
#   sh x86/data/prepare-xed.sh regen     fetch, then rewrite both committed tables
#   sh x86/data/prepare-xed.sh check     fetch, regenerate to a temp file and require the committed
#                                        tables to be byte-identical (exit 1 if not)
#   sh x86/data/prepare-xed.sh pin       print the pin and the digest of the cached checkout
#
# The pin (upstream URL, release tag, commit, sha256 of the manifest) is the data file
# xed-pin.rktd next to this script; see its comments for what the digest covers and for how to
# move the pin. Every entry of the pin can be overridden by the environment variable the pin
# names for it, and these control the rest:
#
#   XED_DIR     a checkout to use instead of the cache (not touched: no clone, no checkout; its
#               sha256 is still verified unless XED_DIGEST="")
#   XED_CACHE   where `fetch` keeps its clone (default: <this directory>/cache/xed, gitignored)
#   XED_OUT     the directory `regen` writes the two tables into and `check` compares against
#               (default: this directory, i.e. the committed tables)
#   RACKET      the racket to run the generators with (default: racket)
#   SHA256      the sha256 program (default: the first of sha256sum, shasum -a 256)
#
# The release name and commit the generators write into the tables' attribution header come from
# the pin, not from the checkout, and only once the sha256 of the datafiles matched it: the
# datafiles are then exactly the pinned release whatever that checkout says about itself (a
# release tarball has no .git, a git worktree has no .git directory, and VERSION is not covered
# by the digest). Without that the tables would differ byte for byte between two checkouts of
# the same verified data. With XED_DIGEST="" nothing is verified, so the checkout's own identity
# is used and the header can then differ from the committed one.
#
# Why a manifest digest and not an archive: GitHub's generated tarballs are not byte-stable, so
# the commit plus a digest of the file contents is what can be checked offline. The clone is a
# blobless one (--filter=blob:none): the datafiles are fetched, the history is not.
set -eu

HERE=$(cd "$(dirname "$0")" && pwd)                 # racket/src/rktasm/x86/data
RKTASM=$(cd "$HERE/../.." && pwd)                   # racket/src/rktasm
PIN="$HERE/xed-pin.rktd"
[ -f "$PIN" ] || { echo "prepare-xed: $PIN is missing" >&2; exit 2; }

# (key "value" ENV_VAR) -> value, with the environment variable winning when it is set
pin() { sed -n "s/^($1[[:space:]]*\"\\([^\"]*\\)\".*/\\1/p" "$PIN" | head -1; }
XED_URL=${XED_URL:-$(pin url)}
XED_TAG=${XED_TAG:-$(pin tag)}
XED_COMMIT=${XED_COMMIT:-$(pin commit)}
XED_DIGEST=${XED_DIGEST-$(pin digest)}              # may be set to "" to skip the check
XED_CACHE=${XED_CACHE:-$HERE/cache/xed}
XED_OUT=${XED_OUT:-$HERE}
RACKET=${RACKET:-racket}
ID_FLAGS=""                                         # --version/--commit for the generators, set by fetch

if [ -z "${SHA256:-}" ]; then
  if command -v sha256sum >/dev/null 2>&1; then SHA256="sha256sum"
  elif command -v shasum >/dev/null 2>&1; then SHA256="shasum -a 256"
  else echo "prepare-xed: no sha256sum and no shasum on this machine (set SHA256)" >&2; exit 2; fi
fi

# the manifest the pin's digest is of: the files the two generators read, paths relative to the
# checkout root, in C order (xed-pin.rktd documents this command)
digest_of() (
  cd "$1"
  LC_ALL=C; export LC_ALL
  { find datafiles -type f -print0 | sort -z | xargs -0 $SHA256
    $SHA256 xed_mbuild.py pysrc/xed_chips_to_layers.py
  } | $SHA256 | cut -d' ' -f1
)

fetch() {
  if [ -n "${XED_DIR:-}" ]; then
    [ -d "$XED_DIR/datafiles" ] || { echo "prepare-xed: XED_DIR=$XED_DIR has no datafiles/" >&2; exit 2; }
    CHECKOUT=$XED_DIR
    echo "prepare-xed: using XED_DIR=$CHECKOUT (not fetching)"
  else
    CHECKOUT=$XED_CACHE
    if [ ! -d "$CHECKOUT/.git" ]; then
      mkdir -p "$(dirname "$CHECKOUT")"
      echo "prepare-xed: cloning $XED_URL into $CHECKOUT (blobless)"
      git -c advice.detachedHead=false clone --filter=blob:none --no-checkout "$XED_URL" "$CHECKOUT"
    else
      # the cache is already there: it was cloned from whatever XED_URL was then, so point it at
      # the one in force now, or a fetch would silently go to the old remote
      have=$(git -C "$CHECKOUT" remote get-url origin 2>/dev/null || echo "")
      if [ "$have" != "$XED_URL" ]; then
        echo "prepare-xed: pointing $CHECKOUT at $XED_URL (was ${have:-no origin})"
        if [ -n "$have" ]; then git -C "$CHECKOUT" remote set-url origin "$XED_URL"
        else git -C "$CHECKOUT" remote add origin "$XED_URL"; fi
      fi
    fi
    if ! git -C "$CHECKOUT" cat-file -e "$XED_COMMIT^{commit}" 2>/dev/null; then
      echo "prepare-xed: fetching $XED_COMMIT"
      git -C "$CHECKOUT" fetch --filter=blob:none origin "$XED_COMMIT" || git -C "$CHECKOUT" fetch --filter=blob:none origin
    fi
    git -c advice.detachedHead=false -C "$CHECKOUT" checkout --detach "$XED_COMMIT" >/dev/null
    echo "prepare-xed: $CHECKOUT at $XED_TAG ($XED_COMMIT)"
  fi
  if [ -n "$XED_DIGEST" ]; then
    got=$(digest_of "$CHECKOUT")
    if [ "$got" != "$XED_DIGEST" ]; then
      echo "prepare-xed: sha256 mismatch of the XED datafiles" >&2
      echo "  expected $XED_DIGEST" >&2
      echo "  got      $got" >&2
      exit 1
    fi
    echo "prepare-xed: sha256 of the datafiles verified ($got)"
    # the datafiles are the pinned release, so that is the identity the tables carry (see the
    # note at the top); without the check the checkout has to speak for itself
    ID_FLAGS="--version $XED_TAG --commit $XED_COMMIT"
  else
    echo "prepare-xed: sha256 not checked (XED_DIGEST is empty); the checkout's digest is $(digest_of "$CHECKOUT")"
    echo "prepare-xed: the tables will carry the checkout's own version and commit"
  fi
}

# $ID_FLAGS is two flags and their values, none of which can contain a space: unquoted on purpose
# shellcheck disable=SC2086
gen() { # $1 = directory the two tables are written into
  ( cd "$RKTASM" && "$RACKET" driver/x86-xed-convert.rkt $ID_FLAGS "$CHECKOUT" "$1/xed-x86.rktd" >/dev/null )
  ( cd "$RKTASM" && "$RACKET" driver/x86-xed-decode-gen.rkt $ID_FLAGS "$CHECKOUT" "$1/xed-decode.rktd" >/dev/null )
}

case "${1:-}" in
  fetch) fetch ;;
  pin)
    echo "url    $XED_URL"
    echo "tag    $XED_TAG"
    echo "commit $XED_COMMIT"
    echo "digest $XED_DIGEST"
    [ -d "${XED_DIR:-$XED_CACHE}/datafiles" ] && echo "cached $(digest_of "${XED_DIR:-$XED_CACHE}")" || true ;;
  regen)
    fetch
    mkdir -p "$XED_OUT"
    gen "$XED_OUT"
    for f in xed-x86.rktd xed-decode.rktd; do echo "prepare-xed: wrote $XED_OUT/$f ($(( $(wc -c < "$XED_OUT/$f") / 1024 )) KB)"; done ;;
  check)
    fetch
    # the tables as the tree spells them when they are the committed ones
    if [ "$XED_OUT" = "$HERE" ]; then label="x86/data"; else label="$XED_OUT"; fi
    tmp=$(mktemp -d "${TMPDIR:-/tmp}/rktasm-xed.XXXXXX")
    gen "$tmp"
    rc=0
    for f in xed-x86.rktd xed-decode.rktd; do
      if cmp -s "$tmp/$f" "$XED_OUT/$f"; then echo "check($label/$f): byte-identical"
      else
        echo "check($label/$f): DIFFERS from the committed table ($(cmp "$tmp/$f" "$XED_OUT/$f" 2>&1 | head -1))"
        rc=1
      fi
    done
    # section 4(c): the copyright years the generator read out of the datafiles have to be the
    # ones the committed licence copy carries, or the notice next to the tables is incomplete
    years=$(sed -n 's/^;;   Copyright (c) \(.*\) Intel Corporation$/\1/p' "$tmp/xed-x86.rktd" | head -1)
    if [ -n "$years" ] && grep -q "Copyright (c) $years Intel Corporation" "$HERE/LICENSE.xed-apache-2.0"; then
      echo "check(x86/data/LICENSE.xed-apache-2.0): copyright years $years"
    else
      echo "check(x86/data/LICENSE.xed-apache-2.0): does not carry the datafiles' copyright years ($years)" >&2
      rc=1
    fi
    rm -f "$tmp/xed-x86.rktd" "$tmp/xed-decode.rktd"
    rmdir "$tmp"
    exit $rc ;;
  *) echo "usage: prepare-xed.sh {fetch | regen | check | pin}"; exit 2 ;;
esac
