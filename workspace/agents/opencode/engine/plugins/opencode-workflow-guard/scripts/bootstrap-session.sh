#!/usr/bin/env bash
# bootstrap-session.sh — R7: ONE script, ONE call, ONE receipt chain.
#
# Replaces the multi-step bootstrap every agent had to assemble by hand
# (identity -> isolation guard -> contract scaffold -> session_bootstrap
# receipt -> memory_bootstrap receipt), in the only order G0 admits:
#
#   1. identity           OPENCODE_SESSION_ID, sanitized (fail closed, no
#                         anonymous/shared fallback)
#   2. isolation guard    scripts/session-isolation-guard.sh --json
#                         (scaffolds sandbox + per-session envelope from
#                         templates verify-then-copy, stamps session_bootstrap)
#   3. contract check     the resolved contract parses as JSON
#   4. memory bootstrap   --memory-bootstrap stamps governance.memory_bootstrap
#                         through scripts/record-evidence.sh --file <contract>
#                         (the sanctioned setter) when it is still empty
#
# Idempotent: a rerun copies nothing, never overwrites the envelope, and never
# re-stamps a non-empty memory_bootstrap receipt. Safe to call at any state.
#
# Every failure prints a structured recovery payload (R4):
#   WF_DENIAL: {"missing": "...", "fix_command": "...", "recoverable": true}
#
# Usage:
#   bootstrap-session.sh [--json] [--memory-bootstrap] [--session-dir PATH]
#                        [--quiet]
#
# Exit codes: 0 = bootstrapped (or already bootstrapped), 1 = operational
# failure, 2 = policy refusal (missing/unsanitized identity, envelope owned by
# another session, unreadable template).
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/../lib/plugin-root.sh"
ENGINE_ROOT="$(wf_detect_engine_root)"
export _WF_SHIM_ENGINE_ROOT="$ENGINE_ROOT"
# shellcheck source=lib/session-chain.sh
source "$SCRIPT_DIR/../lib/session-chain.sh"
GUARD="$SCRIPT_DIR/session-isolation-guard.sh"
RECORD="$SCRIPT_DIR/record-evidence.sh"

JSON_MODE=0
MEMORY_BOOTSTRAP=0
QUIET=0
SESSION_DIR_ARG=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --json) JSON_MODE=1; shift ;;
    --memory-bootstrap) MEMORY_BOOTSTRAP=1; shift ;;
    --session-dir) [[ $# -ge 2 && -n "${2:-}" ]] || { echo "bootstrap-session.sh: --session-dir requires a value" >&2; exit 2; }; SESSION_DIR_ARG="$2"; shift 2 ;;
    --quiet) QUIET=1; shift ;;
    --help|-h) sed -n '2,33p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "bootstrap-session.sh: unknown argument $1" >&2; exit 2 ;;
  esac
done

say() { [[ "$QUIET" == 1 ]] || printf '%s\n' "$*" >&2; }

# deny MISSING FIX_COMMAND CODE [RECOVERABLE]
deny() {
  local missing="$1" fix="$2" code="$3" revert="${4:-true}"
  jq -cn --arg missing "$missing" --arg fix "$fix" --arg code "$code" --argjson revert "$revert" \
    '{missing:$missing, fix_command:$fix, recoverable:$revert, reason_code:$code}' 2>/dev/null \
    | sed 's/^/WF_DENIAL: /' >&2 \
    || printf 'WF_DENIAL: {"missing":"%s","fix_command":"%s","recoverable":%s}\n' "$missing" "$fix" "$revert" >&2
  exit 2
}

# ─── 1. Identity ────────────────────────────────────────────────────────────
SES_ID="${OPENCODE_SESSION_ID:-}"
if ! wf_chain_id_ok "$SES_ID"; then
  deny "session_identity" \
    "call get_session_id first; the host must expose OPENCODE_SESSION_ID (^[A-Za-z0-9_-]+\$, <=128)" \
    WF_SESSION_IDENTITY_MISSING
fi

# ─── 2. Isolation guard: sandbox + envelope + session_bootstrap receipt ─────
GUARD_ARGS=(--json)
[[ -n "$SESSION_DIR_ARG" ]] && GUARD_ARGS+=(--session-dir "$SESSION_DIR_ARG")
guard_err="$(mktemp "${TMPDIR:-/tmp}/bootstrap-guard.XXXXXX")"
guard_out="$(bash "$GUARD" "${GUARD_ARGS[@]}" 2>"$guard_err")"
guard_rc=$?
if [[ $guard_rc -ne 0 || -z "$guard_out" ]]; then
  # The guard's own stderr carries the precise reason (ownership conflict,
  # orphan chain, template missing). Surface it verbatim, never truncate it
  # into an opaque "unable to stamp" message.
  detail="$(tail -n 3 "$guard_err" 2>/dev/null | tr '\n' ' ')"
  rm -f "$guard_err" 2>/dev/null || true
  deny "session_envelope" \
    "bash $SCRIPT_DIR/session-isolation-guard.sh --json  # then re-run bootstrap-session.sh" \
    "WF_SESSION_ENVELOPE_FAILED($guard_rc): ${detail:-no detail}"
fi
rm -f "$guard_err" 2>/dev/null || true

SESSION_DIR_RESOLVED="$(printf '%s' "$guard_out" | jq -r '.dir // empty' 2>/dev/null)"
SANDBOX_DIR="$(printf '%s' "$guard_out" | jq -r '.sandbox_dir // empty' 2>/dev/null)"
PARENT_ID="$(printf '%s' "$guard_out" | jq -r '.parent_id // empty' 2>/dev/null)"
FILES_COPIED="$(printf '%s' "$guard_out" | jq -c '.files_copied // []' 2>/dev/null)"
CANONICAL_DIR="$(printf '%s' "$guard_out" | jq -r '.canonical_dir // empty' 2>/dev/null)"

# ─── 3. Contract check ──────────────────────────────────────────────────────
if [[ -n "$SESSION_DIR_RESOLVED" ]]; then
  CONTRACT="${SESSION_DIR_RESOLVED%/}/contract.json"
else
  CONTRACT="$(resolve_session_contract "$ENGINE_ROOT")"
fi
[[ -f "$CONTRACT" ]] || deny "contract" \
  "bash $SCRIPT_DIR/bootstrap-session.sh --json  # then bash $SCRIPT_DIR/contract-recover.sh --agent <agent> --reason contract_missing --contract $CONTRACT" \
  WF_CONTRACT_MISSING
jq -e 'type == "object"' "$CONTRACT" >/dev/null 2>&1 || deny "contract_json" \
  "bash $SCRIPT_DIR/contract-restart.sh --agent <agent> --reason contract_unparsed --contract $CONTRACT" \
  WF_CONTRACT_UNPARSED

STATE="$(jq -r '.state // "INIT"' "$CONTRACT" 2>/dev/null || echo INIT)"
RECEIPT_SESSION="$(jq -r '.session_bootstrap.ses_id // empty' "$CONTRACT" 2>/dev/null)"

# ─── 4. Memory bootstrap receipt (sanctioned setter) ────────────────────────
MEMORY_NOW="$(jq -r '.governance.memory_bootstrap.at // empty' "$CONTRACT" 2>/dev/null)"
if [[ "$MEMORY_BOOTSTRAP" == 1 && -z "$MEMORY_NOW" && -f "$RECORD" ]]; then
  if ! bash "$RECORD" --memory-bootstrap --file "$CONTRACT" >/dev/null 2>&1; then
    deny "memory_bootstrap_receipt" \
      "bash $RECORD --memory-bootstrap --file $CONTRACT" \
      WF_MEMORY_BOOTSTRAP_FAILED
  fi
  MEMORY_NOW="$(jq -r '.governance.memory_bootstrap.at // empty' "$CONTRACT" 2>/dev/null)"
fi

# ─── 5. Summary ─────────────────────────────────────────────────────────────
SUMMARY="$(jq -cn \
  --arg ses "$SES_ID" --arg parent "$PARENT_ID" --arg dir "${SESSION_DIR_RESOLVED:-}" \
  --arg sandbox "$SANDBOX_DIR" --arg contract "$CONTRACT" --arg state "$STATE" \
  --arg canonical "$CANONICAL_DIR" --arg receipt "$RECEIPT_SESSION" \
  --arg memory_at "$MEMORY_NOW" --argjson copied "${FILES_COPIED:-[]}" \
  '{ok:true, ses_id:$ses, parent_id:(if $parent == "" then null else $parent end),
    session_dir:$dir, sandbox_dir:$sandbox, contract:$contract, state:$state,
    canonical_dir:(if $canonical == "" then null else $canonical end),
    files_copied:$copied,
    receipts:{session_bootstrap:($receipt != "" and $receipt == $ses),
              memory_bootstrap:($memory_at != ""),
              memory_bootstrap_at:$memory_at}}' 2>/dev/null)"

if [[ "$JSON_MODE" == 1 ]]; then
  printf '%s\n' "$SUMMARY"
else
  say "bootstrap ok: ses_id=$SES_ID state=$STATE contract=$CONTRACT"
  say "sandbox=$SANDBOX_DIR"
fi
exit 0
