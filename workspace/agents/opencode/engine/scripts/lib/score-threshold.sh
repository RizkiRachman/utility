#!/usr/bin/env bash
# score-threshold.sh — single source of truth for effective score thresholds.
#
# Precedence (first match wins):
#   1. service_type_rules.<service_type>.score_threshold  (contract-declared service)
#   2. scoring.thresholds.pass                            (engine-wide default)
#   3. 70                                                 (hard fallback)
# Escalation: scoring.thresholds.escalation, else 50.
#
# Exports EFFECTIVE_PASS_THRESHOLD and EFFECTIVE_ESCALATION_THRESHOLD as
# validated integers in 0..100. Corrupt values are ignored so a damaged rules
# file can never widen a gate. Source this file, then call
# resolve_score_thresholds [CONTRACT_FILE] [RULES_FILE].
resolve_score_thresholds() {
    local contract="${1:-}" rules="${2:-}" value st
    EFFECTIVE_PASS_THRESHOLD=70
    EFFECTIVE_ESCALATION_THRESHOLD=50
    [[ -n "$rules" && -f "$rules" ]] || {
        export EFFECTIVE_PASS_THRESHOLD EFFECTIVE_ESCALATION_THRESHOLD
        return 0
    }
    value=$(jq -r '.scoring.thresholds.pass // empty' "$rules" 2>/dev/null || true)
    if [[ "$value" =~ ^[0-9]+$ ]] && (( value >= 0 && value <= 100 )); then
        EFFECTIVE_PASS_THRESHOLD="$value"
    fi
    value=$(jq -r '.scoring.thresholds.escalation // empty' "$rules" 2>/dev/null || true)
    if [[ "$value" =~ ^[0-9]+$ ]] && (( value >= 0 && value <= 100 )); then
        EFFECTIVE_ESCALATION_THRESHOLD="$value"
    fi
    if [[ -n "$contract" && -f "$contract" ]]; then
        st=$(jq -r '.service_type // empty' "$contract" 2>/dev/null || true)
        if [[ -n "$st" ]]; then
            value=$(jq -r --arg st "$st" '.service_type_rules[$st].score_threshold // empty' "$rules" 2>/dev/null || true)
            if [[ "$value" =~ ^[0-9]+$ ]] && (( value >= 50 && value <= 100 )); then
                EFFECTIVE_PASS_THRESHOLD="$value"
            fi
        fi
    fi
    export EFFECTIVE_PASS_THRESHOLD EFFECTIVE_ESCALATION_THRESHOLD
}
