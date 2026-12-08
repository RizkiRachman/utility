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
SCHEMA="$ROOT/rules/parent_pointer.schema.json"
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

CONTRACT="$ROOT/contract/contract.schema.json"
ok "contract schema has parentPointer" "$(jq -r '.properties.parentPointer.type // ."$defs".parentPointer.type // empty' "$CONTRACT")" object

UC="$ROOT/scripts/user-confirm.sh"
has "$UC" structural_rules_dir
has "$UC" structural_docs_adr
has "$UC" structural_memos
has "$UC" WFC1
AG="$ROOT/agent.md"
has "$AG" "Scoped structural override"
has "$AG" WF_CONFIRMATION_REQUIRED
# Known gap: the merged matcher and controller carry no confirm-enforcement code.
ENF="$(grep -rl 'WORKFLOW_CONFIRM_FEATURE' "$ROOT/scripts/lib/guard-matcher.sh" "$ROOT/scripts/workflow-controller.sh" 2>/dev/null | wc -l | tr -d ' ')"
ok "confirm enforcement gap recorded" "$([ "$ENF" = 0 ] && echo y || echo n)" y

WC="$ROOT/scripts/workflow-controller.sh"
has "$WC" pre_tool_action
has "$WC" pre_delegation
has "$WC" pre_transition

ok "scaffold present" "$([ -s "$SCaffold" ] && echo y || echo n)" y
ok "scaffold syntax" "$(bash -n "$SCaffold" 2>/dev/null && echo y || echo n)" y

# Isolated scaffold run: clone static assets into a fixture engine root.
mkdir -p "$WORK/eng/rules" "$WORK/eng/contract" "$WORK/eng/scripts"
cp "$ROOT"/rules/*.json "$WORK/eng/rules/"
cp "$ROOT"/contract/* "$WORK/eng/contract/" 2>/dev/null || true
cp "$SCaffold" "$WORK/eng/scripts/"
r1="$(ENGINE_ROOT="$WORK/eng" OPENCODE_WORKFLOW_ROOT="$WORK/eng/.opencode/workflow" bash "$WORK/eng/scripts/workflow-layout-init.sh" 2>&1)"
ok "scaffold first run 4 rules" "$(printf '%s' "$r1" | grep -c '^ok .*rules/' )" 4
ok "scaffold first run 5 contract" "$(printf '%s' "$r1" | grep -c '^ok .*contract/')" 5
r2="$(ENGINE_ROOT="$WORK/eng" OPENCODE_WORKFLOW_ROOT="$WORK/eng/.opencode/workflow" bash "$WORK/eng/scripts/workflow-layout-init.sh" 2>&1)"
ok "scaffold idempotent" "$(printf '%s' "$r2" | grep -c '^ok ')" 9
printf 'garbage' > "$WORK/eng/.opencode/workflow/rules/rules.json"
ENGINE_ROOT="$WORK/eng" OPENCODE_WORKFLOW_ROOT="$WORK/eng/.opencode/workflow" bash "$WORK/eng/scripts/workflow-layout-init.sh" >/dev/null 2>&1
ok "scaffold refuses divergence" "$?" 3

# Live pointer integrity when a pointer exists.
PTR="$(find "$ROOT/.opencode/workflow/sessions/parents" -name 'parent_*.json' -type f 2>/dev/null | head -1)"
if [ -n "$PTR" ]; then
  exp="$(jq -r '.rules_sha256' "$PTR")"; act="$(sha256sum "$ROOT/rules/rules.json" | cut -d' ' -f1)"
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
