#!/usr/bin/env bash
# PLAN check: the plan names a summary and the files it will touch.
set -uo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/../../common/checkResult.sh"

input="$(cat)"
summary="$(printf '%s' "$input" | jq -r '.data.summary // ""' 2>/dev/null)"
files="$(printf '%s' "$input" | jq -r '(.data.files // []) | length' 2>/dev/null)"

issues='[]'
score=100
if [[ -z "$summary" ]]; then
  issues="$(checkAddIssue "$issues" "plan.summary is empty")"
  score=$((score - 50))
fi
if [[ "${files:-0}" -lt 1 ]]; then
  issues="$(checkAddIssue "$issues" "plan.files is empty")"
  score=$((score - 50))
fi
[[ "$score" -lt 0 ]] && score=0

if [[ "$score" -ge 100 ]]; then pass=true; else pass=false; fi
checkResult "$pass" "$score" "$issues"
