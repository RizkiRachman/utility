#!/usr/bin/env bash
# session-isolation-guard.sh — G0: per-session envelope bootstrap guard.
#
# Resolves the OpenCode session identity, derives an isolated per-session
# directory, templates the envelope files verify-then-copy under an
# exclusive lock on the session dir, verifies the envelope parses, and
# stamps the session_bootstrap receipt into contract.json. Idempotent for
# the same session id: a rerun copies nothing and refreshes the receipt
# timestamp. A rerun under a DIFFERENT session id into an existing
# envelope is a policy refusal (exit 2): the dir belongs to another
# session and the receipt is never refreshed across sessions.
#
# G0 ordering (agent.md Session Lifecycle): isolation guard ->
# contract validation -> memory bootstrap -> everything else.
#
# Resolution (fail-closed; NO anonymous/shared fallback):
#   1. OPENCODE_SESSION_ID env is the only identity source.
#   2. When OPENCODE_SERVER_URL (or OPENCODE_API_BASE) is set, GET
#      {base}/session/<id> confirms the identity and may supply the parent
#      id (parentID metadata). An API identity mismatch is fatal; an
#      unreachable API degrades to env identity with no parent (warn).
#   3. No env session id -> exit 2.
#
# Sanitization (judge requirement): resolved ids must match
# ^[A-Za-z0-9_-]+$ (max 128 chars) and never contain "/", "..", or
# absolute paths. The session id is validated BEFORE any API use.
#
# Exit codes: 0 = ok or no-op, 1 = operational failure (lock timeout,
# missing template, write failure), 2 = policy refusal (missing identity,
# unsanitized or over-length id, orphan chain, corrupted envelope,
# envelope owned by another session — never auto-repaired).
#
# Flags:
#   --session-dir PATH  explicit session directory (env WORKFLOW_SESSION_DIR
#                       also honored; flag wins over env wins over derived)
#   --json              print only the machine-parseable receipt summary
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/lib/contract-lock.sh"
source "$SCRIPT_DIR/lib/common.sh"
source "$SCRIPT_DIR/lib/paths.sh"

usage() {
    cat <<EOF
Usage: session-isolation-guard.sh [--session-dir PATH] [--json]

Resolves the session identity, scaffolds the isolated session directory
(contract.json, contract.schema.json, state.md, rules.json - verify then
copy, never overwrite), verifies the envelope parses, and stamps the
session_bootstrap receipt.

Env:
  OPENCODE_SESSION_ID        session id (required)
  OPENCODE_PARENT_SESSION_ID optional parent id (nesting)
  OPENCODE_SERVER_URL        OpenCode API base for /session/<id> confirm
  OPENCODE_API_BASE          alias for OPENCODE_SERVER_URL
  WORKFLOW_SESSION_ROOT      session root (default: project root)
  WORKFLOW_SESSION_DIR       explicit session dir (flag --session-dir wins)
EOF
    exit 0
}

# ─── Flags ───────────────────────────────────────────────────────────────────
EXPLICIT_DIR="" JSON_MODE=0
while [[ $# -gt 0 ]]; do
    case "$1" in
        --session-dir)
            [[ $# -ge 2 && -n "${2:-}" ]] || { log_fail "--session-dir requires a value"; exit 2; }
            EXPLICIT_DIR="$2"; shift 2 ;;
        --json) JSON_MODE=1; shift ;;
        --help|-h) usage ;;
        *) log_fail "unknown arg: $1"; exit 2 ;;
    esac
done

# --json contract: print ONLY the machine-parseable receipt summary on
# stdout. Human-readable log lines move to stderr so the output always
# parses (a quoted --session-dir must not break the consumer's jq).
if [[ "$JSON_MODE" == 1 ]]; then
    log_pass() { printf '  [PASS] %s\n' "$*" >&2; }
    log_fail() { printf '  [FAIL] %s\n' "$*" >&2; }
    log_info() { printf '  [INFO] %s\n' "$*" >&2; }
    log_warn() { printf '  [WARN] %s\n' "$*" >&2; }
fi

# ─── Exit-code helper ────────────────────────────────────────────────────────
die() { local code="$1"; shift; log_fail "$*"; exit "$code"; }

summary() {
    # Machine-parseable single line (always) + JSON mode prints this only.
    # JSON mode builds the object through jq so unescaped dir values
    # (quotes, backslashes) cannot produce malformed JSON.
    local status="$1" ses="$2" parent="$3" dir="$4" copied="$5" receipt="$6"
    if [[ "$JSON_MODE" == 1 ]]; then
        jq -cn --arg status "$status" --arg ses "$ses" --arg parent "$parent" \
            --arg dir "$dir" --argjson copied "$copied" --arg receipt "$receipt" \
            '{status: $status, ses_id: $ses,
               parent_id: (if $parent == "" then null else $parent end),
               dir: $dir, files_copied: $copied, receipt: $receipt}'
    else
        printf 'SUMMARY status=%s ses_id=%s parent_id=%s dir=%s files_copied=%s receipt=%s\n' \
            "$status" "$ses" "${parent:-null}" "$dir" "${copied//[\" ]/}" "$receipt"
    fi
}

# ─── 1. Resolve + sanitize session id (BEFORE any API use) ──────────────────
SES_ID="${OPENCODE_SESSION_ID:-}"
[[ -n "$SES_ID" ]] || die 2 "session-isolation-guard: no session identity: set OPENCODE_SESSION_ID (anonymous/shared fallback is not allowed)"

# Sanitization gate runs BEFORE the id is interpolated into the API URL:
# an unsanitized id must never reach the endpoint path.
id_ok() {
    local id="$1"
    [[ -n "$id" && "$id" =~ ^[A-Za-z0-9_-]+$ && ${#id} -le 128 ]]
}
id_ok "$SES_ID" || die 2 "session-isolation-guard: unsanitized session id '${SES_ID}': must match ^[A-Za-z0-9_-]+\$ with length <= 128 (no '/', '..', absolute paths)"

API_BASE="${OPENCODE_SERVER_URL:-${OPENCODE_API_BASE:-}}"
PARENT_ID="${OPENCODE_PARENT_SESSION_ID:-}"
if [[ -n "$API_BASE" ]]; then
    if command -v curl >/dev/null 2>&1; then
        meta="$(curl -fsS --max-time 5 "${API_BASE%/}/session/${SES_ID}" 2>/dev/null || true)"
        if [[ -n "$meta" ]]; then
            api_id="$(printf '%s' "$meta" | jq -r '.id // empty' 2>/dev/null || true)"
            if [[ -z "$api_id" ]]; then
                die 2 "session-isolation-guard: API did not confirm session id ${SES_ID}"
            fi
            [[ "$api_id" == "$SES_ID" ]] || die 2 "session-isolation-guard: API session id mismatch (env=${SES_ID}, api=${api_id})"
            if [[ -z "$PARENT_ID" ]]; then
                PARENT_ID="$(printf '%s' "$meta" | jq -r '.parentID // .parent_id // empty' 2>/dev/null || true)"
            fi
        else
            log_warn "OpenCode API unreachable at ${API_BASE}; identity from env only (parent unknown)"
        fi
    else
        log_warn "curl unavailable; skipping OpenCode API confirmation"
    fi
fi

# ─── 2. Sanitize the parent id (env- or API-supplied; judge requirement) ────
if [[ -n "$PARENT_ID" ]]; then
    id_ok "$PARENT_ID" || die 2 "session-isolation-guard: unsanitized parent id '${PARENT_ID}': must match ^[A-Za-z0-9_-]+\$ with length <= 128"
fi

# ─── 3. Derive session dir ───────────────────────────────────────────────────
ROOT="${WORKFLOW_SESSION_ROOT:-$(resolve_project_root "$SCRIPT_DIR/..")/session}"
if [[ -n "$PARENT_ID" ]]; then
    DERIVED_DIR="${ROOT%/}/${PARENT_ID}/${SES_ID}"
else
    DERIVED_DIR="${ROOT%/}/${SES_ID}"
fi

if [[ -n "$EXPLICIT_DIR" ]]; then
    SESSION_DIR="$(realpath -m "$EXPLICIT_DIR")"
elif [[ -n "${WORKFLOW_SESSION_DIR:-}" ]]; then
    SESSION_DIR="$(realpath -m "$WORKFLOW_SESSION_DIR")"
else
    SESSION_DIR="$(realpath -m "$DERIVED_DIR")"
fi

# Chain validation: with a parent id the child dir must sit inside
# <root>/<parent_id> (orphan -> exit 2). Without a parent, the explicit
# override is free by design; derived paths are inside the root by
# construction.
if [[ -n "$PARENT_ID" ]]; then
    PARENT_DIR="$(realpath -m "${ROOT%/}/${PARENT_ID}")"
    # Prefix match on the slash-terminated child: the child must carry at
    # least one component below the parent (child == parent is an orphan).
    case "${SESSION_DIR%/}/" in
        "${PARENT_DIR%/}/"*) [[ "${SESSION_DIR%/}" != "${PARENT_DIR%/}" ]] || die 2 "session-isolation-guard: orphan session dir ${SESSION_DIR}: equals the parent chain dir ${PARENT_DIR}" ;;
        *) die 2 "session-isolation-guard: orphan session dir ${SESSION_DIR}: not inside parent chain ${PARENT_DIR}" ;;
    esac
fi

# ─── 4. Scaffolding (mkdir + lock + verify-then-copy) ────────────────────────
mkdir -p "$SESSION_DIR" || die 1 "session-isolation-guard: cannot create ${SESSION_DIR}"

ENGINE_CONTRACT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)/contract"
ENGINE_RULES_DIR="$(cd "$SCRIPT_DIR/.." && pwd)/rules"

# Template sources resolve against the script location so this works from
# BOTH the /opt/engine deployment and a repo checkout.
declare -a TPL_SRC=(
    "${ENGINE_CONTRACT_DIR}/contract.template.json"
    "${ENGINE_CONTRACT_DIR}/contract.schema.json"
    "${ENGINE_CONTRACT_DIR}/state.template.md"
    "${ENGINE_RULES_DIR}/rules.json"
)
declare -a TPL_DST=(
    "contract.json"
    "contract.schema.json"
    "state.md"
    "rules.json"
)

# Exclusive flock on a lockfile inside the session dir: two concurrent
# guards on the same new dir serialize; the second sees every file present
# and degrades to receipt refresh. A stalled lock is an operational failure
# (exit 1), never a silent interleave.
exec 9>"${SESSION_DIR}/.session-guard.lock"
if ! flock -w 60 9; then
    die 1 "session-isolation-guard: could not acquire the session dir lock for ${SESSION_DIR}"
fi

# Corrupted envelope check runs BEFORE any copy decision and never repairs:
# an existing contract.json that fails to parse aborts the whole bootstrap.
if [[ -f "${SESSION_DIR}/contract.json" ]]; then
    if command -v python3 >/dev/null 2>&1; then
        python3 -m json.tool "${SESSION_DIR}/contract.json" >/dev/null 2>&1 \
            || die 2 "session-isolation-guard: existing contract.json is corrupt: ${SESSION_DIR}/contract.json (never auto-repaired; run scripts/contract-recover.sh --agent <agent> --reason <reason>)"
    else
        jq -e . "${SESSION_DIR}/contract.json" >/dev/null 2>&1 \
            || die 2 "session-isolation-guard: existing contract.json is corrupt: ${SESSION_DIR}/contract.json (never auto-repaired; run scripts/contract-recover.sh --agent <agent> --reason <reason>)"
    fi
fi

# Verify-then-copy per file: present targets are left untouched; missing
# targets get an atomic copy (mktemp beside the target + mv). Presence is
# re-checked under the lock so concurrent guards cannot interleave.
declare -a COPIED=()
for i in "${!TPL_SRC[@]}"; do
    src="${TPL_SRC[$i]}"
    dst="${SESSION_DIR}/${TPL_DST[$i]}"
    if [[ -f "$dst" ]]; then
        log_info "present: ${TPL_DST[$i]} (verify-then-copy never overwrites)"
        continue
    fi
    [[ -f "$src" ]] || die 1 "session-isolation-guard: engine template missing: ${src}"
    tmp="$(mktemp "${SESSION_DIR}/.guard-copy.XXXXXX")" || die 1 "session-isolation-guard: mktemp failed in ${SESSION_DIR}"
    if ! cp "$src" "$tmp"; then
        rm -f "$tmp"
        die 1 "session-isolation-guard: template copy failed: ${src} -> ${dst}"
    fi
    if ! mv "$tmp" "$dst"; then
        rm -f "$tmp"
        die 1 "session-isolation-guard: atomic rename failed: ${tmp} -> ${dst}"
    fi
    COPIED+=("${TPL_DST[$i]}")
    log_info "copied: ${TPL_DST[$i]}"
done

# Post-copy parse proof for the fresh envelope (defensive: templates are
# parse-checked in CI; this keeps a half-written disk out of the door).
if command -v python3 >/dev/null 2>&1; then
    python3 -m json.tool "${SESSION_DIR}/contract.json" >/dev/null 2>&1 \
        || die 2 "session-isolation-guard: contract.json does not parse after scaffold: ${SESSION_DIR}/contract.json"
else
    jq -e . "${SESSION_DIR}/contract.json" >/dev/null 2>&1 \
        || die 2 "session-isolation-guard: contract.json does not parse after scaffold: ${SESSION_DIR}/contract.json"
fi

# ─── 5. Stamp the session_bootstrap receipt (idempotent) ─────────────────────
NOW="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
CONTRACT="${SESSION_DIR}/contract.json"
# An empty COPIED array must emit [], never [""] (printf on an empty
# array would feed a single empty line into the jq pipeline).
if (( ${#COPIED[@]} > 0 )); then
    copied_json="$(printf '%s\n' "${COPIED[@]}" | jq -R . 2>/dev/null | jq -s -c . 2>/dev/null || printf '[]')"
else
    copied_json="[]"
fi
engine_version="$(jq -r '.enforcement.version // "unknown"' "${ENGINE_RULES_DIR}/rules.json" 2>/dev/null || echo "unknown")"

if jq -e '.session_bootstrap.ses_id' "$CONTRACT" >/dev/null 2>&1; then
    existing_ses="$(jq -r '.session_bootstrap.ses_id // empty' "$CONTRACT" 2>/dev/null || echo "")"
    if [[ "$existing_ses" != "$SES_ID" ]]; then
        # Fail-closed ownership conflict: the envelope was bootstrapped by a
        # different session id. Never silently refresh the receipt - the dir
        # belongs to another session.
        die 2 "session-isolation-guard: envelope ${CONTRACT} belongs to session '${existing_ses}', not '${SES_ID}' (ownership conflict; receipt never refreshed across sessions)"
    fi
    contract_lock_acquire "$SESSION_DIR" 30 || die 1 "session-isolation-guard: contract lock timeout"
    tmp="$(mktemp "${SESSION_DIR}/.guard-receipt.XXXXXX")" || die 1 "session-isolation-guard: mktemp failed"
    if ! jq --arg at "$NOW" --arg ses "$SES_ID" '.session_bootstrap.at = $at | .session.task_id = (if (.session.task_id // "") == "" then $ses else .session.task_id end)' "$CONTRACT" > "$tmp" 2>/dev/null; then
        rm -f "$tmp"; die 1 "session-isolation-guard: receipt refresh failed for ${CONTRACT}"
    fi
    mv "$tmp" "$CONTRACT" || { rm -f "$tmp"; contract_lock_release; die 1 "session-isolation-guard: receipt refresh rename failed"; }
    contract_lock_release
    RECEIPT="updated"
    log_info "receipt refreshed (at=${NOW}) — idempotent rerun"
else
    contract_lock_acquire "$SESSION_DIR" 30 || die 1 "session-isolation-guard: contract lock timeout"
    tmp="$(mktemp "${SESSION_DIR}/.guard-receipt.XXXXXX")" || die 1 "session-isolation-guard: mktemp failed"
    if ! jq --arg at "$NOW" --arg ses "$SES_ID" --arg parent "${PARENT_ID:-}" \
           --arg dir "$SESSION_DIR" --arg ver "$engine_version" --argjson copied "$copied_json" \
           '.session_bootstrap = {at: $at, ses_id: $ses,
                                  parent_id: (if $parent == "" then null else $parent end),
                                  dir: $dir, files_copied: $copied,
                                  engine_version: $ver}
     | .session.task_id = (if (.session.task_id // "") == "" then $ses else .session.task_id end)' \
           "$CONTRACT" > "$tmp" 2>/dev/null; then
        rm -f "$tmp"; die 1 "session-isolation-guard: receipt stamp failed for ${CONTRACT}"
    fi
    mv "$tmp" "$CONTRACT" || { rm -f "$tmp"; contract_lock_release; die 1 "session-isolation-guard: receipt stamp rename failed"; }
    contract_lock_release
    RECEIPT="stamped"
    log_info "receipt stamped (ses_id=${SES_ID})"
fi

flock -u 9 2>/dev/null || true

if [[ -n "$PARENT_ID" ]]; then
    summary ok "$SES_ID" "$PARENT_ID" "$SESSION_DIR" "$copied_json" "$RECEIPT"
else
    summary ok "$SES_ID" "" "$SESSION_DIR" "$copied_json" "$RECEIPT"
fi
log_pass "session isolation guard complete (${SESSION_DIR})"
exit 0
