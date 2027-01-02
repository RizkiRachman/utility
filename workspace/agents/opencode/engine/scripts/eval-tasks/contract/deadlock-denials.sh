#!/usr/bin/env bash
# deadlock-denials.sh - every contract failure path must expose an
# executable recovery command so an unparseable/missing envelope can never
# wedge an agent into a session-clear deadlock (D47).
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENGINE="$(cd "$SCRIPT_DIR/../../.." && pwd)"
source "$ENGINE/scripts/lib/plugin-assets.sh"
CTRL="$(wf_plugin_asset scripts/workflow-controller.sh)"
GUARD="$ENGINE/plugins/opencode-workflow-guard/guard.js"
pass=0; fail=0
# Ambient WORKFLOW_SESSION_ROOT leaks foreign envelopes into recovery scans.
unset WORKFLOW_SESSION_ROOT
ok() { [[ "$2" == "$3" ]] && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL $1: expected [$3], got [$2]"; }; }
has() { grep -qF -- "$2" "$1" && echo yes || echo no; }

# --- static invariants -------------------------------------------------------
ok "controller recovery_hint helper" "$(has "$CTRL" 'recovery_hint() {')" "yes"
ok "guard recoveryHint helper" "$(has "$GUARD" 'function recoveryHint(code, layout)')" "yes"
contract_denies=$(grep -nE 'wf_reason_code contract_(unparsed|missing|unrecoverable|restart_limit)' "$CTRL" || true)
bare=$(printf '%s\n' "$contract_denies" | grep -v 'recovery_hint' || true)
ok "no bare contract deny in controller" "$( [[ -z "$bare" ]] && echo yes || echo no )" "yes"
ok "restart-refused deny hinted" "$(grep -F 'restart refused' "$CTRL" | grep -qF 'recovery_hint' && echo yes || echo no)" "yes"
ok "guard unparseable hinted" "$(has "$GUARD" 'blocked.${recoveryHint("contract_unparsed", layout)}')" "yes"
node --check "$GUARD" >/dev/null 2>&1; ok "guard parses" "$?" "0"

# --- dynamic: torn envelope on every reachable gate -------------------------
D=$(mktemp -d); trap 'rm -rf "$D"' EXIT
C="$D/contract.json"; A="$D/workflow-audit.jsonl"
printf '{ torn' > "$C"
export CONTRACT_FILE="$C" AUDIT_FILE="$A"
H=47aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa01
check() {
  local label="$1" out rc; shift
  out=$(bash "$CTRL" "$@" 2>&1); rc=$?
  ok "$label denied" "$([[ $rc -ne 0 ]] && echo yes || echo no)" "yes"
  ok "$label reason code" "$(printf '%s' "$out" | grep -qF 'WF_CONTRACT_UNPARSEABLE' && echo yes || echo no)" "yes"
  ok "$label recovery command" "$(printf '%s' "$out" | grep -qF 'contract-restart.sh' && echo yes || echo no)" "yes"
}
check pre_shell pre_shell --command 'echo hi'
check pre_tool_action pre_tool_action --tool read --target "$C"
check pre_delegation pre_delegation --agent orchestrator --attempt-hash "$H"
check pre_maintenance pre_maintenance --tool index_repository --target "$C"

# The command carried in the hint must actually pass the restart gate.
out=$(bash "$CTRL" pre_shell --command 'echo hi' 2>&1)
hinted=$(printf '%s\n' "$out" | sed -n 's/^.*Recovery: \(.*contract-restart\.sh .* --contract .* \)then retry this operation\..*$/\1/p')
hinted="${hinted% }"
ok "hint extracts a command" "$( [[ -n "$hinted" ]] && echo yes || echo no )" "yes"
ok "hint pins controller-selected contract" "$( [[ "$hinted" == *"--contract $C" ]] && echo yes || echo no )" "yes"
bash "$CTRL" pre_shell --command "$hinted" >/dev/null 2>&1
ok "hinted command allowlisted" "$?" "0"

# A missing envelope in a live session must also carry the recovery path.
rm -f "$C"; printf 'x\n' > "$D/state.md"
out=$(bash "$CTRL" pre_tool_action --tool read --target "$C" 2>&1); rc=$?
ok "missing envelope denied" "$([[ $rc -ne 0 ]] && echo yes || echo no)" "yes"
ok "missing envelope recovery command" "$(printf '%s' "$out" | grep -qF 'contract-recover.sh' && echo yes || echo no)" "yes"

echo "deadlock-denials: pass=$pass fail=$fail"
[[ "$fail" -eq 0 ]]
