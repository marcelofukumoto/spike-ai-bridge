#!/usr/bin/env bash
# Deploy the LizAI SCOPED bridge — RELAY EDITION (kubeconfig-free watcher).
# Ensures the watcher bearer Secret, refreshes the app ConfigMap from server.py,
# applies k8s.yaml (Deployment/Service + relay & tools ingresses), restarts the
# pod, applies the AIAgentConfig, and drops the bearer into a local file the
# watcher/empower read — so THEY never need a kubeconfig.
#
# Needs (on THIS machine only): kubectl with admin on the target cluster.
# Run the watcher separately with ./watch-scoped.sh (no kubeconfig required there).
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"
NS="${BUS_NAMESPACE:-cattle-ai-agent-system}"
KUBECTL="kubectl${KUBECONFIG:+ --kubeconfig=$KUBECONFIG}"
STATE_DIR="${STATE_DIR:-$HOME/.lizai-scoped}"
TOKEN_SECRET="lizai-scoped-watcher-token"

echo "==> [1/5] watcher bearer Secret ($TOKEN_SECRET)"
if $KUBECTL -n "$NS" get secret "$TOKEN_SECRET" >/dev/null 2>&1; then
  echo "    exists — reusing (rotate: kubectl -n $NS delete secret $TOKEN_SECRET, then re-run)"
else
  TOK="$(openssl rand -hex 32)"
  $KUBECTL -n "$NS" create secret generic "$TOKEN_SECRET" --from-literal=token="$TOK" >/dev/null
  echo "    created a fresh bearer"
  unset TOK
fi
# mirror the bearer to the local watcher/empower (chmod 600; never echoed)
mkdir -p "$STATE_DIR"
$KUBECTL -n "$NS" get secret "$TOKEN_SECRET" -o jsonpath='{.data.token}' | base64 -d > "$STATE_DIR/watcher-token"
chmod 600 "$STATE_DIR/watcher-token"
echo "    bearer written to $STATE_DIR/watcher-token (600)"

echo "==> [2/5] app ConfigMap (server.py) -> lizai-scoped-app in $NS"
$KUBECTL -n "$NS" create configmap lizai-scoped-app \
  --from-file=server.py \
  --dry-run=client -o yaml | $KUBECTL apply -f -

echo "==> [3/5] apply k8s.yaml (SA, Deployment, Service, relay + tools ingresses)"
$KUBECTL apply -f k8s.yaml

echo "==> [4/5] restart so the pod picks up server.py + the bearer"
$KUBECTL -n "$NS" rollout restart deployment/lizai-scoped-mcp
$KUBECTL -n "$NS" rollout status deployment/lizai-scoped-mcp --timeout=180s

echo "==> [5/5] apply AIAgentConfig (lizai-scoped)"
$KUBECTL apply -f agent.yaml

cat <<EOF
==> done (relay edition). lizai-spike is untouched.
    Relay:  https://lizai-scoped.13.48.147.135.sslip.io/watch
    Tools:  https://rancher-mcp.13.48.147.135.sslip.io/
    Start the watcher (NO kubeconfig needed): ./watch-scoped.sh
    (Let cert-manager finish issuing the two Let's Encrypt certs before first use.)
EOF
