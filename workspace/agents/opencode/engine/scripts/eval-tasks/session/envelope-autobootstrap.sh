#!/usr/bin/env bash
# envelope-autobootstrap.sh - the guard creates a missing envelope on the
# first tool event and refreshes engine-owned artifacts without replacing live
# contract state.
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENGINE="$(cd "$SCRIPT_DIR/../../.." && pwd)"
source "$ENGINE/scripts/lib/plugin-assets.sh"
G="$ENGINE/plugins/opencode-workflow-guard/guard.js"
IDX="$ENGINE/plugins/opencode-workflow-guard/index.js"
pass=0; fail=0
ok() { [[ "$2" == "$3" ]] && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL $1: expected [$3], got [$2]"; }; }
has() { grep -qF -- "$2" "$1" && echo yes || echo no; }

ok "guard exports envelope ensure" "$(has "$G" 'export function ensureEnvelope')" "yes"
ok "guard exports artifact refresh" "$(has "$G" 'export function refreshEngineArtifacts')" "yes"
ok "bootstrap script configurable" "$(has "$G" 'SESSION_BOOTSTRAP_SCRIPT')" "yes"
ok "v2 hook ensures envelope" "$(has "$IDX" 'ensureEnvelope(directory);')" "yes"
ok "v1 hook ensures envelope" "$(has "$IDX" 'ensureEnvelope(directory || process.cwd());')" "yes"

if command -v node >/dev/null 2>&1; then
  D=$(mktemp -d); trap 'rm -rf "$D"' EXIT
  out=$(node --input-type=module -e '
    import fs from "node:fs";
    import path from "node:path";
    const script = process.argv[1], root = process.argv[2], g = process.argv[3];
    process.env.SESSION_BOOTSTRAP_SCRIPT = script;
    process.env.WORKFLOW_SESSION_ROOT = root;
    process.env.OPENCODE_SESSION_ID = "ses_t40";
    const m = await import("file://" + g);
    const layout = m.ensureEnvelope(root);
    const dir = path.dirname(layout.contract);
    const present = (n) => fs.existsSync(path.join(dir, n));
    const before = fs.readFileSync(layout.contract);
    fs.writeFileSync(path.join(dir, "rules.json"), "corrupt");
    const refreshed = m.refreshEngineArtifacts(layout);
    const engineRoot = path.dirname(path.dirname(script));
    const ruleSrc = fs.readFileSync(path.join(engineRoot, "plugins", "opencode-workflow-guard", "rules", "rules.json"));
    process.stdout.write(JSON.stringify({
      contract: present("contract.json"),
      schema: present("contract.schema.json"),
      state: present("state.md"),
      rules: present("rules.json"),
      receipt: JSON.parse(fs.readFileSync(layout.contract, "utf8")).session_bootstrap?.ses_id,
      rulesRestored: fs.readFileSync(path.join(dir, "rules.json")).equals(ruleSrc),
      contractUntouched: before.equals(fs.readFileSync(layout.contract)),
      stateUntouched: !refreshed.includes("state.md"),
      refreshedRules: refreshed.includes("rules.json"),
    }));
  ' "$(wf_plugin_asset scripts/session-isolation-guard.sh)" "$D" "$G")

  ok "contract copied" "$(printf '%s' "$out" | jq -r '.contract')" "true"
  ok "schema copied" "$(printf '%s' "$out" | jq -r '.schema')" "true"
  ok "state copied" "$(printf '%s' "$out" | jq -r '.state')" "true"
  ok "rules copied" "$(printf '%s' "$out" | jq -r '.rules')" "true"
  ok "receipt stamped with runtime id" "$(printf '%s' "$out" | jq -r '.receipt')" "ses_t40"
  ok "rules refreshed from engine" "$(printf '%s' "$out" | jq -r '.rulesRestored')" "true"
  ok "live contract preserved" "$(printf '%s' "$out" | jq -r '.contractUntouched')" "true"
  ok "live state preserved" "$(printf '%s' "$out" | jq -r '.stateUntouched')" "true"
  ok "refresh reported" "$(printf '%s' "$out" | jq -r '.refreshedRules')" "true"
else
  echo "SKIP runtime checks (node unavailable)"
fi

echo "envelope-autobootstrap: envelope autobootstrap: $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
