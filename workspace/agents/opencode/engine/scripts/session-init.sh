#!/usr/bin/env bash
#
# session-init.sh — canonical envelope initializer and active-pointer writer (I0)
#
# The ONLY sanctioned writer that creates the canonical workflow envelope
# and the active-session pointer:
#
#   canonical contract  <workflow-root>/session/<slug>/contract.json
#   active pointer      <workflow-root>/active-session.json
#
# Modes:
#   (default)      ensure: reuse an existing non-terminal contract for the
#                  slug, or scaffold a fresh one from the engine template
#                  (atomic write), then write the pointer atomically and
#                  push a lightweight pointer to lean-ctx (best effort).
#   --activate-only   refresh the pointer for an existing valid contract.
#   --recover         restore a MISSING or corrupt envelope from the newest
#                  validated snapshot (slug-dir .prev, legacy per-slug
#                  bridge, workflow archive, engine template fallback),
#                  filtered by OPENCODE_SESSION_ID when present. Never runs
#                  from a read/guard hook: recovery is an explicit action.
#
# Atomicity: every write lands via mktemp (tmp.<pid> pattern) + jq
# validation + mv in the same directory. A prior lesson (I0): recovery must
# handle a MISSING file, not only a torn one — the recovery chain treats
# absent, unreadable, and unparsable contracts identically.
#
# Slug resolution: --slug flag > sanitized OPENCODE_SESSION_ID > generated
# sess-<timestamp>-<random>. A COMPLETE (terminal) contract is never reused;
# a new slug is generated for the next session.
#
# Exit codes: 0 = ok | 1 = operational failure | 2 = policy refusal
# (invalid slug, corrupt existing contract without --recover).
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/lib/common.sh"
source "$SCRIPT_DIR/lib/paths.sh"
source "$SCRIPT_DIR/lib/resolve-session.sh"

usage() {
    cat <<EOF
Usage: session-init.sh [--slug SLUG] [--sandbox DIR] [--activate-only] [--recover]

Initialize or repair the canonical workflow envelope for a session slug and
write the active-session pointer atomically.

Env:
  OPENCODE_SESSION_ID           preferred slug (sanitized)
  OPENCODE_PARENT_SESSION_ID    optional parent (recorded, never pathed)
  OPENCODE_SESSION_ID_FILTER    internal: snapshot filter id (from guard)
  OPENCODE_WORKFLOW_ROOT        workflow root override (generic deployments)
  OPENCODE_SANDBOX_DIR          sandbox dir recorded in the pointer
EOF
    exit 0
}

die() { local code="$1"; shift; log_fail "$*"; exit "$code"; }

SLUG_FLAG="" SANDBOX_FLAG="" ACTIVATE_ONLY=0 RECOVER=0
while [[ $# -gt 0 ]]; do
    case "$1" in
        --slug) [[ $# -ge 2 && -n "${2:-}" ]] || { echo "--slug requires a value" >&2; exit 2; } ; SLUG_FLAG="$2"; shift 2 ;;
        --sandbox) [[ $# -ge 2 && -n "${2:-}" ]] || { echo "--sandbox requires a value" >&2; exit 2; } ; SANDBOX_FLAG="$2"; shift 2 ;;
        --activate-only) ACTIVATE_ONLY=1; shift ;;
        --recover) RECOVER=1; shift ;;
        --help|-h) usage ;;
        *) echo "session-init.sh: unknown arg $1" >&2; usage >&2; exit 2 ;;
    esac
done

command -v jq >/dev/null 2>&1 || die 1 "session-init.sh: jq is required"
[[ -f "$(wf_rules_file)" ]] || die 1 "session-init.sh: engine rules.json not found at $(wf_rules_file)"

TEMPLATE="$WF_ROOT/contract/contract.template.json"
[[ -f "$TEMPLATE" ]] || die 1 "session-init.sh: contract template missing: $TEMPLATE"
RULES_SHA="$(wf_rules_sha256)"
[[ -n "$RULES_SHA" ]] || die 1 "session-init.sh: cannot compute rules sha256"

# ─── Slug resolution ─────────────────────────────────────────────────────────
resolve_slug() {
    local slug="${SLUG_FLAG:-${OPENCODE_SESSION_ID:-}}"
    if [[ -z "$slug" ]]; then
        slug="sess-$(date -u +%Y%m%d%H%M%S)-$(printf '%04x' $((RANDOM % 65536)))"
    fi
    wf_valid_slug "$slug" || die 2 "session-init.sh: invalid session slug '$slug' (must match ^[A-Za-z0-9_-]+\$, length <= 128)"
    printf '%s' "$slug"
}

# sandbox_dir SLUG — explicit flag > OPENCODE_SANDBOX_DIR > the per-slug
# scratchpad under the workflow root (self-contained; resolved lazily
# because the slug may be generated after this definition).
sandbox_dir() {
    printf '%s' "${SANDBOX_FLAG:-${OPENCODE_SANDBOX_DIR:-$(resolve_workflow_root)/sandbox/${1:-unknown}}}"
}
SANDBOX_DIR="$(realpath -m "$SANDBOX_DIR" 2>/dev/null || printf '%s' "$SANDBOX_DIR")"

iso_now() { date -u +%Y-%m-%dT%H:%M:%SZ; }

# validate_contract FILE — parse + minimal structural gate.
validate_contract() {
    local file="$1"
    jq -e '
        type == "object"
        and (.state | type == "string" and length > 0)
        and (.session | type == "object")
        and (.contract_version | type == "string")
        and (.revision | type == "number")
    ' "$file" >/dev/null 2>&1
}

# contract_terminal FILE — true when state is terminal (never reused).
contract_terminal() {
    local file="$1"
    [[ "$(jq -r '.state // empty' "$file" 2>/dev/null)" == "COMPLETE" ]]
}

# candidate_session_ok FILE — OPENCODE_SESSION_ID filter for snapshots.
candidate_session_ok() {
    local file="$1" filter="${OPENCODE_SESSION_ID:-}"
    [[ -z "$filter" ]] && return 0
    local ids
    ids="$(jq -r '[.session.session_id // empty, .session.task_id // empty, .session_bootstrap.ses_id // empty] | join(" ")' "$file" 2>/dev/null || true)"
    [[ "$ids" == *"$filter"* ]]
}

# write_pointer SLUG CONTRACT_PATH — atomic active-session.json write.
write_pointer() {
    local slug="$1" contract_path="$2"
    local tty_raw="null"
    if command -v ps >/dev/null 2>&1; then
        tty_raw="$(ps -o tty= -p "$$" 2>/dev/null | tr -d '[:space:]')"
        [[ -n "$tty_raw" && "$tty_raw" != "?" ]] || tty_raw="null"
        [[ "$tty_raw" == "null" ]] || tty_raw="\"$tty_raw\""
    fi
    local engine_ver
    engine_ver="$(jq -r '.enforcement.version // "unknown"' "$(wf_rules_file)" 2>/dev/null || echo "unknown")"
    local ptr_json
    ptr_json="$(jq -n \
        --arg slug "$slug" --arg contract "$contract_path" \
        --arg sandbox "$(sandbox_dir "$slug")" --arg sha "$RULES_SHA" \
        --arg engine "$WF_ROOT" --arg workflow "$WF_WORKFLOW_ROOT" \
        --arg ver "$engine_ver" --arg ts "$(iso_now)" \
        --argjson pid "$$" --argjson tty "$tty_raw" \
        '{version: 1, session_id: $slug, contract_path: $contract,
          sandbox_dir: $sandbox, rules_sha256: $sha, pid: $pid, tty: $tty,
          engine_root: $engine, workflow_root: $workflow,
          engine_version: $ver, updated_at: $ts}')" || die 1 "session-init.sh: pointer build failed"
    local tmp
    tmp="$(mktemp "$WF_POINTER.tmp.${BASHPID}.XXXXXX")" || die 1 "session-init.sh: mktemp failed beside $WF_POINTER"
    if ! printf '%s\n' "$ptr_json" > "$tmp"; then
        rm -f "$tmp"
        die 1 "session-init.sh: cannot write pointer staging file"
    fi
    mkdir -p "$WF_WORKFLOW_ROOT" 2>/dev/null || { rm -f "$tmp"; die 1 "session-init.sh: cannot create $WF_WORKFLOW_ROOT"; }
    if ! mv "$tmp" "$WF_POINTER"; then
        rm -f "$tmp"
        die 1 "session-init.sh: atomic pointer rename failed"
    fi
}

# push_pointer SLUG — lightweight lean-ctx pointer block (best effort).
push_pointer() {
    local slug="$1" state rev contract_path
    state="$(jq -r '.state // empty' "$2" 2>/dev/null || true)"
    rev="$(jq -r '.revision // empty' "$2" 2>/dev/null || true)"
    contract_path="$2"
    wf_push_pointer "workflow-pointer:$slug" "$(jq -cn \
        --arg slug "$slug" --arg state "$state" --arg rev "$rev" \
        --arg path "$contract_path" --arg sha "$RULES_SHA" \
        '{pointer: "workflow-envelope", session_id: $slug, state: $state,
          revision: $rev, contract_path: $path, rules_sha256: $sha}' 2>/dev/null)"
}

# ─── Scaffold a fresh canonical contract from the template ───────────────────
scaffold_contract() {
    local slug="$1" contract="$2"
    local dir; dir="$(dirname "$contract")"
    local tmp
    tmp="$(mktemp "$dir/contract.tmp.${BASHPID}.XXXXXX")" || die 1 "session-init.sh: mktemp failed in $dir"
    if ! jq \
        --arg slug "$slug" --arg ts "$(iso_now)" --arg sha "$RULES_SHA" --arg dir "$dir" \
        --arg ver "$(jq -r '.enforcement.version // "unknown"' "$(wf_rules_file)" 2>/dev/null || echo unknown)" \
        '.session.task_id = $slug
         | .session.session_id = $slug
         | .session.created_at = $ts
         | .governance.rules_sha256 = $sha
         | .session_bootstrap = {at: $ts, ses_id: $slug, dir: $dir,
                                 engine_version: $ver, files_copied: [],
                                 rules_sha256: $sha}' \
        "$TEMPLATE" > "$tmp"; then
        rm -f "$tmp"
        die 1 "session-init.sh: contract build failed from template"
    fi
    # Schema-ish gate before the atomic rename: the fresh contract must
    # carry the fields the state machine depends on.
    if ! validate_contract "$tmp"; then
        rm -f "$tmp"
        die 1 "session-init.sh: scaffolded contract failed structural validation: $tmp"
    fi
    if ! mv "$tmp" "$contract"; then
        rm -f "$tmp"
        die 1 "session-init.sh: atomic contract rename failed"
    fi
    log_info "scaffolded canonical contract: $contract"
}

# ─── --recover: restore a missing/corrupt envelope ───────────────────────────
# Candidate order (newest-validated wins within each tier):
#   1. <slug-dir>/contract.json.prev
#   2. legacy per-slug bridge: <project>/session/<slug>/contract.json
#      (+ <project>/session/<parent>/<slug>/contract.json when nested)
#   3. newest archive contract.json under <workflow-root>/archive
#      and <project>/session/archive
#   4. engine template fallback (stamped with the resolved slug)
# Every candidate is filtered by OPENCODE_SESSION_ID when present.
recover_envelope() {
    local slug="$1" contract="$2"
    local dir; dir="$(dirname "$contract")"
    local -a candidates=()
    local c

    [[ -f "$dir/contract.json.prev" ]] && candidates+=("$dir/contract.json.prev")

    local project_root; project_root="$(resolve_project_root "$WF_ROOT")"
    for c in "$project_root/session/$slug/contract.json" \
             "$project_root/session/${OPENCODE_PARENT_SESSION_ID:-__none__}/$slug/contract.json"; do
        [[ -f "$c" ]] && candidates+=("$c")
    done

    if [[ -d "$WF_WORKFLOW_ROOT/archive" ]]; then
        while IFS= read -r -d '' c; do candidates+=("$c"); done < <(
            find "$WF_WORKFLOW_ROOT/archive" -name 'contract.json' -type f -print0 2>/dev/null \
                | while IFS= read -r -d '' f; do stat -c '%Y %n' "$f" 2>/dev/null; done \
                | sort -rn | cut -d' ' -f2- \
                | tr '\n' '\0'
        )
    fi
    if [[ -d "$project_root/session/archive" ]]; then
        while IFS= read -r -d '' c; do candidates+=("$c"); done < <(
            find "$project_root/session/archive" -name 'contract.json' -type f -print0 2>/dev/null \
                | while IFS= read -r -d '' f; do stat -c '%Y %n' "$f" 2>/dev/null; done \
                | sort -rn | cut -d' ' -f2- \
                | tr '\n' '\0'
        )
    fi

    local src=""
    for c in "${candidates[@]}"; do
        if validate_contract "$c" && candidate_session_ok "$c"; then
            src="$c"
            break
        fi
    done

    local source_label=""
    if [[ -n "$src" ]]; then
        source_label="$src"
    else
        # Template fallback — only under explicit --recover (never from a
        # read/guard hook). Stamped with the resolved slug.
        src="$TEMPLATE"
        source_label="$TEMPLATE (fallback)"
    fi

    # Preserve a corrupt original as evidence before restoring over it.
    if [[ -f "$contract" ]]; then
        local corrupt="$contract.corrupt.$(date -u +%Y%m%d%H%M%S)"
        mv "$contract" "$corrupt" 2>/dev/null || true
        log_warn "kept corrupt original as $corrupt"
    fi

    local tmp
    tmp="$(mktemp "$dir/contract.tmp.${BASHPID}.XXXXXX")" || die 1 "session-init.sh: mktemp failed in $dir"
    if [[ "$src" == "$TEMPLATE" ]]; then
        jq --arg slug "$slug" --arg ts "$(iso_now)" --arg sha "$RULES_SHA" --arg dir "$dir" \
           '.session.task_id = $slug | .session.session_id = $slug
            | .session.created_at = $ts | .governance.rules_sha256 = $sha
            | .session_bootstrap = {at: $ts, ses_id: $slug, dir: $dir,
                                    files_copied: ["restored-from-template"]}' \
            "$TEMPLATE" > "$tmp" || { rm -f "$tmp"; die 1 "session-init.sh: template restore build failed"; }
    else
        cp "$src" "$tmp" || { rm -f "$tmp"; die 1 "session-init.sh: snapshot copy failed: $src"; }
    fi
    validate_contract "$tmp" || { rm -f "$tmp"; die 1 "session-init.sh: restored contract failed validation"; }
    if ! mv "$tmp" "$contract"; then
        rm -f "$tmp"
        die 1 "session-init.sh: atomic restore rename failed"
    fi
    log_info "restored envelope from $source_label"
}

# ─── Main flow ───────────────────────────────────────────────────────────────
SLUG="$(resolve_slug)" || exit $?
SESSION_DIR="$(resolve_canonical_session_dir "$WF_WORKFLOW_ROOT" "$SLUG")"
CONTRACT="$SESSION_DIR/contract.json"
mkdir -p "$SESSION_DIR" || die 1 "session-init.sh: cannot create $SESSION_DIR"

if [[ "$RECOVER" == 1 ]]; then
    if [[ -f "$CONTRACT" ]] && validate_contract "$CONTRACT"; then
        log_info "nothing to recover: envelope present and valid"
        write_pointer "$SLUG" "$CONTRACT"
        push_pointer "$SLUG" "$CONTRACT"
        echo "SUMMARY status=noop ses_id=$SLUG contract=$CONTRACT"
        exit 0
    fi
    recover_envelope "$SLUG" "$CONTRACT"
    write_pointer "$SLUG" "$CONTRACT"
    push_pointer "$SLUG" "$CONTRACT"
    echo "SUMMARY status=recovered ses_id=$SLUG contract=$CONTRACT"
    exit 0
fi

if [[ "$ACTIVATE_ONLY" == 1 ]]; then
    [[ -f "$CONTRACT" ]] || die 1 "session-init.sh: --activate-only requires an existing contract: $CONTRACT"
    validate_contract "$CONTRACT" || die 2 "session-init.sh: existing contract is corrupt: $CONTRACT (run --recover)"
    write_pointer "$SLUG" "$CONTRACT"
    push_pointer "$SLUG" "$CONTRACT"
    echo "SUMMARY status=activated ses_id=$SLUG contract=$CONTRACT"
    exit 0
fi

# Ensure mode: reuse a non-terminal contract or scaffold fresh.
if [[ -f "$CONTRACT" ]]; then
    validate_contract "$CONTRACT" || die 2 "session-init.sh: existing contract is corrupt: $CONTRACT (run --recover)"
    if contract_terminal "$CONTRACT"; then
        log_info "existing contract for '$SLUG' is COMPLETE (terminal); generating a fresh slug"
        old_slug="$SLUG"
        SLUG_FLAG=""
        SLUG="$(resolve_slug)"
        while [[ "$SLUG" == "$old_slug" ]]; do
            SLUG="sess-$(date -u +%Y%m%d%H%M%S)-$(printf '%04x' $((RANDOM % 65536)))$(printf 'x%02x' $((RANDOM % 256)))"
        done
        wf_valid_slug "$SLUG" || die 2 "session-init.sh: invalid regenerated slug '$SLUG'"
        SESSION_DIR="$(resolve_canonical_session_dir "$WF_WORKFLOW_ROOT" "$SLUG")"
        CONTRACT="$SESSION_DIR/contract.json"
        mkdir -p "$SESSION_DIR" || die 1 "session-init.sh: cannot create $SESSION_DIR"
    else
        log_info "reusing existing non-terminal contract: $CONTRACT"
        write_pointer "$SLUG" "$CONTRACT"
        push_pointer "$SLUG" "$CONTRACT"
        echo "SUMMARY status=reused ses_id=$SLUG contract=$CONTRACT"
        exit 0
    fi
fi

scaffold_contract "$SLUG" "$CONTRACT"
write_pointer "$SLUG" "$CONTRACT"
push_pointer "$SLUG" "$CONTRACT"
echo "SUMMARY status=initialized ses_id=$SLUG contract=$CONTRACT"
exit 0
