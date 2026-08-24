#!/usr/bin/env bash
# up.sh — start the PERSISTENT "scoped-agent" container: the sandbox the scoped
# brain (claude) runs inside, so its local blast radius is a throwaway container
# instead of your host.
#
# Unlike the interrupt-duty fleet (which runs `docker run --rm` per dispatch, born
# → one `claude -p` → dead), this container is LONG-LIVED:
#   • the watcher runs each turn as `docker exec` into it (per-user sessions +
#     ~/.claude transcripts persist across turns, so --resume works);
#   • empower.sh can `docker exec -it` into the SAME container to open an
#     interactive REPL that shares those exact live sessions.
#
# It sees ONLY what we mount — the dedicated $AGENT_HOME, the watcher kubeconfig,
# and scoped/ (read-only). It cannot see your host ~/.claude/projects, your .env,
# or the rest of the host. Even if claude shells out inside, that's the point:
# it's contained.
#
# Reuses the fleet's agent image (has claude + kubectl + jq + python3 + the agent
# user). Needs: docker (Colima/Rancher Desktop running) + the macOS Keychain
# Claude creds. Idempotent — a no-op if the container is already up.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"     # scoped/container
SCOPED_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"                     # scoped/

IMAGE="${AGENT_IMAGE:-rancher-agent:latest}"
NAME="${SCOPED_CONTAINER:-lizai-scoped-agent}"
AGENT_HOME="${AGENT_HOME:-$HOME/.lizai-scoped/agent-home}"     # persistent HOME (under $HOME → colima-shared)
KC_SERVICE="${CLAUDE_KEYCHAIN_SERVICE:-Claude Code-credentials}"
NS="${BUS_NAMESPACE:-cattle-ai-agent-system}"
MCP_SVC="${MCP_SVC:-rancher-mcp-server}"
MCP_PORT="${MCP_CONTAINER_PORT:-9092}"

export PATH="$HOME/.rd/bin:/opt/homebrew/bin:/usr/local/bin:$PATH"
command -v docker >/dev/null || { echo "up.sh: docker not found — is Colima/Rancher Desktop running?" >&2; exit 1; }

# already up? reuse it.
if [ "$(docker inspect -f '{{.State.Running}}' "$NAME" 2>/dev/null || true)" = "true" ]; then
  echo "up.sh: $NAME already running"; exit 0
fi
docker rm -f "$NAME" >/dev/null 2>&1 || true

# 1) persistent HOME: seed Claude creds from the Keychain + the skills. Mounted
#    read-WRITE (dir mount, so claude can refresh its own OAuth token in place).
mkdir -p "$AGENT_HOME/.claude/skills" "$AGENT_HOME/work"
if ! security find-generic-password -s "$KC_SERVICE" -w > "$AGENT_HOME/.claude/.credentials.json" 2>/dev/null; then
  echo "up.sh: could not read Claude creds from the Keychain (service '$KC_SERVICE')" >&2; exit 1
fi
chmod 600 "$AGENT_HOME/.claude/.credentials.json"
# automated runs never add a Co-Authored-By: Claude trailer (no-claude-attribution rule)
printf '{"includeCoAuthoredBy": false}' > "$AGENT_HOME/.claude/settings.json"
cp -R "$SCOPED_DIR/skills/." "$AGENT_HOME/.claude/skills/" 2>/dev/null || true

# 2) kubeconfig for the IN-CONTAINER port-forward (use the least-priv watcher SA).
KC_SRC="${KUBECONFIG:-$HOME/.kube/config}"
[ -f "$KC_SRC" ] || { echo "up.sh: KUBECONFIG '$KC_SRC' not found" >&2; exit 1; }

# 3) start detached. Inside: keep a port-forward to rancher-mcp-server alive on
#    localhost:$MCP_PORT (claude reaches the tools there), then idle forever.
UID_H="$(id -u)"; GID_H="$(id -g)"
docker run -d --name "$NAME" \
  --user "$UID_H:$GID_H" \
  -e HOME=/home/agent \
  -e CLAUDE_CONFIG_DIR=/home/agent/.claude \
  -e KUBECONFIG=/home/agent/.kube/config \
  -e PF_NS="$NS" -e PF_SVC="$MCP_SVC" -e PF_PORT="$MCP_PORT" \
  -v "$AGENT_HOME":/home/agent \
  -v "$KC_SRC":/home/agent/.kube/config:ro \
  -v "$SCOPED_DIR":/opt/scoped:ro \
  -w /home/agent/work \
  "$IMAGE" \
  bash -c 'mkdir -p /home/agent/work
    ( while :; do kubectl -n "$PF_NS" port-forward "svc/$PF_SVC" "$PF_PORT:80" >/home/agent/work/portfwd.log 2>&1 || true; sleep 2; done ) &
    exec tail -f /dev/null' >/dev/null

echo "up.sh: started $NAME (image=$IMAGE home=$AGENT_HOME)"

# 4) wait for the in-container port-forward to answer.
for _ in $(seq 1 20); do
  if docker exec "$NAME" sh -c "curl -s -o /dev/null http://localhost:$MCP_PORT/ --max-time 2" 2>/dev/null; then
    echo "up.sh: rancher-mcp reachable inside the container ✓"; exit 0
  fi
  sleep 0.5
done
echo "up.sh: WARNING — rancher-mcp not reachable yet inside the container; check: docker exec $NAME cat /home/agent/work/portfwd.log" >&2