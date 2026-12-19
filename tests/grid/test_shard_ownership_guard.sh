#!/bin/bash
# -----------------------------------------------------------------------------
# Suite: tests/grid/test_shard_ownership_guard.sh  (T3.2.2)
# Project: La Roca Micro-KV
# Responsibility: Split-brain boot guard: persisted data in an unowned shard
#                 aborts startup with exit 4 before any network bind.
# -----------------------------------------------------------------------------
set -u
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
BIN="$ROOT/bin/micro_rest"
W=$(mktemp -d /tmp/roca_own.XXXXXX)
trap 'rm -rf "$W"' EXIT
FAIL=0
PORT=$((18000 + RANDOM % 20000))

start() {
    ( cd "$W" && env ROCK_PORT=$PORT "$@" "$BIN" >/dev/null 2>&1 & echo $! > "$W/pid" )
    for _ in $(seq 1 100); do
        curl -s -o /dev/null "http://127.0.0.1:$PORT/live" && return 0
        sleep 0.02
    done
    return 1
}
stop() { kill "$(cat "$W/pid")" 2>/dev/null; wait "$(cat "$W/pid")" 2>/dev/null; sleep 0.1; }

echo "--- Shard ownership split-brain guard ---"
start || { echo "  [FAIL] server did not start"; exit 1; }
curl -s -X POST "http://127.0.0.1:$PORT/keys/apple" -d v1 >/dev/null
curl -s -X POST "http://127.0.0.1:$PORT/keys/zebra" -d v2 >/dev/null
stop

( cd "$W" && env ROCK_PORT=$PORT ROCK_SHARD_MASK="a-f" timeout 2 "$BIN" >/dev/null 2>&1 )
CODE=$?
if [ "$CODE" = 4 ]; then echo "  [PASS] foreign shard data -> exit 4"; else echo "  [FAIL] expected 4, got $CODE"; FAIL=1; fi

# The guard must fire before binding the port.
( cd "$W" && strace -f -e trace=bind -o "$W/bind.log" env ROCK_PORT=$PORT ROCK_SHARD_MASK="a-f" timeout 2 "$BIN" >/dev/null 2>&1 )
if grep -q "bind(" "$W/bind.log"; then echo "  [FAIL] bind() ran before the ownership guard"; FAIL=1; else echo "  [PASS] no bind() before exit 4"; fi

# Owning mask covering the data boots and serves it.
start ROCK_SHARD_MASK="a-z,misc" || { echo "  [FAIL] owning mask did not boot"; FAIL=1; }
VAL=$(curl -s "http://127.0.0.1:$PORT/keys/zebra")
if [ "$VAL" = "v2" ]; then echo "  [PASS] owning mask serves zebra"; else echo "  [FAIL] owning mask lost data ($VAL)"; FAIL=1; fi
stop

[ "$FAIL" = 0 ] && echo "T3.2.2: ownership guard PASS"
exit "$FAIL"
