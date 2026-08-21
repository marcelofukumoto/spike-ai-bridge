#!/usr/bin/env bash
# Deploy the in-cluster half of the LizAI bridge.
#
# Creates/refreshes the app ConfigMap from server.py (this is the piece that is
# easy to forget — k8s.yaml mounts `lizai-spike-app` but does not contain the
# code), applies the MCP server + RBAC + bus ConfigMaps, then registers the
# AIAgentConfig. Re-run any time you edit server.py.
#
# Needs: kubectl with admin on the target cluster. Run the watcher separately
# on your machine with ./watch.sh (see README).
set -euo pipefail
NS="${BUS_NAMESPACE:-cattle-ai-agent-system}"
cd "$(dirname "$0")"

echo "==> [1/3] app ConfigMap (server.py) -> lizai-spike-app in $NS"
kubectl -n "$NS" create configmap lizai-spike-app \
  --from-file=server.py \
  --dry-run=client -o yaml | kubectl apply -f -

echo "==> [2/3] MCP server + RBAC + bus ConfigMaps (k8s.yaml)"
kubectl apply -f k8s.yaml

echo "==> restart so the pod picks up server.py"
kubectl -n "$NS" rollout restart deployment/lizai-spike-mcp
kubectl -n "$NS" rollout status deployment/lizai-spike-mcp --timeout=180s

echo "==> [3/3] register the agent (agent.yaml)"
kubectl apply -f agent.yaml

echo
echo "Done. In-cluster half is up. Now run the watcher on your machine:"
echo "    KUBECONFIG=/path/to/kubeconfig ./watch.sh"
echo
echo "Then open the Rancher UI -> LizAI, pick the \"LizAI Spike\" agent, and chat."
