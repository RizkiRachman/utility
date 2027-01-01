#!/usr/bin/env bash
# EXECUTE check: the tests were run and passed.
set -uo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/../../common/checkResult.sh"

input="$(cat)"
passed="$(printf '%s' "$input" | jq -r '.data.testsPassed // false' 2>/dev/null)"

issues='[]'
score=100
if [[ "$passed" != "true" ]]; then
  issues="$(checkAddIssue "$issues" "execute.testsPassed is not true")"
  score=0
fi
if [[ "$score" -ge 100 ]]; then pass=true; else pass=false; fi
checkResult "$pass" "$score" "$issues"
