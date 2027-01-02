#!/usr/bin/env bash
# unblock-session.sh - host-authorized, audited exit from BLOCKED.
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/../lib/plugin-root.sh"
ENGINE_ROOT="$(wf_detect_engine_root)"
export _WF_SHIM_ENGINE_ROOT="$ENGINE_ROOT"
source "$SCRIPT_DIR/../lib/paths.sh"

TARGET=""
REASON=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --to) [[ $# -ge 2 ]] || exit 2; TARGET="$2"; shift 2 ;;
    --reason) [[ $# -ge 2 ]] || exit 2; REASON="$2"; shift 2 ;;
    -h|--help)
      echo "usage: unblock-session.sh --to INIT|PLAN|EXECUTE|REVIEW --reason TOKEN"
      exit 0 ;;
    *) echo "unblock-session.sh: unknown argument $1" >&2; exit 2 ;;
  esac
done

[[ "${WORKFLOW_OPERATOR_OVERRIDE:-}" == "1" ]] \
  || { echo "unblock-session.sh: requires host-only WORKFLOW_OPERATOR_OVERRIDE=1" >&2; exit 1; }
[[ "$TARGET" =~ ^(INIT|PLAN|EXECUTE|REVIEW)$ ]] \
  || { echo "unblock-session.sh: invalid target state" >&2; exit 2; }
[[ "$REASON" =~ ^[A-Za-z0-9._-]{3,120}$ ]] \
  || { echo "unblock-session.sh: --reason must be 3-120 safe characters" >&2; exit 2; }

CONTRACT=""
if [[ -n "${WORKFLOW_SESSION_DIR:-}" ]]; then
  CONTRACT="${WORKFLOW_SESSION_DIR%/}/contract.json"
else
  _SES_ID="${OPENCODE_SESSION_ID:-}"
  _SES_ROOT="${WORKFLOW_SESSION_ROOT:-$(resolve_project_root "$ENGINE_ROOT")/session}"
  _SES_PARENT="${OPENCODE_PARENT_SESSION_ID:-}"
  if [[ "$_SES_ID" =~ ^[A-Za-z0-9_-]+$ && ${#_SES_ID} -le 128 ]]; then
    if [[ "$_SES_PARENT" =~ ^[A-Za-z0-9_-]+$ && ${#_SES_PARENT} -le 128 ]]; then
      CONTRACT="${_SES_ROOT%/}/${_SES_PARENT}/${_SES_ID}/contract.json"
    else
      CONTRACT="${_SES_ROOT%/}/${_SES_ID}/contract.json"
    fi
  else
    CONTRACT="session/contract.json"
    RESOLVER="$SCRIPT_DIR/workflow-envelope-resolve.mjs"
    if [[ -f "$RESOLVER" ]] && command -v node >/dev/null 2>&1; then
      DISCOVERED="$(node "$RESOLVER" "$(pwd)" 2>/dev/null || true)"
      [[ -z "$DISCOVERED" || ! -f "$DISCOVERED" ]] || CONTRACT="$DISCOVERED"
    fi
  fi
fi

[[ -f "$CONTRACT" ]] || { echo "unblock-session.sh: active contract not found" >&2; exit 1; }
[[ "$(jq -r '.state // empty' "$CONTRACT" 2>/dev/null)" == "BLOCKED" ]] \
  || { echo "unblock-session.sh: active contract is not BLOCKED" >&2; exit 1; }
[[ -n "$(jq -r '.governance.memory_bootstrap.at // empty' "$CONTRACT" 2>/dev/null)" ]] \
  || { echo "unblock-session.sh: memory bootstrap receipt is required before unblocking" >&2; exit 1; }

bash "$SCRIPT_DIR/record-evidence.sh" --user-override --override-reason "$REASON" --file "$CONTRACT" \
  || { echo "unblock-session.sh: failed to record operator override" >&2; exit 1; }
bash "$SCRIPT_DIR/transition.sh" --to "$TARGET" --agent scrum-master \
  --evidence "manual:user-override:$REASON" \
  || { echo "unblock-session.sh: transition failed; inspect the contract and audit log" >&2; exit 1; }

[[ "$(jq -r '.state // empty' "$CONTRACT" 2>/dev/null)" == "$TARGET" ]] \
  || { echo "unblock-session.sh: post-transition verification failed" >&2; exit 1; }
echo "unblocked: state=$TARGET reason=$REASON"
