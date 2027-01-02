#!/usr/bin/env bash
# record-evidence.sh - sanctioned setter for completion-evidence fields.
#
# workflow-controller.sh pre_completion requires governance.memory_bootstrap.at
# and a judge_backed count of one or more, but no sanctioned tool wrote them:
# transition.sh only resets judge_coverage on the audited COMPLETE->INIT
# continuation, so COMPLETE was unreachable without hand-editing the envelope.
# Agents cannot fill the fields by hand either - session/ writes are
# controller-protected. This script is the sanctioned lane:
#   - resolves the session contract via lib/paths.sh when --file is absent
#   - serializes with lib/contract-lock.sh (same inode as transition.sh)
#   - validates the contract and every argument before writing
#   - writes atomically: temp file beside the target, jq validation, rename
#   - appends a hash-chained record to workflow-audit.jsonl so the
#     pre_completion audit_chain_ok check keeps holding
# It is safe in COMPLETE state (the sanctioned learner lane): only governance
# evidence mutates; contract.state is never touched.
#
# Usage:
#   record-evidence.sh [--file PATH] [--memory-bootstrap] [--judge-backed N]
#                      [--entries N] [--coverage-pct N] [--human-override]
#                      [--user-override --override-reason TOKEN]
#                      [--verbose]
#
# Exit codes: 0 applied, 1 runtime failure, 2 usage or validation error.
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/../lib/plugin-root.sh"
ENGINE_ROOT="$(wf_detect_engine_root)"
export _WF_SHIM_ENGINE_ROOT="$ENGINE_ROOT"
source "$SCRIPT_DIR/../api.sh"
# shellcheck source=lib/contract-lock.sh
source "$SCRIPT_DIR/../lib/contract-lock.sh"
# shellcheck source=lib/paths.sh
source "$SCRIPT_DIR/../lib/paths.sh"

usage() {
  cat >&2 <<'USAGE'
usage: record-evidence.sh [--file PATH] [--memory-bootstrap] [--judge-backed N]
                          [--entries N] [--coverage-pct N] [--human-override]
                          [--user-override --override-reason TOKEN]
                          [--verbose]
  --file PATH        contract to update (default: resolve via lib/paths.sh)
  --memory-bootstrap stamp governance.memory_bootstrap.at (ISO-8601 UTC)
  --judge-backed N   set judge_coverage.judge_backed (non-negative integer)
  --entries N        set judge_coverage.entries (non-negative integer)
  --coverage-pct N   set judge_coverage.coverage_pct (integer, 0 to 100);
                     default: derived from judge_backed and entries when
                     entries > 0, else left unchanged
  --human-override   set judge_coverage.human_override to 1
  --user-override    set governance.user_override for a BLOCKED-state unblock;
                     requires host-only WORKFLOW_OPERATOR_OVERRIDE=1
  --override-reason  audited single-token reason for --user-override
  --verbose          print what was resolved and written
Exit: 0 applied, 1 runtime failure, 2 usage error.
USAGE
}

die() { echo "record-evidence: $1" >&2; exit "${2:-1}"; }
vlog() { [[ "$VERBOSE" -eq 1 ]] && echo "record-evidence: $1" >&2; return 0; }

sha256_stream() {
  if command -v sha256sum >/dev/null 2>&1; then sha256sum | cut -d' ' -f1
  else shasum -a 256 2>/dev/null | cut -d' ' -f1; fi
}

VERBOSE=0
CONTRACT=""
SET_MB=0
JUDGE_BACKED=""
ENTRIES=""
COVERAGE_PCT=""
HUMAN_OVERRIDE=0
USER_OVERRIDE=0
OVERRIDE_REASON=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --file)
      [[ $# -ge 2 ]] || { usage; exit 2; }
      CONTRACT="$2"; shift 2 ;;
    --memory-bootstrap) SET_MB=1; shift ;;
    --judge-backed)
      [[ $# -ge 2 ]] || { usage; exit 2; }
      [[ "$2" =~ ^[0-9]+$ ]] || die "--judge-backed expects a non-negative integer, got: $2" 2
      JUDGE_BACKED="$2"; shift 2 ;;
    --entries)
      [[ $# -ge 2 ]] || { usage; exit 2; }
      [[ "$2" =~ ^[0-9]+$ ]] || die "--entries expects a non-negative integer, got: $2" 2
      ENTRIES="$2"; shift 2 ;;
    --coverage-pct)
      [[ $# -ge 2 ]] || { usage; exit 2; }
      [[ "$2" =~ ^[0-9]+$ ]] || die "--coverage-pct expects an integer between 0 and 100, got: $2" 2
      [[ "$2" -le 100 ]] || die "--coverage-pct expects an integer between 0 and 100, got: $2" 2
      COVERAGE_PCT="$2"; shift 2 ;;
    --human-override) HUMAN_OVERRIDE=1; shift ;;
    --user-override) USER_OVERRIDE=1; shift ;;
    --override-reason)
      [[ $# -ge 2 ]] || { usage; exit 2; }
      OVERRIDE_REASON="$2"; shift 2 ;;
    --verbose) VERBOSE=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) usage; die "unknown arg: $1" 2 ;;
  esac
done

[[ "$SET_MB" -eq 1 || -n "$JUDGE_BACKED" || -n "$ENTRIES" || -n "$COVERAGE_PCT" || "$HUMAN_OVERRIDE" -eq 1 || "$USER_OVERRIDE" -eq 1 ]] \
  || { usage; die "nothing to do: pass at least one setter flag" 2; }

# Resolve the contract: an explicit --file wins, else the project session
# envelope through lib/paths.sh.
if [[ -z "$CONTRACT" ]]; then
  # R7/R8: honor the per-session envelope (WORKFLOW_SESSION_DIR) the same way
  # the controller and bootstrap-session.sh do; fall back to the project
  # session dir for legacy checkouts and fixtures.
  if [[ -n "${WORKFLOW_SESSION_DIR:-}" ]]; then
    CONTRACT="${WORKFLOW_SESSION_DIR%/}/contract.json"
  else
    PROJECT_ROOT="$(resolve_project_root "$ENGINE_ROOT")"
    CONTRACT="$(resolve_session_dir "$PROJECT_ROOT")/contract.json"
  fi
  vlog "no --file given; resolved contract: $CONTRACT"
fi
[[ -f "$CONTRACT" ]] || die "contract not found: $CONTRACT"
jq -e . "$CONTRACT" >/dev/null 2>&1 || die "contract does not parse as JSON: $CONTRACT"

TS="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
STATE_BEFORE="$(jq -r '.state // "INIT"' "$CONTRACT" 2>/dev/null)" || STATE_BEFORE="INIT"
if [[ "$USER_OVERRIDE" -eq 1 ]]; then
  [[ "${WORKFLOW_OPERATOR_OVERRIDE:-}" == "1" ]] \
    || die "--user-override requires the host-only WORKFLOW_OPERATOR_OVERRIDE=1 grant"
  [[ "$STATE_BEFORE" == "BLOCKED" ]] || die "--user-override is valid only in BLOCKED state"
  [[ "$OVERRIDE_REASON" =~ ^[A-Za-z0-9._-]{3,120}$ ]] \
    || die "--user-override requires --override-reason with 3-120 safe characters" 2
  [[ "$SET_MB" -eq 0 && -z "$JUDGE_BACKED" && -z "$ENTRIES" && -z "$COVERAGE_PCT" && "$HUMAN_OVERRIDE" -eq 0 ]] \
    || die "--user-override cannot be combined with other evidence setters" 2
elif [[ -n "$OVERRIDE_REASON" ]]; then
  die "--override-reason requires --user-override" 2
fi

# coverage_pct: the explicit flag wins; else derived from judge_backed and
# entries when entries > 0 (judge_backed falls back to the stored value);
# else the stored coverage_pct is left unchanged.
JB_FINAL="$JUDGE_BACKED"
[[ -n "$JB_FINAL" ]] || JB_FINAL="$(jq -r '.governance.judge_coverage.judge_backed // 0' "$CONTRACT" 2>/dev/null)"
[[ "$JB_FINAL" =~ ^[0-9]+$ ]] || JB_FINAL=0
COV_FINAL=""
if [[ -n "$COVERAGE_PCT" ]]; then
  COV_FINAL="$COVERAGE_PCT"
elif [[ -n "$ENTRIES" && "$ENTRIES" -gt 0 ]]; then
  COV_FINAL=$(( JB_FINAL * 100 / ENTRIES ))
  [[ "$COV_FINAL" -gt 100 ]] && COV_FINAL=100
fi

contract_lock_acquire "$(dirname "$CONTRACT")" 30 \
  || die "could not acquire contract lock: $(dirname "$CONTRACT")"
trap 'contract_lock_release' EXIT

TMP="$(contract_lock_tmp "$CONTRACT")" || die "could not stage a temp file beside $CONTRACT"
discard_tmp() { rm -f "$TMP" 2>/dev/null || true; }

if ! jq \
  --arg ts "$TS" \
  --argjson set_mb "$SET_MB" \
  --argjson has_jb "$( [[ -n "$JUDGE_BACKED" ]] && echo 1 || echo 0 )" \
  --argjson jb "${JUDGE_BACKED:-0}" \
  --argjson has_en "$( [[ -n "$ENTRIES" ]] && echo 1 || echo 0 )" \
  --argjson en "${ENTRIES:-0}" \
  --argjson has_cov "$( [[ -n "$COV_FINAL" ]] && echo 1 || echo 0 )" \
  --argjson cov "${COV_FINAL:-0}" \
  --argjson ho "$HUMAN_OVERRIDE" \
  --argjson user_override "$USER_OVERRIDE" '
  if $set_mb == 1 then .governance.memory_bootstrap.at = $ts else . end
  | if $has_jb == 1 then .governance.judge_coverage.judge_backed = $jb else . end
  | if $has_en == 1 then .governance.judge_coverage.entries = $en else . end
  | if $has_cov == 1 then .governance.judge_coverage.coverage_pct = $cov else . end
  | if $ho == 1 then .governance.judge_coverage.human_override = 1 else . end
  | if $user_override == 1 then .governance.user_override = true else . end
' "$CONTRACT" > "$TMP" 2>/dev/null; then
  discard_tmp; die "jq transform failed for $CONTRACT"
fi

# Validate the staged file before the atomic rename: it must parse and every
# requested field must have landed.
jq -e . "$TMP" >/dev/null 2>&1 || { discard_tmp; die "staged contract does not parse"; }
if [[ "$SET_MB" -eq 1 ]] \
  && [[ -z "$(jq -r '.governance.memory_bootstrap.at // empty' "$TMP" 2>/dev/null)" ]]; then
  discard_tmp; die "staged contract lost memory_bootstrap.at"
fi
if [[ -n "$JUDGE_BACKED" ]] \
  && [[ "$(jq -r '.governance.judge_coverage.judge_backed // -1' "$TMP" 2>/dev/null)" != "$JUDGE_BACKED" ]]; then
  discard_tmp; die "staged contract lost judge_backed"
fi
if [[ -n "$ENTRIES" ]] \
  && [[ "$(jq -r '.governance.judge_coverage.entries // -1' "$TMP" 2>/dev/null)" != "$ENTRIES" ]]; then
  discard_tmp; die "staged contract lost entries"
fi
if [[ -n "$COV_FINAL" ]] \
  && [[ "$(jq -r '.governance.judge_coverage.coverage_pct // -1' "$TMP" 2>/dev/null)" != "$COV_FINAL" ]]; then
  discard_tmp; die "staged contract lost coverage_pct"
fi
if [[ "$HUMAN_OVERRIDE" -eq 1 ]] \
  && [[ "$(jq -r '.governance.judge_coverage.human_override // 0' "$TMP" 2>/dev/null)" != "1" ]]; then
  discard_tmp; die "staged contract lost human_override"
fi
if [[ "$USER_OVERRIDE" -eq 1 ]] \
  && [[ "$(jq -r '.governance.user_override // false' "$TMP" 2>/dev/null)" != "true" ]]; then
  discard_tmp; die "staged contract lost user_override"
fi

mv "$TMP" "$CONTRACT" || { discard_tmp; die "atomic rename failed for $CONTRACT"; }

# Build the audit detail line from what actually applied.
detail_parts=()
[[ "$SET_MB" -eq 1 ]] && detail_parts+=("memory_bootstrap.at=$TS")
[[ -n "$JUDGE_BACKED" ]] && detail_parts+=("judge_backed=$JUDGE_BACKED")
[[ -n "$ENTRIES" ]] && detail_parts+=("entries=$ENTRIES")
[[ -n "$COV_FINAL" ]] && detail_parts+=("coverage_pct=$COV_FINAL")
[[ "$HUMAN_OVERRIDE" -eq 1 ]] && detail_parts+=("human_override=1")
[[ "$USER_OVERRIDE" -eq 1 ]] && detail_parts+=("user_override=1;reason=$OVERRIDE_REASON")
DETAIL="$(IFS=';'; printf '%s' "${detail_parts[*]}")"
vlog "updated $CONTRACT (state $STATE_BEFORE): $DETAIL"

# Hash-chained audit record in the controller's own format, so the
# pre_completion audit_chain_ok walk keeps holding. A plain (hashless) line
# after a chained record would break the chain and deny COMPLETE.
audit_record_evidence() {
  local audit="${AUDIT_FILE:-$(dirname "$CONTRACT")/workflow-audit.jsonl}"
  local mode="shadow" tail_hash="" body hash line head_f seq
  mode="$(jq -r '.rollout.default_mode // "shadow"' "$(wf_rules_file)" 2>/dev/null)" || mode="shadow"
  [[ -n "$mode" && "$mode" != "null" ]] || mode="shadow"
  if [[ -f "$audit" ]]; then
    tail_hash="$(tail -n 1 "$audit" 2>/dev/null | jq -r '.hash // empty' 2>/dev/null)" || tail_hash=""
  fi
  body="$(jq -cn --arg ts "$TS" --arg state "$STATE_BEFORE" --arg detail "$DETAIL" --arg prev "$tail_hash" --arg mode "$mode" \
    '{ts:$ts,op:"record_evidence",status:"allow",state:$state,detail:$detail,rule_id:"record_evidence",eval_ms:0,mode:$mode,prev_hash:$prev}')" || return 1
  hash="$(printf '%s' "$body" | sha256_stream)" || return 1
  line="$(printf '%s' "$body" | jq -c --arg h "$hash" '. + {hash:$h}')" || return 1
  mkdir -p "$(dirname "$audit")" 2>/dev/null || return 1
  printf '%s\n' "$line" >> "$audit" || return 1
  # Best-effort O(1) head refresh, same as the controller's audit().
  head_f="${audit}.head"
  seq="$(wc -l < "$audit" 2>/dev/null)" || seq=""
  seq="${seq//[[:space:]]/}"; [[ "$seq" =~ ^[0-9]+$ ]] || seq=0
  printf '{"seq":%d,"hash":"%s"}\n' "$seq" "$hash" > "${head_f}.tmp" 2>/dev/null \
    && mv -f "${head_f}.tmp" "$head_f" 2>/dev/null \
    || rm -f "${head_f}.tmp" 2>/dev/null
  return 0
}

if ! audit_record_evidence; then
  echo "record-evidence: audit append failed (best effort); contract update stands" >&2
fi

exit 0
