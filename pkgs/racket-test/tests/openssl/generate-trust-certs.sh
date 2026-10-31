#!/bin/bash
# Certificates with OpenSSL trust settings ("TRUSTED CERTIFICATE", as
# `openssl x509 -addtrust/-addreject -trustout` writes them) for
# test-trust-settings.rkt. Made from the policy root and intermediate of
# generate-policy-certs.sh and from the test CA in cacert.pem; no new keys.
#
# With --oracle, also prints what `openssl verify` concludes for each
# variant (the expected results recorded in test-trust-settings.rkt):
# the root or the intermediate carries the trust settings, and the
# server purpose uses the chain leaf-ip <- inter-plain (presented by the
# peer, without trust settings), the client purpose leaf-clientauth.
set -euo pipefail
cd "$(dirname "$0")"
OPENSSL=${OPENSSL:-openssl}
mkdir -p policy/trust
opts() {
  case $1 in
    trustout)  echo "-trustout" ;;
    t-server)  echo "-addtrust serverAuth -trustout" ;;
    t-client)  echo "-addtrust clientAuth -trustout" ;;
    t-any)     echo "-addtrust anyExtendedKeyUsage -trustout" ;;
    r-server)  echo "-addreject serverAuth -trustout" ;;
    r-client)  echo "-addreject clientAuth -trustout" ;;
    r-any)     echo "-addreject anyExtendedKeyUsage -trustout" ;;
    tr-server) echo "-addtrust serverAuth -addreject serverAuth -trustout" ;;
    alias)     echo "-setalias x -trustout" ;;
  esac
}
VARIANTS="trustout t-server t-client t-any r-server r-client r-any tr-server alias"
for v in $VARIANTS; do
  $OPENSSL x509 -in policy/root.crt $(opts $v) -out policy/trust/root-$v.pem
  $OPENSSL x509 -in policy/inter-plain.crt $(opts $v) -out policy/trust/inter-$v.pem
done
$OPENSSL x509 -in cacert.pem -addreject serverAuth -trustout -out policy/trust/cacert-r-server.pem

if [ "${1:-}" = --oracle ]; then
  tmp=$(mktemp -d)
  trap 'rm -rf "$tmp"' EXIT
  for t in root inter; do
    for v in $VARIANTS; do
      if [ $t = root ]; then cp policy/trust/root-$v.pem "$tmp/bundle.pem"
      else cat policy/root.crt policy/trust/inter-$v.pem > "$tmp/bundle.pem"; fi
      for p in server client; do
        if [ $p = server ]; then
          args="-untrusted policy/inter-plain.crt -purpose sslserver policy/leaf-ip.crt"
        else
          [ $t = inter ] && continue
          args="-purpose sslclient policy/leaf-clientauth.crt"
        fi
        if $OPENSSL verify -CAfile "$tmp/bundle.pem" $args >/dev/null 2>&1; then r=ok; else r=rejected; fi
        echo "[\"$t\" \"$v\" $p $r]"
      done
    done
  done
fi
