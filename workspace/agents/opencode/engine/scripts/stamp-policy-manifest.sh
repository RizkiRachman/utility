#!/usr/bin/env bash
# stamp-policy-manifest.sh — regenerate the runtime policy manifest after a
# sanctioned rules/engine change. The controller verifies it at every
# transition; this is the only sanctioned in-place refresh.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENGINE="$(cd "$SCRIPT_DIR/.." && pwd)"
source "$ENGINE/scripts/lib/plugin-assets.sh"
RULES="$(wf_rules_file)"
: "${WORKFLOW_SESSION_DIR:?set WORKFLOW_SESSION_DIR to the envelope directory}"
MANIFEST="$WORKFLOW_SESSION_DIR/policy-manifest.json"
mapfile -t files < <(jq -r '.enforcement.policy_manifest.files[]?' "$RULES")
line=$(jq -n --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '{generated_at:$ts,scripts:{}}')
for rel in "${files[@]}"; do
  case "$rel" in /*) f="$rel" ;; *) f="$ENGINE/$rel" ;; esac
  [[ -f "$f" ]] || continue
  hash=$(sha256sum "$f" | cut -d' ' -f1)
  line=$(printf "%s" "$line" | jq -c --arg b "$(basename "$rel")" --arg h "$hash" '.scripts[$b] = $h')
done
printf '%s\n' "$line" > "${MANIFEST}.tmp"
mv "${MANIFEST}.tmp" "$MANIFEST"
echo "stamped $MANIFEST"