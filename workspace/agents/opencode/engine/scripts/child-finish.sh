#!/usr/bin/env bash
#
# child-finish.sh — parent-scoped WAL: archive a finished child session
#
# Workflow-State-Engine v0.9.0 "Parent-Scoped Persistence" shard.
# Owns: scripts/child-finish.sh only. Self-contained (like state-derive.sh):
# deps bash, jq, flock, sha256sum, cmp (+ coreutils date/mv/mkdir/cp/find).
#
# Frozen interfaces (shared with parallel shards — must not drift):
#
#   Archive    Archive-first: every file under <child>/ (except the
#              .archive/ tree itself) is copied to <child>/.archive/<stamp>/
#              and every copy is verified with cmp before the child_archive
#              op is committed. A MANIFEST.json records path, sha256,
#              size and cmp status per file. Default deletes NOTHING.
#
#   --prune    Shadow dry-run ONLY: prints "WOULD_DELETE: <path>" for each
#              prune candidate plus a PRUNE_SHADOW summary and exits 0. It
#              performs no archive, no WAL append and never deletes. There
#              is no shadow->enforce flip in this shard.
#
#   Deny-list  audit.jsonl, wal.jsonl, .archive/, journal.jsonl and
#              scores.jsonl are never prune candidates at any depth.
#
#   WAL        <root>/sessions/<parent>/wal.jsonl — op=child_archive is
#              appended two-phase (intent, then commit) under a brief
#              flock; seq/revision computed inside the lock. A committed
#              child_archive for the child makes a second finish fail with
#              an integrity error. Child ops carry no payload, so folding
#              them never mutates folded state.
#
#   Confinement/No child write ever touches the parent contract.json, and
#   transitions  no state transition is invoked (COMPLETE -> INIT stays
#              untouched); the parent contract hash is unchanged by child
#              activity.
#
#   Root       --root wins; empty or "-" resolves to $OPENCODE_WORKFLOW_ROOT,
#              then <engine-root>/.opencode/workflow. Never hardcoded.
#
#   Signals    stdout tags: CHILD_ARCHIVED, WOULD_DELETE, PRUNE_SHADOW.
#              Exit codes: 0 ok / 2 usage / 3 fail-closed missing input /
#              4 integrity violation.

set -euo pipefail

EX_OK=0
EX_USAGE=2
EX_MISSING=3
EX_INTEGRITY=4

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENGINE_ROOT="${ENGINE_ROOT:-$(cd "$SCRIPT_DIR/.." && pwd)}"

ID_RE='^[A-Za-z0-9_-]+$'
ID_MAX=128
# Prune deny-list: protected basenames, never deleted (nor proposed).
DENY_NAMES='.archive audit.jsonl wal.jsonl journal.jsonl scores.jsonl'

usage() {
    cat <<'EOF'
child-finish.sh — archive a finished child session (parent-scoped WAL)

Usage:
  child-finish.sh --parent PARENT --child CHILD [--root DIR|-] [--prune]
  child-finish.sh --help

--parent  Parent session id (owns the WAL).
--child   Finished child session id.
--root    Workflow root; empty or "-" resolves to $OPENCODE_WORKFLOW_ROOT,
          then <engine-root>/.opencode/workflow.
--prune   Shadow dry-run: prints WOULD_DELETE for each candidate and
          deletes nothing (no archive, no WAL append).

Default: copies every child file to <child>/.archive/<stamp>/ with
cmp-verified copies and a MANIFEST.json, then appends intent+commit
child_archive entries to the parent WAL. NOTHING is deleted. Deny-list
(audit.jsonl, wal.jsonl, .archive/, journal.jsonl, scores.jsonl) is never
a prune candidate. No state transition is invoked.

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

for _dep in jq flock sha256sum cmp mktemp; do
    command -v "$_dep" >/dev/null 2>&1 || {
        printf 'MISSING_DEP: %s\n' "$_dep"
        exit "$EX_USAGE"
    }
done

now_iso() { date -u +%Y-%m-%dT%H:%M:%SZ; }

valid_id() {
    local id="$1"
    [ -n "$id" ] || return 1
    [ "${#id}" -le "$ID_MAX" ] || return 1
    printf '%s' "$id" | grep -Eq "$ID_RE"
}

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

# deny_find_expr — find -prune expression protecting the deny-list at any
# depth. MUST be expanded UNQUOTED so find receives one arg per token.
deny_find_expr() {
    # Patterns are emitted UNQUOTED: the caller expands this unquoted into
    # the find command, and word splitting does not remove quote characters
    # - quoted output would make find match nothing and silently disable
    # the deny-list. $DENY_NAMES is a fixed literal set (no glob chars).
    local expr="" name first=1
    for name in $DENY_NAMES; do
        if [ "$first" = "1" ]; then
            expr=" -name $name"
            first=0
        else
            expr="$expr -o -name $name"
        fi
    done
    printf '( %s )' "$expr"
}

# wal_extremes / lock_wal / unlock_wal / append_entry — WAL discipline,
# identical semantics to child-start.sh (intent+commit under a brief lock).
# Unified WAL lock: ONE shared lock object for every appender of this WAL
# (<parent-dir>/.wal.lock — session-init.sh and child-start.sh open the
# same path), so concurrent bootstrap/registration/archive serialize.
wal_extremes() {
    WAL_MAX_SEQ="$(jq -s 'map(.seq) | max // 0' "$WAL")"
    WAL_MAX_REV="$(jq -s 'map(.revision) | max // 0' "$WAL")"
}

lock_wal() { exec 9>"$WAL_LOCK"; flock -x 9; }
unlock_wal() { flock -u 9; exec 9>&-; }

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

# child_archive_committed — true when the WAL already holds a committed
# child_archive op for this child (integrity guard against double finish).
child_archive_committed() {
    [ "$(jq -s --arg c "$CHILD" \
        '[.[] | select(.phase == "commit" and .op == "child_archive" and .session_id == $c)] | length' \
        "$WAL")" -gt 0 ]
}

# do_archive — copy every child file (except .archive/) to the stamp dir,
# cmp-verify each copy, then write the manifest.
do_archive() {
    local stamp arch rel dst sha bytes files_json manifest tmp
    stamp="$(date -u +%Y%m%dT%H%M%SZ)-$$"
    arch="$CHILD_DIR/.archive/$stamp"
    mkdir -p "$arch"
    files_json="[]"

    while IFS= read -r f; do
        [ -n "$f" ] || continue
        rel="${f#"$CHILD_DIR"/}"
        dst="$arch/$rel"
        mkdir -p "$(dirname "$dst")"
        cp -p "$f" "$dst"
        if ! cmp -s "$f" "$dst"; then
            die_integrity "archive copy verification failed (cmp): $rel"
        fi
        sha="$(sha256sum "$f" | awk '{print $1}')"
        bytes="$(wc -c <"$f" | tr -d '[:space:]')"
        files_json="$(jq -nc --argjson a "$files_json" --arg p "$rel" --arg s "$sha" --argjson b "$bytes" \
            '$a + [{path: $p, sha256: $s, bytes: $b, cmp: "verified"}]')"
    done < <(find "$CHILD_DIR" -mindepth 1 -name ".archive" -prune -o -type f -print | sort)

    manifest="$(jq -nc \
        --arg ts "$(now_iso)" --arg parent "$PARENT" --arg child "$CHILD" \
        --arg dir ".archive/$stamp" --argjson files "$files_json" \
        '{ts: $ts, parent: $parent, child: $child, archive: $dir,
          file_count: ($files | length), files: $files, cmp_verified: true,
          tool: "child-finish.sh"}')"
    # mktemp in the destination directory: a predictable staging name is
    # symlink-substitutable. The rename stays atomic (same filesystem).
    tmp="$(mktemp "$arch/.MANIFEST.XXXXXX")"
    printf '%s\n' "$manifest" >"$tmp"
    mv -f "$tmp" "$arch/MANIFEST.json"

    ARCH_STAMP="$stamp"
    ARCH_DIR="$arch"
    ARCH_COUNT="$(jq '.file_count' "$arch/MANIFEST.json")"
}

# do_prune_report — shadow dry-run; prints candidates, deletes nothing.
do_prune_report() {
    local n=0 rel
    while IFS= read -r p; do
        [ -n "$p" ] || continue
        rel="${p#"$CHILD_DIR"/}"
        printf 'WOULD_DELETE: %s\n' "$rel"
        n=$((n + 1))
    done < <(find "$CHILD_DIR" -mindepth 1 $(deny_find_expr) -prune -o -print | sort)
    printf 'PRUNE_SHADOW: %s candidate(s); deleted=0 (shadow mode: nothing is ever deleted; deny-list enforced)\n' "$n"
}

main() {
    local parent="" child="" root_arg="" prune=0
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
            --prune)
                prune=1
                shift
                ;;
            *)
                die_usage "unknown argument: $1"
                ;;
        esac
    done

    [ -n "$parent" ] || die_usage "--parent is required"
    [ -n "$child" ] || die_usage "--child is required"
    valid_id "$parent" || die_usage "invalid parent id '$parent' (must match ${ID_RE}, max ${ID_MAX} chars)"
    valid_id "$child" || die_usage "invalid child id '$child' (must match ${ID_RE}, max ${ID_MAX} chars)"

    ROOT="$(resolve_root "$root_arg")" || exit "$?"
    PARENT="$parent"
    CHILD="$child"
    CHILD_DIR="$ROOT/sessions/$PARENT/$CHILD"
    WAL="$ROOT/sessions/$PARENT/wal.jsonl"
    WAL_LOCK="$ROOT/sessions/$PARENT/.wal.lock"

    [ -d "$CHILD_DIR" ] || die_missing "child directory not found: $CHILD_DIR"

    # Shadow prune: report-only, no side effects at all.
    if [ "$prune" = "1" ]; then
        do_prune_report
        exit "$EX_OK"
    fi

    # Mutating path requires a parent WAL to append to.
    [ -s "$WAL" ] || die_missing "parent WAL not found or empty: $WAL"

    child_archive_committed &&
        die_integrity "child already finished (committed child_archive present in WAL): $CHILD"

    # Archive FIRST, WAL ops second.
    do_archive

    local seq_intent seq_commit
    lock_wal
    if child_archive_committed; then
        unlock_wal
        die_integrity "child already finished (committed child_archive present in WAL): $CHILD"
    fi
    seq_intent="$(append_entry intent child_archive child-finish.sh "archive:$ARCH_STAMP")"
    unlock_wal
    lock_wal
    seq_commit="$(append_entry commit child_archive child-finish.sh "archive:$ARCH_STAMP")"
    unlock_wal

    printf 'CHILD_ARCHIVED: %s\n' "$ARCH_DIR"
    printf 'WAL: %s op=child_archive intent_seq=%s commit_seq=%s files=%s\n' \
        "$WAL" "$seq_intent" "$seq_commit" "$ARCH_COUNT"
    printf 'PRUNE: skipped (shadow mode — nothing deleted; run with --prune for a dry-run report)\n'
}

main "$@"
