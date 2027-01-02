#!/usr/bin/env bash
# Portable combined verification for the v0.9.0 durable artifacts.
# Usage: bash e2e-harness.sh [engine-root]   (default: directory containing this checkout's engine)
set -uo pipefail
N=0; F=0
ok()   { N=$((N+1)); [ "$2" = "$3" ] && printf 'PASS %s\n' "$1" || { printf 'FAIL %s (got=%s want=%s)\n' "$1" "$2" "$3"; F=$((F+1)); }; }
has()  { N=$((N+1)); grep -q -- "$2" "$1" 2>/dev/null && printf 'PASS %s\n' "$1:has" || { printf 'FAIL %s\n' "$1:has"; F=$((F+1)); }; }

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DEP="$(cd "$HERE/.." && pwd)"
ROOT="$(cd "$DEP/../../agents/opencode/engine" && pwd)"
[ -n "${1:-}" ] && ROOT="$1"
source "$ROOT/scripts/lib/plugin-assets.sh"
SCHEMA="$(wf_parent_pointer_schema)"
SCaffold="$ROOT/scripts/workflow-layout-init.sh"
WORK="${TMPDIR:-/tmp/opencode}/wf-harness-$$"
mkdir -p "$WORK"; trap 'rm -rf "$WORK"' EXIT

ok "schema file exists" "$([ -s "$SCHEMA" ] && echo y || echo n)" y
ok "schema parses" "$(jq -e . "$SCHEMA" >/dev/null 2>&1 && echo y || echo n)" y
ok "schema draft 2020-12" "$(jq -r '."$schema"' "$SCHEMA")" https://json-schema.org/draft/2020-12/schema
ok "schema required exact" "$(jq -c '.required' "$SCHEMA")" '["session_id","contract_path","rules_sha256","created_at","updated_at"]'
ok "schema sha pattern" "$(jq -r '.properties.rules_sha256.pattern' "$SCHEMA")" '^[0-9a-f]{64}$'
ok "schema closes extra props" "$(jq -r '.additionalProperties' "$SCHEMA")" false
ok "schema children optional array" "$(jq -r '.properties.children.type' "$SCHEMA")" array

CONTRACT="$ROOT/plugins/opencode-workflow-guard/contract/contract.schema.json"
ok "contract schema has parentPointer" "$(jq -r '.properties.parentPointer.type // ."$defs".parentPointer.type // empty' "$CONTRACT")" object

UC="$ROOT/scripts/user-confirm.sh"
has "$UC" structural_rules_dir
has "$UC" structural_docs_adr
has "$UC" structural_memos
has "$UC" WFC1
AG="$ROOT/agent.md"
has "$AG" "Scoped structural override"
has "$AG" WF_CONFIRMATION_REQUIRED
# Scoped confirmation lane: helpers, verifier, controller wiring, reason codes.
MATCHER="$(wf_plugin_asset lib/guard-matcher.sh)"
CONFIRM="$(wf_plugin_asset lib/confirm-lane.sh)"
has "$MATCHER" wf_scoped_policy_pattern
has "$MATCHER" wf_hard_floor_match
has "$MATCHER" wf_confirm_parse_token
has "$CONFIRM" confirm_lane_allows
ok "confirm verifier present" "$([ -s "$CONFIRM" ] && echo y || echo n)" y
WC="$ROOT/scripts/workflow-controller.sh"
has "$WC" confirm_lane_allows
has "$WC" WORKFLOW_CONFIRM_FEATURE
AG="$ROOT/agent.md"
has "$AG" "Scoped structural override"
has "$AG" WF_CONFIRMATION_REQUIRED
has "$AG" user-confirm.sh
RC="$(wf_reason_codes)"
ok "reason codes complete" "$(for c in confirmation_required policy_scoped_off hard_floor_deny; do jq -e --arg c "$c" 'has($c)' "$RC" >/dev/null 2>&1 || exit 1; done && echo y || echo n)" y
ok "ledger protected" "$(jq -e '.enforcement.shell_policy.protected_patterns | index("user-confirmations.jsonl") != null' "$(wf_rules_file)" >/dev/null 2>&1 && echo y || echo n)" y
ok "design doc present" "$([ -s "$ROOT/doc/GUARD-SCOPED-OVERRIDE-DESIGN.md" ] && echo y || echo n)" y

MIRROR="$ROOT/scripts/parent-pointer-mirror.sh"
ok "mirror script present" "$([ -s "$MIRROR" ] && echo y || echo n)" y
ok "mirror syntax" "$(bash -n "$MIRROR" 2>/dev/null && echo y || echo n)" y
has "$ROOT/scripts/session-init.sh" mirror_parent_pointers
has "$ROOT/scripts/session-init.sh" ensure_layout
has "$ROOT/scripts/state-derive.sh" pointer_schema_ok

# Portable end-to-end for the confirmation lane.
FX="$WORK/fx"; mkdir -p "$FX/session/ses_test" "$FX/rules"
cp "$(wf_rules_file)" "$FX/rules.json"
cp "$ROOT/plugins/opencode-workflow-guard/contract/contract.template.json" "$FX/session/ses_test/contract.json"
jq --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
  '.state = "EXECUTE"
   | .session_bootstrap = {at: $at, ses_id: "ses_test"}
   | .governance.memory_bootstrap = {at: $at, contract_recalled: true, lessons_found: 0}' \
  "$FX/session/ses_test/contract.json" > "$FX/session/ses_test/contract.new" \
  && mv "$FX/session/ses_test/contract.new" "$FX/session/ses_test/contract.json"
printf '{}\n' > "$FX/rules/x.json"
FXAUD="$FX/session/ses_test/workflow-audit.jsonl"
FBODY="$(jq -cn --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '{ts:$ts,op:"pre_tool_action",status:"deny",state:"EXECUTE",detail:"code=WF_CONFIRMATION_REQUIRED target=rules/x.json",rule_id:"pre_tool_action",eval_ms:0,mode:"shadow",prev_hash:""}')"
FHASH="$(printf '%s' "$FBODY" | sha256sum | cut -d' ' -f1)"
printf '%s\n' "$(printf '%s' "$FBODY" | jq -c --arg h "$FHASH" '. + {hash:$h}')" > "$FXAUD"
fxctl() {
  local extra=()
  [ -n "$FXTOK" ] && extra=(--arg-token "$FXTOK")
  CONTRACT_FILE="$FX/session/ses_test/contract.json" RULES_FILE="$FX/rules.json" \
  SCHEMA_FILE="$ROOT/plugins/opencode-workflow-guard/contract/contract.schema.json" WORKFLOW_CONFIRM_FEATURE="${FXFLAG:-0}" \
  bash "$WC" pre_tool_action --tool edit --agent orchestrator \
    --target "$FX/rules/x.json" "${extra[@]}"
}
FXTOK=""
o1="$(fxctl 2>&1)"; ok "lane off keeps original deny" "$(printf '%s' "$o1" | grep -q WF_PROTECTED_TARGET && echo y || echo n)" y
o2="$(FXFLAG=1 fxctl 2>&1)"; ok "lane on asks first" "$(printf '%s' "$o2" | grep -q WF_CONFIRMATION_REQUIRED && echo y || echo n)" y
FXTOK="$(OPENCODE_WORKFLOW_ROOT="$FX" bash "$ROOT/scripts/user-confirm.sh" --session ses_test --target "$FX/rules/x.json" --policy structural_rules_dir --agent orchestrator --reason 'harness override' 2>/dev/null)"
ok "token minted" "$(printf '%s' "$FXTOK" | grep -q '^WFC1_' && echo y || echo n)" y
o3="$(FXFLAG=1 fxctl 2>&1)"; ok "valid token scoped allow" "$(printf '%s' "$o3" | grep -q 'ALLOW tool' && echo y || echo n)" y
ok "scoped-off audited" "$(grep -c WF_POLICY_SCOPED_OFF "$FXAUD")" 1
o4="$(FXFLAG=1 fxctl 2>&1)"; ok "reuse denied" "$(printf '%s' "$o4" | grep -q WF_HARD_FLOOR_DENY && echo y || echo n)" y

ok "scaffold present" "$([ -s "$SCaffold" ] && echo y || echo n)" y
ok "scaffold syntax" "$(bash -n "$SCaffold" 2>/dev/null && echo y || echo n)" y

# Isolated scaffold run: clone static assets into a fixture engine root.
mkdir -p "$WORK/eng/rules" "$WORK/eng/plugins/opencode-workflow-guard/contract" "$WORK/eng/plugins/opencode-workflow-guard/src/api" "$WORK/eng/scripts/lib"
cp "$(wf_rules_dir)"/*.json "$WORK/eng/rules/"
cp "$ROOT"/plugins/opencode-workflow-guard/contract/* "$WORK/eng/plugins/opencode-workflow-guard/contract/" 2>/dev/null || true
cp "$ROOT"/plugins/opencode-workflow-guard/api.sh "$WORK/eng/plugins/opencode-workflow-guard/"
cp "$ROOT"/plugins/opencode-workflow-guard/src/api/PluginApi.sh "$WORK/eng/plugins/opencode-workflow-guard/src/api/"
cp "$ROOT"/scripts/lib/plugin-assets.sh "$WORK/eng/scripts/lib/"
cp "$SCaffold" "$WORK/eng/scripts/"
r1="$(ENGINE_ROOT="$WORK/eng" OPENCODE_WORKFLOW_ROOT="$WORK/eng/.opencode/workflow" bash "$WORK/eng/scripts/workflow-layout-init.sh" 2>&1)"
ok "scaffold first run 4 rules" "$(printf '%s' "$r1" | grep -c '^ok .*rules/' )" 4
ok "scaffold first run 5 contract" "$(printf '%s' "$r1" | grep -c '^ok .*contract/')" 5
r2="$(ENGINE_ROOT="$WORK/eng" OPENCODE_WORKFLOW_ROOT="$WORK/eng/.opencode/workflow" bash "$WORK/eng/scripts/workflow-layout-init.sh" 2>&1)"
ok "scaffold idempotent" "$(printf '%s' "$r2" | grep -c '^ok ')" 9
printf 'garbage' > "$WORK/eng/.opencode/workflow/rules/rules.json"
ENGINE_ROOT="$WORK/eng" OPENCODE_WORKFLOW_ROOT="$WORK/eng/.opencode/workflow" bash "$WORK/eng/scripts/workflow-layout-init.sh" >/dev/null 2>&1
ok "scaffold refuses divergence" "$?" 3

# Synthetic pointer validation against the schema constraint set.
printf '%s\n' '{"session_id":"ses_test","contract_path":"/tmp/contract.json","rules_sha256":"90b926a5bc12da46b46e9bad1a55a997ebe0762e902a89591782c66e0b50f89b","created_at":"2026-12-08T00:00:00Z","updated_at":"2026-12-08T00:00:00Z"}' > "$WORK/pointer.json"
ok "synthetic pointer valid" "$(jq -e '(.session_id|type=="string") and (.rules_sha256|test("^[0-9a-f]{64}$")) and (.created_at|type=="string") and (.updated_at|type=="string")' "$WORK/pointer.json" >/dev/null 2>&1 && echo y || echo n)" y
printf '%s\n' '{"session_id":"ses_test","rules_sha256":"not-a-hash"}' > "$WORK/pointer-bad.json"
ok "synthetic pointer rejected" "$(jq -e 'has("rules_sha256") and (.rules_sha256|test("^[0-9a-f]{64}$"))' "$WORK/pointer-bad.json" >/dev/null 2>&1 && echo y || echo n)" n

# Live pointer integrity when a pointer exists.
PTR="$(find "$ROOT/.opencode/workflow/sessions/parents" -name 'parent_*.json' -type f 2>/dev/null | head -1)"
if [ -n "$PTR" ]; then
  exp="$(jq -r '.rules_sha256' "$PTR")"; act="$(sha256sum "$(wf_rules_file)" | cut -d' ' -f1)"
  ok "parent pointer rules digest" "$([ "$exp" = "$act" ] && echo y || echo n)" y
else
  printf 'SKIP parent pointer integrity (no pointer on this host)\n'
fi

ok "plan doc present" "$([ -s "$DEP/../v0.9.0-PLAN.md" ] && echo y || echo n)" y
ok "apply guides >=4" "$(find "$DEP" -name 'APPLY-*.md' -type f | wc -l | tr -d ' ' | awk '{print ($1>=4)?"y":"n"}')" y
ok "no em dashes in docs" "$(grep -rl '—' "$DEP" --include='*.md' 2>/dev/null | wc -l | tr -d ' ')" 0
ok "no em dashes in plan" "$(grep -c '—' "$DEP/../v0.9.0-PLAN.md" 2>/dev/null | tr -d '\n')" 0

printf '\nTOTAL=%s FAIL=%s\n' "$N" "$F"
[ "$F" -eq 0 ]
