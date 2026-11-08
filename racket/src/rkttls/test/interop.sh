#!/bin/bash
# interop: rkttls client vs openssl s_server ; rkttls server vs openssl s_client and curl (LibreSSL)
set -uo pipefail
cd "$(dirname "$0")/.."
OPENSSL=/opt/homebrew/opt/openssl@3/bin/openssl
CERTS=/Users/cutiedeng/Y2026/M11/D02/corotine-design/certs
T=./test/tmo.sh
fail=0
start_sserver() { $OPENSSL s_server -accept 14433 -tls1_3 "$@" -cert $CERTS/server.crt -key $CERTS/server.key -www -quiet >/tmp/rkttls-sserver.log 2>&1 & SP=$!; sleep 0.5; }
stop_sserver() { kill $SP 2>/dev/null; wait $SP 2>/dev/null; sleep 0.2; }
echo "### 1. rkttls client -> openssl s_server (default: x25519 / AES-128-GCM)"
start_sserver; $T 10 ./build/tlscat 127.0.0.1 14433 localhost $CERTS/ca.crt http/1.1 | grep -E 'handshake|HTTP/|received' || fail=1; stop_sserver
for opt in "-groups P-256" "-ciphersuites TLS_AES_256_GCM_SHA384" "-ciphersuites TLS_CHACHA20_POLY1305_SHA256"; do
  echo "### 2. rkttls client -> s_server $opt"
  start_sserver $opt; $T 10 ./build/tlscat 127.0.0.1 14433 localhost $CERTS/ca.crt | grep -E 'handshake|received' || { fail=1; tail -2 /tmp/rkttls-sserver.log; }; stop_sserver
done
echo "### 3. verification failures must be detected"
start_sserver
out=$($T 10 ./build/tlscat 127.0.0.1 14433 localhost test/bogus-ca.crt 2>&1); echo "$out" | grep -q 'chain not trusted' && echo "  ok: foreign CA rejected" || { echo "FAIL: foreign CA accepted: $out"; fail=1; }
out=$($T 10 ./build/tlscat 127.0.0.1 14433 example.com $CERTS/ca.crt 2>&1); echo "$out" | grep -q 'hostname mismatch' && echo "  ok: hostname mismatch rejected" || { echo "FAIL: hostname mismatch accepted: $out"; fail=1; }
out=$($T 10 ./build/tlscat 127.0.0.1 14433 10.0.0.1 $CERTS/ca.crt 2>&1); echo "$out" | grep -q 'hostname mismatch' && echo "  ok: wrong IP SAN rejected" || { echo "FAIL: wrong IP accepted: $out"; fail=1; }
out=$($T 10 ./build/tlscat 127.0.0.1 14433 127.0.0.1 $CERTS/ca.crt 2>&1); echo "$out" | grep -q 'handshake ok' && echo "  ok: IP SAN accepted" || { echo "FAIL: IP SAN rejected: $out"; fail=1; }
stop_sserver
echo "### 4. openssl s_client -> rkttls server (default + variants)"
$T 60 ./build/tlsserve 14434 $CERTS/server.crt $CERTS/server.key 4 >/tmp/rkttls-tlsserve.log 2>&1 & TP=$!; sleep 0.6
for opt in "" "-groups P-256" "-ciphersuites TLS_AES_256_GCM_SHA384" "-ciphersuites TLS_CHACHA20_POLY1305_SHA256"; do
  printf '  %-45s ' "s_client $opt:"
  printf 'GET / HTTP/1.1\r\nHost: localhost\r\n\r\n' | $T 10 $OPENSSL s_client -connect 127.0.0.1:14434 -tls1_3 $opt -CAfile $CERTS/ca.crt -verify_return_error -alpn http/1.1 -ign_eof 2>&1 | grep -E 'Verification|Cipher is|hello rkttls|error|alert' | tr '\n' ' '; echo
done
wait $TP 2>/dev/null; grep -c 'suite=' /tmp/rkttls-tlsserve.log | xargs -I{} echo "  server completed {} handshakes (expect 4)"
echo "### 5. curl (LibreSSL) -> rkttls server"
$T 60 ./build/tlsserve 14434 $CERTS/server.crt $CERTS/server.key 1 >/tmp/rkttls-tlsserve.log 2>&1 & TP=$!; sleep 0.6
$T 10 curl -sS --cacert $CERTS/ca.crt https://localhost:14434/ -w '[http %{http_code}]\n' || fail=1
wait $TP 2>/dev/null; tail -1 /tmp/rkttls-tlsserve.log
echo "### 6. rkttls client -> rkttls server over TCP, twice (second = ticket resumption)"
$T 60 ./build/tlsserve 14434 $CERTS/server.crt $CERTS/server.key 2 >/tmp/rkttls-tlsserve.log 2>&1 & TP=$!; sleep 0.6
$T 10 ./build/tlscat 127.0.0.1 14434 localhost $CERTS/ca.crt http/1.1 -2 | grep -E 'handshake' || fail=1
wait $TP 2>/dev/null; grep -q 'resumed=1' /tmp/rkttls-tlsserve.log && echo "  ok: server saw a resumed handshake" || { echo "FAIL: no resumption"; fail=1; }
echo "### 7. resumption against openssl s_server (tickets issued by OpenSSL)"
start_sserver; $T 10 ./build/tlscat 127.0.0.1 14433 localhost $CERTS/ca.crt -2 | grep -E 'handshake' || fail=1; stop_sserver
echo "### 8. openssl s_client resumes against rkttls server (-sess_out / -sess_in)"
$T 60 ./build/tlsserve 14434 $CERTS/server.crt $CERTS/server.key 2 >/tmp/rkttls-tlsserve.log 2>&1 & TP=$!; sleep 0.3; rm -f /tmp/rkttls.sess
printf 'GET / HTTP/1.1\r\nHost: localhost\r\n\r\n' | $T 10 $OPENSSL s_client -connect 127.0.0.1:14434 -tls1_3 -CAfile $CERTS/ca.crt -sess_out /tmp/rkttls.sess -ign_eof >/dev/null 2>&1
printf 'GET / HTTP/1.1\r\nHost: localhost\r\n\r\n' | $T 10 $OPENSSL s_client -connect 127.0.0.1:14434 -tls1_3 -CAfile $CERTS/ca.crt -sess_in /tmp/rkttls.sess -ign_eof 2>&1 | grep -E 'Reused|New,' | head -1
wait $TP 2>/dev/null; grep -c 'resumed=1' /tmp/rkttls-tlsserve.log | xargs -I{} echo "  server resumed handshakes: {} (expect 1)"
echo "### 9. server HelloRetryRequest: s_client offers only a P-384 key share"
$T 60 ./build/tlsserve 14434 $CERTS/server.crt $CERTS/server.key 1 >/tmp/rkttls-tlsserve.log 2>&1 & TP=$!; sleep 0.6
printf 'GET / HTTP/1.1\r\nHost: localhost\r\n\r\n' | $T 10 $OPENSSL s_client -connect 127.0.0.1:14434 -tls1_3 -groups P-384:X25519 -CAfile $CERTS/ca.crt -ign_eof 2>&1 | grep -E 'hello rkttls|error|alert' | head -2
wait $TP 2>/dev/null; grep -E 'hrr=1' /tmp/rkttls-tlsserve.log | sed 's/^/  /' || { echo "FAIL: no HRR on server"; fail=1; }
echo "### 10. client HelloRetryRequest + X25519MLKEM768: s_server insists on the hybrid group"
$OPENSSL s_server -accept 14433 -tls1_3 -groups X25519MLKEM768 -cert $CERTS/server.crt -key $CERTS/server.key -www -quiet >/tmp/rkttls-sserver.log 2>&1 & SP=$!; sleep 0.5
$T 10 ./build/tlscat 127.0.0.1 14433 localhost $CERTS/ca.crt | grep -E 'handshake' | sed 's/^/  /' || { fail=1; tail -2 /tmp/rkttls-sserver.log; }
stop_sserver
echo "### 11. eager ML-KEM share (no HRR) against the same server"
$OPENSSL s_server -accept 14433 -tls1_3 -groups X25519MLKEM768 -cert $CERTS/server.crt -key $CERTS/server.key -www -quiet >/tmp/rkttls-sserver.log 2>&1 & SP=$!; sleep 0.5
RKTTLS_PQ=1 $T 10 ./build/tlscat 127.0.0.1 14433 localhost $CERTS/ca.crt | grep -E 'handshake' | sed 's/^/  /' || fail=1
stop_sserver
echo "### 12. s_client with ML-KEM share against rkttls server"
$T 60 ./build/tlsserve 14434 $CERTS/server.crt $CERTS/server.key 1 >/tmp/rkttls-tlsserve.log 2>&1 & TP=$!; sleep 0.6
printf 'GET / HTTP/1.1\r\nHost: localhost\r\n\r\n' | $T 10 $OPENSSL s_client -connect 127.0.0.1:14434 -tls1_3 -groups X25519MLKEM768:X25519 -CAfile $CERTS/ca.crt -ign_eof 2>&1 | grep -E 'hello rkttls|error' | head -1
wait $TP 2>/dev/null; grep -E 'group=' /tmp/rkttls-tlsserve.log | sed 's/^/  /'
echo "### 13. SNI certificate selection + ALPN preference list"
$T 60 ./build/tlsserve 14434 $CERTS/server.crt $CERTS/server.key 2 --alpn http/1.1,h2 --cert test/certs/other.crt --key test/certs/other.key >/tmp/rkttls-tlsserve.log 2>&1 & TP=$!; sleep 0.6
for name in localhost other.test; do printf '  %-12s ' "$name:"; printf 'GET / HTTP/1.1\r\nHost: x\r\n\r\n' | $T 10 $OPENSSL s_client -connect 127.0.0.1:14434 -tls1_3 -servername $name -alpn h2,http/1.1 -CAfile $CERTS/ca.crt -verify_return_error -ign_eof 2>&1 | grep -E '^subject=|ALPN protocol' | tr '\n' ' '; echo; done
wait $TP 2>/dev/null
echo "interop: $([ $fail = 0 ] && echo OK || echo FAILURES)"
exit $fail
