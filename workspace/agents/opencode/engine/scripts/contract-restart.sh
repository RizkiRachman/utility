#!/usr/bin/env bash
# =============================================================================
# contract-restart.sh — last-line envelope recovery for a schema-invalid or
# unparseable contract.
#
# Recovery order:
#   1. Parseable BLOCKED envelope: refused (exit 3) — BLOCKED is never
#      silently rewound; leaving that state requires a manual override.
#   2. Healthy envelope (parses to a known state): nothing to do (exit 0,
#      action=none).
#   3. Restart cap (restart-counter.json count >= WORKFLOW_RESTART_LIMIT,
#      default 3): envelope left untouched (exit 4, code restart_limit).
#   4. Snapshot-first restore: the newest snapshot that parses, carries a known
#      state, AND satisfies the contract schema (with the effective service
#      score threshold) is restored — contract.json.prev, contract.mirror.json,
#      archive/*/contract.json, .session/*/tasks/*/contract.json. A merely
#      parseable but schema-invalid snapshot (e.g. score.combined=0 at a
#      *_SCORED state) is skipped so recovery cannot loop on the same defect.
#   5. Template restart: no valid snapshot — restart from
#      contract/contract.template.json at INIT, preserving session.task_id,
#      session_bootstrap.ses_id, and service_type extracted from the torn
#      envelope.
#
# transition.sh remains the ONLY writer for state transitions on a parseable
# contract. This script only touches envelopes transition.sh cannot operate
# on (torn/unparseable/invalid-state), and never rewinds BLOCKED.
#
# Exit codes:
#   0 = recovery applied or envelope already healthy (directive JSON on stdout)
#   1 = internal error while writing the envelope
#   2 = no recovery source (template missing or unparseable)
#   3 = refused: envelope is parseable BLOCKED (no silent rewind)
#   4 = refused: restart cap reached (code restart_limit)
#   5 = usage error / jq missing
# =============================================================================
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/lib/contract-lock.sh"

STATES=" INIT PLAN PLAN_SCORED EXECUTE EXECUTE_SCORED REVIEW REVIEW_SCORED COMPLETE BLOCKED "

usage() {
    cat <<EOF
Usage: $(basename "$0") [--contract PATH] [--agent NAME] [--reason TEXT]
                       [--restart-limit N] [--check]

Options:
  --contract PATH     Envelope to recover (default: \$CONTRACT_FILE, else
                      \$WORKFLOW_SESSION_DIR/contract.json, else ./session/contract.json)
  --agent NAME        Agent identity recorded in the audit line (default: guard)
  --reason TEXT       Why recovery is running (default: envelope-restart)
  --restart-limit N   Cap before refusing (default: \$WORKFLOW_RESTART_LIMIT, else 3)
  --check             Report the recovery decision without writing

Exit codes: 0 ok | 1 write error | 2 no source | 3 BLOCKED no-rewind
            4 restart cap | 5 usage
EOF
    exit 5
}

CONTRACT="${CONTRACT_FILE:-}"
AGENT="guard"
REASON="envelope-restart"
LIMIT="${WORKFLOW_RESTART_LIMIT:-3}"
CHECK=false

while [[ $# -gt 0 ]]; do
    case "$1" in
        --contract) CONTRACT="$2"; shift 2 ;;
        --agent) AGENT="$2"; shift 2 ;;
        --reason) REASON="$2"; shift 2 ;;
        --restart-limit) LIMIT="$2"; shift 2 ;;
        --check) CHECK=true; shift ;;
        --help|-h) usage ;;
        *) echo "contract-restart.sh: unknown arg $1" >&2; usage ;;
    esac
done

if [[ -z "$CONTRACT" ]]; then
    if [[ -n "${WORKFLOW_SESSION_DIR:-}" ]]; then
        CONTRACT="${WORKFLOW_SESSION_DIR}/contract.json"
    else
        CONTRACT="$(pwd)/session/contract.json"
    fi
fi
[[ "$LIMIT" =~ ^[1-9][0-9]*$ ]] || usage
command -v jq >/dev/null 2>&1 || { echo "contract-restart.sh: jq is required" >&2; exit 5; }

SESSION_DIR="$(dirname "$CONTRACT")"
AUDIT="${AUDIT_FILE:-$SESSION_DIR/workflow-audit.jsonl}"
COUNTER="$SESSION_DIR/restart-counter.json"
TEMPLATE="$SCRIPT_DIR/../contract/contract.template.json"
SCHEMA="$SCRIPT_DIR/../contract/contract.schema.json"
RULES="$SCRIPT_DIR/../rules/rules.json"

directive() {
    jq -cn --arg action "$1" --arg code "$2" --arg source "$3" --arg detail "$4" \
        '{action:$action, code:$code, source:$source, detail:$detail}'
}

audit_line() {
    printf '%s\n' "$(jq -cn --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
        --arg ag "$AGENT" --arg rs "$REASON" --arg op "$1" --arg st "$2" \
        --arg src "$3" --arg dt "$4" \
        '{ts:$ts,op:$op,status:$st,agent:$ag,reason:$rs,source:$src,detail:$dt}')" \
        >> "$AUDIT" 2>/dev/null || true
}

# state_of FILE — the envelope state if it parses to a known state, else INVALID.
state_of() {
    local s
    s=$(jq -r '.state // "INVALID"' "$1" 2>/dev/null) || s="INVALID"
    [[ "$STATES" == *" $s "* ]] || s="INVALID"
    printf '%s' "$s"
}

# schema_valid FILE — true when FILE satisfies the contract schema using the
# effective per-service score threshold from rules.json (the schema hardcodes
# 70 as a floor). Degrades to true when Python/jsonschema is unavailable so
# recovery stays best-effort rather than refusing every snapshot. Legacy and
# minimal fixtures without a score block are accepted unchanged: the defect
# this guard targets is an explicit score that fails its state's score gate.
schema_valid() {
    local f="$1"
    jq -e 'has("score")' "$f" >/dev/null 2>&1 || return 0
    command -v python3 >/dev/null 2>&1 || return 0
    python3 -c 'import jsonschema' >/dev/null 2>&1 || return 0
    if python3 - "$f" "$SCHEMA" "$RULES" >/dev/null 2>&1 <<'PY'
import json, sys
from jsonschema import Draft202012Validator, FormatChecker
try:
    contract = json.load(open(sys.argv[1]))
    schema = json.load(open(sys.argv[2]))
    try:
        rules = json.load(open(sys.argv[3]))
        st = contract.get('service_type')
        thr = rules.get('service_type_rules', {}).get(st, {}).get('score_threshold', 70)
        if not isinstance(thr, int) or isinstance(thr, bool) or thr < 0 or thr > 100:
            thr = 70
        for clause in schema.get('allOf', []):
            gate = clause.get('then', {}).get('properties', {}).get('score', {}).get('properties', {}).get('combined', {})
            if 'minimum' in gate:
                gate['minimum'] = thr
    except Exception:
        pass
    errors = list(Draft202012Validator(schema, format_checker=FormatChecker()).iter_errors(contract))
    sys.exit(0 if not errors else 1)
except Exception:
    sys.exit(1)
PY
    then
        return 0
    fi
    return 1
}

CUR_STATE=$(state_of "$CONTRACT")

# 1. Parseable BLOCKED: healthy state, never rewound.
if [[ "$CUR_STATE" == "BLOCKED" ]]; then
    audit_line contract_restart refused "live-envelope" "BLOCKED is never silently rewound"
    directive blocked_no_rewind contract_restart "live-envelope" \
        "envelope is parseable BLOCKED; manual override required to leave that state"
    exit 3
fi

# 2. Healthy envelope: nothing to do.
if [[ "$CUR_STATE" != "INVALID" ]]; then
    directive none contract_restart "live-envelope" "envelope parses with state $CUR_STATE"
    exit 0
fi

# 3. Restart cap.
COUNT=0
if [[ -f "$COUNTER" ]]; then
    COUNT=$(jq -r '.count // 0' "$COUNTER" 2>/dev/null) || COUNT=0
fi
[[ "$COUNT" =~ ^[0-9]+$ ]] || COUNT=0
if (( COUNT >= LIMIT )); then
    audit_line contract_restart refused "restart-counter" "cap $LIMIT reached"
    directive restart_limit restart_limit "restart-counter" \
        "restart cap $LIMIT reached (count=$COUNT); envelope left untouched"
    exit 4
fi

# 4. Snapshot candidates (newest mtime wins), mirroring contract-recover.sh:
#    parseable, known state, and — when a ses_id hint survives in the torn
#    envelope — matching the owning session.
HINT_SES=""
if [[ -f "$CONTRACT" ]]; then
    HINT_SES=$(grep -aoE '"ses_id"[[:space:]]*:[[:space:]]*"[A-Za-z0-9_-]+"' "$CONTRACT" 2>/dev/null | head -1 | grep -oE '[A-Za-z0-9_-]+"$' | tr -d '"' || true)
fi
if [[ -n "${OPENCODE_SESSION_ID:-}" && "$OPENCODE_SESSION_ID" =~ ^[A-Za-z0-9_-]+$ ]]; then
    HINT_SES="$OPENCODE_SESSION_ID"
fi

SRC=""
SRC_MTIME=0
consider() {
    local f="$1" sid="" s="" m
    [[ -f "$f" ]] || return 0
    jq -e . "$f" >/dev/null 2>&1 || return 0
    s=$(state_of "$f")
    [[ "$s" != "INVALID" ]] || return 0
    schema_valid "$f" || return 0
    if [[ -n "$HINT_SES" ]]; then
        sid=$(jq -r '.session_bootstrap.ses_id // empty' "$f" 2>/dev/null || echo "")
        [[ -z "$sid" || "$sid" == "$HINT_SES" ]] || return 0
    fi
    m=$(stat -c %Y "$f" 2>/dev/null || echo 0)
    if (( m >= SRC_MTIME )); then SRC="$f"; SRC_MTIME="$m"; fi
    return 0
}
consider "${CONTRACT}.prev"
consider "$SESSION_DIR/contract.mirror.json"
while IFS= read -r -d '' f; do consider "$f"; done < <(find "$SESSION_DIR/archive" "$SESSION_DIR/.session" -name contract.json -type f -print0 2>/dev/null)

ACTION=""
if [[ -n "$SRC" ]]; then
    ACTION="restored"
else
    # 5. Template restart — the template itself must be parseable.
    if ! jq -e . "$TEMPLATE" >/dev/null 2>&1; then
        echo "contract-restart.sh: no valid snapshot and template unusable: $TEMPLATE" >&2
        exit 2
    fi
    ACTION="restart_init"
    SRC="$TEMPLATE"
fi

if $CHECK; then
    directive "would_$ACTION" contract_restart "$SRC" "check-only: no write performed"
    exit 0
fi

BEFORE=$(sha256sum "$CONTRACT" 2>/dev/null | cut -d' ' -f1)
BEFORE="${BEFORE:-missing}"

contract_lock_acquire "$SESSION_DIR" 30 || { echo "contract-restart.sh: lock timeout" >&2; exit 1; }
TMP="$(contract_lock_tmp "$CONTRACT")" || { contract_lock_release; echo "contract-restart.sh: mktemp failed" >&2; exit 1; }

if [[ "$ACTION" == "restored" ]]; then
    if ! jq '.' "$SRC" > "$TMP" 2>/dev/null || ! jq -e . "$TMP" >/dev/null 2>&1 || ! mv "$TMP" "$CONTRACT"; then
        rm -f "$TMP" 2>/dev/null || true
        contract_lock_release
        echo "contract-restart.sh: restore failed from $SRC" >&2
        exit 1
    fi
else
    # Identity preservation: the torn envelope may still yield identity
    # fragments via grep even though jq cannot parse it.
    TASK_ID=""
    SVC=""
    if [[ -f "$CONTRACT" ]]; then
        TASK_ID=$(grep -aoE '"task_id"[[:space:]]*:[[:space:]]*"[^"]*"' "$CONTRACT" 2>/dev/null | head -1 | sed -E 's/.*:[[:space:]]*"([^"]*)"$/\1/' || true)
        SVC=$(grep -aoE '"service_type"[[:space:]]*:[[:space:]]*"[^"]*"' "$CONTRACT" 2>/dev/null | head -1 | sed -E 's/.*:[[:space:]]*"([^"]*)"$/\1/' || true)
    fi
    if ! jq '.' "$TEMPLATE" > "$TMP" 2>/dev/null \
       || ! jq --arg tid "$TASK_ID" --arg sid "$HINT_SES" --arg svc "$SVC" '
            (if $tid != "" then .session.task_id = $tid else . end)
            | (if $sid != "" then .session_bootstrap.ses_id = $sid else . end)
            | (if $svc != "" then .service_type = $svc else . end)' "$TMP" > "$TMP.new" 2>/dev/null \
       || ! mv "$TMP.new" "$TMP" \
       || ! jq -e . "$TMP" >/dev/null 2>&1 \
       || ! mv "$TMP" "$CONTRACT"; then
        rm -f "$TMP" "$TMP.new" 2>/dev/null || true
        contract_lock_release
        echo "contract-restart.sh: template restart failed" >&2
        exit 1
    fi
fi
contract_lock_release

# Bounded-restart bookkeeping (atomic best effort).
NCOUNT=$((COUNT + 1))
CTMP="${COUNTER}.tmp.$$"
if jq -cn --argjson n "$NCOUNT" --arg src "$SRC" --arg act "$ACTION" \
        --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
        '{count:$n,last_at:$ts,last_source:$src,last_action:$act}' > "$CTMP" 2>/dev/null \
   && mv "$CTMP" "$COUNTER"; then :; else
    rm -f "$CTMP" 2>/dev/null || true
fi

AFTER=$(sha256sum "$CONTRACT" 2>/dev/null | cut -d' ' -f1)
audit_line contract_restart allow "$SRC" "$ACTION (sha_before=$BEFORE sha_after=$AFTER)"
directive "$ACTION" contract_restart "$SRC" "restart $NCOUNT/$LIMIT (sha_after=$AFTER)"
exit 0
