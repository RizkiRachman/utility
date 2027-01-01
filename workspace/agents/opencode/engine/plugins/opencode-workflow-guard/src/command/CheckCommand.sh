#!/usr/bin/env bash
# CheckCommand.sh - wf check --tool NAME --target VALUE

CheckCommand_execute() {
  local tool="" target=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --tool)   tool="${2:-}"; shift 2 ;;
      --target) target="${2:-}"; shift 2 ;;
      *) echo "wf check: unknown option $1" >&2; return 2 ;;
    esac
  done
  if [[ -z "$tool" ]]; then
    GuardDecision_deny "$DecisionCode_BAD_ARG" "--tool is required"
    return 2
  fi
  local request decision
  request="$(CheckRequest_new "$tool" "$target")"
  decision="$(GuardService_check "$request")"
  printf '%s\n' "$decision"
  GuardDecision_isAllowed "$decision" || return 1
}
