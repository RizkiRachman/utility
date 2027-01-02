#!/usr/bin/env bash
# transition-state-sync.sh - same-state retries are idempotent and
# successful transitions keep the contract and state.md in sync.
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENGINE="$(cd "$SCRIPT_DIR/../../.." && pwd)"
source "$ENGINE/scripts/lib/plugin-assets.sh"
TRANS="$(wf_plugin_asset scripts/transition.sh)"
CTRL="$(wf_plugin_asset scripts/workflow-controller.sh)"
MATCH="$(wf_plugin_asset lib/guard-matcher.sh)"
D=$(mktemp -d); trap 'rm -rf "$D"' EXIT
pass=0; fail=0
ok() { [[ "$2" == "$3" ]] && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL $1: expected [$3], got [$2]"; }; }

mkdir -p "$D"
cp "$ENGINE/plugins/opencode-workflow-guard/contract/contract.template.json" "$D/contract.json"
cp "$ENGINE/plugins/opencode-workflow-guard/contract/state.template.md" "$D/state.md"
cp "$(wf_rules_file)" "$D/rules.json"
python3 - "$D/contract.json" <<'PY'
import json
import sys

path = sys.argv[1]
with open(path, "r", encoding="utf-8") as handle:
    contract = json.load(handle)
contract["session_bootstrap"] = {
    "at": "2026-12-30T00:00:00Z",
    "ses_id": "ses_t54",
    "parent_id": None,
    "dir": sys.argv[1].rsplit("/", 1)[0],
    "files_copied": [],
    "engine_version": "0.8.2",
}
contract["governance"]["memory_bootstrap"]["at"] = "2026-12-30T00:00:00Z"
with open(path, "w", encoding="utf-8") as handle:
    json.dump(contract, handle)
PY
export CONTRACT_FILE="$D/contract.json" AUDIT_FILE="$D/audit.jsonl" RULES_FILE="$D/rules.json"
export OPENCODE_SESSION_ID="ses_t54"
printf '{"ts":"2026-12-30T00:00:00Z","op":"guard_armed","pid":1,"session_id":"ses_t54"}\n' > "$D/audit.jsonl"

grep -q 'WF_OUTCOME_ALREADY_AT_STATE="ALREADY_AT_STATE"' "$MATCH" && ok "outcome constant" "yes" "yes"

bash "$TRANS" --to PLAN --agent orchestrator --evidence "file:$D/state.md" >/dev/null 2>&1
ok "first transition exit" "$?" "0"
ok "contract state updated" "$(jq -r '.state' "$D/contract.json")" "PLAN"
ok "revision incremented" "$(jq -r '.revision' "$D/contract.json")" "2"
ok "state log current focus" "$(grep -c 'State: \*\*PLAN\*\*' "$D/state.md")" "1"
ok "state log transition row" "$(grep -c 'Transition INIT -> PLAN' "$D/state.md")" "1"

before=$(jq -r '.revision' "$D/contract.json")
out=$(bash "$TRANS" --to PLAN --agent orchestrator --evidence "file:$D/state.md" 2>&1)
rc=$?
ok "same-state exit" "$rc" "0"
ok "same-state outcome" "$(printf '%s' "$out" | grep -c 'ALREADY_AT_STATE')" "1"
ok "same-state revision unchanged" "$(jq -r '.revision' "$D/contract.json")" "$before"
ok "same-state journal unchanged" "$(test -f "$D/journal.jsonl" && wc -l < "$D/journal.jsonl" | tr -d ' ')" "2"

echo "transition-state-sync: transition state sync: $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
