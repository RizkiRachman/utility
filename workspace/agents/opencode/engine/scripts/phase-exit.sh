#!/usr/bin/env bash
# phase-exit.sh — R2 phase-exit validator + R5 targeted-fix payload.
#
# Declares what a phase must prove BEFORE leaving it (`exit_requires`), checks
# every requirement in ONE pass, and reports every missing item at once instead
# of failing one gate at a time (R3/R4: one failure surface, recoverable
# payload). Exit evidence kinds understood:
#
#   ledger:PASS       latest scores.jsonl row for this task+phase is a PASS at
#                     or above the phase threshold (and above tier1_floor)
#   judge_backed      contract.governance.judge_coverage.judge_backed >= 1
#   memory_bootstrap  contract.governance.memory_bootstrap.at is set
#   learning_record   an active (verified, unexpired) learning record exists
#   phase:<NAME>      a ledger row exists for phase NAME
#   file:<PATH>       PATH exists on disk
#
# Requirements resolution order (contract, then rules, then defaults):
#   contract.governance.exit_requires.<PHASE>
#   rules.enforcement.exit_requires.<PHASE>
#   built-in defaults below
#
# Output (stdout, JSON, one line):
#   {"ok":bool,"phase":"PLAN","task_id":"...","required":[...],
#    "satisfied":[...],"missing":[...],"fix_command":"...","recoverable":true}
#
# --targeted-fix turns a failed phase exit into a scoped @fixer dispatch
# (R5): the judge's missing_items[] from the latest ledger row plus the
# missing evidence items, with no full phase redo.
#
# Exit codes: 0 = phase exit satisfied, 1 = missing evidence, 2 = usage/policy.
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENGINE_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
# shellcheck source=lib/session-chain.sh
source "$SCRIPT_DIR/lib/session-chain.sh"

PHASE=""
CONTRACT=""
TARGETED_FIX=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --phase) PHASE="${2:-}"; shift 2 ;;
    --contract) CONTRACT="${2:-}"; shift 2 ;;
    --targeted-fix) TARGETED_FIX=1; shift ;;
    --help|-h) sed -n '2,32p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "phase-exit.sh: unknown argument $1" >&2; exit 2 ;;
  esac
done
case "$PHASE" in
  PLAN|EXECUTE|REVIEW) ;;
  *) echo "phase-exit.sh: --phase must be PLAN, EXECUTE or REVIEW" >&2; exit 2 ;;
esac

RULES="${RULES_FILE:-$ENGINE_ROOT/rules/rules.json}"
[[ -n "$CONTRACT" ]] || CONTRACT="$(resolve_session_contract "$ENGINE_ROOT")"
[[ -f "$CONTRACT" ]] || {
  printf 'WF_DENIAL: {"missing":"contract","fix_command":"bash %s/bootstrap-session.sh --json","recoverable":true}\n' "$SCRIPT_DIR" >&2
  exit 2
}
SESSION_DIR="$(dirname "$CONTRACT")"
LEDGER="$SESSION_DIR/scores.jsonl"

# ── Requirements: contract -> rules -> built-in defaults ─────────────────────
required_json="$(jq -c --arg p "$PHASE" '.governance.exit_requires[$p] // empty' "$CONTRACT" 2>/dev/null || true)"
[[ -n "$required_json" ]] || required_json="$(jq -c --arg p "$PHASE" '.enforcement.exit_requires[$p] // empty' "$RULES" 2>/dev/null || true)"
if [[ -z "$required_json" ]]; then
  case "$PHASE" in
    PLAN)    required_json='["ledger:PASS"]' ;;
    EXECUTE) required_json='["ledger:PASS"]' ;;
    REVIEW)  required_json='["ledger:PASS","judge_backed"]' ;;
  esac
fi

TASK_ID="$(jq -r '.session.task_id // empty' "$CONTRACT" 2>/dev/null || true)"

# Phase score threshold mirrors the controller: prefer the legacy scored edge
# when it disagrees with the collapsed canonical edge (both carry the same
# value in a coherent rules file; a harness may tune one of them).
threshold="$(jq -r --arg p "$PHASE" --arg s "${PHASE}_SCORED" '
  [ .state_machine.transitions[]
    | select((.from == $p or .from == $s) and (.require_score | type == "number"))
    | {from: .from, score: .require_score} ] as $edges
  | ([$edges[].score] | unique) as $vals
  | if ($vals | length) == 1 then ($vals[0] | tostring)
    elif ($edges | map(select(.from == $s)) | length) > 0
      then ($edges | map(select(.from == $s)) | .[0].score | tostring)
    elif ($edges | length) > 0 then ($edges | .[0].score | tostring)
    else "70" end
' "$RULES" 2>/dev/null || echo 70)"
[[ "$threshold" =~ ^[0-9]+$ ]] || threshold=70
floor="$(jq -r '.scoring.formula.tier1_floor // 70' "$RULES" 2>/dev/null || echo 70)"
[[ "$floor" =~ ^[0-9]+$ ]] || floor=70

ledger_row_ok() {   # ledger_row_ok PHASE JUDGE_BACKED
  local phase="$1" judge_backed="$2"
  [[ -f "$LEDGER" && -n "$TASK_ID" ]] || return 1
  jq -e -R -s --arg t "$TASK_ID" --arg p "$phase" \
    --argjson threshold "$threshold" --argjson floor "$floor" \
    --argjson judge "$judge_backed" '
    split("\n") | map(select(length > 0)) | map(try fromjson catch null)
    | map(select(type == "object" and .task_id == $t and .phase == $p))
    | last // null
    | . as $row
    | ($row | type == "object")
      and $row.verdict == "PASS"
      and ($row.combined | type == "number" and . >= $threshold)
      and (($row.tier1 | type) != "number" or $row.tier1 >= $floor)
      and ($judge == 0 or $row.tier1_only == false)
  ' "$LEDGER" >/dev/null 2>&1
}

satisfied='[]'
missing='[]'
add_missing() { missing="$(printf '%s' "$missing" | jq -c --arg x "$1" '. + [$x]')"; }
add_ok()      { satisfied="$(printf '%s' "$satisfied" | jq -c --arg x "$1" '. + [$x]')"; }

while IFS= read -r req; do
  [[ -n "$req" ]] || continue
  ok=0
  case "$req" in
    ledger:PASS)
      if [[ "$PHASE" == "REVIEW" ]]; then
        ledger_row_ok "$PHASE" 1 && ok=1
      else
        ledger_row_ok "$PHASE" 0 && ok=1
      fi ;;
    judge_backed)
      [[ "$(jq -r '.governance.judge_coverage.judge_backed // 0' "$CONTRACT" 2>/dev/null || echo 0)" -ge 1 ]] 2>/dev/null && ok=1 ;;
    memory_bootstrap)
      [[ -n "$(jq -r '.governance.memory_bootstrap.at // empty' "$CONTRACT" 2>/dev/null || true)" ]] && ok=1 ;;
    learning_record)
      if [[ -f "$SESSION_DIR/learning-records.jsonl" ]]; then
        active="$(LEARNING_LOG="$SESSION_DIR/learning-records.jsonl" bash "$SCRIPT_DIR/learning-record.sh" active 2>/dev/null || echo '[]')"
        [[ "$(printf '%s' "$active" | jq 'length' 2>/dev/null || echo 0)" -ge 1 ]] && ok=1
      fi ;;
    phase:*)
      [[ -f "$LEDGER" && -n "$TASK_ID" ]] && jq -e -R -s --arg t "$TASK_ID" --arg p "${req#phase:}" '
        split("\n") | map(select(length > 0)) | map(try fromjson catch null)
        | any(.[]; type == "object" and .task_id == $t and .phase == $p)' "$LEDGER" >/dev/null 2>&1 && ok=1 ;;
    file:*)
      [[ -f "${req#file:}" ]] && ok=1 ;;
    *) ok=0 ;;
  esac
  if [[ "$ok" == 1 ]]; then add_ok "$req"; else add_missing "$req"; fi
done < <(printf '%s' "$required_json" | jq -r '.[]' 2>/dev/null)

if [[ "$(printf '%s' "$missing" | jq 'length' 2>/dev/null || echo 1)" -eq 0 ]]; then
  jq -cn --arg phase "$PHASE" --arg task "$TASK_ID" \
    --argjson required "$required_json" --argjson satisfied "$satisfied" \
    '{ok:true, phase:$phase, task_id:$task, required:$required, satisfied:$satisfied,
      missing:[], fix_command:"", recoverable:true}'
  exit 0
fi

# ── Recovery payload (R4) ───────────────────────────────────────────────────
fix_cmd="bash $SCRIPT_DIR/auto-score.sh --file $CONTRACT --rules $RULES --phase $PHASE"
case "$PHASE" in
  REVIEW) fix_cmd="$fix_cmd  # judge-backed REVIEW required: supply --judge-file to auto-score.sh" ;;
esac

if [[ "$TARGETED_FIX" == 1 ]]; then
  # R5: scoped fixer dispatch from the judge's missing_items[] on the latest
  # row for this task+phase, plus the evidence gaps reported above.
  judge_missing='[]'
  if [[ -f "$LEDGER" && -n "$TASK_ID" ]]; then
    judge_missing="$(jq -R -s --arg t "$TASK_ID" --arg p "$PHASE" '
      split("\n") | map(select(length > 0)) | map(try fromjson catch null)
      | map(select(type == "object" and .task_id == $t and .phase == $p))
      | last // {} | (.judge.missing_items // .missing_items // [])' "$LEDGER" 2>/dev/null || echo '[]')"
    [[ -n "$judge_missing" ]] || judge_missing='[]'
  fi
  jq -cn --arg phase "$PHASE" --arg task "$TASK_ID" --arg fix "$fix_cmd" \
    --argjson missing "$missing" --argjson judge_missing "$judge_missing" \
    '{ok:false, phase:$phase, task_id:$task, agent:"fixer",
      scope:{evidence_missing:$missing, judge_missing_items:$judge_missing},
      missing:$missing, fix_command:$fix, recoverable:true}' 2>/dev/null \
    || printf '{"ok":false,"phase":"%s","missing":%s,"recoverable":true}\n' "$PHASE" "$missing"
else
  jq -cn --arg phase "$PHASE" --arg task "$TASK_ID" \
    --argjson required "$required_json" --argjson satisfied "$satisfied" \
    --argjson missing "$missing" --arg fix "$fix_cmd" \
    '{ok:false, phase:$phase, task_id:$task, required:$required, satisfied:$satisfied,
      missing:$missing, fix_command:$fix, recoverable:true}' 2>/dev/null \
    || printf '{"ok":false,"phase":"%s","missing":%s,"recoverable":true}\n' "$PHASE" "$missing"
fi
exit 1
