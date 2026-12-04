#!/usr/bin/env bash
# transition.sh — the ONLY sanctioned way to mutate contract.state.
# Serializes writers with the shared directory lock, validates through the
# controller, checks the completion policy on the COMPLETE edge, then writes
# atomically.
#
# File-based foundation (shadow-first, additive):
#   --expect-revision N   fail with STALE_REVISION when the stored revision
#                         differs (CAS check under the lock)
#   --idempotency-key KEY exit 0 with ALREADY_APPLIED when the journal
#                         already holds a committed line for KEY
#   --recover             read-only report: last journal line + revision match
# Without these flags the behavior is exactly as before the foundation.
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SESSION_DIR="${WORKFLOW_SESSION_DIR:-session}"
CONTRACT="${CONTRACT_FILE:-$SESSION_DIR/contract.json}"
JOURNAL="${JOURNAL_FILE:-$(dirname "$CONTRACT")/journal.jsonl}"
TO="" AGENT="" EVIDENCE="" EXPECT_REV="" IDEM_KEY="" RECOVER=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --to) TO="$2"; shift 2 ;; --agent) AGENT="$2"; shift 2 ;;
    --evidence) EVIDENCE="$2"; shift 2 ;;
    --expect-revision) EXPECT_REV="$2"; shift 2 ;;
    --idempotency-key) IDEM_KEY="$2"; shift 2 ;;
    --recover) RECOVER=1; shift ;;
    *) echo "transition.sh: unknown arg $1" >&2; exit 2 ;;
  esac
done
if [[ "$RECOVER" == 1 ]]; then
  # Read-only crash-recovery report; never mutates anything.
  if [[ -f "$JOURNAL" ]]; then
    last=$(tail -n 1 "$JOURNAL")
    echo "last: $last"
    jrev=$(printf '%s' "$last" | jq -r '.revision // empty' 2>/dev/null)
    crev=""
    [[ -f "$CONTRACT" ]] && crev=$(jq -r '.revision // empty' "$CONTRACT" 2>/dev/null)
    if [[ -n "$jrev" && -n "$crev" && "$jrev" == "$crev" ]]; then
      echo "revision: match ($crev)"
    else
      echo "revision: mismatch (journal=${jrev:-none} contract=${crev:-none})"
    fi
  else
    echo "journal: missing ($JOURNAL)"
  fi
  exit 0
fi
[[ -n "$TO" && -n "$AGENT" && -n "$EVIDENCE" ]] || { echo "usage: transition.sh --to STATE --agent NAME --evidence ID [--expect-revision N] [--idempotency-key KEY] | --recover" >&2; exit 2; }
[[ -f "$CONTRACT" ]] || { echo "transition.sh: contract not found: $CONTRACT" >&2; exit 1; }

source "$SCRIPT_DIR/lib/common.sh"
acquire_file_lock "$CONTRACT" || exit 1
trap release_file_lock EXIT
FROM=$(jq -r '.state // "INIT"' "$CONTRACT") || exit 1

# Revision CAS (under the lock): the stored revision is read here and
# revision+1 is written in the same jq update below. A mismatch exits before
# any write or stamp.
CUR_REV=$(jq -r '.revision // 0' "$CONTRACT") || exit 1
[[ "$CUR_REV" =~ ^[0-9]+$ ]] || CUR_REV=0
NEW_REV=$((CUR_REV + 1))
if [[ -n "$EXPECT_REV" ]]; then
  [[ "$EXPECT_REV" =~ ^[0-9]+$ ]] || { echo "transition.sh: --expect-revision expects a number" >&2; exit 2; }
  if [[ "$EXPECT_REV" != "$CUR_REV" ]]; then
    echo "STALE_REVISION" >&2
    exit 1
  fi
fi
# Idempotency: a committed journal line carrying the same key means this
# transition already applied; exit 0 without writing.
if [[ -n "$IDEM_KEY" && -f "$JOURNAL" ]] \
  && jq -e --arg k "$IDEM_KEY" 'select(type == "object" and .op == "commit" and .idempotency_key == $k)' "$JOURNAL" >/dev/null 2>&1; then
  echo "ALREADY_APPLIED"
  exit 0
fi

# Stamp governance.rules_sha256 at INIT->PLAN when absent. Computed only:
# never hand-authored, and never overwritten once present (the controller
# verifies it against the live rules file at every later transition).
RULES_FILE="${RULES_FILE:-$SCRIPT_DIR/../rules/rules.json}"
if [[ "$FROM" == "INIT" && "$TO" == "PLAN" ]] \
  && [[ -z "$(jq -r '.governance.rules_sha256 // empty' "$CONTRACT" 2>/dev/null)" ]] \
  && [[ -f "$RULES_FILE" ]]; then
  if command -v sha256sum >/dev/null 2>&1; then
    _rules_sha=$(sha256sum "$RULES_FILE" | cut -d' ' -f1)
  else
    _rules_sha=$(shasum -a 256 "$RULES_FILE" | cut -d' ' -f1)
  fi
  jq --arg sha "$_rules_sha" '.governance.rules_sha256 = $sha' "$CONTRACT" > "${CONTRACT}.stamp" \
    && mv "${CONTRACT}.stamp" "$CONTRACT" || exit 1
fi

if [[ "$TO" == "COMPLETE" ]]; then
  bash "$SCRIPT_DIR/workflow-controller.sh" pre_completion --agent "$AGENT" || exit 1
fi
bash "$SCRIPT_DIR/workflow-controller.sh" pre_transition --to "$TO" --agent "$AGENT" --evidence "$EVIDENCE" || exit 1
# Journal intent (best effort): recorded before the contract write; a missing
# journal directory never fails the transition.
journal_append() {
  mkdir -p "$(dirname "$JOURNAL")" 2>/dev/null || return 0
  printf '%s\n' "$1" >> "$JOURNAL" 2>/dev/null || return 0
}
journal_line() {
  jq -cn --arg op "$1" --arg from "$FROM" --arg to "$TO" --argjson rev "$NEW_REV" --arg key "$IDEM_KEY" \
    '{op:$op,from:$from,to:$to,revision:$rev} + (if $key == "" then {} else {idempotency_key:$key} end)'
}
intent=$(journal_line intent) && journal_append "$intent" || true
stamp=""
if [[ "$TO" == "BLOCKED" ]]; then stamp="$(date -u +%Y-%m-%dT%H:%M:%SZ)"; fi
jq --arg to "$TO" --arg from "$FROM" --arg stamp "$stamp" --arg ts "$stamp" --argjson rev "$NEW_REV" '
  .state = $to
  | .revision = $rev
  | if $to == "BLOCKED" then
      .retry.blocked_at = $stamp
      | .retry.escalation_trace += [{
          phase: (.retry.current_phase // ""), blocked_at: $stamp,
          reason: "blocked via transition.sh", issues: (.retry.issues // []),
          attempt: (.retry.attempt // 0)
        }]
    elif $from == "BLOCKED" then .retry.blocked_at = null
    else . end
' "$CONTRACT" > "${CONTRACT}.new" || exit 1
mv "${CONTRACT}.new" "$CONTRACT" || exit 1
# Journal commit (best effort): written only after the contract write landed.
commit=$(journal_line commit) && journal_append "$commit" || true
bash "$SCRIPT_DIR/workflow-controller.sh" post_transition --from "$FROM" --to "$TO" || exit 1
echo "state: $FROM -> $TO"
