#!/usr/bin/env bash
# threshold-wording.sh - schema score-gate descriptions stay free of
# literal threshold numbers (effective thresholds resolve per service type at
# validation time), the numeric minimum constraints stay byte-identical, and
# the operator recovery runbook in doc/workflow/05-operations.md documents
# retry-step.sh, contract-restart.sh, contract-recover.sh, the restart limit,
# and the WF_ reason-code table.
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENGINE="$(cd "$SCRIPT_DIR/../../.." && pwd)"
pass=0; fail=0
ok() { pass=$((pass+1)); }
bad() { fail=$((fail+1)); echo "FAIL $1: $2"; }

SCHEMA="$ENGINE/plugins/opencode-workflow-guard/contract/contract.schema.json"
OPS="$ENGINE/doc/workflow/05-operations.md"
[[ -f "$SCHEMA" ]] || { echo "FAIL schema missing: $SCHEMA"; exit 1; }
[[ -f "$OPS" ]] || { echo "FAIL operations doc missing: $OPS"; exit 1; }

# 1. No literal threshold wording left in schema score descriptions. The
#    glyph patterns are built from octal byte escapes so this test file never
#    carries the literals it sweeps for.
GE=$(printf '\342\211\245')
LT=$(printf '\074')
for pat in "PASS (${GE}70)" "RETRY (50-69)" "BLOCKED (${LT}50" "score.combined ${GE} 70"; do
  hits=$(grep -cF -- "$pat" "$SCHEMA" 2>/dev/null)
  [ "$hits" -eq 0 ] && ok || bad "schema literal threshold wording" "$pat appears $hits times"
done

# 2. The three score gates still pin the numeric substitution marker.
gates=$(grep -cF '"minimum": 70' "$SCHEMA" 2>/dev/null)
[ "$gates" -eq 3 ] && ok || bad "score gate minimums" "expected 3, got $gates"

# 3. Descriptions point at the configured thresholds instead.
for pat in "configured pass threshold" "configured escalation threshold"; do
  grep -qF -- "$pat" "$SCHEMA" && ok || bad "schema threshold wording" "missing: $pat"
done

# 4. Operator recovery runbook exists with the three recovery scripts and
#    the restart-limit contract.
for pat in "## E8. Operator Recovery Runbook" "scripts/retry-step.sh" \
           "scripts/contract-restart.sh" "scripts/contract-recover.sh" \
           "WORKFLOW_RESTART_LIMIT" "restart-counter.json" \
           "--validate-only" "--check" "--restart-limit"; do
  grep -qF -- "$pat" "$OPS" && ok || bad "runbook" "missing: $pat"
done

# 5. WF_ reason-code table with a sanctioned-alternative column.
for code in WF_CONTRACT_MISSING WF_CONTRACT_UNPARSED WF_CONTRACT_RESTART \
            WF_CONTRACT_UNRECOVERABLE WF_RESTART_LIMIT WF_REPAIR_EXHAUSTED \
            WF_VALIDATOR_UNAVAILABLE WF_ILLEGAL_TRANSITION WF_EVIDENCE_DENIED \
            WF_LOOP_LIMIT WF_PROTECTED_TARGET WF_REDIRECT_PROTECTED \
            WF_OPAQUE_SHELL WF_CONFIRMATION_REQUIRED; do
  grep -qF "$code" "$OPS" && ok || bad "reason-code table" "missing: $code"
done
grep -qF "Sanctioned alternative" "$OPS" && ok || bad "reason-code table" "no sanctioned-alternative column"

# 6. Schema still parses.
jq -e . "$SCHEMA" >/dev/null 2>&1 && ok || bad "schema parses" "jq -e . failed"

echo "threshold-wording: threshold wording: $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
