#!/usr/bin/env bash
# check-plugin-registration.sh — verify a vendored OpenCode plugin is registered
# in the live config, that its conventional entrypoints are present and
# parseable, and (for the cbmcp plugin) whether the heartbeats (cbmcp_armed
# and cbmcp_tools_verified) landed in the session audit ledger. Heartbeats
# are informational and never turn a registered plugin into a boot failure:
# a registered plugin with no armed marker reports the distinct status
# registered_heartbeat_missing (rc stays 0); with no ledger at all the scan
# is skipped with a notice and the status stays registered.
# Read-only: agents must never edit opencode.json directly.
#
# Default plugin is the workflow guard. Pass the plugin directory as the
# second argument to check another vendored plugin (e.g. opencode-cbmcp,
# whose conventional entrypoints are index.ts + package.json).
set -uo pipefail
CONFIG="${1:-${HOME}/.config/opencode/opencode.json}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PLUGIN="${2:-$(cd "$SCRIPT_DIR/.." && pwd)}"
EXPECTED="${PLUGIN_REGISTERED_PATH:-$PLUGIN}"
config_found=false; registered=false; files_ok=true; syntax_ok=true; syntax_checked=false; status=""
heartbeat="skipped"
tools_verified="skipped"
[[ -f "$CONFIG" ]] && config_found=true
if [[ "$config_found" == true ]]; then
  registered=$(jq -e --arg p "$EXPECTED" '.plugins // [] | index($p) != null' "$CONFIG" 2>/dev/null) || registered=false
fi
# Conventional entrypoints: OpenCode v2 resolves a plugin directory through
# package.json "exports"; a bare non-entry file is not resolvable. Any plugin
# is valid when package.json is present AND at least one conventional
# entrypoint exists (index.js, index.ts, guard.js) - TypeScript-only plugins
# (e.g. Firecrawl's index.ts-only layout) must not false-fail this gate.
files_ok=true
[[ -f "$PLUGIN/package.json" ]] || files_ok=false
entry_found=false
for f in index.js index.ts guard.js; do
  [[ -f "$PLUGIN/$f" ]] && entry_found=true
done
[[ "$entry_found" == true ]] || files_ok=false
node_available=true
command -v node >/dev/null 2>&1 || node_available=false
if [[ "$files_ok" == true ]]; then
  if [[ -f "$PLUGIN/guard.js" || -f "$PLUGIN/index.js" ]] && [[ "$node_available" == true ]]; then
    syntax_checked=true
    for js in "$PLUGIN"/*.js; do
      [[ -f "$js" ]] || continue
      node --check "$js" >/dev/null 2>&1 || syntax_ok=false
    done
  elif [[ -f "$PLUGIN/index.ts" ]]; then
    if command -v bun >/dev/null 2>&1; then
      syntax_checked=true
      bun build "$PLUGIN/index.ts" --target=bun >/dev/null 2>&1 || syntax_ok=false
    else
      # TypeScript entrypoints need bun to parse; node --check cannot. Report
      # the gap instead of guessing: syntax stays unverified, registration
      # status is still decidable.
      syntax_checked=false
    fi
  fi
fi
# cbmcp heartbeats: best-effort scan of the session audit ledger for both
# markers (cbmcp_armed written by the plugin's setup(), cbmcp_tools_verified
# written once a tool call ran with the plugin active). No ledger yet ->
# skipped with a notice; a ledger without a marker is reported as absent.
# Absence is informational only and never changes the exit code.
# workflow-guard heartbeat shape (F-04): the armed marker must carry the
# liveness fields the controller verifies when require_guard_heartbeat is
# enabled: ts, numeric pid, and session_id. Informational only - the rc
# stays 0 in every heartbeat branch; enforcement lives in the controller.
heartbeat_shape="skipped"
if [[ "$(basename "$PLUGIN")" == "opencode-workflow-guard" ]]; then
  waudit="${WORKFLOW_TOOL_AUDIT:-$PWD/session/tool-audit.jsonl}"
  if [[ -f "$waudit" ]] && grep -q '"op":"guard_armed"' "$waudit" 2>/dev/null; then
    wrec=$(grep '"op":"guard_armed"' "$waudit" 2>/dev/null | tail -n 1)
    wpid=$(printf '%s' "$wrec" | jq -r '.pid // empty' 2>/dev/null)
    wts=$(printf '%s' "$wrec" | jq -r '.ts // empty' 2>/dev/null)
    wsid=$(printf '%s' "$wrec" | jq -r 'has("session_id")' 2>/dev/null)
    if [[ "$wpid" =~ ^[0-9]+$ && -n "$wts" && "$wsid" == "true" ]]; then
      heartbeat_shape=valid
    else
      heartbeat_shape=invalid
    fi
  fi
fi
if [[ "$(basename "$PLUGIN")" == "opencode-cbmcp" ]]; then
  audit="${CBMCP_TOOL_AUDIT:-$PWD/session/tool-audit.jsonl}"
  if [[ -f "$audit" ]]; then
    if grep -q 'cbmcp_armed' "$audit" 2>/dev/null; then heartbeat=present; else heartbeat=absent; fi
    if grep -q 'cbmcp_tools_verified' "$audit" 2>/dev/null; then tools_verified=present; else tools_verified=absent; fi
  else
    echo "notice: cbmcp_armed scan skipped (no session/tool-audit.jsonl at $audit)" >&2
  fi
fi
if [[ "$config_found" != true ]]; then status="config_missing"; rc=2
elif [[ "$registered" != true ]]; then status="not_registered"; rc=1
elif [[ "$files_ok" != true ]]; then status="files_missing"; rc=1
elif [[ "$node_available" != true && "$syntax_checked" != true ]]; then status="syntax_unverified"; syntax_ok=false; rc=1
elif [[ "$syntax_ok" != true ]]; then status="syntax_invalid"; rc=1
else status="registered"; rc=0
  # Registered but no armed heartbeat in the ledger: distinct visible
  # status, informational only; rc stays 0 in every heartbeat branch.
  if [[ "$heartbeat" == "absent" ]]; then status="registered_heartbeat_missing"; fi
fi
printf '{"config":"%s","config_found":%s,"plugin":"%s","registered":%s,"files_ok":%s,"syntax_ok":%s,"syntax_checked":%s,"node_available":%s,"heartbeat":"%s","heartbeat_shape":"%s","tools_verified":"%s","status":"%s"}\n' \
  "$CONFIG" "$config_found" "$PLUGIN" "$registered" "$files_ok" "$syntax_ok" "$syntax_checked" "$node_available" "$heartbeat" "$heartbeat_shape" "$tools_verified" "$status"
exit "$rc"
