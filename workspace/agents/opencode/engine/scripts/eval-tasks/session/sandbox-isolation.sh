#!/usr/bin/env bash
# sandbox-isolation.sh - bind scratch paths to the active session.
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENGINE="$(cd "$SCRIPT_DIR/../../.." && pwd)"
source "$ENGINE/scripts/lib/plugin-assets.sh"
GUARD="$(wf_plugin_asset guard.js)"
D="$(mktemp -d)"
trap 'rm -rf "$D"' EXIT

mkdir -p "$D/workspace/ses_parent/ses_child/project" \
  "$D/workspace/ses_parent/ses_sibling" \
  "$D/workspace/session/ses_parent/ses_child"
printf '{}\n' > "$D/workspace/session/ses_parent/ses_child/contract.json"
printf '#!/bin/sh\nprintf "called\\n" >> "$BOOTSTRAP_LOG"\n' > "$D/bootstrap.sh"
chmod +x "$D/bootstrap.sh"

out="$(SESSION_BOOTSTRAP_SCRIPT="$D/bootstrap.sh" \
  BOOTSTRAP_LOG="$D/bootstrap.log" \
  OPENCODE_SESSION_ID=ses_child \
  OPENCODE_PARENT_SESSION_ID=ses_parent \
  OPENCODE_WORKSPACE="$D/workspace" \
  OPENCODE_SANDBOX_ROOT="$D/override" \
  WORKFLOW_SANDBOX_ROOT="$D/legacy" \
  WORKFLOW_SESSION_ROOT="$D/workspace/session" \
  node --input-type=module -e '
    const { crossSessionRef, ensureEnvelope, scopeShellCwd, sessionStatusReport } = await import("file://" + process.argv[1]);
    const root = process.argv[2];
    const sessionRoot = process.argv[3];
    ensureEnvelope(root);
    const layout = { contract: sessionRoot + "/ses_parent/ses_child/contract.json" };
    const check = (args, command = false, tool = "") => crossSessionRef(args, layout, command, root, tool);
    const result = {
      ownProject: check({ path: root + "/ses_parent/ses_child/project" }, false, "lean-ctx_ctx_read"),
      ownRelative: check({ path: "ses_parent/ses_child/project" }, false, "lean-ctx_ctx_read"),
      ownNestedProject: check({ name: "ctx_read", arguments: { path: root + "/ses_parent/ses_child/project" } }, false, "lean-ctx_ctx_call"),
      unboundSearch: check({ query: "find relevant code" }, false, "lean-ctx_ctx_search"),
      unboundNestedRead: check({ name: "ctx_read", arguments: { query: "find relevant code" } }, false, "lean-ctx_ctx_call"),
      unboundSession: check({ action: "save" }, false, "lean-ctx_ctx_session"),
      sandboxCwd: (() => {
        const holder = { args: {} };
        const path = scopeShellCwd(root, "lean-ctx_ctx_shell", holder);
        return { path, cwd: holder.args.cwd };
      })(),
      statusSandbox: sessionStatusReport(root).sandbox_dir,
      bootstrapCheckedExistingEnvelope: (await import("node:fs")).readFileSync(process.env.BOOTSTRAP_LOG, "utf8").trim() === "called",
      ownWorkflowEnvelope: check({ path: sessionRoot + "/ses_parent/ses_child/state.md" }),
      parentRoot: check({ path: root + "/ses_parent" }),
      siblingSession: check({ path: root + "/ses_parent/ses_sibling/project" }),
      broadWorkspace: check({ path: root }),
      shellSibling: check({ command: "find " + root + "/ses_parent/ses_sibling" }, true),
      shellBroadWorkspace: check({ command: "ls " + root }, true),
      unrelatedProject: check({ path: "/tmp/unrelated-project" }),
    };
    process.stdout.write(JSON.stringify(result));
  ' "$GUARD" "$D/workspace" "$D/workspace/session")" || {
  echo "sandbox-isolation: sandbox session isolation: node probe failed"
  exit 1
}

ok() {
  local name="$1" actual="$2" expected="$3"
  if [[ "$actual" == "$expected" ]]; then
    pass=$((pass + 1))
  else
    fail=$((fail + 1))
    echo "FAIL $name: expected [$expected], got [$actual]"
  fi
}
pass=0
fail=0
ok "own clone allowed" "$(jq -r '.ownProject // "null"' <<<"$out")" null
ok "own relative path allowed" "$(jq -r '.ownRelative // "null"' <<<"$out")" null
ok "nested ctx_call path allowed" "$(jq -r '.ownNestedProject // "null"' <<<"$out")" null
ok "unbound project search blocked" "$(jq -r '.unboundSearch != null' <<<"$out")" true
ok "unbound nested ctx_call blocked" "$(jq -r '.unboundNestedRead != null' <<<"$out")" true
ok "unbound session operation blocked" "$(jq -r '.unboundSession != null' <<<"$out")" true
ok "shell defaults to own session folder" "$(jq -r --arg expected "$D/workspace/ses_parent/ses_child" '.sandboxCwd.path == $expected and .sandboxCwd.cwd == .sandboxCwd.path' <<<"$out")" true
ok "session status exposes only the active sandbox path" "$(jq -r --arg expected "$D/workspace/ses_parent/ses_child" '.statusSandbox == $expected' <<<"$out")" true
ok "existing envelope still checks sandbox bootstrap" "$(jq -r '.bootstrapCheckedExistingEnvelope' <<<"$out")" true
ok "own envelope path allowed for normal artifact gate" "$(jq -r '.ownWorkflowEnvelope // "null"' <<<"$out")" null
ok "parent scratch root hidden" "$(jq -r '.parentRoot != null' <<<"$out")" true
ok "sibling session hidden" "$(jq -r '.siblingSession != null' <<<"$out")" true
ok "shared workspace hidden" "$(jq -r '.broadWorkspace != null' <<<"$out")" true
ok "shell sibling access blocked" "$(jq -r '.shellSibling != null' <<<"$out")" true
ok "shell workspace listing blocked" "$(jq -r '.shellBroadWorkspace != null' <<<"$out")" true
ok "unrelated path unaffected" "$(jq -r '.unrelatedProject // "null"' <<<"$out")" null
echo "sandbox-isolation: sandbox session isolation: $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
