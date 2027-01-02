#!/usr/bin/env bash
# retrieval-policy.sh — mutating MCP tools, artifact protection, recovery.
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENGINE="$(cd "$SCRIPT_DIR/../../.." && pwd)"
source "$ENGINE/scripts/lib/plugin-assets.sh"
C="$(wf_plugin_asset scripts/workflow-controller.sh)"
G="$ENGINE/plugins/opencode-workflow-guard/guard.js"
P="$(wf_plugin_asset scripts/persist-contract.sh)"
D=$(mktemp -d); trap 'rm -rf "$D"' EXIT
mkdir -p "$D/session" "$D/docs/adr" "$D/.leankg" "$D/pc"
cp "$ENGINE/plugins/opencode-workflow-guard/contract/contract.template.json" "$D/contract.json"
cp "$(wf_rules_file)" "$D/rules.json"
export CONTRACT_FILE="$D/contract.json" RULES_FILE="$D/rules.json" AUDIT_FILE="$D/session/workflow-audit.jsonl"
pass=0; fail=0
ck() { [[ "$2" == "$3" ]] && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL $1: expected $3, got $2"; }; }
ctl() { bash "$C" "$@" >/dev/null 2>&1 && echo allow || echo deny; }

# Classification: state writers match, readers never do; batch args are expanded.
out=$(WORKFLOW_CONTROLLER=/missing RULES_FILE="$D/rules.json" node --input-type=module - "$G" "$D" <<'NODE'
import { pathToFileURL } from "node:url";
const [g, tmp] = process.argv.slice(2);
const m = await import(pathToFileURL(g).href);
const cases = [
  ["codebase-memory-mcp_manage_adr", true], ["codebase-memory-mcp_index_repository", true],
  ["lean-ctx_ctx_knowledge_remember", true], ["lean-ctx_ctx_knowledge_recall", false],
  ["lean-ctx_ctx_read", false], ["context7_query_docs", false],
];
let bad = 0;
for (const [tool, want] of cases) if (m.isMutatingMcpTool(tool) !== want) { console.log("FAIL class", tool); bad++; }
const targets = m.targetsOf({ file_path: "a", paths: ["b", "c"], files: ["d"] });
if (targets.join(",") !== "a,b,c,d") { console.log("FAIL targetsOf", targets.join(",")); bad++; }
try { await m.guardTool(tmp, "server_manage_adr", { file_path: `${tmp}/docs/adr/x.md` }); console.log("FAIL fallback allowed ADR"); bad++; } catch {}
process.exit(bad ? 1 : 0);
NODE
) && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL classification probe: $out"; }

# State gating: ADR writes are illegal in INIT, legal in EXECUTE.
ck "mutating tool in INIT" "$(ctl pre_tool_action --tool server_manage_adr --target "$D/notes.md")" deny
jq --arg D "$D" '.state = "EXECUTE" | .session_bootstrap = {at: "2026-01-01T00:00:00Z", ses_id: "t27-ses", parent_id: null, dir: $D, files_copied: [], engine_version: "0"} | .governance.memory_bootstrap.at = "2026-01-01T00:00:00Z"' "$D/contract.json" > "$D/c.new" && mv "$D/c.new" "$D/contract.json"
ck "mutating tool in EXECUTE" "$(ctl pre_tool_action --tool server_manage_adr --target "$D/notes.md")" allow
ck "protected ADR target" "$(ctl pre_tool_action --tool server_manage_adr --target "$D/docs/adr/x.md")" deny
ck "batch with one protected target" "$(ctl pre_tool_action --tool server_manage_adr --target "$D/notes.md" --target "$D/.leankg/index.db")" deny
ck "shell write to ADR" "$(ctl pre_shell --command "echo x > docs/adr/x.md")" deny
ck "ast-grep -U to ADR" "$(ctl pre_shell --command "ast-grep -U docs/adr/x.md")" deny
ck "chained shell write" "$(ctl pre_shell --command "echo hi && rm session/contract.json")" deny
ck "audit has rule_id + eval_ms" "$(jq -s -r '.[-1] | (.rule_id != null and .eval_ms != null)' "$AUDIT_FILE")" true

# Opt-in heartbeat liveness: enabling the flag blocks unarmed transitions.
jq '.enforcement.require_guard_heartbeat = true' "$D/rules.json" > "$D/rules2.json"
export RULES_FILE="$D/rules2.json"
jq '.session.task_id = "t27-heartbeat"' "$D/contract.json" > "$D/c.new" && mv "$D/c.new" "$D/contract.json"
ck "unarmed delegation" "$(ctl pre_delegation --agent developer --attempt-hash 1111111111111111111111111111111111111111111111111111111111111111)" deny
printf '{"op":"guard_armed","ts":"%s","pid":4242,"session_id":"%s"}\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$(jq -r '.session.task_id // ""' "$D/contract.json")" > "$D/tool-audit.jsonl"
ck "armed delegation" "$(ctl pre_delegation --agent developer --attempt-hash 2222222222222222222222222222222222222222222222222222222222222222)" allow

# Recovery: persist keeps a valid .prev, --restore brings it back.
cp "$ENGINE/plugins/opencode-workflow-guard/contract/contract.template.json" "$D/pc/contract.json"
cp "$D/contract.json" "$D/pc/next.json"
bash "$P" --file "$D/pc/contract.json" --from-file "$D/pc/next.json" >/dev/null 2>&1
ck "snapshot created" "$([[ -f "$D/pc/contract.json.prev" ]] && echo yes || echo no)" yes
printf '{' > "$D/pc/contract.json"
bash "$P" --file "$D/pc/contract.json" --restore >/dev/null 2>&1
ck "restored state" "$(jq -r '.state' "$D/pc/contract.json")" INIT

# Routing policy (AC-2, declarative structure only): the graph stays
# advisory and ctx_impact stays the mandatory pre-edit gate. No runtime
# router is added; these asserts pin the policy shape.
R="$(wf_rules_file)"
ck "routing is object" "$(jq -r '.enforcement.retrieval_and_kg_policy.routing | type' "$R")" object
ck "routing mandatory pre-edit gate" "$(jq -r '.enforcement.retrieval_and_kg_policy.routing.mandatory_pre_edit_gate' "$R")" ctx_impact
ck "code graph advisory only" "$(jq -r '.enforcement.retrieval_and_kg_policy.routing.code_graph.advisory_only' "$R")" true
ck "mutating tool tokens length 22" "$(jq '.enforcement.retrieval_and_kg_policy.mutating_tool_tokens | length' "$R")" 22

echo "retrieval-policy: retrieval/KG policy: $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
