#!/usr/bin/env bash
# flow-policy.sh - preflight delivery and flow-policy parity.
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENGINE="$(cd "$SCRIPT_DIR/../../.." && pwd)"
source "$ENGINE/scripts/lib/plugin-assets.sh"
RULES="$(wf_rules_file)"
CTRL="$(wf_plugin_asset scripts/workflow-controller.sh)"
D=$(mktemp -d)
trap 'rm -rf "$D"' EXIT
pass=0; fail=0
ck() { [[ "$2" == "$3" ]] && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL $1: expected [$3], got [$2]"; }; }

cp "$ENGINE/plugins/opencode-workflow-guard/contract/contract.template.json" "$D/contract.json"
jq '.state = "PLAN" | .session_bootstrap.ses_id = "ses_t53"' "$D/contract.json" > "$D/contract.new"
mv "$D/contract.new" "$D/contract.json"
mkdir -p "$D"
export CONTRACT_FILE="$D/contract.json" AUDIT_FILE="$D/audit.jsonl" RULES_FILE="$RULES"

ck "flow compliance rule exists" "$(jq -r 'has("enforcement") and (.enforcement.flow_compliance? != null)' "$RULES")" "true"
ck "shell calls receipt gate" "$(grep -qF 'receipt_gate "shell"' "$CTRL" && echo yes || echo no)" "yes"
ck "tool calls receipt gate" "$(grep -qF 'receipt_gate "everything else"' "$CTRL" && echo yes || echo no)" "yes"
ck "transition calls policy integrity" "$(grep -qF 'policy_integrity' "$CTRL" && echo yes || echo no)" "yes"
ck "shell terminal gate" "$(grep -qF 'TERMINAL_STATES' "$CTRL" && echo yes || echo no)" "yes"
ck "shell mutating state gate" "$(grep -qF 'MUTATING_STATES' "$CTRL" && echo yes || echo no)" "yes"
ck "full workflow required" "$(jq -r '.enforcement.flow_compliance.require_full_flow' "$RULES")" "true"
ck "host writes limited to EXECUTE" "$(jq -r '.enforcement.flow_compliance.write_allowed_states | join(" ")' "$RULES")" "EXECUTE"
ck "MCP mutation states explicit" "$(jq -r '.enforcement.retrieval_and_kg_policy.mutating_allowed_states | length > 0' "$RULES")" "true"

echo "flow-policy: flow policy: $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
