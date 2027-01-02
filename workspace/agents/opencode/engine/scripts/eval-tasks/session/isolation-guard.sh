#!/usr/bin/env bash
# isolation-guard.sh — G0 session-isolation guard end-to-end.
# Covers: fresh init (4 files + receipt), idempotent rerun, partial resume,
# corrupt envelope refusal (exit 2, never repaired), parent/child contract nesting +
# orphan rejection, unsanitized id rejection, explicit --session-dir
# override, rules.json enforcement.session_isolation, controller receipt
# gates (deny past INIT without receipt, allow with it), concurrent init
# safety (two guards, one dir: both succeed, files intact), ses-id mismatch
# rerun (exit 2, receipt byte-identical), full pre-existing templates
# (files_copied == []), id length cap, sanitize-before-API ordering,
# --json escaping of quoted dir values.
set -uo pipefail
# Harness hygiene: the deployed entrypoint exports WORKFLOW_SESSION_DIR/ROOT.
# These cases drive the guard with explicit per-case env prefixes; ambient
# values would redirect every envelope write to the container's shared dir.
unset OPENCODE_SESSION_ID OPENCODE_PARENT_SESSION_ID WORKFLOW_SESSION_DIR \
      WORKFLOW_SESSION_ROOT WORKFLOW_SANDBOX_ROOT OPENCODE_WORKSPACE \
      CONTRACT_FILE AUDIT_FILE RULES_FILE 2>/dev/null || true
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENGINE="$(cd "$SCRIPT_DIR/../../.." && pwd)"
source "$ENGINE/scripts/lib/plugin-assets.sh"
G="$(wf_plugin_asset scripts/session-isolation-guard.sh)"
C="$(wf_plugin_asset scripts/workflow-controller.sh)"
pass=0; fail=0
ok() { [[ "$2" == "$3" ]] && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL $1: expected [$3], got [$2]"; }; }
expect_exit() {
  local want="$1" label="$2"; shift 2
  "$@" >/dev/null 2>&1
  ok "$label" "$?" "$want"
}

D=$(mktemp -d); trap 'rm -rf "$D"' EXIT
ROOT="$D/root"
WORKSPACE="$D/workspace"
mkdir -p "$WORKSPACE"
WORKSPACE="$(cd "$WORKSPACE" && pwd -P)"
export OPENCODE_WORKSPACE="$WORKSPACE"
export OPENCODE_SANDBOX_ROOT="$D/incorrect-sandbox-root"
export WORKFLOW_SANDBOX_ROOT="$D/legacy-sandbox-root"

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
ok "fresh sandbox is directly under workspace" "$([[ -f "$WORKSPACE/ses_alpha/.session-owner" ]] && echo yes || echo no)" yes
ok "fresh sandbox owner id" "$(grep -Fx 'session_id=ses_alpha' "$WORKSPACE/ses_alpha/.session-owner" | wc -l | tr -d ' ')" 1
ok "fresh sandbox path in json" "$(OPENCODE_SESSION_ID=ses_json WORKFLOW_SESSION_ROOT="$ROOT" bash "$G" --json | jq -r '.sandbox_dir' 2>/dev/null)" "$WORKSPACE/ses_json"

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
ok "child sandbox nested under parent" "$([[ -f "$WORKSPACE/ses_dad/ses_kid/.session-owner" ]] && echo yes || echo no)" yes
ok "parent contract exists" "$([[ -f "$ROOT/ses_dad/contract.json" ]] && echo yes || echo no)" yes
ok "parent receipt stamped" "$(jq -r '.session_bootstrap.ses_id' "$ROOT/ses_dad/contract.json")" ses_dad
ok "parent contract role" "$(jq -r '.session.session_type' "$ROOT/ses_dad/contract.json")" parent
ok "parent registers child" "$(jq -r '.session.children | index("ses_kid") != null' "$ROOT/ses_dad/contract.json")" true
ok "child contract role" "$(jq -r '.session.session_type' "$ROOT/ses_dad/ses_kid/contract.json")" child
ok "child contract id" "$(jq -r '.session.session_id' "$ROOT/ses_dad/ses_kid/contract.json")" ses_kid
OPENCODE_SESSION_ID=ses_kid OPENCODE_PARENT_SESSION_ID=ses_dad WORKFLOW_SESSION_ROOT="$ROOT" bash "$G" >/dev/null 2>&1
ok "nested rerun succeeds" "$?" 0
ok "parent child registration is unique" "$(jq '[.session.children[] | select(. == "ses_kid")] | length' "$ROOT/ses_dad/contract.json")" 1
OPENCODE_SESSION_ID=ses_dad WORKFLOW_SESSION_ROOT="$ROOT" bash "$G" >/dev/null 2>&1
ok "parent session rerun succeeds" "$?" 0
ok "parent role preserved on rerun" "$(jq -r '.session.session_type' "$ROOT/ses_dad/contract.json")" parent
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
ok "rules session_isolation mandatory" "$(jq -r '.enforcement.session_isolation.mandatory' "$(wf_rules_file)")" true
ok "rules run_before any_delegation" "$(jq -r '.enforcement.session_isolation.run_before | index("any_delegation") != null' "$(wf_rules_file)")" true
ok "rules resume_policy" "$(jq -r '.enforcement.session_isolation.resume_policy' "$(wf_rules_file)")" verify_then_copy_never_overwrite
ok "rules templates count" "$(jq '.enforcement.session_isolation.templates | length' "$(wf_rules_file)")" 4

# 9. Controller receipt gates: deny past INIT without receipt, allow with it.
SD="$D/gated"; mkdir -p "$SD"
cp "$ENGINE/plugins/opencode-workflow-guard/contract/contract.template.json" "$SD/contract.json"
cp "$(wf_rules_file)" "$SD/rules.json"
export CONTRACT_FILE="$SD/contract.json" AUDIT_FILE="$SD/audit.jsonl" RULES_FILE="$SD/rules.json"
jq --arg d "$SD" '.state = "EXECUTE"' "$SD/contract.json" > "$SD/c.new" && mv "$SD/c.new" "$SD/contract.json"
bash "$C" pre_delegation --agent developer --attempt-hash 1111111111111111111111111111111111111111111111111111111111111111 >/dev/null 2>&1
ok "delegation denied without receipt" "$?" 1
bash "$C" pre_tool_action --tool edit --target "$SD/notes.md" >/dev/null 2>&1
ok "tool action denied without receipt" "$?" 1
ok "deny reason code" "$(grep -c 'WF_SESSION_BOOTSTRAP_MISSING' "$SD/audit.jsonl" | tail -1)" 2
ok "deny audited on pre_delegation" "$(grep 'WF_SESSION_BOOTSTRAP_MISSING' "$SD/audit.jsonl" | grep -c 'pre_delegation')" 1
ok "deny audited on pre_tool_action" "$(grep 'WF_SESSION_BOOTSTRAP_MISSING' "$SD/audit.jsonl" | grep -c 'pre_tool_action')" 1
jq --arg d "$SD" '.session_bootstrap = {at: "2026-01-01T00:00:00Z", ses_id: "t32-ses", parent_id: null, dir: $d, files_copied: [], engine_version: "0"} | .governance.memory_bootstrap.at = "2026-01-01T00:00:00Z"' \
  "$SD/contract.json" > "$SD/c.new" && mv "$SD/c.new" "$SD/contract.json"
bash "$C" pre_delegation --agent developer --attempt-hash 2222222222222222222222222222222222222222222222222222222222222222 >/dev/null 2>&1
ok "delegation allowed with receipt" "$?" 0
bash "$C" pre_tool_action --tool edit --target "$SD/notes.md" >/dev/null 2>&1
ok "tool action allowed with receipt" "$?" 0
# INIT stays exempt from the session receipt for reads, but not from the
# execution-only host write gate.
jq '.state = "INIT" | del(.session_bootstrap)' "$SD/contract.json" > "$SD/c.new" && mv "$SD/c.new" "$SD/contract.json"
bash "$C" pre_tool_action --tool read --target "$SD/notes.md" >/dev/null 2>&1
ok "INIT read exempt from receipt gate" "$?" 0
bash "$C" pre_tool_action --tool edit --target "$SD/notes.md" >/dev/null 2>&1
ok "INIT write denied before EXECUTE" "$?" 1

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

# 11. Session-id mismatch rerun: exit 2 fail-closed, receipt byte-identical.
OPENCODE_SESSION_ID=ses_owner WORKFLOW_SESSION_ROOT="$ROOT" bash "$G" >/dev/null 2>&1
H1=$(sha256sum "$ROOT/ses_owner/contract.json" | cut -d' ' -f1)
expect_exit 2 "mismatch rerun exit" env OPENCODE_SESSION_ID=ses_invader WORKFLOW_SESSION_DIR="$ROOT/ses_owner" bash "$G"
H2=$(sha256sum "$ROOT/ses_owner/contract.json" | cut -d' ' -f1)
ok "mismatch receipt byte-identical" "$H2" "$H1"

# 12. Full pre-existing templates: receipt stamps with files_copied == [].
FULL="$D/ses_full"; mkdir -p "$FULL"
cp "$ENGINE/plugins/opencode-workflow-guard/contract/contract.template.json" "$FULL/contract.json"
cp "$ENGINE/plugins/opencode-workflow-guard/contract/contract.schema.json" "$FULL/contract.schema.json"
cp "$ENGINE/plugins/opencode-workflow-guard/contract/state.template.md" "$FULL/state.md"
cp "$(wf_rules_file)" "$FULL/rules.json"
OPENCODE_SESSION_ID=ses_full WORKFLOW_SESSION_ROOT="$ROOT" WORKFLOW_SESSION_DIR="$FULL" bash "$G" >/dev/null 2>&1
ok "full pre-existing exit" "$?" 0
ok "files_copied empty array" "$(jq -c '.session_bootstrap.files_copied' "$FULL/contract.json")" "[]"
ok "receipt stamped despite no copies" "$(jq -r '.session_bootstrap.ses_id' "$FULL/contract.json")" ses_full

# 13. Length cap: 129 chars exit 2, 128 chars fine.
LONG_ID="$(printf 'a%.0s' $(seq 1 129))"
expect_exit 2 "129-char id rejected" env OPENCODE_SESSION_ID="$LONG_ID" WORKFLOW_SESSION_ROOT="$ROOT" bash "$G"
OK128="$(printf 'b%.0s' $(seq 1 128))"
OPENCODE_SESSION_ID="$OK128" WORKFLOW_SESSION_ROOT="$ROOT" bash "$G" >/dev/null 2>&1
ok "128-char id accepted" "$?" 0

# 14. Sanitize-before-API ordering: an unsanitized id never reaches the API.
APILOG="$D/api-requests.log"; : > "$APILOG"
python3 -c '
import sys, http.server, socketserver
port, log = int(sys.argv[1]), sys.argv[2]
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        with open(log, "a") as f: f.write(self.path + "\n")
        self.send_response(404); self.end_headers()
    def log_message(self, *a): pass
socketserver.TCPServer.allow_reuse_address = True
with socketserver.TCPServer(("127.0.0.1", port), H) as s: s.serve_forever()
' 4198 "$APILOG" >/dev/null 2>&1 &
SRV=$!
sleep 1
OPENCODE_SESSION_ID="../traversal" OPENCODE_SERVER_URL="http://127.0.0.1:4198" WORKFLOW_SESSION_ROOT="$ROOT" bash "$G" >/dev/null 2>&1
ok "unsanitized id exit 2 before API" "$?" 2
ok "no API hit for unsanitized id" "$(wc -l < "$APILOG" | tr -d ' ')" 0
# Positive control: a sanitized id DOES reach the API (proves the mock works,
# so the zero above means ordering, not a dead server).
OPENCODE_SESSION_ID=ses_apicheck OPENCODE_SERVER_URL="http://127.0.0.1:4198" WORKFLOW_SESSION_ROOT="$ROOT" bash "$G" >/dev/null 2>&1
ok "sanitized id still bootstraps" "$?" 0
sleep 0.3; kill "$SRV" 2>/dev/null; wait "$SRV" 2>/dev/null
ok "sanitized id hit the API" "$(cat "$APILOG")" "/session/ses_apicheck"

# 15. --json escaping: a quoted dir must still produce parseable JSON.
QDIR="$D/quote\"dir"
out=$(OPENCODE_SESSION_ID=ses_json WORKFLOW_SESSION_ROOT="$ROOT" bash "$G" --json --session-dir "$QDIR")
echo "$out" | jq -e . >/dev/null 2>&1
ok "quoted dir --json parses" "$?" 0
ok "quoted dir roundtrip" "$(echo "$out" | jq -r '.dir')" "$QDIR"
ok "quoted dir receipt" "$(jq -r '.session_bootstrap.ses_id' "$QDIR/contract.json")" ses_json

echo "isolation-guard: session isolation: $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
