#!/usr/bin/env bash
# session-continuation.sh - verified continuation resets task scope.
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENGINE="$(cd "$SCRIPT_DIR/../../.." && pwd)"
source "$ENGINE/scripts/lib/plugin-assets.sh"
CTRL="$(wf_plugin_asset scripts/workflow-controller.sh)"
TRANS="$(wf_plugin_asset scripts/transition.sh)"
D=$(mktemp -d)
trap 'rm -rf "$D"' EXIT
pass=0; fail=0
ok() { [[ "$2" == "$3" ]] && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL $1: expected [$3], got [$2]"; }; }

cp "$ENGINE/plugins/opencode-workflow-guard/contract/contract.template.json" "$D/contract.json"
jq '
  .state = "COMPLETE"
  | .session.task_id = "task-52"
  | .session_bootstrap.ses_id = "ses_t52"
  | .outputs.plan = null
  | .score.combined = 90
  | .score.verdict = "PASS"
  | .governance.user_override = true
' "$D/contract.json" > "$D/contract.new"
mv "$D/contract.new" "$D/contract.json"
mkdir -p "$D/.session/ses_t52/tasks"
printf '{"state":"COMPLETE","task_id":"task-52"}\n' > "$D/evidence.json"

export CONTRACT_FILE="$D/contract.json" AUDIT_FILE="$D/audit.jsonl"
mkdir -p "$D"
printf '{"key":"continuation","claim":"verified","verified_by":"t52","expires_at":"2099-12-30T00:00:00Z"}\n' > "$D/learning-records.jsonl"
export WORKFLOW_SESSION_DIR="$D"
out=$(bash "$TRANS" --to INIT --agent orchestrator --evidence "manual:continuation" 2>&1)
rc=$?
[[ $rc -eq 0 ]] || echo "CONTINUATION_ERROR: $out"
ok "continuation exits" "$rc" "0"
ok "state reset" "$(jq -r '.state' "$D/contract.json" 2>/dev/null)" "INIT"
ok "task id reset" "$(jq -r '.session.task_id' "$D/contract.json" 2>/dev/null)" ""
ok "old plan reset" "$(jq -r '.outputs.plan // ""' "$D/contract.json" 2>/dev/null)" ""
ok "session receipt preserved" "$(jq -r '.session_bootstrap.ses_id' "$D/contract.json" 2>/dev/null)" "ses_t52"

echo "session-continuation: session continuation: $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
