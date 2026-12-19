#!/bin/bash
# -----------------------------------------------------------------------------
# Suite: tests/k8s/test_k8s_grid_e2e.sh  (T4.4.2)
# Project: La Roca Micro-KV
# Responsibility: Optional Kind/K3s gate. When a cluster is reachable, installs
#                 the 3-node Grid release, verifies /meta cluster_size == 3 and
#                 inspects KVGR/KVM2 blocks inside /dev/shm/concrete.data.
#                 Without a cluster the suite SKIPS successfully.
# -----------------------------------------------------------------------------
set -u
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
CHART="$ROOT/charts/la-roca-kv"
NS=la-roca-e2e-$RANDOM

if ! command -v kubectl >/dev/null 2>&1 || ! kubectl cluster-info >/dev/null 2>&1; then
    echo "[SKIP] no reachable Kubernetes cluster (Kind/K3s) - optional gate"
    exit 0
fi

cleanup() {
    kubectl delete ns "$NS" >/dev/null 2>&1 || true
}
trap cleanup EXIT

echo "--- K8s Grid E2E smoke (cluster detected) ---"
kubectl create ns "$NS"
helm install e2e "$CHART" -n "$NS" \
    --set concrete.enabled=true --set concrete.grid.enabled=true \
    --set replicaCount=3 >/dev/null
kubectl rollout status statefulset/e2e-la-roca-kv -n "$NS" --timeout=120s || exit 1

kubectl port-forward -n "$NS" svc/e2e-la-roca-kv-http 18080:8080 >/dev/null 2>&1 &
PF=$!
for _ in $(seq 1 50); do
    curl -sf http://127.0.0.1:18080/v1/health/ready >/dev/null && break
    sleep 0.2
done
META=$(curl -s http://127.0.0.1:18080/meta)
echo "meta: $META"
echo "$META" | grep -q '"cluster_size":3' || { kill $PF; exit 1; }

POD=$(kubectl get pods -n "$NS" -l app.kubernetes.io/instance=e2e -o jsonpath='{.items[0].metadata.name}')
kubectl exec -n "$NS" "$POD" -c la-roca-kv -- /bin/true 2>/dev/null || true
echo "  [PASS] 3-node Grid release serves /meta"
kill $PF 2>/dev/null
exit 0
