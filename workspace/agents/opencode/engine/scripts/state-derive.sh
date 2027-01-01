#!/usr/bin/env bash
#
# state-derive.sh — parent-scoped WAL: derive / replay / recover / check
#
# Workflow-State-Engine v0.9.0 "Parent-Scoped Persistence" shard.
# Owns: scripts/state-derive.sh only. Dependencies: bash, jq, flock,
# sha256sum (+ coreutils date/mv/mkdir/awk). Self-contained by design: the
# legacy lib/resolve-session.sh resolves the older slug-canonical envelope
# and is intentionally not sourced here.
#
# Frozen interfaces (shared with parallel shards — must not drift):
#
#   WAL file   <root>/sessions/<parent>/wal.jsonl — append-only JSONL.
#              Entry: {seq:int, ts:ISO-8601, phase:"intent"|"commit",
#                      op:string, session_id:string, revision:int,
#                      agent:string, evidence:string|null,
#                      payload_sha256:64-hex[, payload:json]}.
#              Only phase=="commit" entries are applied. A dangling intent
#              (no LATER commit with the same op+session_id) is reported
#              but never applied.
#
#   Root       <root> argument wins; empty or "-" resolves to
#              $OPENCODE_WORKFLOW_ROOT, then <engine-root>/.opencode/workflow.
#              Legacy <root>/session/<slug>/ is tolerated as a shadow
#              compatibility tier. No deployment path is ever hardcoded.
#
#   Template   Read from the canonical asset path only
#              (<engine-root>/plugins/opencode-workflow-guard/contract/contract.template.json); it is
#              never copied into a runtime session dir.
#
#   Signals    stdout tags: WF_CONTRACT_MISSING (fail closed: no WAL,
#              unreadable/schema-invalid WAL, zero committed ops, missing
#              or unreadable template) and WF_WAL_RECOVERED (explicit
#              recovery). Exit codes: 0 ok / 2 usage / 3 fail-closed
#              missing input / 4 integrity violation.
#
#   Parent     <root>/sessions/parents/parent_ses_<id>.json carries
#              rules_sha256, which must equal sha256(rules/rules.json).
#              Parent ids are validated ^[A-Za-z0-9_-]{1,128}$ before any
#              path use, and --out must resolve inside <root>/sessions/
#              (the legacy <root>/session/ shadow tier is tolerated).
#
# Fold rules (contract = template defaults folded with committed ops):
#   - commits applied in ascending seq; every commit sets .revision;
#   - op matching state|transition (case-insensitive) with payload.state /
#     payload.to / state / to sets .state;
#   - payload {path: "a.b.c", value: ...} sets that dotted path;
#   - any other payload object: dotted keys become paths, object values
#     merge recursively into the target subtree, scalars are set;
#   - payload.session.task_id / payload.task_id / task_id land in
#     .session.task_id.
#
# payload_sha256 convention (verified by `check` AND enforced before folding
# in derive/recover): sha256 of the payload's canonical jq form, i.e.
# `jq -cS '.payload'`. Only recognized ops fold payloads (session.init,
# state/transition, child ops); dangling intents are reported, never applied.
#
# Locking: flock is held ONLY around the final write+rename of the derived
# contract; all computation happens before the lock is taken.

set -euo pipefail

EX_OK=0
EX_USAGE=2
EX_MISSING=3
EX_INTEGRITY=4

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENGINE_ROOT="${ENGINE_ROOT:-$(cd "$SCRIPT_DIR/.." && pwd)}"
TEMPLATE="$ENGINE_ROOT/plugins/opencode-workflow-guard/contract/contract.template.json"
RULES_FILE="$ENGINE_ROOT/rules/rules.json"

usage() {
    cat <<'EOF'
state-derive.sh — derive, replay, recover, check contracts from a parent-scoped WAL

Usage:
  state-derive.sh derive  <root|-> <parent> [--out PATH]
  state-derive.sh replay  <root|-> <parent>
  state-derive.sh recover <root|-> <parent> [--out PATH]
  state-derive.sh check   <root|-> <parent>

<root> empty or "-" resolves to $OPENCODE_WORKFLOW_ROOT, then
<engine-root>/.opencode/workflow. <parent> is the parent session id; its
WAL lives at <root>/sessions/<parent>/wal.jsonl (legacy <root>/session/
<parent>/wal.jsonl is tolerated as a shadow tier).

Exit codes: 0 ok | 2 usage | 3 fail-closed missing input (WF_CONTRACT_MISSING)
| 4 integrity violation (CHECK_FAIL).
EOF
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

# pointer_schema_ok POINTER SCHEMA — Draft 2020-12 validation of a registered
# parent pointer. Fail closed on a schema-invalid pointer; skip in the shadow
# tier when the schema asset or the validator is unavailable.
pointer_schema_ok() {
    local ptr="$1" schema="$2"
    [ -s "$schema" ] || return 0
    command -v python3 >/dev/null 2>&1 || return 0
    python3 - "$schema" "$ptr" <<'PY' >/dev/null 2>&1
import json, sys
try:
    import jsonschema
except ImportError:
    sys.exit(0)
try:
    with open(sys.argv[1]) as f:
        sch = json.load(f)
    with open(sys.argv[2]) as f:
        doc = json.load(f)
except Exception:
    sys.exit(1)
jsonschema.Draft202012Validator(sch).validate(doc)
PY
}

now_iso() { date -u +%Y-%m-%dT%H:%M:%SZ; }

# resolve_root ARG — argument wins, then env, then engine-relative default.
resolve_root() {
    local r="${1:-}"
    if [ -z "$r" ] || [ "$r" = "-" ]; then
        r="${OPENCODE_WORKFLOW_ROOT:-$ENGINE_ROOT/.opencode/workflow}"
    fi
    printf '%s' "$r"
}

# find_wal ROOT PARENT — print WAL path (new layout first, legacy shadow
# tier second); empty-file and missing files are both "no WAL".
find_wal() {
    local root="$1" parent="$2"
    local w
    for w in "$root/sessions/$parent/wal.jsonl" "$root/session/$parent/wal.jsonl"; do
        if [ -s "$w" ]; then
            printf '%s\n' "$w"
            return 0
        fi
    done
    return 1
}

# find_parent_pointer ROOT PARENT — registered parent pointer; tolerates
# both parent_ses_<base> and parent_<as-given> naming.
find_parent_pointer() {
    local root="$1" parent="$2"
    local base="${parent#ses_}"
    local p
    for p in \
        "$root/sessions/parents/parent_${parent}.json" \
        "$root/sessions/parents/parent_ses_${base}.json" \
        "$root/session/parents/parent_${parent}.json"; do
        if [ -s "$p" ]; then
            printf '%s\n' "$p"
            return 0
        fi
    done
    return 1
}

require_wal() {
    # No die here: dying inside a command substitution would swallow the
    # fail-closed tag. Callers report the missing tag themselves.
    find_wal "$1" "$2"
}

# validate_wal WAL — every line must be a schema-valid WAL entry (agent
# must be a string, evidence string|null; commit entries additionally
# carry a 64-hex payload_sha256); a zero-entry, unreadable or malformed
# WAL fails closed.
validate_wal() {
    local wal="$1"
    jq -es 'length > 0 and all(.[];
        (type == "object")
        and has("seq") and (.seq | type == "number")
        and has("ts") and (.ts | type == "string")
        and (.phase == "intent" or .phase == "commit")
        and has("op") and (.op | type == "string")
        and has("session_id") and (.session_id | type == "string")
        and has("revision") and (.revision | type == "number")
        and has("agent") and (.agent | type == "string")
        and has("evidence")
        and ((.evidence | type == "string") or (.evidence | type == "null"))
        and ((.phase != "commit")
             or (has("payload_sha256")
                 and (.payload_sha256 | type == "string")
                 and (.payload_sha256 | test("^[0-9a-f]{64}$")))))' "$wal" >/dev/null 2>&1 ||
        die_missing "WAL unreadable or schema-invalid: $wal"
}

# wal_partition WAL — {commits:[...], dangling:[...]} as one JSON doc.
# An intent is satisfied only by a LATER commit (higher seq) with the same
# op+session_id; anything else stays dangling and is never applied.
wal_partition() {
    local wal="$1"
    jq -es '
        (sort_by(.seq)) as $e
        | [$e[] | select(.phase == "commit")] as $commits
        | [$e[] | select(.phase == "intent")] as $intents
        | {
            commits: $commits,
            dangling: [
                $intents[]
                | . as $i
                | select([$commits[]
                          | select((.seq > $i.seq)
                                   and (.op == $i.op)
                                   and (.session_id == $i.session_id))]
                         | length == 0)
            ]
        }' "$wal"
}

# verify_payload_hashes COMMITS_JSON — trust boundary: every payload-carrying
# commit must match its recorded payload_sha256 (canonical form `jq -cS
# '.payload'`) BEFORE anything is folded into the derived contract. A commit
# without a recorded hash fails closed at validate_wal (exit 3,
# WF_CONTRACT_MISSING); a hash mismatch fails closed here (exit 4) —
# tampered payloads never reach fold_contract.
verify_payload_hashes() {
    local commits="$1" line want got
    while IFS= read -r line; do
        [ -n "$line" ] || continue
        want="$(printf '%s' "$line" | jq -r '.payload_sha256 // empty')"
        if [ -z "$want" ]; then
            die_missing "commit seq=$(printf '%s' "$line" | jq '.seq') missing payload_sha256"
        fi
        got="$(printf '%s' "$line" | jq -cS '.payload' | sha256sum | awk '{print $1}')"
        [ "$want" = "$got" ] ||
            die_integrity "payload_sha256 mismatch at seq=$(printf '%s' "$line" | jq '.seq'): recorded=$want actual=$got"
    done < <(printf '%s' "$commits" | jq -c '.[] | select(.payload != null)')
}

# fold_contract COMMITS_JSON — template defaults folded with committed ops.
fold_contract() {
    local commits="$1"
    # -n: the program never reads stdin; a bare jq invocation would silently
    # produce empty output (rc 0) when stdin is empty.
    jq -n --slurpfile tpl "$TEMPLATE" --argjson commits "$commits" '
        # wf_foldable_op — allow-list of ops whose payloads may fold into
        # the derived contract: session.init, child ops (register/archive)
        # and state/transition ops. Payloads of any other op are ignored
        # (the commit still bumps .revision); this keeps arbitrary dotted
        # setpath writes out of reach of unrecognized ops.
        def wf_foldable_op:
            ascii_downcase
            | (test("^session[._]init$")
               or test("^child[._](register|archive)$")
               or test("state|transition"));
        $tpl[0]
        | reduce ($commits | sort_by(.seq)[]) as $c (.;
            .revision = $c.revision
            | (if ($c.op | wf_foldable_op) then
            (if ($c.payload | type) == "object" then $c.payload else {} end) as $p
            | (if ($c.op | ascii_downcase | test("state|transition"))
               then (($p.state // $p.to // $c.state // $c.to) // null) as $st
                    | (if ($st != null) and (($st | type) == "string")
                       then .state = $st
                       else . end)
               else . end)
            | (if (($p | has("path")) and ($p | has("value")))
               then (if (($p.path | type) == "string")
                        and (($p.path | length) > 0)
                        and (($p.path | split(".") | map(length > 0)) | all)
                     then setpath(($p.path | split(".")); $p.value)
                     else . end)
               else reduce ($p | keys_unsorted[]) as $k (.;
                      if ($k | test("\\."))
                         and (($k | split(".") | map(length > 0)) | all)
                      then setpath($k | split("."); $p[$k])
                      elif (($p[$k] | type) == "object")
                      then setpath([$k]; ((getpath([$k]) // {}) * $p[$k]))
                      else setpath([$k]; $p[$k])
                      end)
               end)
            | ((if (($p.session | type) == "object") then $p.session.task_id else null end
                // $p.task_id
                // $c.task_id) // null) as $tid
            | (if $tid != null then setpath(["session", "task_id"]; $tid) else . end)
            else . end))
    '
}

# audit_line PARENT ENTRIES DANGLING — one recovery audit record.
audit_line() {
    jq -nc --arg ts "$(now_iso)" --arg sid "$1" \
        --argjson entries "$2" --argjson dangling "$3" '
        {ts: $ts, event: "wal_recovery", tag: "WF_WAL_RECOVERED",
         session_id: $sid, from: "wal",
         entries_applied: $entries, dangling_intents: $dangling,
         tool: "state-derive.sh"}'
}

# write_atomic OUT JSON — flock held ONLY around write+rename; the caller
# performs all computation before calling this.
write_atomic() {
    local out="$1" json="$2"
    local dir
    dir="$(dirname "$out")"
    mkdir -p "$dir"
    local lock="$dir/.state-derive.lock"
    local tmp
    # Unpredictable, O_EXCL-created temp name inside the target dir: a
    # concurrent process cannot pre-place a symlink at a predictable path.
    # flock still covers write+rename only.
    tmp="$(mktemp "$dir/.state-derive.XXXXXX")"
    exec 9>"$lock"
    flock -x 9
    printf '%s\n' "$json" >"$tmp"
    mv -f "$tmp" "$out"
    flock -u 9
    exec 9>&-
}

# check_out_scope OUT ROOT — --out trust boundary: runs before ANY path
# use, so invalid input exits 2 with no files created. Any ".." component
# is rejected outright; the resolved target must stay inside
# <root>/sessions/ (legacy <root>/session/ shadow tier tolerated).
check_out_scope() {
    local out="$1" root="$2" target base
    [ -n "$out" ] || return 0 # default target derives from the WAL location
    printf '%s' "$out" | awk 'BEGIN{RS="/"} $0==".." {found=1} END{exit found?1:0}' || {
        printf 'INVALID_OUT: %s (path traversal is not allowed)\n' "$out" >&2
        exit "$EX_USAGE"
    }
    case "$out" in
        /*) target="$out" ;;
        *) target="$PWD/$out" ;;
    esac
    case "$root" in
        /*) base="$root" ;;
        *) base="$PWD/$root" ;;
    esac
    while [ "$base" != "/" ] && [ "${base%/}" != "$base" ]; do base="${base%/}"; done
    case "$target" in
        "$base/sessions" | "$base/sessions"/* | "$base/session" | "$base/session"/*) : ;;
        *)
            printf 'INVALID_OUT: %s (must resolve inside %s/sessions/)\n' "$out" "$base" >&2
            exit "$EX_USAGE"
            ;;
    esac
}

# do_derive ROOT PARENT OUT RECOVER(0|1)
do_derive() {
    local root="$1" parent="$2" out="${3:-}" recover="${4:-0}"
    # Validate --out before anything else: exit 2, no files created.
    check_out_scope "$out" "$root"
    local wal
    wal="$(require_wal "$root" "$parent")" ||
        die_missing "no readable WAL for parent '$parent' under root '$root'"
    validate_wal "$wal"

    # Canonical template provenance: checked here (outside the fold's
    # command substitution) so the fail-closed tag reaches stdout.
    [ -s "$TEMPLATE" ] || die_missing "contract template not found: $TEMPLATE"
    jq -e 'type == "object"' "$TEMPLATE" >/dev/null 2>&1 ||
        die_missing "contract template unreadable or not a JSON object: $TEMPLATE"

    # Provenance guard: a registered parent pointer must not contradict the
    # live rules. An absent pointer means WAL-only derivation; `check` is
    # the tool that requires the pointer.
    local ptr
    if ptr="$(find_parent_pointer "$root" "$parent")"; then
        pointer_schema_ok "$ptr" "$ENGINE_ROOT/rules/parent_pointer.schema.json" ||
            die_integrity "parent pointer fails schema validation: $ptr"
        local expect actual
        expect="$(jq -r '.rules_sha256 // empty' "$ptr" 2>/dev/null || true)"
        if [ -n "$expect" ]; then
            # Fail closed: a registered digest with an unreadable rules
            # asset is an integrity violation, not a skipped check.
            if [ ! -s "$RULES_FILE" ]; then
                die_integrity "rules_sha256 unavailable ($ptr): rules asset missing or unreadable: $RULES_FILE"
            fi
            actual="$(sha256sum "$RULES_FILE" | awk '{print $1}')"
            [ "$expect" = "$actual" ] ||
                die_integrity "rules_sha256 mismatch ($ptr): pointer=$expect actual=$actual"
        fi
    fi

    local part commits commits_n dangling_n
    part="$(wal_partition "$wal")"
    commits="$(printf '%s' "$part" | jq -c '.commits')"
    commits_n="$(printf '%s' "$part" | jq '.commits | length')"
    dangling_n="$(printf '%s' "$part" | jq '.dangling | length')"
    [ "$commits_n" -gt 0 ] ||
        die_missing "zero committed ops in WAL for parent '$parent' ($dangling_n dangling intent(s) reported, never applied)"

    # Trust boundary: verify every payload hash BEFORE folding. This runs on
    # both derive and recover (the resolver reaches recover from read/hook
    # paths), so a tampered commit can never materialize into contract.json.
    verify_payload_hashes "$commits"

    local contract
    contract="$(fold_contract "$commits")"
    [ -n "$contract" ] || die_missing "fold produced an empty contract"
    jq -e 'type == "object"' >/dev/null 2>&1 <<<"$contract" ||
        die_missing "folded contract is not a JSON object"

    if [ "$recover" = "1" ]; then
        contract="$(printf '%s' "$contract" |
            jq --arg at "$(now_iso)" 'setpath(["session", "recovery"]; {from: "wal", at: $at})')"
    fi

    [ -n "$out" ] || out="$(dirname "$wal")/contract.json"
    write_atomic "$out" "$contract"

    if [ "$recover" = "1" ]; then
        printf '%s\n' "$(audit_line "$parent" "$commits_n" "$dangling_n")" \
            >>"$(dirname "$wal")/audit.jsonl"
        printf 'WF_WAL_RECOVERED: %s\n' "$out"
    else
        printf 'DERIVED: %s\n' "$out"
    fi
    printf '%s' "$contract" |
        jq -c '{state: .state, revision: .revision, task_id: .session.task_id}'
}

# do_replay ROOT PARENT — print committed ops in order; report dangling
# intents without applying them.
do_replay() {
    local root="$1" parent="$2"
    local wal
    wal="$(require_wal "$root" "$parent")" ||
        die_missing "no readable WAL for parent '$parent' under root '$root'"
    validate_wal "$wal"
    local part
    part="$(wal_partition "$wal")"
    printf 'WAL: %s\n' "$wal"
    echo "== committed ops (applied in seq order) =="
    printf '%s' "$part" | jq -r '.commits[] |
        "seq=\(.seq) ts=\(.ts) op=\(.op) session=\(.session_id) revision=\(.revision) agent=\(.agent) evidence=\(.evidence // "-")"'
    local commits_n dangling_n
    commits_n="$(printf '%s' "$part" | jq '.commits | length')"
    dangling_n="$(printf '%s' "$part" | jq '.dangling | length')"
    echo "== dangling intents (reported, never applied) =="
    if [ "$dangling_n" -gt 0 ]; then
        printf '%s' "$part" | jq -r '.dangling[] |
            "DANGLING seq=\(.seq) op=\(.op) session=\(.session_id) agent=\(.agent)"'
    else
        echo "(none)"
    fi
    printf 'summary: commits=%s dangling=%s\n' "$commits_n" "$dangling_n"
    [ "$commits_n" -gt 0 ] ||
        die_missing "zero committed ops in WAL for parent '$parent' ($dangling_n dangling intent(s) reported, never applied)"
}

# do_check ROOT PARENT — bidirectional FK + rules_sha256 + payload hashes.
do_check() {
    local root="$1" parent="$2"
    local wal
    wal="$(require_wal "$root" "$parent")" ||
        die_missing "no readable WAL for parent '$parent' under root '$root'"
    validate_wal "$wal"

    local ptr
    ptr="$(find_parent_pointer "$root" "$parent")" ||
        die_integrity "parent pointer not found for '$parent' under $root/sessions/parents/"
    jq -es 'length == 1 and (.[0] | type == "object")' "$ptr" >/dev/null 2>&1 ||
        die_integrity "parent pointer unreadable: $ptr"

    local sid expect actual
    sid="$(jq -r '.session_id // empty' "$ptr")"
    [ -n "$sid" ] || die_integrity "parent pointer missing session_id: $ptr"
    [ "$sid" = "$parent" ] ||
        die_integrity "parent pointer session_id '$sid' != requested parent '$parent'"

    # rules_sha256 integrity: pointer must match the live rules file.
    [ -s "$RULES_FILE" ] || die_integrity "rules file not found: $RULES_FILE"
    expect="$(jq -r '.rules_sha256 // empty' "$ptr")"
    [ -n "$expect" ] || die_integrity "parent pointer missing rules_sha256: $ptr"
    actual="$(sha256sum "$RULES_FILE" | awk '{print $1}')"
    [ "$expect" = "$actual" ] ||
        die_integrity "rules_sha256 mismatch: pointer=$expect actual=$actual"

    local part
    part="$(wal_partition "$wal")"

    # FK (forward): every child session committed to the WAL must be
    # registered in the parent pointer children[] reverse index. The
    # parent's own session_id is exempt (its own ops live here too).
    local wal_children reg_children unregistered
    wal_children="$(printf '%s' "$part" | jq -c --arg p "$parent" \
        '[.commits[].session_id] | unique | map(select(. != $p))')"
    reg_children="$(jq -c '.children // []' "$ptr")"
    jq -e 'type == "array"' >/dev/null 2>&1 <<<"$reg_children" ||
        die_integrity "parent children[] is not an array: $ptr"
    unregistered="$(jq -nc --argjson a "$wal_children" --argjson b "$reg_children" '$a - $b')"
    [ "$(jq 'length' <<<"$unregistered")" -eq 0 ] ||
        die_integrity "WAL session(s) missing from parent children[]: $unregistered"

    # FK (reverse): an existing on-disk child contract must point back at
    # the registered parent. A derived-only child (no contract file yet)
    # has nothing to verify and is skipped.
    local c cand cc pid
    while IFS= read -r c; do
        [ -n "$c" ] || continue
        cc=""
        for cand in \
            "$root/sessions/$c/contract.json" \
            "$root/session/$c/contract.json" \
            "$(dirname "$wal")/$c/contract.json"; do
            if [ -s "$cand" ]; then
                cc="$cand"
                break
            fi
        done
        [ -n "$cc" ] || continue
        pid="$(jq -r '(.parent_id // .session.parent_id // empty)' "$cc")"
        [ "$pid" = "$sid" ] ||
            die_integrity "child FK broken: $cc parent_id '$pid' != parent session_id '$sid'"
    done <<<"$wal_children"

    # payload_sha256 integrity: canonical form convention (jq -cS).
    local line want got
    while IFS= read -r line; do
        [ -n "$line" ] || continue
        want="$(printf '%s' "$line" | jq -r '.payload_sha256 // empty')"
        [ -n "$want" ] || continue
        got="$(printf '%s' "$line" | jq -cS '.payload' | sha256sum | awk '{print $1}')"
        [ "$want" = "$got" ] ||
            die_integrity "payload_sha256 mismatch at seq=$(printf '%s' "$line" | jq '.seq'): recorded=$want actual=$got"
    done < <(printf '%s' "$part" | jq -c '.commits[] | select(.payload != null)')

    printf 'CHECK_OK: parent=%s rules_sha256=%s children=%s commits=%s dangling=%s\n' \
        "$parent" "$expect" "$(jq 'length' <<<"$reg_children")" \
        "$(printf '%s' "$part" | jq '.commits | length')" \
        "$(printf '%s' "$part" | jq '.dangling | length')"
    [ "$(printf '%s' "$part" | jq '.dangling | length')" -eq 0 ] ||
        printf 'CHECK_WARN: %s dangling intent(s) present (reported, never applied)\n' \
            "$(printf '%s' "$part" | jq '.dangling | length')"
}

main() {
    local cmd="${1:-}"
    [ -n "$cmd" ] || {
        usage >&2
        exit "$EX_USAGE"
    }
    shift
    case "$cmd" in
        -h | --help | help)
            usage
            exit "$EX_OK"
            ;;
        derive | replay | recover | check) ;;
    *)
        usage >&2
        exit "$EX_USAGE"
        ;;
    esac

    local root="" parent="" out=""
    while [ $# -gt 0 ]; do
        case "$1" in
            --out)
                out="${2:-}"
                shift 2 || shift || true
                ;;
            -h | --help)
                usage
                exit "$EX_OK"
                ;;
            -)
                root="$1"
                shift
                ;;
            -*)
                usage >&2
                exit "$EX_USAGE"
                ;;
            *)
                if [ -z "$root" ]; then
                    root="$1"
                elif [ -z "$parent" ]; then
                    parent="$1"
                else
                    usage >&2
                    exit "$EX_USAGE"
                fi
                shift
                ;;
        esac
    done
    [ -n "$parent" ] || {
        usage >&2
        exit "$EX_USAGE"
    }
    # Trust boundary: the parent id is interpolated into WAL, pointer and
    # audit paths; reject traversal and metacharacters before any path use
    # (same convention as child-start.sh ID_RE/ID_MAX). Exit 2, no writes.
    if ! printf '%s' "$parent" | grep -Eq '^[A-Za-z0-9_-]{1,128}$'; then
        printf 'INVALID_PARENT: %s\n' "$parent" >&2
        usage >&2
        exit "$EX_USAGE"
    fi
    root="$(resolve_root "$root")"

    case "$cmd" in
        derive) do_derive "$root" "$parent" "$out" 0 ;;
        recover) do_derive "$root" "$parent" "$out" 1 ;;
        replay) do_replay "$root" "$parent" ;;
        check) do_check "$root" "$parent" ;;
    esac
}

main "$@"
