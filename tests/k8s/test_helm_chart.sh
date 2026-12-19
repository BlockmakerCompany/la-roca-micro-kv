#!/bin/bash
# -----------------------------------------------------------------------------
# Suite: tests/k8s/test_helm_chart.sh  (T4.4.1)
# Project: La Roca Micro-KV
# Responsibility: helm lint --strict + topology matrix:
#   1) standalone default, 2) sidecar without grid, 3) 3-node grid with
#   auto-computed masks (runtime /meta union check), 4) custom masks,
#   5) replicaCount=17 negative assertion.
# -----------------------------------------------------------------------------
set -u
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
CHART="$ROOT/charts/la-roca-kv"
BIN="$ROOT/bin/micro_rest"
FAIL=0
say() { if [ "$1" = 0 ]; then echo "  [PASS] $2"; else echo "  [FAIL] $2"; FAIL=1; fi; }

echo "--- Helm chart topology matrix ---"
helm lint --strict "$CHART" >/dev/null 2>&1
say $? "helm lint --strict"

# 1. Standalone default
OUT=$(helm template t "$CHART" 2>/dev/null)
echo "$OUT" | grep -q "kind: StatefulSet" ; say $? "standalone renders a StatefulSet"
[ "$(echo "$OUT" | grep -c 'protocol: UDP')" = 0 ]; say $? "standalone has no UDP mesh port"
[ "$(echo "$OUT" | grep -c 'medium: Memory')" = 0 ]; say $? "standalone has no /dev/shm memory volume"
[ "$(echo "$OUT" | grep -c 'name: concrete$')" = 0 ]; say $? "standalone has no concrete sidecar"
echo "$OUT" | grep -q "/v1/health/live" ; say $? "liveness probe /v1/health/live"
echo "$OUT" | grep -q "/v1/health/ready" ; say $? "readiness probe /v1/health/ready"
echo "$OUT" | grep -q "ROCK_CONCRETE_ENABLED" ; say $? "ROCK_CONCRETE_ENABLED wired"
echo "$OUT" | grep -A1 "ROCK_CONCRETE_ENABLED" | grep -q '"0"' ; say $? "standalone sets ROCK_CONCRETE_ENABLED=0"
echo "$OUT" | grep -q "port: 8080" ; say $? "HTTP service exposed on 8080"

# 2. Co-located sidecar (no grid)
OUT=$(helm template t "$CHART" --set concrete.enabled=true 2>/dev/null)
echo "$OUT" | grep -q -- "- name: concrete$" ; say $? "sidecar container rendered"
echo "$OUT" | grep -q "medium: Memory" ; say $? "sidecar mounts RAM-backed /dev/shm"
echo "$OUT" | grep -q "sizeLimit: 4Mi" ; say $? "shm sizeLimit 4Mi"
[ "$(echo "$OUT" | grep -c 'clusterIP: None')" = 0 ]; say $? "no headless mesh service without grid"
echo "$OUT" | grep -A1 "ROCK_CONCRETE_ENABLED" | grep -q '"1"' ; say $? "sidecar sets ROCK_CONCRETE_ENABLED=1"

# 3. 3-node grid, auto masks (rendered env + runtime /meta verification)
OUT=$(helm template t "$CHART" --set concrete.enabled=true --set concrete.grid.enabled=true --set replicaCount=3 2>/dev/null)
echo "$OUT" | grep -q "clusterIP: None" ; say $? "headless mesh service rendered"
echo "$OUT" | grep -q "ROCK_REDIRECT_IP" ; say $? "ROCK_REDIRECT_IP from Downward API"
echo "$OUT" | grep -A1 "KV_CONCRETE_NODES" | grep -q '"3"' ; say $? "KV_CONCRETE_NODES = replicaCount"
echo "$OUT" | grep -A1 "ROCK_SHARD_MASK" | grep -q "auto" ; say $? "auto mask partition requested"
echo "$OUT" | grep -q "terminationGracePeriodSeconds: 10" ; say $? "grace period honors drain"

# Runtime proof that "auto" yields a full, disjoint 27-bit partition.
W=$(mktemp -d /tmp/roca_helm.XXXXXX)
PIDS=""
cleanup() { for p in $PIDS; do kill "$p" 2>/dev/null; done; rm -rf "$W"; }
trap cleanup EXIT
BASE=$((20000 + RANDOM % 10000))
i=0
for mask_node in 0 1 2; do
    ( cd "$W" && env ROCK_PORT=$((BASE + i)) ROCK_CONCRETE_ENABLED=1 CONCRETE_SHM="$W/slab.data" \
        CONCRETE_PORT=$((BASE + 100)) ROCK_CONCRETE_GRID=1 ROCK_NODE_ID=auto \
        HOSTNAME="la-roca-kv-$mask_node" KV_CONCRETE_NODES=3 ROCK_SHARD_MASK=auto \
        ROCK_REDIRECT_IP=127.0.0.1 ROCK_CONCRETE_GRID_MS=20 \
        KV_CONCRETE_TELEMETRY_ENABLED=0 KV_CONCRETE_DATA_ENABLED=0 "$BIN" >/dev/null 2>&1 & echo $! >> "$W/pids" )
    i=$((i + 1))
done
PIDS=$(cat "$W/pids" 2>/dev/null)
sleep 0.6
META=$(curl -s "http://127.0.0.1:$BASE/meta")
python3 - "$META" <<'PY'
import json, sys
try:
    m = json.loads(sys.argv[1])
    masks = [int(n["shard_mask"], 16) for n in m["nodes"]]
    union = 0
    for x in masks: union |= x
    ok = len(masks) == 3 and union == 0x07FFFFFF and not (
        (masks[0] & masks[1]) or (masks[0] & masks[2]) or (masks[1] & masks[2]))
    print("  [%s] auto masks disjoint and cover all 27 shards: %s" %
          ("PASS" if ok else "FAIL", [hex(x) for x in masks]))
    sys.exit(0 if ok else 1)
except Exception as e:
    print("  [FAIL] /meta auto-mask runtime check:", e)
    sys.exit(1)
PY
[ $? = 0 ] || FAIL=1

# 4. Custom masks
OUT=$(helm template t "$CHART" --set concrete.enabled=true --set concrete.grid.enabled=true \
    --set replicaCount=3 --set 'concrete.grid.shardMasks[0]=a-i' \
    --set 'concrete.grid.shardMasks[1]=j-r' --set 'concrete.grid.shardMasks[2]=s-z\,misc' 2>/dev/null)
echo "$OUT" | grep -A1 "ROCK_SHARD_MASK" | grep -q "a-i|j-r|s-z,misc" ; say $? "custom masks joined per node"

# 5. 16-node ceiling
helm template t "$CHART" --set concrete.enabled=true --set concrete.grid.enabled=true \
    --set replicaCount=17 >/dev/null 2>&1
[ $? -ne 0 ]; say $? "replicaCount=17 fails rendering"

[ "$FAIL" = 0 ] && echo "T4.4.1: helm topology matrix PASS"
exit "$FAIL"
