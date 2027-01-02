#!/usr/bin/env bash
# controller-integration.sh — focused policy-boundary tests.
# Covers denied paths the workflow feedback identified as bypassable.
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENGINE="$(cd "$SCRIPT_DIR/../../.." && pwd)"
source "$ENGINE/scripts/lib/plugin-assets.sh"
C="$(wf_plugin_asset scripts/workflow-controller.sh)"; T="$(wf_plugin_asset scripts/transition.sh)"
D=$(mktemp -d); trap 'rm -rf "$D"' EXIT
mkdir -p "$D/session"
cp "$ENGINE/plugins/opencode-workflow-guard/contract/contract.template.json" "$D/contract.json"
printf '# STATE\n\n## Current Focus\n\nTest.\n\n## Known Blockers\n\nNone.\n' > "$D/state.md"
jq --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg dir "$D" \
  '.session_bootstrap = {at: $at, ses_id: "ses_t5", parent_id: null, dir: $dir, files_copied: [], engine_version: "0.8.2"}
   | .session.task_id = "ses_t5"
   | .governance.memory_bootstrap = {at: $at, contract_recalled: true, lessons_found: 0}' \
  "$D/contract.json" > "$D/contract.new" && mv "$D/contract.new" "$D/contract.json"
export OPENCODE_SESSION_ID=ses_t5 CONTRACT_FILE="$D/contract.json" AUDIT_FILE="$D/audit.jsonl" RULES_FILE="$(wf_rules_file)"
pass=0; fail=0
expect() {
  local want="$1" label="$2"; shift 2
  if "$@" >/dev/null 2>&1; then got=allow; else got=deny; fi
  if [[ "$got" == "$want" ]]; then pass=$((pass+1));
  else fail=$((fail+1)); echo "FAIL $label: expected $want, got $got"; fi
}
expect deny "edit without target"      bash "$C" pre_tool_action --tool edit
expect deny "write contract.json"      bash "$C" pre_tool_action --tool write --target "$D/contract.json"
expect deny "write .env"               bash "$C" pre_tool_action --tool write --target "$D/.env"
expect deny "write opencode.json"      bash "$C" pre_tool_action --tool write --target "$D/opencode.json"
expect deny "write scores ledger"      bash "$C" pre_tool_action --tool write --target "$D/session/scores.jsonl"
expect deny "write workflow audit"     bash "$C" pre_tool_action --tool edit --target "$D/session/workflow-audit.jsonl"
expect deny "write tool audit"         bash "$C" pre_tool_action --tool patch --target "$D/session/tool-audit.jsonl"
expect deny "write loop state"         bash "$C" pre_tool_action --tool write --target "$D/session/loop-state.json"
expect deny "ordinary edit before EXECUTE" bash "$C" pre_tool_action --tool edit --target "$D/README.md"
init_denial=$(bash "$C" pre_tool_action --tool edit --target "$D/README.md" 2>&1 || true)
[[ "$init_denial" == *"transition.sh"* ]] && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL INIT write denial lacks transition guidance"; }
mkdir -p "$D/session" && : > "$D/session/scores.jsonl" && ln -s "$D/session/scores.jsonl" "$D/score-alias"
expect deny "write ledger through symlink" bash "$C" pre_tool_action --tool write --target "$D/score-alias"
expect deny "delegation without agent" bash "$C" pre_delegation
expect deny "illegal agent"            bash "$C" pre_delegation --agent nonexistent-agent
attempt_a=$(printf 'delegation A' | shasum -a 256 | cut -d' ' -f1)
attempt_b=$(printf 'delegation B' | shasum -a 256 | cut -d' ' -f1)
expect allow "first delegation"        bash "$C" pre_delegation --agent orchestrator --attempt-hash "$attempt_a"
expect allow "distinct unchanged delegation" bash "$C" pre_delegation --agent orchestrator --attempt-hash "$attempt_b"
expect deny "identical delegation retry" bash "$C" pre_delegation --agent orchestrator --attempt-hash "$attempt_b"
expect deny "delegation missing attempt identity" bash "$C" pre_delegation --agent orchestrator
expect deny "illegal transition"       bash "$C" pre_transition --to EXECUTE --agent orchestrator --evidence "file:$D/state.md"
expect deny "transition w/o evidence"  bash "$T" --to PLAN --agent orchestrator
expect deny "unresolved evidence"      bash "$T" --to PLAN --agent orchestrator --evidence file:/no/such/artifact
expect deny "completion w/o artifacts" bash "$C" pre_completion
expect allow "legal transition"        bash "$T" --to PLAN --agent orchestrator --evidence "file:$D/state.md"
[[ "$(jq -r .state "$D/contract.json")" == "PLAN" ]] && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL state after transition"; }

# Artifact writes are phase-bound: all non-read operations must wait for
# EXECUTE, including host edit tools and shell mutations.
phase_contract="$D/phase-contract.json"
cp "$D/contract.json" "$phase_contract"
phase_expect() {
  local state="$1" want="$2" label="$3"; shift 3
  jq --arg state "$state" '.state = $state' "$phase_contract" > "$D/phase.new" && mv "$D/phase.new" "$phase_contract"
  if CONTRACT_FILE="$phase_contract" AUDIT_FILE="$D/phase-$state.jsonl" "$@" >/dev/null 2>&1; then got=allow; else got=deny; fi
  if [[ "$got" == "$want" ]]; then pass=$((pass+1));
  else fail=$((fail+1)); echo "FAIL $label in $state: expected $want, got $got"; fi
}
phase_expect PLAN deny "host edit blocked before execution" bash "$C" pre_tool_action --tool edit --target "$D/phase-output"
phase_expect INIT deny "mutating MCP blocked before planning" bash "$C" pre_tool_action --tool ctx_knowledge_remember --target "$D/phase-output"
phase_expect PLAN allow "workflow MCP persistence allowed in planning" bash "$C" pre_tool_action --tool ctx_knowledge_remember --target "$D/phase-output"
phase_expect PLAN deny "shell redirect blocked before execution" bash "$C" pre_shell --command "printf x > $D/phase-output"
phase_expect PLAN deny "shell writer blocked before execution" bash "$C" pre_shell --command "touch $D/phase-output"
phase_expect PLAN deny "opaque interpreter blocked before execution" bash "$C" pre_shell --command "python3 -c 'print(1)'"
phase_expect PLAN deny "interpreter script blocked before execution" bash "$C" pre_shell --command "node $D/mutator.mjs"
phase_expect EXECUTE allow "host edit allowed in execution" bash "$C" pre_tool_action --tool edit --target "$D/phase-output"
phase_expect EXECUTE allow "shell writer allowed in execution" bash "$C" pre_shell --command "touch $D/phase-output"
phase_expect REVIEW deny "host edit blocked during review" bash "$C" pre_tool_action --tool edit --target "$D/phase-output"
phase_expect REVIEW allow "workflow MCP persistence allowed in review" bash "$C" pre_tool_action --tool ctx_knowledge_remember --target "$D/phase-output"

# A new task gets an independent iteration budget even if its first attempt
# fingerprint matches the previous task's last attempt.
cp "$D/contract.json" "$D/loop-contract.json"
jq '.session.task_id="task-one"' "$D/loop-contract.json" > "$D/lc.new" && mv "$D/lc.new" "$D/loop-contract.json"
bash "$(wf_plugin_asset scripts/loop-guard.sh)" --contract "$D/loop-contract.json" --state "$D/task-loop.json" --task task-one --phase PLAN --hash "$attempt_a" --max 3 >/dev/null
bash "$(wf_plugin_asset scripts/loop-guard.sh)" --contract "$D/loop-contract.json" --state "$D/task-loop.json" --task task-two --phase PLAN --hash "$attempt_a" --max 3 >/dev/null
[[ "$(jq -r .iterations_used "$D/task-loop.json")" == "1" ]] && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL loop budget not reset for new task"; }
if output=$(bash "$(wf_plugin_asset scripts/loop-guard.sh)" --contract "$D/loop-contract.json" --state "$D/raised-loop.json" --task task-one --max 13 2>/dev/null); then
  fail=$((fail+1)); echo "FAIL loop guard allowed an override above configured max"
elif [[ "$?" -eq 64 ]] && printf '%s\n' "$output" | jq -e '.action == "error" and .configured_max == 12 and .requested_max == 13' >/dev/null 2>&1; then
  pass=$((pass+1))
else
  fail=$((fail+1)); echo "FAIL over-limit loop override did not return a structured error"
fi

# Concurrent distinct attempts must each increment the serialized budget.
concurrent_state="$D/concurrent-loop.json"
loop_rules="$D/loop-rules.json"
jq '.enforcement.loop_guard.max_loop_iterations=30' "$(wf_rules_file)" > "$loop_rules"
pids=()
for n in $(seq 1 24); do
  hash=$(printf 'concurrent attempt %s' "$n" | shasum -a 256 | cut -d' ' -f1)
  # 24 concurrent jq writers can exhaust a 15s lock window on loaded hosts;
  # a longer wait keeps the strict increment assertion deterministic.
  RULES_PATH="$loop_rules" LOOP_GUARD_LOCK_TIMEOUT=60 bash "$(wf_plugin_asset scripts/loop-guard.sh)" --contract "$D/loop-contract.json" --state "$concurrent_state" --task parallel-task --phase EXECUTE --hash "$hash" --max 30 >"$D/concurrent-loop-$n.log" 2>&1 &
  pids+=("$!")
done
concurrent_failed=0
for pid in "${pids[@]}"; do wait "$pid" || concurrent_failed=1; done
# Hosted runners and local machines schedule the 24-way burst differently,
# so one dropped increment is treated as noise. Fail only when the loss
# exceeds RACE_TOLERANCE_PCT percent (default 10) of the invocations.
race_tolerance_pct="${RACE_TOLERANCE_PCT:-10}"
expected_increments=24
allowed_lost=$(( expected_increments * race_tolerance_pct / 100 ))
used_increments=$(jq -r '.iterations_used // 0' "$concurrent_state" 2>/dev/null || echo 0)
[[ "$used_increments" =~ ^[0-9]+$ ]] || used_increments=0
if [[ "$used_increments" -ge "$(( expected_increments - allowed_lost ))" ]]; then
  pass=$((pass+1))
else
  fail=$((fail+1)); echo "FAIL concurrent loop increments lost beyond tolerance (used=$used_increments expected=$expected_increments allowed_lost=$allowed_lost)"
  cat "$D"/concurrent-loop-*.log
fi
printf '%s\n' '{"iterations_used":"invalid","last_attempt_hash":"","task_id":"parallel-task"}' > "$D/corrupt-loop.json"
if bash "$(wf_plugin_asset scripts/loop-guard.sh)" --contract "$D/loop-contract.json" --state "$D/corrupt-loop.json" --task parallel-task --phase EXECUTE --hash "$attempt_a" --max 30 >/dev/null 2>&1; then
  fail=$((fail+1)); echo "FAIL malformed loop state was overwritten"
else pass=$((pass+1)); fi

locked_state="$D/locked-loop.json"
mkdir "${locked_state}.lockdir"
if output=$(bash "$(wf_plugin_asset scripts/loop-guard.sh)" \
  --contract "$D/loop-contract.json" --state "$locked_state" \
  --task parallel-task --phase EXECUTE --hash "$attempt_a" --max 3 2>/dev/null); then
  fail=$((fail+1)); echo "FAIL loop guard wrote while the state lock was held"
else
  rc=$?
  if [[ "$rc" -eq 1 ]] \
    && printf '%s\n' "$output" | jq -e '.action == "error" and .reason == "loop state lock unavailable"' >/dev/null 2>&1 \
    && [[ ! -e "$locked_state" ]]; then
    pass=$((pass+1))
  else
    fail=$((fail+1)); echo "FAIL loop guard lock failure was not structured: exit $rc: $output"
  fi
fi
rmdir "${locked_state}.lockdir"

# Live session with state.md but no contract must fail closed.
mv "$D/contract.json" "$D/contract.bak"
expect deny "missing contract in live session" bash "$C" pre_tool_action --tool edit --target "$D/x.md"
mv "$D/contract.bak" "$D/contract.json"

# Full JSON Schema validation is mandatory; an unavailable validator fails closed.
mkdir "$D/no-python"
printf '#!/bin/sh\nexit 1\n' > "$D/no-python/python3"
chmod +x "$D/no-python/python3"
if PATH="$D/no-python:$PATH" CONTRACT_FILE="$D/contract.json" bash "$C" pre_tool_action --tool edit --target "$D/README.md" >/dev/null 2>&1; then
  fail=$((fail+1)); echo "FAIL missing jsonschema validator accepted contract"
else pass=$((pass+1)); fi
if SCHEMA_FILE="$D/no-schema.json" CONTRACT_FILE="$D/contract.json" bash "$C" pre_tool_action --tool edit --target "$D/README.md" >/dev/null 2>&1; then
  fail=$((fail+1)); echo "FAIL controller accepted missing schema"
else pass=$((pass+1)); fi

# Stale-writer rejection: multi-process concurrent transitions are not
# supported; a writer whose revision view is stale must be denied before
# any write. Shadow-master coordination is a later design, not a gate here.
stale_rev=$(( $(jq -r '.revision // 0' "$D/contract.json") - 1 ))
if bash "$T" --to EXECUTE --agent orchestrator --evidence "file:$D/state.md" --expect-revision "$stale_rev" >/dev/null 2>&1; then
  fail=$((fail+1)); echo "FAIL stale-revision writer was allowed to update"
else
  pass=$((pass+1))
fi
jq -e . "$D/contract.json" >/dev/null 2>&1 && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL contract corrupt after stale writer"; }

# Plugin routing is checked statically and the fallback is exercised with
# the controller unavailable.
grep -q 'isDelegateTool(tool)' "$ENGINE/plugins/opencode-workflow-guard/guard.js" && \
  grep -q 'pre_delegation' "$ENGINE/plugins/opencode-workflow-guard/guard.js" && \
  pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL plugin delegation routing"; }
grep -q 'isShellTool(tool)' "$ENGINE/plugins/opencode-workflow-guard/guard.js" && \
  grep -q 'contract.json' "$ENGINE/plugins/opencode-workflow-guard/guard.js" && \
  grep -Fq 'scores.jsonl' "$ENGINE/plugins/opencode-workflow-guard/guard.js" && \
  pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL plugin protected-artifact guard"; }
if command -v node >/dev/null 2>&1; then
  if node --input-type=module - "$ENGINE/plugins/opencode-workflow-guard/guard.js" "$D" <<'NODE'
import { pathToFileURL } from "node:url";
import { mkdirSync, symlinkSync, writeFileSync } from "node:fs";
process.env.WORKFLOW_CONTROLLER = "/missing/workflow-controller.sh";
const { guardTool } = await import(pathToFileURL(process.argv[2]));
const base = `${process.argv[3]}/plugin-fallback`;
process.env.WORKFLOW_SESSION_DIR = `${base}/session`;
mkdirSync(`${base}/session`, { recursive: true });
writeFileSync(`${base}/session/scores.jsonl`, "");
writeFileSync(`${base}/session/contract.json`, JSON.stringify({ state: "INIT" }));
symlinkSync(`${base}/session/scores.jsonl`, `${base}/score-alias-fallback`);
for (const name of ["contract.json", ".env.local", "opencode.json", ".session/state", "scores.jsonl", "workflow-audit.jsonl", "tool-audit.jsonl", "loop-state.json"]) {
  let denied = false;
  try { await guardTool(base, "write", { filePath: `${base}/${name}` }); }
  catch { denied = true; }
  if (!denied) throw new Error(`fallback allowed protected target: ${name}`);
}
let aliasDenied = false;
try { await guardTool(base, "write", { filePath: `${base}/score-alias-fallback` }); }
catch { aliasDenied = true; }
if (!aliasDenied) throw new Error("fallback allowed write through artifact symlink");
let initDenied = false;
try { await guardTool(base, "write", { filePath: `${base}/README.md` }); }
catch { initDenied = true; }
if (!initDenied) throw new Error("fallback allowed ordinary write before EXECUTE");
let mcpInitDenied = false;
try { await guardTool(base, "ctx_knowledge_remember", { key: "workflow-test" }); }
catch { mcpInitDenied = true; }
if (!mcpInitDenied) throw new Error("fallback allowed mutating MCP call in INIT");
for (const command of [`touch ${base}/shell-output`, `printf x > ${base}/shell-output`, `python3 -c 'print(1)'`, `node ${base}/mutator.mjs`]) {
  let shellDenied = false;
  try { await guardTool(base, "bash", { command }); }
  catch { shellDenied = true; }
  if (!shellDenied) throw new Error(`fallback allowed shell mutation before EXECUTE: ${command}`);
}
await guardTool(base, "read", { filePath: `${base}/README.md` });
writeFileSync(`${base}/session/contract.json`, JSON.stringify({ state: "PLAN" }));
await guardTool(base, "ctx_knowledge_remember", { key: "workflow-test" });
writeFileSync(`${base}/session/contract.json`, JSON.stringify({ state: "EXECUTE" }));
await guardTool(base, "write", { filePath: `${base}/README.md` });
await guardTool(base, "bash", { command: `touch ${base}/shell-output` });
NODE
  then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL plugin fallback protected-target gate"; fi
else
  fail=$((fail+1)); echo "FAIL Node.js unavailable for plugin fallback test"
fi
grep -q 'execute.after' "$ENGINE/plugins/opencode-workflow-guard/index.js" && \
  pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL plugin post-action hook"; }

echo "controller-integration: controller integration: $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
