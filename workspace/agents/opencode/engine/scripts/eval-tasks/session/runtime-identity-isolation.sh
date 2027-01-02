#!/usr/bin/env bash
# runtime-identity-isolation.sh - pins runtime identity publication and
# per-tab envelope isolation. The guard must adopt sessionID/parentID from a
# hook event or tool context, and deny any path, glob or shell reference to a
# sibling tab while allowing the own id, the parent chain and neutral root
# listings. Ids live in folder names, so no cross-tab index is needed.
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENGINE="$(cd "$SCRIPT_DIR/../../.." && pwd)"
source "$ENGINE/scripts/lib/plugin-assets.sh"
G="$(wf_plugin_asset guard.js)"
IDX="$(wf_plugin_asset index.js)"
pass=0; fail=0
ok() { [[ "$2" == "$3" ]] && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL $1: expected [$3], got [$2]"; }; }
has() { grep -qF -- "$2" "$1" && echo yes || echo no; }

ok "guard publishes identity" "$(has "$G" 'export function adoptSessionIdentity')" "yes"
ok "v2 hook adopts first" "$(has "$IDX" 'adoptSessionIdentity(event);')" "yes"
ok "v1 hook adopts first" "$(has "$IDX" 'adoptSessionIdentity(input);')" "yes"
ok "tool context adopts" "$(has "$IDX" 'adoptSessionIdentity(c);')" "yes"
ok "parent id published" "$(has "$G" 'OPENCODE_PARENT_SESSION_ID = parent')" "yes"
ok "sibling check exported" "$(has "$G" 'export function crossSessionRef')" "yes"
ok "sibling check wired" "$(has "$G" 'crossSessionRef(args, layout, isShellTool(tool), base, tool)')" "yes"
ok "tool matching stays token based" "$(has "$G" 'const toolParts = (tool)')" "yes"

if command -v node >/dev/null 2>&1; then
  out=$(node --input-type=module -e '
    const m = await import("file://" + process.argv[1]);
    const r = {};
    const a = m.adoptSessionIdentity({ sessionID: "ses_flat", parentID: "ses_parent" });
    r.flatOk = a.ok; r.flatId = a.sessionID; r.flatParent = a.parentID;
    r.envId = process.env.OPENCODE_SESSION_ID;
    r.envParent = process.env.OPENCODE_PARENT_SESSION_ID;
    delete process.env.OPENCODE_SESSION_ID;
    delete process.env.OPENCODE_PARENT_SESSION_ID;
    const b = m.adoptSessionIdentity({ input: { sessionID: "ses_nested", parentID: "ses_root" } });
    r.nestedOk = b.ok; r.nestedId = b.sessionID; r.nestedParent = b.parentID;
    const c = m.adoptSessionIdentity({ sessionID: "../escape" });
    r.badOk = c.ok;
    process.env.OPENCODE_SESSION_ID = "ses_flat";
    process.env.OPENCODE_PARENT_SESSION_ID = "ses_parent";
    const layout = { contract: "/x/session/ses_parent/ses_flat/contract.json" };
    r.sibling = m.crossSessionRef({ path: "/x/session/ses_parent/ses_other/contract.json" }, layout, false);
    r.ownRef = m.crossSessionRef({ path: "/x/session/ses_parent/ses_flat/contract.json" }, layout, false);
    r.parentRef = m.crossSessionRef({ path: "/x/session/ses_parent/contract.json" }, layout, false);
    r.neutral = m.crossSessionRef({ path: "/x/session/" }, layout, false);
    r.globSibling = m.crossSessionRef({ filePattern: "session/ses_other/**" }, layout, false);
    r.shellSibling = m.crossSessionRef({ command: "grep x session/ses_other/file" }, layout, true);
    r.shellNeutral = m.crossSessionRef({ command: "ls -la session/" }, layout, true);
    process.stdout.write(JSON.stringify(r));
  ' "$G")

  ok "flat context adopted" "$(printf '%s' "$out" | jq -r '.flatOk')" "true"
  ok "flat id returned" "$(printf '%s' "$out" | jq -r '.flatId')" "ses_flat"
  ok "flat parent returned" "$(printf '%s' "$out" | jq -r '.flatParent')" "ses_parent"
  ok "env id published" "$(printf '%s' "$out" | jq -r '.envId')" "ses_flat"
  ok "env parent published" "$(printf '%s' "$out" | jq -r '.envParent')" "ses_parent"
  ok "nested context adopted" "$(printf '%s' "$out" | jq -r '.nestedOk')" "true"
  ok "nested id returned" "$(printf '%s' "$out" | jq -r '.nestedId')" "ses_nested"
  ok "nested parent returned" "$(printf '%s' "$out" | jq -r '.nestedParent')" "ses_root"
  ok "invalid id rejected" "$(printf '%s' "$out" | jq -r '.badOk')" "false"
  ok "sibling path denied" "$(printf '%s' "$out" | jq -r '.sibling')" "ses_other"
  ok "own path allowed" "$(printf '%s' "$out" | jq -r '.ownRef')" "null"
  ok "parent path allowed" "$(printf '%s' "$out" | jq -r '.parentRef')" "null"
  ok "root listing allowed" "$(printf '%s' "$out" | jq -r '.neutral')" "null"
  ok "sibling glob denied" "$(printf '%s' "$out" | jq -r '.globSibling')" "ses_other"
  ok "sibling shell ref denied" "$(printf '%s' "$out" | jq -r '.shellSibling')" "ses_other"
  ok "neutral shell allowed" "$(printf '%s' "$out" | jq -r '.shellNeutral')" "null"
else
  echo "SKIP runtime checks (node unavailable)"
fi

echo "runtime-identity-isolation: runtime identity isolation: $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
