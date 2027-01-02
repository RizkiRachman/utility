#!/usr/bin/env bash
# ScoreCommand.sh - wf score --state STATE [--data JSON]

ScoreCommand_execute() {
  local state="" data="null"
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --state) state="${2:-}"; shift 2 ;;
      --data)  data="${2:-null}"; shift 2 ;;
      *) echo "wf score: unknown option $1" >&2; return 2 ;;
    esac
  done
  if [[ -z "$state" ]]; then
    echo "wf score: --state is required" >&2
    return 2
  fi
  local request result
  request="$(ScoreRequest_new "$state" "$data")"
  result="$(ScoreService_score "$request")"
  printf '%s\n' "$result"
  [[ "$(printf '%s' "$result" | jq -r '.ok // false')" == "true" ]] || return 1
}
