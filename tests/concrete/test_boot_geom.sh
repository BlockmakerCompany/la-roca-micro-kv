#!/bin/bash
# -----------------------------------------------------------------------------
# Suite: tests/concrete/test_boot_geom.sh  (T1.1.2)
# Project: La Roca Micro-KV
# Responsibility: Boot exit-code contract for Concrete geometry parsing:
#                 exit 5 on block collisions/ceiling, exit 1 on bad port/ordinal,
#                 and strict opt-in (zero Concrete syscalls when disabled).
# -----------------------------------------------------------------------------
set -u

GREEN='\033[0;32m'; RED='\033[0;31m'; NC='\033[0m'
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
BIN="$ROOT/bin/micro_rest"
WORK=$(mktemp -d /tmp/roca_geom.XXXXXX)
trap 'rm -rf "$WORK"' EXIT
FAILURES=0

run_case() {
    local desc="$1" want="$2"; shift 2
    ( cd "$WORK" && env "$@" "$BIN" >/dev/null 2>&1 )
    local got=$?
    if [ "$got" = "$want" ]; then
        echo -e "  [${GREEN}PASS${NC}] $desc (exit $got)"
    else
        echo -e "  [${RED}FAIL${NC}] $desc (expected $want, got $got)"
        FAILURES=$((FAILURES + 1))
    fi
}

echo -e "\n--- Concrete Boot Geometry Contract ---"

# 1. Valid full config: starts (timeout kills it) -> not a config exit
run_case "disjoint full config boots" 124 \
    ROCK_CONCRETE_ENABLED=1 KV_CONCRETE_TELEMETRY_ENABLED=1 KV_CONCRETE_DATA_ENABLED=1 \
    timeout 0.3

run_case "overlapping telemetry/cmd blocks -> 5" 5 \
    ROCK_CONCRETE_ENABLED=1 KV_CONCRETE_TELEMETRY_ENABLED=1 KV_CONCRETE_TELEMETRY_BLOCK=2 \
    KV_CONCRETE_DATA_ENABLED=1 KV_CONCRETE_CMD_BLOCK=2 timeout 1

run_case "telemetry block 0 -> 5" 5 \
    ROCK_CONCRETE_ENABLED=1 KV_CONCRETE_TELEMETRY_ENABLED=1 KV_CONCRETE_TELEMETRY_BLOCK=0 \
    timeout 1

run_case "grid reserves 48..63 -> 5" 5 \
    ROCK_CONCRETE_ENABLED=1 ROCK_CONCRETE_GRID=1 ROCK_NODE_ID=3 \
    KV_CONCRETE_TELEMETRY_ENABLED=1 KV_CONCRETE_TELEMETRY_BLOCK=48 timeout 1

run_case "payload crosses 47 ceiling with grid -> 5" 5 \
    ROCK_CONCRETE_ENABLED=1 ROCK_CONCRETE_GRID=1 ROCK_NODE_ID=1 \
    KV_CONCRETE_DATA_ENABLED=1 KV_CONCRETE_PAYLOAD_BASE=40 timeout 1

run_case "port 65535 -> 1" 1 ROCK_CONCRETE_ENABLED=1 CONCRETE_PORT=65535 timeout 1
run_case "port 0 -> 1" 1 ROCK_CONCRETE_ENABLED=1 CONCRETE_PORT=0 timeout 1
run_case "port junk -> 1" 1 ROCK_CONCRETE_ENABLED=1 CONCRETE_PORT=90x timeout 1
run_case "node id 16 -> 1" 1 ROCK_CONCRETE_ENABLED=1 ROCK_NODE_ID=16 timeout 1
run_case "auto hostname 16 -> 1" 1 ROCK_CONCRETE_ENABLED=1 ROCK_CONCRETE_GRID=1 \
    ROCK_NODE_ID=auto HOSTNAME=la-roca-kv-16 timeout 1
run_case "auto hostname no hyphen -> 1" 1 ROCK_CONCRETE_ENABLED=1 ROCK_CONCRETE_GRID=1 \
    ROCK_NODE_ID=auto HOSTNAME=standalonepod timeout 1

# 2. No bind syscall on geometry failure (guard runs before the network stack)
( cd "$WORK" && strace -f -e trace=bind -o "$WORK/bind.log" env \
    ROCK_CONCRETE_ENABLED=1 ROCK_CONCRETE_GRID=1 ROCK_NODE_ID=2 \
    KV_CONCRETE_TELEMETRY_ENABLED=1 KV_CONCRETE_TELEMETRY_BLOCK=50 "$BIN" >/dev/null 2>&1 )
if grep -q "bind(" "$WORK/bind.log"; then
    echo -e "  [${RED}FAIL${NC}] bind() executed before geometry failure"
    FAILURES=$((FAILURES + 1))
else
    echo -e "  [${GREEN}PASS${NC}] no bind() before geometry failure"
fi

# 3. Strict opt-in: disabled (or unset) performs zero Concrete syscalls
( cd "$WORK" && strace -f -e trace=openat,socket,timerfd_create -o "$WORK/off.log" env \
    ROCK_CONCRETE_ENABLED=0 ROCK_CONCRETE_GRID=1 ROCK_NODE_ID=auto HOSTNAME=whatever \
    KV_CONCRETE_TELEMETRY_ENABLED=1 KV_CONCRETE_DATA_ENABLED=1 timeout 0.3 "$BIN" >/dev/null 2>&1 )
if grep -Eq "concrete\.data|SOCK_DGRAM|timerfd_create" "$WORK/off.log"; then
    echo -e "  [${RED}FAIL${NC}] Concrete syscalls executed while disabled"
    grep -E "concrete\.data|SOCK_DGRAM|timerfd_create" "$WORK/off.log" | head -3
    FAILURES=$((FAILURES + 1))
else
    echo -e "  [${GREEN}PASS${NC}] zero Concrete syscalls when ROCK_CONCRETE_ENABLED=0"
fi

( cd "$WORK" && strace -f -e trace=openat,socket,timerfd_create -o "$WORK/unset.log" env \
    -u ROCK_CONCRETE_ENABLED timeout 0.3 "$BIN" >/dev/null 2>&1 )
if grep -Eq "concrete\.data|SOCK_DGRAM|timerfd_create" "$WORK/unset.log"; then
    echo -e "  [${RED}FAIL${NC}] Concrete syscalls executed while unset"
    FAILURES=$((FAILURES + 1))
else
    echo -e "  [${GREEN}PASS${NC}] zero Concrete syscalls when ROCK_CONCRETE_ENABLED is unset"
fi

if [ "$FAILURES" -ne 0 ]; then
    echo -e "${RED}T1.1.2: $FAILURES failure(s)${NC}"
    exit 1
fi
echo -e "${GREEN}T1.1.2: boot geometry contract PASS${NC}"
