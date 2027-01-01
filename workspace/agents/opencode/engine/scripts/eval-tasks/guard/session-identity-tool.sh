#!/usr/bin/env bash
# session-identity-tool.sh — an agent can resolve its own session identity.
# Option 1: a call-only custom tool registered by the workflow-guard plugin
# through ctx.tool.transform (the only discovery path in OpenCode 2.x).
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENGINE="$(cd "$SCRIPT_DIR/../../.." && pwd)"
source "$ENGINE/scripts/lib/plugin-assets.sh"
IDX="$ENGINE/plugins/opencode-workflow-guard/index.js"
G="$ENGINE/plugins/opencode-workflow-guard/guard.js"
R="$(wf_rules_file)"
OC="$ENGINE/../config/opencode.json"
ORCH="$ENGINE/agents/orchestrator.md"
pass=0; fail=0
ok() { [[ "$2" == "$3" ]] && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL $1: expected [$3], got [$2]"; }; }
has() { grep -qF -- "$2" "$1" && echo yes || echo no; }

# Static pins: registration + read classification in both policy layers.
ok "plugin registers get_session_id" "$(has "$IDX" 'name: "get_session_id"')" "yes"
ok "tool returns structured session id" "$(has "$IDX" 'sessionID: adopted.sessionID')" "yes"
ok "tool returns parent id" "$(has "$IDX" 'parentID: adopted.parentID')" "yes"
ok "tool has structured failure branch" "$(has "$IDX" 'ok: false')" "yes"
ok "tool takes no input path" "$(has "$IDX" 'additionalProperties: false')" "yes"
ok "hook gates actions without identity" "$(has "$IDX" 'requireSessionIdentity(adopted, event.tool)')" "yes"
ok "rules classify tool as read" "$(has "$R" '"get_session_id": "read"')" "yes"
ok "guard fallback classifies read" "$(has "$G" 'get_session_id: "read"')" "yes"
ok "OpenCode explicitly allows identity tool" "$(jq -r '.permissions[] | select(.action == "get_session_id" and .effect == "allow") | .action' "$OC")" "get_session_id"
ok "OpenCode explicitly allows status tool" "$(jq -r '.permissions[] | select(.action == "workflow_session_status" and .effect == "allow") | .action' "$OC")" "workflow_session_status"
ok "OpenCode allows hyphenated MCP status tool" "$(jq -r '.permissions[] | select(.action == "workflow-guard_workflow_session_status" and .effect == "allow") | .action' "$OC")" "workflow-guard_workflow_session_status"
ok "OpenCode allows underscored MCP status tool" "$(jq -r '.permissions[] | select(.action == "workflow_guard_workflow_session_status" and .effect == "allow") | .action' "$OC")" "workflow_guard_workflow_session_status"
ok "orchestrator explicitly allows identity tool" "$(has "$ORCH" 'get_session_id: allow')" "yes"
ok "orchestrator explicitly allows status tool" "$(has "$ORCH" 'workflow_session_status: allow')" "yes"

if command -v node >/dev/null 2>&1; then
  D=$(mktemp -d); trap 'rm -rf "$D"' EXIT
  printf '{"state":"COMPLETE"}\n' > "$D/contract.json"
  printf '# STATE\n\n## Current Focus\n\nTest.\n\n## Known Blockers\n\nNone.\n' > "$D/state.md"
  I=$(mktemp -d); printf '{"state":"INIT"}\n' > "$I/contract.json"
  printf '# STATE\n\n## Current Focus\n\nTest.\n\n## Known Blockers\n\nNone.\n' > "$I/state.md"

  out=$(RULES_FILE="$R" node --input-type=module -e '
    const m = await import("file://" + process.argv[1]);
    const gmod = await import("file://" + process.argv[3]);
    const dir = process.argv[2];
    const tools = [];
    const hooks = {};
    delete process.env.OPENCODE_SESSION_ID;
    delete process.env.OPENCODE_PARENT_SESSION_ID;
    const ctx = {
      tool: {
        hook: async (name, fn) => { hooks[name] = fn; },
        transform: async (fn) => fn({ add: (t) => tools.push(t), namespace: () => {} }),
      },
      location: { directory: dir },
    };
    await m.v2.setup(ctx);
    const t = tools.find((x) => x.name === "get_session_id");
    if (!t) { process.stdout.write(JSON.stringify({ found: false })); process.exit(0); }
    let noIdentityDenied = false;
    try { await hooks["execute.before"]({ tool: "bash", args: { command: "echo unsafe" } }); }
    catch (e) { noIdentityDenied = String(e.message || e).includes("runtime session identity is unavailable"); }
    let identityToolAllowed = true;
    try { await hooks["execute.before"]({ tool: "get_session_id", args: {} }); }
    catch { identityToolAllowed = false; }
    let anonymousBootstrapDenied = false;
    try { gmod.ensureEnvelope(dir); }
    catch (e) { anonymousBootstrapDenied = String(e.message || e).includes("runtime session identity is unavailable"); }
    const legacyHooks = await m.server({ directory: dir });
    let legacyNoIdentityDenied = false;
    try { await legacyHooks["tool.execute.before"]({ tool: "bash" }, { args: { command: "echo unsafe" } }); }
    catch (e) { legacyNoIdentityDenied = String(e.message || e).includes("runtime session identity is unavailable"); }
    let legacyIdentityToolAllowed = true;
    try { await legacyHooks["tool.execute.before"]({ tool: "get_session_id" }, { args: {} }); }
    catch { legacyIdentityToolAllowed = false; }
    const good = JSON.parse((await t.execute({}, { sessionID: "ses_t37", messageID: "msg_t37", agent: "orchestrator" })).content);
    const bad = JSON.parse((await t.execute({}, {})).content);
    let gated = "no";
    try { await gmod.guardTool(dir, "get_session_id", {}); } catch (e) { gated = "yes:" + (e.message || String(e)); }
    let gatedInit = "no";
    process.env.WORKFLOW_SESSION_DIR = process.argv[4];
    try { await gmod.guardTool(process.argv[4], "get_session_id", {}); } catch (e) { gatedInit = "yes:" + (e.message || String(e)); }
    process.stdout.write(JSON.stringify({
      found: true,
      registeredCount: tools.length,
      noIdentityDenied,
      identityToolAllowed,
      anonymousBootstrapDenied,
      anonymousSessionDirCreated: fs.existsSync(path.join(dir, "session")),
      legacyNoIdentityDenied,
      legacyIdentityToolAllowed,
      ok: good.ok,
      sessionID: good.sessionID,
      messageID: good.messageID,
      agent: good.agent,
      hasDirectory: typeof good.directory === "string" && good.directory.length > 0,
      worktreeIsNull: good.worktree === null,
      noInput: Object.keys(t.input?.properties || {}).length === 0,
      badOk: bad.ok,
      badError: typeof bad.error === "string",
      gated,
      gatedInit,
    }));
  ' "$IDX" "$D" "$G" "$I")

  ok "tool discovered by mock host" "$(printf '%s' "$out" | jq -r '.found')" "true"
  ok "session_status still registered" "$(printf '%s' "$out" | jq -r '.registeredCount >= 2')" "true"
  ok "other tools denied without runtime identity" "$(printf '%s' "$out" | jq -r '.noIdentityDenied')" "true"
  ok "identity discovery tool remains available" "$(printf '%s' "$out" | jq -r '.identityToolAllowed')" "true"
  ok "anonymous bootstrap denied" "$(printf '%s' "$out" | jq -r '.anonymousBootstrapDenied')" "true"
  ok "anonymous session directory not created" "$(printf '%s' "$out" | jq -r '.anonymousSessionDirCreated')" "false"
  ok "legacy hook denies actions without identity" "$(printf '%s' "$out" | jq -r '.legacyNoIdentityDenied')" "true"
  ok "legacy hook permits identity discovery" "$(printf '%s' "$out" | jq -r '.legacyIdentityToolAllowed')" "true"
  ok "execute reports ok" "$(printf '%s' "$out" | jq -r '.ok')" "true"
  ok "sessionID propagated" "$(printf '%s' "$out" | jq -r '.sessionID')" "ses_t37"
  ok "messageID propagated" "$(printf '%s' "$out" | jq -r '.messageID')" "msg_t37"
  ok "agent propagated" "$(printf '%s' "$out" | jq -r '.agent')" "orchestrator"
  ok "directory captured" "$(printf '%s' "$out" | jq -r '.hasDirectory')" "true"
  ok "worktree defaults null" "$(printf '%s' "$out" | jq -r '.worktreeIsNull')" "true"
  ok "no input properties" "$(printf '%s' "$out" | jq -r '.noInput')" "true"
  ok "missing context fails structured" "$(printf '%s' "$out" | jq -r '.badOk')" "false"
  ok "missing context has error" "$(printf '%s' "$out" | jq -r '.badError')" "true"
  ok "read tool not gated in COMPLETE" "$(printf '%s' "$out" | jq -r '.gated')" "no"
  ok "read tool not gated in INIT" "$(printf '%s' "$out" | jq -r '.gatedInit')" "no"
  # worktree null is a deliberate default (V2 context has no worktree field),
  # not evidence that the mock host supplied the value.
else
  echo "SKIP runtime checks (node unavailable)"
fi

echo "session-identity-tool: get_session_id tool: $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
