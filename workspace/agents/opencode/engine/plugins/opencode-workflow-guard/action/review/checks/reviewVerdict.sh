#!/usr/bin/env bash
# REVIEW check: the review passed with no critical issue.
set -uo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/../../common/checkResult.sh"

input="$(cat)"
verdict="$(printf '%s' "$input" | jq -r '.data.verdict // ""' 2>/dev/null)"
critical="$(printf '%s' "$input" | jq -r '.data.criticalIssues // 0' 2>/dev/null)"

issues='[]'
score=100
if [[ "$verdict" != "PASS" ]]; then
  issues="$(checkAddIssue "$issues" "review.verdict is not PASS")"
  score=$((score - 50))
fi
if [[ "${critical:-0}" -gt 0 ]]; then
  issues="$(checkAddIssue "$issues" "review has open critical issues")"
  score=$((score - 50))
fi
[[ "$score" -lt 0 ]] && score=0

if [[ "$score" -ge 100 ]]; then pass=true; else pass=false; fi
checkResult "$pass" "$score" "$issues"
