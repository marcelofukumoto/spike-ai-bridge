#!/usr/bin/env bash
# empower.sh — drop into an INTERACTIVE Claude Code session with the same
# RBAC-scoped Rancher tools the "LizAI Scoped" bridge uses.
#
# Same empowerment as the scoped chat (rancher-mcp-server under YOUR Rancher
# RBAC — no kubeconfig, no kubectl for claude), but a full interactive Claude
# Code REPL instead of the one-shot relayed chat. The token is minted locally
# and injected as an MCP header from the env — it never appears in the prompt or
# in any chat.
#
# Auth (either):
#   - export RANCHER_TOKEN=<a Rancher API token>            (used as-is), or
#   - export RANCHER_URL RANCHER_USERNAME RANCHER_PASSWORD  (logs in for you)
# Cluster access for the port-forward uses your KUBECONFIG (or the watcher's
# least-privilege one). Reuses the watcher's port-forward if it's already up.
#
# Usage:   ./empower.sh                                  # fresh interactive session on the HOST (read-only)
#          SCOPED_ALLOW_MUTATIONS=true ./empower.sh       # allow mutating tools
#          LIZAI_RESUME_USER=user-xbtms ./empower.sh      # RESUME that user's LizAI chat
#          AGENT_CONTAINER=1 ./empower.sh                 # run INSIDE the persistent sandbox
#                                                         #   container (docker exec -it) — shares
#                                                         #   the watcher's live sessions; local
#                                                         #   blast radius is the container, not host
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# convenience: load RANCHER_* creds from an env file, e.g.
#   ENV_FILE=~/Projects/rancher-interrupt-duty/.env ./empower.sh
[ -n "${ENV_FILE:-}" ] && [ -f "$ENV_FILE" ] && { set -a; . "$ENV_FILE"; set +a; }

RURL="${RANCHER_URL:-https://rancher.13.48.147.135.sslip.io}"
NS="${MCP_NS:-cattle-ai-agent-system}"
MCP_SVC="${MCP_SVC:-rancher-mcp-server}"
PORT="${MCP_LOCAL_PORT:-9092}"
TTL_MS="${TTL_MS:-3600000}"                        # 1h derived token for interactive use
ALLOW_MUT="${SCOPED_ALLOW_MUTATIONS:-false}"
MODEL="${MODEL:-claude-opus-4-8[1m]}"              # Opus 4.8 (1M context) — fleet default
KUBECTL=(kubectl); [ -n "${KUBECONFIG:-}" ] && KUBECTL=(kubectl --kubeconfig="$KUBECONFIG")

# container mode (AGENT_CONTAINER=1): run claude INSIDE the persistent sandbox
# (container/up.sh) so it shares the watcher's live sessions and is contained.
AGENT_CONTAINER="${AGENT_CONTAINER:-0}"
SCOPED_CONTAINER="${SCOPED_CONTAINER:-lizai-scoped-agent}"
AGENT_IMAGE="${AGENT_IMAGE:-rancher-agent:latest}"
AGENT_HOME="${AGENT_HOME:-$HOME/.lizai-scoped/agent-home}"
CTR_WORK="/home/agent/work"
CTR_HOOK="/opt/scoped/hooks/mcp-mutation-guard.sh"

need() { command -v "$1" >/dev/null || { echo "missing dependency: $1" >&2; exit 1; }; }
need curl; need jq
[ "$AGENT_CONTAINER" = "1" ] && need docker || need claude

# 1) base Rancher token (your identity) — use RANCHER_TOKEN or log in
if [ -z "${RANCHER_TOKEN:-}" ]; then
  : "${RANCHER_USERNAME:?set RANCHER_TOKEN, or RANCHER_USERNAME+RANCHER_PASSWORD}"
  : "${RANCHER_PASSWORD:?set RANCHER_PASSWORD}"
  RANCHER_TOKEN=$(curl -sk "$RURL/v3-public/localProviders/local?action=login" \
    -H 'Content-Type: application/json' \
    -d "{\"username\":\"$RANCHER_USERNAME\",\"password\":\"$RANCHER_PASSWORD\"}" | jq -r '.token // empty')
  [ -n "$RANCHER_TOKEN" ] || { echo "login failed" >&2; exit 1; }
fi

# 2) mint a short-TTL derived token (inherits YOUR RBAC; bounded by TTL)
RESP=$(curl -sk "$RURL/v3/tokens" -H "Authorization: Bearer $RANCHER_TOKEN" \
  -H 'Content-Type: application/json' \
  -d "{\"type\":\"token\",\"description\":\"lizai-empower interactive\",\"ttl\":$TTL_MS}")
DERIVED=$(echo "$RESP" | jq -r '.token // empty')
WHO=$(echo "$RESP" | jq -r '.userId // "?"')
[ -n "$DERIVED" ] || { echo "token mint failed: $(echo "$RESP" | jq -r '.message // .type // .')" >&2; exit 1; }

# ── CONTAINER MODE: docker exec -it into the persistent sandbox ──────────────
# Shares the watcher's live sessions (same container, same /home/agent/work), so
# LIZAI_RESUME_USER resumes the EXACT conversation the chat has been using. Config
# goes in empower.*-named files to avoid colliding with the watcher's per-turn
# .mcp.json/settings.json in the same dir.
if [ "$AGENT_CONTAINER" = "1" ]; then
  export PATH="$HOME/.rd/bin:/opt/homebrew/bin:/usr/local/bin:$PATH"
  if [ "$(docker inspect -f '{{.State.Running}}' "$SCOPED_CONTAINER" 2>/dev/null || true)" != "true" ]; then
    echo "empower: starting sandbox container '$SCOPED_CONTAINER' ..."
    AGENT_IMAGE="$AGENT_IMAGE" AGENT_HOME="$AGENT_HOME" SCOPED_CONTAINER="$SCOPED_CONTAINER" \
      KUBECONFIG="${KUBECONFIG:-$HOME/.kube/config}" BUS_NAMESPACE="$NS" MCP_SVC="$MCP_SVC" MCP_CONTAINER_PORT="$PORT" \
      bash "$SCRIPT_DIR/container/up.sh" || { echo "empower: up.sh failed" >&2; exit 1; }
  fi
  WORK="$AGENT_HOME/work"; mkdir -p "$WORK/sessions"
  RESUME_ARGS=()
  if [ -n "${LIZAI_RESUME_USER:-}" ]; then
    SID=$(cat "$WORK/sessions/$LIZAI_RESUME_USER" 2>/dev/null || true)
    [ -n "$SID" ] || { echo "no LizAI session on disk for user '$LIZAI_RESUME_USER' (chat once first)" >&2; exit 1; }
    RESUME_ARGS=( --resume "$SID" )
    echo "↩︎  Resuming LizAI session $SID (user $LIZAI_RESUME_USER) — inside the container."
    echo "   ⚠  Don't use the LizAI chat for this user while you're in here."
  fi
  export EMPOWER_R_TOKEN="$DERIVED"
  export SCOPED_ALLOW_MUTATIONS="$ALLOW_MUT"
  cat > "$WORK/empower.mcp.json" <<EOF
{ "mcpServers": { "rancher": { "type": "http", "url": "http://localhost:$PORT", "headers": { "R_token": "\${EMPOWER_R_TOKEN}", "R_url": "$RURL" } } } }
EOF
  cat > "$WORK/empower.settings.json" <<EOF
{ "hooks": { "PreToolUse": [ { "matcher": "mcp__rancher", "hooks": [ { "type": "command", "command": "$CTR_HOOK" } ] } ] } }
EOF
  echo "──────────────────────────────────────────────────────────────"
  echo " Interactive Claude Code (in container $SCOPED_CONTAINER) — scoped to: $WHO"
  echo " Mutations: $ALLOW_MUT   |   token TTL: $((TTL_MS/60000)) min"
  echo " Try:  /mcp   to list tools, then ask about your clusters/projects."
  echo "──────────────────────────────────────────────────────────────"
  exec docker exec -it -e EMPOWER_R_TOKEN -e SCOPED_ALLOW_MUTATIONS -w "$CTR_WORK" "$SCOPED_CONTAINER" \
    claude ${RESUME_ARGS[@]+"${RESUME_ARGS[@]}"} --model "$MODEL" --mcp-config "$CTR_WORK/empower.mcp.json" --strict-mcp-config \
    --settings "$CTR_WORK/empower.settings.json" --permission-mode bypassPermissions \
    --allowedTools "mcp__rancher" "Skill"
fi

# 3) port-forward to rancher-mcp-server (reuse the watcher's if already up)
PF=""
if ! curl -s -o /dev/null "http://localhost:$PORT/" --max-time 2 2>/dev/null; then
  "${KUBECTL[@]}" -n "$NS" port-forward "svc/$MCP_SVC" "$PORT:80" >/tmp/empower-pf.log 2>&1 &
  PF=$!
  for _ in $(seq 1 12); do curl -s -o /dev/null "http://localhost:$PORT/" --max-time 2 2>/dev/null && break; sleep 0.5; done
fi

# 4) working dir + session: fresh, OR resume an existing LizAI chat session.
#    LIZAI_RESUME_USER=<rancher user id, e.g. user-xbtms> resumes THAT user's
#    LizAI conversation (Claude sessions are per-dir, so we run in the watcher's
#    WORKDIR where the bridge stored it). Do NOT use the LizAI chat for the same
#    user at the same time — two writers to one session will collide.
RESUME_ARGS=()
if [ -n "${LIZAI_RESUME_USER:-}" ]; then
  WORK="${WATCHER_WORKDIR:-$HOME/.lizai-scoped/work}"
  OWN_WORK=false
  SID=$(cat "$WORK/sessions/$LIZAI_RESUME_USER" 2>/dev/null || true)
  [ -n "$SID" ] || { echo "no LizAI session on disk for user '$LIZAI_RESUME_USER' (chat once first)" >&2; exit 1; }
  RESUME_ARGS=( --resume "$SID" )
  echo "↩︎  Resuming LizAI session $SID (user $LIZAI_RESUME_USER)."
  echo "   ⚠  Don't use the LizAI chat for this user while you're in here."
else
  WORK=$(mktemp -d); OWN_WORK=true
fi
cleanup() { [ -n "$PF" ] && kill "$PF" 2>/dev/null; rm -f "$WORK/.mcp.json" "$WORK/settings.json"; [ "$OWN_WORK" = true ] && rm -rf "$WORK"; }
trap cleanup EXIT INT TERM
export EMPOWER_R_TOKEN="$DERIVED"
cat > "$WORK/.mcp.json" <<EOF
{ "mcpServers": { "rancher": { "type": "http", "url": "http://localhost:$PORT", "headers": { "R_token": "\${EMPOWER_R_TOKEN}", "R_url": "$RURL" } } } }
EOF
cat > "$WORK/settings.json" <<EOF
{ "hooks": { "PreToolUse": [ { "matcher": "mcp__rancher", "hooks": [ { "type": "command", "command": "$SCRIPT_DIR/hooks/mcp-mutation-guard.sh" } ] } ] } }
EOF
export SCOPED_ALLOW_MUTATIONS="$ALLOW_MUT"

# same domain skills the watcher uses (claude auto-selects rancher-ops/fleet/provisioning)
if [ -d "$SCRIPT_DIR/skills" ]; then
  mkdir -p "$WORK/.claude/skills"
  cp -R "$SCRIPT_DIR/skills"/. "$WORK/.claude/skills/" 2>/dev/null || true
fi

echo "──────────────────────────────────────────────────────────────"
echo " Interactive Claude Code — Rancher tools scoped to: $WHO"
echo " Mutations: $ALLOW_MUT   |   token TTL: $((TTL_MS/60000)) min"
echo " Try:  /mcp   to list tools, then ask about your clusters/projects."
echo "──────────────────────────────────────────────────────────────"
cd "$WORK"
# ${arr[@]+"${arr[@]}"} = empty-array-safe expansion under `set -u` on bash 3.2 (macOS)
exec claude ${RESUME_ARGS[@]+"${RESUME_ARGS[@]}"} --model "$MODEL" --mcp-config "$WORK/.mcp.json" --strict-mcp-config \
  --settings "$WORK/settings.json" --allowedTools "mcp__rancher" "Skill"
