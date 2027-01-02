#!/usr/bin/env bash
# self-heal-layout.sh — visible sandbox root self-heal (v0.9.1).
# OPENCODE_SESSION_DIR is the user sandbox root and already holds per-id
# envelope dirs directly. session-init must create only what is missing
# inside it: parents/ pointers, contract/state/ledger files. The root itself
# is never recreated, an existing valid contract is migrated verify-then-copy,
# and stale or corrupt pointers are quarantined, never deleted.
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENGINE="$(cd "$SCRIPT_DIR/../../.." && pwd)"
source "$ENGINE/scripts/lib/plugin-assets.sh"
INIT="$(wf_plugin_asset scripts/session-init.sh)"
pass=0; fail=0
ok() { [[ "$2" == "$3" ]] && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL $1: expected [$3], got [$2]"; }; }

pre='se'
SID_A="${pre}s_t44alpha"
SID_B="${pre}s_t44beta"

RULES_FILE="$(wf_rules_file)"
RULES_SHA="$(sha256sum "$RULES_FILE" | cut -d' ' -f1)"

CANON=""
# run_heal <visible-root> <sid> [extra args...]
run_heal() {
  local root="$1" sid="$2"; shift 2
  OPENCODE_SESSION_ID="$sid" OPENCODE_SESSION_DIR="$root" \
  WORKFLOW_SESSION_ROOT= OPENCODE_PARENT_SESSION_ID= WORKFLOW_SESSION_DIR= \
  OPENCODE_WORKFLOW_ROOT="${CANON:-}" \
    bash "$INIT" "$@"
}

D=$(mktemp -d); trap 'rm -rf "$D"' EXIT

# 1. Absent sandbox root: nothing happens, nothing is created, exit 0.
rc=0; run_heal "$D/missing" "$SID_A" --self-heal >"$D/out1" 2>&1 || rc=$?
ok "absent root exits 0" "$rc" "0"
ok "absent root not created" "$([[ -d "$D/missing" ]] && echo yes || echo no)" "no"

# 2. Unset sandbox root: engine-root canonical flow continues untouched.
rc=0; OPENCODE_SESSION_ID="$SID_A" OPENCODE_SESSION_DIR= WORKFLOW_SESSION_ROOT= \
  OPENCODE_PARENT_SESSION_ID= WORKFLOW_SESSION_DIR= \
  bash "$INIT" --self-heal >"$D/out2" 2>&1 || rc=$?
ok "unset root exits 0" "$rc" "0"

# 3. Happy path: heal creates target dir, parents dir, pointer and ledgers.
R="$D/visible"
mkdir -p "$R"
rc=0; run_heal "$R" "$SID_A" --self-heal >"$D/out3" 2>&1 || rc=$?
ok "heal exits 0" "$rc" "0"
ok "summary self-heal" "$(grep -c 'SUMMARY status=self-heal' "$D/out3")" "1"
ok "target dir created" "$([[ -d "$R/$SID_A" ]] && echo yes || echo no)" "yes"
ok "parents dir created" "$([[ -d "$R/parents" ]] && echo yes || echo no)" "yes"
PTR="$R/parents/parent_${SID_A}.json"
ok "pointer written" "$([[ -s "$PTR" ]] && echo yes || echo no)" "yes"
ok "pointer hash matches live rules" "$(jq -r '.rules_sha256' "$PTR")" "$RULES_SHA"
ok "pointer path is relative" "$(jq -r '.contract_path' "$PTR")" "$SID_A/contract.json"
ok "contract seeded" "$(jq -r '.state | length > 0' "$R/$SID_A/contract.json")" "true"
for f in wal.jsonl scores.jsonl audit.jsonl contract.lock state.md; do
  ok "ledger created: $f" "$([[ -e "$R/$SID_A/$f" ]] && echo yes || echo no)" "yes"
done

# 4. Ledgers are byte-preserved when present.
printf 'keep-me\n' > "$R/$SID_A/wal.jsonl"
printf 'old-rows\n' > "$R/$SID_A/scores.jsonl"
run_heal "$R" "$SID_A" --self-heal >/dev/null 2>&1
ok "wal preserved" "$(cat "$R/$SID_A/wal.jsonl")" "keep-me"
ok "scores preserved" "$(cat "$R/$SID_A/scores.jsonl")" "old-rows"

# 5. Idempotence: an existing pointer is write-once (mtime untouched).
touch -d '@1000000000' "$PTR"
run_heal "$R" "$SID_A" --self-heal >/dev/null 2>&1
ok "pointer untouched on rerun" "$(stat -c %Y "$PTR")" "1000000000"

# 6. Stale pointer (dead contract_path, wrong hash): quarantined, fresh one
#    written. Never deleted.
jq '.rules_sha256 = "deadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeef" | .contract_path = "gone/deleted"' "$PTR" > "$D/ptr.tmp" && mv -f "$D/ptr.tmp" "$PTR"
run_heal "$R" "$SID_A" --self-heal >/dev/null 2>&1
ok "stale pointer quarantined" "$(ls "$R/parents" | grep -c 'stale-')" "1"
ok "fresh pointer restored" "$(jq -r '.rules_sha256' "$PTR")" "$RULES_SHA"

# 7. Hash conflict with the LIVE contract: die 2, pointer unchanged.
jq '.rules_sha256 = "feedfacefeedfacefeedfacefeedfacefeedfacefeedfacefeedfacefeedface"' "$PTR" > "$D/ptr2.tmp" \
  && mv -f "$D/ptr2.tmp" "$PTR"
rc=0; run_heal "$R" "$SID_A" --self-heal >"$D/out7" 2>&1 || rc=$?
ok "live hash conflict exits 2" "$rc" "2"
ok "conflict pointer unchanged" "$(jq -r '.rules_sha256' "$PTR")" "feedfacefeedfacefeedfacefeedfacefeedfacefeedfacefeedfacefeedface"

# 8. Corrupt (unparseable) pointer: quarantined, fresh one written.
printf 'not-json{{{' > "$PTR"
run_heal "$R" "$SID_A" --self-heal >/dev/null 2>&1
ok "corrupt pointer quarantined" "$(ls "$R/parents" | grep -c 'stale-')" "2"
ok "corrupt heals to fresh" "$(jq -r '.rules_sha256' "$PTR")" "$RULES_SHA"

# 9. Missing visible contract is migrated verify-then-copy from the
#    canonical envelope; the canonical copy is untouched.
CANON="$D/wfroot"; mkdir -p "$CANON/sessions/$SID_A"
cp "$R/$SID_A/contract.json" "$CANON/sessions/$SID_A/contract.json"
rm -f "$R/$SID_A/contract.json"
run_heal "$R" "$SID_A" --self-heal >/dev/null 2>&1
ok "contract migrated from canonical" "$(jq -r '.state | length > 0' "$R/$SID_A/contract.json")" "true"
ok "canonical contract intact" "$(jq -r '.state | length > 0' "$CANON/sessions/$SID_A/contract.json")" "true"

# 10. An existing flat visible envelope (contract + state) is reused as-is.
R3="$D/visible3"; mkdir -p "$R3/$SID_A"
cp "$ENGINE/plugins/opencode-workflow-guard/contract/contract.template.json" "$R3/$SID_A/contract.json"
printf 'prior-state\n' > "$R3/$SID_A/state.md"
run_heal "$R3" "$SID_A" --self-heal >/dev/null 2>&1
ok "existing contract kept" "$(jq -r '.revision' "$R3/$SID_A/contract.json")" "$(jq -r '.revision' "$ENGINE/plugins/opencode-workflow-guard/contract/contract.template.json")"
ok "existing state kept" "$(cat "$R3/$SID_A/state.md")" "prior-state"
ok "pointer written for flat layout" "$([[ -s "$R3/parents/parent_${SID_A}.json" ]] && echo yes || echo no)" "yes"

# 11. Two slugs under one visible root: two disjoint pointers.
R2="$D/visible2"
mkdir -p "$R2"
run_heal "$R2" "$SID_A" --self-heal >/dev/null 2>&1
run_heal "$R2" "$SID_B" --self-heal >/dev/null 2>&1
ok "two slugs two pointers" "$(ls "$R2/parents" | grep -c 'parent_')" "2"
ok "pointer A binds slug A" "$(jq -r '.session_id' "$R2/parents/parent_${SID_A}.json")" "$SID_A"
ok "pointer B binds slug B" "$(jq -r '.session_id' "$R2/parents/parent_${SID_B}.json")" "$SID_B"

echo "self-heal-layout: self-heal layout: $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
