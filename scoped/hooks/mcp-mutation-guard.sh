#!/usr/bin/env bash
# PreToolUse guard for the scoped bridge's claude -p.
#
# The scoped bridge is READ-ONLY by default: mutating rancher MCP tools
# (create/patch/update/delete/scale/apply/...) are denied unless
# SCOPED_ALLOW_MUTATIONS=true is exported for the run. This is a SECOND layer on
# top of per-user Rancher RBAC (which already limits what the user can do) — it
# stops the model from making *any* change unless the operator opted in.
#
# Reads the tool-call JSON on stdin; emits a PreToolUse permission decision.
input=$(cat 2>/dev/null)
tool=$(printf '%s' "$input" | jq -r '.tool_name // ""' 2>/dev/null)

# only govern the rancher MCP tools; everything else flows normally
case "$tool" in
  mcp__rancher__*) ;;
  *) exit 0 ;;
esac

# classify by verb in the tool name
if printf '%s' "$tool" | grep -Eiq '(create|patch|update|delete|scale|apply|remove|^mcp__rancher__set)'; then
  if [ "${SCOPED_ALLOW_MUTATIONS:-false}" = "true" ]; then
    exit 0   # operator opted in; per-user RBAC still applies server-side
  fi
  jq -n --arg t "$tool" '{
    hookSpecificOutput: {
      hookEventName: "PreToolUse",
      permissionDecision: "deny",
      permissionDecisionReason: ("The scoped bridge is read-only: mutating tool \($t) is disabled. (Set SCOPED_ALLOW_MUTATIONS=true to enable; your Rancher RBAC still applies.)")
    }
  }'
  exit 0
fi

exit 0   # read-only tool: allow
