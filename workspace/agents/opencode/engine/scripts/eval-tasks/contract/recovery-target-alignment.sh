#!/usr/bin/env bash
# recovery-target-alignment.sh - recovery must target the envelope used by preflight.
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENGINE="$(cd "$SCRIPT_DIR/../../.." && pwd)"
source "$ENGINE/scripts/lib/plugin-assets.sh"
CTRL="$(wf_plugin_asset scripts/workflow-controller.sh)"
REC="$(wf_plugin_asset scripts/contract-recover.sh)"
unset WORKFLOW_SESSION_ROOT OPENCODE_SESSION_ID OPENCODE_PARENT_SESSION_ID

pass=0
fail=0
ok() {
  [[ "$2" == "$3" ]] && pass=$((pass + 1)) || {
    fail=$((fail + 1))
    echo "FAIL $1: expected [$3], got [$2]"
  }
}

D="$(mktemp -d)"
trap 'rm -rf "$D"' EXIT
ROOT="$D/derived root"
CONTRACT="$ROOT/.opencode/workflow/sessions/sess_t55/contract.json"
DECOY="$ROOT/session/contract.json"
AUDIT="$(dirname "$CONTRACT")/workflow-audit.jsonl"
mkdir -p "$(dirname "$CONTRACT")" "$(dirname "$DECOY")"

jq '.state = "PLAN" | .revision = 7 | .score.combined = 80 | .score.verdict = "PASS"' \
  "$ENGINE/plugins/opencode-workflow-guard/contract/contract.template.json" > "$CONTRACT.prev"
jq '.state = "PLAN" | .session.task_id = "healthy-decoy"' "$ENGINE/plugins/opencode-workflow-guard/contract/contract.template.json" > "$DECOY"
printf '{ torn' > "$CONTRACT"

out=$(CONTRACT_FILE="$CONTRACT" AUDIT_FILE="$AUDIT" \
  bash "$CTRL" pre_shell --command 'echo blocked' 2>&1)
ok "torn resolved envelope denied" "$( [[ "$out" == *WF_CONTRACT_UNPARSEABLE* ]] && echo yes || echo no )" "yes"
ok "denial identifies the resolved contract" "$( [[ "$out" == *"contract JSON is invalid at $CONTRACT"* ]] && echo yes || echo no )" "yes"
hinted=$(printf '%s\n' "$out" | sed -n 's/^.*Recovery: \(.*\) then retry this operation\..*$/\1/p')
hinted="${hinted% }"
printf -v quoted_contract '%q' "$CONTRACT"
ok "hint pins selected PLAN envelope" "$( [[ "$hinted" == *"--contract $quoted_contract" ]] && echo yes || echo no )" "yes"

CONTRACT_FILE="$CONTRACT" AUDIT_FILE="$AUDIT" \
  bash "$CTRL" pre_shell --command "$hinted" >/dev/null 2>&1
ok "pinned recovery command allowed" "$?" "0"

printf -v quoted_decoy '%q' "$DECOY"
wrong="${hinted%--contract *}--contract $quoted_decoy"
out=$(CONTRACT_FILE="$CONTRACT" AUDIT_FILE="$AUDIT" \
  bash "$CTRL" pre_shell --command "$wrong" 2>&1)
ok "alternate recovery target rejected" "$( [[ "$out" == *WF_CONTRACT_UNPARSEABLE* ]] && echo yes || echo no )" "yes"

(
  cd "$(dirname "$DECOY")" || exit 1
  CONTRACT_FILE="$DECOY" AUDIT_FILE= \
    env -u OPENCODE_SESSION_ID -u OPENCODE_PARENT_SESSION_ID bash -c "$hinted"
) > "$D/recover.out" 2>&1
ok "recovery succeeds from different cwd" "$?" "0"
ok "resolved PLAN envelope repaired" \
  "$(jq -r '.state + ":" + (.revision|tostring)' "$CONTRACT" 2>/dev/null)" "PLAN:7"
ok "healthy cwd envelope unchanged" "$(jq -r '.session.task_id' "$DECOY")" "healthy-decoy"
ok "restart audit written beside resolved envelope" "$(grep -c contract_restart "$AUDIT" 2>/dev/null || echo 0)" "1"

echo "recovery-target-alignment: recovery target alignment: $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
