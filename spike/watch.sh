#!/usr/bin/env bash
# LizAI bridge watcher — the local "brain" (claude -p, apply-capable, stateful).
#
# Reads the request bus ConfigMap (lizai-bus-req); for each turn-id not yet
# answered in lizai-bus-resp, runs `claude -p` as the brain (with KUBECONFIG so
# it can inspect AND apply changes via kubectl), and writes the reply back to
# lizai-bus-resp. ask_watcher (the in-cluster MCP server) block-polls the
# response, so the reply flows back to the LizAI chat.
#
# PROGRESS TRANSCRIPT: claude runs with `--output-format stream-json`, and the
# watcher turns that event stream into a readable progress log — each tool action
# (`🔧 Bash — kubectl …`) and any narration (`💬 …`) it emits along the way —
# followed by the final answer. So the chat shows the STEPS claude took, not just
# the last line. This is aggregated and returned as one message when the run
# finishes (see README "Why the progress isn't live token-by-token"); the MCP
# `ask_watcher` call returns a single value, so we can't push partials into the
# chat mid-run without patching the Rancher agent. Set STREAM_PROGRESS=false to
# fall back to returning only the final answer.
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
STREAM_PROGRESS="${STREAM_PROGRESS:-true}"        # false = return only the final answer
SHOW_THINKING="${SHOW_THINKING:-false}"           # true = include 💭 thinking markers
SESSFILE="$WORKDIR/session_id"
STREAMFILE="$WORKDIR/last-stream.jsonl"           # last run's raw event stream (debug)
mkdir -p "$WORKDIR"

SYS='You are the brain behind a Rancher AI chat assistant. A user is chatting in the Rancher UI and their message is relayed to you; this is an ongoing conversation, so you retain what was said in earlier turns. KUBECONFIG is set and points at the Rancher management cluster; use kubectl to inspect the cluster and, when the user asks for a change, apply it directly (kubectl apply/patch/scale/delete). The message may include a trailing "cluster:local;" style hint indicating the target cluster context. Do exactly what the user asks. The steps you take are surfaced to the user as a progress log, so give each tool call a short, clear description. Your final message is shown to the user in the chat, so end with a clear, plain-language summary of what you found or did.'

# jq: turn a stream-json event log into an ordered progress transcript of the
# STEPS taken (tool actions + intermediate narration), EXCLUDING the final
# assistant message (that is the answer, appended separately, unclipped).
_STEPS_JQ='
  def clip($n): if (.|length) > $n then (.[0:$n] + "…") else . end;
  [ .[] | select(.type=="assistant") ] as $a
  | ($a|length) as $n
  | [ range(0; $n) as $i
      | $a[$i].message.content[]?
      | if .type=="tool_use" then
          ( ((.input.command // .input.path // .input.file_path // (.input|tostring))|tostring|clip(240)) as $arg
            | "🔧 " + (.name//"tool") + (if ($arg|length)>0 then " — " + $arg else "" end) )
        elif (.type=="text" and $i < ($n-1)) then
          ( (.text//"") as $t | if ($t|length)>0 then "💬 " + ($t|clip(1200)) else empty end )
        elif (.type=="thinking" and $showthinking and $i < ($n-1)) then "💭 (thinking…)"
        else empty end
    ] | join("\n\n")
'

# Runs claude, streams events to $STREAMFILE, and echoes the reply (progress
# transcript + final answer, or just the answer when STREAM_PROGRESS=false).
# Persists/reuses the session id. Returns non-zero on claude error.
run_claude() {
  local msg="$1" rc sid subtype result steps ntools reply showthinking
  local -a base=( -p --allowedTools "$ALLOWED_TOOLS" --append-system-prompt "$SYS" --output-format stream-json --verbose )
  [ -n "$MODEL" ] && base=( --model "$MODEL" "${base[@]}" )

  # explicit "reset" starts a fresh conversation
  case "$msg" in reset|reset\ *|Reset|Reset\ *) rm -f "$SESSFILE" ;; esac

  local -a args=( "${base[@]}" )
  [ -f "$SESSFILE" ] && args=( "${base[@]}" --resume "$(cat "$SESSFILE")" )

  ( cd "$WORKDIR" && printf '%s' "$msg" | KUBECONFIG="$KUBECONFIG" claude "${args[@]}" ) >"$STREAMFILE" 2>"$WORKDIR/last-stderr.txt"; rc=$?
  # stale/invalid session -> retry fresh once
  if [ $rc -ne 0 ] && [ -f "$SESSFILE" ]; then
    rm -f "$SESSFILE"
    ( cd "$WORKDIR" && printf '%s' "$msg" | KUBECONFIG="$KUBECONFIG" claude "${base[@]}" ) >"$STREAMFILE" 2>"$WORKDIR/last-stderr.txt"; rc=$?
  fi

  # persist session id (last session_id seen in the stream)
  sid=$(jq -rs 'map(.session_id // empty) | last // empty' "$STREAMFILE" 2>/dev/null)
  [ -n "$sid" ] && printf '%s' "$sid" > "$SESSFILE"

  subtype=$(jq -rs 'map(select(.type=="result")) | last | .subtype // empty' "$STREAMFILE" 2>/dev/null)
  result=$(jq -rs 'map(select(.type=="result")) | last | .result // empty' "$STREAMFILE" 2>/dev/null)
  ntools=$(jq -rs '[ .[] | select(.type=="assistant") | .message.content[]? | select(.type=="tool_use") ] | length' "$STREAMFILE" 2>/dev/null)
  [ -z "$ntools" ] && ntools=0

  if [ "$STREAM_PROGRESS" = "true" ] && [ "$ntools" -gt 0 ]; then
    showthinking=$( [ "$SHOW_THINKING" = "true" ] && echo true || echo false )
    steps=$(jq -rs --argjson showthinking "$showthinking" "$_STEPS_JQ" "$STREAMFILE" 2>/dev/null)
    if [ -n "$steps" ] && [ -n "$result" ]; then
      reply="$steps"$'\n\n──────────\n\n'"$result"
    else
      reply="$result"
    fi
  else
    reply="$result"
  fi

  # fallbacks if the result event was missing (crash / malformed stream)
  [ -z "$reply" ] && reply="$result"
  [ -z "$reply" ] && reply="$(tail -c 2000 "$STREAMFILE" 2>/dev/null)"

  printf '%s' "$reply"
  if [ $rc -ne 0 ] || [ "$subtype" = "error" ] || [ "$subtype" = "error_during_execution" ]; then return 1; fi
  return 0
}

echo "[watcher] claude brain started (ns=$NS tools='$ALLOWED_TOOLS' workdir=$WORKDIR model='${MODEL:-default}')"
[ -f "$SESSFILE" ] && echo "[watcher] resuming session $(cat "$SESSFILE")"

# manager integration: pidfile + a BACKGROUND heartbeat so dashboard/manager-console can see and control
# this watcher. Heartbeat runs in its own loop (not per-turn) so a long claude turn never lets the
# manager's freshness check judge us wedged and restart us mid-turn.
STATE_DIR="${STATE_DIR:-$HOME/.lizai-bridge}"; mkdir -p "$STATE_DIR"; echo $$ > "$STATE_DIR/watcher.pid"
( while :; do date +%s > "$STATE_DIR/heartbeat"; sleep 15; done ) & HB_PID=$!
trap '[ -n "${HB_PID:-}" ] && kill "$HB_PID" 2>/dev/null; rm -f "$STATE_DIR/watcher.pid" 2>/dev/null' EXIT INT TERM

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
