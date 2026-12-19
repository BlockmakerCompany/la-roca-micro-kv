#!/bin/bash
# -----------------------------------------------------------------------------
# Suite: tests/ops/test_socket_hardening.sh  (T4.3.1)
# Project: La Roca Micro-KV
# Responsibility: Audit accepted client FDs for TCP_NODELAY, SO_RCVTIMEO and
#                 SO_SNDTIMEO via strace.
# -----------------------------------------------------------------------------
set -u
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
BIN="$ROOT/bin/micro_rest"
W=$(mktemp -d /tmp/roca_sock.XXXXXX)
trap 'rm -rf "$W"' EXIT
PORT=$((18000 + RANDOM % 20000))
FAIL=0

( cd "$W" && strace -f -e trace=setsockopt -o "$W/opts.log" env ROCK_PORT=$PORT "$BIN" \
    >/dev/null 2>&1 & echo $! > "$W/pid" )
for _ in $(seq 1 100); do
    curl -s -o /dev/null "http://127.0.0.1:$PORT/live" && break
    sleep 0.02
done
curl -s -o /dev/null "http://127.0.0.1:$PORT/live"
sleep 0.1
SPID=$(cat "$W/pid")
SERVER=$(pgrep -P "$SPID" | head -1)
[ -n "$SERVER" ] && kill "$SERVER" 2>/dev/null
sleep 0.3
kill "$SPID" 2>/dev/null
sleep 0.2

echo "--- Socket hardening audit ---"
if grep -q "TCP_NODELAY, \[1\]" "$W/opts.log"; then
    echo "  [PASS] TCP_NODELAY=1 on accepted FD"
else
    echo "  [FAIL] TCP_NODELAY missing"; FAIL=1
fi
if grep -q "setsockopt(.*SOL_SOCKET, SO_RCVTIMEO" "$W/opts.log"; then
    echo "  [PASS] SO_RCVTIMEO applied"
else
    echo "  [FAIL] SO_RCVTIMEO missing"; FAIL=1
fi
if grep -q "setsockopt(.*SOL_SOCKET, SO_SNDTIMEO" "$W/opts.log"; then
    echo "  [PASS] SO_SNDTIMEO applied"
else
    echo "  [FAIL] SO_SNDTIMEO missing"; FAIL=1
fi

[ "$FAIL" = 0 ] && echo "T4.3.1: socket hardening PASS"
exit "$FAIL"
