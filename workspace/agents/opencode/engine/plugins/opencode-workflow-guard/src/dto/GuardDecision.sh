#!/usr/bin/env bash
# GuardDecision.sh - the answer of every wf command.

GuardDecision_new() { # <allow true|false> <code> <message> <fix>
  jq -cn --argjson allow "$1" --arg code "$2" --arg message "$3" --arg fix "$4" \
    '{allow:$allow,code:$code,message:$message,fix:$fix}'
}

GuardDecision_allow()   { GuardDecision_new true  "$DecisionCode_ALLOW" "" ""; }
GuardDecision_deny()    { GuardDecision_new false "$1" "$2" "${3:-}"; }

GuardDecision_getAllow()   { JsonUtil_get "$1" allow; }
GuardDecision_getCode()    { JsonUtil_get "$1" code; }
GuardDecision_getMessage() { JsonUtil_get "$1" message; }
GuardDecision_getFix()     { JsonUtil_get "$1" fix; }

GuardDecision_isAllowed() {
  [[ "$(GuardDecision_getAllow "$1")" == "true" ]]
}
