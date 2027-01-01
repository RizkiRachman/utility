#!/usr/bin/env bash
# recovery.sh - break-glass restore of a torn envelope.
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENGINE="$(cd "$SCRIPT_DIR/../../.." && pwd)"
REC="$ENGINE/scripts/contract-recover.sh"
RS="$ENGINE/scripts/contract-restart.sh"
CTRL="$ENGINE/scripts/workflow-controller.sh"
IG="$ENGINE/scripts/session-isolation-guard.sh"
pass=0; fail=0
# Test isolation: an ambient WORKFLOW_SESSION_ROOT (e.g. the live engine
# deployment) leaks foreign envelopes into the recovery source scans - both
# the break-glass script and the auto-repair script walk it when set. Unset
# so fixtures are self-contained.
unset WORKFLOW_SESSION_ROOT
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
out=$(bash "$CTRL" pre_shell --command "bash $REC --agent orchestrator --reason torn-write --contract $C" 2>&1); rc=$?
ok "recovery command allowed" "$rc" "0"
out=$(bash "$CTRL" pre_shell --command "bash $RS --agent orchestrator --reason contract_unparsed --contract $C" 2>&1); rc=$?
ok "bounded restart command allowed" "$rc" "0"
multiline="bash $RS --agent orchestrator "
multiline+=$'\\\n'
multiline+="  --reason contract_unparsed "
multiline+=$'\\\n'
multiline+="  --contract $C"
out=$(bash "$CTRL" pre_shell --command "$multiline" 2>&1); rc=$?
ok "multiline bounded restart command allowed" "$rc" "0"
out=$(bash "$CTRL" pre_shell --command "bash $REC --agent orchestrator --reason torn-write --contract $C; echo bad" 2>&1); rc=$?
ok "chained recovery denied" "$( [[ $rc -ne 0 ]] && echo yes || echo no )" "yes"
out=$(bash "$CTRL" pre_shell --command "bash $RS --agent orchestrator --reason contract_unparsed --contract $C; echo bad" 2>&1); rc=$?
ok "chained restart denied" "$( [[ $rc -ne 0 ]] && echo yes || echo no )" "yes"
bash "$REC" --agent orchestrator --reason torn-write > "$D/out" 2>&1; rc=$?
ok "recover exit" "$rc" "0"
ok "recovered parses" "$(jq -e . "$C" >/dev/null 2>&1 && echo yes || echo no)" "yes"
ok "revision restored" "$(jq -r '.revision' "$C")" "3"
ok "task id restored" "$(jq -r '.session.task_id' "$C")" "t43"
ok "audit recorded" "$(grep -c contract_recover "$A" 2>/dev/null || echo 0)" "1"

rm -f "$C"
out=$(bash "$CTRL" pre_shell --command "bash $REC --agent orchestrator --reason missing-envelope --contract $C" 2>&1); rc=$?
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
ok "template bootstrap state" "$(jq -r '.state' "$C")" "$(jq -r '.state' "$ENGINE/plugins/opencode-workflow-guard/contract/contract.template.json")"
printf '{ torn' > "$C"
bash "$REC" --agent orchestrator >/dev/null 2>&1
ok "missing reason denied" "$?" "2"

# --- envelope auto-repair (R5-R8) -------------------------------------------
AR="$ENGINE/scripts/envelope-auto-repair.sh"
RULES_EN="$D/rules-enabled.json"
RULES_BND="$D/rules-bounded.json"
jq '.enforcement.envelope_recovery.enabled = true' "$ENGINE/rules/rules.json" > "$RULES_EN"
jq '.enforcement.envelope_recovery.enabled = true | .enforcement.envelope_recovery.max_attempts = 1 | .enforcement.envelope_recovery.allow_template_fallback = false' "$ENGINE/rules/rules.json" > "$RULES_BND"
MIRROR="contract.mirror.json"
LEDGER="envelope-repair.jsonl"

ok "auto-repair script executable" "$(test -x "$AR" && echo yes || echo no)" "yes"
bash "$AR" >/dev/null 2>&1
ok "anchored CLI no args" "$?" "2"
bash "$AR" --contract "$D/x" >/dev/null 2>&1
ok "anchored CLI partial args" "$?" "2"

D3="$D/flagoff"; mkdir -p "$D3"
C3="$D3/contract.json"; A3="$D3/workflow-audit.jsonl"
printf '{ torn' > "$C3"
out=$(CONTRACT_FILE="$C3" AUDIT_FILE="$A3" bash "$CTRL" pre_shell --command 'echo hi' 2>&1); rc=$?
ok "flag-off parity denies unparseable" "$( [[ $rc -ne 0 && "$out" == *WF_CONTRACT_UNPARSEABLE* ]] && echo yes || echo no )" "yes"
ok "flag-off no repair ledger" "$(test -f "$D3/$LEDGER" && echo yes || echo no)" "no"

D4="$D/enabled"; mkdir -p "$D4"
C4="$D4/contract.json"; A4="$D4/workflow-audit.jsonl"
jq '.state = "PLAN" | .session_bootstrap.ses_id = "t43r" | .governance.memory_bootstrap.at = "2026-12-30T00:00:00Z"' "$ENGINE/plugins/opencode-workflow-guard/contract/contract.template.json" > "$C4.prev"
rm -f "$C4"
out=$(CONTRACT_FILE="$C4" AUDIT_FILE="$A4" RULES_FILE="$RULES_EN" bash "$CTRL" pre_delegation --agent system-analyst --attempt-hash 43aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa01 2>&1); rc=$?
ok "enabled repair then delegation allow" "$rc" "0"
ok "enabled repaired state" "$(jq -r '.state' "$C4" 2>/dev/null)" "PLAN"
ok "enabled repair ledger row" "$(grep -cF '"op":"envelope_repair"' "$D4/$LEDGER" 2>/dev/null || echo 0)" "1"

D5="$D/arch"; mkdir -p "$D5/archive/t1"
C5="$D5/contract.json"; A5="$D5/workflow-audit.jsonl"
jq '.' "$ENGINE/plugins/opencode-workflow-guard/contract/contract.template.json" > "$D5/archive/t1/contract.json"
printf '{ torn "state":"INIT","session_bootstrap":{"ses_id":"t43a"}' > "$C5"
out=$(CONTRACT_FILE="$C5" AUDIT_FILE="$A5" RULES_FILE="$RULES_EN" bash "$AR" --contract "$C5" --agent controller --reason contract_unparsed 2>&1)
ok "torn archive repair" "$(printf '%s' "$out" | grep -c 'repair_state=repaired')" "1"
ok "torn archive source" "$(printf '%s' "$out" | grep -c 'source=archives')" "1"
ok "torn archive parses" "$(jq -e . "$C5" >/dev/null 2>&1 && echo yes || echo no)" "yes"

D6="$D/schema"; mkdir -p "$D6"
C6="$D6/contract.json"; A6="$D6/workflow-audit.jsonl"
jq '.state = "PLAN" | .session_bootstrap.ses_id = "t43s" | .revision = 5' "$ENGINE/plugins/opencode-workflow-guard/contract/contract.template.json" > "$C6.prev"
printf '{"state":"PLAN"}' > "$C6"
out=$(CONTRACT_FILE="$C6" AUDIT_FILE="$A6" RULES_FILE="$RULES_EN" bash "$AR" --contract "$C6" --agent controller --reason contract_unparsed 2>&1)
ok "schema-invalid treated as torn" "$(printf '%s' "$out" | grep -c 'repair_state=repaired')" "1"
ok "schema-invalid repaired state" "$(jq -r '.state' "$C6" 2>/dev/null)" "PLAN"
ok "schema-invalid parses" "$(jq -e . "$C6" >/dev/null 2>&1 && echo yes || echo no)" "yes"

D7="$D/bounded"; mkdir -p "$D7"
C7="$D7/contract.json"; A7="$D7/workflow-audit.jsonl"
printf '{ torn "state":"PLAN"' > "$C7"
out=$(CONTRACT_FILE="$C7" AUDIT_FILE="$A7" RULES_FILE="$RULES_BND" bash "$AR" --contract "$C7" --agent controller --reason contract_unparsed 2>&1)
ok "bounded 1st unrecoverable" "$(printf '%s' "$out" | grep -c 'final_code=contract_unrecoverable')" "1"
ok "bounded 1st ledger row" "$(wc -l < "$D7/$LEDGER" 2>/dev/null | tr -d ' ')" "1"
out=$(CONTRACT_FILE="$C7" AUDIT_FILE="$A7" RULES_FILE="$RULES_BND" bash "$AR" --contract "$C7" --agent controller --reason contract_unparsed 2>&1)
ok "bounded 2nd exhausted" "$(printf '%s' "$out" | grep -c 'final_code=repair_exhausted')" "1"
ok "bounded ledger capped" "$(wc -l < "$D7/$LEDGER" 2>/dev/null | tr -d ' ')" "1"
ok "bounded envelope still torn" "$(jq -e . "$C7" >/dev/null 2>&1 && echo yes || echo no)" "no"

D8="$D/rewind"; mkdir -p "$D8"
C8="$D8/contract.json"; A8="$D8/workflow-audit.jsonl"
printf '{ torn "state":"PLAN"' > "$C8"
out=$(CONTRACT_FILE="$C8" AUDIT_FILE="$A8" RULES_FILE="$RULES_EN" bash "$AR" --contract "$C8" --agent controller --reason contract_unparsed 2>&1)
ok "no-rewind unrecoverable" "$(printf '%s' "$out" | grep -c 'final_code=contract_unrecoverable')" "1"
ok "no-rewind no source chosen" "$(printf '%s' "$out" | grep -c 'source=none')" "1"
ok "no-rewind file untouched" "$(grep -cF '{ torn' "$C8")" "1"

D9="$D/noop"; mkdir -p "$D9"
C9="$D9/contract.json"; A9="$D9/workflow-audit.jsonl"
jq '.' "$ENGINE/plugins/opencode-workflow-guard/contract/contract.template.json" > "$C9"
out=$(CONTRACT_FILE="$C9" AUDIT_FILE="$A9" RULES_FILE="$RULES_EN" bash "$AR" --contract "$C9" --agent controller --reason contract_unparsed 2>&1); rc=$?
ok "valid no-op exit" "$rc" "0"
ok "valid no-op verdict" "$(printf '%s' "$out" | grep -c 'repair_state=not_needed')" "1"
ok "valid no-op no ledger" "$(test -f "$D9/$LEDGER" && echo yes || echo no)" "no"

D10="$D/protected"; mkdir -p "$D10"
C10="$D10/contract.json"; A10="$D10/workflow-audit.jsonl"
jq '.' "$ENGINE/plugins/opencode-workflow-guard/contract/contract.template.json" > "$C10"
cp "$C10" "$D10/$MIRROR"
printf 'x\n' > "$D10/$LEDGER"
CONTRACT_FILE="$C10" AUDIT_FILE="$A10" bash "$CTRL" pre_shell --command "rm $D10/$MIRROR" >/dev/null 2>&1
ok "mirror rm denied" "$( [[ $? -ne 0 ]] && echo yes || echo no )" "yes"
out=$(CONTRACT_FILE="$C10" AUDIT_FILE="$A10" bash "$CTRL" pre_shell --command "echo x > $D10/$LEDGER" 2>&1); rc=$?
ok "ledger redirect denied" "$( [[ $rc -ne 0 && "$out" == *WF_REDIRECT_PROTECTED* ]] && echo yes || echo no )" "yes"

D11="$D/trans"; mkdir -p "$D11"
C11="$D11/contract.json"; A11="$D11/workflow-audit.jsonl"
jq '.session_bootstrap.ses_id = "t43m"' "$ENGINE/plugins/opencode-workflow-guard/contract/contract.template.json" > "$C11"
printf 'x' > "$D11/recovery-mirror"
out=$(CONTRACT_FILE="$C11" AUDIT_FILE="$A11" bash "$ENGINE/scripts/transition.sh" --to PLAN --agent product-manager --evidence "file:$D11/recovery-mirror" 2>&1); rc=$?
ok "transition INIT to PLAN" "$rc" "0"
ok "transition state" "$(jq -r '.state' "$C11" 2>/dev/null)" "PLAN"
ok "transition mirror state" "$(jq -r '.state' "$D11/$MIRROR" 2>/dev/null)" "PLAN"
ok "persist instruction emitted" "$(printf '%s' "$out" | grep -c 'workflow-envelope:t43m')" "1"

. "$ENGINE/scripts/lib/knowledge.sh"
r=$(kb_redact 'password=hunter2 api_key: sk-123 token=abc')
ok "kb_redact masks password" "$(printf '%s' "$r" | grep -c 'password=\[REDACTED\]')" "1"
ok "kb_redact masks api_key" "$(printf '%s' "$r" | grep -c 'api_key: \[REDACTED\]')" "1"

ok "guard restart fallback wired" "$(grep -qF 'tryContractRestart(layout, "fallback_unknown_state")' "$ENGINE/plugins/opencode-workflow-guard/guard.js" && echo yes || echo no)" "yes"
ok "guard restart attempt audited" "$(grep -qF 'contract_restart_attempt' "$ENGINE/plugins/opencode-workflow-guard/guard.js" && echo yes || echo no)" "yes"
dockerfile="$ENGINE/../Dockerfile"
if test -f "$dockerfile" && grep -qF 'import jsonschema' "$dockerfile"; then
  dockerfile_verify=yes
elif grep -qF 'import jsonschema' "$ENGINE/scripts/workflow-controller.sh"; then
  dockerfile_verify=yes
else
  dockerfile_verify=no
fi
ok "dockerfile validator verify" "$dockerfile_verify" "yes"
ok "boot probe wired" "$(grep -qF 'validator_unavailable' "$ENGINE/scripts/boot/engine-check.sh" && echo yes || echo no)" "yes"
ok "reason code exhausted" "$(jq -r 'has("repair_exhausted")' "$ENGINE/rules/reason-codes.json")" "true"
ok "reason code unrecoverable" "$(jq -r 'has("contract_unrecoverable")' "$ENGINE/rules/reason-codes.json")" "true"
ok "reason code validator" "$(jq -r 'has("validator_unavailable")' "$ENGINE/rules/reason-codes.json")" "true"
ok "matcher maps exhausted" "$(grep -qF 'WF_REPAIR_EXHAUSTED' "$ENGINE/scripts/lib/guard-matcher.sh" && echo yes || echo no)" "yes"
ok "matcher maps unrecoverable" "$(grep -qF 'WF_CONTRACT_UNRECOVERABLE' "$ENGINE/scripts/lib/guard-matcher.sh" && echo yes || echo no)" "yes"
ok "matcher maps validator" "$(grep -qF 'WF_VALIDATOR_UNAVAILABLE' "$ENGINE/scripts/lib/guard-matcher.sh" && echo yes || echo no)" "yes"
ok "rules recovery defaults" "$(jq -r '.enforcement.envelope_recovery.max_attempts' "$ENGINE/rules/rules.json")" "3"
ok "rules protects mirror" "$(grep -qF "$MIRROR" "$ENGINE/rules/rules.json" && echo yes || echo no)" "yes"
ok "rules protects ledger" "$(grep -qF "$LEDGER" "$ENGINE/rules/rules.json" && echo yes || echo no)" "yes"

echo "recovery: contract recovery: $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
