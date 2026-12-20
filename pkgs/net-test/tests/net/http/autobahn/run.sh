#!/bin/sh
# Autobahn|Testsuite fuzzingclient against net/http's echo server. Cases 12 and 13 (permessage-
# deflate) are left out: net/http does not implement compression (README §0).
#   docker build -t net-http-autobahn .     (once; see Dockerfile)
#   ./run.sh REPORT-DIR
# The racket tree comes from PLTCOLLECTS as for the other tests. Prints the count per result and
# exits 1 when a case is FAILED.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
out=${1:?usage: run.sh REPORT-DIR}
mkdir -p "$out"
out=$(cd "$out" && pwd)
# start the server and wait for its "listening" line
fifo="$out/.ready"
rm -f "$fifo"
mkfifo "$fifo"
racket "$here/echo-server.rkt" 9001 > "$fifo" &
server=$!
trap 'kill $server 2>/dev/null || true; rm -f "$fifo"' EXIT INT TERM
read -r ready < "$fifo"
echo "$ready"
docker run --rm -v "$here:/config:ro" -v "$out:/reports" net-http-autobahn \
  wstest --mode fuzzingclient --spec /config/fuzzingclient.json
racket "$here/summary.rkt" "$out/index.json"
