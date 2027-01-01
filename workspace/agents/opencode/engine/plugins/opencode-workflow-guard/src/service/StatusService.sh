#!/usr/bin/env bash
# StatusService.sh - read-only summary of the current state.

StatusService_status() {
  local stateJson
  if ! StateRepository_exists; then
    jq -cn --arg path "$(StateRepository_path)" '{state:null,statePath:$path}'
    return 0
  fi
  stateJson="$(StateRepository_read)"
  printf '%s' "$stateJson" | jq -c --arg path "$(StateRepository_path)" --arg audit "$(AuditRepository_path)" \
    '{state:.state,revision:.revision,taskId:.taskId,blocked:.blocked,scores:.scores,statePath:$path,auditPath:$audit}' 2>/dev/null
}
