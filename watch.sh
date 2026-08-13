#!/usr/bin/env bash
# LizAI bridge watcher — the local "brain" (claude -p, apply-capable, stateful).
#
# Reads the request bus ConfigMap (lizai-bus-req); for each turn-id not yet
# answered in lizai-bus-resp, runs `claude -p` as the brain (with KUBECONFIG so
# it can inspect AND apply changes via kubectl), and writes claude's final text
# back to lizai-bus-resp. ask_watcher (the in-cluster MCP server) block-polls the
# response, so the reply flows back to the LizAI chat.
#
# CONVERSATION CONTINUITY: the claude session id is persisted in $SESSFILE and
# --resume'd on every turn, so the brain keeps the same conversation across
# messages (not a fresh one-off each time). Send a message starting with "reset"
# to start a fresh conversation.
#
# claude is scoped to kubectl only (Bash(kubectl:*)) so it can't run arbitrary
# shell locally — full cluster power, contained local blast radius.
# Runs locally (needs kubectl, jq, and the `claude` CLI). Foreground loop.
set -uo pipefail
export KUBECONFIG="${KUBECONFIG:-$HOME/.kube/config}"
NS="${BUS_NAMESPACE:-cattle-ai-agent-system}"
REQ="${BUS_REQ:-lizai-bus-req}"
RESP="${BUS_RESP:-lizai-bus-resp}"
INTERVAL="${INTERVAL:-2}"
ALLOWED_TOOLS="${ALLOWED_TOOLS:-Bash(kubectl:*)}"
WORKDIR="${WORKDIR:-$HOME/.lizai-bridge/work}"   # isolate claude from any repo context
MODEL="${MODEL:-}"                                # empty = use claude's default (user-pinned)
SESSFILE="$WORKDIR/session_id"
mkdir -p "$WORKDIR"

SYS='You are the brain behind a Rancher AI chat assistant. A user is chatting in the Rancher UI and their message is relayed to you; this is an ongoing conversation, so you retain what was said in earlier turns. KUBECONFIG is set and points at the Rancher management cluster; use kubectl to inspect the cluster and, when the user asks for a change, apply it directly (kubectl apply/patch/scale/delete). The message may include a trailing "cluster:local;" style hint indicating the target cluster context. Do exactly what the user asks. Your final message is shown verbatim to the user in the chat, so end with a clear, plain-language summary of what you found or did.'

# Runs claude and echoes ONLY the reply text; persists/reuses the session id.
run_claude() {
  local msg="$1" out rc sid result
  local -a base=( -p --allowedTools "$ALLOWED_TOOLS" --append-system-prompt "$SYS" --output-format json )
  [ -n "$MODEL" ] && base=( --model "$MODEL" "${base[@]}" )

  # explicit "reset" starts a fresh conversation
  case "$msg" in reset|reset\ *|Reset|Reset\ *) rm -f "$SESSFILE" ;; esac

  local -a args=( "${base[@]}" )
  [ -f "$SESSFILE" ] && args=( "${base[@]}" --resume "$(cat "$SESSFILE")" )

  out=$( cd "$WORKDIR" && printf '%s' "$msg" | KUBECONFIG="$KUBECONFIG" claude "${args[@]}" 2>&1 ); rc=$?
  # stale/invalid session -> retry fresh once
  if [ $rc -ne 0 ] && [ -f "$SESSFILE" ]; then
    rm -f "$SESSFILE"
    out=$( cd "$WORKDIR" && printf '%s' "$msg" | KUBECONFIG="$KUBECONFIG" claude "${base[@]}" 2>&1 ); rc=$?
  fi

  sid=$(printf '%s' "$out" | jq -r '.session_id // empty' 2>/dev/null)
  [ -n "$sid" ] && printf '%s' "$sid" > "$SESSFILE"
  result=$(printf '%s' "$out" | jq -r '.result // empty' 2>/dev/null)
  if [ -n "$result" ]; then printf '%s' "$result"; else printf '%s' "$out"; fi
  return $rc
}

echo "[watcher] claude brain started (ns=$NS tools='$ALLOWED_TOOLS' workdir=$WORKDIR model='${MODEL:-default}')"
[ -f "$SESSFILE" ] && echo "[watcher] resuming session $(cat "$SESSFILE")"
while true; do
  ids=$(kubectl -n "$NS" get cm "$REQ" -o json --request-timeout=15s 2>/dev/null \
        | jq -r '.data // {} | keys[]' 2>/dev/null)
  for id in $ids; do
    have=$(kubectl -n "$NS" get cm "$RESP" -o json --request-timeout=15s 2>/dev/null \
           | jq -r --arg k "$id" '(.data // {}) | has($k)' 2>/dev/null)
    [ "$have" = "true" ] && continue

    msg=$(kubectl -n "$NS" get cm "$REQ" -o json --request-timeout=15s 2>/dev/null \
          | jq -r --arg k "$id" '(.data // {})[$k] // ""')
    echo "[watcher] $id running claude -p ..."
    t0=$(date +%s)
    reply=$(run_claude "$msg"); rc=$?
    t1=$(date +%s)
    [ $rc -ne 0 ] && reply="(watcher error: claude exited $rc)"$'\n'"$reply"
    [ -z "$reply" ] && reply="(the watcher produced no output)"

    payload=$(jq -n --arg k "$id" --arg t "$reply" '{data: {($k): $t}}')
    if kubectl -n "$NS" patch cm "$RESP" --type merge -p "$payload" --request-timeout=15s >/dev/null 2>&1; then
      echo "[watcher] $id answered in $((t1-t0))s (${#reply} chars, rc=$rc, session=$( [ -f "$SESSFILE" ] && cut -c1-8 "$SESSFILE" || echo none ))"
    else
      echo "[watcher] $id FAILED to write reply"
    fi
  done
  sleep "$INTERVAL"
done
