#!/usr/bin/env bash
# user-confirm.sh — HOST-ONLY one-shot confirmation token minter.
#
# Scoped structural override (GUARD-SCOPED-OVERRIDE-DESIGN.md). Run by the
# USER on the host after the guard denied a STRUCTURAL protected write with
# WF_CONFIRMATION_REQUIRED and the user decided to approve it. The agent asks
# first (question event recorded in the session's workflow-audit.jsonl); the
# user runs this CLI with the exact target/policy/agent/session and pastes
# the minted token back to the agent. The controller verifies the token at
# write time against the ledger and still enforces the hard floor (D-12).
#
# Guarantees:
#   - Unknown policy names are refused (fail closed).
#   - Targets or policy patterns matching the hard floor are refused: a token
#     can never authorize .env, contract.json*, audit logs, scores, manifest
#     scripts, the guard plugin dir, or any session/state path.
#   - Missing/empty reason is refused; session/agent ids are validated
#     (^[A-Za-z0-9_-]{1,128}$).
#   - Token WFC1_<session>_<token_id>_<nonce>: token_id 16 hex, nonce 64 hex
#     (openssl rand). The raw nonce exists only on this stdout — the ledger
#     stores sha256(nonce) plus the token_id, nothing more.
#   - One JSONL line appended to <SESSION_DIR>/user-confirmations.jsonl under
#     the shared contract lock (lib/contract-lock.sh, same lock domain as the
#     controller), atomically staged temp+mv, prev_hash/hash chained exactly
#     like the controller audit(): hash = sha256(body without .hash).
#   - Never calls a workflow transition, never writes contract.json, never
#     touches scores or the controller audit logs (reads the audit log only
#     to bind the token to the ask event).
#
# Exit codes: 0 token minted (the token is the only stdout line); 1 refused.

set -euo pipefail
umask 077

_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$_SCRIPT_DIR/../lib"
source "$LIB_DIR/plugin-root.sh"
export _WF_SHIM_ENGINE_ROOT="$(wf_detect_engine_root)"
# shellcheck source=lib/contract-lock.sh
. "$LIB_DIR/contract-lock.sh"
# shellcheck source=lib/guard-matcher.sh
. "$LIB_DIR/guard-matcher.sh"
# shellcheck source=lib/resolve-session.sh
. "$LIB_DIR/resolve-session.sh"

die() {
  printf 'user-confirm: %s\n' "$1" >&2
  exit 1
}

usage() {
  cat >&2 <<'USAGE'
usage: user-confirm.sh --session <id> --target <path> --policy <name>
                       --agent <agent> --reason <text> [--ttl <seconds>]
  --session  workflow session slug (^[A-Za-z0-9_-]{1,128}$)
  --target   exact protected path the token authorizes
  --policy   one of: structural_rules_dir structural_docs_adr structural_memos
  --agent    agent id that will present the token
  --reason   why this override is needed (non-empty)
  --ttl      token lifetime in seconds (default 600)
USAGE
  exit 1
}

sha256_stream() {
  if command -v sha256sum >/dev/null 2>&1; then sha256sum | cut -d' ' -f1
  else shasum -a 256 2>/dev/null | cut -d' ' -f1; fi
}

SESSION="" TARGET="" POLICY="" AGENT="" REASON="" TTL="600"
while (( $# )); do
  case "$1" in
    --session) [[ $# -ge 2 ]] || usage; SESSION="$2"; shift 2 ;;
    --target)  [[ $# -ge 2 ]] || usage; TARGET="$2"; shift 2 ;;
    --policy)  [[ $# -ge 2 ]] || usage; POLICY="$2"; shift 2 ;;
    --agent)   [[ $# -ge 2 ]] || usage; AGENT="$2"; shift 2 ;;
    --reason)  [[ $# -ge 2 ]] || usage; REASON="$2"; shift 2 ;;
    --ttl)     [[ $# -ge 2 ]] || usage; TTL="$2"; shift 2 ;;
    -h|--help) usage ;;
    *) die "unknown argument: $1 (use --help)" ;;
  esac
done

# --- validity gates (all fail closed, no ledger write) ----------------------
[[ -n "$SESSION" ]] || die "--session is required"
[[ -n "$TARGET" ]] || die "--target is required"
[[ -n "$POLICY" ]] || die "--policy is required"
[[ -n "$AGENT" ]] || die "--agent is required"
[[ "$SESSION" =~ ^[A-Za-z0-9_-]{1,128}$ ]] || die "invalid session id"
[[ "$AGENT" =~ ^[A-Za-z0-9_-]{1,128}$ ]] || die "invalid agent id"
[[ "$TTL" =~ ^[1-9][0-9]*$ ]] || die "invalid --ttl (positive integer seconds)"
[[ -n "$(printf '%s' "$REASON" | tr -d '[:space:]')" ]] || die "--reason must not be empty"

command -v jq >/dev/null 2>&1 || die "jq is required"
command -v openssl >/dev/null 2>&1 || die "openssl is required"

PATTERN="$(wf_scoped_policy_pattern "$POLICY")" || die "unknown policy: $POLICY (fail closed)"
[[ -n "$PATTERN" ]] || die "unknown policy: $POLICY (fail closed)"

TARGET_CANON="$(realpath -m -- "$TARGET" 2>/dev/null)" || die "unresolvable target: $TARGET"
[[ -n "$TARGET_CANON" ]] || die "unresolvable target: $TARGET"

# Hard floor (D-12): the floor beats any policy — a structural grant whose
# target resolves onto a floor path is the abuse case and is refused.
if wf_hard_floor_match "$TARGET_CANON"; then
  die "hard floor: $TARGET_CANON is never overridable (WF_HARD_FLOOR_DENY)"
fi
# Defense in depth: if the registry ever grows a policy whose pattern lands
# on the hard floor, refuse the policy here (cwd-independent component probe).
if wf_hard_floor_match "/__wf_pattern_probe__/$PATTERN"; then
  die "hard floor: policy pattern '$PATTERN' is never overridable (WF_HARD_FLOOR_DENY)"
fi

# The target must actually sit under the granted policy pattern.
guard_is_protected_path "$TARGET_CANON" "$PATTERN" \
  || die "target $TARGET_CANON does not match policy $POLICY ($PATTERN)"

# Session envelope must exist; ledger and audit live beside the contract.
SESSION_DIR="$(wf_session_dir "$SESSION")"
[[ -f "$SESSION_DIR/contract.json" ]] || die "no contract for session '$SESSION' at $SESSION_DIR/contract.json"
LEDGER="$SESSION_DIR/user-confirmations.jsonl"
AUDIT="$SESSION_DIR/workflow-audit.jsonl"

# The ask must exist: the newest WF_CONFIRMATION_REQUIRED audit event is the
# question this token answers (fail closed when the agent never asked).
QUESTION_EVENT_ID=""
if [[ -f "$AUDIT" ]]; then
  QUESTION_EVENT_ID="$(grep -F 'WF_CONFIRMATION_REQUIRED' "$AUDIT" 2>/dev/null | tail -n 1 | jq -r '.hash // empty' 2>/dev/null)" || QUESTION_EVENT_ID=""
fi
[[ -n "$QUESTION_EVENT_ID" ]] || die "no WF_CONFIRMATION_REQUIRED audit event for session '$SESSION'; the agent must ask (question) first"

# --- mint under the shared contract lock ------------------------------------
contract_lock_acquire "$SESSION_DIR" 30 || die "could not acquire the contract lock for $SESSION_DIR"

PREV_HASH=""
if [[ -f "$LEDGER" ]]; then
  PREV_HASH="$(tail -n 1 "$LEDGER" 2>/dev/null | jq -r '.hash // empty' 2>/dev/null)" || PREV_HASH=""
fi

TOKEN_ID="$(openssl rand -hex 8)"        # 16 hex
NONCE="$(openssl rand -hex 32)"          # 64 hex — never persisted
NONCE_HASH="$(printf '%s' "$NONCE" | sha256_stream)"
# Integer epoch seconds, per GUARD-SCOPED-OVERRIDE-DESIGN (the controller
# validates issued_ts/expires_ts with ^[0-9]+$ and numeric comparison).
ISSUED_TS="$(date -u +%s)"
EXPIRES_TS="$(( ISSUED_TS + TTL ))"

BODY="$(jq -cn \
  --arg token_id "$TOKEN_ID" \
  --arg nonce_hash "$NONCE_HASH" \
  --arg policy "$POLICY" \
  --arg pattern "$PATTERN" \
  --arg target "$TARGET_CANON" \
  --arg agent "$AGENT" \
  --arg session "$SESSION" \
  --arg reason "$REASON" \
  --arg question_event_id "$QUESTION_EVENT_ID" \
  --arg issued_ts "$ISSUED_TS" \
  --arg expires_ts "$EXPIRES_TS" \
  --arg confirm_method "host_cli" \
  --arg prev_hash "$PREV_HASH" \
  '{token_id:$token_id,nonce_hash:$nonce_hash,policy:$policy,pattern:$pattern,target:$target,agent:$agent,session:$session,reason:$reason,question_event_id:$question_event_id,issued_ts:$issued_ts,expires_ts:$expires_ts,consumed:false,confirm_method:$confirm_method,prev_hash:$prev_hash}')" || { contract_lock_release; die "could not build the ledger record"; }

RECORD_HASH="$(printf '%s' "$BODY" | sha256_stream)" || { contract_lock_release; die "could not hash the ledger record"; }
LINE="$(printf '%s' "$BODY" | jq -c --arg h "$RECORD_HASH" '. + {hash:$h}')" || { contract_lock_release; die "could not serialize the ledger record"; }

# Atomic replace (temp beside the ledger, same filesystem), then release.
TMP="$(contract_lock_tmp "$LEDGER")" || { contract_lock_release; die "could not stage a temp file beside $LEDGER"; }
if [[ -f "$LEDGER" ]]; then
  cat "$LEDGER" > "$TMP" || { rm -f "$TMP"; contract_lock_release; die "could not read $LEDGER"; }
fi
printf '%s\n' "$LINE" >> "$TMP" || { rm -f "$TMP"; contract_lock_release; die "could not stage the ledger line"; }
mv -f "$TMP" "$LEDGER" || { rm -f "$TMP"; contract_lock_release; die "could not commit $LEDGER"; }
contract_lock_release

# The full token goes to stdout only. The raw nonce is in no file.
printf '%s\n' "WFC1_${SESSION}_${TOKEN_ID}_${NONCE}"
