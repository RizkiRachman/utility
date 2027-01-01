#!/usr/bin/env bash
# EXECUTE check: at least one file was changed.
set -uo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/../../common/checkResult.sh"

input="$(cat)"
changed="$(printf '%s' "$input" | jq -r '(.data.filesChanged // []) | length' 2>/dev/null)"

issues='[]'
score=100
if [[ "${changed:-0}" -lt 1 ]]; then
  issues="$(checkAddIssue "$issues" "execute.filesChanged is empty")"
  score=0
fi
if [[ "$score" -ge 100 ]]; then pass=true; else pass=false; fi
checkResult "$pass" "$score" "$issues"
