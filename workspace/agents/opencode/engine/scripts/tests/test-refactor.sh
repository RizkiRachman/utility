#!/usr/bin/env bash
# test-refactor.sh — regression tests for the R1-R8 workflow refactor pieces.
#
# Covers the new/changed contracts that ship alongside the hard-floor patch:
#   R7  bootstrap-session.sh: one call, one receipt chain, idempotent,
#       structured failure payload
#   R7  lib/session-chain.sh: CONTRACT_FILE -> WORKFLOW_SESSION_DIR ->
#       per-session derived -> legacy chain
#   R2  phase-exit.sh: exit_requires checked in one pass, every missing item
#       reported at once, recoverable fix_command
#   R5  phase-exit.sh --targeted-fix: scoped fixer dispatch from the judge's
#       missing_items[]
#   R4  failure payloads carry {missing, fix_command, recoverable}
#
# rules.json checks (R1 canonical direct edges) SKIP while the hard-floor
# patch has not been applied, so the suite stays green on both sides.
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENGINE="$(cd "$SCRIPT_DIR/../.." && pwd)"
source "$ENGINE/scripts/lib/plugin-assets.sh"
BOOT="$(wf_plugin_asset scripts/bootstrap-session.sh)"
EXITV="$ENGINE/scripts/phase-exit.sh"
RULES="$(wf_rules_file)"
pass=0; fail=0; skip=0
ok() { if [[ "$2" == "$3" ]]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL $1: expected '$3', got '$2'"; fi; }
sk() { skip=$((skip+1)); echo "SKIP $1"; }

D=$(mktemp -d); trap 'rm -rf "$D"' EXIT
export OPENCODE_SESSION_ID="ses_refactor_test"
export WORKFLOW_SESSION_ROOT="$D/sessions"
export WORKFLOW_SESSION_DIR="$D/session"
export OPENCODE_WORKFLOW_ROOT="$D/canonical"
export OPENCODE_WORKSPACE="$D/ws"
export OPENCODE_SERVER_URL="" OPENCODE_API_BASE=""
unset CONTRACT_FILE

# ── R7: one-call bootstrap ───────────────────────────────────────────────────
out1="$(bash "$BOOT" --json 2>/dev/null)"; rc1=$?
ok "bootstrap exit 0" "$rc1" "0"
ok "bootstrap ok" "$(printf '%s' "$out1" | jq -r '.ok')" "true"
ok "session_bootstrap receipt" "$(printf '%s' "$out1" | jq -r '.receipts.session_bootstrap')" "true"
ok "state INIT" "$(printf '%s' "$out1" | jq -r '.state')" "INIT"
contract="$D/session/contract.json"
ok "contract scaffolded" "$([[ -f "$contract" ]] && echo yes || echo no)" "yes"
ok "files copied on first run" "$(printf '%s' "$out1" | jq -r '.files_copied | length > 0')" "true"
sha_before="$(sha256sum "$contract" | cut -d' ' -f1)"
jq '.session.task_id = "marker-survives"' "$contract" > "$D/tmp" && mv "$D/tmp" "$contract"

# Idempotent rerun: nothing copied, live contract fields never overwritten
# (the session_bootstrap receipt timestamp refresh is the only permitted change).
out2="$(bash "$BOOT" --json 2>/dev/null)"
ok "rerun copies nothing" "$(printf '%s' "$out2" | jq -r '.files_copied | length')" "0"
ok "rerun preserves live contract fields" "$(jq -r '.session.task_id' "$contract")" "marker-survives"
jq '.session.task_id = null' "$contract" > "$D/tmp" && mv "$D/tmp" "$contract"

# Memory bootstrap receipt through the sanctioned setter.
out3="$(bash "$BOOT" --memory-bootstrap --json 2>/dev/null)"
ok "memory_bootstrap receipt stamped" "$(printf '%s' "$out3" | jq -r '.receipts.memory_bootstrap')" "true"
ok "memory_bootstrap.at persisted" "$([[ -n "$(jq -r '.governance.memory_bootstrap.at // empty' "$contract")" ]] && echo yes || echo no)" "yes"

# R4: missing identity is a structured, recoverable payload, never a bare deny.
err="$(env -u OPENCODE_SESSION_ID bash "$BOOT" --json 2>&1 >/dev/null)"; rc=$?
ok "missing identity exit 2" "$rc" "2"
payload="$(printf '%s\n' "$err" | sed -n 's/^WF_DENIAL: //p' | head -n 1)"
ok "payload missing field" "$(printf '%s' "$payload" | jq -r '.missing' 2>/dev/null)" "session_identity"
ok "payload fix_command present" "$(printf '%s' "$payload" | jq -r '.fix_command | length > 0' 2>/dev/null)" "true"
ok "payload recoverable" "$(printf '%s' "$payload" | jq -r '.recoverable' 2>/dev/null)" "true"

# ── R7: shared resolution chain ──────────────────────────────────────────────
chain() { bash -c 'source "'"$ENGINE"'/scripts/lib/session-chain.sh"; resolve_session_contract "'"$ENGINE"'"'; }
ok "chain honors WORKFLOW_SESSION_DIR" "$(chain)" "$D/session/contract.json"
ok "chain honors CONTRACT_FILE first" "$(CONTRACT_FILE=/x/contract.json chain)" "/x/contract.json"
ok "chain derives per-session path" \
  "$(env -u WORKFLOW_SESSION_DIR -u CONTRACT_FILE bash -c 'source "'"$ENGINE"'/scripts/lib/session-chain.sh"; resolve_session_contract "'"$ENGINE"'"')" \
  "$D/sessions/ses_refactor_test/contract.json"

# ── R2: phase-exit validator ─────────────────────────────────────────────────
jq '.session.task_id = "task-refactor"' "$contract" > "$D/tmp" && mv "$D/tmp" "$contract"
ex="$(bash "$EXITV" --phase PLAN --contract "$contract" 2>/dev/null)"; rc=$?
ok "phase-exit fails without ledger" "$rc" "1"
ok "phase-exit ok=false" "$(printf '%s' "$ex" | jq -r '.ok')" "false"
ok "phase-exit reports ledger:PASS missing" "$(printf '%s' "$ex" | jq -r '.missing | join(",")')" "ledger:PASS"
ok "phase-exit fix_command present" "$(printf '%s' "$ex" | jq -r '.fix_command | length > 0')" "true"
ok "phase-exit recoverable" "$(printf '%s' "$ex" | jq -r '.recoverable')" "true"

printf '%s\n' '{"phase":"PLAN","task_id":"task-refactor","combined":85,"verdict":"PASS","tier1_only":false}' > "$D/session/scores.jsonl"
ex="$(bash "$EXITV" --phase PLAN --contract "$contract" 2>/dev/null)"; rc=$?
ok "phase-exit passes with ledger row" "$rc" "0"
ok "phase-exit satisfied list" "$(printf '%s' "$ex" | jq -r '.satisfied | join(",")')" "ledger:PASS"
ok "phase-exit missing empty" "$(printf '%s' "$ex" | jq -r '.missing | length')" "0"

# exit_requires declared on the contract wins over the defaults.
jq '.governance.exit_requires.PLAN = ["ledger:PASS","memory_bootstrap"]' "$contract" > "$D/tmp" && mv "$D/tmp" "$contract"
ex="$(bash "$EXITV" --phase PLAN --contract "$contract" 2>/dev/null)"; rc=$?
ok "contract exit_requires honored" "$(printf '%s' "$ex" | jq -r '.required | join(",")')" "ledger:PASS,memory_bootstrap"
ok "both requirements satisfied" "$rc" "0"
jq 'del(.governance.exit_requires)' "$contract" > "$D/tmp" && mv "$D/tmp" "$contract"

# REVIEW requires judge_backed on top of the ledger row.
printf '%s\n' '{"phase":"REVIEW","task_id":"task-refactor","combined":80,"verdict":"PASS","tier1_only":false,"judge":{"missing_items":["edge cases for empty input","rollback note"]}}' >> "$D/session/scores.jsonl"
ex="$(bash "$EXITV" --phase REVIEW --contract "$contract" 2>/dev/null)"; rc=$?
ok "REVIEW missing judge_backed" "$(printf '%s' "$ex" | jq -r '.missing | join(",")')" "judge_backed"
jq '.governance.judge_coverage.judge_backed = 1' "$contract" > "$D/tmp" && mv "$D/tmp" "$contract"
ex="$(bash "$EXITV" --phase REVIEW --contract "$contract" 2>/dev/null)"; rc=$?
ok "REVIEW passes once judge-backed" "$rc" "0"

# R5: targeted fix from judge missing_items[].
jq '.governance.judge_coverage.judge_backed = 0' "$contract" > "$D/tmp" && mv "$D/tmp" "$contract"
tf="$(bash "$EXITV" --phase REVIEW --contract "$contract" --targeted-fix 2>/dev/null)"; rc=$?
ok "targeted-fix exits 1" "$rc" "1"
ok "targeted-fix dispatches fixer" "$(printf '%s' "$tf" | jq -r '.agent')" "fixer"
ok "targeted-fix carries judge missing_items" "$(printf '%s' "$tf" | jq -r '.scope.judge_missing_items | join("|")')" "edge cases for empty input|rollback note"
ok "targeted-fix carries evidence gaps" "$(printf '%s' "$tf" | jq -r '.scope.evidence_missing | join(",")')" "judge_backed"

# ── R1: canonical direct edges (hard-floor patch) ────────────────────────────
edges="$(jq -r '[.state_machine.transitions[] | select(.canonical == true) | .from + "->" + .to] | join(",")' "$RULES" 2>/dev/null)"
if [[ -n "$edges" ]]; then
  ok "R1 canonical direct edges" "$edges" "PLAN->EXECUTE,EXECUTE->REVIEW,REVIEW->COMPLETE"
  ok "R1 direct edges carry require_score 70" \
    "$(jq -r '[.state_machine.transitions[] | select(.canonical == true) | .require_score] | unique | join(",")' "$RULES")" "70"
  ok "R1 direct edges carry ledger evidence" \
    "$(jq -r '[.enforcement.phase_evidence["PLAN->EXECUTE"], .enforcement.phase_evidence["EXECUTE->REVIEW"], .enforcement.phase_evidence["REVIEW->COMPLETE"]] | join(",")' "$RULES")" "ledger,ledger,ledger"
  ok "R1 interim write_allowed_states reverted" \
    "$(jq -r '.enforcement.flow_compliance.write_allowed_states | join(",")' "$RULES")" "EXECUTE"
else
  sk "R1 canonical direct edges (hard-floor patch not applied)"
fi
if [[ "$(jq -r '.enforcement.denial_payload.enabled // false' "$RULES" 2>/dev/null)" == "true" ]]; then
  ok "R4 denial_payload declared" "true" "true"
else
  sk "R4 denial_payload declared (hard-floor patch not applied)"
fi

# ── R2: schema carries exit_requires ─────────────────────────────────────────
ok "schema declares exit_requires" \
  "$(jq -r '.properties.governance.properties.exit_requires.type // "missing"' "$ENGINE/plugins/opencode-workflow-guard/contract/contract.schema.json")" "object"
ok "template carries exit_requires" \
  "$(jq -r '.governance.exit_requires.REVIEW | join(",")' "$ENGINE/plugins/opencode-workflow-guard/contract/contract.template.json")" "ledger:PASS,judge_backed"

echo "test-refactor: $pass passed, $fail failed, $skip skipped"
[[ "$fail" -eq 0 ]]
