#!/bin/sh
# Test PKI for test/negative.c (certificate-path cases), generated with OpenSSL 3 into OUT.
#   rootA, rootB, rootC   self-signed roots; clients trust rootA (or rootC as a negative control)
#   intA, intB            the same intermediate (subject and key) issued by rootA and by rootB
#   intOld                the same intermediate issued by rootA, expired (2020-2021)
#   leaf                  CN/SAN localhost, issued by the intermediate key
#   chain-cross.crt       leaf, intB, intA: the first candidate issuer leads to the untrusted rootB
#   chain-expired.crt     leaf, intOld, intA: the first candidate issuer is expired
#   chain-leaf-expired.crt  leafOld (leaf re-issued for 2020-2021), intA
#   rootS                 RSA root whose self-signature is SHA-1; leafS (localhost) issued by it with SHA-256
#   leafSha1              localhost leaf issued by rootA with an ECDSA-SHA1 signature
#   chain10.crt, chain17.crt   test/certs/server.crt followed by 9 / 16 copies of test/certs/ca.crt
# usage: mkpki.sh CERTS_DIR OUT_DIR    (OPENSSL overrides the openssl binary)
set -eu
O=${OPENSSL:-/opt/homebrew/opt/openssl@3/bin/openssl}
CERTS=$(cd "$1" && pwd); OUT=$2
mkdir -p "$OUT"; cd "$OUT"
key() { "$O" genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out "$1.key"; }
printf 'basicConstraints=critical,CA:TRUE\nkeyUsage=critical,keyCertSign,cRLSign\n' > ca.ext
printf 'basicConstraints=critical,CA:FALSE\nsubjectAltName=DNS:localhost\nextendedKeyUsage=serverAuth\n' > leaf.ext
for r in rootA rootB rootC; do
  key $r
  "$O" req -x509 -new -key $r.key -subj "/CN=rkttls test $r" -days 3650 \
       -addext basicConstraints=critical,CA:TRUE -addext keyUsage=critical,keyCertSign,cRLSign -out $r.crt
done
key int; "$O" req -new -key int.key -subj "/CN=rkttls test intermediate" -out int.csr
"$O" x509 -req -in int.csr -CA rootA.crt -CAkey rootA.key -CAcreateserial -days 3650 -extfile ca.ext -out intA.crt
"$O" x509 -req -in int.csr -CA rootB.crt -CAkey rootB.key -CAcreateserial -days 3650 -extfile ca.ext -out intB.crt
"$O" x509 -req -in int.csr -CA rootA.crt -CAkey rootA.key -CAcreateserial \
     -not_before 20200101000000Z -not_after 20210101000000Z -extfile ca.ext -out intOld.crt
key leaf; "$O" req -new -key leaf.key -subj "/CN=localhost" -out leaf.csr
"$O" x509 -req -in leaf.csr -CA intA.crt -CAkey int.key -CAcreateserial -days 3650 -extfile leaf.ext -out leaf.crt
cat leaf.crt intB.crt intA.crt > chain-cross.crt
cat leaf.crt intOld.crt intA.crt > chain-expired.crt
"$O" x509 -req -in leaf.csr -CA intA.crt -CAkey int.key -CAcreateserial \
     -not_before 20200101000000Z -not_after 20210101000000Z -extfile leaf.ext -out leafOld.crt
cat leafOld.crt intA.crt > chain-leaf-expired.crt
"$O" genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out rootS.key
"$O" req -x509 -new -key rootS.key -sha1 -subj "/CN=rkttls test rootS (SHA-1 self-signature)" -days 3650 \
     -addext basicConstraints=critical,CA:TRUE -addext keyUsage=critical,keyCertSign,cRLSign -out rootS.crt
"$O" x509 -req -in leaf.csr -CA rootS.crt -CAkey rootS.key -CAcreateserial -sha256 -days 3650 -extfile leaf.ext -out leafS.crt
"$O" x509 -req -in leaf.csr -CA rootA.crt -CAkey rootA.key -CAcreateserial -sha1 -days 3650 -extfile leaf.ext -out leafSha1.crt
cp "$CERTS/server.crt" chain10.crt; i=0; while [ $i -lt 9 ]; do cat "$CERTS/ca.crt" >> chain10.crt; i=$((i + 1)); done
cp "$CERTS/server.crt" chain17.crt; i=0; while [ $i -lt 16 ]; do cat "$CERTS/ca.crt" >> chain17.crt; i=$((i + 1)); done
touch stamp
