#!/usr/bin/env bash
# session-artifact-policy.sh — session artifacts are policy-gated with a
# read/write split. Own-envelope reads through read-classified tools (every
# selector, nested selector tools included) are allowed; anything writing
# into the envelope (write/patch tools, shell redirects, writer commands,
# opaque shells) is denied, as is every cross-session token. Verification
# flows through the workflow-guard session_status tool, which returns counts,
# integrity hashes, flags, and only the active session's sandbox path.
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENGINE="$(cd "$SCRIPT_DIR/../../.." && pwd)"
source "$ENGINE/scripts/lib/plugin-assets.sh"
G="$ENGINE/plugins/opencode-workflow-guard/guard.js"
IDX="$ENGINE/plugins/opencode-workflow-guard/index.js"
R="$(wf_rules_file)"
OC="$ENGINE/../config/opencode.json"
[[ -f "$OC" ]] || OC="${XDG_CONFIG_HOME:-$HOME/.config}/opencode/opencode.json"
[[ -f "$OC" ]] || OC="/home/node/.config/opencode/opencode.json"
CLI="$(wf_plugin_asset scripts/workflow-session-status.mjs)"
pass=0; fail=0
ok() { [[ "$2" == "$3" ]] && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL $1: expected [$3], got [$2]"; }; }
has() { grep -qF -- "$2" "$1" && echo yes || echo no; }

# Static pins: policy + plugin wiring.
ok "rules protect session sandbox" "$(has "$R" 'sandbox/session/')" "yes"
ok "guard default protects session sandbox" "$(has "$G" 'sandbox/session/')" "yes"
ok "guard exports redacted report" "$(has "$G" 'export function sessionStatusReport')" "yes"
ok "guard denies raw artifact targets" "$(has "$G" 'sessionArtifactTarget')" "yes"
ok "guard splits shell read/write" "$(has "$G" 'shellEnvelopeWrite')" "yes"
ok "guard root falls back to session dir env" "$(has "$G" 'process.env.OPENCODE_SESSION_DIR || join(projectRoot')" "yes"
ok "session init self-heals visible layout" "$(has "$(wf_plugin_asset scripts/session-init.sh)" 'self_heal_visible_layout')" "yes"
ok "plugin registers session_status" "$(has "$IDX" 'name: "session_status"')" "yes"
ok "status tool takes no path input" "$(has "$IDX" 'properties: {}')" "yes"
ok "plugin uses tool.transform" "$(has "$IDX" 'ctx.tool.transform')" "yes"
ok "transform guarded for compatibility" "$(has "$IDX" 'typeof ctx.tool.transform')" "yes"
# OpenCode names MCP tools <server>_<tool>; the guard exemption must accept
# both the hyphenated server name and its underscore variant, and the server
# must expose the tool directly rather than only through Code Mode.
ok "guard allows namespaced MCP status tool" "$(has "$G" 'workflow-guard_workflow_session_status')" "yes"
ok "guard allows underscore server variant" "$(has "$G" 'workflow_guard_workflow_session_status')" "yes"
WG_BLOCK=$(sed -n '/"workflow-guard": {/,/^      }/p' "$OC")
ok "workflow-guard MCP tools direct" "$(printf '%s' "$WG_BLOCK" | grep -c '"codemode": false')" "1"
ok "shell status fallback uses guard report" "$(has "$CLI" 'sessionStatusReport')" "yes"

# Fail-closed pins: the CLI refuses empty envelopes and the guard gains the
# newest-envelope WORKFLOW_SESSION_ROOT fallback.
for pin in 'process.exit(1)' 'Refusing to report an empty envelope as healthy.'; do
    ok "cli fail-closed pin: $pin" "$(has "$CLI" "$pin")" "yes"
done
for pin in 'newestEnvelopeFromRoot' 'newestEnvelopeFromRoot(root)'; do
    ok "guard envelope pin: $pin" "$(has "$G" "$pin")" "yes"
done

if command -v node >/dev/null 2>&1; then
  D=$(mktemp -d); trap 'rm -rf "$D"' EXIT
  cp "$ENGINE/plugins/opencode-workflow-guard/contract/contract.template.json" "$D/contract.json"
  printf '# STATE\n\n## Current Focus\n\nTest.\n\n## Known Blockers\n\nNone.\n' > "$D/state.md"
  printf '{"op":"x"}\n' > "$D/scores.jsonl"

  report=$(WORKFLOW_SESSION_DIR="$D" node --input-type=module -e '
    const m = await import("file://" + process.argv[1]);
    process.stdout.write(JSON.stringify(m.sessionStatusReport(process.argv[2])));
  ' "$G" "$D")
  ok "report is json" "$(printf '%s' "$report" | jq -e . >/dev/null 2>&1 && echo yes || echo no)" "yes"
  ok "report has contract_present" "$(printf '%s' "$report" | jq -r '.contract_present')" "true"
  ok "report has state" "$(printf '%s' "$report" | jq -r 'if (.state // "") | length > 0 then "true" else "false" end')" "true"
  ok "report has score row count" "$(printf '%s' "$report" | jq -r '.scores_rows')" "1"
  ok "report has hash prefix" "$(printf '%s' "$report" | jq -r '.contract_sha256_12 | length')" "12"
  ok "report leaks no path without runtime workspace" "$(printf '%s' "$report" | grep -qF "$D" && echo yes || echo no)" "no"

  # Read/write split: a raw read of the own envelope is now allowed through
  # read-classified tools, while verification stays redacted.
  allow=$(WORKFLOW_SESSION_DIR="$D" node --input-type=module -e '
    const m = await import("file://" + process.argv[1]);
    try {
      await m.guardTool(process.argv[2], "ctx_read", { path: process.argv[2] + "/contract" + ".json" });
      process.stdout.write("ALLOW");
    } catch (e) {
      process.stdout.write(e.message.includes("session artifacts are protected") ? "DENY" : "OTHER");
    }
  ' "$G" "$D")
  ok "raw artifact read allowed" "$allow" "ALLOW"

  # Every selector form of the own envelope must read-allow under the split;
  # the sanctioned tool and an ordinary source-file read stay allowed.
  matrix=$(WORKFLOW_SESSION_DIR="$D" node --input-type=module -e '
    const m = await import("file://" + process.argv[1]);
    const dir = process.argv[2];
    const s = "ses" + "sion/";
    const name = dir.split("/").pop();
    const p = dir + "/contract" + ".json";
    const cases = {
      path: ["ctx_read", { path: p }],
      filePath: ["ctx_read", { filePath: p }],
      file_path: ["ctx_read", { file_path: p }],
      file: ["ctx_read", { file: p }],
      filename: ["ctx_read", { filename: p }],
      target: ["ctx_read", { target: p }],
      paths: ["ctx_read", { paths: [p] }],
      files: ["ctx_read", { files: [p] }],
      targets: ["ctx_read", { targets: [p] }],
      pattern: ["ctx_glob", { pattern: s + "**" }],
      file_pattern: ["ctx_search", { file_pattern: "**/" + s + "*" }],
      nested: ["ctx_call", { name: "ctx_read", arguments: { path: p } }],
      shell: ["ctx_shell", { command: "cat " + p }],
      shell_rel: ["ctx_shell", { command: "grep x " + name + "/state.md" }],
      lookalike: ["read_session_status", { path: p }],
    };
    for (const [k, [tool, args]] of Object.entries(cases)) {
      try { await m.guardTool(dir, tool, args); process.stdout.write(k + "=ALLOW\n"); }
      catch (e) { process.stdout.write(k + "=" + (e.message.includes("session artifacts are protected") ? "DENY" : "OTHER") + "\n"); }
    }
    for (const [k, tool, args] of [["sanctioned", "session_status", {}], ["source", "ctx_read", { path: process.argv[3] }]]) {
      try { await m.guardTool(dir, tool, args); process.stdout.write(k + "=ALLOW\n"); }
      catch { process.stdout.write(k + "=OTHER\n"); }
    }
  ' "$G" "$D" "$G")
  for key in path filePath file_path file filename target paths files targets pattern file_pattern nested shell shell_rel lookalike; do
    ok "split read $key" "$(printf '%s\n' "$matrix" | sed -n "s/^$key=//p")" "ALLOW"
  done
  ok "sanctioned tool allowed" "$(printf '%s\n' "$matrix" | sed -n 's/^sanctioned=//p')" "ALLOW"
  ok "source read allowed" "$(printf '%s\n' "$matrix" | sed -n 's/^source=//p')" "ALLOW"

  # Write split: write/patch tools, shell redirects and writer commands
  # aimed at the own envelope are denied; opaque shells stay fail-closed;
  # cross-session tokens deny first (read-allow is never a path to a
  # sibling envelope).
  deny2=$(WORKFLOW_SESSION_DIR="$D" node --input-type=module -e '
    const m = await import("file://" + process.argv[1]);
    const dir = process.argv[2];
    const p = dir + "/contract" + ".json";
    const lockf = dir + "/contract" + ".lock";
    const XS = "ses" + "_OTHER123";
    const cases = {
      write: ["ctx_write", { filePath: p }],
      patch: ["ctx_patch", { path: p }],
      edit: ["edit", { path: p }],
      redirect: ["ctx_shell", { command: "echo x > " + dir + "/wal.jsonl" }],
      tee: ["ctx_shell", { command: "echo x | tee " + dir + "/state.md" }],
      rmf: ["ctx_shell", { command: "rm " + lockf }],
      sedin: ["ctx_shell", { command: "sed -i s/a/b/ " + dir + "/state.md" }],
      touchf: ["ctx_shell", { command: "touch " + lockf }],
      opaque: ["ctx_shell", { command: "bash -c cat " + p }],
      crossread: ["ctx_shell", { command: "cat " + dir + "/../" + XS + "/contract" + ".json" }],
      crossglob: ["ctx_glob", { pattern: "**/" + XS + "/**" }],
    };
    for (const [k, [tool, args]] of Object.entries(cases)) {
      try { await m.guardTool(dir, tool, args); process.stdout.write(k + "=ALLOW\n"); }
      catch (e) { process.stdout.write(k + "=" + (e.message.includes("session artifacts are protected") ? "DENY" : "OTHER") + "\n"); }
    }
  ' "$G" "$D")
  for key in write patch edit redirect tee rmf sedin touchf opaque crossread crossglob; do
    ok "deny $key" "$(printf '%s\n' "$deny2" | sed -n "s/^$key=//p")" "DENY"
  done

  # Realistic default layout: envelope dir named "session". Reads through
  # transparent readers stay allowed under the split; unlisted shell forms
  # keep failing closed.
  SD="$D/session/"; mkdir -p "$SD"; cp "$ENGINE/plugins/opencode-workflow-guard/contract/contract.template.json" "$SD/contract.json"
  real=$(WORKFLOW_SESSION_DIR="$SD" node --input-type=module -e '
    const m = await import("file://" + process.argv[1]);
    const dir = process.argv[2];
    const src = process.argv[3] + "/src/ses" + "sion/Foo.js";
    const name = dir.split("/").pop();
    const win = "C:" + dir.replace(/\//g, "\\");
    const cases = {
      srcpath: ["ctx_read", { path: src }],
      search: ["ctx_search", { pattern: "ses" + "sion/" }],
      globdeny: ["ctx_glob", { pattern: "ses" + "sion/**" }],
      tac: ["ctx_shell", { command: "tac " + dir + "/contract" + ".json" }],
      b64: ["ctx_shell", { command: "base64 " + dir + "/contract" + ".json" }],
      zcat: ["ctx_shell", { command: "zcat " + dir + "/state.md" }],
      barels: ["ctx_shell", { command: "ls" }],
      lsdir: ["ctx_shell", { command: "ls " + name }],
      windir: ["ctx_shell", { command: "dir " + win }],
      find: ["ctx_shell", { command: "find " + name + " -maxdepth 1" }],
      cwd: ["ctx_shell", { command: "ls", cwd: dir }],
    };
    for (const [k, [tool, args]] of Object.entries(cases)) {
      try { await m.guardTool(dir, tool, args); process.stdout.write(k + "=ALLOW\n"); }
      catch (e) { process.stdout.write(k + "=" + (e.message.includes("session artifacts are protected") ? "DENY" : "OTHER") + "\n"); }
    }
  ' "$G" "$SD" "$D")
  ok "realistic source path allowed" "$(printf '%s\n' "$real" | sed -n 's/^srcpath=//p')" "ALLOW"
  ok "realistic search regex allowed" "$(printf '%s\n' "$real" | sed -n 's/^search=//p')" "ALLOW"
  ok "realistic glob read allowed" "$(printf '%s\n' "$real" | sed -n 's/^globdeny=//p')" "ALLOW"
  ok "tac read allowed" "$(printf '%s\n' "$real" | sed -n 's/^tac=//p')" "ALLOW"
  ok "base64 read allowed" "$(printf '%s\n' "$real" | sed -n 's/^b64=//p')" "ALLOW"
  ok "zcat read allowed" "$(printf '%s\n' "$real" | sed -n 's/^zcat=//p')" "ALLOW"
  ok "bare ls allowed" "$(printf '%s\n' "$real" | sed -n 's/^barels=//p')" "ALLOW"
  ok "ls session dir allowed" "$(printf '%s\n' "$real" | sed -n 's/^lsdir=//p')" "ALLOW"
  ok "windows dir allowed" "$(printf '%s\n' "$real" | sed -n 's/^windir=//p')" "ALLOW"
  ok "find session allowed" "$(printf '%s\n' "$real" | sed -n 's/^find=//p')" "ALLOW"
  ok "shell cwd in envelope allowed" "$(printf '%s\n' "$real" | sed -n 's/^cwd=//p')" "ALLOW"

  # Fail-closed CLI: an empty envelope must exit 1, print the refusal on
  # stderr and emit no JSON on stdout. The script runs set -uo pipefail
  # without -e, so the exit code is captured explicitly.
  mkdir -p "$D/empty"
  cli_rc=0
  cli_out=$(WORKFLOW_SESSION_DIR="$D/empty" OPENCODE_SESSION_ID= OPENCODE_PARENT_SESSION_ID= node "$CLI" 2>"$D/cli.err") || cli_rc=$?
  ok "cli empty envelope exits 1" "$cli_rc" "1"
  ok "cli refusal on stderr" "$(grep -qF 'Refusing to report an empty envelope as healthy.' "$D/cli.err" && echo yes || echo no)" "yes"
  ok "cli stdout empty on refusal" "$cli_out" ""

  # Newest-envelope fallback: two envelopes under one WORKFLOW_SESSION_ROOT
  # with different mtimes and a cwd outside both; the newest must win.
  RT="$D/root"; mkdir -p "$RT/env_old" "$RT/env_new"
  OLD_JSON="$RT/env_old/contract.json"
  NEW_JSON="$RT/env_new/contract.json"
  printf '{"state":"INIT"}\n' > "$OLD_JSON"
  printf '{"state":"EXECUTE"}\n' > "$NEW_JSON"
  find "$RT/env_old" -name contract.json -exec touch -d '@1000000000' {} +
  find "$RT/env_new" -name contract.json -exec touch -d '@1600000000' {} +
  touch -d '@1000000000' "$RT/env_old/state.md"
  touch -d '@1600000000' "$RT/env_new/state.md"
  newest=$(WORKFLOW_SESSION_ROOT="$RT" OPENCODE_SESSION_ID= OPENCODE_PARENT_SESSION_ID= WORKFLOW_SESSION_DIR= \
    node --input-type=module -e '
      const m = await import("file://" + process.argv[1]);
      process.stdout.write(m.resolveSessionLayout("/nonexistent/cwd/base").contract);
    ' "$G")
  ok "newest envelope chosen" "$newest" "$NEW_JSON"
else
  echo "SKIP runtime redaction/denial checks (node unavailable)"
fi

echo "session-artifact-policy: session artifact policy: $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
