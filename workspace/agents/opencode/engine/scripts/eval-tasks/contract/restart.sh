#!/usr/bin/env bash
# restart.sh - last-line envelope recovery: snapshot restore,
# template restart with identity preservation, restart cap, BLOCKED no-rewind.
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENGINE="$(cd "$SCRIPT_DIR/../../.." && pwd)"
source "$ENGINE/scripts/lib/plugin-assets.sh"
RS="$(wf_plugin_asset scripts/contract-restart.sh)"
REC="$(wf_plugin_asset scripts/contract-recover.sh)"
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
jq '.state="EXECUTE" | .revision=5 | .session.task_id="t45a" | .session_bootstrap.ses_id="t45a" | .score.combined=80 | .score.verdict="PASS"' \
  "$ENGINE/plugins/opencode-workflow-guard/contract/contract.template.json" > "$CA"
cp "$CA" "$CA.prev"
printf '{"torn' > "$CA"
out=$(CONTRACT_FILE="$CA" bash "$RS" --reason torn --agent orchestrator); rc=$?
ok "A restart rc" "$rc" "0"
ok "A parses" "$(jq -e . "$CA" >/dev/null 2>&1 && echo yes || echo no)" "yes"
ok "A state restored" "$(jq -r '.state' "$CA")" "EXECUTE"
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
jq '.state="BLOCKED" | .session.task_id="t45d" | .session_bootstrap.ses_id="t45d"' \
  "$ENGINE/plugins/opencode-workflow-guard/contract/contract.template.json" > "$CD"
printf '{"state":"EXECUTE","revision":1,"session":{"task_id":"old"},"session_bootstrap":{"ses_id":"t45d","parent_id":null}}' > "$CD.prev"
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
jq '.state="EXECUTE" | .session.task_id="t45f" | .session_bootstrap.ses_id="t45f"' \
  "$ENGINE/plugins/opencode-workflow-guard/contract/contract.template.json" > "$CF"
SHA_F=$(sha256sum "$CF" | cut -d' ' -f1)
out=$(CONTRACT_FILE="$CF" bash "$RS" --reason healthy); rc=$?
ok "F healthy rc" "$rc" "0"
ok "F action none" "$(printf '%s' "$out" | jq -r '.action' 2>/dev/null)" "none"
ok "F untouched" "$(sha256sum "$CF" | cut -d' ' -f1)" "$SHA_F"
ok "F no counter" "$(test -f "$F/restart-counter.json" && echo yes || echo no)" "no"

if python3 -c 'import jsonschema' >/dev/null 2>&1; then
  # --- G: parseable but schema-invalid live envelope -> restore ---
  G="$D/g"; mkdir -p "$G"
  CG="$G/contract.json"
  jq '.state="PLAN" | .session.task_id="t45g" | .session_bootstrap.ses_id="t45g"' "$ENGINE/plugins/opencode-workflow-guard/contract/contract.template.json" > "$CG.prev"
  jq '.state="PLAN" | .session.task_id="t45g" | .session_bootstrap.ses_id="t45g" | .score.combined=150' \
    "$ENGINE/plugins/opencode-workflow-guard/contract/contract.template.json" > "$CG"
  ok "G fixture parses" "$(jq -e . "$CG" >/dev/null 2>&1 && echo yes || echo no)" "yes"
  denial=$(CONTRACT_FILE="$CG" bash "$(wf_plugin_asset scripts/workflow-controller.sh)" pre_tool_action --tool ctx_read 2>&1)
  ok "G controller reports schema failure" "$( [[ "$denial" == *"contract failed schema validation at $CG"* ]] && echo yes || echo no )" "yes"
  ok "G controller points to bounded restart" "$( [[ "$denial" == *"contract-restart.sh"* ]] && echo yes || echo no )" "yes"
  multiline="bash $RS --agent orchestrator "
  multiline+=$'\\\n'
  multiline+="  --reason contract_unparsed "
  multiline+=$'\\\n'
  multiline+="  --contract $CG"
  out=$(CONTRACT_FILE="$CG" bash "$(wf_plugin_asset scripts/workflow-controller.sh)" pre_shell --command "$multiline" 2>&1); rc=$?
  ok "G multiline schema recovery admitted" "$rc" "0"
  out=$(CONTRACT_FILE="$CG" bash "$RS" --check); rc=$?
  ok "G check rc" "$rc" "0"
  ok "G check selects restore" "$(printf '%s' "$out" | jq -r '.action' 2>/dev/null)" "would_restored"
  out=$(CONTRACT_FILE="$CG" bash -c "$multiline" 2>&1); rc=$?
  ok "G invalid live envelope restart rc" "$rc" "0"
  ok "G invalid live envelope restored" "$(printf '%s' "$out" | jq -r '.action' 2>/dev/null)" "restored"
  ok "G valid snapshot state" "$(jq -r '.state' "$CG")" "PLAN"

  # --- H: required score field missing from a parseable envelope -> restore ---
  H="$D/h"; mkdir -p "$H"
  CH="$H/contract.json"
  jq '.state="PLAN" | .session.task_id="t45h" | .session_bootstrap.ses_id="t45h"' \
    "$ENGINE/plugins/opencode-workflow-guard/contract/contract.template.json" > "$CH.prev"
  jq 'del(.score) | .state="PLAN" | .session.task_id="t45h" | .session_bootstrap.ses_id="t45h"' \
    "$ENGINE/plugins/opencode-workflow-guard/contract/contract.template.json" > "$CH"
  out=$(CONTRACT_FILE="$CH" bash "$RS" --check); rc=$?
  ok "H check rc" "$rc" "0"
  ok "H check selects restore" "$(printf '%s' "$out" | jq -r '.action' 2>/dev/null)" "would_restored"
  out=$(CONTRACT_FILE="$CH" bash "$RS" --reason contract_unparsed --agent orchestrator); rc=$?
  ok "H invalid live envelope restart rc" "$rc" "0"
  ok "H invalid live envelope restored" "$(printf '%s' "$out" | jq -r '.action' 2>/dev/null)" "restored"
  ok "H valid snapshot retains score" "$(jq -r '.score | type' "$CH")" "object"
else
  echo "SKIP schema-invalid live cases (python jsonschema unavailable)"
fi

echo "restart: contract restart: $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
