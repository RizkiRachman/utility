#!/usr/bin/env bash
# T32-session-isolation.sh — G0 session-isolation guard end-to-end.
# Covers: fresh init (4 files + receipt), idempotent rerun, partial resume,
# corrupt envelope refusal (exit 2, never repaired), parent/child nesting +
# orphan rejection, unsanitized id rejection, explicit --session-dir
# override, rules.json enforcement.session_isolation, controller receipt
# gates (deny past INIT without receipt, allow with it), concurrent init
# safety (two guards, one dir: both succeed, files intact).
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENGINE="$(cd "$SCRIPT_DIR/../.." && pwd)"
G="$ENGINE/scripts/session-isolation-guard.sh"
C="$ENGINE/scripts/workflow-controller.sh"
pass=0; fail=0
ok() { [[ "$2" == "$3" ]] && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL $1: expected [$3], got [$2]"; }; }
expect_exit() {
  local want="$1" label="$2"; shift 2
  "$@" >/dev/null 2>&1
  ok "$label" "$?" "$want"
}

D=$(mktemp -d); trap 'rm -rf "$D"' EXIT
ROOT="$D/root"

# 1. Fresh init: 4 template files + stamped receipt.
OPENCODE_SESSION_ID=ses_alpha WORKFLOW_SESSION_ROOT="$ROOT" bash "$G" >/dev/null 2>&1
for f in contract.json contract.schema.json state.md rules.json; do
  ok "fresh init file $f" "$([[ -f "$ROOT/ses_alpha/$f" ]] && echo yes || echo no)" yes
done
ok "fresh receipt ses_id"   "$(jq -r '.session_bootstrap.ses_id // empty' "$ROOT/ses_alpha/contract.json")" ses_alpha
ok "fresh receipt parent"   "$(jq -r '.session_bootstrap.parent_id // "null"' "$ROOT/ses_alpha/contract.json")" null
ok "fresh receipt files"    "$(jq '.session_bootstrap.files_copied | length' "$ROOT/ses_alpha/contract.json")" 4
ok "fresh receipt dir"      "$(jq -r '.session_bootstrap.dir' "$ROOT/ses_alpha/contract.json")" "$ROOT/ses_alpha"
ok "fresh engine_version"   "$(jq -r '.session_bootstrap.engine_version | length > 0' "$ROOT/ses_alpha/contract.json")" true

# 2. Idempotent rerun: no copies, only `at` refreshed.
before_at=$(jq -r '.session_bootstrap.at' "$ROOT/ses_alpha/contract.json")
sleep 1
out=$(OPENCODE_SESSION_ID=ses_alpha WORKFLOW_SESSION_ROOT="$ROOT" bash "$G" 2>/dev/null)
ok "rerun exit" "$?" 0
ok "rerun copied none"   "$(echo "$out" | grep -o 'receipt=updated')" "receipt=updated"
ok "rerun files intact"  "$(jq '.session_bootstrap.files_copied | length' "$ROOT/ses_alpha/contract.json")" 4
ok "rerun at refreshed"  "$([[ "$(jq -r '.session_bootstrap.at' "$ROOT/ses_alpha/contract.json")" != "$before_at" ]] && echo yes || echo no)" yes

# 3. Partial resume: one file deleted -> only it is copied back.
rm "$ROOT/ses_alpha/state.md"
out=$(OPENCODE_SESSION_ID=ses_alpha WORKFLOW_SESSION_ROOT="$ROOT" bash "$G" 2>/dev/null)
ok "resume copies only missing" "$(echo "$out" | grep -c 'copied: state.md')" 1
ok "resume file back" "$([[ -f "$ROOT/ses_alpha/state.md" ]] && echo yes || echo no)" yes
ok "resume contract untouched" "$(jq -r '.session_bootstrap.ses_id' "$ROOT/ses_alpha/contract.json")" ses_alpha

# 4. Corrupt envelope: exit 2, never auto-repaired.
mkdir -p "$ROOT/ses_corrupt"
printf 'not json {' > "$ROOT/ses_corrupt/contract.json"
expect_exit 2 "corrupt envelope exit" env OPENCODE_SESSION_ID=ses_corrupt WORKFLOW_SESSION_ROOT="$ROOT" bash "$G"
ok "corrupt envelope untouched" "$(head -c 10 "$ROOT/ses_corrupt/contract.json")" "not json {"

# 5. Parent/child nesting + orphan rejection.
OPENCODE_SESSION_ID=ses_kid OPENCODE_PARENT_SESSION_ID=ses_dad WORKFLOW_SESSION_ROOT="$ROOT" bash "$G" >/dev/null 2>&1
ok "nested dir"      "$([[ -f "$ROOT/ses_dad/ses_kid/contract.json" ]] && echo yes || echo no)" yes
ok "nested receipt parent" "$(jq -r '.session_bootstrap.parent_id' "$ROOT/ses_dad/ses_kid/contract.json")" ses_dad
mkdir -p "$D/elsewhere"
expect_exit 2 "orphan rejected" env OPENCODE_SESSION_ID=ses_wander OPENCODE_PARENT_SESSION_ID=ses_dad WORKFLOW_SESSION_ROOT="$ROOT" bash "$G" --session-dir "$D/elsewhere/x"

# 6. Unsanitized ids: traversal, absolute, slashes, dot-dot, bad chars.
expect_exit 2 "traversal id"      env OPENCODE_SESSION_ID="../evil" WORKFLOW_SESSION_ROOT="$ROOT" bash "$G"
expect_exit 2 "absolute id"       env OPENCODE_SESSION_ID="/abs/path" WORKFLOW_SESSION_ROOT="$ROOT" bash "$G"
expect_exit 2 "slash id"          env OPENCODE_SESSION_ID="a/b" WORKFLOW_SESSION_ROOT="$ROOT" bash "$G"
expect_exit 2 "dotdot id"         env OPENCODE_SESSION_ID=".." WORKFLOW_SESSION_ROOT="$ROOT" bash "$G"
expect_exit 2 "bad-chars id"      env OPENCODE_SESSION_ID="sess;ion" WORKFLOW_SESSION_ROOT="$ROOT" bash "$G"
expect_exit 2 "unsanitized parent" env OPENCODE_SESSION_ID=ses_ok OPENCODE_PARENT_SESSION_ID="../dad" WORKFLOW_SESSION_ROOT="$ROOT" bash "$G"
expect_exit 2 "missing id"        env -u OPENCODE_SESSION_ID WORKFLOW_SESSION_ROOT="$ROOT" bash "$G"

# 7. Explicit --session-dir override (no parent: free choice) and
#    WORKFLOW_SESSION_DIR env (flag wins over env).
OPENCODE_SESSION_ID=ses_custom WORKFLOW_SESSION_ROOT="$ROOT" bash "$G" --session-dir "$D/custom" >/dev/null 2>&1
ok "explicit flag dir" "$([[ -f "$D/custom/contract.json" ]] && echo yes || echo no)" yes
mkdir -p "$D/env-dir"
OPENCODE_SESSION_ID=ses_envdir WORKFLOW_SESSION_ROOT="$ROOT" WORKFLOW_SESSION_DIR="$D/env-dir" bash "$G" --session-dir "$D/flag-dir" >/dev/null 2>&1
ok "flag wins over env" "$([[ -f "$D/flag-dir/contract.json" && ! -d "$D/env-dir/ses_envdir" ]] && echo yes || echo no)" yes

# 8. rules.json carries enforcement.session_isolation.
ok "rules session_isolation mandatory" "$(jq -r '.enforcement.session_isolation.mandatory' "$ENGINE/rules/rules.json")" true
ok "rules run_before any_delegation" "$(jq -r '.enforcement.session_isolation.run_before | index("any_delegation") != null' "$ENGINE/rules/rules.json")" true
ok "rules resume_policy" "$(jq -r '.enforcement.session_isolation.resume_policy' "$ENGINE/rules/rules.json")" verify_then_copy_never_overwrite
ok "rules templates count" "$(jq '.enforcement.session_isolation.templates | length' "$ENGINE/rules/rules.json")" 4

# 9. Controller receipt gates: deny past INIT without receipt, allow with it.
SD="$D/gated"; mkdir -p "$SD"
cp "$ENGINE/contract/contract.template.json" "$SD/contract.json"
cp "$ENGINE/rules/rules.json" "$SD/rules.json"
export CONTRACT_FILE="$SD/contract.json" AUDIT_FILE="$SD/audit.jsonl" RULES_FILE="$SD/rules.json"
jq --arg d "$SD" '.state = "EXECUTE"' "$SD/contract.json" > "$SD/c.new" && mv "$SD/c.new" "$SD/contract.json"
bash "$C" pre_delegation --agent developer --attempt-hash 1111111111111111111111111111111111111111111111111111111111111111 >/dev/null 2>&1
ok "delegation denied without receipt" "$?" 1
bash "$C" pre_tool_action --tool edit --target "$SD/notes.md" >/dev/null 2>&1
ok "tool action denied without receipt" "$?" 1
ok "deny reason code" "$(grep -c 'WF_SESSION_BOOTSTRAP_MISSING' "$SD/audit.jsonl" | tail -1)" 2
ok "deny audited on pre_delegation" "$(grep 'WF_SESSION_BOOTSTRAP_MISSING' "$SD/audit.jsonl" | grep -c 'pre_delegation')" 1
ok "deny audited on pre_tool_action" "$(grep 'WF_SESSION_BOOTSTRAP_MISSING' "$SD/audit.jsonl" | grep -c 'pre_tool_action')" 1
jq --arg d "$SD" '.session_bootstrap = {at: "2026-01-01T00:00:00Z", ses_id: "t32-ses", parent_id: null, dir: $d, files_copied: [], engine_version: "0"}' \
  "$SD/contract.json" > "$SD/c.new" && mv "$SD/c.new" "$SD/contract.json"
bash "$C" pre_delegation --agent developer --attempt-hash 2222222222222222222222222222222222222222222222222222222222222222 >/dev/null 2>&1
ok "delegation allowed with receipt" "$?" 0
bash "$C" pre_tool_action --tool edit --target "$SD/notes.md" >/dev/null 2>&1
ok "tool action allowed with receipt" "$?" 0
# INIT stays exempt (fresh template fixtures bootstrap later).
jq '.state = "INIT" | del(.session_bootstrap)' "$SD/contract.json" > "$SD/c.new" && mv "$SD/c.new" "$SD/contract.json"
bash "$C" pre_tool_action --tool edit --target "$SD/notes.md" >/dev/null 2>&1
ok "INIT exempt from receipt gate" "$?" 0

# 10. Concurrent-init safety: two guards on the same new dir both succeed.
RACE="$D/race"
OPENCODE_SESSION_ID=ses_race WORKFLOW_SESSION_ROOT="$ROOT" WORKFLOW_SESSION_DIR="$RACE" bash "$G" >/dev/null 2>&1 &
P1=$!
OPENCODE_SESSION_ID=ses_race WORKFLOW_SESSION_ROOT="$ROOT" WORKFLOW_SESSION_DIR="$RACE" bash "$G" >/dev/null 2>&1 &
P2=$!
wait $P1; ok "concurrent guard 1 exit" "$?" 0
wait $P2; ok "concurrent guard 2 exit" "$?" 0
python3 -m json.tool "$RACE/contract.json" >/dev/null 2>&1
ok "concurrent envelope parses" "$?" 0
ok "concurrent files intact" "$(for f in contract.json contract.schema.json state.md rules.json; do [[ -f "$RACE/$f" ]] || echo missing; done | wc -l | tr -d ' ')" 0

echo "T32 session isolation: $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
