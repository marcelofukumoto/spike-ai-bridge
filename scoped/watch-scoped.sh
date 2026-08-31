#!/usr/bin/env bash
# LizAI SCOPED watcher — the local "brain" (claude -p), but with NO cluster admin.
#
# Difference from the original spike watcher: claude gets NO kubeconfig and NO
# Bash(kubectl). Instead, every cluster action goes through `rancher-mcp-server`
# as the CHATTING USER, using a short-TTL token minted per turn by the scoped MCP
# server and delivered via a per-turn Secret. The user's raw R_SESS never reaches
# this machine.
#
# Per turn <id> in lizai-scoped-req:
#   1. read the message,
#   2. read the derived token from Secret lizai-scoped-turn-<id> into an ENV VAR
#      (never argv, never the prompt),
#   3. write claude's .mcp.json (rancher-mcp-server @ localhost via port-forward;
#      R_token header sourced from ${SCOPED_R_TOKEN} — expanded from the env),
#   4. run `claude -p` with ONLY the mcp__rancher tools,
#   5. write the reply to lizai-scoped-resp.
#
# The watcher's OWN kubectl (bus/secret/port-forward) uses KUBECONFIG. In P2 this
# becomes a least-privilege ServiceAccount; for now it can be your admin config.
#
# Needs: kubectl, jq, and the `claude` CLI. Foreground loop.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MUTATION_HOOK="${MUTATION_HOOK:-$SCRIPT_DIR/hooks/mcp-mutation-guard.sh}"
# read-only by default; export SCOPED_ALLOW_MUTATIONS=true to allow mutating tools
export SCOPED_ALLOW_MUTATIONS="${SCOPED_ALLOW_MUTATIONS:-false}"

export KUBECONFIG="${KUBECONFIG:-$HOME/.kube/config}"
NS="${BUS_NAMESPACE:-cattle-ai-agent-system}"
TOKEN_NS="${TOKEN_NAMESPACE:-lizai-scoped-tokens}"   # per-turn token Secrets live here
REQ="${BUS_REQ:-lizai-scoped-req}"
RESP="${BUS_RESP:-lizai-scoped-resp}"
SECRET_PREFIX="${TURN_SECRET_PREFIX:-lizai-scoped-turn-}"
INTERVAL="${INTERVAL:-2}"
MCP_SVC="${MCP_SVC:-rancher-mcp-server}"     # the native Rancher MCP server (tools)
MCP_LOCAL_PORT="${MCP_LOCAL_PORT:-9092}"
MODEL="${MODEL:-claude-opus-4-8[1m]}"            # Opus 4.8 (1M context) — fleet default
KUBE_TIMEOUT="--request-timeout=15s"

# ── container mode (AGENT_CONTAINER=1) ──────────────────────────────────────
# claude runs INSIDE a persistent sandbox container (see container/up.sh) instead
# of on this host, so its local blast radius is a throwaway container. The host
# still owns all the cluster-facing work (bus poll, secret read, token). Each turn
# is a `docker exec` into the running container; the container runs its OWN
# port-forward, so the host does not port-forward in this mode.
AGENT_CONTAINER="${AGENT_CONTAINER:-0}"
SCOPED_CONTAINER="${SCOPED_CONTAINER:-lizai-scoped-agent}"
AGENT_IMAGE="${AGENT_IMAGE:-rancher-agent:latest}"
AGENT_HOME="${AGENT_HOME:-$HOME/.lizai-scoped/agent-home}"
CTR_WORK="/home/agent/work"                               # container-side work dir
CTR_HOOK="/opt/scoped/hooks/mcp-mutation-guard.sh"        # hook path inside the container
if [ "$AGENT_CONTAINER" = "1" ]; then
  # WORKDIR is the HOST side of the container's /home/agent/work mount, so files
  # the host writes here (.mcp.json, settings.json, sessions/) appear in-container.
  WORKDIR="${WORKDIR:-$AGENT_HOME/work}"
  MCP_URL="http://localhost:$MCP_LOCAL_PORT"             # the container's own port-forward
else
  WORKDIR="${WORKDIR:-$HOME/.lizai-scoped/work}"          # isolate claude from any repo/kube context
  MCP_URL="http://localhost:$MCP_LOCAL_PORT"
fi
mkdir -p "$WORKDIR"

# Sync the domain "persona" skills (rancher-ops / fleet / provisioning) into the
# claude working dir. These are pure-instruction playbooks — claude auto-selects
# one by its description (replacing Rancher's supervisor router) and reaches for
# the matching subset of the mcp__rancher tools. Kept script-free so they add NO
# new local capability: the read-only mutation guard + Rancher RBAC still govern.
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

# ── MCP reachability: one persistent port-forward to rancher-mcp-server ──
PF_PID=""
start_portfwd() {
  [ -n "$PF_PID" ] && kill "$PF_PID" 2>/dev/null
  kubectl -n "$NS" port-forward "svc/$MCP_SVC" "$MCP_LOCAL_PORT:80" >"$WORKDIR/portfwd.log" 2>&1 &
  PF_PID=$!
  # wait for it to answer
  for _ in $(seq 1 10); do
    curl -s -o /dev/null "http://localhost:$MCP_LOCAL_PORT/" --max-time 2 2>/dev/null && return 0
    sleep 0.5
  done
  return 0
}
ensure_portfwd() {
  if ! kill -0 "$PF_PID" 2>/dev/null || ! curl -s -o /dev/null "http://localhost:$MCP_LOCAL_PORT/" --max-time 2 2>/dev/null; then
    log "port-forward down — restarting"; start_portfwd
  fi
}
# container mode: make sure the persistent sandbox is up (start it via up.sh if
# not). The container runs its own port-forward, so the host does not.
ensure_container() {
  [ "$(docker inspect -f '{{.State.Running}}' "$SCOPED_CONTAINER" 2>/dev/null || true)" = "true" ] && return 0
  log "container $SCOPED_CONTAINER not running — starting via up.sh"
  AGENT_IMAGE="$AGENT_IMAGE" AGENT_HOME="$AGENT_HOME" SCOPED_CONTAINER="$SCOPED_CONTAINER" \
    KUBECONFIG="$KUBECONFIG" BUS_NAMESPACE="$NS" MCP_SVC="$MCP_SVC" MCP_CONTAINER_PORT="$MCP_LOCAL_PORT" \
    bash "$SCRIPT_DIR/container/up.sh" >>"$WORKDIR/container-up.log" 2>&1 || log "up.sh failed (see $WORKDIR/container-up.log)"
}
# NOTE: cleanup does NOT stop the container — it is persistent by design (empower
# and the next watcher reuse it + its live sessions). Use container/down.sh.
#
# manager integration: pidfile + a BACKGROUND heartbeat so dashboard/manager-console can see and control
# this watcher. Heartbeat runs in its own loop (not per-turn) so a long claude turn (>WATCHER_HB_FRESH)
# never lets the manager's freshness check judge us wedged and restart us mid-turn.
STATE_DIR="${STATE_DIR:-$HOME/.lizai-scoped}"; mkdir -p "$STATE_DIR"; echo $$ > "$STATE_DIR/watcher.pid"
( while :; do date +%s > "$STATE_DIR/heartbeat"; sleep 15; done ) & HB_PID=$!
cleanup() {
  [ -n "${PF_PID:-}" ] && kill "$PF_PID" 2>/dev/null
  [ -n "${HB_PID:-}" ] && kill "$HB_PID" 2>/dev/null
  rm -f "$STATE_DIR/watcher.pid" 2>/dev/null
}
trap cleanup EXIT INT TERM

# ── run claude for one turn, tools = mcp__rancher only, token via env ──
# Option C: PER-USER session continuity — one persisted session id per user
# ($WORKDIR/sessions/<user>), --resume'd on that user's next turn (same mechanism
# as the spike's single global session, just partitioned by user). Sets the
# global REPLY_TEXT with the answer.
REPLY_TEXT=""
run_claude() {
  local msg="$1" derived="$2" rurl="$3" ukey="$4" rc out sid hookpath
  export SCOPED_R_TOKEN="$derived"        # header value is read from the env, not the file
  # hook path differs by mode: host path vs the container's read-only mount.
  if [ "$AGENT_CONTAINER" = "1" ]; then hookpath="$CTR_HOOK"; else hookpath="$MUTATION_HOOK"; fi
  cat > "$WORKDIR/.mcp.json" <<EOF
{ "mcpServers": { "rancher": { "type": "http", "url": "$MCP_URL", "headers": { "R_token": "\${SCOPED_R_TOKEN}", "R_url": "$rurl" } } } }
EOF
  # PreToolUse hook: deny mutating rancher tools unless SCOPED_ALLOW_MUTATIONS=true
  cat > "$WORKDIR/settings.json" <<EOF
{ "hooks": { "PreToolUse": [ { "matcher": "mcp__rancher", "hooks": [ { "type": "command", "command": "$hookpath" } ] } ] } }
EOF
  mkdir -p "$WORKDIR/sessions"
  local sessfile="$WORKDIR/sessions/$ukey"
  local sid_prev=""; [ -f "$sessfile" ] && sid_prev="$(cat "$sessfile")"

  if [ "$AGENT_CONTAINER" = "1" ]; then
    # claude runs INSIDE the persistent sandbox. Files live in the shared work
    # mount ($WORKDIR ↔ $CTR_WORK); the token is passed per-exec via -e (never
    # argv). bypassPermissions is safe here — the container is the sandbox — and
    # the mutation guard hook still fires (matcher-based hooks run regardless).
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
    # Skill = allow claude to load the domain playbooks; mcp__rancher = the tools.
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

  # persist THIS user's session id + extract the reply text from the json result
  sid=$(printf '%s' "$out" | jq -r '.session_id // empty' 2>/dev/null)
  [ -n "$sid" ] && printf '%s' "$sid" > "$sessfile"
  REPLY_TEXT=$(printf '%s' "$out" | jq -r '.result // empty' 2>/dev/null)
  unset SCOPED_R_TOKEN
  rm -f "$WORKDIR/.mcp.json" "$WORKDIR/settings.json"
  return $rc
}

get_secret_val() {  # $1=secret name, $2=key  (per-turn tokens live in TOKEN_NS)
  kubectl -n "$TOKEN_NS" get secret "$1" $KUBE_TIMEOUT -o jsonpath="{.data.$2}" 2>/dev/null | base64 -d 2>/dev/null
}

if [ "$AGENT_CONTAINER" = "1" ]; then
  ensure_container
  log "claude scoped-brain started in CONTAINER '$SCOPED_CONTAINER' (image=$AGENT_IMAGE ns=$NS mcp=$MCP_SVC:$MCP_LOCAL_PORT workdir=$WORKDIR model='${MODEL:-default}')"
else
  start_portfwd
  log "claude scoped-brain started on HOST (ns=$NS req=$REQ resp=$RESP mcp=$MCP_SVC:$MCP_LOCAL_PORT workdir=$WORKDIR model='${MODEL:-default}')"
fi

while true; do
  if [ "$AGENT_CONTAINER" = "1" ]; then ensure_container; else ensure_portfwd; fi
  ids=$(kubectl -n "$NS" get cm "$REQ" $KUBE_TIMEOUT -o json 2>/dev/null | jq -r '.data // {} | keys[]' 2>/dev/null)
  for id in $ids; do
    have=$(kubectl -n "$NS" get cm "$RESP" $KUBE_TIMEOUT -o json 2>/dev/null | jq -r --arg k "$id" '.data // {} | has($k)' 2>/dev/null)
    [ "$have" = "true" ] && continue

    msg=$(kubectl -n "$NS" get cm "$REQ" $KUBE_TIMEOUT -o json 2>/dev/null | jq -r --arg k "$id" '.data[$k] // empty' 2>/dev/null)
    [ -z "$msg" ] && continue

    sec="${SECRET_PREFIX}${id}"
    derived=$(get_secret_val "$sec" R_token)
    rurl=$(get_secret_val "$sec" R_url)
    uid=$(get_secret_val "$sec" user_id); [ -z "$uid" ] && uid="unknown"
    ukey=$(printf '%s' "$uid" | tr -c 'a-zA-Z0-9._-' '_')   # safe session filename per user
    if [ -z "$derived" ] || [ -z "$rurl" ]; then
      log "$id: no scoped token secret ($sec) yet — skipping this pass"
      continue
    fi

    log "$id running claude -p (scoped, user=$uid) ..."
    run_claude "$msg" "$derived" "$rurl" "$ukey"; rc=$?
    reply="$REPLY_TEXT"
    [ $rc -ne 0 ] && reply="(scoped watcher error: claude exited $rc)"$'\n'"$reply"
    [ -z "$reply" ] && reply="(scoped watcher: empty reply)"

    payload=$(jq -cn --arg k "$id" --arg v "$reply" '{data:{($k):$v}}')
    if kubectl -n "$NS" patch cm "$RESP" --type merge -p "$payload" $KUBE_TIMEOUT >/dev/null 2>&1; then
      log "$id answered (${#reply} chars, rc=$rc)"
    else
      log "$id FAILED to write reply"
    fi
  done
  sleep "$INTERVAL"
done
