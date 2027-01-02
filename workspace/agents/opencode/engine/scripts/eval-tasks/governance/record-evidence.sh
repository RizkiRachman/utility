#!/usr/bin/env bash
# record-evidence.sh - the sanctioned completion-evidence setter lane.
# record-evidence.sh must set the fields pre_completion requires, derive
# coverage_pct, write atomically under the contract lock, reject invalid
# args, stay repeatable, and keep the workflow audit hash chain intact.
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENGINE="$(cd "$SCRIPT_DIR/../../.." && pwd)"
source "$ENGINE/scripts/lib/plugin-assets.sh"
S="$(wf_plugin_asset scripts/record-evidence.sh)"
CTRL="$(wf_plugin_asset scripts/workflow-controller.sh)"
RULES_FILE="$(wf_rules_file)"
TEMPLATE="$ENGINE/plugins/opencode-workflow-guard/contract/contract.template.json"
unset WORKFLOW_SESSION_ROOT OPENCODE_PROJECT_ROOT
D="$(mktemp -d)"
trap 'rm -rf "$D"' EXIT
pass=0; fail=0
ok() { [[ "$2" == "$3" ]] && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL $1: expected [$3], got [$2]"; }; }
run() { bash "$S" "$@" >/dev/null 2>&1; }
new_contract() { cp "$TEMPLATE" "$D/contract.json" && echo "$D/contract.json"; }
yesno() { "$@" >/dev/null 2>&1 && echo yes || echo no; }

ok "script exists" "$(test -f "$S" && echo yes || echo no)" "yes"

# 1. Invalid args are rejected and leave the contract untouched.
C="$(new_contract)"
before="$(cat "$C")"
run --judge-backed abc --file "$C";          ok "non-numeric judge-backed rejected" "$?" "2"
run --coverage-pct 101 --file "$C";          ok "coverage-pct above 100 rejected" "$?" "2"
run --coverage-pct 3x --file "$C";           ok "non-numeric coverage-pct rejected" "$?" "2"
run --entries -1 --file "$C";                ok "negative entries rejected" "$?" "2"
run --file "$C";                             ok "no setter flags rejected" "$?" "2"
run --frobnicate --file "$C";                ok "unknown flag rejected" "$?" "2"
ok "rejections leave contract untouched" "$before" "$(cat "$C")"

# 2. Missing or unparseable contracts fail without writing.
run --memory-bootstrap --file "$D/absent.json"; ok "missing contract fails" "$?" "1"
printf 'not json' > "$D/bad.json"
run --memory-bootstrap --file "$D/bad.json";    ok "unparseable contract fails" "$?" "1"

# 3. Memory bootstrap stamp on a template copy.
C="$(new_contract)"
run --memory-bootstrap --file "$C"
ok "memory bootstrap applied" "$?" "0"
ok "memory_bootstrap.at is ISO-8601 UTC" \
  "$(printf '%s' "$(jq -r '.governance.memory_bootstrap.at' "$C")" | grep -cE '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$')" "1"

# 4. Coverage math: derived coverage_pct floors, explicit wins, entries gate.
C="$(new_contract)"
run --judge-backed 2 --entries 4 --file "$C"
ok "coverage 2 of 4" "$(jq -r '.governance.judge_coverage.coverage_pct' "$C")" "50"
C="$(new_contract)"
run --judge-backed 1 --entries 3 --file "$C"
ok "coverage floors to 33" "$(jq -r '.governance.judge_coverage.coverage_pct' "$C")" "33"
C="$(new_contract)"
run --judge-backed 3 --entries 4 --coverage-pct 90 --file "$C"
ok "explicit coverage wins" "$(jq -r '.governance.judge_coverage.coverage_pct' "$C")" "90"
C="$(new_contract)"
run --judge-backed 3 --file "$C"
ok "zero entries leaves coverage untouched" "$(jq -r '.governance.judge_coverage.coverage_pct' "$C")" "0"
C="$(new_contract)"
run --judge-backed 5 --file "$C"
run --entries 10 --file "$C"
ok "derivation uses stored judge_backed" "$(jq -r '.governance.judge_coverage.coverage_pct' "$C")" "50"
C="$(new_contract)"
run --human-override --file "$C"
ok "human override set" "$(jq -r '.governance.judge_coverage.human_override' "$C")" "1"
ok "human override run applied" "$(jq -r '.governance.judge_coverage.judge_backed' "$C")" "0"

# 5. Repeated invocation is safe: parses, last write wins, receipt survives.
C="$(new_contract)"
run --memory-bootstrap --file "$C"
run --judge-backed 1 --entries 2 --file "$C"
run --judge-backed 2 --entries 2 --file "$C"
ok "repeated invocation parses" "$(yesno jq -e . "$C")" "yes"
ok "repeated invocation last-write-wins" "$(jq -r '.governance.judge_coverage.judge_backed' "$C")" "2"
ok "receipt survives repeats" "$(jq -r '.governance.memory_bootstrap.at | length > 0' "$C")" "true"

# 6. Atomic write: staged temp beside the target, no litter, lock released.
C="$(new_contract)"
bash "$S" --verbose --memory-bootstrap --file "$C" 2>"$D/err"; rc=$?
ok "verbose run applied" "$rc" "0"
ok "verbose stderr alive" "$(grep -q 'record-evidence' "$D/err" && echo yes || echo no)" "yes"
ok "no temp litter" "$(find "$D" -name 'contract.json.??????' | wc -l | tr -d ' ')" "0"
run --judge-backed 1 --file "$C"; ok "lock released for rerun" "$?" "0"
if command -v flock >/dev/null 2>&1; then
  for i in 1 2 3 4; do run --judge-backed 7 --entries 10 --file "$C" & done
  wait
  ok "parallel writers leave valid JSON" "$(yesno jq -e . "$C")" "yes"
  ok "parallel writers agree on judge_backed" "$(jq -r '.governance.judge_coverage.judge_backed' "$C")" "7"
  ok "parallel writers agree on coverage" "$(jq -r '.governance.judge_coverage.coverage_pct' "$C")" "70"
else
  echo "SKIP parallel writers (flock unavailable)"
fi

# 7. Audit trail: record-evidence appends a chained record; the controller's
#    chain verification and the pre_completion evidence gate both hold.
export AUDIT_FILE="$D/audit-session/workflow-audit.jsonl"
export CONTRACT_FILE="$D/contract.json"
export RULES_FILE
C="$(new_contract)"
bash "$CTRL" post_shell --tool read --target /tmp/t49-probe >/dev/null 2>&1
run --memory-bootstrap --judge-backed 2 --entries 2 --file "$C"
ok "evidence run applied under audit" "$?" "0"
ok "audit chain intact after record-evidence" "$(bash "$CTRL" --verify-chain 2>/dev/null)" "OK"
out="$(bash "$CTRL" pre_completion --agent learner 2>&1 || true)"
ok "pre_completion still denies on empty ledger" "$(printf '%s' "$out" | grep -c 'incomplete evidence')" "1"
ok "memory_bootstrap no longer reported missing" "$(printf '%s' "$out" | grep -c 'memory_bootstrap')" "0"
ok "judge_backed no longer reported missing" "$(printf '%s' "$out" | grep -c 'judge_backed_coverage')" "0"

# 8. COMPLETE state: the sanctioned learner lane works and never touches state.
C="$(new_contract)"
jq '.state = "COMPLETE"' "$C" > "$D/c2" && mv "$D/c2" "$C"
run --memory-bootstrap --judge-backed 3 --entries 3 --file "$C"
ok "applies in COMPLETE state" "$?" "0"
ok "COMPLETE state untouched" "$(jq -r '.state' "$C")" "COMPLETE"
ok "COMPLETE evidence set" "$(jq -r '.governance.judge_coverage.judge_backed' "$C")" "3"

# 9. Without --file the contract resolves through lib/paths.sh.
mkdir -p "$D/proj/session"
cp "$TEMPLATE" "$D/proj/session/contract.json"
( cd "$D/proj" && bash "$S" --memory-bootstrap ) >/dev/null 2>&1
ok "resolves contract without --file" "$?" "0"
ok "resolved contract was updated" \
  "$(jq -r '.governance.memory_bootstrap.at | length > 0' "$D/proj/session/contract.json")" "true"

echo "record-evidence: record evidence: $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
