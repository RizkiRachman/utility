#!/usr/bin/env bash
# controller-session-dir.sh — hook/controller-level session-dir gates (G0).
# The controller and the guard hook share a session-envelope resolution chain
# (explicit CONTRACT_FILE -> WORKFLOW_SESSION_DIR -> derived
# <WORKFLOW_SESSION_ROOT>/<parent>/<ses_id> -> legacy session/). This suite
# pins the controller side end to end with real envelopes:
#   a. WORKFLOW_SESSION_DIR-resolved past-INIT envelope WITHOUT receipt ->
#      pre_delegation DENIES (WF_SESSION_BOOTSTRAP_MISSING), audit lands in
#      the resolved session dir
#   b. receipt ses_id != sanitized runtime OPENCODE_SESSION_ID -> DENIES
#      (WF_SESSION_BOOTSTRAP_MISMATCH), on both the WORKFLOW_SESSION_DIR and
#      the derived chain
#   c. receipt ses_id == runtime id -> ALLOW on the derived chain
#      (no CONTRACT_FILE passed: the controller resolves the envelope itself)
#   d. derived chain with a not-yet-bootstrapped id -> fail-closed
#      (WF_CONTRACT_MISSING), INIT fallback semantics preserved
#   e. explicit CONTRACT_FILE (chain 0) and unsanitized runtime ids never
#      bind: legacy eval fixtures stay green regardless of leaked identity env
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENGINE="$(cd "$SCRIPT_DIR/../../.." && pwd)"
source "$ENGINE/scripts/lib/plugin-assets.sh"
G="$(wf_plugin_asset scripts/session-isolation-guard.sh)"
C="$(wf_plugin_asset scripts/workflow-controller.sh)"
pass=0; fail=0
ok() { [[ "$2" == "$3" ]] && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL $1: expected [$3], got [$2]"; }; }

# Harness hygiene: the chain must be driven by the per-case env prefixes
# below, never by an outer OpenCode identity leaking into the suite.
unset OPENCODE_SESSION_ID OPENCODE_PARENT_SESSION_ID WORKFLOW_SESSION_DIR \
      WORKFLOW_SESSION_ROOT CONTRACT_FILE AUDIT_FILE RULES_FILE 2>/dev/null || true

D=$(mktemp -d); trap 'rm -rf "$D"' EXIT
ROOT="$D/root"
H1=1111111111111111111111111111111111111111111111111111111111111111
H2=2222222222222222222222222222222222222222222222222222222222222222

# Bootstrap a real envelope via the isolation guard, then advance state.
mk_env() { # mk_env <dir> <ses_id> <state>
  local dir="$1" ses="$2" state="$3"
  OPENCODE_SESSION_ID="$ses" WORKFLOW_SESSION_ROOT="$ROOT" WORKFLOW_SESSION_DIR="$dir" bash "$G" >/dev/null 2>&1
  jq --arg s "$state" '.state = $s | .governance.memory_bootstrap.at = "2026-01-01T00:00:00Z"' "$dir/contract.json" > "$dir/c.new" && mv "$dir/c.new" "$dir/contract.json"
}

# ── (a) chain 1: past-INIT envelope without receipt -> deny MISSING ─────────
mk_env "$D/wd_a" ses_a EXECUTE
jq 'del(.session_bootstrap)' "$D/wd_a/contract.json" > "$D/wd_a/c.new" \
  && mv "$D/wd_a/c.new" "$D/wd_a/contract.json"
err=$(OPENCODE_SESSION_ID=ses_a WORKFLOW_SESSION_DIR="$D/wd_a" \
  bash "$C" pre_delegation --agent developer --attempt-hash "$H1" 2>&1 >/dev/null)
ok "a deny exit" "$?" 1
ok "a reason code" "$(printf '%s' "$err" | grep -o 'WF_SESSION_BOOTSTRAP_MISSING' | head -1)" "WF_SESSION_BOOTSTRAP_MISSING"
ok "a audit inside session dir" "$([[ -f "$D/wd_a/workflow-audit.jsonl" ]] && echo yes || echo no)" yes

# ── (b) chain 1: receipt owned by another session -> deny MISMATCH ──────────
mk_env "$D/wd_b" ses_b EXECUTE   # receipt carries ses_id=ses_b
err=$(OPENCODE_SESSION_ID=ses_b2 WORKFLOW_SESSION_DIR="$D/wd_b" \
  bash "$C" pre_delegation --agent developer --attempt-hash "$H1" 2>&1 >/dev/null)
ok "b deny exit" "$?" 1
ok "b reason code" "$(printf '%s' "$err" | grep -o 'WF_SESSION_BOOTSTRAP_MISMATCH' | head -1)" "WF_SESSION_BOOTSTRAP_MISMATCH"
ok "b audit inside session dir" "$(grep -c 'WF_SESSION_BOOTSTRAP_MISMATCH' "$D/wd_b/workflow-audit.jsonl")" 1

# ── (c)+(b2) chain 2: derived <root>/<ses_id>, no CONTRACT_FILE ─────────────
OPENCODE_SESSION_ID=ses_der WORKFLOW_SESSION_ROOT="$ROOT" bash "$G" >/dev/null 2>&1
jq '.state = "EXECUTE" | .governance.memory_bootstrap.at = "2026-01-01T00:00:00Z"' "$ROOT/ses_der/contract.json" > "$ROOT/ses_der/c.new" \
  && mv "$ROOT/ses_der/c.new" "$ROOT/ses_der/contract.json"
# (c) matching receipt -> allow, audit inside the envelope dir.
OPENCODE_SESSION_ID=ses_der WORKFLOW_SESSION_ROOT="$ROOT" \
  bash "$C" pre_delegation --agent developer --attempt-hash "$H1" >/dev/null 2>&1
ok "c allow exit" "$?" 0
ok "c audit inside envelope" "$([[ -f "$ROOT/ses_der/workflow-audit.jsonl" ]] && echo yes || echo no)" yes
# (b2) tamper the receipt to another session -> deny MISMATCH.
jq '.session_bootstrap.ses_id = "ses_imp"' "$ROOT/ses_der/contract.json" > "$ROOT/ses_der/c.new" \
  && mv "$ROOT/ses_der/c.new" "$ROOT/ses_der/contract.json"
err=$(OPENCODE_SESSION_ID=ses_der WORKFLOW_SESSION_ROOT="$ROOT" \
  bash "$C" pre_delegation --agent developer --attempt-hash "$H2" 2>&1 >/dev/null)
ok "b2 deny exit" "$?" 1
ok "b2 reason code" "$(printf '%s' "$err" | grep -o 'WF_SESSION_BOOTSTRAP_MISMATCH' | head -1)" "WF_SESSION_BOOTSTRAP_MISMATCH"

# ── chain 1 with a matching receipt: pre_tool_action allows ─────────────────
mk_env "$D/wd_c" ses_c EXECUTE
OPENCODE_SESSION_ID=ses_c WORKFLOW_SESSION_DIR="$D/wd_c" \
  bash "$C" pre_tool_action --tool edit --target "$D/wd_c/notes.md" >/dev/null 2>&1
ok "chain1 tool action allowed" "$?" 0

# ── (d) derived chain, never-bootstrapped id: fail-closed, INIT fallback ────
err=$(OPENCODE_SESSION_ID=ses_ghost WORKFLOW_SESSION_ROOT="$ROOT" \
  bash "$C" pre_delegation --agent developer --attempt-hash "$H1" 2>&1 >/dev/null)
ok "d deny exit" "$?" 1
ok "d reason code" "$(printf '%s' "$err" | grep -o 'WF_CONTRACT_MISSING' | head -1)" "WF_CONTRACT_MISSING"

# ── (e) chain 0 + unsanitized/foreign runtime ids never bind ────────────────
# Explicit CONTRACT_FILE is a sanctioned tooling override: receipt binding is
# scoped to the per-session chains (1 and 2), so legacy eval fixtures stay
# green even when an outer session identity leaks into the environment.
SD="$D/legacy"; mkdir -p "$SD"
cp "$ENGINE/plugins/opencode-workflow-guard/contract/contract.template.json" "$SD/contract.json"
jq '.state = "EXECUTE" | .session_bootstrap = {at: "2026-01-01T00:00:00Z", ses_id: "legacy-ses", parent_id: null, dir: $d, files_copied: [], engine_version: "0"} | .governance.memory_bootstrap.at = "2026-01-01T00:00:00Z"' \
  --arg d "$SD" "$SD/contract.json" > "$SD/c.new" && mv "$SD/c.new" "$SD/contract.json"
CONTRACT_FILE="$SD/contract.json" AUDIT_FILE="$SD/audit.jsonl" OPENCODE_SESSION_ID='../evil' \
  bash "$C" pre_delegation --agent developer --attempt-hash "$H1" >/dev/null 2>&1
ok "e unsanitized id no binding" "$?" 0
CONTRACT_FILE="$SD/contract.json" AUDIT_FILE="$SD/audit.jsonl" OPENCODE_SESSION_ID=someone_else \
  bash "$C" pre_delegation --agent developer --attempt-hash "$H2" >/dev/null 2>&1
ok "e foreign id no binding on chain 0" "$?" 0
# Legacy discovery chain: no CONTRACT_FILE, contract under session/.
# With no runtime identity it stays legacy and is usable. With a leaked
# identity the controller now derives <project>/session/<id> (the aligned
# default root), so a foreign id fails closed instead of silently binding
# to the legacy envelope.
LD="$D/legacydisc"; mkdir -p "$LD/session"
cp "$SD/contract.json" "$LD/session/contract.json"
(cd "$LD" && env -u OPENCODE_SESSION_ID -u WORKFLOW_SESSION_ROOT \
  -u WORKFLOW_SESSION_DIR -u CONTRACT_FILE \
  bash "$C" pre_delegation --agent developer --attempt-hash "$H1" >/dev/null 2>&1)
ok "e legacy chain with no identity" "$?" 0
err=$(cd "$LD" && OPENCODE_SESSION_ID=someone_else \
  env -u WORKFLOW_SESSION_ROOT -u WORKFLOW_SESSION_DIR -u CONTRACT_FILE \
  bash "$C" pre_delegation --agent developer --attempt-hash "$H2" 2>&1 >/dev/null)
ok "e leaked id denies derived envelope" "$?" 1
ok "e leaked id reason code" "$(printf '%s' "$err" | grep -o 'WF_CONTRACT_MISSING' | head -1)" "WF_CONTRACT_MISSING"

# ── (f) default-root alignment: ses id set, root env absent ────────────────
# Isolation guard, controller and the hook (guard.js) must all agree on
# <project-root>/session/<ses_id> even when WORKFLOW_SESSION_ROOT /
# WORKFLOW_SESSION_DIR are not exported.
AL="$D/aligned"; mkdir -p "$AL/session"
OPENCODE_PROJECT_ROOT="$AL" OPENCODE_SESSION_ID=ses_aligned \
  env -u WORKFLOW_SESSION_ROOT -u WORKFLOW_SESSION_DIR -u CONTRACT_FILE \
  bash "$G" >/dev/null 2>&1
ok "f guard scaffolded" "$?" 0
ALC="$AL/session/ses_aligned/contract.json"
ok "f envelope at default root" "$([[ -f "$ALC" ]] && echo yes || echo no)" "yes"
HJS="$ENGINE/plugins/opencode-workflow-guard/guard.js"
if command -v node >/dev/null 2>&1; then
  hook_contract=$(OPENCODE_PROJECT_ROOT="$AL" OPENCODE_SESSION_ID=ses_aligned \
    env -u WORKFLOW_SESSION_ROOT -u WORKFLOW_SESSION_DIR -u CONTRACT_FILE \
    node --input-type=module -e 'const m = await import("file://" + process.argv[1]); process.stdout.write(m.resolveSessionLayout(process.argv[2]).contract);' \
    "$HJS" "$AL")
  ok "f hook resolves same envelope" "$hook_contract" "$ALC"
else
  echo "SKIP f hook default-root branch (node unavailable)"
fi
jq '.state = "EXECUTE" | .governance.memory_bootstrap.at = "2026-01-01T00:00:00Z"' "$ALC" > "$ALC.new" && mv "$ALC.new" "$ALC"
OPENCODE_PROJECT_ROOT="$AL" OPENCODE_SESSION_ID=ses_aligned \
  env -u WORKFLOW_SESSION_ROOT -u WORKFLOW_SESSION_DIR -u CONTRACT_FILE \
  bash "$C" pre_delegation --agent developer --attempt-hash "$H2" >/dev/null 2>&1
ok "f controller resolves same envelope" "$?" 0
ok "f audit in same dir" "$([[ -f "$AL/session/ses_aligned/workflow-audit.jsonl" ]] && echo yes || echo no)" "yes"

echo "controller-session-dir: controller session-dir gates: $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
