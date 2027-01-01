#!/usr/bin/env bash
#
# child-start.sh — parent-scoped WAL: register and materialize a child session
#
# Workflow-State-Engine v0.9.0 "Parent-Scoped Persistence" shard.
# Owns: scripts/child-start.sh only. Self-contained (like state-derive.sh):
# deps bash, jq, flock, sha256sum (+ coreutils date/mv/mkdir/awk).
#
# Frozen interfaces (shared with parallel shards — must not drift):
#
#   Root       --root wins; empty or "-" resolves to $OPENCODE_WORKFLOW_ROOT,
#              then <engine-root>/.opencode/workflow (SCRIPT_DIR-derived; no
#              deployment path is ever hardcoded).
#
#   WAL        <root>/sessions/<parent>/wal.jsonl — append-only JSONL.
#              Entry: {seq:int, ts:ISO-8601, phase:"intent"|"commit",
#              op:string, session_id:string, revision:int, agent:string,
#              evidence:string|null, payload_sha256:64-hex}. child-start
#              writes op=child_register two-phase: intent under a brief
#              flock before materialization, commit after success. Child
#              ops carry no payload, so folding them never mutates folded
#              state; a failed start leaves a dangling intent which
#              derive/check report but never apply.
#
#   Child dir  <root>/sessions/<parent>/<child>/. Every child write stays
#              inside it (TMPDIR is bound to <child>/.tmp for the run). The
#              parent contract.json is never written, so the parent
#              contract hash is unchanged by child activity.
#
#   Envelope   Materialized by scripts/state-derive.sh derive --out only.
#              The contract template is never copied and
#              session-isolation-guard.sh is never used (that guard copies
#              a schema file into the envelope, violating the
#              no-template-in-session-dir rule). The derived contract is
#              then stamped: .session.parent_id = parent session_id,
#              .session.session_id = child id, .session.session_type =
#              "child", .session.children = [].
#
#   Pointer    <root>/sessions/parents/parent_<parent>.json — children[] is
#              the derived reverse index; registration extends it (unique)
#              inside the WAL flock. rules_sha256 is owned by parent
#              registration and is never rewritten here.
#
#   Signals    stdout tag: CHILD_REGISTERED. Exit codes: 0 ok / 2 usage /
#              3 fail-closed missing input / 4 integrity violation.
#
# Validation order: both ids, root resolution, parent WAL, parent pointer,
# child-not-exists — ALL before the child directory is created, so an
# invalid child id exits nonzero with no partial directory.

set -euo pipefail

EX_OK=0
EX_USAGE=2
EX_MISSING=3
EX_INTEGRITY=4

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENGINE_ROOT="${ENGINE_ROOT:-$(cd "$SCRIPT_DIR/.." && pwd)}"
source "$SCRIPT_DIR/lib/plugin-assets.sh"
DERIVE="$SCRIPT_DIR/state-derive.sh"

ID_RE='^[A-Za-z0-9_-]+$'
ID_MAX=128

usage() {
    cat <<'EOF'
child-start.sh — register a child session under a parent-scoped WAL

Usage:
  child-start.sh --parent PARENT --child CHILD [--root DIR|-]
  child-start.sh --help

--parent  Parent session id (owns the WAL at <root>/sessions/<parent>/wal.jsonl).
--child   New child session id (^[A-Za-z0-9_-]+$, max 128 chars).
--root    Workflow root; empty or "-" resolves to $OPENCODE_WORKFLOW_ROOT,
          then <engine-root>/.opencode/workflow.

Creates <root>/sessions/<parent>/<child>/ with a derived contract.json
(session.parent_id = parent session_id), appends intent+commit
child_register entries to the parent WAL, and extends the parent pointer
children[] reverse index. The parent contract.json is never written.

Exit codes: 0 ok | 2 usage | 3 fail-closed missing input | 4 integrity.
EOF
}

die_usage() {
    printf 'USAGE: %s\n' "$*" >&2
    exit "$EX_USAGE"
}

die_missing() {
    printf 'WF_CONTRACT_MISSING: %s\n' "$*"
    exit "$EX_MISSING"
}

die_integrity() {
    printf 'CHECK_FAIL: %s\n' "$*"
    exit "$EX_INTEGRITY"
}

for _dep in jq flock sha256sum mktemp; do
    command -v "$_dep" >/dev/null 2>&1 || {
        printf 'MISSING_DEP: %s\n' "$_dep"
        exit "$EX_USAGE"
    }
done
[ -e "$DERIVE" ] || die_missing "state-derive.sh not found: $DERIVE"

now_iso() { date -u +%Y-%m-%dT%H:%M:%SZ; }

valid_id() {
    local id="$1"
    [ -n "$id" ] || return 1
    [ "${#id}" -le "$ID_MAX" ] || return 1
    printf '%s' "$id" | grep -Eq "$ID_RE"
}

# resolve_root ARG — argument wins, then env, then engine-relative default;
# the root must already exist (fail-closed otherwise).
resolve_root() {
    local r="${1:-}"
    if [ -z "$r" ] || [ "$r" = "-" ]; then
        r="${OPENCODE_WORKFLOW_ROOT:-$ENGINE_ROOT/.opencode/workflow}"
    fi
    if [ ! -d "$r" ]; then
        printf 'WF_CONTRACT_MISSING: workflow root not found: %s\n' "$r"
        return "$EX_MISSING"
    fi
    (cd "$r" >/dev/null 2>&1 && pwd)
}

# wal_extremes — max seq and max revision in the WAL; caller holds the lock.
wal_extremes() {
    WAL_MAX_SEQ="$(jq -s 'map(.seq) | max // 0' "$WAL")"
    WAL_MAX_REV="$(jq -s 'map(.revision) | max // 0' "$WAL")"
}

# Unified WAL lock: ONE shared lock object for every appender of this WAL
# (<parent-dir>/.wal.lock - session-init.sh opens the same path). flock on
# the WAL fd itself was a second, incompatible lock domain: a concurrent
# bootstrap could compute and append a colliding seq/revision.
lock_wal() { exec 9>"$WAL_LOCK"; flock -x 9; }
unlock_wal() { flock -u 9; exec 9>&-; }

# append_entry PHASE OP AGENT EVIDENCE — append one WAL entry; seq and
# revision are computed inside the caller's flock; prints the new seq.
# Child ops carry no payload; payload_sha256 follows the canonical
# convention (sha256 of jq -cS '.payload', i.e. of canonical null here).
append_entry() {
    local phase="$1" op="$2" agent="$3" evidence="$4"
    local seq rev ts entry hash full
    wal_extremes
    seq=$((WAL_MAX_SEQ + 1))
    rev=$((WAL_MAX_REV + 1))
    ts="$(now_iso)"
    entry="$(jq -nc \
        --argjson seq "$seq" --arg ts "$ts" --arg phase "$phase" \
        --arg op "$op" --arg sid "$CHILD" --argjson rev "$rev" \
        --arg agent "$agent" --arg ev "$evidence" \
        '{seq: $seq, ts: $ts, phase: $phase, op: $op, session_id: $sid,
          revision: $rev, agent: $agent, evidence: $ev}')"
    hash="$(printf '%s' "$entry" | jq -cS '.payload' | sha256sum | awk '{print $1}')"
    full="$(jq -nc --argjson e "$entry" --arg h "$hash" '$e + {payload_sha256: $h}')"
    printf '%s\n' "$full" >>"$WAL"
    printf '%s' "$seq"
}

# pointer_add_child — extend parent pointer children[] (unique); caller
# holds the shared WAL lock so concurrent registrations serialize.
pointer_add_child() {
    local next tmp
    next="$(jq --arg c "$CHILD" '.children = ((.children // []) + [$c] | unique)' "$PTR")"
    jq -e '.children | type == "array"' >/dev/null 2>&1 <<<"$next" ||
        die_integrity "pointer children[] update produced a non-array: $PTR"
    # mktemp in the destination directory: a predictable staging name is
    # symlink-substitutable. The rename stays atomic (same filesystem).
    tmp="$(mktemp "$PTR_DIR/.child-start.XXXXXX")"
    printf '%s\n' "$next" >"$tmp"
    mv -f "$tmp" "$PTR"
}

# stamp_child_identity — confine the child's identity fields to its own
# contract; atomic tmp+mv inside the child dir.
stamp_child_identity() {
    # mktemp in the destination directory (predictable staging names are
    # symlink-substitutable); atomic rename preserved.
    local tmp
    tmp="$(mktemp "$CHILD_DIR/.contract.XXXXXX")"
    jq --arg pid "$PARENT" --arg cid "$CHILD" '
        .session.parent_id = $pid
        | .session.session_id = $cid
        | .session.session_type = "child"
        | .session.children = []' "$CHILD_DIR/contract.json" >"$tmp"
    mv -f "$tmp" "$CHILD_DIR/contract.json"
}

do_start() {
    local seq_intent seq_commit

    # 1. Intent + pointer reverse index in ONE critical section.
    lock_wal
    if [ ! -s "$WAL" ]; then
        unlock_wal
        die_missing "parent WAL empty or missing: $WAL"
    fi
    # Duplicate-child re-check INSIDE the registration critical section:
    # the pre-lock check in main() is advisory only. Concurrent starts
    # serialize here and a child whose directory already exists exits
    # (CHECK_FAIL, exit 4) before any append or pointer mutation.
    if [ -e "$CHILD_DIR" ]; then
        unlock_wal
        die_integrity "child directory already exists: $CHILD_DIR"
    fi
    seq_intent="$(append_entry intent child_register child-start.sh "child-start:$CHILD")"
    pointer_add_child
    unlock_wal

    # 2. Materialize the child envelope from the parent WAL. On failure the
    #    intent stays dangling: derive/check report it but never apply it.
    local derive_out rc
    # Non-negated condition: in the else branch $? is the derive tool's own
    # exit status. The old negated form made $? 0 on failure, so a failed
    # derivation exited 0 and callers saw a success that never happened.
    # Dangling-intent semantics are unchanged: the intent stays, derive/
    # check report it but never apply it.
    if derive_out="$("$DERIVE" derive "$ROOT" "$PARENT" --out "$CHILD_DIR/contract.json")"; then
        :
    else
        rc=$?
        printf 'WF_CONTRACT_MISSING: derive failed rc=%s seq_intent=%s\n' "$rc" "$seq_intent" >&2
        exit "$rc"
    fi

    # 3. Stamp child identity (all writes confined to the child dir).
    stamp_child_identity

    # 4. Commit the registration.
    lock_wal
    seq_commit="$(append_entry commit child_register child-start.sh "child-start:$CHILD")"
    unlock_wal

    printf 'CHILD_REGISTERED: %s\n' "$CHILD_DIR"
    printf 'WAL: %s op=child_register intent_seq=%s commit_seq=%s\n' \
        "$WAL" "$seq_intent" "$seq_commit"
    printf 'TMPDIR: %s\n' "$CHILD_DIR/.tmp"
}

main() {
    local parent="" child="" root_arg=""
    while [ $# -gt 0 ]; do
        case "$1" in
            -h | --help | help)
                usage
                exit "$EX_OK"
                ;;
            --parent)
                [ $# -ge 2 ] || die_usage "--parent requires a value"
                parent="$2"
                shift 2
                ;;
            --child)
                [ $# -ge 2 ] || die_usage "--child requires a value"
                child="$2"
                shift 2
                ;;
            --root)
                [ $# -ge 2 ] || die_usage "--root requires a value"
                root_arg="$2"
                shift 2
                ;;
            *)
                die_usage "unknown argument: $1"
                ;;
        esac
    done

    # Validation: nothing below may create the child directory before all
    # checks pass.
    [ -n "$parent" ] || die_usage "--parent is required"
    [ -n "$child" ] || die_usage "--child is required"
    valid_id "$parent" || die_usage "invalid parent id '$parent' (must match ${ID_RE}, max ${ID_MAX} chars)"
    valid_id "$child" || die_usage "invalid child id '$child' (must match ${ID_RE}, max ${ID_MAX} chars)"
    [ "$parent" != "$child" ] || die_usage "child id must differ from parent id"

    ROOT="$(resolve_root "$root_arg")" || exit "$?"
    PARENT="$parent"
    CHILD="$child"
    WAL="$ROOT/sessions/$PARENT/wal.jsonl"
    WAL_LOCK="$ROOT/sessions/$PARENT/.wal.lock"
    PTR_DIR="$ROOT/sessions/parents"
    CHILD_DIR="$ROOT/sessions/$PARENT/$CHILD"

    [ -s "$WAL" ] || die_missing "parent WAL not found or empty: $WAL (register the parent first)"

    local cand
    PTR=""
    for cand in "$PTR_DIR/parent_${PARENT}.json" "$PTR_DIR/parent_ses_${PARENT#ses_}.json"; do
        if [ -s "$cand" ]; then
            PTR="$cand"
            break
        fi
    done
    [ -n "$PTR" ] || die_missing "parent pointer not found under $PTR_DIR for '$PARENT'"
    jq -e 'type == "object" and has("session_id")' "$PTR" >/dev/null 2>&1 ||
        die_integrity "parent pointer unreadable or missing session_id: $PTR"
    local ptr_sid
    ptr_sid="$(jq -r '.session_id' "$PTR")"
    [ "$ptr_sid" = "$PARENT" ] ||
        die_integrity "parent pointer session_id '$ptr_sid' != requested parent '$PARENT': $PTR"

    # Stale-pointer guard (state-derive.sh parity): the pointer must pin
    # the LIVE rules asset before any registration - same source as the
    # stamp written by session-init.sh (wf_rules_file). A stale or
    # unstamped pointer fails closed (CHECK_FAIL, exit 4) BEFORE the
    # intent append, so no child ever registers against stale rules and
    # no dangling intent is left behind.
    local ptr_sha live_rules_sha
    ptr_sha="$(jq -r '.rules_sha256 // empty' "$PTR")"
    [ -n "$ptr_sha" ] ||
        die_integrity "parent pointer missing rules_sha256 stamp: $PTR"
    local RULES_FILE="${WF_RULES_FILE:-$(wf_rules_file)}"
    # { ...; || true; } : under set -euo pipefail a failing sha256sum
    # (unreadable asset) would otherwise kill the script silently with rc=1
    # before the guard below can fail closed (CHECK_FAIL, exit 4).
    live_rules_sha="$( { sha256sum -- "$RULES_FILE" 2>/dev/null || true; } | awk '{print $1}')"
    [ -n "$live_rules_sha" ] ||
        die_integrity "live rules asset unreadable: $RULES_FILE"
    [ "$ptr_sha" = "$live_rules_sha" ] ||
        die_integrity "parent pointer stale: rules_sha256 mismatch (pointer=${ptr_sha:0:12}... live=${live_rules_sha:0:12}...): $PTR"

    if [ -e "$CHILD_DIR" ]; then
        die_integrity "child directory already exists: $CHILD_DIR"
    fi

    do_start
}

main "$@"
