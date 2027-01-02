#!/usr/bin/env bash
# continue-session.sh — sole sanctioned caller for the audited COMPLETE->INIT exit.
#
# Keeps COMPLETE terminal for ordinary work: it refuses any target state other
# than INIT, archives the completed task, truncates the live ledger, stamps the
# user override, then delegates the locked contract write to transition.sh with
# a compare-and-swap revision and an idempotency key. It never holds the shared
# lock itself (the lock is not reentrant).
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/../lib/plugin-root.sh"
export _WF_SHIM_ENGINE_ROOT="$(wf_detect_engine_root)"
source "$SCRIPT_DIR/../lib/contract-lock.sh"
source "$SCRIPT_DIR/../api.sh"

# Envelope resolution mirrors workflow-controller.sh:32-51. Deliberately no
# path arguments: a session path or id on argv trips the guard's envelope
# reference matcher. The envelope comes from env only.
CONTRACT=""
if [[ -n "${WORKFLOW_SESSION_DIR:-}" ]]; then
  CONTRACT="${WORKFLOW_SESSION_DIR%/}/contract.json"
else
  _SES_ID="${OPENCODE_SESSION_ID:-}" _SES_ROOT="${WORKFLOW_SESSION_ROOT:-$PWD/session}" _SES_PARENT="${OPENCODE_PARENT_SESSION_ID:-}"
  if [[ -n "$_SES_ID" && "$_SES_ID" =~ ^[A-Za-z0-9_-]+$ && ${#_SES_ID} -le 128 ]]; then
    if [[ -n "$_SES_PARENT" && "$_SES_PARENT" =~ ^[A-Za-z0-9_-]+$ && ${#_SES_PARENT} -le 128 ]]; then
      CONTRACT="${_SES_ROOT%/}/${_SES_PARENT}/${_SES_ID}/contract.json"
    else
      CONTRACT="${_SES_ROOT%/}/${_SES_ID}/contract.json"
    fi
  else
    CONTRACT="session/contract.json"
  fi
fi
SESSION_DIR="$(dirname "$CONTRACT")"
JOURNAL="$SESSION_DIR/journal.jsonl"
AGENT="orchestrator" REASON="continuation" DRY_RUN=0 JSON_OUT=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --agent) AGENT="$2"; shift 2 ;;
    --reason) REASON="$2"; shift 2 ;;
    --dry-run) DRY_RUN=1; shift ;;
    --json) JSON_OUT=1; shift ;;
    --help) echo "usage: continue-session.sh [--agent NAME] [--reason TEXT] [--dry-run] [--json]"; exit 0 ;;
    *) echo "continue-session.sh: unknown arg $1" >&2; exit 2 ;;
  esac
done

[[ -f "$CONTRACT" ]] || { echo "continue-session.sh: contract not found: $CONTRACT" >&2; exit 2; }
STATE=$(jq -r '.state // "INIT"' "$CONTRACT" 2>/dev/null || echo "")
SES_ID=$(jq -r '.session.session_id // "unknown"' "$CONTRACT" 2>/dev/null || echo "unknown")
N=$(jq -r '((.session.continuations // []) | length)' "$CONTRACT" 2>/dev/null || echo 0)
KEY="continuation:${SES_ID}-${N}"
EVIDENCE="manual:${KEY}:${REASON}"
ARCHIVE="$SESSION_DIR/.session/${SES_ID}/tasks/${N}"
REV=$(jq -r '.revision // 0' "$CONTRACT" 2>/dev/null || echo 0)

# Retry after a completed continuation: no second archive, no revision bump.
if [[ "$STATE" != "COMPLETE" ]] && [[ -f "$JOURNAL" ]] \
  && jq -e 'select(type == "object" and .op == "commit" and ((.idempotency_key // "") | startswith("continuation:")))' "$JOURNAL" >/dev/null 2>&1; then
  echo "ALREADY_APPLIED"
  exit 0
fi
# Every other non-COMPLETE state is refused; no write, no archive.
if [[ "$STATE" != "COMPLETE" ]]; then
  echo "continue-session.sh: continuation requires state COMPLETE (got $STATE)" >&2
  exit 2
fi

if [[ "$DRY_RUN" == 1 ]]; then
  printf 'DRY_RUN state=%s revision=%s archive=%s evidence=%s\n' "$STATE" "$REV" "$ARCHIVE" "$EVIDENCE"
  exit 0
fi

# AC5: archive the completed task's artifacts before touching live state.
mkdir -p "$ARCHIVE" || exit 1
for f in contract.json state.md scores.jsonl workflow-audit.jsonl tool-audit.jsonl journal.jsonl policy-manifest.json; do
  if [[ -f "$SESSION_DIR/$f" ]]; then cp "$SESSION_DIR/$f" "$ARCHIVE/$f" || exit 1; fi
done
: > "$SESSION_DIR/scores.jsonl"
STATE_TPL="$(wf_contract_state_template)"
if [[ -n "$STATE_TPL" && -f "$STATE_TPL" ]]; then
  cp "$STATE_TPL" "$SESSION_DIR/state.md" || true
fi

# CAS loop: transition.sh holds the lock for the audited write. Re-stamp the
# override after a stale revision; three attempts cover ordinary races.
OUT="" RC=1
for attempt in 1 2 3; do
  REV=$(jq -r '.revision // 0' "$CONTRACT" 2>/dev/null || echo 0)
  contract_lock_acquire "$(dirname "$CONTRACT")" 30 || exit 1
  _ct="$(contract_lock_tmp "$CONTRACT")" || { contract_lock_release; exit 1; }
  if ! jq '.governance.user_override = true' "$CONTRACT" > "$_ct" 2>/dev/null \
     || ! jq -e . "$_ct" >/dev/null 2>&1 || ! mv "$_ct" "$CONTRACT"; then
    rm -f "$_ct" 2>/dev/null || true
    contract_lock_release
    exit 1
  fi
  contract_lock_release
  OUT=$(bash "$SCRIPT_DIR/transition.sh" --to INIT --agent "$AGENT" \
    --evidence "$EVIDENCE" --expect-revision "$REV" --idempotency-key "$KEY" 2>&1)
  RC=$?
  if [[ "$RC" -eq 0 ]]; then break; fi
  if grep -q 'STALE_REVISION' <<< "$OUT"; then continue; fi
  echo "$OUT" >&2
  exit 1
done
if [[ "$RC" -ne 0 ]]; then
  echo "continue-session.sh: transition failed after 3 attempts" >&2
  exit 1
fi

# Post-verify: identity preserved, scope reset, history appended, chain intact.
NEW_REV=$(jq -r '.revision // 0' "$CONTRACT")
NEW_STATE=$(jq -r '.state // ""' "$CONTRACT")
NEW_COUNT=$(jq -r '((.session.continuations // []) | length)' "$CONTRACT")
if [[ "$NEW_STATE" != "INIT" || "$NEW_COUNT" -ne $((N + 1)) || "$NEW_REV" -ne $((REV + 1)) ]]; then
  echo "continue-session.sh: post-verify failed (state=$NEW_STATE revision=$NEW_REV continuations=$NEW_COUNT)" >&2
  exit 1
fi
if ! bash "$SCRIPT_DIR/workflow-controller.sh" --verify-chain >/dev/null 2>&1; then
  echo "continue-session.sh: audit hash chain verification failed" >&2
  exit 1
fi
if [[ "$JSON_OUT" == 1 ]]; then
  jq -cn --arg id "$SES_ID" --arg key "$KEY" --arg archive "$ARCHIVE" \
    --argjson rev "$NEW_REV" --argjson count "$NEW_COUNT" \
    '{state:"INIT",session_id:$id,continuation_count:$count,revision:$rev,idempotency_key:$key,archive_dir:$archive}'
else
  echo "continuation complete: state=INIT revision=$NEW_REV continuations=$NEW_COUNT archive=$ARCHIVE"
fi
