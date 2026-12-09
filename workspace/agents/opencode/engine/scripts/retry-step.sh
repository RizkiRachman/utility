#!/usr/bin/env bash
# =============================================================================
# retry-step.sh — Bounded one-state rollback for a failed scored phase
#
# Rolls a *_SCORED envelope back exactly one state through transition.sh (the
# only sanctioned state writer):
#     PLAN_SCORED → PLAN          EXECUTE_SCORED → EXECUTE
#     REVIEW_SCORED → REVIEW
#
# What it does per invocation:
#   1. Reads state/retry bookkeeping from the contract.
#   2. Computes the attempt hash (state + score + reason) and delegates the
#      strategy decision to failure-loop.sh. The hash must CHANGE between
#      attempts — an identical hash refuses the rollback (CHANGE_APPROACH).
#   3. RETRY_WITH_GUIDANCE: appends the issue to retry.phase_issues,
#      increments retry.attempt, refreshes contract.mirror.json under the
#      shared lock, writes an issue-evidence file, then rolls the state back
#      via transition.sh with a deterministic idempotency key.
#   4. BLOCKED: when the failure loop reports the budget spent (BLOCKED
#      strategy), records the issue and transitions to BLOCKED via
#      transition.sh (which stamps blocked_at + escalation_trace).
#   5. Re-runs envelope validation as a post-condition. Scoring itself is NOT
#      re-run here — the rolled-back phase re-executes and is re-scored by
#      the normal flow with the NEW attempt hash, never a stale one.
#
# Exit codes:
#   0 = rollback applied (directive JSON on stdout)
#   1 = environment/validation error after a state change
#   2 = changed approach required (identical attempt hash; no write)
#   3 = escalation required (no write)
#   4 = retries exhausted; envelope transitioned to BLOCKED
#   5 = usage error / nothing to retry
# =============================================================================
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/lib/contract-lock.sh"

usage() {
    cat <<EOF
Usage: $(basename "$0") --reason TEXT [--contract PATH] [--agent NAME]
                       [--type CLASS] [--rules PATH] [--validate-only]

Options:
  --reason TEXT   What failed in the current phase (required)
  --contract PATH Contract JSON file (default: \$CONTRACT_FILE, else
                  \$WORKFLOW_SESSION_DIR/contract.json, else session/contract.json)
  --agent NAME    Agent identity recorded on the transition (default: orchestrator)
  --type CLASS    failure-loop class: compile|convention|malformed|model-drift|
                  security|test|review|gate|timeout|flaky (default: review)
  --rules PATH    rules.json for the post-rollback validation run
  --validate-only Check rollback-ability and print the decision without writing
  --help          Show this message

Exit codes: 0 rollback | 1 post-error | 2 identical-hash | 3 escalate
            4 blocked | 5 usage
EOF
    exit 5
}

CONTRACT="${CONTRACT_FILE:-session/contract.json}"
if [[ -n "${WORKFLOW_SESSION_DIR:-}" && "${CONTRACT_FILE:-unset}" == "unset" ]]; then
    CONTRACT="$WORKFLOW_SESSION_DIR/contract.json"
fi
AGENT="orchestrator"
REASON=""
TYPE="review"
RULES_FILE="$SCRIPT_DIR/../rules/rules.json"
VALIDATE_ONLY=false

while [[ $# -gt 0 ]]; do
    case "$1" in
        --reason) REASON="$2"; shift 2 ;;
        --contract) CONTRACT="$2"; shift 2 ;;
        --agent) AGENT="$2"; shift 2 ;;
        --type) TYPE="$2"; shift 2 ;;
        --rules) RULES_FILE="$2"; shift 2 ;;
        --validate-only) VALIDATE_ONLY=true; shift ;;
        --help|-h) usage ;;
        *) echo "retry-step.sh: unknown arg $1" >&2; usage ;;
    esac
done
[[ -n "$REASON" ]] || usage
[[ -f "$CONTRACT" ]] || { echo "retry-step.sh: contract not found: $CONTRACT" >&2; exit 5; }
command -v jq >/dev/null 2>&1 || { echo "retry-step.sh: jq is required" >&2; exit 5; }
[[ -f "$SCRIPT_DIR/failure-loop.sh" && -f "$SCRIPT_DIR/transition.sh" ]] || {
    echo "retry-step.sh: failure-loop.sh/transition.sh missing beside this script" >&2; exit 5;
}

STATE=$(jq -r '.state // "INIT"' "$CONTRACT")
ATTEMPT=$(jq -r '.retry.attempt // 0' "$CONTRACT")
MAX=$(jq -r '.retry.max_attempts // 3' "$CONTRACT")
TASK=$(jq -r '.session.task_id // ""' "$CONTRACT")
COMBINED=$(jq -r '.score.combined // 0' "$CONTRACT")
VERDICT=$(jq -r '.score.verdict // "INIT"' "$CONTRACT")
[[ "$ATTEMPT" =~ ^[0-9]+$ ]] || { echo "retry-step.sh: retry.attempt is not numeric" >&2; exit 5; }
[[ "$MAX" =~ ^[1-9][0-9]{0,14}$ ]] || { echo "retry-step.sh: retry.max_attempts is not a positive integer" >&2; exit 5; }

# Rollback map: exactly one state back, *_SCORED states only.
case "$STATE" in
    PLAN_SCORED)    PREV="PLAN";    PHASE="PLAN" ;;
    EXECUTE_SCORED) PREV="EXECUTE"; PHASE="EXECUTE" ;;
    REVIEW_SCORED)  PREV="REVIEW";  PHASE="REVIEW" ;;
    *) echo "{\"action\":\"error\",\"reason\":\"state $STATE has no one-state rollback (only *_SCORED states are retryable)\"}"; exit 5 ;;
esac
NEW_ATTEMPT=$((ATTEMPT + 1))

# Attempt hash: state + score + reason. Must differ between attempts.
HASH=$(printf '%s|%s|%s|%s' "$STATE" "$COMBINED" "$VERDICT" "$REASON" | sha256sum | cut -d' ' -f1)
# phase_issues is schema-constrained to an array of strings; this tool encodes
# its entries as "<phase>@<attempt>@<hash>|<reason>" so the hash stays
# machine-extractable while the reason stays human-readable and recurring
# retry detection (content check #10) still sees meaningful text.
LAST_HASH=$(jq -r --arg phase "$PHASE" '
    [(.retry.phase_issues // [])[] | select(type == "string" and startswith($phase + "@"))] | last // ""
    | if . == "" then "" else (split("@")[2] | split("|")[0]) end' "$CONTRACT" 2>/dev/null) || LAST_HASH=""

directive() {
    jq -cn --arg action "$1" --arg from "$STATE" --arg to "${2:-}" \
        --argjson attempt "$ATTEMPT" --argjson max "$MAX" \
        --arg hash "$HASH" --arg phase "$PHASE" --arg reason "$REASON" \
        '{action:$action, from:$from, to:$to, attempt:$attempt, max:$max,
          hash:$hash, phase:$phase, reason:$reason}'
}

# --- Strategy: delegate to failure-loop.sh -----------------------------------
blocked_path=false
if [[ "$ATTEMPT" -ge "$MAX" ]]; then
    # Budget already spent: BLOCKED without spending a strategy round.
    blocked_path=true
else
    set +e
    FL_ARGS=(--type "$TYPE" --attempt "$NEW_ATTEMPT" --max "$MAX" --hash "$HASH" --phase "$PHASE")
    if [[ -n "$LAST_HASH" ]]; then FL_ARGS+=(--last-hash "$LAST_HASH"); fi
    if [[ -n "$TASK" ]]; then FL_ARGS+=(--task "$TASK"); fi
    FL_OUT=$(bash "$SCRIPT_DIR/failure-loop.sh" "${FL_ARGS[@]}" 2>/dev/null)
    FL_RC=$?
    set -e
    FL_STRATEGY=$(printf '%s' "$FL_OUT" | jq -r '.strategy // ""' 2>/dev/null || echo "")
    case "$FL_RC" in
        0) : ;;                       # RETRY_WITH_GUIDANCE
        2)
            directive changed_approach ""
            exit 2
            ;;
        3|4)
            if [[ "$FL_STRATEGY" == "BLOCKED" ]]; then
                blocked_path=true     # budget spent → record issue, transition BLOCKED
            else
                echo "retry-step.sh: failure-loop escalated: $FL_OUT" >&2
                directive escalate ""
                exit 3
            fi
            ;;
        *)
            echo "retry-step.sh: failure-loop error (rc=$FL_RC)" >&2
            exit 5
            ;;
    esac
fi
if $VALIDATE_ONLY; then
    if $blocked_path; then directive blocked ""; exit 4; fi
    directive retry_with_guidance "$PREV"
    exit 0
fi

# --- Record the issue + bump retry bookkeeping (atomic under shared lock) ----
SESSION_DIR="$(dirname "$CONTRACT")"
MIRROR="$SESSION_DIR/contract.mirror.json"
ISSUE_FILE="$SESSION_DIR/retry-issue-$(date -u +%Y%m%dT%H%M%SZ)-$NEW_ATTEMPT.json"
jq -cn --arg phase "$PHASE" --arg reason "$REASON" --arg hash "$HASH" \
    --argjson attempt "$NEW_ATTEMPT" \
    '{phase:$phase, reason:$reason, hash:$hash, attempt:$attempt, at:(now | todate)}' \
    > "$ISSUE_FILE"

BLOCK_ATTEMPT="$NEW_ATTEMPT"
if $blocked_path; then BLOCK_ATTEMPT="$MAX"; fi

contract_lock_acquire "$SESSION_DIR" 30 || exit 1
tmp="$(contract_lock_tmp "$CONTRACT")" || { contract_lock_release; exit 1; }
if ! jq --arg phase "$PHASE" --arg entry "$PHASE@$NEW_ATTEMPT@$HASH|$REASON" \
        --argjson attempt "$BLOCK_ATTEMPT" \
        '.retry.attempt = $attempt
         | .retry.current_phase = $phase
         | .retry.phase_issues = ((.retry.phase_issues // []) + [$entry])' \
        "$CONTRACT" > "$tmp" 2>/dev/null \
   || ! jq -e . "$tmp" >/dev/null 2>&1 \
   || ! mv "$tmp" "$CONTRACT"; then
    rm -f "$tmp" 2>/dev/null || true
    contract_lock_release
    echo "retry-step.sh: failed to record retry bookkeeping" >&2
    exit 1
fi
# Mirror is a protected artifact: refresh it under the same lock (best effort).
if [[ -f "$MIRROR" ]]; then
    mt="$(contract_lock_tmp "$MIRROR" 2>/dev/null)" || mt=""
    if [[ -n "$mt" ]] && jq '.' "$CONTRACT" > "$mt" 2>/dev/null && mv "$mt" "$MIRROR" 2>/dev/null; then :
    else
        if [[ -n "$mt" ]]; then rm -f "$mt" 2>/dev/null || true; fi
        echo "retry-step.sh: mirror refresh failed (best effort)" >&2
    fi
fi
contract_lock_release

# --- Sanctioned state change -------------------------------------------------
if $blocked_path; then
    TARGET_STATE="BLOCKED"
else
    TARGET_STATE="$PREV"
fi
IDEM_KEY="retry-${TARGET_STATE,,}-${STATE}-${BLOCK_ATTEMPT}-${HASH:0:12}"
CONTRACT_FILE="$CONTRACT" bash "$SCRIPT_DIR/transition.sh" --to "$TARGET_STATE" \
    --agent "$AGENT" --evidence "file:$ISSUE_FILE" --idempotency-key "$IDEM_KEY" || exit 1

# --- Post-condition: envelope must still validate ----------------------------
VC_RC=0
bash "$SCRIPT_DIR/validate-contract.sh" --file "$CONTRACT" --rules "$RULES_FILE" --score >/dev/null 2>&1 || VC_RC=$?
if [[ "$VC_RC" == "2" ]]; then
    echo "retry-step.sh: envelope fails validation after $TARGET_STATE transition (BLOCKED-class)" >&2
    exit 1
fi

if $blocked_path; then
    directive blocked "$TARGET_STATE"
    exit 4
fi
directive retry_with_guidance "$TARGET_STATE"
exit 0
