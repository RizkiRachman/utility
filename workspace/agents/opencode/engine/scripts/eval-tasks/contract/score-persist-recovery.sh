#!/usr/bin/env bash
# score-persist-recovery.sh — regression for two follow-up fixes:
#   1. auto-score.sh --persist-score writes the computed score.* block into
#      the envelope under the same lock as the scores ledger append, so a scored
#      phase never carries score.combined=0 (the deadlock root cause).
#   2. contract-restart.sh skips snapshots that parse but violate the score
#      gate for their state, so recovery cannot restore the same defect twice.
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENGINE="$(cd "$SCRIPT_DIR/../../.." && pwd)"
source "$ENGINE/scripts/lib/plugin-assets.sh"
AS="$(wf_plugin_asset scripts/auto-score.sh)"
RS="$(wf_plugin_asset scripts/contract-restart.sh)"
RULES="$(wf_rules_file)"
TEMPLATE="$ENGINE/plugins/opencode-workflow-guard/contract/contract.template.json"
pass=0; fail=0

# Ambient session/root variables leak foreign envelopes into recovery scans
# and bind the ownership filter to a session the fixtures never carry.
unset WORKFLOW_SESSION_ROOT OPENCODE_SESSION_ID OPENCODE_PARENT_SESSION_ID WORKFLOW_SESSION_DIR CONTRACT_FILE

ok() { [[ "$2" == "$3" ]] && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL $1: expected [$3], got [$2]"; }; }
D=$(mktemp -d); trap 'rm -rf "$D"' EXIT
printf '%s' '{"score":88,"rationale":"fixture judge","missing_items":[],"model":"t46"}' > "$D/judge.json"

ok "auto-score exists" "$(test -f "$AS" && echo yes || echo no)" "yes"
ok "restart script exists" "$(test -f "$RS" && echo yes || echo no)" "yes"

# --- A: --persist-score writes score.* into the envelope ---
A="$D/a"; mkdir -p "$A"
CA="$A/contract.json"
jq '.state="PLAN" | .session.task_id="t46a" | .score.combined=0 | .score.verdict="INIT"' "$TEMPLATE" > "$CA"
before=$(jq -r '.score.combined' "$CA")
bash "$AS" --file "$CA" --rules "$RULES" --phase PLAN --judge-file "$D/judge.json" --persist-score > "$A/out" 2>&1; rc=$?
ok "A rc" "$rc" "0"
ok "A before was zero" "$before" "0"
combined=$(jq -r '.score.combined' "$CA" 2>/dev/null)
ok "A combined nonzero" "$([[ "$combined" -gt 0 ]] && echo yes || echo no)" "yes"
ok "A verdict" "$(jq -r '.score.verdict' "$CA")" "PASS"
ok "A judge score" "$(jq -r '.score.judge.score' "$CA")" "88"
ok "A rules subtotal" "$(jq -r '.score.rules.subtotal' "$CA")" "85"
ok "A ledger written" "$(test -s "$A/scores.jsonl" && echo yes || echo no)" "yes"
ok "A phase stamped" "$(jq -r '.phase' "$A/scores.jsonl")" "PLAN"

# --- B: default scoring does NOT mutate the envelope ---
B="$D/b"; mkdir -p "$B"
CB="$B/contract.json"
jq '.state="PLAN" | .session.task_id="t46b" | .score.combined=0 | .score.verdict="INIT"' "$TEMPLATE" > "$CB"
SHA_B=$(sha256sum "$CB" | cut -d' ' -f1)
bash "$AS" --file "$CB" --rules "$RULES" --phase PLAN --judge-file "$D/judge.json" > "$B/out" 2>&1; rc=$?
ok "B rc" "$rc" "0"
ok "B envelope untouched" "$(sha256sum "$CB" | cut -d' ' -f1)" "$SHA_B"

# --- C: guard rails on --persist-score ---
bash "$AS" --file "$CA" --rules "$RULES" --persist-score > "$D/c1" 2>&1; rc=$?
ok "C requires phase rc" "$rc" "2"
bash "$AS" --file "$CA" --rules "$RULES" --phase PLAN --tier 2 --persist-score > "$D/c2" 2>&1; rc=$?
ok "C rejects tier 2 rc" "$rc" "2"

# --- D: restart skips a newer but schema-invalid snapshot ---
E="$D/e"; mkdir -p "$E/archive"
jq '.state="INIT"' "$TEMPLATE" > "$E/archive/contract.json"
jq '.state="PLAN" | .score.combined=0' "$TEMPLATE" > "$E/contract.json.prev"
printf '%s' '{torn' > "$E/contract.json"
out=$(bash "$RS" --contract "$E/contract.json" --check 2>&1); rc=$?
ok "D check rc" "$rc" "0"
ok "D action" "$(printf '%s' "$out" | jq -r '.action' 2>/dev/null)" "would_restored"
src=$(printf '%s' "$out" | jq -r '.source' 2>/dev/null)
ok "D skipped invalid newer snapshot" "$(case "$src" in *archive*) echo yes ;; *) echo no ;; esac)" "yes"
ok "D not the prev snapshot" "$(case "$src" in *.prev) echo no ;; *) echo yes ;; esac)" "yes"

echo "score-persist-recovery: score persistence and recovery: $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
