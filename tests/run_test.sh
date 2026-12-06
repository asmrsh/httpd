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

# 1. HTTP/1.0
p10=$(curl -sf --http1.0 http://127.0.0.1:18942/proto)
test "$p10" = "http/1.0"

# 2. HTTP/1.1 basic + 404
r1=$(curl -sf --http1.1 http://127.0.0.1:18942/hello)
test "$r1" = "hello from asmr httpd!"

r2=$(curl -sf --http1.1 http://127.0.0.1:18942/ping)
test "$r2" = '{"ok":true}'

code404=$(curl -s --http1.1 -o /dev/null -w "%{http_code}" http://127.0.0.1:18942/missing)
test "$code404" = "404"

# 3. HTTP/1.1 Keep-Alive (3 requests over 1 TCP connection)
ka_out=$(curl -sf --http1.1 -w "CONNS=%{num_connects}\n" \
    http://127.0.0.1:18942/hello \
    http://127.0.0.1:18942/ping \
    http://127.0.0.1:18942/proto)
echo "$ka_out" | grep -q "hello from asmr httpd!"
echo "$ka_out" | grep -q '{"ok":true}'
echo "$ka_out" | grep -q "http/1.1"
echo "$ka_out" | grep -q "CONNS=1"

# 4. HTTP/2 Prior Knowledge (h2c)
h2p=$(curl -sf --http2-prior-knowledge -w "VER=%{http_version}\n" http://127.0.0.1:18942/proto)
echo "$h2p" | grep -q "http/2"
echo "$h2p" | grep -q "VER=2"

h2_404=$(curl -s --http2-prior-knowledge -o /dev/null -w "%{http_code}:%{http_version}" http://127.0.0.1:18942/missing)
test "$h2_404" = "404:2"

# HTTP/2 Prior Knowledge multi-request connection reuse
h2_multi=$(curl -sf --http2-prior-knowledge -w "CONNS=%{num_connects}\n" \
    http://127.0.0.1:18942/hello \
    http://127.0.0.1:18942/ping)
echo "$h2_multi" | grep -q "hello from asmr httpd!"
echo "$h2_multi" | grep -q '{"ok":true}'
echo "$h2_multi" | grep -q "CONNS=1"

# HTTP/2 Prior Knowledge POST with DATA frame body
h2_echo=$(curl -sf --http2-prior-knowledge -X POST -d "hello-h2-data" http://127.0.0.1:18942/echo)
test "$h2_echo" = "hello-h2-data"

# 5. HTTP/1.1 Upgrade: h2c (single + follow-up stream on upgraded connection)
upg=$(curl -sf --http2 -w "VER=%{http_version}:CONNS=%{num_connects}\n" \
    http://127.0.0.1:18942/proto \
    http://127.0.0.1:18942/ping)
echo "$upg" | grep -q "http/2"
echo "$upg" | grep -q '{"ok":true}'
echo "$upg" | grep -q "VER=2:CONNS=1"

# 6. Stop server via HTTP/2
r3=$(curl -sf --http2-prior-knowledge http://127.0.0.1:18942/stop)
test "$r3" = "bye"

wait "$SRV_PID"
echo "httpd tests passed (HTTP/1.0, HTTP/1.1 Keep-Alive, HTTP/2 h2c prior & upgrade)!"
