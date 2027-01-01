#!/usr/bin/env bash
# plugin-registration.sh — guard registration is checked, not assumed.
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
S="$SCRIPT_DIR/../../check-plugin-registration.sh"
D=$(mktemp -d); trap 'rm -rf "$D"' EXIT
mkdir -p "$D/plugin"
printf 'export const x = 1;\n' > "$D/plugin/guard.js"
printf 'export const y = 2;\n' > "$D/plugin/index.js"
printf '{"name":"workflow-guard"}\n' > "$D/plugin/package.json"
printf '{"plugins":["%s"]}' "$D/plugin" > "$D/ok.json"
printf '{"plugins":[]}' > "$D/empty.json"
pass=0; fail=0
run() { bash "$S" "$1" "$D/plugin" 2>/dev/null; return $?; }
check() {
  local label="$1" cfg="$2" key="$3" want="$4" out rc
  out=$(run "$cfg"); rc=$?
  got=$(printf '%s\n' "$out" | jq -r "$key")
  [[ "$got" == "$want" ]] && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL $label: $key expected $want, got $got"; }
  echo "$rc" > "$D/last_rc"
}
check "registered" "$D/ok.json" ".status" "registered"
[[ "$(cat "$D/last_rc")" == "0" ]] && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL registered rc"; }
check "not registered" "$D/empty.json" ".status" "not_registered"
[[ "$(cat "$D/last_rc")" == "1" ]] && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL not registered rc"; }
check "config missing" "$D/nope.json" ".status" "config_missing"
[[ "$(cat "$D/last_rc")" == "2" ]] && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL missing rc"; }
out=$(env PATH=/usr/bin:/bin bash "$S" "$D/ok.json" "$D/plugin" 2>/dev/null); rc=$?
[[ "$(printf '%s' "$out" | jq -r '.node_available')" == "false" && "$rc" == "1" ]] && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL node unavailable rc/flag"; }
# All conventional entrypoints must be gone for files_missing: package.json
# alone does not make a directory a plugin.
rm "$D/plugin/index.js" "$D/plugin/guard.js"
check "files missing" "$D/ok.json" ".status" "files_missing"

# TypeScript-only plugin: package.json + index.ts with no JS files is a valid
# conventional layout - the gate must accept it (the Firecrawl plugin declares
# "main": "index.ts" and "exports": {".": "./index.ts"} with no JS files).
mkdir -p "$D/ts-plugin"
printf 'export const greeting = "hi";\n' > "$D/ts-plugin/index.ts"
printf '{"name":"ts-plugin","main":"index.ts","exports":{".":"./index.ts"}}' > "$D/ts-plugin/package.json"
printf '{"plugins":["%s"]}' "$D/ts-plugin" > "$D/ts.json"
out=$(bash "$S" "$D/ts.json" "$D/ts-plugin" 2>/dev/null); ts_rc=$?
[[ "$(printf '%s' "$out" | jq -r '.status')" == "registered" ]] && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL ts plugin: status expected registered, got $(printf '%s' "$out" | jq -r '.status')"; }
[[ "$(printf '%s' "$out" | jq -r '.files_ok')" == "true" ]] && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL ts plugin: files_ok expected true"; }
[[ "$ts_rc" == "0" ]] && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL ts plugin: expected rc 0, got $ts_rc"; }

# index.ts without package.json is still files_missing: the manifest is what
# makes a directory resolvable as a plugin.
mkdir -p "$D/ts-no-pkg"
printf 'export const x = 1;\n' > "$D/ts-no-pkg/index.ts"
printf '{"plugins":["%s"]}' "$D/ts-no-pkg" > "$D/ts-no-pkg.json"
out=$(bash "$S" "$D/ts-no-pkg.json" "$D/ts-no-pkg" 2>/dev/null); ts_rc=$?
[[ "$(printf '%s' "$out" | jq -r '.status')" == "files_missing" ]] && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL ts no pkg: status expected files_missing, got $(printf '%s' "$out" | jq -r '.status')"; }
[[ "$ts_rc" == "1" ]] && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL ts no pkg: expected rc 1, got $ts_rc"; }

# Guard shape probe: names are normalized by token, so any MCP host prefix
# works; setup() must register both hooks and leave a session-bound heartbeat.
GUARD="$SCRIPT_DIR/../../../plugins/opencode-workflow-guard"
if command -v node >/dev/null 2>&1; then
  out=$(node --input-type=module - "$GUARD" "$D" <<'NODE'
import { pathToFileURL } from "node:url";
const [dir, tmp] = process.argv.slice(2);
const g = await import(pathToFileURL(dir + "/guard.js").href);
const mod = await import(pathToFileURL(dir + "/index.js").href);
const cases = [
  ["shell", "bash", true], ["shell", "ctx_shell", true],
  ["shell", "server_ctx_shell", true], ["shell", "context7_query_docs", false],
  ["guarded", "edit", true], ["guarded", "server_ctx_patch", true],
  ["guarded", "read", false],
  ["delegate", "subagent", true], ["delegate", "server_task", true],
  ["delegate", "context7_query_docs", false],
];
let fail = 0;
for (const [kind, tool, want] of cases) {
  const got = kind === "shell" ? g.isShellTool(tool)
    : kind === "guarded" ? g.isGuardedTool(tool) : g.isDelegateTool(tool);
  if (got !== want) { console.log("FAIL normalize", kind, tool, "got", got); fail++; }
}
if (g.targetOf({ path: "x" }) !== "x" || g.targetOf({ file_path: "y" }) !== "y") {
  console.log("FAIL targetOf"); fail++;
}
delete process.env.OPENCODE_SESSION_ID;
delete process.env.OPENCODE_PARENT_SESSION_ID;
const hooks = [];
await mod.v2.setup({ sessionID: "ses_t14", tool: { hook: async (name) => hooks.push(name) }, location: { directory: tmp } });
if (!hooks.includes("execute.before") || !hooks.includes("execute.after")) {
  console.log("FAIL hooks", hooks.join(",")); fail++;
}
const { readFileSync } = await import("node:fs");
if (!readFileSync(tmp + "/session/ses_t14/tool-audit.jsonl", "utf8").includes("guard_armed")) {
  console.log("FAIL heartbeat"); fail++;
}
process.exit(fail ? 1 : 0);
NODE
  ) && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL guard normalization/arming probe: $out"; }

  # End-to-end: an MCP-prefixed tool name must reach the controller and be
  # denied on protected artifacts. Bare-name sets used to miss this entirely.
  mkdir -p "$D/session"
  cp "$SCRIPT_DIR/../../../plugins/opencode-workflow-guard/contract/contract.template.json" "$D/session/contract.json"
  out=$(WORKFLOW_CONTROLLER="$SCRIPT_DIR/../../workflow-controller.sh" node --input-type=module - "$GUARD" "$D" <<'NODE'
import { pathToFileURL } from "node:url";
const [dir, tmp] = process.argv.slice(2);
const { guardTool } = await import(pathToFileURL(dir + "/guard.js").href);
let fail = 0;
async function denied(label, tool, args) {
  try { await guardTool(tmp, tool, args); console.log("FAIL allowed", label); fail++; }
  catch { /* expected denial */ }
}
await denied("namespaced patch to contract.json", "lean-ctx_ctx_patch", { file_path: `${tmp}/session/contract.json` });
await denied("namespaced shell write to contract.json", "lean-ctx_ctx_shell", { command: `echo x > ${tmp}/session/contract.json` });
const { readFileSync } = await import("node:fs");
const log = readFileSync(`${tmp}/session/workflow-audit.jsonl`, "utf8");
if (!log.includes("pre_tool_action") || !log.includes("pre_shell")) { console.log("FAIL no controller audit"); fail++; }
process.exit(fail ? 1 : 0);
NODE
  ) && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL namespaced end-to-end gate: $out"; }
fi

# cbmcp battery: heartbeat statuses are consumer-side visibility only - rc
# stays 0 in every heartbeat branch and boot never hard-fails. The fixture
# directory MUST be named literally opencode-cbmcp: the checker gates the
# heartbeat scan on basename "$PLUGIN" == "opencode-cbmcp", so a generic
# dir name leaves heartbeat=skipped and the missing-status assert cannot
# pass. CBMCP_TOOL_AUDIT is pinned per case so the scan never depends on
# the runner's cwd.
mkdir -p "$D/opencode-cbmcp"
printf 'export const placeholder = true;' > "$D/opencode-cbmcp/index.ts"
printf '{"name":"opencode-cbmcp","exports":{"./index":"./index.ts"}}' > "$D/opencode-cbmcp/package.json"
printf '{"plugins":["%s"]}' "$D/opencode-cbmcp" > "$D/cbmcp.json"
CB_CFG="$D/cbmcp.json"; CB_PLUGIN="$D/opencode-cbmcp"; CB_NOAUDIT="$D/does-not-exist.jsonl"
cbmcp_check() {
  local label="$1" audit="$2" key="$3" want="$4" out rc got
  out=$(CBMCP_TOOL_AUDIT="$audit" bash "$S" "$CB_CFG" "$CB_PLUGIN" 2>/dev/null); rc=$?
  got=$(echo "$out" | jq -r "$key")
  [[ "$got" == "$want" ]] && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL $label: $key expected $want, got $got"; }
  [[ "$rc" == "0" ]] && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL $label: expected rc 0, got $rc"; }
}
# 1. No ledger: heartbeat skipped with a stderr notice, status registered.
cbmcp_check "cbmcp no audit: status" "$CB_NOAUDIT" ".status" "registered"
cbmcp_check "cbmcp no audit: heartbeat" "$CB_NOAUDIT" ".heartbeat" "skipped"
CBMCP_TOOL_AUDIT="$CB_NOAUDIT" bash "$S" "$CB_CFG" "$CB_PLUGIN" >/dev/null 2>"$D/cbmcp-notice.txt"
grep -q "notice: cbmcp_armed scan skipped" "$D/cbmcp-notice.txt" && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL cbmcp no audit: skipped notice missing"; }
# 2. Armed: cbmcp_armed at setup time -> status registered, heartbeat present.
mkdir -p "$D/cb-session"
printf '{"ts":"2026-01-01T00:00:00Z","op":"cbmcp_armed"}' > "$D/cb-session/tool-audit.jsonl"
cbmcp_check "cbmcp armed: status" "$D/cb-session/tool-audit.jsonl" ".status" "registered"
cbmcp_check "cbmcp armed: heartbeat" "$D/cb-session/tool-audit.jsonl" ".heartbeat" "present"
# 3. Ledger without the armed marker: distinct registered_heartbeat_missing,
#    rc 0; tools_verified stays an informational JSON field.
printf '{"ts":"2026-01-01T00:00:00Z","op":"unrelated_op"}' > "$D/cb-session/tool-audit.jsonl"
cbmcp_check "cbmcp other op: status" "$D/cb-session/tool-audit.jsonl" ".status" "registered_heartbeat_missing"
cbmcp_check "cbmcp other op: heartbeat" "$D/cb-session/tool-audit.jsonl" ".heartbeat" "absent"
cbmcp_check "cbmcp other op: tools_verified informational" "$D/cb-session/tool-audit.jsonl" ".tools_verified" "absent"

echo "plugin-registration: plugin registration: $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
