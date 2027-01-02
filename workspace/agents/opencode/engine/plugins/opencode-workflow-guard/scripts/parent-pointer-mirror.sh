#!/usr/bin/env bash
# parent-pointer-mirror.sh - derived, sha-verified mirror of parent pointers.
#
# Canonical pointers live under <workflow-root>/sessions/parents/ next to the
# engine. Agents often run from a different project root and cannot see them.
# This script copies each valid pointer into <OPENCODE_SESSION_DIR>/parents/
# so the parent contract is visible in the agent workspace. The engine copy
# stays canonical; the mirror is a derived cache and is never authoritative.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/../lib/plugin-root.sh"
ENGINE_ROOT="${ENGINE_ROOT:-$(wf_detect_engine_root)}"
export _WF_SHIM_ENGINE_ROOT="$ENGINE_ROOT"
source "$SCRIPT_DIR/../api.sh"
WF_ROOT="${OPENCODE_WORKFLOW_ROOT:-$ENGINE_ROOT/.opencode/workflow}"
SESSION_DIR="${OPENCODE_SESSION_DIR:-$WF_ROOT/sessions}"
SRC="$WF_ROOT/sessions/parents"
DST="$SESSION_DIR/parents"
RULES="$(wf_rules_file)"
DRY_RUN=0
[ "${1:-}" = "--dry-run" ] && DRY_RUN=1

die() { printf 'parent-pointer-mirror: %s\n' "$*" >&2; exit "${2:-1}"; }
sha() { sha256sum "$1" 2>/dev/null | awk '{print $1}'; }

if [ "$SRC" = "$DST" ]; then
  printf 'parent-pointer-mirror: source and destination are the same; no-op\n'
  exit 0
fi
if [ ! -d "$SRC" ]; then
  printf 'parent-pointer-mirror: WARN no canonical parent directory %s; destination ready at %s\n' "$SRC" "$DST" >&2
  [ "$DRY_RUN" = "0" ] && { mkdir -p "$DST" || die "cannot create mirror directory: $DST" 4; }
  exit 0
fi
[ -s "$RULES" ] || RULES="$SESSION_DIR/rules.json"
[ -s "$RULES" ] || die "rules asset not found for digest verification" 3
RULES_SHA="$(sha "$RULES")"

[ "$DRY_RUN" = "0" ] && { mkdir -p "$DST" || die "cannot create mirror directory: $DST" 4; }
n=0
for p in "$SRC"/parent_*.json; do
  [ -s "$p" ] || continue
  jq -e 'type == "object" and (.session_id | type == "string") and (.contract_path | type == "string") and (.rules_sha256 | type == "string") and (.rules_sha256 | test("^[0-9a-f]{64}$"))' "$p" >/dev/null 2>&1 || {
    printf 'SKIP invalid pointer: %s\n' "$p"; continue; }
  expect="$(jq -r '.rules_sha256' "$p")"
  [ "$expect" = "$RULES_SHA" ] || { printf 'SKIP stale pointer (rules digest): %s\n' "$p"; continue; }
  name="$(basename "$p")"
  dest="$DST/$name"
  if [ -s "$dest" ] && [ "$(sha "$dest")" = "$(sha "$p")" ]; then
    printf 'ok unchanged %s\n' "$dest"; n=$((n+1)); continue
  fi
  if [ "$DRY_RUN" = "1" ]; then
    printf 'would mirror %s -> %s\n' "$p" "$dest"; n=$((n+1)); continue
  fi
  tmp="$(mktemp "${dest}.tmp.XXXXXX")" || die "cannot stage temp beside $dest" 5
  cat "$p" > "$tmp" || { rm -f "$tmp"; die "copy failed: $p" 6; }
  mv -f "$tmp" "$dest" || { rm -f "$tmp"; die "install failed: $dest" 7; }
  printf '%s  %s\n' "$(sha "$dest")" "$name" > "$dest.sha256"
  printf 'ok mirrored %s -> %s\n' "$p" "$dest"; n=$((n+1))
done
printf 'parent-pointer-mirror: pointers=%s root=%s dest=%s\n' "$n" "$SRC" "$DST"
[ "$n" -gt 0 ]
