#!/usr/bin/env bash
set -euo pipefail
export PATH="$HOME/.local/bin:$PATH"

as -I include -I .asmr/include tests/test_httpd.s -o build/test_httpd.o
ld build/test_httpd.o build/libhttpd.a .asmr/lib/libasmr-reuse.a -o build/test_httpd

./build/test_httpd &
SRV_PID=$!
trap 'kill $SRV_PID 2>/dev/null || true' EXIT

# Wait briefly for socket bind
sleep 0.15

r1=$(curl -sf http://127.0.0.1:18942/hello)
test "$r1" = "hello from asmr httpd!"

r2=$(curl -sf http://127.0.0.1:18942/ping)
test "$r2" = '{"ok":true}'

code404=$(curl -s -o /dev/null -w "%{http_code}" http://127.0.0.1:18942/missing)
test "$code404" = "404"

r3=$(curl -sf http://127.0.0.1:18942/stop)
test "$r3" = "bye"

wait "$SRV_PID"
echo "httpd tests passed!"
