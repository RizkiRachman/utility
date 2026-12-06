#!/usr/bin/env bash
# T36-session-artifact-policy.sh — session artifacts are opaque to agents.
# Raw reads are denied; verification flows through the workflow-guard
# session_status tool, which returns only counts, integrity hashes and flags.
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENGINE="$(cd "$SCRIPT_DIR/../.." && pwd)"
G="$ENGINE/plugins/opencode-workflow-guard/guard.js"
IDX="$ENGINE/plugins/opencode-workflow-guard/index.js"
R="$ENGINE/rules/rules.json"
OC="$ENGINE/../config/opencode.json"
[[ -f "$OC" ]] || OC="${XDG_CONFIG_HOME:-$HOME/.config}/opencode/opencode.json"
[[ -f "$OC" ]] || OC="/home/node/.config/opencode/opencode.json"
CLI="$ENGINE/scripts/workflow-session-status.mjs"
pass=0; fail=0
ok() { [[ "$2" == "$3" ]] && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL $1: expected [$3], got [$2]"; }; }
has() { grep -qF -- "$2" "$1" && echo yes || echo no; }

# Static pins: policy + plugin wiring.
ok "rules protect session sandbox" "$(has "$R" 'sandbox/session/')" "yes"
ok "guard default protects session sandbox" "$(has "$G" 'sandbox/session/')" "yes"
ok "guard exports redacted report" "$(has "$G" 'export function sessionStatusReport')" "yes"
ok "guard denies raw artifact targets" "$(has "$G" 'sessionArtifactTarget')" "yes"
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
  cp "$ENGINE/contract/contract.template.json" "$D/contract.json"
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
  ok "report leaks no path" "$(printf '%s' "$report" | grep -qF "$D" && echo yes || echo no)" "no"

  denial=$(WORKFLOW_SESSION_DIR="$D" node --input-type=module -e '
    const m = await import("file://" + process.argv[1]);
    try {
      await m.guardTool(process.argv[2], "ctx_read", { path: process.argv[2] + "/contract.json" });
      process.stdout.write("ALLOW");
    } catch (e) {
      process.stdout.write(e.message.includes("session artifacts are protected") ? "DENY" : "OTHER");
    }
  ' "$G" "$D")
  ok "raw artifact read denied" "$denial" "DENY"

  # Every selector form, a shell read, a lookalike tool name, the sanctioned
  # tool and an ordinary source-file read must resolve as specified.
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
    ok "deny $key" "$(printf '%s\n' "$matrix" | sed -n "s/^$key=//p")" "DENY"
  done
  ok "sanctioned tool allowed" "$(printf '%s\n' "$matrix" | sed -n 's/^sanctioned=//p')" "ALLOW"
  ok "source read allowed" "$(printf '%s\n' "$matrix" | sed -n 's/^source=//p')" "ALLOW"

  # Realistic default layout: envelope dir named "session". Path-like reads of
  # unrelated source files and free-form search regexes must stay allowed,
  # while glob selectors and unlisted shell readers are denied.
  SD="$D/session"; mkdir -p "$SD"; cp "$ENGINE/contract/contract.template.json" "$SD/contract.json"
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
  ok "realistic glob denied" "$(printf '%s\n' "$real" | sed -n 's/^globdeny=//p')" "DENY"
  ok "tac read denied" "$(printf '%s\n' "$real" | sed -n 's/^tac=//p')" "DENY"
  ok "base64 read denied" "$(printf '%s\n' "$real" | sed -n 's/^b64=//p')" "DENY"
  ok "zcat read denied" "$(printf '%s\n' "$real" | sed -n 's/^zcat=//p')" "DENY"
  ok "bare ls allowed" "$(printf '%s\n' "$real" | sed -n 's/^barels=//p')" "ALLOW"
  ok "ls session dir denied" "$(printf '%s\n' "$real" | sed -n 's/^lsdir=//p')" "DENY"
  ok "windows dir denied" "$(printf '%s\n' "$real" | sed -n 's/^windir=//p')" "DENY"
  ok "find session denied" "$(printf '%s\n' "$real" | sed -n 's/^find=//p')" "DENY"
  ok "shell cwd in envelope denied" "$(printf '%s\n' "$real" | sed -n 's/^cwd=//p')" "DENY"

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

echo "T36 session artifact policy: $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
