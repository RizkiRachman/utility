#!/usr/bin/env bash
# Score.sh - one state's score entry.

Score_pending() {
  jq -cn '{combined:0,verdict:"PENDING",attempt:0,at:null,issues:[]}'
}

Score_new() { # <combined> <verdict> <attempt> <at> <issuesJson>
  jq -cn --argjson combined "$1" --arg verdict "$2" --argjson attempt "${3:-0}" \
    --arg at "${4:-}" --argjson issues "${5:-[]}" \
    '{combined:$combined,verdict:$verdict,attempt:$attempt,
      at:(if $at == "" then null else $at end),issues:$issues}'
}

Score_getCombined() { JsonUtil_get "$1" combined; }
Score_getVerdict()  { JsonUtil_get "$1" verdict; }
Score_isPass()      { [[ "$(Score_getVerdict "$1")" == "PASS" ]]; }
