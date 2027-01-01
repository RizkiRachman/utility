#!/usr/bin/env bash
# WorkflowStateName.sh - the six states of the workflow.

readonly WorkflowStateName_INIT="INIT"
readonly WorkflowStateName_PLAN="PLAN"
readonly WorkflowStateName_EXECUTE="EXECUTE"
readonly WorkflowStateName_REVIEW="REVIEW"
readonly WorkflowStateName_COMPLETE="COMPLETE"
readonly WorkflowStateName_BLOCKED="BLOCKED"

WorkflowStateName_all() {
  printf '%s\n' INIT PLAN EXECUTE REVIEW COMPLETE BLOCKED
}

WorkflowStateName_isValid() { # <name>
  case "$1" in
    INIT|PLAN|EXECUTE|REVIEW|COMPLETE|BLOCKED) return 0 ;;
  esac
  return 1
}
