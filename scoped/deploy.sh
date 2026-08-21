#!/usr/bin/env bash
# Deploy the LizAI SCOPED bridge (parallel to the original spike).
# Creates/refreshes the app ConfigMap from server.py, applies the k8s resources,
# restarts the pod, and applies the AIAgentConfig. Re-run after editing server.py.
#
# Needs: kubectl with admin on the target cluster (KUBECONFIG or --kubeconfig).
# Run the watcher separately with ./watch-scoped.sh.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"
NS="${BUS_NAMESPACE:-cattle-ai-agent-system}"
KUBECTL="kubectl${KUBECONFIG:+ --kubeconfig=$KUBECONFIG}"

echo "==> [1/4] app ConfigMap (server.py) -> lizai-scoped-app in $NS"
$KUBECTL -n "$NS" create configmap lizai-scoped-app \
  --from-file=server.py \
  --dry-run=client -o yaml | $KUBECTL apply -f -

echo "==> [2/4] apply k8s.yaml (SA/Role/RoleBinding, bus CMs, Deployment, Service)"
$KUBECTL apply -f k8s.yaml

echo "==> [3/4] restart so the pod picks up server.py"
$KUBECTL -n "$NS" rollout restart deployment/lizai-scoped-mcp
$KUBECTL -n "$NS" rollout status deployment/lizai-scoped-mcp --timeout=180s

echo "==> [4/4] apply AIAgentConfig (lizai-scoped)"
$KUBECTL apply -f agent.yaml

echo "==> done. lizai-spike is untouched. Start the watcher: ./watch-scoped.sh"
