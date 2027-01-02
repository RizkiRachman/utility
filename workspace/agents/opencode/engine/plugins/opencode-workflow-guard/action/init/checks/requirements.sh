#!/usr/bin/env bash
# INIT check: the request is ready to be planned - a goal and one criterion.
set -uo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/../../common/checkResult.sh"

input="$(cat)"
goal="$(printf '%s' "$input" | jq -r '.data.goal // ""' 2>/dev/null)"
criteria="$(printf '%s' "$input" | jq -r '(.data.criteria // []) | length' 2>/dev/null)"

issues='[]'
score=100
if [[ -z "$goal" ]]; then
  issues="$(checkAddIssue "$issues" "requirements.goal is empty")"
  score=$((score - 50))
fi
if [[ "${criteria:-0}" -lt 1 ]]; then
  issues="$(checkAddIssue "$issues" "requirements.criteria has no item")"
  score=$((score - 50))
fi
[[ "$score" -lt 0 ]] && score=0

if [[ "$score" -ge 100 ]]; then pass=true; else pass=false; fi
checkResult "$pass" "$score" "$issues"
