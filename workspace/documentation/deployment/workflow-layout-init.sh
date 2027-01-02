#!/usr/bin/env bash
# workflow-layout-init.sh - realize the planned .opencode/workflow/ static-asset layout.
# Idempotent and content-hash gated: a differing live asset is never overwritten.
# Safe to run from a fresh checkout and repeatedly. Opt-in by invocation only.
set -uo pipefail

_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ -z "${ENGINE_ROOT:-}" || ! -f "$ENGINE_ROOT/scripts/lib/plugin-assets.sh" ]]; then
  if [ -f "$_SCRIPT_DIR/../../agents/opencode/engine/scripts/lib/plugin-assets.sh" ]; then
    ENGINE_ROOT="$(cd "$_SCRIPT_DIR/../../agents/opencode/engine" && pwd)"
  elif [ -z "${ENGINE_ROOT:-}" ]; then
    ENGINE_ROOT="$(cd "$_SCRIPT_DIR/.." && pwd)"
  fi
fi
WF_ROOT="${OPENCODE_WORKFLOW_ROOT:-$ENGINE_ROOT/.opencode/workflow}"
# Plugin-owned assets are resolved through the accessors, never a plugin path.
source "$ENGINE_ROOT/scripts/lib/plugin-assets.sh"
RULES_DIR="$(wf_rules_dir)"
CONTRACT_SRC="$(wf_contract_dir)"
WITH_SESSION_PROJECTIONS=0
[ "${1:-}" = "--with-session-projections" ] && WITH_SESSION_PROJECTIONS=1

die() { printf 'workflow-layout-init: %s\n' "$*" >&2; exit "${2:-1}"; }
asset_sha() { sha256sum "$1" 2>/dev/null | cut -d' ' -f1; }

# stamp_asset SRC DEST - copy with a sha256sum-compatible sidecar; fail on divergence.
stamp_asset() {
  local src="$1" dest="$2" expected actual recorded
  local sidecar="$dest.sha256"
  [ -s "$src" ] || die "missing source asset: $src" 2
  expected="$(asset_sha "$src")"
  if [ -s "$dest" ]; then
    actual="$(asset_sha "$dest")"
    [ "$actual" = "$expected" ] || die "refusing to overwrite differing asset: $dest (live=${actual:0:12} expected=${expected:0:12})" 3
  else
    cp "$src" "$dest" || die "copy failed: $src -> $dest" 4
  fi
  if [ -s "$sidecar" ]; then
    recorded="$(awk '{print $1}' "$sidecar")"
    [ "$recorded" = "$expected" ] || die "sidecar divergence: $sidecar" 5
  else
    printf '%s  %s\n' "$expected" "$(basename "$dest")" > "$sidecar" || die "sidecar write failed: $sidecar" 6
  fi
  printf 'ok %s (%s)\n' "$dest" "${expected:0:12}"
}

mkdir -p "$WF_ROOT/rules" "$WF_ROOT/contract" || die "cannot create workflow root: $WF_ROOT"

rules_count=0
while IFS= read -r src; do
  [ -n "$src" ] || continue
  stamp_asset "$src" "$WF_ROOT/rules/$(basename "$src")"
  rules_count=$((rules_count + 1))
done < <(wf_rules_assets)
for a in contract.schema.json contract.template.json meta-contract.template.json README.md state.template.md; do
  stamp_asset "$CONTRACT_SRC/$a" "$WF_ROOT/contract/$a"
done

if [ "$WITH_SESSION_PROJECTIONS" = "1" ]; then
  for d in "$WF_ROOT"/sessions/ses_*; do
    [ -d "$d" ] || continue
    [ -s "$d/state.md" ] || cp "$CONTRACT_SRC/state.template.md" "$d/state.md" 2>/dev/null || : > "$d/state.md"
    [ -e "$d/scores.jsonl" ] || : > "$d/scores.jsonl"
    [ -e "$d/audit.jsonl" ] || : > "$d/audit.jsonl"
  done
fi

printf 'workflow-layout-init: rules_assets=%s contract_assets=%s root=%s\n' "$rules_count" 5 "$WF_ROOT"
