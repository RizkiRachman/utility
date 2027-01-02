#!/usr/bin/env bash
# TransitionCommand.sh - wf transition --to STATE --agent NAME [--override user] [--reason TEXT]

TransitionCommand_execute() {
  local to="" agent="" override="" reason=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --to)       to="${2:-}"; shift 2 ;;
      --agent)    agent="${2:-}"; shift 2 ;;
      --override) override="${2:-}"; shift 2 ;;
      --reason)   reason="${2:-}"; shift 2 ;;
      *) echo "wf transition: unknown option $1" >&2; return 2 ;;
    esac
  done
  if [[ -z "$to" || -z "$agent" ]]; then
    GuardDecision_deny "$DecisionCode_BAD_ARG" "--to and --agent are required"
    return 2
  fi
  local request decision
  request="$(TransitionRequest_new "$to" "$agent" "$override" "$reason")"
  decision="$(TransitionService_transition "$request")"
  printf '%s\n' "$decision"
  GuardDecision_isAllowed "$decision" || return 1
}
