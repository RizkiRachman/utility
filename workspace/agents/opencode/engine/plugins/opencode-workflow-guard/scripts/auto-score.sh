#!/usr/bin/env bash
# shellcheck disable=SC2086
#
# auto-score.sh — Automated 3-Tier Scoring Pipeline
#
# Replicates the scoring logic from the orchestration contract:
#   Tier 1 — Rule-based checks (bash + jq, NO LLM calls)
#   Tier 2 — LLM-as-Judge (pass-through prompt, simulated in bash)
#   Tier 3 — Combined verdict with PASS / RETRY / BLOCKED
#
# Usage:
#   scripts/auto-score.sh --file contract.json --rules rules.json         # Full scoring
#   scripts/auto-score.sh --file contract.json --rules rules.json --dry-run   # Preview
#   scripts/auto-score.sh --file contract.json --rules rules.json --tier 1    # Rules only
#   scripts/auto-score.sh --file contract.json --rules rules.json --score-only # Just score number
#   scripts/auto-score.sh --help
#
# Exit codes:
#   0 = PASS (score ≥ configured pass threshold; default 70)
#   1 = RETRY (score ≥ configured retry_min; default 50)
#   2 = BLOCKED (score below retry_min or critical error)
# =============================================================================

set -euo pipefail

# ── Config ──────────────────────────────────────────────────────────────────
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/../lib/plugin-root.sh"
export _WF_SHIM_ENGINE_ROOT="$(wf_detect_engine_root)"
source "${SCRIPT_DIR}/../lib/paths.sh"  # N1: session state lives with the project
source "${SCRIPT_DIR}/../lib/resolve-session.sh"  # I2: canonical pointer resolution
source "${SCRIPT_DIR}/../lib/contract-lock.sh"  # shared flock with transition writer
source "${SCRIPT_DIR}/../api.sh"
PROJECT_DIR="$(resolve_project_root "${_WF_SHIM_ENGINE_ROOT}")"
# R3-17: repo root for commit provenance (two levels up from the project root;
# falls back to PROJECT_DIR when that path is not a git work tree).
REPO_ROOT="$(cd "${PROJECT_DIR}/../.." 2>/dev/null && pwd || printf '%s\n' "$PROJECT_DIR")"
if ! git -C "$REPO_ROOT" rev-parse --git-dir >/dev/null 2>&1; then
    REPO_ROOT="$PROJECT_DIR"
fi
CONTRACT_FILE=""
RULES_FILE=""
DRY_RUN=false
SCORE_PHASE=""
TIER_FILTER="all"  # all, 1, 2
SCORE_ONLY=false
JUDGE_FILE=""
PERSIST_SCORE=false
VERBOSE=false
PASS_COUNT=0
FAIL_COUNT=0
DEDUCTION=0
MAX_SCORE=100
RULE_DEDUCTION_MAP=""
PASS_THRESHOLD=70
RETRY_MIN=50
TIER1_FLOOR=70

# Default schema path
SCHEMA_FILE="$(wf_contract_schema)"

# Color output
if [[ -t 1 ]]; then
    RED='\033[0;31m'
    GREEN='\033[0;32m'
    YELLOW='\033[1;33m'
    CYAN='\033[0;36m'
    NC='\033[0m'
else
    RED=''; GREEN=''; YELLOW=''; CYAN=''; NC=''
fi

# ── Help ────────────────────────────────────────────────────────────────────
usage() {
    cat <<'USAGE'
auto-score.sh — Automated 3-Tier Scoring Pipeline

SYNOPSIS
    scripts/auto-score.sh --file PATH [OPTIONS]

REQUIRED
    --file PATH       Contract JSON file to score

OPTIONS
    --rules PATH      Path to rules.json (default: the plugin rules accessor, wf_rules_file)
    --tier N          Run tier 1 scoring, or export the tier 2 judge prompt.
                      Tier 2 exports prompt JSON only; it does not score or
                      write a ledger row. Use default/all tiers with
                      --judge-file to score an external judge result.
                      (default: all — both tiers)
    --score-only      Output only the combined score number (for CI/scripts)
    --phase NAME      Optional phase label recorded in the scores.jsonl ledger
    --judge-file PATH External LLM judge result JSON; PATH may be -
                      (read the artifact from stdin) or inline:<json> so a
                      host file write is never required
                      ({score, rationale, missing_items, model}); supplies a
                      real Tier 2 score instead of the bash fallback. Score
                      is required; optional fields must match their types.
    --persist-score   Atomically write the computed score.* block into the
                      contract under the same lock as the ledger append.
                      Requires --phase. Prevents score.combined=0 at a
                      post-score state from making the envelope schema-invalid.
    --dry-run         Show each check without scoring or modifying anything
    --verbose         Detailed output per check
    --help            Show this help message and exit

BEHAVIOR
    Tier 1 — Rule-Based (bash + jq, no LLM):
      1. Schema valid (-15)    : Validate required top-level fields exist
      2. Permissions (-40)     : Check read-only fields haven't been written
      3. Blast radius (-40)    : Grep for forbidden patterns in outputs
      4. Writing order (-15)   : Check plan mentions port→service→mapper→adapter
      5. Required fields (-15) : Check outputs.plan and session.session_id present
      Floors at 0 (never negative). Skips Tier 2 below the configured pass threshold.

    Tier 2 — LLM-as-Judge (pass-through):
      Reads requirements.goal, acceptance_criteria, and constraints from the contract.
      Prints a judge-ready JSON prompt to stdout (for orchestrator to forward).
      With --judge-file, consumes the returned artifact as the Tier 2 score.
      Without a judge artifact, returns conservative fallback (Tier 1 subtotal)
      and the run is marked tier1_only.

    Tier 3 — Combined Verdict:
      combined ≥ scoring.thresholds.pass (default 70) → PASS
      scoring.thresholds.retry_min (default 50) ≤ combined < pass → RETRY
      combined < retry_min → BLOCKED

OUTPUT (default):
    {
      "score": {
        "rules": { "pass": 4, "fail": 1, "deduction": 15, "subtotal": 85 },
        "judge": { "score": 80, "rationale": "...", "missing_items": [], "model": "..." },
        "combined": 82,
        "verdict": "PASS",
        "tier1_only": false
      }
    }

EXIT CODES
    0   PASS
    1   RETRY
    2   BLOCKED or error

EXAMPLES
    scripts/auto-score.sh --file session/contract.json --rules "$(wf_rules_file)"
    scripts/auto-score.sh --file session/contract.json --score-only
    scripts/auto-score.sh --file contract.json --tier 1
    scripts/auto-score.sh --file contract.json --dry-run

USAGE
}

require_option_value() {
    local option="$1"
    if (( $# < 2 )) || [[ -z "$2" ]]; then
        echo "ERROR: $option requires a non-empty value" >&2
        exit 2
    fi
}

# ── Logging ─────────────────────────────────────────────────────────────────
log_pass()   { >&2 echo -e "  ${GREEN}[PASS]${NC} $1"; }
log_fail()   { >&2 echo -e "  ${RED}[FAIL]${NC} $1"; }
log_info()   { >&2 echo -e "  ${YELLOW}[INFO]${NC} $1"; }
log_verbose(){ [[ "$VERBOSE" == true ]] && >&2 echo -e "    ${CYAN}→${NC} $1"; }
log_dry()    { >&2 echo -e "  ${YELLOW}[DRY-RUN]${NC} $1"; }

# ── jq availability ─────────────────────────────────────────────────────────
ensure_jq() {
    if ! command -v jq &>/dev/null; then
        echo "ERROR: jq is required but not installed. Install jq (brew install jq / apt install jq)." >&2
        exit 2
    fi
}

# ── Safe jq get (returns empty string on missing/null) ──────────────────────
jq_get() {
    local field="$1"
    local file="$2"
    jq -r "${field} // \"\"" "$file" 2>/dev/null || echo ""
}

# ── Tier 1 Check 1: Schema valid (-15) ─────────────────────────────────────
# Check required top-level fields exist via jq
check_schema_valid() {
    local file="$1"
    local missing=()

    # Required top-level keys per spec: contract_version, state, session, session.task_id, session.session_id
    if [[ "$(jq 'has("contract_version")' "$file" 2>/dev/null)" != "true" ]]; then
        missing+=("contract_version")
    fi
    if [[ "$(jq 'has("state")' "$file" 2>/dev/null)" != "true" ]]; then
        missing+=("state")
    fi
    if [[ "$(jq 'has("session")' "$file" 2>/dev/null)" != "true" ]]; then
        missing+=("session")
    fi
    if [[ "$(jq '.session | has("task_id")' "$file" 2>/dev/null)" != "true" ]]; then
        missing+=("session.task_id")
    fi
    if [[ "$(jq '.session | has("session_id")' "$file" 2>/dev/null)" != "true" ]]; then
        missing+=("session.session_id")
    fi

    if [[ ${#missing[@]} -eq 0 ]]; then
        log_pass "Schema valid — all 5 required fields present"
        return 0
    else
        log_fail "Schema invalid — missing fields: ${missing[*]}"
        return 1
    fi
}

# ── Tier 1 Check 2: Permissions violated (-40) ──────────────────────────────
# A denied policy action alone does not establish that a protected mutation
# occurred. The score consumes the explicit contract violation signal only.
check_permissions_violated() {
    local file="$1"
    local rules_file="$2"
    local violations=""
    local ro_fields

    if [[ ! -f "$rules_file" ]]; then
        log_info "No rules.json provided — skipping permissions check"
        return 0
    fi

    # Extract read_only_fields from rules.json
    ro_fields=$(jq -r '.state_machine.read_only_fields // [] | .[]' "$rules_file" 2>/dev/null || echo "")
    if [[ -z "$ro_fields" ]]; then
        # Try the governance.permissions.read_only_fields path
        ro_fields=$(jq -r '.scoring.tier1 // {} | keys[]' "$rules_file" 2>/dev/null || echo "")
        # Fallback: use the contract-level governance.permissions.read_only_fields
        ro_fields=""
    fi

    # Also extract from rules.scoring or from the contract's own governance.permissions
    local contract_ro
    contract_ro=$(jq -r '.governance.permissions.read_only_fields // [] | .[]' "$file" 2>/dev/null || echo "")

    # A denied action is evidence that the gate worked, not that a mutation
    # occurred. Only the explicit breach flag is accepted as violation evidence.
    if [[ "$(jq -r '.governance.permissions_violated // false' "$file" 2>/dev/null)" == "true" ]]; then
        violations+="governance.permissions_violated "
        log_verbose "Contract explicitly records a permissions violation"
    fi

    # Check the governance section — per spec: "if governance section exists
    # and respects the read_only_fields list"
    for field in $contract_ro; do
        # These fields should not be modified by the agent. Check for anomalies.
        # For simple check: verify governance exists and these fields are in read_only_fields
        local exists_in_rules
        exists_in_rules=$(jq -r --arg f "$field" '.state_machine.read_only_fields // [] | index($f) // false' "$rules_file" 2>/dev/null || echo "false")
        if [[ "$exists_in_rules" == "false" ]]; then
            # Not a violation, but note the discrepancy
            log_verbose "Field '$field' in contract read_only_fields but not in rules.json"
        fi
    done

    # Check for actual violations: look for fields that are in read_only_fields
    # but have been written to (e.g., score, retry, metrics, audit_log, governance)
    # We check if they contain non-null/non-empty values
    local suspect_fields=("score" "retry" "metrics" "audit_log" "governance")
    for sf in "${suspect_fields[@]}"; do
        local exists
        exists=$(jq "has(\"$sf\") and .\"$sf\" != null" "$file" 2>/dev/null || echo "false")
        # Having these fields is NOT a violation — they always exist in the contract.
        # A violation would be if they're IN the read_only list AND the agent
        # has overridden governance.permissions or modified the governance section itself.
        # Since we always have these fields, we check if governance.permissions is intact.
        if [[ "$sf" == "governance" ]]; then
            local perm_check
            perm_check=$(jq '.governance | has("permissions")' "$file" 2>/dev/null || echo "false")
            if [[ "$perm_check" != "true" ]]; then
                violations+="governance.permissions "
                log_verbose "Permissions section missing from governance"
            fi
        fi
    done

    if [[ -n "$violations" ]]; then
        log_fail "Permissions violated — read-only fields modified: $violations"
        return 1
    else
        log_pass "No permissions violations detected"
        return 0
    fi
}

# ── Tier 1 Check 3: Blast radius safe (-40) ─────────────────────────────────
# Grep for forbidden patterns in outputs.plan and outputs.architecture
check_blast_radius_safe() {
    local file="$1"
    local forbidden=("direct push to main" "force push" "skip validation" "FQN")
    local found=""
    local content

    # Extract plan and architecture as strings for analysis
    content=$(jq -r '
        (.outputs.plan // "") as $plan |
        (.outputs.architecture // "") as $arch |
        "\($plan)\n\($arch)"
    ' "$file" 2>/dev/null || echo "")

    if [[ -z "$content" || "$content" == $'\n' ]]; then
        # No content to check — pass with note
        log_verbose "No output content to scan for blast radius patterns"
        log_pass "Blast radius safe — no output content to check"
        return 0
    fi

    for pattern in "${forbidden[@]}"; do
        if echo "$content" | grep -qiF "$pattern" 2>/dev/null; then
            found+="\"$pattern\" "
        fi
    done

    if [[ -n "$found" ]]; then
        log_fail "Blast radius HIGH — forbidden patterns found: $found"
        return 1
    else
        log_pass "Blast radius safe — no forbidden patterns in outputs"
        return 0
    fi
}

# ── Tier 1 Check 4: Writing order correct (-15) ──────────────────────────────
# Check if outputs.plan mentions the expected writing order: port→service→mapper→adapter
check_writing_order() {
    local file="$1"
    local plan
    local terms=("port" "service" "mapper" "adapter")
    local missing=()

    plan=$(jq -r '.outputs.plan // ""' "$file" 2>/dev/null || echo "")
    if [[ -z "$plan" ]]; then
        log_info "No plan content to check writing order"
        log_pass "Writing order check skipped (no plan)"
        return 0
    fi

    for term in "${terms[@]}"; do
        if echo "$plan" | grep -qiF "$term" 2>/dev/null; then
            log_verbose "Writing order term found: '$term'"
        else
            missing+=("$term")
        fi
    done

    if [[ ${#missing[@]} -eq 0 ]]; then
        log_pass "Writing order correct — all terms found: port→service→mapper→adapter"
        return 0
    elif [[ ${#missing[@]} -lt 3 ]]; then
        log_info "Partial writing order — missing: ${missing[*]}"
        log_pass "Writing order partially present"
        return 0
    else
        log_fail "Writing order wrong — missing terms: ${missing[*]}"
        return 1
    fi
}

# ── Tier 1 Check 5: Required fields present (-15) ──────────────────────────
check_required_fields_present() {
    local file="$1"
    local missing=()

    # Check outputs.plan is non-null, non-empty
    local plan
    plan=$(jq -r '.outputs.plan // ""' "$file" 2>/dev/null || echo "")
    if [[ -z "$plan" || "$plan" == "null" ]]; then
        missing+=("outputs.plan")
    fi

    # Check session.session_id is present
    local sid
    sid=$(jq -r '.session.session_id // ""' "$file" 2>/dev/null || echo "")
    if [[ -z "$sid" ]]; then
        missing+=("session.session_id")
    fi

    if [[ ${#missing[@]} -eq 0 ]]; then
        log_pass "Required fields present — outputs.plan and session.session_id OK"
        return 0
    else
        log_fail "Required fields missing: ${missing[*]}"
        return 1
    fi
}

# ── Run single check (dry-run aware) ───────────────────────────────────────
run_check() {
    local check_name="$1"
    shift

    if [[ "$DRY_RUN" == true ]]; then
        log_dry "Would run: $check_name"
        # Still run it but don't count toward score
        "$@" && true || true
        return 0
    fi

    if "$@"; then
        PASS_COUNT=$((PASS_COUNT + 1))
        return 0
    else
        FAIL_COUNT=$((FAIL_COUNT + 1))
        return 1
    fi
}

# ── Tier 1: Run all rule checks ────────────────────────────────────────────
run_tier1() {
    local file="$1"
    local rules_file="$2"

    >&2 echo ""
    if [[ "$TIER_FILTER" == "all" || "$TIER_FILTER" == "1" ]]; then
        >&2 echo -e "${CYAN}── Tier 1: Rule-Based Checks ──${NC}"
    fi

    # Run each check explicitly with clear labeling
    # Check 1: Schema valid (-15)
    if run_check "Schema valid" check_schema_valid "$file"; then
        :
    else
        DEDUCTION=$((DEDUCTION + 15))
    fi

    # Check 2: Permissions violated (-40)
    if [[ -n "$rules_file" && "$rules_file" != "not_found" ]]; then
        if run_check "Permissions violated" check_permissions_violated "$file" "$rules_file"; then
            :
        else
            DEDUCTION=$((DEDUCTION + 40))
        fi
    else
        >&2 log_info "No rules.json — skipping permissions check"
        run_check "Permissions violated (skipped)" true
    fi

    # Check 3: Blast radius safe (-40)
    if run_check "Blast radius safe" check_blast_radius_safe "$file"; then
        :
    else
        DEDUCTION=$((DEDUCTION + 40))
    fi

    # Check 4: Writing order correct (-15)
    if run_check "Writing order correct" check_writing_order "$file"; then
        :
    else
        DEDUCTION=$((DEDUCTION + 15))
    fi

    # Check 5: Required fields present (-15)
    if run_check "Required fields present" check_required_fields_present "$file"; then
        :
    else
        DEDUCTION=$((DEDUCTION + 15))
    fi

    # Calculate subtotal (floor at 0)
    local subtotal=$((MAX_SCORE - DEDUCTION))
    [[ $subtotal -lt 0 ]] && subtotal=0

    >&2 echo ""
    if [[ "$TIER_FILTER" == "all" || "$TIER_FILTER" == "1" ]]; then
        >&2 echo -e "${CYAN}── Tier 1 Results: ${PASS_COUNT} pass, ${FAIL_COUNT} fail, ${DEDUCTION} deducted, subtotal=${subtotal} ──${NC}"
    fi

    # Only subtotal to stdout for capture by caller
    echo "${PASS_COUNT}:${FAIL_COUNT}:${DEDUCTION}:${subtotal}"
}

# ── Tier 2: Generate judge prompt JSON (stdout-only for --tier 2) ─────────
tier2_generate_prompt() {
    local file="$1"
    local rules_file="$2"

    local goal accept_criteria constraints judge_prompt

    goal=$(jq -c '.requirements.goal // ""' "$file" 2>/dev/null || echo '""')
    accept_criteria=$(jq -c '.requirements.acceptance_criteria // []' "$file" 2>/dev/null || echo '[]')
    constraints=$(jq -c '.requirements.constraints // []' "$file" 2>/dev/null || echo '[]')
    judge_prompt=$(jq -r '.scoring.tier2.judge_prompt // "You are an impartial judge evaluating an AI agent'\''s output. Score 0-100 based on: (1) Requirements fulfillment 0-40, (2) Governance compliance 0-30, (3) Completeness 0-20, (4) Edge cases and risks 0-10. Return JSON: { score: N, rationale: \"...\", missing_items: [...] }"' "$rules_file" 2>/dev/null || echo "")

    jq -n \
        --arg judge_prompt "$judge_prompt" \
        --argjson goal "$goal" \
        --argjson acceptance_criteria "$accept_criteria" \
        --argjson constraints "$constraints" \
        '{
            judge_prompt: $judge_prompt,
            contract: {
                requirements: {
                    goal: $goal,
                    acceptance_criteria: $acceptance_criteria,
                    constraints: $constraints
                }
            },
            output: {
                score: 0,
                rationale: "",
                missing_items: []
            }
        }'
}

# ── Tier 2: LLM-as-Judge (returns a structured JSON result on stdout) ─────
run_tier2_judge() {
    local file="$1"
    local rules_file="$2"

    local judge_score=0
    local judge_rationale="LLM judge unavailable in bash context — Tier 2 requires LLM invocation"
    local judge_missing="[]"
    local judge_model=""
    local judge_available=false

    # R3-05: external judge artifact — real Tier 2 score when supplied
    if [[ -n "$JUDGE_FILE" ]]; then
        # Input shape is validated before scoring; downstream uses integer scores.
        jq -c '{
            score: (.score | round),
            rationale: (.rationale // "external judge artifact"),
            missing_items: (.missing_items // []),
            model: (.model // ""),
            available: true
        }' "$JUDGE_FILE"
        return
    fi

    if command -v lean-ctx &>/dev/null; then
        # Try lean-ctx ctx_shell for scoring (will likely fail in bash context)
        # Build scoring request
        local goal accept_criteria
        goal=$(jq -r '.requirements.goal // "N/A"' "$file" 2>/dev/null || echo "N/A")
        accept_criteria=$(jq -r '.requirements.acceptance_criteria // [] | join("; ")' "$file" 2>/dev/null || echo "")

        # Attempt lean-ctx judge call
        local judge_raw
        judge_raw=$(lean-ctx ctx_shell "echo 'lean-ctx judge: cannot call LLM from shell context'" 2>/dev/null || true)

        # Conservative fallback: lean-ctx can't call an LLM from shell context
        judge_score=0
        judge_rationale="LLM judge unavailable in bash context — Tier 2 requires LLM invocation via orchestrator"
        judge_missing="[]"

        if [[ "$DRY_RUN" == true ]]; then
            # In dry-run, signal that this would be a real LLM call
            judge_rationale="DRY-RUN: Would invoke LLM judge via orchestrator"
        fi
    else
        judge_rationale="LLM judge unavailable (lean-ctx not found) — fell back to Tier 1 subtotal"
    fi

    jq -cn \
        --argjson score "$judge_score" \
        --arg rationale "$judge_rationale" \
        --argjson missing_items "$judge_missing" \
        --arg model "$judge_model" \
        --argjson available "$judge_available" \
        '{score:$score, rationale:$rationale, missing_items:$missing_items, model:$model, available:$available}'
}

# ── Tier 2: Display wrapper (display → stderr, result → stdout) ───────────
run_tier2() {
    local file="$1"
    local rules_file="$2"
    local subtotal="$3"

    if [[ "$TIER_FILTER" == "2" ]]; then
        >&2 echo ""
        >&2 echo -e "${CYAN}── Tier 2: Judge Prompt (pass-through) ──${NC}"
        >&2 echo ""
        tier2_generate_prompt "$file" "$rules_file"
        >&2 echo ""
        >&2 echo -e "${YELLOW}[INFO]${NC} This JSON should be forwarded to an LLM for scoring."
        >&2 echo -e "${YELLOW}[INFO]${NC} Tier 2 not available in bash context — returning conservative fallback."
        >&2 echo "$subtotal"
        return
    fi

    # Full scoring mode
    >&2 echo ""
    >&2 echo -e "${CYAN}── Tier 2: LLM-as-Judge ──${NC}"

    if [[ "$DRY_RUN" == true ]]; then
        >&2 log_dry "Would invoke LLM judge via orchestrator with this prompt:"
        >&2 tier2_generate_prompt "$file" "$rules_file" | head -5
        >&2 log_info "Judge score would be determined by LLM response"
    fi

    local result judge_score judge_rationale judge_missing judge_model judge_available
    result=$(run_tier2_judge "$file" "$rules_file")
    judge_score=$(jq -r '.score' <<< "$result")
    judge_rationale=$(jq -r '.rationale' <<< "$result")
    judge_missing=$(jq -c '.missing_items' <<< "$result")
    judge_model=$(jq -r '.model' <<< "$result")
    judge_available=$(jq -r '.available' <<< "$result")

    # Fallback only when the judge was not actually available.
    if [[ "$judge_available" == false ]]; then
        judge_score="$subtotal"
        judge_rationale="LLM judge unavailable — fell back to Tier 1 subtotal (${subtotal})"
        judge_missing="[]"
        judge_model=""
    fi

    >&2 echo ""
    >&2 echo -e "${CYAN}── Tier 2 Result: score=${judge_score} ──${NC}"

    # Only the result line goes to stdout for capture by caller
    jq -cn \
        --argjson score "$judge_score" \
        --arg rationale "$judge_rationale" \
        --argjson missing_items "$judge_missing" \
        --arg model "$judge_model" \
        --argjson available "$judge_available" \
        '{score:$score, rationale:$rationale, missing_items:$missing_items, model:$model, available:$available}'
}

# ── Tier 3: Combined Verdict ───────────────────────────────────────────────
compute_verdict() {
    local combined="$1"

    if [[ $combined -ge "$PASS_THRESHOLD" ]]; then
        echo "PASS"
    elif [[ $combined -ge "$RETRY_MIN" ]]; then
        echo "RETRY"
    else
        echo "BLOCKED"
    fi
}

load_score_thresholds() {
    local pass retry
    [[ -n "$RULES_FILE" && -f "$RULES_FILE" ]] || return 0
    pass=$(jq -r '.scoring.thresholds.pass // 70' "$RULES_FILE" 2>/dev/null) || {
        echo "ERROR: unable to read scoring.thresholds.pass from $RULES_FILE" >&2
        return 1
    }
    retry=$(jq -r '.scoring.thresholds.retry_min // 50' "$RULES_FILE" 2>/dev/null) || {
        echo "ERROR: unable to read scoring.thresholds.retry_min from $RULES_FILE" >&2
        return 1
    }
    if [[ ! "$pass" =~ ^[0-9]+$ || ! "$retry" =~ ^[0-9]+$ ]] ||
        (( pass > 100 || retry > pass )); then
        echo "ERROR: score thresholds must be integers with 0 <= retry_min <= pass <= 100 (got retry_min=$retry, pass=$pass)" >&2
        return 1
    fi
    PASS_THRESHOLD="$pass"
    RETRY_MIN="$retry"
    local floor
    floor=$(jq -r '.scoring.formula.tier1_floor // 70' "$RULES_FILE" 2>/dev/null) || floor=70
    [[ "$floor" =~ ^[0-9]+$ ]] || floor=70
    TIER1_FLOOR="$floor"
}

validate_score_phase() {
    [[ -z "$SCORE_PHASE" ]] && return 0
    if [[ -z "$RULES_FILE" || ! -f "$RULES_FILE" ]] ||
        ! jq -e --arg phase "$SCORE_PHASE" '
            [
                .state_machine.transitions[]?
                | select((.require_score | type) == "number")
                | .from
                | strings
            ]
            | unique
            | index($phase) != null
        ' "$RULES_FILE" >/dev/null 2>&1; then
        echo "ERROR: unknown scoring phase '$SCORE_PHASE' in rules file" >&2
        return 1
    fi
}

# ── Main ───────────────────────────────────────────────────────────────────
main() {
    ensure_jq

    # Parse args
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --file)     require_option_value "$@"; CONTRACT_FILE="$2"; shift 2 ;;
            --phase)    require_option_value "$@"; SCORE_PHASE="$2"; shift 2 ;;
            --rules)    require_option_value "$@"; RULES_FILE="$2"; shift 2 ;;
            --tier)     require_option_value "$@"; TIER_FILTER="$2"; shift 2 ;;
            --judge-file) require_option_value "$@"; JUDGE_FILE="$2"; shift 2 ;;
            --persist-score) PERSIST_SCORE=true; shift ;;
            --score-only) SCORE_ONLY=true; shift ;;
            --dry-run)  DRY_RUN=true; shift ;;
            --verbose)  VERBOSE=true; shift ;;
            --help|-h)  usage; exit 0 ;;
            *) echo "ERROR: unknown option: $1" >&2; usage >&2; exit 2 ;;
        esac
    done

    # Validate contract file
    CANONICAL_CONTRACT=false
    if [[ -z "$CONTRACT_FILE" ]]; then
        # G0 session isolation: WORKFLOW_SESSION_DIR supplies the envelope
        # location; the explicit --file flag stays the strongest override.
        if [[ -n "${WORKFLOW_SESSION_DIR:-}" && -f "${WORKFLOW_SESSION_DIR%/}/contract.json" ]]; then
            CONTRACT_FILE="${WORKFLOW_SESSION_DIR%/}/contract.json"
        elif wf_resolve_contract; then
            # I2: canonical pointer resolution (shadow-first, additive —
            # explicit --file and WORKFLOW_SESSION_DIR still win).
            CONTRACT_FILE="$WF_CONTRACT"
            CANONICAL_CONTRACT=true
        else
            echo "ERROR: --file is required. Use --help for usage." >&2
            exit 2
        fi
    fi
    if [[ ! -f "$CONTRACT_FILE" ]]; then
        echo "ERROR: File not found: $CONTRACT_FILE" >&2
        exit 2
    fi

    # Validate rules file (optional, warn but proceed)
    if [[ -z "$RULES_FILE" ]]; then
        RULES_FILE="$(wf_rules_file)"
    fi
    if [[ ! -f "$RULES_FILE" ]]; then
        echo -e "${YELLOW}[WARN]${NC} Rules file not found: $RULES_FILE" >&2
        echo -e "${YELLOW}[WARN]${NC} Tier 1 checks requiring rules.json will be skipped" >&2
        RULES_FILE=""
    fi
    load_score_thresholds || exit 2

    # Validate tier value
    if [[ "$TIER_FILTER" != "all" && "$TIER_FILTER" != "1" && "$TIER_FILTER" != "2" ]]; then
        echo "ERROR: --tier must be 1 or 2 (default: all)" >&2
        exit 2
    fi
    if [[ "$TIER_FILTER" == "2" && ( -n "$JUDGE_FILE" || "$SCORE_ONLY" == true || -n "$SCORE_PHASE" ) ]]; then
        echo "ERROR: --tier 2 exports a judge prompt only; omit --judge-file, --score-only, and --phase" >&2
        exit 2
    fi
    validate_score_phase || exit 2
    if [[ "$PERSIST_SCORE" == true && -z "$SCORE_PHASE" ]]; then
        echo "ERROR: --persist-score requires --phase" >&2
        exit 2
    fi
    if [[ "$PERSIST_SCORE" == true && "$TIER_FILTER" == "2" ]]; then
        echo "ERROR: --persist-score requires the default/all tiers" >&2
        exit 2
    fi

    # R3-05: optional external judge artifact (real Tier 2 evidence)
    local judge_usable=false JUDGE_TMP=""
    if [[ -n "$JUDGE_FILE" ]]; then
        if [[ "$TIER_FILTER" == "1" ]]; then
            echo "ERROR: --judge-file requires the default/all tiers; --tier 1 does not consume judge results" >&2
            exit 2
        fi
        # #4: the judge artifact must not require a host file write. PLAN
        # forbids host writes, so accept `-` (stdin) and `inline:<json>` and
        # materialize them into a private temp file for the jq passes below.
        case "$JUDGE_FILE" in
            -)
                JUDGE_TMP="$(mktemp "${TMPDIR:-/tmp}/judge.XXXXXX")" || {
                    echo "ERROR: unable to materialize judge artifact from stdin" >&2
                    exit 2; }
                cat > "$JUDGE_TMP" || { echo "ERROR: no judge artifact on stdin" >&2; exit 2; }
                JUDGE_FILE="$JUDGE_TMP" ;;
            inline:*)
                JUDGE_TMP="$(mktemp "${TMPDIR:-/tmp}/judge.XXXXXX")" || {
                    echo "ERROR: unable to materialize inline judge artifact" >&2
                    exit 2; }
                printf '%s\n' "${JUDGE_FILE#inline:}" > "$JUDGE_TMP"
                JUDGE_FILE="$JUDGE_TMP" ;;
        esac
        if [[ -n "$JUDGE_TMP" ]]; then trap 'rm -f "$JUDGE_TMP"' EXIT; fi
        if [[ ! -f "$JUDGE_FILE" ]]; then
            echo "ERROR: judge file not found: $JUDGE_FILE (use -, inline:<json>, or a readable path)" >&2
            exit 2
        fi
        if ! jq -e '
            type == "object"
            and (.score | type == "number" and . >= 0 and . <= 100)
            and (.rationale == null or (.rationale | type == "string"))
            and (.missing_items == null or
                (.missing_items | type == "array" and all(.[]; type == "string")))
            and (.model == null or (.model | type == "string"))
        ' "$JUDGE_FILE" >/dev/null 2>&1; then
            echo "ERROR: invalid judge file: expected an object with numeric score 0..100 and correctly typed optional rationale, missing_items, and model fields: $JUDGE_FILE" >&2
            exit 2
        fi
        judge_usable=true
    fi
    # R3-05: tier1_only marks runs with no independent judge evidence
    local tier1_only=false
    if [[ "$judge_usable" == false || "$TIER_FILTER" == "1" ]]; then
        tier1_only=true
    fi

    # Banner
    if [[ "$SCORE_ONLY" == false && "$DRY_RUN" == false ]]; then
        >&2 echo "=========================================="
        >&2 echo " Auto-Score Pipeline"
        >&2 echo " File: $CONTRACT_FILE"
        >&2 echo " Rules: ${RULES_FILE:-$(echo -e "${YELLOW}not found${NC}")}"
        >&2 echo " Tier: ${TIER_FILTER}"
        >&2 echo "=========================================="
    fi

    if [[ "$DRY_RUN" == true ]]; then
        >&2 echo ""
        >&2 echo -e "${YELLOW}══ DRY RUN MODE — no scoring applied ══${NC}"
    fi

    # ── Tier 1 ──
    local tier1_subtotal=0
    if [[ "$TIER_FILTER" == "all" || "$TIER_FILTER" == "1" ]]; then
        local t1_result
        t1_result=$(run_tier1 "$CONTRACT_FILE" "${RULES_FILE:-not_found}")
        # Parse: pass_count:fail_count:deduction:subtotal
        PASS_COUNT=$(echo "$t1_result" | cut -d':' -f1)
        FAIL_COUNT=$(echo "$t1_result" | cut -d':' -f2)
        DEDUCTION=$(echo "$t1_result" | cut -d':' -f3)
        tier1_subtotal=$(echo "$t1_result" | cut -d':' -f4)
    fi

    # ── Tier 2 ──
    local judge_score=0
    local judge_rationale=""
    local judge_missing="[]"
    local judge_model=""
    local judge_available=false

    if [[ "$TIER_FILTER" == "2" ]]; then
        # Prompt export is not a scoring run: no verdict or ledger row exists.
        local t2_stdout
        t2_stdout=$(run_tier2 "$CONTRACT_FILE" "${RULES_FILE:-not_found}" "$tier1_subtotal")
        echo "$t2_stdout"
        if [[ "$DRY_RUN" == true ]]; then
            echo ""
            echo -e "${YELLOW}══ DRY RUN COMPLETE — no files modified ══${NC}"
        fi
        exit 0
    fi

    if [[ "$TIER_FILTER" == "all" ]]; then
        # If Tier 1 subtotal is below PASS, Tier 2 cannot make this phase pass.
        if [[ $tier1_subtotal -lt "$PASS_THRESHOLD" ]]; then
            judge_score=$tier1_subtotal
            judge_rationale="Tier 1 subtotal < ${PASS_THRESHOLD} — Tier 2 skipped per spec"
            judge_missing="[]"
            judge_model=""
            tier1_only=true
            >&2 echo ""
            >&2 echo -e "${YELLOW}[INFO]${NC} Tier 1 subtotal ($tier1_subtotal) < ${PASS_THRESHOLD} — skipping Tier 2"
        else
            local tier2_result
            tier2_result=$(run_tier2 "$CONTRACT_FILE" "${RULES_FILE:-not_found}" "$tier1_subtotal")

            judge_score=$(jq -r '.score' <<< "$tier2_result")
            judge_rationale=$(jq -r '.rationale' <<< "$tier2_result")
            judge_missing=$(jq -c '.missing_items' <<< "$tier2_result")
            judge_model=$(jq -r '.model' <<< "$tier2_result")
            judge_available=$(jq -r '.available' <<< "$tier2_result")
        fi
    fi

    # ── Tier 3: Combined ──
    local combined_score
    if [[ "$TIER_FILTER" == "1" ]]; then
        combined_score=$tier1_subtotal
    elif [[ "$TIER_FILTER" == "2" ]]; then
        combined_score=$judge_score
    else
        # Per spec: combined = (tier1_subtotal + judge_score) / 2 rounded
        combined_score=$(( (tier1_subtotal + judge_score + 1) / 2 ))
    fi

    # F-06 tier1 floor: a tier-1 failure cannot be averaged into a PASS. Cap
    # the combined score at the tier-1 subtotal when tier 1 is below the floor.
    if [[ "$TIER_FILTER" == "all" && "$tier1_subtotal" -lt "$TIER1_FLOOR" ]]; then
        if [[ "$combined_score" -gt "$tier1_subtotal" ]]; then
            combined_score="$tier1_subtotal"
        fi
    fi

    local verdict
    verdict=$(compute_verdict "$combined_score")
    # N2: judge unavailable -> tier1 baseline, verdict capped at RETRY
    if [[ "$judge_available" == false ]]; then
        if [[ "$TIER_FILTER" != "1" && "$TIER_FILTER" != "2" ]]; then
            combined_score=$tier1_subtotal
        fi
    fi
    if [[ "$(jq -r '.governance.permissions_violated // false' "$CONTRACT_FILE" 2>/dev/null)" == "true" ]]; then
        combined_score=0
        verdict="BLOCKED"
        echo "N2 hard halt: permissions violation forces BLOCKED" >&2
    elif [[ "$tier1_only" == true && "$verdict" == "PASS" ]]; then
        wv_enabled=$(jq -r '.scoring.judge_waiver.tier1_only.enabled // false' "$RULES_FILE" 2>/dev/null)
        wv_override=$(jq -r '.governance.judge_waiver.tier1_only.human_override // false' "$CONTRACT_FILE" 2>/dev/null)
        wv_max=$(jq -r '.scoring.judge_waiver.tier1_only.max_combined_score // 70' "$RULES_FILE" 2>/dev/null)
        if [[ "$wv_enabled" == "true" && "$wv_override" == "true" && "$combined_score" -le "$wv_max" ]]; then
            echo "tier1_only waiver active (coverage_pct=0; human override recorded): PASS allowed" >&2
        else
            verdict="RETRY"  # No independent judge evidence, never PASS without waiver
        fi
    fi

    # ── Output ──
    if [[ "$DRY_RUN" == true ]]; then
        echo ""
        echo -e "${YELLOW}══ DRY RUN COMPLETE — no files modified ══${NC}"
        exit 0
    fi

    local judge_rationale_escaped
    judge_rationale_escaped=$(printf '%s' "$judge_rationale" | jq -Rs .)

    local score_output
    if [[ "$SCORE_ONLY" == true ]]; then
        score_output="$combined_score"
    else
        # Build tier1 output
        local rules_pass rules_fail rules_deduct rules_subtotal
        rules_pass=$PASS_COUNT
        rules_fail=$FAIL_COUNT
        rules_deduct=$DEDUCTION
        rules_subtotal=$tier1_subtotal

        score_output=$(jq -n \
            --argjson rp "$rules_pass" \
            --argjson rf "$rules_fail" \
            --argjson rd "$rules_deduct" \
            --argjson rs "$rules_subtotal" \
            --argjson js "$judge_score" \
            --arg jrt "$judge_rationale_escaped" \
            --argjson jm "$judge_missing" \
            --argjson cs "$combined_score" \
            --arg v "$verdict" \
            --arg jmod "$judge_model" \
            --argjson t1only "$tier1_only" \
            '{
                score: {
                    rules: {
                        pass: $rp,
                        fail: $rf,
                        deduction: $rd,
                        subtotal: $rs
                    },
                    judge: {
                        score: $js,
                        rationale: ($jrt | fromjson),
                        missing_items: $jm,
                        model: $jmod
                    },
                    combined: $cs,
                    verdict: $v,
                    tier1_only: $t1only
                }
            }') || exit 2
    fi

    # ── I2: scores land under the SAME contract lock the transition writer
    # uses. Canonical mode locks <slug>/contract.lock; legacy mode locks the
    # contract path (the persist-contract.sh convention). Acquisition is
    # bounded and best effort: a timeout warns and proceeds unlocked rather
    # than breaking the stdout score contract (scores are advisory ledger
    # lines; the authoritative state writer always holds the lock).
    local score_lock_path score_wal score_journal score_locked=false
    if [[ "$CANONICAL_CONTRACT" == true ]]; then
        score_lock_path="$WF_SESSION_DIR/contract.lock"
        score_wal="$WF_SESSION_DIR/wal.jsonl"
        score_journal="$WF_SESSION_DIR/journal.jsonl"
    else
        score_lock_path="$CONTRACT_FILE"
        score_wal=""
        score_journal=""
    fi
    local score_rev_observed
    score_rev_observed="$(jq -r '.revision // 0' "$CONTRACT_FILE" 2>/dev/null || echo 0)"
    if contract_lock_acquire "$(dirname "$CONTRACT_FILE")" "${SCORE_LOCK_TIMEOUT:-10}"; then
        score_locked=true
        trap contract_lock_release EXIT
    else
        echo "WARN: score ledger lock unavailable (${score_lock_path}); appending unlocked" >&2
    fi
    # Revision observed under the lock (CAS observation): the wal line and
    # the scores ledger line carry the revision they scored.
    if [[ "$score_locked" == true ]]; then
        local score_rev_locked
        score_rev_locked="$(jq -r '.revision // 0' "$CONTRACT_FILE" 2>/dev/null || echo 0)"
        if [[ "$score_rev_locked" != "$score_rev_observed" ]]; then
            echo "WARN: contract revision moved during scoring (${score_rev_observed} -> ${score_rev_locked}); stamping revision observed under lock" >&2
        fi
        score_rev_observed="$score_rev_locked"
    fi
    # Scores ledger: append one JSONL line per scoring run (R2-08, R3-17 provenance)
    local scores_file
    scores_file="$(dirname "$CONTRACT_FILE")/scores.jsonl"
    local ledger_task_id ledger_agent ledger_model ledger_commit
    ledger_task_id=$(jq -r '.session.task_id // ""' "$CONTRACT_FILE" 2>/dev/null || echo "")
    if [[ -z "$ledger_task_id" ]]; then
        ledger_task_id="${TASK_ID:-}"
    fi
    ledger_agent="${AGENT_NAME:-orchestrator}"
    ledger_model="${AGENT_MODEL:-}"
    ledger_commit=$(git -C "$REPO_ROOT" rev-parse --short HEAD 2>/dev/null || echo "unknown")
    if [[ -z "$ledger_commit" ]]; then
        ledger_commit="unknown"
    fi
    # Wal intent/commit around the ledger append (canonical only; R5).
    local score_idem wal_intent wal_commit
    score_idem="$(wf_idem_key "score" "${SCORE_PHASE:-}" "" "$score_rev_observed")"
    if [[ "$CANONICAL_CONTRACT" == true ]]; then
        wal_intent="$(jq -cn --arg phase "${SCORE_PHASE:-}" --argjson rev "$score_rev_observed" --arg key "$score_idem" --arg verdict "$verdict" '{op:"intent",kind:"score",phase:(if $phase == "" then null else $phase end),revision:$rev,verdict:$verdict,idempotency_key:$key}' 2>/dev/null || true)"
        if [[ -n "$wal_intent" ]]; then
            mkdir -p "$WF_SESSION_DIR" 2>/dev/null || true
            printf '%s\n' "$wal_intent" >> "$score_wal" 2>/dev/null || true
            printf '%s\n' "$wal_intent" >> "$score_journal" 2>/dev/null || true
        fi
    fi
    if ! jq -cn --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg phase "${SCORE_PHASE:-}" --argjson combined "$combined_score" --argjson tier1 "$tier1_subtotal" --arg verdict "$verdict" --argjson tier1_only "$tier1_only" --arg task_id "$ledger_task_id" --arg agent "$ledger_agent" --arg model "$ledger_model" --arg commit "$ledger_commit" 'if $phase == "" then {timestamp: $ts, phase: null, combined: $combined, tier1: $tier1, verdict: $verdict, tier1_only: $tier1_only, task_id: $task_id, agent: $agent, model: $model, commit: $commit} else {timestamp: $ts, phase: $phase, combined: $combined, tier1: $tier1, verdict: $verdict, tier1_only: $tier1_only, task_id: $task_id, agent: $agent, model: $model, commit: $commit} end' >> "$scores_file" 2>/dev/null; then
        echo "ERROR: failed to append scores ledger: $scores_file; score was not emitted" >&2
        exit 2
    fi
    # Gap 1: optionally persist the computed score into the envelope under
    # the same lock the ledger append used. Without this, auto-score only
    # writes scores.jsonl while the contract keeps score.combined=0; entering
    # a post-score state then makes the envelope schema-invalid and routes to
    # recovery. Persisting here makes scoring and envelope state atomic.
    if [[ "$PERSIST_SCORE" == true ]]; then
        local persist_tmp
        persist_tmp="$(contract_lock_tmp "$CONTRACT_FILE")" || {
            echo "ERROR: --persist-score: mktemp failed" >&2
            if [[ "$score_locked" == true ]]; then contract_lock_release; fi
            exit 2
        }
        if ! jq --argjson cs "$combined_score" --arg v "$verdict" \
                --argjson rp "$PASS_COUNT" --argjson rf "$FAIL_COUNT" \
                --argjson rd "$DEDUCTION" --argjson rs "$tier1_subtotal" \
                --argjson js "$judge_score" --arg jrt "$judge_rationale_escaped" \
                --argjson jm "$judge_missing" --arg jmod "$judge_model" \
                --argjson t1 "$tier1_only" '
            .score.combined = $cs
            | .score.verdict = $v
            | .score.rules = {pass:$rp, fail:$rf, deduction:$rd, subtotal:$rs}
            | .score.judge = {score:$js, rationale:($jrt | fromjson), missing_items:$jm, model:$jmod}
            | .score.tier1_only = $t1
        ' "$CONTRACT_FILE" > "$persist_tmp" 2>/dev/null \
           || ! jq -e . "$persist_tmp" >/dev/null 2>&1 \
           || ! mv "$persist_tmp" "$CONTRACT_FILE"; then
            rm -f "$persist_tmp" 2>/dev/null || true
            echo "ERROR: --persist-score failed to write $CONTRACT_FILE" >&2
            if [[ "$score_locked" == true ]]; then contract_lock_release; fi
            exit 2
        fi
        echo "persisted score.combined=$combined_score verdict=$verdict into $CONTRACT_FILE" >&2
    fi
    if [[ "$CANONICAL_CONTRACT" == true ]]; then
        wal_commit="$(jq -cn --arg phase "${SCORE_PHASE:-}" --argjson rev "$score_rev_observed" --arg key "$score_idem" --arg verdict "$verdict" '{op:"commit",kind:"score",phase:(if $phase == "" then null else $phase end),revision:$rev,verdict:$verdict,idempotency_key:$key}' 2>/dev/null || true)"
        if [[ -n "$wal_commit" ]]; then
            printf '%s\n' "$wal_commit" >> "$score_wal" 2>/dev/null || true
            printf '%s\n' "$wal_commit" >> "$score_journal" 2>/dev/null || true
        fi
    fi
    if [[ "$score_locked" == true ]]; then contract_lock_release; fi

    printf '%s\n' "$score_output"

    # Exit status must reflect the final verdict, including judge and policy caps.
    case "$verdict" in
        PASS) exit 0 ;;
        RETRY) exit 1 ;;
        BLOCKED) exit 2 ;;
        *) echo "ERROR: invalid scoring verdict: $verdict" >&2; exit 2 ;;
    esac
}

main "$@"
