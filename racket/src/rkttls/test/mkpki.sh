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
#   chain-*.crt (R6)      one chain per RFC 5280 check: leaf EKU/keyUsage/critical extension, CA keyUsage,
#                         pathLen 0 and 1, name constraints permit/exclude, CA EKU, 1024-bit RSA leaf
#   chain10.crt, chain17.crt   test/certs/server.crt followed by 9 / 16 copies of test/certs/ca.crt
#   trust anchors (X1-X3): pinL a self-signed non-CA certificate and leafByPin issued with its key; rootKu a root
#                         without keyCertSign; rootOld an expired root (2020-2021) above a valid intermediate;
#                         rootV1 a self-issued X.509 v1 root; leafIp4 / leafIp6 leaves with only an iPAddress SAN;
#                         chain-ku-root.crt leafByKu, rootKu and chain-root.crt leaf, intA, rootA: the server sends the anchor
#   rootNc8, leafRawSan  (racket-ports.rkt R1) a root permitting only DNS:localhost, and a leaf whose SAN also
#                         holds a dNSName with the bytes ff fe 61 (not UTF-8): the error message carries them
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
# ---- RFC 5280 policy cases (INTERFACE-REQUIREMENTS R6): each issuing CA has its own key and name
cp int.key intA.key
mkca() {    # mkca NAME ISSUER EXTENSIONS: intermediate NAME, its own key, issued by ISSUER
  key $1; "$O" req -new -key $1.key -subj "/CN=rkttls test $1" -out $1.csr
  printf "$3" > $1.ext
  "$O" x509 -req -in $1.csr -CA $2.crt -CAkey $2.key -CAcreateserial -days 3650 -extfile $1.ext -out $1.crt
}
mkleaf() {  # mkleaf NAME ISSUER EXTENSIONS [KEY]: a localhost leaf issued by ISSUER
  "$O" req -new -key ${4:-leaf}.key -subj "/CN=localhost" -out $1.csr
  printf "$3" > $1.ext
  "$O" x509 -req -in $1.csr -CA $2.crt -CAkey $2.key -CAcreateserial -days 3650 -extfile $1.ext -out $1.crt
}
CA='basicConstraints=critical,CA:TRUE\nkeyUsage=critical,keyCertSign,cRLSign\n'
LEAF='basicConstraints=critical,CA:FALSE\nsubjectAltName=DNS:localhost\nextendedKeyUsage=serverAuth\n'
mkleaf leafEkuClient intA 'basicConstraints=critical,CA:FALSE\nsubjectAltName=DNS:localhost\nextendedKeyUsage=clientAuth\n'
mkleaf leafKuKe intA "${LEAF}keyUsage=critical,keyEncipherment\n"
mkleaf leafCrit intA "${LEAF}1.3.6.1.4.1.55555.1=critical,ASN1:NULL\n"
mkca intNoKcs rootA 'basicConstraints=critical,CA:TRUE\nkeyUsage=critical,digitalSignature\n'
mkleaf leafNoKcs intNoKcs "$LEAF"
mkca intPl0 rootA 'basicConstraints=critical,CA:TRUE,pathlen:0\nkeyUsage=critical,keyCertSign,cRLSign\n'
mkca intPl0c intPl0 "$CA"
mkleaf leafPl0 intPl0c "$LEAF"
mkca intPl1 rootA 'basicConstraints=critical,CA:TRUE,pathlen:1\nkeyUsage=critical,keyCertSign,cRLSign\n'
mkca intPl1c intPl1 "$CA"
mkleaf leafPl1 intPl1c "$LEAF"
mkca intNc rootA "${CA}nameConstraints=critical,permitted;DNS:example.com\n"
mkleaf leafNc intNc "$LEAF"
mkca intNcOk rootA "${CA}nameConstraints=critical,permitted;DNS:localhost\n"
mkleaf leafNcOk intNcOk "$LEAF"
mkca intNcX rootA "${CA}nameConstraints=critical,excluded;DNS:localhost\n"
mkleaf leafNcX intNcX "$LEAF"
mkca intEkuC rootA "${CA}extendedKeyUsage=clientAuth\n"
mkleaf leafEkuC intEkuC "$LEAF"
"$O" genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:1024 -out rsa1024.key
mkleaf leafRsa1024 intA "$LEAF" rsa1024
cat leafEkuClient.crt intA.crt > chain-eku-client.crt
cat leafKuKe.crt intA.crt > chain-ku-ke.crt
cat leafCrit.crt intA.crt > chain-crit.crt
cat leafNoKcs.crt intNoKcs.crt > chain-nokcs.crt
cat leafPl0.crt intPl0c.crt intPl0.crt > chain-pl0.crt
cat leafPl1.crt intPl1c.crt intPl1.crt > chain-pl1.crt
cat leafNc.crt intNc.crt > chain-nc.crt
cat leafNcOk.crt intNcOk.crt > chain-nc-ok.crt
cat leafNcX.crt intNcX.crt > chain-nc-x.crt
cat leafEkuC.crt intEkuC.crt > chain-int-eku.crt
cat leafRsa1024.crt intA.crt > chain-rsa1024.crt
# ---- trust anchors and IP literals (review fixes X1-X4)
key pinL
"$O" req -x509 -new -key pinL.key -subj "/CN=rkttls test pinned non-CA" -days 3650 \
     -addext basicConstraints=critical,CA:FALSE -addext keyUsage=critical,digitalSignature -addext subjectAltName=DNS:pinned.test -out pinL.crt
mkleaf leafByPin pinL "$LEAF"
key rootKu
"$O" req -x509 -new -key rootKu.key -subj "/CN=rkttls test rootKu" -days 3650 \
     -addext basicConstraints=critical,CA:TRUE -addext keyUsage=critical,digitalSignature -out rootKu.crt
mkleaf leafByKu rootKu "$LEAF"
key rootOld; "$O" req -new -key rootOld.key -subj "/CN=rkttls test rootOld" -out rootOld.csr
"$O" x509 -req -in rootOld.csr -key rootOld.key -not_before 20200101000000Z -not_after 20210101000000Z -extfile ca.ext -out rootOld.crt
mkca intByOld rootOld "$CA"
mkleaf leafByOld intByOld "$LEAF"
key rootV1; printf '[req]\ndistinguished_name=dn\nprompt=no\n[dn]\nCN=rkttls test rootV1\n' > v1.cnf
"$O" req -x509 -x509v1 -new -config v1.cnf -key rootV1.key -days 3650 -out rootV1.crt
mkleaf leafByV1 rootV1 "$LEAF"
mkleaf leafIp4 intA 'basicConstraints=critical,CA:FALSE\nsubjectAltName=IP:1.2.3.4\nextendedKeyUsage=serverAuth\n'
mkleaf leafIp6 intA 'basicConstraints=critical,CA:FALSE\nsubjectAltName=IP:::1\nextendedKeyUsage=serverAuth\n'
key rootNc8
"$O" req -x509 -new -key rootNc8.key -subj "/CN=rkttls test rootNc8" -days 3650 -addext basicConstraints=critical,CA:TRUE \
     -addext keyUsage=critical,keyCertSign,cRLSign -addext 'nameConstraints=critical,permitted;DNS:localhost' -out rootNc8.crt
mkleaf leafRawSan rootNc8 'basicConstraints=critical,CA:FALSE\nkeyUsage=critical,digitalSignature\nextendedKeyUsage=serverAuth\n2.5.29.17=DER:301082096c6f63616c686f73748203fffe61\n'
cat leafByOld.crt intByOld.crt > chain-old-anchor.crt
cat leafByKu.crt rootKu.crt > chain-ku-root.crt
cat leaf.crt intA.crt rootA.crt > chain-root.crt
cat leafIp4.crt intA.crt > chain-ip4.crt
cat leafIp6.crt intA.crt > chain-ip6.crt
cp "$CERTS/server.crt" chain10.crt; i=0; while [ $i -lt 9 ]; do cat "$CERTS/ca.crt" >> chain10.crt; i=$((i + 1)); done
cp "$CERTS/server.crt" chain17.crt; i=0; while [ $i -lt 16 ]; do cat "$CERTS/ca.crt" >> chain17.crt; i=$((i + 1)); done
touch stamp
