#!/usr/bin/env bash
# audit-head-reason-codes.sh - regression gate for the O(1) audit head
# file and the reason-code data file (WP3, shadow-first). Passes only when
# existing behavior is unchanged: the head never denies, the reason data
# never gates, the hash chain verdicts stay identical.
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENGINE="$(cd "$SCRIPT_DIR/../../.." && pwd)"
source "$ENGINE/scripts/lib/plugin-assets.sh"
C="$(wf_plugin_asset scripts/workflow-controller.sh)"
M="$ENGINE/scripts/lib/guard-matcher.sh"
D=$(mktemp -d); trap 'rm -rf "$D"' EXIT
mkdir -p "$D/session"
cp "$ENGINE/plugins/opencode-workflow-guard/contract/contract.template.json" "$D/contract.json"
printf '# STATE\n\n## Current Focus\n\nTest.\n\n## Known Blockers\n\nNone.\n' > "$D/state.md"
export CONTRACT_FILE="$D/contract.json" AUDIT_FILE="$D/audit.jsonl" RULES_FILE="$(wf_rules_file)"
HEAD="$D/audit.jsonl.head"
pass=0; fail=0
ok()  { pass=$((pass+1)); }
bad() { fail=$((fail+1)); echo "FAIL $1"; }
expect_eq() { [[ "$2" == "$3" ]] && ok || bad "$1 (expected $3, got $2)"; }

# 1. audit() creates the head file on first append.
bash "$C" pre_tool_action --tool edit --target "$D/README.md" >/dev/null 2>&1 && ok || bad "controller op 1 failed"
[[ -f "$HEAD" ]] && ok || bad "audit head not created"
expect_eq "head json shape" "1" \
  "$(jq -r 'if (.seq | type) == "number" and (.hash | type) == "string" then 1 else 0 end' "$HEAD" 2>/dev/null)"

# 2. Head seq/hash match the log tail after each append.
bash "$C" post_tool_action --tool edit >/dev/null 2>&1 && ok || bad "controller op 2 failed"
expect_eq "head seq increments" "2" "$(jq -r '.seq' "$HEAD")"
expect_eq "head hash equals log tail hash" "$(tail -n 1 "$D/audit.jsonl" | jq -r '.hash')" "$(jq -r '.hash' "$HEAD")"
expect_eq "head seq equals log line count" "$(wc -l < "$D/audit.jsonl" | tr -d ' ')" "$(jq -r '.seq' "$HEAD")"
bash "$C" pre_tool_action --tool edit --target "$D/other.md" >/dev/null 2>&1
expect_eq "head tracks third append" "3" "$(jq -r '.seq' "$HEAD")"

# 3. Missing head: full-log fallback (legacy behavior); the head is rebuilt
# with a seq counted from the existing lines so legacy logs keep verifying.
rm -f "$HEAD"
bash "$C" post_tool_action --tool edit >/dev/null 2>&1 && ok || bad "op failed without head file"
expect_eq "head seq counted from log" "4" "$(jq -r '.seq' "$HEAD")"

# 4. Corrupted head: stderr warning, operation still allowed (shadow).
printf 'not-json\n' > "$HEAD"
out=$(bash "$C" post_tool_action --tool edit 2>&1); rc=$?
[[ $rc -eq 0 ]] && ok || bad "corrupted head denied (rc $rc)"
printf '%s' "$out" | grep -q "audit head unreadable" && ok || bad "no warning on corrupted head"
expect_eq "head self-heals after corruption" "5" "$(jq -r '.seq' "$HEAD")"

# 5. Disagreeing head: stderr warning, log tail stays authoritative (shadow).
printf '{"seq":99,"hash":"deadbeef"}\n' > "$HEAD"
out=$(bash "$C" post_tool_action --tool edit 2>&1); rc=$?
[[ $rc -eq 0 ]] && ok || bad "disagreeing head denied (rc $rc)"
printf '%s' "$out" | grep -q "disagrees with log tail" && ok || bad "no warning on disagreeing head"
expect_eq "recovered head seq" "6" "$(jq -r '.seq' "$HEAD")"
expect_eq "chain valid after head anomalies" "OK" "$(bash "$C" --verify-chain 2>/dev/null)"

# 6. --verify-chain reports OK on a valid chain.
bash "$C" --verify-chain >/dev/null 2>&1 && ok || bad "verify-chain failed on valid chain"

# 7. --verify-chain detects a reordered log and reports the first broken seq.
n=$(wc -l < "$D/audit.jsonl" | tr -d ' ')
R="$D/reordered.jsonl"
{ head -n $((n - 2)) "$D/audit.jsonl"; tail -n 1 "$D/audit.jsonl"; sed -n "$((n - 1))p" "$D/audit.jsonl"; } > "$R"
out=$(AUDIT_FILE="$R" bash "$C" --verify-chain 2>&1); rc=$?
[[ $rc -ne 0 ]] && ok || bad "reordered log verified OK"
expect_eq "first broken seq reported" "$((n - 1))" "$(printf '%s' "$out" | sed -n 's/.*BROKEN seq=\([0-9]*\).*/\1/p')"

# 8. A legacy prefix without hash fields still verifies.
L="$D/legacy.jsonl"
printf '%s\n' '{"op":"legacy","note":"pre-chain record"}' '{"op":"legacy-2"}' > "$L"
expect_eq "legacy prefix verifies" "OK" "$(AUDIT_FILE="$L" bash "$C" --verify-chain 2>/dev/null)"

# 9. reason-codes.json is valid JSON and covers every wf_reason_code case.
RC="$(wf_reason_codes)"
jq -e . "$RC" >/dev/null 2>&1 && ok || bad "reason-codes.json not valid JSON"
codes=$(sed -n '/^wf_reason_code()/,/^}/p' "$M" | grep -oE '^[[:space:]]*[a-z_]+\)' | tr -d ' )' | sort -u)
[[ -n "$codes" ]] && ok || bad "no reason code cases extracted from matcher"
miss=0
for c in $codes; do
  jq -e --arg c "$c" 'has($c)' "$RC" >/dev/null 2>&1 || { bad "reason-codes.json missing $c"; miss=1; }
done
[[ $miss -eq 0 ]] && ok || true
expect_eq "every reason entry has the four fields" "0" \
  "$(jq '[to_entries[] | select((.value | has("rule") | not) or (.value | has("description") | not) or (.value | has("sanctioned_alternative") | not) or (.value | has("severity") | not))] | length' "$RC")"
expect_eq "no em dashes in reason data" "0" "$(grep -c "$(printf '\xe2\x80\x94')" "$RC")"

# 10. reason_code_doc returns the sanctioned alternative for a known code
# and an empty string for an unknown one.
doc=$(ENGINE_ROOT="$ENGINE" bash -c 'source "$0" >/dev/null 2>&1; reason_code_doc "$1"' "$M" "shell_write")
[[ -n "$doc" ]] && ok || bad "reason_code_doc empty for known code"
expect_eq "doc matches the data file" "$(jq -r '.shell_write.sanctioned_alternative' "$RC")" "$doc"
doc_unknown=$(ENGINE_ROOT="$ENGINE" bash -c 'source "$0" >/dev/null 2>&1; reason_code_doc "$1"' "$M" "no_such_code")
expect_eq "unknown code prints empty" "" "$doc_unknown"

echo "audit-head-reason-codes: audit head + reason codes: $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
