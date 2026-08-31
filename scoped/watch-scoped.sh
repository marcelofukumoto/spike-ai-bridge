#!/usr/bin/env bash
# LizAI SCOPED watcher — the local "brain" (claude -p), with NO kubeconfig.
#
# RELAY EDITION. The watcher no longer polls the cluster. It RECEIVES each turn by
# long-polling the bridge's relay endpoint, and reaches the Rancher tools through
# the rancher-mcp-server's own ingress URL. So this machine needs only:
#   • BRIDGE_URL      — the scoped bridge (relay) ingress
#   • WATCHER_TOKEN   — the bearer that authorizes the relay
#   • RANCHER_MCP_URL — the Rancher MCP tools ingress
# …and NOT a kubeconfig, NOT Bash(kubectl), NOT a port-forward.
#
# Per turn (from GET $BRIDGE_URL/watch/next):
#   {id, message, r_token(short-TTL derived), r_url, user_id}
#   1. run `claude -p` with ONLY the mcp__rancher tools, R_token=<derived> header,
#      MCP at $RANCHER_MCP_URL — as the CHATTING USER, under their RBAC.
#   2. POST the reply to $BRIDGE_URL/watch/reply.
# The user's raw R_SESS never reaches this machine (the bridge mints the derived
# token in-cluster); the derived token arrives over the authenticated relay only.
#
# Needs: bash, curl, jq, and the `claude` CLI. Foreground loop.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MUTATION_HOOK="${MUTATION_HOOK:-$SCRIPT_DIR/hooks/mcp-mutation-guard.sh}"
# read-only by default; export SCOPED_ALLOW_MUTATIONS=true to allow mutating tools
export SCOPED_ALLOW_MUTATIONS="${SCOPED_ALLOW_MUTATIONS:-false}"

RANCHER_IP="${RANCHER_IP:-13.48.147.135}"
BRIDGE_URL="${BRIDGE_URL:-https://lizai-scoped.${RANCHER_IP}.sslip.io}"
RANCHER_MCP_URL="${RANCHER_MCP_URL:-https://rancher-mcp.${RANCHER_IP}.sslip.io}"
# bearer for the relay: env, or a local file the deploy wrote (never a kubeconfig)
WATCHER_TOKEN="${WATCHER_TOKEN:-}"
STATE_DIR="${STATE_DIR:-$HOME/.lizai-scoped}"
[ -z "$WATCHER_TOKEN" ] && [ -f "$STATE_DIR/watcher-token" ] && WATCHER_TOKEN="$(cat "$STATE_DIR/watcher-token")"
[ -n "$WATCHER_TOKEN" ] || { echo "[scoped-watcher] FATAL: no WATCHER_TOKEN (env or $STATE_DIR/watcher-token). Run deploy.sh." >&2; exit 1; }

MODEL="${MODEL:-claude-opus-4-8[1m]}"            # Opus 4.8 (1M context) — fleet default
NEXT_WAIT="${NEXT_WAIT:-25}"                      # long-poll wait per request (seconds)

# ── container mode (AGENT_CONTAINER=1) ──────────────────────────────────────
# claude runs INSIDE a persistent sandbox container (see container/up.sh) instead
# of on this host, so its local blast radius is a throwaway container. The sandbox
# reaches the tools over $RANCHER_MCP_URL too — no port-forward, no kubeconfig.
AGENT_CONTAINER="${AGENT_CONTAINER:-0}"
SCOPED_CONTAINER="${SCOPED_CONTAINER:-lizai-scoped-agent}"
AGENT_IMAGE="${AGENT_IMAGE:-rancher-agent:latest}"
AGENT_HOME="${AGENT_HOME:-$HOME/.lizai-scoped/agent-home}"
CTR_WORK="/home/agent/work"                               # container-side work dir
CTR_HOOK="/opt/scoped/hooks/mcp-mutation-guard.sh"        # hook path inside the container
if [ "$AGENT_CONTAINER" = "1" ]; then
  WORKDIR="${WORKDIR:-$AGENT_HOME/work}"
else
  WORKDIR="${WORKDIR:-$HOME/.lizai-scoped/work}"           # isolate claude from any repo context
fi
mkdir -p "$WORKDIR"

# Sync the domain "persona" skills (rancher-ops / fleet / provisioning) into the
# claude working dir — pure-instruction playbooks, no new local capability.
SKILL_SRC="${SKILL_SRC:-$SCRIPT_DIR/skills}"
if [ -d "$SKILL_SRC" ]; then
  mkdir -p "$WORKDIR/.claude/skills"
  cp -R "$SKILL_SRC"/. "$WORKDIR/.claude/skills/" 2>/dev/null || true
fi

SYS='You are the brain behind a Rancher AI chat assistant, operating strictly through the rancher MCP tools (no shell, no kubectl). Use the mcp rancher tools to inspect the cluster and, when the user asks for a change, apply it via those tools.

IDENTITY — READ CAREFULLY: You are acting as ONE specific Rancher user, defined ENTIRELY by the rancher MCP tools authentication (their Rancher token). Any email address, name, or account identity present in YOUR OWN runtime/environment (for example a Claude or operator account email) is NOT the Rancher user and must be completely ignored — never use it to identify the user or to match/filter their resources. If you genuinely need to state who the user is, obtain it from Rancher itself via the tools (the current-user / me endpoint), never from your environment.

RESOURCE SCOPING: The rancher MCP tools are ALREADY scoped to the current user RBAC — they only return what this user is allowed to see. So when the user asks about "my"/"our"/"our clusters/projects/resources", simply list what the tools return; do NOT try to filter, match, or disambiguate by email or username, and do NOT hedge about not knowing the users email — it is irrelevant.

You are acting AS THE CHATTING USER under their RBAC, so some actions may be denied. IMPORTANT: if a tool call is blocked by policy (this bridge is read-only unless mutations are enabled) or returns forbidden by RBAC, do NOT retry it and do NOT look for workarounds — immediately stop and tell the user plainly that the action is not permitted here, then finish. Do exactly what the user asks for read/inspect requests. Your final message is shown to the user in the chat, so end with a clear, plain-language summary of what you found or why an action was refused.'

log() { echo "[scoped-watcher] $*"; }

# container mode: make sure the persistent sandbox is up (no port-forward now).
ensure_container() {
  [ "$(docker inspect -f '{{.State.Running}}' "$SCOPED_CONTAINER" 2>/dev/null || true)" = "true" ] && return 0
  log "container $SCOPED_CONTAINER not running — starting via up.sh"
  AGENT_IMAGE="$AGENT_IMAGE" AGENT_HOME="$AGENT_HOME" SCOPED_CONTAINER="$SCOPED_CONTAINER" \
    bash "$SCRIPT_DIR/container/up.sh" >>"$WORKDIR/container-up.log" 2>&1 || log "up.sh failed (see $WORKDIR/container-up.log)"
}

# manager integration: pidfile + a BACKGROUND heartbeat so dashboard/manager-console can see and control
# this watcher. Heartbeat runs in its own loop (not per-turn) so a long claude turn never lets the
# manager's freshness check judge us wedged and restart us mid-turn.
mkdir -p "$STATE_DIR"; echo $$ > "$STATE_DIR/watcher.pid"
( while :; do date +%s > "$STATE_DIR/heartbeat"; sleep 15; done ) & HB_PID=$!
cleanup() {
  [ -n "${HB_PID:-}" ] && kill "$HB_PID" 2>/dev/null
  rm -f "$STATE_DIR/watcher.pid" 2>/dev/null
}
trap cleanup EXIT INT TERM

# ── run claude for one turn, tools = mcp__rancher only, token via env ──
# Option C: PER-USER session continuity — one persisted session id per user
# ($WORKDIR/sessions/<user>), --resume'd on that user's next turn.
REPLY_TEXT=""
run_claude() {
  local msg="$1" derived="$2" rurl="$3" ukey="$4" rc out sid hookpath
  export SCOPED_R_TOKEN="$derived"        # header value is read from the env, not the file
  if [ "$AGENT_CONTAINER" = "1" ]; then hookpath="$CTR_HOOK"; else hookpath="$MUTATION_HOOK"; fi
  cat > "$WORKDIR/.mcp.json" <<EOF
{ "mcpServers": { "rancher": { "type": "http", "url": "$RANCHER_MCP_URL", "headers": { "R_token": "\${SCOPED_R_TOKEN}", "R_url": "$rurl" } } } }
EOF
  # PreToolUse hook: deny mutating rancher tools unless SCOPED_ALLOW_MUTATIONS=true
  cat > "$WORKDIR/settings.json" <<EOF
{ "hooks": { "PreToolUse": [ { "matcher": "mcp__rancher", "hooks": [ { "type": "command", "command": "$hookpath" } ] } ] } }
EOF
  mkdir -p "$WORKDIR/sessions"
  local sessfile="$WORKDIR/sessions/$ukey"
  local sid_prev=""; [ -f "$sessfile" ] && sid_prev="$(cat "$sessfile")"

  if [ "$AGENT_CONTAINER" = "1" ]; then
    local -a cbase=( -p --mcp-config "$CTR_WORK/.mcp.json" --strict-mcp-config
                     --settings "$CTR_WORK/settings.json" --permission-mode bypassPermissions
                     --allowedTools "mcp__rancher" "Skill" --append-system-prompt "$SYS"
                     --output-format json )
    [ -n "$MODEL" ] && cbase+=( --model "$MODEL" )
    local -a cargs=( "${cbase[@]}" ); [ -n "$sid_prev" ] && cargs+=( --resume "$sid_prev" )
    out=$( printf '%s' "$msg" | docker exec -i -e SCOPED_R_TOKEN -e SCOPED_ALLOW_MUTATIONS -w "$CTR_WORK" \
             "$SCOPED_CONTAINER" claude "${cargs[@]}" 2>"$WORKDIR/last-stderr.txt" ); rc=$?
    if [ $rc -ne 0 ] && [ -n "$sid_prev" ]; then     # stale session -> retry fresh once
      rm -f "$sessfile"
      out=$( printf '%s' "$msg" | docker exec -i -e SCOPED_R_TOKEN -e SCOPED_ALLOW_MUTATIONS -w "$CTR_WORK" \
               "$SCOPED_CONTAINER" claude "${cbase[@]}" 2>"$WORKDIR/last-stderr.txt" ); rc=$?
    fi
  else
    local -a base=( -p --mcp-config "$WORKDIR/.mcp.json" --strict-mcp-config
                    --settings "$WORKDIR/settings.json"
                    --allowedTools "mcp__rancher" "Skill" --append-system-prompt "$SYS"
                    --output-format json )
    [ -n "$MODEL" ] && base+=( --model "$MODEL" )
    local -a args=( "${base[@]}" ); [ -n "$sid_prev" ] && args+=( --resume "$sid_prev" )
    out=$( cd "$WORKDIR" && printf '%s' "$msg" | claude "${args[@]}" 2>"$WORKDIR/last-stderr.txt" ); rc=$?
    if [ $rc -ne 0 ] && [ -n "$sid_prev" ]; then     # stale session -> retry fresh once
      rm -f "$sessfile"
      out=$( cd "$WORKDIR" && printf '%s' "$msg" | claude "${base[@]}" 2>"$WORKDIR/last-stderr.txt" ); rc=$?
    fi
  fi

  sid=$(printf '%s' "$out" | jq -r '.session_id // empty' 2>/dev/null)
  [ -n "$sid" ] && printf '%s' "$sid" > "$sessfile"
  REPLY_TEXT=$(printf '%s' "$out" | jq -r '.result // empty' 2>/dev/null)
  unset SCOPED_R_TOKEN
  rm -f "$WORKDIR/.mcp.json" "$WORKDIR/settings.json"
  return $rc
}

if [ "$AGENT_CONTAINER" = "1" ]; then
  ensure_container
  log "claude scoped-brain started in CONTAINER '$SCOPED_CONTAINER' (bridge=$BRIDGE_URL mcp=$RANCHER_MCP_URL workdir=$WORKDIR model='${MODEL:-default}')"
else
  log "claude scoped-brain started on HOST (bridge=$BRIDGE_URL mcp=$RANCHER_MCP_URL workdir=$WORKDIR model='${MODEL:-default}')"
fi

# ── main loop: RECEIVE a turn, run claude, SEND the reply. No kubectl. ──
while true; do
  [ "$AGENT_CONTAINER" = "1" ] && ensure_container
  # long-poll; 204/no-body → nothing yet, loop again. --max-time slightly above NEXT_WAIT.
  turn=$(curl -s --max-time $((NEXT_WAIT + 15)) -H "Authorization: Bearer $WATCHER_TOKEN" \
           "$BRIDGE_URL/watch/next?wait=$NEXT_WAIT" 2>/dev/null)
  [ -z "$turn" ] && continue
  id=$(printf '%s' "$turn" | jq -r '.id // empty' 2>/dev/null)
  [ -z "$id" ] && { log "unparseable turn payload — skipping"; continue; }

  msg=$(printf '%s' "$turn" | jq -r '.message // empty' 2>/dev/null)
  derived=$(printf '%s' "$turn" | jq -r '.r_token // empty' 2>/dev/null)
  rurl=$(printf '%s' "$turn" | jq -r '.r_url // empty' 2>/dev/null)
  uid=$(printf '%s' "$turn" | jq -r '.user_id // "unknown"' 2>/dev/null)
  ukey=$(printf '%s' "$uid" | tr -c 'a-zA-Z0-9._-' '_')
  if [ -z "$derived" ] || [ -z "$rurl" ]; then
    log "$id: turn missing token/url — replying with an error"
    curl -s -X POST -H "Authorization: Bearer $WATCHER_TOKEN" -H 'Content-Type: application/json' \
      --data "$(jq -cn --arg id "$id" '{id:$id, reply:"(scoped watcher: turn had no scoped identity)"}')" \
      "$BRIDGE_URL/watch/reply" >/dev/null 2>&1
    continue
  fi

  log "$id running claude -p (scoped, user=$uid) ..."
  run_claude "$msg" "$derived" "$rurl" "$ukey"; rc=$?
  reply="$REPLY_TEXT"
  [ $rc -ne 0 ] && reply="(scoped watcher error: claude exited $rc)"$'\n'"$reply"
  [ -z "$reply" ] && reply="(scoped watcher: empty reply)"

  if curl -s --max-time 30 -X POST -H "Authorization: Bearer $WATCHER_TOKEN" -H 'Content-Type: application/json' \
       --data "$(jq -cn --arg id "$id" --arg v "$reply" '{id:$id, reply:$v}')" \
       "$BRIDGE_URL/watch/reply" >/dev/null 2>&1; then
    log "$id answered (${#reply} chars, rc=$rc)"
  else
    log "$id FAILED to POST reply"
  fi
done
