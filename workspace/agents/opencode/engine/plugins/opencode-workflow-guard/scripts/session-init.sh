#!/usr/bin/env bash
#
# session-init.sh — parent-scoped envelope initializer (v0.9.0) and
# active-pointer compatibility writer
#
# The ONLY sanctioned writer that creates the parent-scoped workflow
# envelope. Ownership per v0.9.0 "Parent-Scoped Persistence":
#
#   root (env-derived)   OPENCODE_WORKFLOW_ROOT, else
#                        <engine-root>/.opencode/workflow. Never hardcoded.
#   canonical assets     <root>/contract/contract.template.json,
#                        <root>/contract/contract.schema.json — installed
#                        from the engine asset dir and stamped with
#                        .sha256 sidecars on every init (content-hash
#                        gated: unchanged assets are never rewritten).
#   WAL                  <root>/sessions/<parent>/wal.jsonl — initialized
#                        with one "session.init" commit when absent or
#                        without committed ops (state-derive.sh fails
#                        closed on zero committed ops).
#   contract             DERIVED, never copied: state-derive.sh derive
#                        folds the template defaults with committed WAL
#                        ops. No template or schema file is ever copied
#                        into a session dir.
#   $schema              Stamped to <root>/contract/contract.schema.json —
#                        the canonical asset location for this root.
#   parent pointer       <root>/sessions/parents/parent_ses_<id>.json —
#                        {session_id, contract_path, rules_sha256 (64 hex
#                        of the rules asset, wf_rules_file)), created_at, updated_at}.
#                        Write-once, idempotent by rules_sha256, never
#                        deleted. This is the SOURCE OF TRUTH.
#   active-session.json  DEMOTED to a compatibility hint ("role":
#                        "compat-hint"); legacy consumers may still read
#                        it, but it is never authoritative.
#
# continue-session.sh remains the sole COMPLETE -> INIT writer: init never
# resets a terminal envelope. Running init twice changes nothing.
#
# Legacy shadow tier: an existing slug-canonical envelope
# (<root>/session/<slug>/contract.json) with no parent-scoped WAL or
# contract keeps its previous reuse/recovery behavior below.
#
# Modes:
#   (default)        ensure: initialize the parent-scoped layout (assets,
#                    WAL bootstrap, derive, pointer) or reuse an existing
#                    valid envelope; legacy tier when only the legacy
#                    layout exists.
#   --activate-only  refresh the compat hint for an existing valid contract.
#   --recover        parent-scoped: state-derive.sh recover (WAL replay;
#                    legacy snapshot chain as shadow fallback). Legacy
#                    tier: the previous snapshot recovery chain.
#
# Atomicity: every write lands via mktemp + validation + mv in the same
# directory. flock is held ONLY around the atomic write/rename.
#
# Exit codes: 0 = ok | 1 = operational failure | 2 = policy refusal
# (invalid slug, corrupt contract without --recover, parent-pointer hash
# conflict, WAL integrity violation).
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/../lib/plugin-root.sh"
export _WF_SHIM_ENGINE_ROOT="$(wf_detect_engine_root)"
source "$SCRIPT_DIR/../lib/common.sh"
source "$SCRIPT_DIR/../lib/paths.sh"
source "$SCRIPT_DIR/../lib/resolve-session.sh"
source "$SCRIPT_DIR/../api.sh"

usage() {
    cat <<EOF
Usage: session-init.sh [--slug SLUG] [--sandbox DIR] [--activate-only] [--recover] [--self-heal]

Initialize the parent-scoped workflow envelope (v0.9.0) and maintain the
active-session.json compatibility hint.

Env:
  OPENCODE_SESSION_ID           parent session id (sanitized)
  OPENCODE_PARENT_SESSION_ID    optional parent (recorded, never pathed)
  OPENCODE_SESSION_ID_FILTER    internal: snapshot filter id (from guard)
  OPENCODE_WORKFLOW_ROOT        workflow root override (generic deployments)
  OPENCODE_SANDBOX_DIR          sandbox dir recorded in the compat hint
EOF
    exit 0
}

die() { local code="$1"; shift; log_fail "$*"; exit "$code"; }

SLUG_FLAG="" SANDBOX_FLAG="" ACTIVATE_ONLY=0 RECOVER=0 SELF_HEAL_ONLY=0
while [[ $# -gt 0 ]]; do
    case "$1" in
        --slug) [[ $# -ge 2 && -n "${2:-}" ]] || { echo "--slug requires a value" >&2; exit 2; } ; SLUG_FLAG="$2"; shift 2 ;;
        --sandbox) [[ $# -ge 2 && -n "${2:-}" ]] || { echo "--sandbox requires a value" >&2; exit 2; } ; SANDBOX_FLAG="$2"; shift 2 ;;
        --activate-only) ACTIVATE_ONLY=1; shift ;;
        --recover) RECOVER=1; shift ;;
        --self-heal) SELF_HEAL_ONLY=1; shift ;;
        --help|-h) usage ;;
        *) echo "session-init.sh: unknown arg $1" >&2; usage >&2; exit 2 ;;
    esac
done

command -v jq >/dev/null 2>&1 || die 1 "session-init.sh: jq is required"
command -v flock >/dev/null 2>&1 || die 1 "session-init.sh: flock is required"
[[ -f "$(wf_rules_file)" ]] || die 1 "session-init.sh: engine rules.json not found at $(wf_rules_file)"

TEMPLATE="$(wf_contract_template)"
[[ -f "$TEMPLATE" ]] || die 1 "session-init.sh: contract template missing: $TEMPLATE"
RULES_SHA="$(wf_rules_sha256)"
[[ -n "$RULES_SHA" ]] || die 1 "session-init.sh: cannot compute rules sha256"

STATE_DERIVE="$SCRIPT_DIR/state-derive.sh"

# ─── Slug resolution ─────────────────────────────────────────────────────────
resolve_slug() {
    local slug="${SLUG_FLAG:-${OPENCODE_SESSION_ID:-}}"
    if [[ -z "$slug" ]]; then
        slug="sess-$(date -u +%Y%m%d%H%M%S)-$(printf '%04x' $((RANDOM % 65536)))"
    fi
    wf_valid_slug "$slug" || die 2 "session-init.sh: invalid session slug '$slug' (must match ^[A-Za-z0-9_-]+\$, length <= 128)"
    printf '%s' "$slug"
}

# layout_vars — parent-scoped layout for SLUG. Root is env-derived
# (OPENCODE_WORKFLOW_ROOT wins, else <engine-root>/.opencode/workflow);
# no deployment path is ever hardcoded.
layout_vars() {
    ROOT="$(wf_workflow_root)"
    ROOT="$(realpath -m "$ROOT" 2>/dev/null || printf '%s' "$ROOT")"
    SESSION_DIR="$ROOT/sessions/$SLUG"
    VISIBLE_ROOT=""
    if [[ -n "${OPENCODE_SESSION_DIR:-}" ]]; then
        VISIBLE_ROOT="$(realpath -m "$OPENCODE_SESSION_DIR" 2>/dev/null || printf '%s' "$OPENCODE_SESSION_DIR")"
    fi
    WAL="$SESSION_DIR/wal.jsonl"
    CONTRACT="$SESSION_DIR/contract.json"
    POINTER_DIR="$ROOT/sessions/parents"
    PARENT_POINTER="$POINTER_DIR/parent_ses_${SLUG#ses_}.json"
    ASSET_DIR="$ROOT/contract"
    TEMPLATE_ASSET="$ASSET_DIR/contract.template.json"
    SCHEMA_ASSET="$ASSET_DIR/contract.schema.json"
    LEGACY_SESSION_DIR="$(resolve_canonical_session_dir "$WF_WORKFLOW_ROOT" "$SLUG")"
    LEGACY_CONTRACT="$LEGACY_SESSION_DIR/contract.json"
}

# sandbox_dir SLUG — explicit flag > OPENCODE_SANDBOX_DIR > the per-slug
# scratchpad under the workflow root (self-contained; resolved lazily
# because the slug may be generated after this definition).
sandbox_dir() {
    printf '%s' "${SANDBOX_FLAG:-${OPENCODE_SANDBOX_DIR:-$(resolve_workflow_root)/sandbox/${1:-unknown}}}"
}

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

# ─── Atomic helpers — flock held ONLY around the write/rename ────────────────
# atomic_write FILE CONTENT — staging file + atomic rename under lock.
atomic_write() {
    local file="$1" content="$2"
    local dir base lock tmp rc=0
    dir="$(dirname "$file")"
    base="$(basename "$file")"
    mkdir -p "$dir" || return 1
    tmp="$(mktemp "$dir/.${base}.tmp.${BASHPID}.XXXXXX")" || return 1
    lock="$dir/.${base}.lock"
    exec 9>"$lock" || { rm -f "$tmp"; return 1; }
    flock -x 9 || { exec 9>&-; rm -f "$tmp"; return 1; }
    if printf '%s\n' "$content" > "$tmp" && mv -f "$tmp" "$file"; then
        :
    else
        rm -f "$tmp"
        rc=1
    fi
    flock -u 9
    exec 9>&-
    return "$rc"
}

# copy_atomic SRC DST — byte-exact asset copy under an exclusive lock.
copy_atomic() {
    local src="$1" dst="$2"
    local dir base lock tmp rc=0
    dir="$(dirname "$dst")"
    base="$(basename "$dst")"
    mkdir -p "$dir" || return 1
    tmp="$(mktemp "$dir/.${base}.tmp.${BASHPID}.XXXXXX")" || return 1
    lock="$dir/.${base}.lock"
    exec 9>"$lock" || { rm -f "$tmp"; return 1; }
    flock -x 9 || { exec 9>&-; rm -f "$tmp"; return 1; }
    if cat "$src" > "$tmp" && mv -f "$tmp" "$dst"; then
        :
    else
        rm -f "$tmp"
        rc=1
    fi
    flock -u 9
    exec 9>&-
    return "$rc"
}

# flock_mv TMP DST — atomic rename of a fully staged file.
flock_mv() {
    local tmp="$1" dst="$2"
    local dir lock rc=0
    dir="$(dirname "$dst")"
    lock="$dir/.$(basename "$dst").lock"
    exec 9>"$lock" || return 1
    flock -x 9 || { exec 9>&-; return 1; }
    mv -f "$tmp" "$dst" || rc=1
    flock -u 9
    exec 9>&-
    return "$rc"
}

# wal_append WAL ENTRY — exclusive JSONL append.
wal_append() {
    local wal="$1" entry="$2"
    local dir lock rc=0
    dir="$(dirname "$wal")"
    # Unified WAL lock: ONE lock object shared with every WAL appender
    # (child-start.sh / child-finish.sh open the same path). Locking the
    # WAL fd itself was a second, incompatible lock domain - concurrent
    # bootstrap and registration computed seq under different locks.
    lock="$dir/.wal.lock"
    exec 9>"$lock" || return 1
    flock -x 9 || { exec 9>&-; return 1; }
    printf '%s\n' "$entry" >> "$wal" || rc=1
    flock -u 9
    exec 9>&-
    return "$rc"
}

# ─── Canonical assets + .sha256 sidecars ─────────────────────────────────────
asset_sha() { sha256sum "$1" 2>/dev/null | cut -d' ' -f1; }

# stamp_sidecar ASSET HASH — sha256sum -c compatible sidecar; idempotent.
stamp_sidecar() {
    local asset="$1" want="$2" sidecar have
    sidecar="$asset.sha256"
    if [[ -f "$sidecar" ]]; then
        have="$(cut -d' ' -f1 "$sidecar" 2>/dev/null || true)"
        [[ "$have" == "$want" ]] && return 0
    fi
    atomic_write "$sidecar" "$want  $(basename "$asset")" || return 1
    return 0
}

# install_asset SRC DST — static asset at the canonical location with a
# .sha256 sidecar. Content-hash gated: matching assets are never rewritten.
install_asset() {
    local src="$1" dst="$2" want
    if [[ ! -f "$src" ]]; then
        log_warn "session-init.sh: static asset missing at engine location: $src"
        return 1
    fi
    want="$(asset_sha "$src")"
    [[ -n "$want" ]] || { log_warn "session-init.sh: cannot hash asset: $src"; return 1; }
    if [[ -f "$dst" ]] && [[ "$(asset_sha "$dst")" == "$want" ]]; then
        stamp_sidecar "$dst" "$want" || return 1
        return 0
    fi
    copy_atomic "$src" "$dst" || { log_warn "session-init.sh: cannot install asset: $dst"; return 1; }
    stamp_sidecar "$dst" "$want" || return 1
    log_info "installed canonical asset: $dst"
    return 0
}

# ─── Parent pointer — write-once, idempotent by hash, never deleted ─────────
ensure_parent_pointer() {
    local contract_path="$1"
    if [[ -f "$PARENT_POINTER" ]]; then
        local recorded
        recorded="$(jq -r '.rules_sha256 // empty' "$PARENT_POINTER" 2>/dev/null || true)"
        if [[ "$recorded" == "$RULES_SHA" ]]; then
            log_info "parent pointer unchanged (write-once, idempotent by hash): $PARENT_POINTER"
            return 0
        fi
        die 2 "session-init.sh: parent pointer exists with a different rules_sha256 (write-once, never overwritten): $PARENT_POINTER (recorded=${recorded:0:12}… live=${RULES_SHA:0:12}…)"
    fi
    local ts json
    ts="$(iso_now)"
    json="$(jq -n \
        --arg sid "$SLUG" --arg path "$contract_path" --arg sha "$RULES_SHA" \
        --arg ts "$ts" \
        '{session_id: $sid, contract_path: $path, rules_sha256: $sha,
          created_at: $ts, updated_at: $ts}')" \
        || die 1 "session-init.sh: parent pointer build failed"
    atomic_write "$PARENT_POINTER" "$json" \
        || die 1 "session-init.sh: parent pointer write failed: $PARENT_POINTER"
    log_info "parent pointer written (source of truth, write-once): $PARENT_POINTER"
}


# ─── Visible sandbox self-heal — create only what is missing ────────────────
self_heal_visible_layout() {
    local ptrdir target ptr cpath recorded oldpath stale ts json tmp src f
    if [[ -z "${VISIBLE_ROOT:-}" || ! -d "$VISIBLE_ROOT" ]]; then
        log_warn "session-init.sh: sandbox root absent; visible self-heal skipped: ${VISIBLE_ROOT:-<unset>}"
        return 0
    fi
    ptrdir="$VISIBLE_ROOT/parents"
    target="$VISIBLE_ROOT/$SLUG"
    mkdir -p "$ptrdir" "$target" || { log_warn "session-init.sh: cannot create visible layout under $VISIBLE_ROOT"; return 0; }

    if [[ ! -s "$target/contract.json" ]]; then
        for src in "$CONTRACT" "$LEGACY_CONTRACT" "$(wf_contract_template)"; do
            [[ -s "$src" ]] || continue
            validate_contract "$src" || continue
            tmp="$target/.contract.$$.$RANDOM"
            cat "$src" > "$tmp" && mv -f "$tmp" "$target/contract.json" && break
            rm -f "$tmp"
        done
    fi
    if [[ ! -e "$target/state.md" ]]; then
        cp "$(wf_contract_state_template)" "$target/state.md" 2>/dev/null || : > "$target/state.md"
    fi
    for f in wal.jsonl scores.jsonl audit.jsonl contract.lock; do
        [[ -e "$target/$f" ]] || : > "$target/$f"
    done

    ptr="$ptrdir/parent_ses_${SLUG#ses_}.json"
    cpath="${target#"$VISIBLE_ROOT"/}/contract.json"
    if [[ -f "$ptr" ]] && jq -e . "$ptr" >/dev/null 2>&1; then
        recorded="$(jq -r '.rules_sha256 // empty' "$ptr" 2>/dev/null || true)"
        if [[ "$recorded" != "$RULES_SHA" ]]; then
            oldpath="$(jq -r '.contract_path // empty' "$ptr" 2>/dev/null || true)"
            if [[ -z "$oldpath" || ( ! -e "$VISIBLE_ROOT/$oldpath" && ! -e "$oldpath" ) ]]; then
                stale="${ptr}.stale-${recorded:0:8}"
                mv -f "$ptr" "$stale" || { log_warn "cannot rename stale pointer: $ptr"; return 0; }
                log_info "stale visible pointer renamed: $stale"
            else
                die 2 "session-init.sh: visible pointer hash conflict with live contract: $ptr"
            fi
        fi
    elif [[ -f "$ptr" ]]; then
        # Corrupt (unparseable) pointer: quarantine with a content hash
        # suffix and write a fresh one below. Never delete.
        stale="${ptr}.stale-$(sha256sum "$ptr" 2>/dev/null | cut -c1-8)"
        mv -f "$ptr" "$stale" || { log_warn "cannot rename corrupt pointer: $ptr"; return 0; }
        log_info "corrupt visible pointer renamed: $stale"
    fi
    if [[ ! -f "$ptr" ]]; then
        ts="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
        json="$(jq -n --arg sid "$SLUG" --arg path "$cpath" --arg sha "$RULES_SHA" --arg ts "$ts" \
            '{session_id: $sid, contract_path: $path, rules_sha256: $sha, created_at: $ts, updated_at: $ts}')" \
            || { log_warn "visible pointer build failed"; return 0; }
        atomic_write "$ptr" "$json" || { log_warn "visible pointer write failed: $ptr"; return 0; }
        log_info "visible parent pointer written: $ptr"
    fi
}

# ─── WAL bootstrap ───────────────────────────────────────────────────────────
# bootstrap_wal — initialize <root>/sessions/<parent>/wal.jsonl with one
# "session.init" commit when the WAL is absent or carries no commits
# (state-derive.sh fail-closes on zero committed ops). Never appends on
# top of committed ops: running init twice changes nothing. The seq scan
# and the append share the unified .wal.lock critical section.
bootstrap_wal() {
    local wal="$WAL" commits=""
    if [[ -s "$wal" ]]; then
        commits="$(jq -s '[.[] | select(.phase? == "commit")] | length' "$wal" 2>/dev/null)" \
            || die 1 "session-init.sh: existing WAL is unreadable or not JSONL: $wal"
    fi
    if [[ -n "$commits" && "$commits" -gt 0 ]]; then
        return 0
    fi
    # Unified WAL lock: the seq scan and the append share ONE critical
    # section on the same lock object as the child-start.sh/child-finish.sh
    # appenders, so a concurrent registration can never collide on seq.
    # atomic_write/wal_append are deliberately NOT called inside this
    # section: both reopen fd 9 on this very lock (self-deadlock), so the
    # append and the atomic creation are staged inline instead.
    local dir lock
    dir="$(dirname "$wal")"
    lock="$dir/.wal.lock"
    mkdir -p "$dir" || die 1 "session-init.sh: cannot create WAL directory: $dir"
    exec 9>"$lock" || die 1 "session-init.sh: cannot open WAL lock: $lock"
    if ! flock -x 9; then
        exec 9>&-
        die 1 "session-init.sh: cannot lock WAL: $lock"
    fi
    # Re-check under the lock: a concurrent initializer may have
    # bootstrapped between the unlocked scan above and this section
    # (idempotent double-init must stay a no-op).
    commits=""
    if [[ -s "$wal" ]]; then
        commits="$(jq -s '[.[] | select(.phase? == "commit")] | length' "$wal" 2>/dev/null)" \
            || { flock -u 9; exec 9>&-; die 1 "session-init.sh: existing WAL is unreadable or not JSONL: $wal"; }
    fi
    if [[ -n "$commits" && "$commits" -gt 0 ]]; then
        flock -u 9
        exec 9>&-
        return 0
    fi
    local seq=1
    if [[ -s "$wal" ]]; then
        local seq_json
        seq_json="$(jq -s '[.[].seq] | max // 0' "$wal" 2>/dev/null)" \
            || { flock -u 9; exec 9>&-; die 1 "session-init.sh: existing WAL is unreadable (seq scan): $wal"; }
        [[ "$seq_json" =~ ^[0-9]+$ ]] || { flock -u 9; exec 9>&-; die 1 "session-init.sh: WAL seq scan invalid: $wal"; }
        seq=$(( seq_json + 1 ))
    fi
    local ts payload psha entry
    ts="$(iso_now)"
    payload="$(jq -cn --arg sid "$SLUG" --arg ts "$ts" \
        '{task_id: $sid, state: "INIT",
          session: {session_id: $sid, created_at: $ts, parent_id: null}}')"
    psha="$(printf '%s' "$payload" | jq -cS '.' | sha256sum | cut -d' ' -f1)"
    entry="$(jq -cn --argjson seq "$seq" --arg ts "$ts" \
        --arg op "session.init" --arg sid "$SLUG" \
        --arg agent "session-init.sh" --arg psha "$psha" \
        --argjson rev 1 --argjson payload "$payload" \
        '{seq: $seq, ts: $ts, phase: "commit", op: $op, session_id: $sid,
          revision: $rev, agent: $agent, evidence: null,
          payload_sha256: $psha, payload: $payload}')" \
        || { flock -u 9; exec 9>&-; die 1 "session-init.sh: WAL bootstrap entry build failed"; }
    local append_rc=0 tmp=""
    if [[ -f "$wal" ]]; then
        printf '%s\n' "$entry" >> "$wal" || append_rc=1
    elif tmp="$(mktemp "$dir/.wal.jsonl.tmp.XXXXXX")" \
        && printf '%s\n' "$entry" > "$tmp" \
        && mv -f "$tmp" "$wal"; then
        :
    else
        rm -f "$tmp" 2>/dev/null || true
        append_rc=1
    fi
    flock -u 9
    exec 9>&-
    [[ "$append_rc" -eq 0 ]] || die 1 "session-init.sh: WAL bootstrap append failed: $wal"
    log_info "WAL initialized with bootstrap commit (seq=$seq op=session.init): $wal"
}

# ─── Compat hint (demoted active-session.json) ───────────────────────────────
# write_compat_hint SLUG CONTRACT_PATH [FORCE] — active-session.json is a
# compatibility hint, never the source of truth. Legacy consumers keep
# reading it; the parent pointer is authoritative. Unchanged hints are
# left untouched (idempotent); FORCE refreshes (used by --activate-only).
write_compat_hint() {
    local slug="$1" contract_path="$2" force="${3:-}"
    if [[ "$force" != "force" && -f "$WF_POINTER" ]] && \
        jq -e 'type == "object"
            and (.session_id == $sid)
            and (.contract_path == $path)
            and (.rules_sha256 == $sha)' \
        --arg sid "$slug" --arg path "$contract_path" --arg sha "$RULES_SHA" \
        "$WF_POINTER" >/dev/null 2>&1; then
        return 0
    fi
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
        --arg truth "$PARENT_POINTER" \
        --argjson pid "$$" --argjson tty "$tty_raw" \
        '{version: 1, session_id: $slug, contract_path: $contract,
          sandbox_dir: $sandbox, rules_sha256: $sha, pid: $pid, tty: $tty,
          engine_root: $engine, workflow_root: $workflow,
          engine_version: $ver, updated_at: $ts,
          role: "compat-hint", source_of_truth: $truth}')" \
        || die 1 "session-init.sh: compat hint build failed"
    atomic_write "$WF_POINTER" "$ptr_json" \
        || die 1 "session-init.sh: compat hint write failed: $WF_POINTER"
}

# push_pointer SLUG — lightweight lean-ctx pointer block (best effort).
# mirror_parent_pointers - refresh the derived, sha-verified cache of parent
# pointers inside the agent-visible session dir. The engine-root pointer is
# the source of truth; the mirror is never authoritative. Best effort: a
# missing/unreadable source never blocks session initialization.
# ensure_layout - realize the planned static-asset layout in the workflow
# root. The scaffold is idempotent and content-hash gated; a divergent live
# asset is never overwritten. Best effort so init never blocks on layout.
ensure_layout() {
    local script="$SCRIPT_DIR/workflow-layout-init.sh"
    [ -f "$script" ] || return 0
    bash "$script" >/dev/null 2>&1 || \
        log_warn "workflow layout scaffold skipped or failed; run scripts/workflow-layout-init.sh manually"
}

mirror_parent_pointers() {
    local script="$SCRIPT_DIR/parent-pointer-mirror.sh"
    [ -f "$script" ] || return 0
    if ! OPENCODE_SESSION_DIR="${OPENCODE_SESSION_DIR:-$(dirname "$CONTRACT")}" \
        bash "$script" >/dev/null 2>&1; then
        log_warn "parent pointer mirror unavailable; engine-root pointers remain canonical"
    fi
}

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

# ─── Derivation (never copies a template into a session dir) ─────────────────
# stamp_schema CONTRACT — point $schema at the canonical asset location of
# this root (<root>/contract/contract.schema.json). A correct stamp never
# rewrites the file; flock is held only around the atomic rename.
stamp_schema() {
    local file="$1" current
    [[ -f "$file" ]] || return 1
    current="$(jq -r '."$schema" // empty' "$file" 2>/dev/null || true)"
    if [[ "$current" == "$SCHEMA_ASSET" ]]; then
        return 0
    fi
    local dir tmp
    dir="$(dirname "$file")"
    tmp="$(mktemp "$dir/.schema.tmp.${BASHPID}.XXXXXX")" || return 1
    if ! jq --arg s "$SCHEMA_ASSET" '."$schema" = $s' "$file" > "$tmp"; then
        rm -f "$tmp"
        return 1
    fi
    if ! validate_contract "$tmp"; then
        rm -f "$tmp"
        return 1
    fi
    flock_mv "$tmp" "$file" || { rm -f "$tmp"; return 1; }
    return 0
}

# derive_contract — state-derive.sh derive <root> <parent>; folds template
# defaults with committed WAL ops and writes the contract atomically under
# state-derive's own lock. Exit 3 (missing input) is an operational
# failure; exit 4 (integrity) is a policy refusal.
derive_contract() {
    [[ -f "$STATE_DERIVE" ]] || die 1 "session-init.sh: state-derive.sh not found: $STATE_DERIVE"
    local rc=0
    "$STATE_DERIVE" derive "$ROOT" "$SLUG" --out "$CONTRACT" || rc=$?
    case "$rc" in
        0) ;;
        3) die 1 "session-init.sh: WAL derivation fail-closed (WF_CONTRACT_MISSING) for parent '$SLUG'" ;;
        4) die 2 "session-init.sh: WAL derivation integrity violation (CHECK_FAIL) for parent '$SLUG'" ;;
        *) die 1 "session-init.sh: state-derive.sh derive failed (exit $rc)" ;;
    esac
    stamp_schema "$CONTRACT" || die 1 "session-init.sh: cannot stamp \$schema on $CONTRACT"
}

# ─── --recover: parent-scoped WAL replay, legacy chain as shadow fallback ────
recover_parent() {
    [[ -f "$STATE_DERIVE" ]] || die 1 "session-init.sh: state-derive.sh not found: $STATE_DERIVE"
    local rc=0
    "$STATE_DERIVE" recover "$ROOT" "$SLUG" --out "$CONTRACT" || rc=$?
    case "$rc" in
        0)
            stamp_schema "$CONTRACT" || die 1 "session-init.sh: cannot stamp \$schema on $CONTRACT"
            return 0
            ;;
        3)
            # WF_CONTRACT_MISSING: no replayable WAL — legacy shadow chain.
            log_warn "state-derive.sh recover fail-closed (WF_CONTRACT_MISSING); falling back to legacy snapshot chain"
            recover_envelope "$SLUG" "$CONTRACT"
            stamp_schema "$CONTRACT" || die 1 "session-init.sh: cannot stamp \$schema on $CONTRACT"
            return 0
            ;;
        4)
            die 2 "session-init.sh: WAL recovery integrity violation (CHECK_FAIL) for parent '$SLUG'"
            ;;
        *)
            die 1 "session-init.sh: state-derive.sh recover failed (exit $rc)"
            ;;
    esac
}

# recover_envelope SLUG CONTRACT — legacy shadow-tier snapshot recovery
# (unchanged behavior): restore a MISSING or corrupt envelope from the
# newest validated snapshot, filtered by OPENCODE_SESSION_ID when present.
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
        # Legacy shadow fallback only under explicit --recover (never from a
        # read/guard hook). jq-derived stamp, never a raw template copy.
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

# OPENCODE_PARENT_SESSION_ID is interpolated into legacy recovery candidate
# paths in recover_envelope. It is validated with the same rules as SLUG
# BEFORE any path interpolation; an invalid value is a policy refusal
# (exit 2), never a fallback to a path outside the envelope tree.
if [[ -n "${OPENCODE_PARENT_SESSION_ID:-}" ]]; then
    wf_valid_slug "$OPENCODE_PARENT_SESSION_ID" \
        || die 2 "session-init.sh: invalid OPENCODE_PARENT_SESSION_ID '$OPENCODE_PARENT_SESSION_ID' (must match ^[A-Za-z0-9_-]+\$, length <= 128)"
fi

layout_vars

# Legacy terminal contracts are never reused: a fresh slug bootstraps the
# parent-scoped layout. continue-session.sh owns COMPLETE -> INIT resets.
if [[ -f "$LEGACY_CONTRACT" ]] && validate_contract "$LEGACY_CONTRACT" && contract_terminal "$LEGACY_CONTRACT"; then
    old_slug="$SLUG"
    SLUG_FLAG=""
    SLUG="$(resolve_slug)"
    while [[ "$SLUG" == "$old_slug" ]]; do
        SLUG="sess-$(date -u +%Y%m%d%H%M%S)-$(printf '%04x' $((RANDOM % 65536)))$(printf 'x%02x' $((RANDOM % 256)))"
    done
    wf_valid_slug "$SLUG" || die 2 "session-init.sh: invalid regenerated slug '$SLUG'"
    log_info "legacy contract for '$old_slug' is COMPLETE (terminal); continuing with fresh slug '$SLUG'"
    layout_vars
fi

# legacy_tier — shadow tier: a legacy slug-canonical envelope exists and
# the parent-scoped layout does not.
# legacy_tier — shadow tier for ensure: a legacy slug-canonical envelope
# (contract.json) exists and the parent-scoped layout does not.
legacy_tier() {
    [[ ! -f "$WAL" && ! -f "$CONTRACT" ]] || return 1
    [[ -f "$LEGACY_CONTRACT" ]]
}

# legacy_recover_tier — shadow tier for --recover: any legacy layout state
# (contract or .prev snapshot) with no parent-scoped WAL or contract.
legacy_recover_tier() {
    [[ ! -f "$WAL" && ! -f "$CONTRACT" ]] || return 1
    [[ -e "$LEGACY_SESSION_DIR" ]]
}

if [[ "$RECOVER" == 1 ]]; then
    if legacy_recover_tier; then
        if [[ -f "$LEGACY_CONTRACT" ]] && validate_contract "$LEGACY_CONTRACT"; then
            log_info "nothing to recover: legacy envelope present and valid"
            write_compat_hint "$SLUG" "$LEGACY_CONTRACT"
            push_pointer "$SLUG" "$LEGACY_CONTRACT"
            echo "SUMMARY status=noop ses_id=$SLUG contract=$LEGACY_CONTRACT"
            exit 0
        fi
        recover_envelope "$SLUG" "$LEGACY_CONTRACT"
        write_compat_hint "$SLUG" "$LEGACY_CONTRACT"
        push_pointer "$SLUG" "$LEGACY_CONTRACT"
        echo "SUMMARY status=recovered-legacy ses_id=$SLUG contract=$LEGACY_CONTRACT"
        exit 0
    fi
    if [[ -f "$CONTRACT" ]] && validate_contract "$CONTRACT"; then
        log_info "nothing to recover: parent-scoped envelope present and valid"
        stamp_schema "$CONTRACT" || die 1 "session-init.sh: cannot stamp \$schema on $CONTRACT"
        ensure_parent_pointer "$CONTRACT"
        write_compat_hint "$SLUG" "$CONTRACT"
        push_pointer "$SLUG" "$CONTRACT"
        echo "SUMMARY status=noop ses_id=$SLUG contract=$CONTRACT"
        exit 0
    fi
    recover_parent
    ensure_parent_pointer "$CONTRACT"
    write_compat_hint "$SLUG" "$CONTRACT"
    push_pointer "$SLUG" "$CONTRACT"
    echo "SUMMARY status=recovered ses_id=$SLUG contract=$CONTRACT"
    exit 0
fi

if [[ "$ACTIVATE_ONLY" == 1 ]]; then
    active_target=""
    if [[ -f "$CONTRACT" ]]; then
        active_target="$CONTRACT"
    elif [[ -f "$LEGACY_CONTRACT" ]]; then
        active_target="$LEGACY_CONTRACT"
    else
        die 1 "session-init.sh: --activate-only requires an existing contract: $CONTRACT"
    fi
    validate_contract "$active_target" || die 2 "session-init.sh: existing contract is corrupt: $active_target (run --recover)"
    if [[ "$active_target" == "$CONTRACT" ]]; then
        stamp_schema "$active_target" || die 1 "session-init.sh: cannot stamp \$schema on $active_target"
        ensure_parent_pointer "$active_target"
    fi
    write_compat_hint "$SLUG" "$active_target" force
    push_pointer "$SLUG" "$active_target"
    echo "SUMMARY status=activated ses_id=$SLUG contract=$active_target"
    exit 0
fi

if [[ "$SELF_HEAL_ONLY" == 1 ]]; then
    self_heal_visible_layout
    echo "SUMMARY status=self-heal slug=$SLUG visible_root=${VISIBLE_ROOT:-<unset>}"
    exit 0
fi
# Enforcement: self-heal the user-defined sandbox on every init. Never
# recreates the sandbox root; only missing pieces inside it are created.
self_heal_visible_layout

# Ensure mode — legacy shadow tier first: keep existing behavior for
# layouts that predate parent-scoped persistence.
if legacy_tier; then
    validate_contract "$LEGACY_CONTRACT" \
        || die 2 "session-init.sh: existing legacy contract is corrupt: $LEGACY_CONTRACT (run --recover)"
    log_info "legacy slug-canonical envelope found; serving as shadow tier: $LEGACY_CONTRACT"
    write_compat_hint "$SLUG" "$LEGACY_CONTRACT"
    push_pointer "$SLUG" "$LEGACY_CONTRACT"
    echo "SUMMARY status=reused ses_id=$SLUG contract=$LEGACY_CONTRACT"
    exit 0
fi

# Ensure mode — parent-scoped layout.
mkdir -p "$SESSION_DIR" "$POINTER_DIR" "$ASSET_DIR" \
    || die 1 "session-init.sh: cannot create parent-scoped layout under $ROOT"

# Canonical static assets + .sha256 sidecars at <root>/contract/.
install_asset "$TEMPLATE" "$TEMPLATE_ASSET" \
    || die 1 "session-init.sh: cannot install canonical template asset"
install_asset "$(wf_contract_schema)" "$SCHEMA_ASSET" \
    || die 1 "session-init.sh: cannot install canonical schema asset"

# WAL init — bootstrapped with one session.init commit when absent.
bootstrap_wal

if [[ -f "$CONTRACT" ]]; then
    validate_contract "$CONTRACT" \
        || die 2 "session-init.sh: parent-scoped contract is corrupt: $CONTRACT (run --recover)"
    stamp_schema "$CONTRACT" || die 1 "session-init.sh: cannot stamp \$schema on $CONTRACT"
    if contract_terminal "$CONTRACT"; then
        log_info "parent contract is COMPLETE (terminal); continue-session.sh owns COMPLETE -> INIT"
    fi
    ensure_parent_pointer "$CONTRACT"
    ensure_layout
    mirror_parent_pointers
    write_compat_hint "$SLUG" "$CONTRACT"
    push_pointer "$SLUG" "$CONTRACT"
    echo "SUMMARY status=reused ses_id=$SLUG contract=$CONTRACT wal=$WAL pointer=$PARENT_POINTER"
    exit 0
fi

derive_contract
if contract_terminal "$CONTRACT"; then
    log_info "derived contract is COMPLETE (terminal); continue-session.sh owns COMPLETE -> INIT"
fi
ensure_parent_pointer "$CONTRACT"
ensure_layout
mirror_parent_pointers
write_compat_hint "$SLUG" "$CONTRACT"
push_pointer "$SLUG" "$CONTRACT"
echo "SUMMARY status=initialized ses_id=$SLUG contract=$CONTRACT wal=$WAL pointer=$PARENT_POINTER"
exit 0
