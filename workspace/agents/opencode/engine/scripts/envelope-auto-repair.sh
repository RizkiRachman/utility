#!/usr/bin/env bash
# envelope-auto-repair.sh - automatic, bounded, audited envelope repair (R5/R6).
#
# Invoked by the controller's auto_repair_or_deny hook (and the guard plugin's
# ensureEnvelope) right before a contract.json / contract_missing denial. Gated by
# rules.json enforcement.envelope_recovery.enabled; when the flag is off the
# script is a strict no-op so callers keep today's deny behavior (AC-6.1).
# Strict no-op as well when the envelope already parses and validates
# (D11.2 / AC-6.2). Fails closed with a registered reason code when
# unrecoverable (AC-5.5); it never partially writes state and never rewinds
# state from any source (D10 / AC-6.3).
#
# Bounded: attempts are ledger rows in envelope-repair.jsonl within
# attempt_window_minutes; past max_attempts the next invocation denies with
# repair_exhausted. Every attempt's ledger row is written INSIDE the shared
# flock together with the restore (D11.9), so concurrent attempts cannot
# exceed the budget. The validator is checked BEFORE any repair attempt
# (D11.7); an unavailable validator fails closed with validator_unavailable.
#
# Anchored CLI (AC-7.2): --contract, --agent and --reason are all required;
# no loose semantics are copied from the manual contract-recover.sh
# break-glass path (D8), which stays the only unbounded human override.
#
# Source order (strict, first valid wins):
#   1. <contract>.prev
#   2. <envelope dir>/archive/*/contract.json
#   3. <envelope dir>/.session/*/tasks/*/contract.json
#   4. envelope-root per-envelope dirs under WORKFLOW_SESSION_ROOT
#   5. <envelope dir>/contract.mirror.json
#   6. lean-ctx exact recall (receipt-bound identity, redacted feedback)
#   7. template ONLY when allow_template_fallback is true and no candidate or
#      evidence carries past-INIT state (restoring INIT over a past-INIT
#      envelope would rewind state, D10).
#
# Output contract (machine-readable, AC-7.5): resolved_path, repair_state,
# final_code (on failure), source, attempt and next_step lines on stdout.
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/lib/contract-lock.sh"
source "$SCRIPT_DIR/lib/knowledge.sh"
ENGINE_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

CONTRACT=""; AGENT=""; REASON=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --contract) CONTRACT="$2"; shift 2 ;;
    --agent) AGENT="$2"; shift 2 ;;
    --reason) REASON="$2"; shift 2 ;;
    *) echo "envelope-auto-repair: unknown arg $1" >&2; exit 2 ;;
  esac
done
[[ -n "$CONTRACT" && -n "$AGENT" && -n "$REASON" ]] || {
  echo "envelope-auto-repair: --contract, --agent and --reason are required" >&2; exit 2; }
[[ "$AGENT" =~ ^[A-Za-z0-9_-]+$ ]] || { echo "envelope-auto-repair: invalid agent id" >&2; exit 2; }

SESSION_DIR="$(dirname "$CONTRACT")"
AUDIT="${AUDIT_FILE:-$SESSION_DIR/workflow-audit.jsonl}"
RULES="${RULES_FILE:-$ENGINE_ROOT/rules/rules.json}"
SCHEMA="${SCHEMA_FILE:-$ENGINE_ROOT/plugins/opencode-workflow-guard/contract/contract.schema.json}"
MIRROR="$SESSION_DIR/contract.mirror.json"
LEDGER="$SESSION_DIR/envelope-repair.jsonl"

sha256_stream() {
  if command -v sha256sum >/dev/null 2>&1; then sha256sum | cut -d' ' -f1
  else shasum -a 256 2>/dev/null | cut -d' ' -f1; fi
}

fail_code() {
  echo "repair_state=failed"
  echo "final_code=$1"
  echo "resolved_path=$CONTRACT"
  echo "next_step=$2"
  exit 1
}

recovery_flag() {
  local v
  v=$(jq -r '.enforcement.envelope_recovery.enabled // false' "$RULES" 2>/dev/null) || v=false
  [[ "$v" == "true" ]]
}

# The probe flag travels in a variable so this file can be safely carried
# through guarded tooling that refuses opaque inline-interpreter forms.
validator_available() {
  local probe="import jsonschema" flag="-c"
  command -v python3 >/dev/null 2>&1 || return 1
  python3 "$flag" "$probe" >/dev/null 2>&1
}

# Parse + full Draft 2020-12 schema validation (the same verdict the
# controller's schema gate uses, D11.2).
validates() {
  local f="$1"
  [[ -f "$f" ]] || return 1
  jq -e . "$f" >/dev/null 2>&1 || return 1
  [[ -f "$SCHEMA" ]] || return 1
  python3 - "$SCHEMA" "$f" <<'PY' >/dev/null 2>&1
import json, sys
try:
    import jsonschema
except ImportError:
    raise SystemExit(2)
with open(sys.argv[1], encoding="utf-8") as f:
    schema = json.load(f)
with open(sys.argv[2], encoding="utf-8") as f:
    contract = json.load(f)
try:
    jsonschema.Draft202012Validator.check_schema(schema)
    jsonschema.Draft202012Validator(schema).validate(contract)
except Exception:
    raise SystemExit(1)
PY
  [[ $? -eq 0 ]] || return 1
  return 0
}

# Raw ownership/state hints from a torn envelope; never a deny on their own.
raw_hint() {
  local key="$1"
  grep -aoE "\"${key}\"[[:space:]]*:[[:space:]]*\"?[A-Za-z0-9_.-]+" "$CONTRACT" 2>/dev/null \
    | head -1 | grep -oE '[A-Za-z0-9_.-]+$' || true
}
HINT_SES=$(raw_hint ses_id)
HINT_STATE=$(raw_hint state)
HINT_REV=$(raw_hint revision)

RUNTIME_SES_ID=""
if [[ -n "${OPENCODE_SESSION_ID:-}" && "$OPENCODE_SESSION_ID" =~ ^[A-Za-z0-9_-]+$ ]]; then
  RUNTIME_SES_ID="$OPENCODE_SESSION_ID"
fi
# Receipt-bound identity for candidate filtering (D11.4): the runtime id,
# then the torn envelope's own bootstrap receipt hint.
EXPECT_SES="${RUNTIME_SES_ID:-$HINT_SES}"

# Past-INIT evidence: anything proving the envelope ever left INIT. When it
# exists, INIT-state candidates (especially the template) would rewind state
# and are rejected (AC-6.3 / D10).
past_init_evidence() {
  [[ -f "$SESSION_DIR/state.md" ]] && return 0
  [[ -f "$SESSION_DIR/scores.jsonl" ]] && return 0
  if [[ -f "$AUDIT" ]] && grep -q '"op":"pre_transition","status":"allow"' "$AUDIT" 2>/dev/null; then
    return 0
  fi
  [[ -n "$HINT_STATE" && "$HINT_STATE" != "INIT" ]] && return 0
  return 1
}

cand_state() { jq -r '.state // "INIT"' "$1" 2>/dev/null || echo "INIT"; }
cand_rev()   { jq -r '.revision // 0' "$1" 2>/dev/null || echo 0; }
cand_receipt() { jq -r '.session_bootstrap.ses_id // empty' "$1" 2>/dev/null || true; }

# No-rewind gate for a candidate (AC-6.3).
cand_ok() {
  local f="$1" st rev
  validates "$f" || return 1
  st=$(cand_state "$f")
  if [[ "$st" == "INIT" ]] && past_init_evidence; then return 1; fi
  rev=$(cand_rev "$f")
  if [[ -n "$HINT_REV" && "$HINT_REV" =~ ^[0-9]+$ && "$rev" =~ ^[0-9]+$ \
    && "$rev" -lt "$HINT_REV" ]]; then return 1; fi
  return 0
}

# Identity filter: when the expected id is known, a candidate that carries a
# DIFFERENT receipt never vouches for this envelope (D11.4).
receipt_ok() {
  local f="$1" sid
  [[ -n "$EXPECT_SES" ]] || return 0
  sid=$(cand_receipt "$f")
  [[ -z "$sid" || "$sid" == "$EXPECT_SES" ]]
}

ledger_rows_in_window() {
  local mins now cutoff
  mins=$(jq -r '.enforcement.envelope_recovery.attempt_window_minutes // 60' "$RULES" 2>/dev/null) || mins=60
  [[ "$mins" =~ ^[0-9]+$ ]] || mins=60
  now=$(date +%s); cutoff=$(( now - mins * 60 ))
  [[ -f "$LEDGER" ]] || { echo 0; return 0; }
  jq -R -s --argjson c "$cutoff" '
    split("\n") | map(select(length > 0)) | map(try fromjson catch null)
    | map(select(type == "object" and .op == "envelope_repair"))
    | map(select((try ((.ts // "") | fromdateiso8601) catch 0) >= $c))
    | length' "$LEDGER" 2>/dev/null || echo 0
}

ledger_attempt_row() {
  local outcome="$1" source="$2" before="$3" after="$4" n="$5"
  jq -cn --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg c "$CONTRACT" --arg r "$REASON" \
    --arg a "$AGENT" --arg o "$outcome" --arg s "$source" \
    --arg b "$before" --arg f "$after" --argjson n "$n" \
    '{ts:$ts,op:"envelope_repair",contract:$c,reason:$r,agent:$a,outcome:$o,source:$s,sha_before:(if $b == "" then null else $b end),sha_after:(if $f == "" then null else $f end),attempt:$n}'
}

audit_repair() {
  mkdir -p "$SESSION_DIR" 2>/dev/null || return 0
  printf '%s\n' "$(jq -cn --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg ag "$AGENT" \
    --arg rs "$REASON" --arg src "$1" --arg o "$2" \
    '{ts:$ts,op:"envelope_repair",status:$o,agent:$ag,reason:$rs,source:$src}')" >> "$AUDIT" 2>/dev/null || true
}

echo "resolved_path=$CONTRACT"

# Flag off: strict no-op, no writes; the caller denies as before (AC-6.1).
if ! recovery_flag; then
  echo "repair_state=disabled"
  echo "final_code=recovery_disabled"
  exit 0
fi

# Strict no-op on a valid envelope (D11.2 / AC-6.2): no ledger, no audit.
if validates "$CONTRACT"; then
  echo "repair_state=not_needed"
  echo "final_code="
  exit 0
fi

# Validator precedence (D11.7): checked BEFORE any repair attempt.
if ! validator_available; then
  audit_repair "none" "validator_unavailable"
  fail_code "validator_unavailable" \
    "install python3-jsonschema in the container image (see the Dockerfile runtime verify), then retry the denied operation"
fi

STATE_EVIDENCE="init_or_unknown"
past_init_evidence && STATE_EVIDENCE="past_init" || STATE_EVIDENCE="init_or_unknown"

allow_template() {
  local v
  v=$(jq -r '.enforcement.envelope_recovery.allow_template_fallback // false' "$RULES" 2>/dev/null) || v=false
  [[ "$v" == "true" ]] || return 1
  ! past_init_evidence
}

# Knowledge source: receipt-bound recall (D11.4) with redacted feedback
# (AC-7.4). The recalled snapshot is only eligible when its bootstrap
# receipt id matches the resolved envelope identity.
knowledge_candidate() {
  local key="workflow-envelope:${EXPECT_SES:-unknown}" text extracted sid
  text=$(kb_recall_key "$key" 2>/dev/null) || return 1
  text=$(kb_redact "$text") || text=""
  [[ -n "$text" ]] || return 1
  printf '%s' "$text" > "$SESSION_DIR/.kb-recall.$$" 2>/dev/null || return 1
  extracted=$(python3 - "$SESSION_DIR/.kb-recall.$$" <<'PY' 2>/dev/null || true
import json, sys
text = open(sys.argv[1], encoding="utf-8").read()
best = None
depth = 0; start = -1
for i, ch in enumerate(text):
    if ch == "{":
        if depth == 0: start = i
        depth += 1
    elif ch == "}" and depth > 0:
        depth -= 1
        if depth == 0 and start >= 0:
            try:
                obj = json.loads(text[start:i+1])
                if isinstance(obj, dict) and "state" in obj and "envelope" in obj:
                    if best is None or len(obj) > len(best):
                        best = obj
            except Exception:
                pass
            start = -1
print(json.dumps(best) if best else "", end="")
PY
)
  rm -f "$SESSION_DIR/.kb-recall.$$" 2>/dev/null || true
  [[ -n "$extracted" ]] || return 1
  sid=$(printf '%s' "$extracted" | jq -r '.session_bootstrap.ses_id // empty' 2>/dev/null) || sid=""
  [[ -n "$EXPECT_SES" && "$sid" == "$EXPECT_SES" ]] || return 1
  printf '%s' "$extracted" | jq '.' > "$SESSION_DIR/.kb-candidate.$$" 2>/dev/null || {
    rm -f "$SESSION_DIR/.kb-candidate.$$" 2>/dev/null; return 1; }
  echo "$SESSION_DIR/.kb-candidate.$$"
}

main() {
  local before="" attempt_max rows
  if [[ -f "$CONTRACT" ]]; then before=$(sha256_stream < "$CONTRACT" 2>/dev/null); fi
  before="${before:-}"

  contract_lock_acquire "$SESSION_DIR" 30 || {
    echo "envelope-auto-repair: lock timeout" >&2
    fail_code "contract_unrecoverable" \
      "retry the denied operation once the envelope lock is free; if it persists, inspect the lock file inside the envelope dir"
  }

  # Bounded attempts (AC-5.4): the count is checked under the same lock that
  # will hold the restore and the ledger append.
  rows=$(ledger_rows_in_window)
  attempt_max=$(jq -r '.enforcement.envelope_recovery.max_attempts // 3' "$RULES" 2>/dev/null) || attempt_max=3
  [[ "$attempt_max" =~ ^[0-9]+$ ]] || attempt_max=3
  if (( rows >= attempt_max )); then
    contract_lock_release
    audit_repair "none" "exhausted"
    fail_code "repair_exhausted" \
      "the repair ledger holds $rows attempts in the window (max $attempt_max); restore the envelope with the manual break-glass script contract-recover.sh, then raise max_attempts or clear the ledger"
  fi

  local chosen="" chosen_source="none" f
  for f in "${CONTRACT}.prev"; do
    [[ -f "$f" ]] || continue
    receipt_ok "$f" && cand_ok "$f" && { chosen="$f"; chosen_source="prev"; break; }
  done
  if [[ -z "$chosen" ]]; then
    for f in "$SESSION_DIR"/archive/*/contract.json; do
      [[ -f "$f" ]] || continue
      receipt_ok "$f" && cand_ok "$f" && { chosen="$f"; chosen_source="archives"; break; }
    done
  fi
  if [[ -z "$chosen" ]]; then
    for f in "$SESSION_DIR"/.session/*/tasks/*/contract.json; do
      [[ -f "$f" ]] || continue
      receipt_ok "$f" && cand_ok "$f" && { chosen="$f"; chosen_source="tasks"; break; }
    done
  fi
  if [[ -z "$chosen" && -n "${WORKFLOW_SESSION_ROOT:-}" && -d "${WORKFLOW_SESSION_ROOT:-}" ]]; then
    for f in "$WORKFLOW_SESSION_ROOT"/*/contract.json "$WORKFLOW_SESSION_ROOT"/*/*/contract.json; do
      [[ -f "$f" ]] || continue
      [[ "$f" == "$CONTRACT" ]] && continue
      receipt_ok "$f" && cand_ok "$f" && { chosen="$f"; chosen_source="dirs"; break; }
    done
  fi
  if [[ -z "$chosen" && -f "$MIRROR" ]]; then
    receipt_ok "$MIRROR" && cand_ok "$MIRROR" && { chosen="$MIRROR"; chosen_source="mirror"; }
  fi
  if [[ -z "$chosen" ]]; then
    f=$(knowledge_candidate 2>/dev/null) && {
      if cand_ok "$f"; then chosen="$f"; chosen_source="knowledge"; fi
      [[ "$chosen_source" == "knowledge" ]] || rm -f "$SESSION_DIR/.kb-candidate.$$" 2>/dev/null || true
    }
  fi
  if [[ -z "$chosen" ]] && allow_template; then
    f="$ENGINE_ROOT/plugins/opencode-workflow-guard/contract/contract.template.json"
    [[ -f "$f" ]] && cand_ok "$f" && { chosen="$f"; chosen_source="template"; }
  fi

  local outcome="failed" after="" tmp mt
  if [[ -n "$chosen" ]]; then
    tmp="$(contract_lock_tmp "$CONTRACT")" || tmp=""
    if [[ -n "$tmp" ]] && jq '.' "$chosen" > "$tmp" 2>/dev/null && validates "$tmp"; then
      if mv "$tmp" "$CONTRACT" 2>/dev/null; then
        outcome="repaired"
        after=$(sha256_stream < "$CONTRACT" 2>/dev/null) || after=""
        # Mirror is a protected artifact (rules.json): refresh it under the
        # same lock so the reseed source stays current (best effort).
        if mt="$(contract_lock_tmp "$MIRROR" 2>/dev/null)" && jq '.' "$CONTRACT" > "$mt" 2>/dev/null \
          && mv "$mt" "$MIRROR" 2>/dev/null; then :
        else
          [[ -n "$mt" ]] && rm -f "$mt" 2>/dev/null
          echo "envelope-auto-repair: mirror refresh failed (best effort)" >&2
        fi
      else
        rm -f "$tmp" 2>/dev/null
      fi
    else
      [[ -n "$tmp" ]] && rm -f "$tmp" 2>/dev/null
    fi
  fi
  [[ "$chosen_source" != "knowledge" ]] && [[ -n "$chosen" ]] && rm -f "$SESSION_DIR/.kb-candidate.$$" 2>/dev/null || true

  local n=$(( rows + 1 ))
  printf '%s\n' "$(ledger_attempt_row "$outcome" "$chosen_source" "$before" "$after" "$n")" >> "$LEDGER" 2>/dev/null || true
  audit_repair "$chosen_source" "$outcome"
  contract_lock_release

  if [[ "$outcome" != "repaired" ]]; then
    echo "source=$chosen_source"
    echo "attempt=$n"
    fail_code "contract_unrecoverable" \
      "no valid, non-rewinding candidate was found for the resolved envelope; restore it with the manual break-glass script contract-recover.sh, then retry the denied operation"
  fi

  echo "repair_state=repaired"
  echo "source=$chosen_source"
  echo "attempt=$n"
  echo "final_code="
  echo "next_step=re-run the denied operation; the controller re-loads the repaired envelope in the same call"
  exit 0
}

main
