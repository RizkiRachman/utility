#!/usr/bin/env bash
#
# lib/session-chain.sh — single shared session-envelope resolution chain (R7/R8)
#
# One channel per rule: the controller, record-evidence.sh, bootstrap-session.sh
# and phase-exit.sh all resolve the active contract through this library instead
# of re-deriving their own default. The chain mirrors resolveSessionLayout in
# plugins/opencode-workflow-guard/guard.js and the block at the top of
# workflow-controller.sh (pinned by session/controller-session-dir.sh):
#
#   0. explicit CONTRACT_FILE wins (eval harnesses, sanctioned overrides)
#   1. WORKFLOW_SESSION_DIR -> <dir>/contract.json
#   2. sanitized OPENCODE_SESSION_ID (+ OPENCODE_PARENT_SESSION_ID) under
#      WORKFLOW_SESSION_ROOT -> <root>/<parent>/<ses_id>/contract.json, or
#      <root>/<ses_id>/contract.json at top level. Ids use the same
#      sanitization as session-isolation-guard.sh (^[A-Za-z0-9_-]+$, <=128).
#   3. legacy <project-root>/session/contract.json (source checkouts, fixtures)
#
# Read-only: nothing here creates, copies or repairs an envelope. Scaffolding
# lives in scripts/bootstrap-session.sh (one call, one receipt chain).

if [[ -n "${_WFSESSIONCHAIN_Sourced:-}" ]]; then
  return 0 2>/dev/null || true
fi
_WFSESSIONCHAIN_Sourced=1

# wf_chain_id_ok ID — sanitization shared with the isolation guard.
wf_chain_id_ok() {
  local id="$1"
  [[ -n "$id" && "$id" =~ ^[A-Za-z0-9_-]+$ && ${#id} -le 128 ]]
}

# resolve_session_contract [ENGINE_ROOT]
#   Prints the resolved contract path (it may not exist yet: a missing envelope
#   is the bootstrap script's job, not the resolver's). Never fails.
resolve_session_contract() {
  local engine_root="${1:-${_WF_SHIM_ENGINE_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)}}"
  if [[ -n "${CONTRACT_FILE:-}" ]]; then
    printf '%s\n' "$CONTRACT_FILE"
    return 0
  fi
  if [[ -n "${WORKFLOW_SESSION_DIR:-}" ]]; then
    printf '%s\n' "${WORKFLOW_SESSION_DIR%/}/contract.json"
    return 0
  fi
  local id="${OPENCODE_SESSION_ID:-}" parent="${OPENCODE_PARENT_SESSION_ID:-}" root
  if wf_chain_id_ok "$id" && { [[ -z "$parent" ]] || wf_chain_id_ok "$parent"; }; then
    if [[ -n "${WORKFLOW_SESSION_ROOT:-}" ]]; then
      root="${WORKFLOW_SESSION_ROOT%/}"
    else
      # shellcheck source=paths.sh
      [[ "$(type -t resolve_project_root 2>/dev/null || true)" == "function" ]] \
        || source "$(dirname "${BASH_SOURCE[0]}")/paths.sh"
      root="$(resolve_project_root "$engine_root")/session"
    fi
    if [[ -n "$parent" ]]; then
      printf '%s\n' "${root%/}/${parent}/${id}/contract.json"
    else
      printf '%s\n' "${root%/}/${id}/contract.json"
    fi
    return 0
  fi
  printf '%s\n' "session/contract.json"
}
