#!/usr/bin/env bash
# AuditRepository.sh - one append-only audit log, two event types.
#
# WORKFLOW_AUDIT=all (default) | deny (tool events only for denials) | off
# Logging is a side channel: every function here returns 0, even when the
# file cannot be written. The decision never depends on it.

AuditRepository_mode() {
  printf '%s' "${WORKFLOW_AUDIT:-all}"
}

AuditRepository_dir() {
  printf '%s' "$(StateRepository_dir)"
}

AuditRepository_path() {
  printf '%s/audit.jsonl' "$(AuditRepository_dir)"
}

AuditRepository_append() { # <type> <op> <fieldsJson>
  local type="$1" op="$2" fields="${3:-}" mode dir line
  mode="$(AuditRepository_mode)"
  [[ "$mode" == "off" ]] && return 0
  [[ -n "$fields" ]] || fields='{}'
  dir="$(AuditRepository_dir)"
  mkdir -p "$dir" 2>/dev/null || return 0
  line="$(jq -cn --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg type "$type" --arg op "$op" \
    --argjson extra "$fields" '{ts:$ts,type:$type,op:$op} + $extra' 2>/dev/null)" || return 0
  printf '%s\n' "$line" >> "$(AuditRepository_path)" 2>/dev/null || true
  return 0
}
