#!/usr/bin/env bash
# checkResult.sh - the standard result every action check prints.

checkResult() { # <pass true|false> <score 0-100> <issuesJson>
  jq -cn --argjson pass "$1" --argjson score "$2" --argjson issues "${3:-[]}" \
    '{pass:$pass,score:$score,issues:$issues}'
}

checkAddIssue() { # <issuesJson> <message> -> new issuesJson
  jq -cn --argjson a "$1" --arg m "$2" '$a + [$m]'
}
