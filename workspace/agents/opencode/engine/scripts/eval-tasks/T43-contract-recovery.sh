#!/usr/bin/env bash
# T43-contract-recovery.sh - break-glass restore of a torn envelope.
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENGINE="$(cd "$SCRIPT_DIR/../.." && pwd)"
REC="$ENGINE/scripts/contract-recover.sh"
CTRL="$ENGINE/scripts/workflow-controller.sh"
IG="$ENGINE/scripts/session-isolation-guard.sh"
pass=0; fail=0
ok() { [[ "$2" == "$3" ]] && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL $1: expected [$3], got [$2]"; }; }
has() { grep -qF -- "$2" "$1" && echo yes || echo no; }
ok "recover script exists" "$(test -f "$REC" && echo yes || echo no)" "yes"
ok "pre_shell break-glass exists" "$(has "$CTRL" 'RECOVERY_RE=')" "yes"
ok "guard points to recovery" "$(has "$IG" 'contract-recover.sh')" "yes"
D=$(mktemp -d); trap 'rm -rf "$D"' EXIT
C="$D/contract.json"
A="$D/workflow-audit.jsonl"
printf '{"state":"PLAN","revision":3,"session":{"task_id":"t43"},"session_bootstrap":{"ses_id":"t43","parent_id":null}}\n' > "$C"
mkdir -p "$D/archive/old"
cp "$C" "$D/archive/old/contract.json"
export CONTRACT_FILE="$C" AUDIT_FILE="$A"
printf '{ torn' > "$C"
out=$(bash "$CTRL" pre_shell --command 'echo hello' 2>&1); rc=$?
ok "normal shell denied" "$( [[ $rc -ne 0 && "$out" == *WF_CONTRACT_UNPARSEABLE* ]] && echo yes || echo no )" "yes"
out=$(bash "$CTRL" pre_shell --command "bash $REC --agent orchestrator --reason torn-write" 2>&1); rc=$?
ok "recovery command allowed" "$rc" "0"
out=$(bash "$CTRL" pre_shell --command "bash $REC --agent orchestrator --reason torn-write; echo bad" 2>&1); rc=$?
ok "chained recovery denied" "$( [[ $rc -ne 0 ]] && echo yes || echo no )" "yes"
bash "$REC" --agent orchestrator --reason torn-write > "$D/out" 2>&1; rc=$?
ok "recover exit" "$rc" "0"
ok "recovered parses" "$(jq -e . "$C" >/dev/null 2>&1 && echo yes || echo no)" "yes"
ok "revision restored" "$(jq -r '.revision' "$C")" "3"
ok "task id restored" "$(jq -r '.session.task_id' "$C")" "t43"
ok "audit recorded" "$(grep -c contract_recover "$A" 2>/dev/null || echo 0)" "1"
rm -f "$C"
out=$(bash "$CTRL" pre_shell --command "bash $REC --agent orchestrator --reason missing-envelope" 2>&1); rc=$?
ok "recovery allowed when envelope missing" "$rc" "0"
bash "$REC" --agent orchestrator --reason missing-envelope > "$D/out2" 2>&1; rc=$?
ok "missing envelope recover exit" "$rc" "0"
ok "missing envelope restored" "$(jq -e . "$C" >/dev/null 2>&1 && echo yes || echo no)" "yes"
ok "missing envelope revision" "$(jq -r '.revision' "$C")" "3"
ok "missing envelope audit" "$(grep -c contract_recover "$A" 2>/dev/null || echo 0)" "2"
rm -f "$C" "$D/archive/old/contract.json"
bash "$REC" --agent orchestrator --reason no-snapshot > "$D/out3" 2>&1; rc=$?
ok "template bootstrap exit" "$rc" "0"
ok "template bootstrap parses" "$(jq -e . "$C" >/dev/null 2>&1 && echo yes || echo no)" "yes"
ok "template bootstrap state" "$(jq -r '.state' "$C")" "$(jq -r '.state' "$ENGINE/contract/contract.template.json")"
printf '{ torn' > "$C"
bash "$REC" --agent orchestrator >/dev/null 2>&1
ok "missing reason denied" "$?" "2"
echo "T43 contract recovery: $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
