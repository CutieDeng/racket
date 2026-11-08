#!/bin/sh
# Regenerates the trust-anchor fixtures used by test-x509-api.rkt (OpenSSL 3).
# Run from this directory: OPENSSL=/path/to/openssl ./generate.sh
set -eu
O=${OPENSSL:-openssl}; T=$(mktemp -d)
# 1. self-signed, signed with sha1WithRSAEncryption (an algorithm the verifier
#    does not implement): libssl still accepts it pinned as its own anchor
$O req -x509 -newkey rsa:2048 -nodes -sha1 -keyout $T/k1.pem -out self-signed-sha1-rsa.pem -days 7300 -subj /CN=pinned-sha1
# 2. self-issued but not self-signed: subject = issuer = CN=self-issued, but
#    issued by another key, so its authorityKeyIdentifier differs from its
#    subjectKeyIdentifier
$O req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -sha256 -keyout $T/ca.key -out $T/ca.pem -days 7300 -subj /CN=self-issued
$O req -new -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -keyout $T/k2.pem -out $T/k2.csr -subj /CN=self-issued
printf 'subjectKeyIdentifier=hash\nauthorityKeyIdentifier=keyid:always\n' > $T/ext.cnf
$O x509 -req -in $T/k2.csr -CA $T/ca.pem -CAkey $T/ca.key -CAcreateserial -days 7300 -sha256 -extfile $T/ext.cnf -out self-issued-other-key.pem
rm -rf $T
