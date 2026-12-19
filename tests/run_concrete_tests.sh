#!/bin/bash
# -----------------------------------------------------------------------------
# Script: tests/run_concrete_tests.sh
# Project: La Roca Micro-KV
# Responsibility: Runs the v2.0 Concrete / Grid / Day-2 validation matrix
#                 (unit C suites, SHM bridge, data plane, grid, ops, Helm).
# -----------------------------------------------------------------------------
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
FAIL=0
UNIT_DIR=$(mktemp -d /tmp/roca_unit.XXXXXX)
trap 'rm -rf "$UNIT_DIR"' EXIT

run() {
    local desc="$1"; shift
    echo ""
    echo "===== $desc ====="
    if timeout 300 "$@"; then
        echo "  -> OK"
    else
        echo "  -> FAILED"
        FAIL=1
    fi
}

echo "Building engine..."
make >/dev/null || { echo "build failed"; exit 1; }

# --- Unit suites (pure C harnesses linked against the assembly objects) ---
gcc -no-pie -o "$UNIT_DIR/concrete_geom_test" tests/unit/concrete_geom_test.c \
    build/concrete_geom.o build/shard_mask.o
run "T1.1.1 geometry/HOSTNAME unit" "$UNIT_DIR/concrete_geom_test"

gcc -no-pie -o "$UNIT_DIR/shard_mask_test" tests/unit/shard_mask_test.c \
    build/concrete_geom.o build/shard_mask.o
run "T3.2.1 shard mask grammar unit" "$UNIT_DIR/shard_mask_test"

# --- Boot / SHM bridge ---
run "T1.1.2 boot geometry contract" bash tests/concrete/test_boot_geom.sh
run "T1.3.1 HTTP state bridge" python3 tests/concrete/test_http_state_bridge.py
run "T1.4.1 KVM2 telemetry" python3 tests/concrete/test_kvm2_telemetry.py
run "T1.2.2/T1.3.2 SHM concurrency" python3 tests/concrete/test_shm_concurrency.py

# --- Zero-copy data plane ---
run "T2.1.2/T2.2.1/T2.3.1 KVC2 + KVR2" python3 tests/concrete/test_kvc2_dataplane.py

# --- Grid control plane ---
run "T3.2.2 shard ownership guard" bash tests/grid/test_shard_ownership_guard.sh
run "T3.1.1/T3.3.1 cluster routing + scan" python3 tests/grid/test_cluster_routing_scan.py
run "T3.3.2 owner selection" python3 tests/grid/test_owner_selection.py

# --- Day-2 operations ---
run "T4.1.1 graceful shutdown" python3 tests/ops/test_graceful_shutdown.py
run "T4.2.1 health probes" python3 tests/ops/test_health_probes.py
run "T4.3.1 socket hardening" bash tests/ops/test_socket_hardening.sh
run "T4.3.2 W3C traceparent" python3 tests/ops/test_w3c_traceparent.py
run "T4.3.3 HTTP backpressure" python3 tests/ops/test_http_backpressure.py

# --- Packaging ---
if command -v helm >/dev/null 2>&1; then
    run "T4.4.1 Helm topology matrix" bash tests/k8s/test_helm_chart.sh
else
    echo "[SKIP] helm not installed"
fi
run "T4.4.2 K8s E2E (optional cluster gate)" bash tests/k8s/test_k8s_grid_e2e.sh

echo ""
if [ "$FAIL" = 0 ]; then
    echo "ALL CONCRETE/GRID/DAY-2 SUITES PASSED"
else
    echo "SOME SUITES FAILED"
fi
exit "$FAIL"
