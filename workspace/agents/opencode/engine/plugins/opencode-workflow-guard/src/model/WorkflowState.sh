#!/usr/bin/env bash
# WorkflowState.sh - accessors over the state.json document.

WorkflowState_getState()     { JsonUtil_get "$1" state; }
WorkflowState_getRevision()  { JsonUtil_get "$1" revision; }
WorkflowState_getThreshold() { JsonUtil_get "$1" threshold; }

WorkflowState_getScore() { # <stateJson> <stateName>
  printf '%s' "$1" | jq -c --arg s "$2" '.scores[$s] // null' 2>/dev/null
}

WorkflowState_isPass() { # <stateJson> <stateName>
  [[ "$(printf '%s' "$1" | jq -r --arg s "$2" '.scores[$s].verdict // "PENDING"' 2>/dev/null)" == "PASS" ]]
}

WorkflowState_setState() { # <stateJson> <newState>
  printf '%s' "$1" | jq -c --arg s "$2" '.state = $s | .revision = ((.revision // 0) + 1)' 2>/dev/null
}

WorkflowState_setScore() { # <stateJson> <stateName> <scoreJson>
  printf '%s' "$1" | jq -c --arg s "$2" --argjson sc "$3" \
    '.scores[$s] = $sc | .revision = ((.revision // 0) + 1)' 2>/dev/null
}

WorkflowState_setBlocked() { # <stateJson> <from> <reason>
  printf '%s' "$1" | jq -c --arg from "$2" --arg reason "$3" \
    '.blocked = {from:$from,reason:$reason} | .revision = ((.revision // 0) + 1)' 2>/dev/null
}

WorkflowState_clearBlocked() { # <stateJson>
  printf '%s' "$1" | jq -c '.blocked = {from:null,reason:""} | .revision = ((.revision // 0) + 1)' 2>/dev/null
}
