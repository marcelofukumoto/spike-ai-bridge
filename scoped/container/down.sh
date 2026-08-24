#!/usr/bin/env bash
# down.sh — stop and remove the persistent scoped-agent container.
#   ./down.sh            stop + remove the container (keeps $AGENT_HOME: sessions,
#                        transcripts, and creds survive for the next `up.sh`).
#   ./down.sh --purge    also wipe $AGENT_HOME (sessions + the seeded creds).
set -euo pipefail
NAME="${SCOPED_CONTAINER:-lizai-scoped-agent}"
AGENT_HOME="${AGENT_HOME:-$HOME/.lizai-scoped/agent-home}"
export PATH="$HOME/.rd/bin:/opt/homebrew/bin:/usr/local/bin:$PATH"

docker rm -f "$NAME" >/dev/null 2>&1 && echo "down.sh: removed $NAME" || echo "down.sh: $NAME not running"

if [ "${1:-}" = "--purge" ]; then
  rm -rf "$AGENT_HOME" && echo "down.sh: purged $AGENT_HOME (sessions + creds gone)"
fi