#!/usr/bin/env bash
# contract-recover.sh - break-glass restore of an unparseable envelope.
# Never auto-repairs: requires --agent and --reason, restores only from a
# validated snapshot, and audits the source and both hashes. Invoked by the
# sanctioned pre_shell exception while the guard is otherwise fail-closed.
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/../lib/plugin-root.sh"
export _WF_SHIM_ENGINE_ROOT="$(wf_detect_engine_root)"
source "$SCRIPT_DIR/../lib/contract-lock.sh"
source "$SCRIPT_DIR/../api.sh"

AGENT=""; REASON=""; CONTRACT="${CONTRACT_FILE:-}"
while [[ $# -gt 0 ]]; do
  case "$1" in
    --agent) AGENT="$2"; shift 2 ;;
    --reason) REASON="$2"; shift 2 ;;
    --contract) CONTRACT="$2"; shift 2 ;;
    *) echo "contract-recover: unknown arg $1" >&2; exit 2 ;;
  esac
done
[[ -n "$AGENT" ]] || { echo "contract-recover: --agent required" >&2; exit 2; }
[[ -n "$REASON" ]] || { echo "contract-recover: --reason required" >&2; exit 2; }
[[ "$AGENT" =~ ^[A-Za-z0-9_-]+$ ]] || { echo "contract-recover: invalid agent id" >&2; exit 2; }
OPENCODE_SES_ID=""
if [[ -n "${OPENCODE_SESSION_ID:-}" && "$OPENCODE_SESSION_ID" =~ ^[A-Za-z0-9_-]+$ ]]; then OPENCODE_SES_ID="$OPENCODE_SESSION_ID"; fi

if [[ -z "$CONTRACT" ]]; then
  if [[ -n "${WORKFLOW_SESSION_DIR:-}" ]]; then
    CONTRACT="${WORKFLOW_SESSION_DIR}/contract.json"
  elif [[ -n "${OPENCODE_SESSION_ID:-}" && "$OPENCODE_SESSION_ID" =~ ^[A-Za-z0-9_-]+$ ]]; then
    ROOT="${WORKFLOW_SESSION_ROOT:-$(pwd)/session}"
    PARENT="${OPENCODE_PARENT_SESSION_ID:-}"
    if [[ -n "$PARENT" && "$PARENT" =~ ^[A-Za-z0-9_-]+$ ]]; then
      CONTRACT="${ROOT}/${PARENT}/${OPENCODE_SESSION_ID}/contract.json"
    else
      CONTRACT="${ROOT}/${OPENCODE_SESSION_ID}/contract.json"
    fi
  else
    CONTRACT="$(pwd)/session/contract.json"
  fi
fi
SESSION_DIR="$(dirname "$CONTRACT")"
AUDIT="${AUDIT_FILE:-$SESSION_DIR/workflow-audit.jsonl}"
if [[ -f "$CONTRACT" ]]; then
  if jq -e . "$CONTRACT" >/dev/null 2>&1; then
    # No-rewind guard: a parseable BLOCKED envelope is healthy state, not a
    # torn write. Restoring an older snapshot here would silently rewind
    # BLOCKED; only a manual user override may leave that state.
    if [[ "$(jq -r '.state // ""' "$CONTRACT" 2>/dev/null)" == "BLOCKED" ]]; then
      echo "contract-recover: envelope is BLOCKED and parseable; refusing to rewind (manual override required)" >&2
      exit 3
    fi
    echo "contract-recover: envelope already parses; no repair needed" >&2
    exit 0
  fi
else
  # A missing envelope is the same break-glass case: fail-closed leaves no
  # tool able to create one, so recovery may bootstrap it from a snapshot.
  :
fi

BEFORE=$(sha256sum "$CONTRACT" 2>/dev/null | cut -d' ' -f1)
BEFORE="${BEFORE:-missing}"
# Best-effort ownership hint from the torn file; never a deny on its own.
HINT=$(grep -aoE '"ses_id"[[:space:]]*:[[:space:]]*"[A-Za-z0-9_-]+"' "$CONTRACT" 2>/dev/null | head -1 | grep -oE '[A-Za-z0-9_-]+"$' | tr -d '"' || true)

SRC=""
SRC_MTIME=0
consider() {
  local f="$1" sid=""
  [[ -f "$f" ]] || return 0
  jq -e . "$f" >/dev/null 2>&1 || return 0
  if [[ -n "$HINT" ]]; then
    sid=$(jq -r '.session_bootstrap.ses_id // empty' "$f" 2>/dev/null || echo "")
    [[ -z "$sid" || "$sid" == "$HINT" ]] || return 0
  fi
  if [[ -n "$OPENCODE_SES_ID" ]]; then
    sid=$(jq -r '.session_bootstrap.ses_id // empty' "$f" 2>/dev/null || echo "")
    [[ -z "$sid" || "$sid" == "$OPENCODE_SES_ID" ]] || return 0
  fi
  local m
  m=$(stat -c %Y "$f" 2>/dev/null || echo 0)
  if (( m >= SRC_MTIME )); then SRC="$f"; SRC_MTIME="$m"; fi
}
consider "${CONTRACT}.prev"
for f in "$SESSION_DIR"/archive/*/contract.json "$SESSION_DIR"/.session/*/tasks/*/contract.json; do
  consider "$f"
done
if [[ -z "$SRC" && -n "${WORKFLOW_SESSION_ROOT:-}" && -d "${WORKFLOW_SESSION_ROOT:-}" ]]; then
  for f in "$WORKFLOW_SESSION_ROOT"/contract.json "$WORKFLOW_SESSION_ROOT"/*/contract.json "$WORKFLOW_SESSION_ROOT"/*/*/contract.json; do
    consider "$f"
  done
fi
if [[ -z "$SRC" ]]; then
  TEMPLATE="$(wf_contract_template)"
  jq -e . "$TEMPLATE" >/dev/null 2>&1 && SRC="$TEMPLATE"
fi
[[ -n "$SRC" ]] || { echo "contract-recover: no validated snapshot for $CONTRACT" >&2; exit 2; }

contract_lock_acquire "$SESSION_DIR" 30 || { echo "contract-recover: lock timeout" >&2; exit 2; }
TMP="$(contract_lock_tmp "$CONTRACT")" || { contract_lock_release; echo "contract-recover: mktemp failed" >&2; exit 2; }
if ! jq '.' "$SRC" > "$TMP" 2>/dev/null || ! jq -e . "$TMP" >/dev/null 2>&1 || ! mv "$TMP" "$CONTRACT"; then
  rm -f "$TMP" 2>/dev/null || true
  contract_lock_release
  echo "contract-recover: restore failed" >&2
  exit 2
fi
contract_lock_release
AFTER=$(sha256sum "$CONTRACT" 2>/dev/null | cut -d' ' -f1)
mkdir -p "$SESSION_DIR" 2>/dev/null || true
printf '%s\n' "$(jq -cn --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg ag "$AGENT" --arg rs "$REASON" \
  --arg src "$SRC" --arg before "$BEFORE" --arg after "$AFTER" \
  '{ts:$ts,op:"contract_recover",status:"allow",agent:$ag,reason:$rs,source:$src,sha_before:$before,sha_after:$after}')" >> "$AUDIT" 2>/dev/null || true
echo "contract-recover: restored $CONTRACT from $SRC (sha $AFTER)"
