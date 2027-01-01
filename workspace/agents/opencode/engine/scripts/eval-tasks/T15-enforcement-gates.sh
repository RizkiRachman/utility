#!/usr/bin/env bash
# T15-enforcement-gates.sh — schema, phase evidence, and completion gates.
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENGINE="$(cd "$SCRIPT_DIR/../.." && pwd)"
C="$ENGINE/scripts/workflow-controller.sh"
T="$ENGINE/scripts/transition.sh"
D=$(mktemp -d); trap 'rm -rf "$D"' EXIT
mkdir -p "$D/session"
cp "$ENGINE/contract/contract.template.json" "$D/contract.json"
jq '.session_bootstrap.ses_id = "t15-enforcement-gates"' "$D/contract.json" > "$D/c.new" && mv "$D/c.new" "$D/contract.json"
cp "$ENGINE/rules/rules.json" "$D/rules.json"
printf '# S\n\n## Current Focus\n\nT\n\n## Known Blockers\n\nN\n' > "$D/state.md"
export CONTRACT_FILE="$D/contract.json" AUDIT_FILE="$D/audit.jsonl" RULES_FILE="$D/rules.json"
pass=0; fail=0
ok() { [[ "$2" == "$3" ]] && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL $1: expected $3, got $2"; }; }
allow() { bash "$C" "$@" >/dev/null 2>&1; }
trans() { bash "$T" --to "$1" --agent orchestrator --evidence "$2" >/dev/null 2>&1; }

# 1. A structurally incomplete contract with a valid state must be denied.
jq 'del(.scope) | .state="PLAN"' "$D/contract.json" > "$D/bad.json"
CONTRACT_FILE="$D/bad.json" bash "$C" pre_tool_action --tool edit --target "$D/README.md" >/dev/null 2>&1 && \
  { fail=$((fail+1)); echo "FAIL incomplete contract accepted"; } || pass=$((pass+1))

# 2. Scored edges require ledger evidence, not just a file.
jq '.session.task_id="task-current"' "$D/contract.json" > "$D/c.new" && mv "$D/c.new" "$D/contract.json"
if trans PLAN "file:$D/state.md"; then
  fail=$((fail+1)); echo "FAIL INIT->PLAN accepted without memory bootstrap receipt"
else pass=$((pass+1)); fi
jq --arg t "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '.governance.memory_bootstrap.at=$t' "$D/contract.json" > "$D/c.new" && mv "$D/c.new" "$D/contract.json"
trans PLAN "file:$D/state.md" && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL INIT->PLAN"; }
jq '.score.combined=70 | .score.verdict="PASS"' "$D/contract.json" > "$D/c.new" && mv "$D/c.new" "$D/contract.json"
if trans EXECUTE "file:$D/state.md"; then fail=$((fail+1)); echo "FAIL scored edge accepted file"; else pass=$((pass+1)); fi
printf '%s\n' '{malformed ledger row' '{"phase":"PLAN","task_id":"task-old","combined":100,"verdict":"PASS","tier1_only":false}' > "$D/scores.jsonl"
if trans EXECUTE "ledger:PASS"; then fail=$((fail+1)); echo "FAIL stale task ledger evidence accepted"; else pass=$((pass+1)); fi
printf '%s\n' '{"phase":"PLAN","task_id":"task-current","combined":100,"note":"PASS"}' >> "$D/scores.jsonl"
if trans EXECUTE "ledger:PASS"; then fail=$((fail+1)); echo "FAIL substring-only ledger evidence accepted"; else pass=$((pass+1)); fi
printf '%s\n' '{"phase":"EXECUTE","task_id":"task-current","combined":100,"verdict":"PASS"}' >> "$D/scores.jsonl"
if trans EXECUTE "ledger:PASS"; then fail=$((fail+1)); echo "FAIL wrong-phase ledger evidence accepted"; else pass=$((pass+1)); fi
printf '%s\n' '{"phase":"PLAN","task_id":"task-current","combined":60,"verdict":"PASS"}' >> "$D/scores.jsonl"
if trans EXECUTE "ledger:PASS"; then fail=$((fail+1)); echo "FAIL below-threshold ledger evidence accepted"; else pass=$((pass+1)); fi
printf '%s\n' '{"phase":"PLAN","task_id":"task-current","combined":85,"verdict":"RETRY"}' >> "$D/scores.jsonl"
if trans EXECUTE "ledger:PASS"; then fail=$((fail+1)); echo "FAIL latest retry ledger row ignored"; else pass=$((pass+1)); fi
printf '%s\n' '{"phase":"PLAN","task_id":"task-current","combined":85,"verdict":"PASS"}' >> "$D/scores.jsonl"
jq '(.state_machine.transitions[] | select(.from=="PLAN" and .to=="EXECUTE") | .require_score)=90' "$D/rules.json" > "$D/r.new" && mv "$D/r.new" "$D/rules.json"
# Also tune the legacy checkpoint edge when the rules file still carries it
# (9-state rules.json); phase_score_threshold prefers that edge when present,
# so tuning only one side leaves the threshold unchanged.
jq '(.state_machine.transitions[] | select(.from=="PLAN_SCORED" and .to=="EXECUTE") | .require_score)=90' "$D/rules.json" > "$D/r.new" && mv "$D/r.new" "$D/rules.json"
if allow pre_transition --to EXECUTE --agent orchestrator --evidence ledger:PASS; then
  fail=$((fail+1)); echo "FAIL configured score threshold ignored"
else pass=$((pass+1)); fi
printf '%s\n' '{"phase":"PLAN","task_id":"task-current","combined":90,"verdict":"PASS"}' >> "$D/scores.jsonl"
allow pre_transition --to EXECUTE --agent orchestrator --evidence ledger:PASS && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL configured threshold rejected qualifying score"; }
jq '(.state_machine.transitions[] | select(.from=="PLAN" and .to=="EXECUTE") | .require_score)=70' "$D/rules.json" > "$D/r.new" && mv "$D/r.new" "$D/rules.json"
jq '(.state_machine.transitions[] | select(.from=="PLAN_SCORED" and .to=="EXECUTE") | .require_score)=70' "$D/rules.json" > "$D/r.new" && mv "$D/r.new" "$D/rules.json"
printf '%s\n' '{"phase":"PLAN","task_id":"task-current","combined":85,"verdict":"PASS"}' >> "$D/scores.jsonl"
trans EXECUTE "ledger:PASS" && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL scored edge rejected ledger"; }

# 3. Leaving BLOCKED requires manual evidence and user override.
jq '.score.combined=0 | .score.verdict="BLOCKED"' "$D/contract.json" > "$D/c.new" && mv "$D/c.new" "$D/contract.json"
trans BLOCKED "file:$D/state.md" && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL ->BLOCKED"; }
if trans INIT "file:$D/state.md"; then fail=$((fail+1)); echo "FAIL BLOCKED exit accepted file"; else pass=$((pass+1)); fi
if bash "$ENGINE/scripts/record-evidence.sh" --user-override --override-reason operator-review --file "$D/contract.json" >/dev/null 2>&1; then
  fail=$((fail+1)); echo "FAIL untrusted user override accepted"
else pass=$((pass+1)); fi
WORKFLOW_OPERATOR_OVERRIDE=1 WORKFLOW_SESSION_DIR="$D" CONTRACT_FILE="$D/contract.json" AUDIT_FILE="$D/audit.jsonl" \
  bash "$ENGINE/scripts/unblock-session.sh" --to INIT --reason operator-review >/dev/null 2>&1 \
  && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL sanctioned BLOCKED recovery rejected"; }
ok "unblock consumes user override" "$(jq -r '.governance.user_override' "$D/contract.json")" false

# 3b. Retry exhaustion, not only low score, makes BLOCKED escalation legal.
jq '.state="EXECUTE" | .score.combined=60 | .retry.attempt=3 | .retry.max_attempts=3' "$D/contract.json" > "$D/exhausted.json"
if bash "$ENGINE/scripts/state-guard.sh" --agent orchestrator --contract "$D/exhausted.json" --to BLOCKED >/dev/null 2>&1; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL exhausted retries denied BLOCKED"; fi
jq '.retry.attempt=1' "$D/exhausted.json" > "$D/retries-left.json"
if bash "$ENGINE/scripts/state-guard.sh" --agent orchestrator --contract "$D/retries-left.json" --to BLOCKED >/dev/null 2>&1; then fail=$((fail+1)); echo "FAIL retry-left escalation accepted"; else pass=$((pass+1)); fi

# 3c. A schema-invalid current contract cannot transition, even with valid evidence.
jq '.state="PLAN" | .score.combined=150' "$D/contract.json" > "$D/invalid-phase.json"
if CONTRACT_FILE="$D/invalid-phase.json" bash "$T" --to EXECUTE --agent orchestrator --evidence "file:$D/state.md" >/dev/null 2>&1; then
  fail=$((fail+1)); echo "FAIL schema-invalid contract transitioned"
else pass=$((pass+1)); fi

# 4. Completion requires a ledger entry for every scored phase.
ok "no bootstrap" "$(bash "$C" pre_completion >/dev/null 2>&1; echo $?)" "1"
jq --arg t "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '.session.task_id="task-current" | .governance.memory_bootstrap.at=$t | .governance.judge_coverage.judge_backed=1' "$D/contract.json" > "$D/c.new" && mv "$D/c.new" "$D/contract.json"
printf '%s\n' '{"phase":"REVIEW","task_id":"task-old","verdict":"PASS","tier1_only":false}' '{bad json' >> "$D/scores.jsonl"
printf '%s\n' '{"key":"k","claim":"lesson","verified_by":"qa","expires_at":"2099-01-01T00:00:00Z"}' > "$D/learning-records.jsonl"
if bash "$C" pre_completion >/dev/null 2>&1; then fail=$((fail+1)); echo "FAIL completion with missing phases"; else pass=$((pass+1)); fi
printf '%s\n' '{"phase":"PLAN","task_id":"task-current","verdict":"PASS","tier1_only":false}' '{"phase":"EXECUTE","task_id":"task-current","verdict":"PASS","tier1_only":false}' '{"phase":"REVIEW","task_id":"task-current","verdict":"PASS","tier1_only":true}' >> "$D/scores.jsonl"
if bash "$C" pre_completion >/dev/null 2>&1; then fail=$((fail+1)); echo "FAIL stale judge-backed REVIEW evidence satisfied completion"; else pass=$((pass+1)); fi
printf '%s\n' '{"phase":"PLAN","task_id":"task-current","combined":85,"verdict":"PASS","tier1_only":false}' \
  '{"phase":"EXECUTE","task_id":"task-current","combined":85,"verdict":"RETRY","tier1_only":false}' \
  '{"phase":"REVIEW","task_id":"task-current","combined":85,"verdict":"PASS","tier1_only":false}' >> "$D/scores.jsonl"
if bash "$C" pre_completion >/dev/null 2>&1; then fail=$((fail+1)); echo "FAIL completion accepted latest EXECUTE RETRY"; else pass=$((pass+1)); fi
printf '%s\n' '{"phase":"EXECUTE","task_id":"task-current","combined":60,"verdict":"PASS","tier1_only":false}' >> "$D/scores.jsonl"
if bash "$C" pre_completion >/dev/null 2>&1; then fail=$((fail+1)); echo "FAIL completion accepted below-threshold EXECUTE"; else pass=$((pass+1)); fi
printf '%s\n' '{"phase":"EXECUTE","task_id":"task-current","combined":85,"verdict":"PASS","tier1_only":false}' >> "$D/scores.jsonl"
if bash "$C" pre_completion >/dev/null 2>&1; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL complete evidence denied"; fi

# 5. Declared enum and pattern constraints are enforced at controller entry.
jq '.state="BOGUS"' "$D/contract.json" > "$D/bad-state.json"
CONTRACT_FILE="$D/bad-state.json" bash "$C" pre_tool_action --tool edit --target "$D/README.md" >/dev/null 2>&1 && \
  { fail=$((fail+1)); echo "FAIL bad state enum accepted"; } || pass=$((pass+1))
jq '.score.verdict="MEH"' "$D/contract.json" > "$D/bad-verdict.json"
CONTRACT_FILE="$D/bad-verdict.json" bash "$C" pre_tool_action --tool edit --target "$D/README.md" >/dev/null 2>&1 && \
  { fail=$((fail+1)); echo "FAIL bad score verdict accepted"; } || pass=$((pass+1))
jq '.contract_version="not-semver"' "$D/contract.json" > "$D/bad-ver.json"
CONTRACT_FILE="$D/bad-ver.json" bash "$C" pre_tool_action --tool edit --target "$D/README.md" >/dev/null 2>&1 && \
  { fail=$((fail+1)); echo "FAIL bad version pattern accepted"; } || pass=$((pass+1))

# The controller and full validator must fail closed if the runtime lacks
# python3-jsonschema instead of silently accepting partial validation.
mkdir "$D/no-python"
printf '#!/bin/sh\nexit 1\n' > "$D/no-python/python3"
chmod +x "$D/no-python/python3"
if PATH="$D/no-python:$PATH" CONTRACT_FILE="$D/contract.json" bash "$C" pre_tool_action --tool edit --target "$D/README.md" >/dev/null 2>&1; then
  fail=$((fail+1)); echo "FAIL controller accepted contract without full schema validator"
else pass=$((pass+1)); fi
if PATH="$D/no-python:$PATH" bash "$ENGINE/scripts/validate-contract.sh" --file "$ENGINE/contract/contract.template.json" --score >/dev/null 2>&1; then
  fail=$((fail+1)); echo "FAIL contract validator skipped missing jsonschema"
else pass=$((pass+1)); fi
if SCHEMA_FILE="$D/no-schema.json" bash "$ENGINE/scripts/validate-contract.sh" --file "$ENGINE/contract/contract.template.json" --score >/dev/null 2>&1; then
  fail=$((fail+1)); echo "FAIL contract validator skipped missing schema"
else pass=$((pass+1)); fi

echo "T15 enforcement gates: $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
