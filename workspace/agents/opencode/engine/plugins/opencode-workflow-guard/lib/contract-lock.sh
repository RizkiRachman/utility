#!/usr/bin/env bash
# contract-lock.sh - shared exclusive lock for envelope contract writers.
# Source this from every script that rewrites the live contract. Each
# read -> transform -> mktemp -> mv sequence must be wrapped in
# contract_lock_acquire / contract_lock_release. flock is inherited by child
# processes, so a hook-driven controller call and a transition.sh call
# serialize on the same inode instead of tearing a shared temp file.
# The lock prevents lost updates; callers must still use unique temp files.
if [[ -n "${_CONTRACT_LOCK_SOURCED:-}" ]]; then
  return 0 2>/dev/null || true
fi
_CONTRACT_LOCK_SOURCED=1
_CONTRACT_LOCK_FD=""
_CONTRACT_LOCK_PATH=""

contract_lock_acquire() {
  local dir="${1:-$(pwd)}" timeout="${2:-30}"
  _CONTRACT_LOCK_PATH="${CONTRACT_LOCK_PATH:-${dir}/contract.lock}"
  mkdir -p "$dir" 2>/dev/null || return 1
  exec 198<>"$_CONTRACT_LOCK_PATH" || return 1
  if command -v flock >/dev/null 2>&1; then
    flock -w "$timeout" 198 2>/dev/null || return 2
  fi
  _CONTRACT_LOCK_FD=198
  return 0
}

contract_lock_release() {
  [[ -n "$_CONTRACT_LOCK_FD" ]] || return 0
  local fd="$_CONTRACT_LOCK_FD"
  flock -u "$fd" 2>/dev/null || true
  # The group-scoped stderr redirect is essential: `exec ... 2>/dev/null`
  # would redirect the caller's stderr permanently and swallow its errors.
  { eval "exec ${fd}>&-"; } 2>/dev/null || true
  _CONTRACT_LOCK_FD=""
  _CONTRACT_LOCK_PATH=""
  return 0
}

# Unique staging file beside the target, for same-filesystem rename.
contract_lock_tmp() {
  local target="$1"
  mktemp "${target}.XXXXXX" 2>/dev/null
}
