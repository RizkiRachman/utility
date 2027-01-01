#!/usr/bin/env bash
# DecisionCode.sh - the only four answers a check can return.
#
# ALLOW       the action is permitted in the current state
# WRONG_STATE the action is a write and the state does not allow writes
# PROTECTED   the target is a protected workflow artifact
# NOT_READY   the current state has not passed its score, or an override is missing
# BAD_ARG     the request itself is malformed

readonly DecisionCode_ALLOW="ALLOW"
readonly DecisionCode_WRONG_STATE="WRONG_STATE"
readonly DecisionCode_PROTECTED="PROTECTED"
readonly DecisionCode_NOT_READY="NOT_READY"
readonly DecisionCode_BAD_ARG="BAD_ARG"

DecisionCode_messageFor() { # <code>
  case "$1" in
    "$DecisionCode_ALLOW")       printf '%s' "allowed" ;;
    "$DecisionCode_WRONG_STATE") printf '%s' "write is only allowed in EXECUTE" ;;
    "$DecisionCode_PROTECTED")   printf '%s' "target is a protected workflow artifact" ;;
    "$DecisionCode_NOT_READY")   printf '%s' "state is not ready to leave" ;;
    "$DecisionCode_BAD_ARG")     printf '%s' "missing or invalid argument" ;;
    *)                           printf '%s' "unknown decision code" ;;
  esac
}
