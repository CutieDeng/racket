#!/bin/sh
# Regenerates the EC key fixtures used by test-result-api.rkt (OpenSSL 3).
# Run from this directory: OPENSSL=/path/to/openssl ./generate.sh
#   <curve>-explicit-compressed.pem: SEC1 key whose [0] spells the curve out
#     (SpecifiedECDomain) with a compressed base point; [1] holds the public
#     key as OpenSSL writes it (uncompressed)
#   <curve>-named.pem: the same key with a named curve (reference scalar)
set -eu
O=${OPENSSL:-openssl}
for c in prime256v1 secp384r1 secp521r1; do
  $O ecparam -name $c -param_enc explicit -conv_form compressed -genkey -noout -out $c-explicit-compressed.pem
  $O ec -in $c-explicit-compressed.pem -param_enc named_curve -conv_form uncompressed -out $c-named.pem
done
