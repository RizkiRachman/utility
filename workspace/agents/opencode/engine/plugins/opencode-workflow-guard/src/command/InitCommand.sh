#!/usr/bin/env bash
# InitCommand.sh - wf init --task-id ID : create state.json from the template.

InitCommand_execute() {
  local taskId=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --task-id) taskId="${2:-}"; shift 2 ;;
      *) echo "wf init: unknown option $1" >&2; return 2 ;;
    esac
  done
  if StateRepository_exists; then
    echo "wf init: state.json already exists at $(StateRepository_path)" >&2
    return 1
  fi
  if ! StateRepository_create "$taskId"; then
    echo "wf init: could not write $(StateRepository_path)" >&2
    return 1
  fi
  AuditRepository_append workflow init "$(jq -cn --arg taskId "$taskId" '{taskId:$taskId}')"
  printf '{"ok":true,"state":"INIT","statePath":"%s"}\n' "$(StateRepository_path)"
}
