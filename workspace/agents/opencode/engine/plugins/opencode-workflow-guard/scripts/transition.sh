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
source "$SCRIPT_DIR/../lib/plugin-root.sh"
export _WF_SHIM_ENGINE_ROOT="$(wf_detect_engine_root)"
source "$SCRIPT_DIR/../lib/contract-lock.sh"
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

source "$SCRIPT_DIR/../lib/common.sh"
acquire_file_lock "$CONTRACT" || exit 1
trap release_file_lock EXIT
FROM=$(jq -r '.state // "INIT"' "$CONTRACT") || exit 1

# Idempotency keys take precedence over same-state no-op handling: a
# committed key identifies the original logical transition, even if it was
# delivered again after the contract has reached its target state.
if [[ -n "$IDEM_KEY" && -f "$JOURNAL" ]] \
  && jq -e --arg k "$IDEM_KEY" 'select(type == "object" and .op == "commit" and .idempotency_key == $k)' "$JOURNAL" >/dev/null 2>&1; then
  echo "ALREADY_APPLIED"
  exit 0
fi

# A repeated request for the current state is an idempotent success.  It
# must not increment revision, append transition intent/commit records, or
# rewrite state.md.
if [[ "$FROM" == "$TO" ]]; then
  echo "ALREADY_AT_STATE"
  echo "state: $FROM (unchanged)"
  exit 0
fi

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
RULES_FILE="${RULES_FILE:-$(wf_rules_file)}"
if [[ "$FROM" == "INIT" && "$TO" == "PLAN" ]] \
  && [[ -z "$(jq -r '.governance.rules_sha256 // empty' "$CONTRACT" 2>/dev/null)" ]] \
  && [[ -f "$RULES_FILE" ]]; then
  if command -v sha256sum >/dev/null 2>&1; then
    _rules_sha=$(sha256sum "$RULES_FILE" | cut -d' ' -f1)
  else
    _rules_sha=$(shasum -a 256 "$RULES_FILE" | cut -d' ' -f1)
  fi
  contract_lock_acquire "$(dirname "$CONTRACT")" 30 || exit 1
  _rs_tmp="$(contract_lock_tmp "$CONTRACT")" || { contract_lock_release; exit 1; }
  if ! jq --arg sha "$_rules_sha" '.governance.rules_sha256 = $sha' "$CONTRACT" > "$_rs_tmp" 2>/dev/null \
     || ! jq -e . "$_rs_tmp" >/dev/null 2>&1 || ! mv "$_rs_tmp" "$CONTRACT"; then
    rm -f "$_rs_tmp" 2>/dev/null || true
    contract_lock_release
    exit 1
  fi
  contract_lock_release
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
# Continuation entry: built here so the contract rewrite stays a single
# jq update under the shared lock (no nested lock acquisition).
cont='{}'
if [[ "$FROM" == "COMPLETE" && "$TO" == "INIT" ]]; then
  cont=$(jq -cn \
    --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    --arg task "$(jq -r '.session.task_id // ""' "$CONTRACT")" \
    --argjson rev "$NEW_REV" \
    --arg ev "$EVIDENCE" \
    --arg agent "$AGENT" \
    --arg dir ".session/$(jq -r '.session_bootstrap.ses_id // "unknown"' "$CONTRACT")/tasks/$(jq -r '((.session.continuations // []) | length)' "$CONTRACT")" \
    '{at:$ts,task_id:$task,revision:$rev,evidence:$ev,agent:$agent,archive_dir:$dir}')
fi
contract_lock_acquire "$(dirname "$CONTRACT")" 30 || exit 1
_new="$(contract_lock_tmp "$CONTRACT")" || { contract_lock_release; exit 1; }
_write_fail() { rm -f "$_new" 2>/dev/null || true; contract_lock_release; exit 1; }
jq --arg to "$TO" --arg from "$FROM" --arg stamp "$stamp" --arg ts "$stamp" --argjson rev "$NEW_REV" --argjson cont "$cont" '
  .state = $to
  | .revision = $rev
  | if $to == "BLOCKED" then
      .retry.blocked_at = $stamp
      | .retry.escalation_trace += [{
          phase: (.retry.current_phase // ""), blocked_at: $stamp,
          reason: "blocked via transition.sh", issues: (.retry.issues // []),
          attempt: (.retry.attempt // 0)
        }]
    elif $from == "BLOCKED" then .retry.blocked_at = null | .governance.user_override = false
    elif $from == "COMPLETE" and $to == "INIT" then
      .session.task_id = ""
      | .session.task_class = ""
      | .requirements = {goal:"", acceptance_criteria:[], constraints:[]}
      | .decisions = {approved_architecture:null, coding_standard:[], rejected_approaches:[], adr_log:[], ddd_performed:false, confidence_scores:[]}
      | .metrics = {cost_tokens:0, elapsed_ms:0, agents_used:[], phases_completed:[], phase_durations:{}}
      | .validation = {block_on:{max_test_failures:3, max_score_drop:30, max_compile_errors:1}, phase_gates:{}, rule_overrides:{}, build_verified:false}
      | .outputs = {plan:null, architecture:null, code_changes:[], test_results:null, agent_reports:[], score_summary:null, debt_ledger:[]}
      | .score = {rules:{pass:0,fail:0,deduction:0,subtotal:0},judge:{score:0,rationale:"",missing_items:[]},combined:0,verdict:"INIT"}
      | .retry.attempt = 0
      | .retry.max_attempts = 3
      | .retry.score_threshold = 75
      | .retry.escalation_threshold = 50
      | .retry.current_phase = ""
      | .retry.blocked_at = null
      | .retry.issues = []
      | .retry.phase_issues = []
      | .retry.escalation_trace = []
      | .lessons_learned = []
      | .governance.active_agent = ""
      | .governance.memory_bootstrap = {at:"",context:"",handoff:""}
      | .governance.user_override = false
      | .governance.judge_coverage = {entries:0,judge_backed:0,human_override:0,coverage_pct:0}
      | .governance.delegations_used = 0
      | .session.continuations = ((.session.continuations // []) + [$cont])
    else . end
' "$CONTRACT" > "$_new" || _write_fail
mv "$_new" "$CONTRACT" || _write_fail
if [[ -f "$(dirname "$CONTRACT")/state.md" ]] && command -v python3 >/dev/null 2>&1; then
  python3 - "$CONTRACT" "$(dirname "$CONTRACT")/state.md" "$TO" "$FROM" <<'PY' >/dev/null 2>&1 || true
import re
import sys
import hashlib
import json
from datetime import datetime, timezone

contract, state_file, to_state, from_state = sys.argv[1:]
with open(state_file, "r", encoding="utf-8") as handle:
    text = handle.read()
text = re.sub(
    r"(?m)^State:\s*\*\*[^*]+\*\*[^\n]*$",
    "State: **{}** - transitioned from **{}**".format(to_state, from_state),
    text,
)
with open(contract, "rb") as handle:
    contract_hash = hashlib.sha256(handle.read()).hexdigest()[:12]
with open(contract, "r", encoding="utf-8") as handle:
    contract_data = json.load(handle)
session_id = contract_data.get("session", {}).get("session_id") or contract_data.get("session_bootstrap", {}).get("ses_id") or "session"
score = contract_data.get("score", {}).get("combined", "-")
timestamp = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
row = "| {} | {} | {} | {} | {} | Transition {} -> {} |\n".format(
    timestamp, session_id, to_state, score, contract_hash, from_state, to_state
)
text = text.rstrip() + "\n" + row
with open(state_file, "w", encoding="utf-8") as handle:
    handle.write(text)
PY
fi
# Mirror (R5 source 5): refresh the protected copy beside the envelope under
# the same lock so bounded auto-repair can reseed even when the primary file
# is torn. Best effort: a failed mirror write warns but never fails the
# transition itself.
_mirror="$(dirname "$CONTRACT")/contract.mirror.json"
_mt=""
if _mt="$(contract_lock_tmp "$_mirror" 2>/dev/null)"; then
  if jq '.' "$CONTRACT" > "$_mt" 2>/dev/null && mv "$_mt" "$_mirror" 2>/dev/null; then :
  else
    rm -f "$_mt" 2>/dev/null || true
    echo "transition: mirror write failed (best effort)" >&2
  fi
fi
unset _mirror _mt
contract_lock_release
# Journal commit (best effort): written only after the contract write landed.
commit=$(journal_line commit) && journal_append "$commit" || true
bash "$SCRIPT_DIR/workflow-controller.sh" post_transition --from "$FROM" --to "$TO" || exit 1
# Knowledge reseed (R6 source 6): point the caller at the lean-ctx write that
# mirrors the fresh envelope into knowledge, so bounded auto-repair can recall
# it when every file source is gone. Advisory only.
_sid=$(jq -r '.session_bootstrap.ses_id // empty' "$CONTRACT" 2>/dev/null) || _sid=""
[ -n "$_sid" ] && echo 'persist: lean-ctx ctx_knowledge remember key=workflow-envelope:'"$_sid value=\"\$(cat \"$CONTRACT\")\"" >&2
unset _sid
echo "state: $FROM -> $TO"
