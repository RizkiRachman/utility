#!/usr/bin/env bash
# ScoreService.sh - runs the state's checks and records the score.

ScoreService_error() { # <message>
  jq -cn --arg code "$DecisionCode_BAD_ARG" --arg message "$1" '{ok:false,code:$code,message:$message}'
}

ScoreService_lower() { # <stateName>
  printf '%s' "$1" | tr '[:upper:]' '[:lower:]'
}

ScoreService_runCheck() { # <stateName> <checkName> <stateJson> <dataJson> -> result json
  local checkPath payload out
  checkPath="$WF_HOME/action/$(ScoreService_lower "$1")/checks/$2"
  payload="$(jq -cn --argjson state "$3" --argjson data "$4" '{state:$state,data:$data}')"
  out="$(printf '%s' "$payload" | bash "$checkPath" 2>/dev/null)"
  if ! JsonUtil_valid "$out"; then
    jq -cn --arg s "$2" '{pass:false,score:0,issues:["check " + $s + " produced invalid output"]}'
    return 0
  fi
  printf '%s' "$out"
}

ScoreService_verdict() { # <failedCount> <combined> <threshold>
  [[ "$1" -eq 0 && "$2" -ge "$3" ]] && printf 'PASS' || printf 'FAIL'
}

ScoreService_score() { # <ScoreRequest json> -> result json
  local request="$1" name data stateJson manifest threshold
  local count=0 total=0 failed=0 issues='[]' result pass subScore subIssues combined verdict

  name="$(ScoreRequest_getState "$request")"
  data="$(ScoreRequest_getData "$request")"

  WorkflowStateName_isValid "$name" || { ScoreService_error "unknown state: $name"; return 0; }
  StateRepository_exists || { ScoreService_error "no state.json in $(StateRepository_dir)"; return 0; }

  stateJson="$(StateRepository_read)"
  manifest="$(ManifestRepository_load "$name")"
  [[ -n "$manifest" ]] || { ScoreService_error "no manifest for state $name"; return 0; }

  threshold="$(WorkflowState_getThreshold "$stateJson")"
  [[ -n "$threshold" ]] || threshold=70

  local script
  while IFS= read -r script; do
    [[ -n "$script" ]] || continue
    result="$(ScoreService_runCheck "$name" "$script" "$stateJson" "${data:-null}")"
    subScore="$(printf '%s' "$result" | jq -r '.score // 0')"
    pass="$(printf '%s' "$result" | jq -r '.pass // false')"
    subIssues="$(printf '%s' "$result" | jq -c '.issues // []')"
    issues="$(jq -cn --argjson a "$issues" --argjson b "$subIssues" '$a + $b')"
    count=$((count + 1))
    total=$((total + subScore))
    [[ "$pass" == "true" ]] || failed=$((failed + 1))
  done < <(printf '%s' "$manifest" | jq -r '.checks[]?' 2>/dev/null)

  if [[ "$count" -eq 0 ]]; then
    combined=100
  else
    combined=$((total / count))
  fi
  verdict="$(ScoreService_verdict "$failed" "$combined" "$threshold")"

  ScoreService_record "$name" "$stateJson" "$combined" "$verdict" "$issues" "$threshold"
}

ScoreService_record() { # <state> <stateJson> <combined> <verdict> <issues> <threshold>
  local name="$1" stateJson="$2" combined="$3" verdict="$4" issues="$5" threshold="$6"
  local attempt at score next
  attempt="$(printf '%s' "$stateJson" | jq -r --arg s "$name" '(.scores[$s].attempt // 0) + 1')"
  at="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  score="$(Score_new "$combined" "$verdict" "$attempt" "$at" "$issues")"

  next="$(WorkflowState_setScore "$stateJson" "$name" "$score")"
  StateRepository_write "$next" || { ScoreService_error "could not write state.json"; return 0; }

  AuditRepository_append workflow score \
    "$(jq -cn --arg state "$name" --argjson combined "$combined" --arg verdict "$verdict" \
      --argjson attempt "$attempt" '{state:$state,combined:$combined,verdict:$verdict,attempt:$attempt}')"

  jq -cn --arg state "$name" --argjson combined "$combined" --arg verdict "$verdict" \
    --argjson threshold "$threshold" --argjson issues "$issues" --argjson attempt "$attempt" \
    '{ok:true,state:$state,combined:$combined,verdict:$verdict,threshold:$threshold,attempt:$attempt,issues:$issues}'
}
