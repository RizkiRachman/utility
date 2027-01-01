#!/usr/bin/env bash
# TransitionService.sh - the only code that changes state.json .state.
#
# Chain of responsibility: every guard prints a denial and stops the chain,
# or prints nothing and lets the next guard run.

TransitionService_guards() {
  printf '%s\n' \
    TransitionService_guardStateName \
    TransitionService_guardStateFile \
    TransitionService_guardEdge \
    TransitionService_guardScore \
    TransitionService_guardOverride
}

TransitionService_guardStateName() { # <request> <stateJson> <from> <to>
  WorkflowStateName_isValid "$4" && return 0
  GuardDecision_deny "$DecisionCode_BAD_ARG" "unknown state: $4"
}

TransitionService_guardStateFile() { # <request> <stateJson> <from> <to>
  [[ -n "$2" ]] && return 0
  GuardDecision_deny "$DecisionCode_BAD_ARG" "no state.json in $(StateRepository_dir)"
}

TransitionService_guardEdge() { # <request> <stateJson> <from> <to>
  [[ -n "$(RulesRepository_findEdge "$(RulesRepository_load)" "$3" "$4")" ]] && return 0
  GuardDecision_deny "$DecisionCode_BAD_ARG" "no transition $3 -> $4"
}

TransitionService_guardScore() { # <request> <stateJson> <from> <to>
  local edge
  edge="$(RulesRepository_findEdge "$(RulesRepository_load)" "$3" "$4")"
  [[ "$(printf '%s' "$edge" | jq -r '.requireScore // false')" == "true" ]] || return 0
  WorkflowState_isPass "$2" "$3" && return 0
  GuardDecision_deny "$DecisionCode_NOT_READY" "state $3 has no PASS score"
}

TransitionService_guardOverride() { # <request> <stateJson> <from> <to>
  local edge override
  edge="$(RulesRepository_findEdge "$(RulesRepository_load)" "$3" "$4")"
  [[ "$(printf '%s' "$edge" | jq -r '.requireOverride // false')" == "true" ]] || return 0
  override="$(TransitionRequest_getOverride "$1")"
  [[ "$override" == "user" || "$override" == "true" ]] && return 0
  GuardDecision_deny "$DecisionCode_NOT_READY" "transition $3 -> $4 requires --override user"
}

TransitionService_firstDenial() { # <request> <stateJson> <from> <to>
  local guard denial
  for guard in $(TransitionService_guards); do
    denial="$("$guard" "$@")"
    if [[ -n "$denial" ]]; then
      printf '%s' "$denial"
      return 0
    fi
  done
}

TransitionService_apply() { # <request> <stateJson> <from> <to> -> GuardDecision json
  local request="$1" stateJson="$2" from="$3" to="$4" next
  next="$(WorkflowState_setState "$stateJson" "$to")"
  if [[ "$to" == "$WorkflowStateName_BLOCKED" ]]; then
    next="$(WorkflowState_setBlocked "$next" "$from" "$(TransitionRequest_getReason "$request")")"
  elif [[ "$from" == "$WorkflowStateName_BLOCKED" ]]; then
    next="$(WorkflowState_clearBlocked "$next")"
  fi
  if ! StateRepository_write "$next"; then
    GuardDecision_deny "$DecisionCode_BAD_ARG" "could not write state.json"
    return 0
  fi
  AuditRepository_append workflow transition \
    "$(jq -cn --arg from "$from" --arg to "$to" --arg agent "$(TransitionRequest_getAgent "$request")" \
      '{from:$from,to:$to,agent:$agent}')"
  GuardDecision_new true "$DecisionCode_ALLOW" "$from -> $to" ""
}

TransitionService_transition() { # <TransitionRequest json> -> GuardDecision json
  local request="$1" to stateJson from denial
  to="$(TransitionRequest_getTo "$request")"
  stateJson="$(StateRepository_read)"
  from="$(WorkflowState_getState "$stateJson")"

  denial="$(TransitionService_firstDenial "$request" "$stateJson" "$from" "$to")"
  if [[ -n "$denial" ]]; then
    printf '%s' "$denial"
    return 0
  fi

  TransitionService_apply "$request" "$stateJson" "$from" "$to"
}
