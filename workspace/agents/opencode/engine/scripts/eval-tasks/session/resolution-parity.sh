#!/usr/bin/env bash
# resolution-parity resolution parity - hook/controller parity without a runtime id,
# lean-ctx pointer payload, and G0 task-id stamping regression.
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENGINE="$(cd "$SCRIPT_DIR/../../.." && pwd)"
source "$ENGINE/scripts/lib/plugin-assets.sh"
RES="$(wf_plugin_asset scripts/workflow-envelope-resolve.mjs)"
PTR="$(wf_plugin_asset scripts/workflow-envelope-pointer.mjs)"
CTRL="$(wf_plugin_asset scripts/workflow-controller.sh)"
CBM="$ENGINE/plugins/opencode-cbmcp/index.js"
G0="$(wf_plugin_asset scripts/session-isolation-guard.sh)"
pass=0; fail=0
ok() { [[ "$2" == "$3" ]] && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL $1: expected [$3], got [$2]"; }; }
has() { grep -qF -- "$2" "$1" && echo yes || echo no; }

ok "resolver exists" "$(test -f "$RES" && echo yes || echo no)" "yes"
ok "resolver shares guard" "$(has "$RES" 'resolveSessionLayout')" "yes"
ok "controller calls resolver" "$(has "$CTRL" 'workflow-envelope-resolve.mjs')" "yes"
ok "cbmcp shares resolver" "$(has "$CBM" 'resolveSessionLayout')" "yes"
ok "cbmcp no hardcoded audit join" "$(has "$CBM" 'join(dir, "session", "tool-audit.jsonl")')" "no"
ok "pointer helper exists" "$(test -f "$PTR" && echo yes || echo no)" "yes"
ok "G0 stamps task id" "$(has "$G0" '.session.task_id = (if')" "yes"

if command -v node >/dev/null 2>&1; then
  D=$(mktemp -d); trap 'rm -rf "$D"' EXIT
  mkdir -p "$D/root/session_t41" "$D/outside"
  printf '{"session":{"task_id":"session_t41"},"session_bootstrap":{"session_id":"session_t41","parent_id":null}}\n' > "$D/root/session_t41/contract.json"
  export WORKFLOW_SESSION_ROOT="$D/root"
  unset OPENCODE_SESSION_ID OPENCODE_PARENT_SESSION_ID WORKFLOW_SESSION_DIR CONTRACT_FILE
  resolved=$(cd "$D/outside" && node "$RES" "$D/outside" 2>/dev/null || true)
  ok "resolver no-env discovery" "$resolved" "$D/root/session_t41/contract.json"

  start=$(grep -n '^PER_SESSION_LAYOUT=0' "$CTRL" | cut -d: -f1)
  end=$(grep -n '^SESSION_DIR=' "$CTRL" | head -1 | cut -d: -f1)
  sed -n "${start},$((end-1))p" "$CTRL" > "$D/chain.sh"
  ctrlres=$(cd "$D/outside" && ENGINE_ROOT="$ENGINE" SCRIPT_DIR="$(dirname "$CTRL")" bash -c 'source "$1/lib/paths.sh"; source "$2"; printf "%s" "$CONTRACT"' _ "$ENGINE" "$D/chain.sh" 2>/dev/null || true)
  ok "controller parity no-env" "$ctrlres" "$resolved"

  ptr=$(cd "$D/outside" && node "$PTR" "$D/outside" 2>/dev/null || true)
  ok "pointer dir" "$(printf '%s' "$ptr" | jq -r '.dir' 2>/dev/null)" "$D/root/session_t41"
  ok "pointer key" "$(printf '%s' "$ptr" | jq -r '.key' 2>/dev/null | grep -c 'session_t41')" "1"
  ok "pointer sha length" "$(printf '%s' "$ptr" | jq -r '.contract_sha256_12 | length' 2>/dev/null)" "12"
else
  echo "SKIP runtime checks (node unavailable)"
fi

echo "resolution-parity: resolution parity: $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
