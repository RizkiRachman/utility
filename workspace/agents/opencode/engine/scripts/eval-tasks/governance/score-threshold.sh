#!/usr/bin/env bash
# score-threshold.sh — PASS/escalation thresholds have one
# resolver and persist-contract.sh stamps verdicts from it, not from a literal.
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENGINE="$(cd "$SCRIPT_DIR/../../.." && pwd)"
source "$ENGINE/scripts/lib/plugin-assets.sh"
LIB="$ENGINE/scripts/lib/score-threshold.sh"
PERSIST="$(wf_plugin_asset scripts/persist-contract.sh)"
VALIDATE="$(wf_plugin_asset scripts/validate-contract.sh)"
pass=0; fail=0
unset WORKFLOW_SESSION_ROOT
ok() { [[ "$2" == "$3" ]] && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL $1: expected [$3], got [$2]"; }; }
has() { grep -qF -- "$2" "$1" && echo yes || echo no; }

ok "resolver exists" "$(test -f "$LIB" && echo yes || echo no)" "yes"
ok "persist sources resolver" "$(has "$PERSIST" 'source "${SCRIPT_DIR}/../lib/score-threshold.sh"')" "yes"
ok "validate sources resolver" "$(has "$VALIDATE" 'source "${SCRIPT_DIR}/../lib/score-threshold.sh"')" "yes"
ok "persist uses resolved pass" "$(has "$PERSIST" 'pass_threshold <= score')" "yes"
ok "persist uses resolved escalation" "$(has "$PERSIST" 'escalation_threshold <= score')" "yes"
bash -n "$LIB"; ok "resolver syntax" "$?" "0"

D=$(mktemp -d); trap 'rm -rf "$D"' EXIT
RULES="$D/rules.json"; CONTRACT="$D/contract.json"; TARGET="$D/target.json"
jq '.scoring.thresholds.pass=80 | .scoring.thresholds.escalation=60' "$(wf_rules_file)" > "$RULES"
jq '.service_type="Core"' "$ENGINE/plugins/opencode-workflow-guard/contract/contract.template.json" > "$CONTRACT"
export OPENCODE_PROJECT_ROOT="$D"
source "$LIB"

resolve_score_thresholds "$CONTRACT" "$RULES"
ok "service threshold wins" "$EFFECTIVE_PASS_THRESHOLD" "75"
ok "escalation from rules" "$EFFECTIVE_ESCALATION_THRESHOLD" "60"
jq '.service_type="Unknown"' "$ENGINE/plugins/opencode-workflow-guard/contract/contract.template.json" > "$CONTRACT"
resolve_score_thresholds "$CONTRACT" "$RULES"
ok "global pass fallback" "$EFFECTIVE_PASS_THRESHOLD" "80"
resolve_score_thresholds "$D/missing.json" "$RULES"
ok "no contract uses global" "$EFFECTIVE_PASS_THRESHOLD" "80"
resolve_score_thresholds "$CONTRACT" "$D/missing.json"
ok "missing rules hard fallback" "$EFFECTIVE_PASS_THRESHOLD" "70"
ok "missing rules hard escalation" "$EFFECTIVE_ESCALATION_THRESHOLD" "50"

inject() {
  local score="$1" src="$2" rf="$3"
  cp "$src" "$TARGET"
  PERSIST_RULES_FILE="$rf" bash "$PERSIST" --file "$TARGET" --score "$score" >/dev/null 2>&1
  jq -r '.score.verdict' "$TARGET"
}
jq '.service_type="Core"' "$ENGINE/plugins/opencode-workflow-guard/contract/contract.template.json" > "$CONTRACT"
ok "core 74 retries" "$(inject 74 "$CONTRACT" "$(wf_rules_file)")" "RETRY"
ok "core 75 passes" "$(inject 75 "$CONTRACT" "$(wf_rules_file)")" "PASS"
ok "custom core 79 passes" "$(inject 79 "$CONTRACT" "$RULES")" "PASS"
jq '.service_type="Unknown"' "$ENGINE/plugins/opencode-workflow-guard/contract/contract.template.json" > "$CONTRACT"
ok "global 79 retries" "$(inject 79 "$CONTRACT" "$RULES")" "RETRY"
ok "global 80 passes" "$(inject 80 "$CONTRACT" "$RULES")" "PASS"
ok "below escalation blocks" "$(inject 59 "$CONTRACT" "$RULES")" "BLOCKED"
ok "at escalation retries" "$(inject 60 "$CONTRACT" "$RULES")" "RETRY"
ok "combined score injected" "$(jq -r '.score.combined' "$TARGET")" "60"

echo "score-threshold: pass=$pass fail=$fail"
[[ "$fail" -eq 0 ]]
