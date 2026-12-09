#!/usr/bin/env bash
# T45-contract-restart.sh - last-line envelope recovery: snapshot restore,
# template restart with identity preservation, restart cap, BLOCKED no-rewind.
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENGINE="$(cd "$SCRIPT_DIR/../.." && pwd)"
RS="$ENGINE/scripts/contract-restart.sh"
REC="$ENGINE/scripts/contract-recover.sh"
pass=0; fail=0
# Test isolation: an ambient WORKFLOW_SESSION_ROOT (e.g. the live engine
# deployment) leaks foreign envelopes into the recovery source scans. Unset
# so fixtures are self-contained. OPENCODE_SESSION_ID likewise binds the
# ses-ownership filter to the ambient session, which fixture ses ids never
# match; both recovery scripts treat a missing id as unfiltered.
unset WORKFLOW_SESSION_ROOT OPENCODE_SESSION_ID OPENCODE_PARENT_SESSION_ID
ok() { [[ "$2" == "$3" ]] && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL $1: expected [$3], got [$2]"; }; }
D=$(mktemp -d); trap 'rm -rf "$D"' EXIT

ok "restart script exists" "$(test -f "$RS" && echo yes || echo no)" "yes"
ok "restart script executable" "$(test -x "$RS" && echo yes || echo no)" "yes"

# --- A: unparseable envelope + valid snapshot -> restored ---
A="$D/a"; mkdir -p "$A"
CA="$A/contract.json"
printf '{"state":"EXECUTE_SCORED","revision":5,"session":{"task_id":"t45a"},"session_bootstrap":{"ses_id":"t45a","parent_id":null}}' > "$CA"
cp "$CA" "$CA.prev"
printf '{"torn' > "$CA"
out=$(CONTRACT_FILE="$CA" bash "$RS" --reason torn --agent orchestrator); rc=$?
ok "A restart rc" "$rc" "0"
ok "A parses" "$(jq -e . "$CA" >/dev/null 2>&1 && echo yes || echo no)" "yes"
ok "A state restored" "$(jq -r '.state' "$CA")" "EXECUTE_SCORED"
ok "A task id" "$(jq -r '.session.task_id' "$CA")" "t45a"
ok "A counter" "$(jq -r '.count' "$A/restart-counter.json")" "1"
ok "A action" "$(printf '%s' "$out" | jq -r '.action' 2>/dev/null)" "restored"
# operation re-executable: the recovered envelope parses for a gate re-run
ok "A re-executable" "$(CONTRACT_FILE="$CA" bash -c 'jq -e .state "$CONTRACT_FILE" >/dev/null 2>&1' && echo yes || echo no)" "yes"

# --- B: unparseable + no snapshot -> INIT restart, identity preserved ---
B="$D/b"; mkdir -p "$B"
CB="$B/contract.json"
printf '{"state":"EXECUTE","session":{"task_id":"t45b","session_bootstrap":{"ses_id":"t45b"' > "$CB"
CONTRACT_FILE="$CB" bash "$RS" --reason torn > "$B/out" 2>&1; rc=$?
ok "B restart rc" "$rc" "0"
ok "B state INIT" "$(jq -r '.state' "$CB")" "INIT"
ok "B task id" "$(jq -r '.session.task_id' "$CB")" "t45b"
ok "B ses id" "$(jq -r '.session_bootstrap.ses_id' "$CB")" "t45b"

# --- C: restart cap -> refused, envelope untouched ---
C="$D/c"; mkdir -p "$C"
CC="$C/contract.json"
printf '{"torn' > "$CC"
printf '{"count":3,"last_at":"x"}' > "$C/restart-counter.json"
SHA_C=$(sha256sum "$CC" | cut -d' ' -f1)
CONTRACT_FILE="$CC" bash "$RS" --reason torn > "$C/out" 2>&1; rc=$?
ok "C cap rc" "$rc" "4"
ok "C code" "$(jq -r '.code' "$C/out" 2>/dev/null)" "restart_limit"
ok "C untouched" "$(sha256sum "$CC" | cut -d' ' -f1)" "$SHA_C"

# --- D: BLOCKED is never rewound ---
Dx="$D/d"; mkdir -p "$Dx"
CD="$Dx/contract.json"
printf '{"state":"BLOCKED","session":{"task_id":"t45d"},"session_bootstrap":{"ses_id":"t45d","parent_id":null}}' > "$CD"
printf '{"state":"EXECUTE_SCORED","revision":1,"session":{"task_id":"old"},"session_bootstrap":{"ses_id":"t45d","parent_id":null}}' > "$CD.prev"
SHA_D=$(sha256sum "$CD" | cut -d' ' -f1)
CONTRACT_FILE="$CD" bash "$RS" --reason blocked > "$Dx/out" 2>&1; rc=$?
ok "D blocked refuse rc" "$rc" "3"
ok "D untouched" "$(sha256sum "$CD" | cut -d' ' -f1)" "$SHA_D"
ok "D still BLOCKED" "$(jq -r '.state' "$CD")" "BLOCKED"

# --- E: contract-recover no-rewind guard (break-glass path) ---
CONTRACT_FILE="$CD" bash "$REC" --agent orchestrator --reason blocked > "$Dx/out2" 2>&1; rc=$?
ok "E recover refuse rc" "$rc" "3"
ok "E untouched" "$(sha256sum "$CD" | cut -d' ' -f1)" "$SHA_D"
# parseable non-BLOCKED envelope keeps the existing no-op behavior
CE="$Dx/healthy.json"
printf '{"state":"EXECUTE","session":{"task_id":"t45e"}}' > "$CE"
CONTRACT_FILE="$CE" bash "$REC" --agent orchestrator --reason fine > "$Dx/out3" 2>&1; rc=$?
ok "E healthy no-op rc" "$rc" "0"

# --- F: healthy envelope -> action none, no counter ---
F="$D/f"; mkdir -p "$F"
CF="$F/contract.json"
printf '{"state":"EXECUTE","session":{"task_id":"t45f"}}' > "$CF"
SHA_F=$(sha256sum "$CF" | cut -d' ' -f1)
out=$(CONTRACT_FILE="$CF" bash "$RS" --reason healthy); rc=$?
ok "F healthy rc" "$rc" "0"
ok "F action none" "$(printf '%s' "$out" | jq -r '.action' 2>/dev/null)" "none"
ok "F untouched" "$(sha256sum "$CF" | cut -d' ' -f1)" "$SHA_F"
ok "F no counter" "$(test -f "$F/restart-counter.json" && echo yes || echo no)" "no"

echo "T45 contract restart: $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
