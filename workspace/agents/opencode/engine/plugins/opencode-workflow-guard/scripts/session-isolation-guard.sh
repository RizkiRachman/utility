#!/usr/bin/env bash
# session-isolation-guard.sh — G0: per-session envelope bootstrap guard.
#
# Resolves the OpenCode session identity, derives an isolated per-session
# directory, bootstraps the parent envelope when nested, templates envelope
# files verify-then-copy under exclusive locks, verifies the envelopes parse,
# and stamps session_bootstrap receipts. Idempotent for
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
source "$SCRIPT_DIR/../lib/plugin-root.sh"
ENGINE_ROOT="$(wf_detect_engine_root)"
export _WF_SHIM_ENGINE_ROOT="$ENGINE_ROOT"
source "$SCRIPT_DIR/../lib/contract-lock.sh"
source "$SCRIPT_DIR/../lib/common.sh"
source "$SCRIPT_DIR/../lib/paths.sh"
source "$SCRIPT_DIR/../api.sh"

usage() {
    cat <<EOF
Usage: session-isolation-guard.sh [--session-dir PATH] [--json]

Resolves the session identity, prepares its sandbox directory and isolated
session envelope (verify then copy, never overwrite), verifies the envelope
parses, and stamps the session_bootstrap receipt.

Env:
  OPENCODE_SESSION_ID        session id (required)
  OPENCODE_PARENT_SESSION_ID optional parent id (nesting)
  OPENCODE_SERVER_URL        OpenCode API base for /session/<id> confirm
  OPENCODE_API_BASE          alias for OPENCODE_SERVER_URL
  OPENCODE_WORKSPACE         sandbox root (session folder is created directly beneath it)
  OPENCODE_SANDBOX_ROOT      explicit sandbox root
  WORKFLOW_SESSION_ROOT      session root (default: project root)
  WORKFLOW_SESSION_DIR       explicit session dir (flag --session-dir wins)
EOF
    exit 0
}

# ─── Flags ───────────────────────────────────────────────────────────────────
EXPLICIT_DIR="" JSON_MODE=0 SANDBOX_DIR=""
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
    local canonical="${7:-}" canonical_status="${8:-}"
    if [[ "$JSON_MODE" == 1 ]]; then
        jq -cn --arg status "$status" --arg ses "$ses" --arg parent "$parent" \
            --arg dir "$dir" --argjson copied "$copied" --arg receipt "$receipt" \
            --arg sandbox "$SANDBOX_DIR" --arg canonical "$canonical" --arg canonical_status "$canonical_status" \
            '{status: $status, ses_id: $ses,
               parent_id: (if $parent == "" then null else $parent end),
               dir: $dir, sandbox_dir: $sandbox, files_copied: $copied, receipt: $receipt,
               canonical_dir: (if $canonical == "" then null else $canonical end),
               canonical_status: (if $canonical_status == "" then null else $canonical_status end)}'
    else
        printf 'SUMMARY status=%s ses_id=%s parent_id=%s dir=%s sandbox_dir=%s files_copied=%s receipt=%s canonical_dir=%s canonical_status=%s\n' \
            "$status" "$ses" "${parent:-null}" "$dir" "$SANDBOX_DIR" \
            "${copied//[\" ]/}" "$receipt" "${canonical:-none}" "${canonical_status:-none}"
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

canonical_path() {
    local path="$1"
    if command -v python3 >/dev/null 2>&1; then
        python3 - "$path" <<'PY'
import os
import sys
print(os.path.abspath(os.path.normpath(sys.argv[1])))
PY
    else
        printf '%s\n' "$path"
    fi
}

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
ROOT="${WORKFLOW_SESSION_ROOT:-$(resolve_project_root "$ENGINE_ROOT")/session}"
if [[ -n "$PARENT_ID" ]]; then
    DERIVED_DIR="${ROOT%/}/${PARENT_ID}/${SES_ID}"
else
    DERIVED_DIR="${ROOT%/}/${SES_ID}"
fi

if [[ -n "$EXPLICIT_DIR" ]]; then
    SESSION_DIR="$(canonical_path "$EXPLICIT_DIR")"
elif [[ -n "${WORKFLOW_SESSION_DIR:-}" ]]; then
    SESSION_DIR="$(canonical_path "$WORKFLOW_SESSION_DIR")"
else
    SESSION_DIR="$(canonical_path "$DERIVED_DIR")"
fi

# Chain validation: with a parent id the child dir must sit inside
# <root>/<parent_id> (orphan -> exit 2). Without a parent, the explicit
# override is free by design; derived paths are inside the root by
# construction.
if [[ -n "$PARENT_ID" ]]; then
    PARENT_DIR="$(canonical_path "${ROOT%/}/${PARENT_ID}")"
    # Prefix match on the slash-terminated child: the child must carry at
    # least one component below the parent (child == parent is an orphan).
    case "${SESSION_DIR%/}/" in
        "${PARENT_DIR%/}/"*) [[ "${SESSION_DIR%/}" != "${PARENT_DIR%/}" ]] || die 2 "session-isolation-guard: orphan session dir ${SESSION_DIR}: equals the parent chain dir ${PARENT_DIR}" ;;
        *) die 2 "session-isolation-guard: orphan session dir ${SESSION_DIR}: not inside parent chain ${PARENT_DIR}" ;;
    esac
fi

# A child envelope is only valid when its parent envelope also exists.
# Explicitly target the parent directory so this nested bootstrap cannot
# inherit the child's runtime identity or create a second canonical layout.
update_session_metadata() {
    local dir="$1" ses="$2" role="$3" parent="${4:-}" child="${5:-}"
    local contract="${dir}/contract.json" tmp
    contract_lock_acquire "$dir" 30 || die 1 "session-isolation-guard: contract lock timeout for ${contract}"
    tmp="$(mktemp "${dir}/.guard-session.XXXXXX")" || {
        contract_lock_release
        die 1 "session-isolation-guard: mktemp failed for ${contract}"
    }
    if ! jq --arg ses "$ses" --arg role "$role" --arg parent "$parent" --arg child "$child" '
        .session.session_id = $ses
        | .session.session_type = (
            if ((.session.children // []) | length) > 0 then "parent" else $role end
          )
        | .session.parent_id = (if $parent == "" then null else $parent end)
        | if $role == "parent" then
            .session.children = (
                (.session.children // []) as $children
                | if $child == "" or ($children | index($child)) != null
                  then $children else $children + [$child] end
              )
          else . end
    ' "$contract" > "$tmp" 2>/dev/null; then
        rm -f "$tmp"
        contract_lock_release
        die 1 "session-isolation-guard: session metadata update failed for ${contract}"
    fi
    if ! mv "$tmp" "$contract"; then
        rm -f "$tmp"
        contract_lock_release
        die 1 "session-isolation-guard: session metadata rename failed for ${contract}"
    fi
    contract_lock_release
}

if [[ -n "$PARENT_ID" ]]; then
    if parent_out=$(env OPENCODE_SESSION_ID="$PARENT_ID" OPENCODE_PARENT_SESSION_ID= \
        OPENCODE_SERVER_URL= OPENCODE_API_BASE= WORKFLOW_SESSION_ROOT="$ROOT" \
        WORKFLOW_SESSION_DIR= bash "$SCRIPT_DIR/session-isolation-guard.sh" \
        --session-dir "$PARENT_DIR" --json 2>&1); then
        update_session_metadata "$PARENT_DIR" "$PARENT_ID" parent
    else
        parent_rc=$?
        die "$parent_rc" "session-isolation-guard: parent envelope bootstrap failed: ${parent_out}"
    fi
fi

# ─── 4. Prepare the session-owned sandbox before project work ────────────────
# The runtime workspace is already the sandbox root. Create <root>/<ses_id>
# (or <root>/<parent_id>/<ses_id> for a child) here so agents never need a
# separate mkdir or a second sandbox level during INIT.
SANDBOX_GUARD="$ENGINE_ROOT/scripts/sandbox-guard.sh"
SANDBOX_ROOT="${OPENCODE_WORKSPACE:-${OPENCODE_SANDBOX_ROOT:-${WORKFLOW_SANDBOX_ROOT:-}}}"
if [[ -z "$SANDBOX_ROOT" ]]; then
    PROJECT_ROOT="$(resolve_project_root "$ENGINE_ROOT")"
    if [[ -d "$PROJECT_ROOT/workspace/sandbox" ]]; then
        SANDBOX_ROOT="$PROJECT_ROOT/workspace/sandbox"
    elif [[ -d "$PROJECT_ROOT/sandbox" ]]; then
        SANDBOX_ROOT="$PROJECT_ROOT/sandbox"
    else
        # Default when the user defined no env var and mounted no volume:
        # the OpenCode data directory.
        SANDBOX_ROOT="${XDG_DATA_HOME:-${HOME:-/home/node}/.local/share}/opencode/workspace"
    fi
fi
[[ -f "$SANDBOX_GUARD" ]] || die 1 "session-isolation-guard: sandbox guard missing: $SANDBOX_GUARD"
if sandbox_result=$(env OPENCODE_SESSION_ID="$SES_ID" OPENCODE_PARENT_SESSION_ID="$PARENT_ID" \
    WORKFLOW_SESSION_ROOT="$ROOT" WORKFLOW_SANDBOX_ROOT="$SANDBOX_ROOT" \
    bash "$SANDBOX_GUARD" session --json 2>&1); then
    SANDBOX_DIR="$(printf '%s' "$sandbox_result" | jq -r '.dir // empty' 2>/dev/null)"
    [[ -n "$SANDBOX_DIR" ]] || die 1 "session-isolation-guard: sandbox guard returned no session directory: $sandbox_result"
    export OPENCODE_SANDBOX_DIR="$SANDBOX_DIR"
else
    sandbox_rc=$?
    die "$sandbox_rc" "session-isolation-guard: sandbox workspace bootstrap failed: $sandbox_result"
fi

# ─── 5. Envelope scaffolding (mkdir + lock + verify-then-copy) ───────────────
mkdir -p "$SESSION_DIR" || die 1 "session-isolation-guard: cannot create ${SESSION_DIR}"

ENGINE_CONTRACT_DIR="$(wf_contract_dir)"
ENGINE_RULES_DIR="$(wf_rules_dir)"

# Template sources resolve against the script location so this works from
# BOTH the /opt/engine deployment and a repo checkout.
declare -a TPL_SRC=(
    "${ENGINE_CONTRACT_DIR}/contract.template.json"
    "${ENGINE_CONTRACT_DIR}/contract.schema.json"
    "${ENGINE_CONTRACT_DIR}/state.template.md"
    "$(wf_rules_file)"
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
_GUARD_LOCK_DIR=""
if command -v flock >/dev/null 2>&1; then
    exec 9>"${SESSION_DIR}/.session-guard.lock"
    if ! flock -w 60 9; then
        die 1 "session-isolation-guard: could not acquire the session dir lock for ${SESSION_DIR}"
    fi
else
    _GUARD_LOCK_DIR="${SESSION_DIR}/.session-guard.lockdir"
    locked_at=$SECONDS
    while ! mkdir "$_GUARD_LOCK_DIR" 2>/dev/null; do
        if (( SECONDS - locked_at >= 60 )); then
            die 1 "session-isolation-guard: could not acquire the portable session dir lock for ${SESSION_DIR}"
        fi
        sleep 0.05
    done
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
engine_version="$(jq -r '.enforcement.version // "unknown"' "$(wf_rules_file)" 2>/dev/null || echo "unknown")"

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

if command -v flock >/dev/null 2>&1; then
    flock -u 9 2>/dev/null || true
elif [[ -n "$_GUARD_LOCK_DIR" ]]; then
    rmdir "$_GUARD_LOCK_DIR" 2>/dev/null || true
fi
if [[ -n "$PARENT_ID" ]]; then
    update_session_metadata "$SESSION_DIR" "$SES_ID" child "$PARENT_ID"
    update_session_metadata "$PARENT_DIR" "$PARENT_ID" parent "$PARENT_ID" "$SES_ID"
else
    update_session_metadata "$SESSION_DIR" "$SES_ID" standalone
fi

# ─── 7. Canonical envelope scaffolding (I1, shadow-first) ────────────────────
# Only in derived mode: an explicit --session-dir / WORKFLOW_SESSION_DIR
# override keeps legacy semantics and never claims the canonical pointer.
# The canonical dir stores rules_sha256 (static rules are read-only at
# runtime — no rules.json/schema copy); the flat envelope above stays the
# READ-ONLY derived bridge during shadow rollout. Pointer + initial lean-ctx
# pointer block are written atomically by session-init.sh.
CANONICAL_DIR=""
CANONICAL_STATUS="skipped-legacy-override"
if [[ -z "$EXPLICIT_DIR" && -z "${WORKFLOW_SESSION_DIR:-}" ]]; then
    CANONICAL_DIR="$(resolve_canonical_session_dir "$(resolve_workflow_root "$ENGINE_ROOT")" "$SES_ID")"
    # Ownership gate BEFORE any scaffold/reuse: a canonical envelope for
    # another session id is a policy refusal, mirroring the flat check.
    if [[ -f "$CANONICAL_DIR/contract.json" ]]; then
        canon_ses="$(jq -r '.session_bootstrap.ses_id // empty' "$CANONICAL_DIR/contract.json" 2>/dev/null || true)"
        [[ -z "$canon_ses" || "$canon_ses" == "$SES_ID" ]] \
            || die 2 "session-isolation-guard: canonical envelope ${CANONICAL_DIR}/contract.json belongs to session '${canon_ses}', not '${SES_ID}' (ownership conflict)"
    fi
    if init_out=$(bash "$SCRIPT_DIR/session-init.sh" --slug "$SES_ID" 2>&1); then
        init_status="$(printf '%s\n' "$init_out" | tail -1 | grep -o 'status=[a-z]*' | cut -d= -f2 || true)"
        CANONICAL_STATUS="${init_status:-initialized}"
        log_info "canonical envelope ${CANONICAL_STATUS}: ${CANONICAL_DIR}"
    else
        # Shadow-first degradation: a canonical scaffold failure (e.g.
        # read-only engine deployment, corrupt canonical envelope) falls
        # back to flat-only behavior so every gate stays green. Recovery
        # from a missing/corrupt canonical envelope is explicit:
        #   scripts/session-init.sh --recover
        CANONICAL_STATUS="degraded"
        log_warn "canonical scaffolding failed (flat bridge only): ${init_out}"
    fi
fi

# Stamp the flat bridge as a read-only derived view once the canonical
# envelope is live. Additive metadata only; consumers ignore it in shadow.
if [[ "$CANONICAL_STATUS" != "degraded" && "$CANONICAL_STATUS" != "skipped-legacy-override" ]]; then
    bridge_tmp="$(mktemp "${SESSION_DIR}/.guard-bridge.XXXXXX")" || bridge_tmp=""
    if [[ -n "$bridge_tmp" ]] && jq --arg canonical "${CANONICAL_DIR}/contract.json" \
        --arg workflow "$(resolve_workflow_root "$ENGINE_ROOT")" \
        '.runtime_bridge = {mode: "shadow", canonical_contract: $canonical,
                            workflow_root: $workflow,
                            note: "read-only derived view; writers target the canonical contract"}' \
        "$CONTRACT" > "$bridge_tmp" 2>/dev/null \
        && jq -e . "$bridge_tmp" >/dev/null 2>&1 \
        && mv "$bridge_tmp" "$CONTRACT"; then
        log_info "flat bridge marked read-only derived view"
    else
        rm -f "$bridge_tmp" 2>/dev/null || true
        log_warn "flat bridge marker not stamped (non-fatal)"
    fi
fi

if [[ -n "$PARENT_ID" && -n "$CANONICAL_DIR" ]]; then
    summary ok "$SES_ID" "$PARENT_ID" "$SESSION_DIR" "$copied_json" "$RECEIPT" "$CANONICAL_DIR" "$CANONICAL_STATUS"
elif [[ -n "$PARENT_ID" ]]; then
    summary ok "$SES_ID" "$PARENT_ID" "$SESSION_DIR" "$copied_json" "$RECEIPT" "" "$CANONICAL_STATUS"
elif [[ -n "$CANONICAL_DIR" ]]; then
    summary ok "$SES_ID" "" "$SESSION_DIR" "$copied_json" "$RECEIPT" "$CANONICAL_DIR" "$CANONICAL_STATUS"
else
    summary ok "$SES_ID" "" "$SESSION_DIR" "$copied_json" "$RECEIPT" "" "$CANONICAL_STATUS"
fi
log_pass "session isolation guard complete (${SESSION_DIR})"
exit 0
