#!/usr/bin/env bash
#
# lib/common.sh — Canonical shared helpers for engine/scripts (MOD phase 1)
#
# Sourced by scripts/*.sh as:
#   source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/common.sh"
#
# Canonical logging semantics (dominant toolkit convention):
#   log_pass/log_ok  "  [PASS]/[OK] <msg>"  GREEN,  stdout, always prints
#   log_fail         "  [FAIL] <msg>"       RED,    stdout, always prints
#   log_info         "  [INFO] <msg>"       YELLOW, stdout, always prints
#   log_warn         "  [WARN] <msg>"       YELLOW, stdout, always prints
#   log_verbose      "  [VERB] <msg>"       CYAN,   stdout, only when VERBOSE=true
#   log_dry          "  [DRY-RUN] <msg>"    CYAN,   stdout, always prints
#
# Deliberately NOT centralized (semantics differ; scripts keep local versions):
#   counter/strict-mode logging  (check-cross-references.sh, validate-toolkit.sh,
#                                check-conventions.sh, check-doc-style.sh)
#   JSON output mode             (health-check.sh)
#   stderr-stream logging        (auto-score.sh, self-healing-retry.sh, session-lock.sh)
#   glyph format (✗/ℹ)           (contract-enforcer.sh, scheduled-runner.sh)
#   EXIT_CODE-setting variants   (snapshot-contract.sh, self-repair.sh,
#                                archive-sessions.sh, session-lock.sh)
#   fancy log_section variants   (decision-journal.sh, prototype-mode.sh, ...)

# Re-sourcing is a no-op (guard must be an if — a bare `&& return` would
# return nonzero under `set -e` on first load).
if [[ -n "${_LCOMMON_Sourced:-}" ]]; then
    return 0
fi
_LCOMMON_Sourced=1

_LCOMMON_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# The engine shim hands over its root; standalone use falls back to the
# plugin's own location.
_LCOMMON_ENGINE_ROOT="${_WF_SHIM_ENGINE_ROOT:-$(cd "$_LCOMMON_LIB_DIR/../../.." && pwd)}"
# Accessors: the engine locator when running under engine scripts, otherwise
# the plugin's own facade (standalone use).
if [[ -f "$_LCOMMON_LIB_DIR/plugin-assets.sh" ]]; then
    # shellcheck disable=SC1091
    source "$_LCOMMON_LIB_DIR/plugin-assets.sh"
elif [[ -f "$_LCOMMON_LIB_DIR/../api.sh" ]]; then
    # shellcheck disable=SC1091
    source "$_LCOMMON_LIB_DIR/../api.sh"
fi
_LCOMMON_RULES_FILE=""
if command -v wf_rules_file >/dev/null 2>&1; then
    _LCOMMON_RULES_FILE="$(wf_rules_file 2>/dev/null || true)"
elif command -v getPolicyRules >/dev/null 2>&1; then
    _LCOMMON_RULES_FILE="$(getPolicyRules 2>/dev/null || true)"
fi

# ── Colors ──────────────────────────────────────────────────────────────────
# Only set when not already defined by the sourcing script; empty when stdout
# is not a terminal. Scripts that define colors after sourcing always win.
if [[ -z "${NC:-}" ]]; then
    if [[ -t 1 ]]; then
        RED='\033[0;31m'
        GREEN='\033[0;32m'
        YELLOW='\033[1;33m'
        CYAN='\033[0;36m'
        NC='\033[0m'
    else
        RED=''
        GREEN=''
        YELLOW=''
        CYAN=''
        NC=''
    fi
fi

# ── Logging helpers ─────────────────────────────────────────────────────────
log_pass() { echo -e "  ${GREEN}[PASS]${NC} $*"; }
log_ok() { log_pass "$@"; }
log_fail() { echo -e "  ${RED}[FAIL]${NC} $*"; }
log_info() { echo -e "  ${YELLOW}[INFO]${NC} $*"; }
log_warn() { echo -e "  ${YELLOW}[WARN]${NC} $*"; }
log_verbose() { if [[ "${VERBOSE:-false}" == true ]]; then echo -e "  ${CYAN}[VERB]${NC} $*"; fi; }
log_dry() { echo -e "  ${CYAN}[DRY-RUN]${NC} $*"; }

# ── Violations counter ──────────────────────────────────────────────────────
# Shared counter for checker scripts that do not need the full
# counter/strict-mode logging family.
init_violations() { VIOLATIONS=0; }
bump_violations() { VIOLATIONS=$((VIOLATIONS + 1)); }

# require_option_value SCRIPT OPTION VALUE
# Reject absent, empty, or option-shaped values before strict-mode expansion.
require_option_value() {
    local script_name="${1##*/}"
    local option="$2"
    local value="${3-}"
    if [[ -z "$value" || "$value" == --* ]]; then
        printf '%s: %s requires a value\n' "$script_name" "$option" >&2
        return 2
    fi
}

# acquire_file_lock PATH [TIMEOUT_SECONDS]
# Use atomic directory creation so the same lock contract works without flock.
_LCOMMON_FILE_LOCK_DIR=""
_LCOMMON_FILE_LOCK_TOKEN=""
acquire_file_lock() {
    local path="${1:-}"
    local timeout="${2:-30}"
    local lock_dir parent_dir start token
    if [[ -z "$path" || ! "$timeout" =~ ^[0-9]+$ ]]; then
        printf 'acquire_file_lock: expected a path and non-negative timeout\n' >&2
        return 2
    fi
    if [[ -n "$_LCOMMON_FILE_LOCK_DIR" ]]; then
        printf 'acquire_file_lock: a file lock is already held: %s\n' "$_LCOMMON_FILE_LOCK_DIR" >&2
        return 1
    fi
    lock_dir="${path}.lockdir"
    [[ "$lock_dir" == -* ]] && lock_dir="./$lock_dir"
    parent_dir="$(dirname "$lock_dir")"
    if [[ ! -d "$parent_dir" || ! -w "$parent_dir" ]]; then
        printf 'ERROR: Cannot create lock directory: %s\n' "$lock_dir" >&2
        return 1
    fi
    start=$SECONDS
    while :; do
        if mkdir "$lock_dir" 2>/dev/null; then
            token="${BASHPID:-$$}-$RANDOM-$RANDOM"
            if ! printf '%s\n' "$token" > "$lock_dir/owner"; then
                rmdir "$lock_dir" 2>/dev/null || true
                printf 'ERROR: Cannot record lock ownership: %s\n' "$lock_dir" >&2
                return 1
            fi
            _LCOMMON_FILE_LOCK_DIR="$lock_dir"
            _LCOMMON_FILE_LOCK_TOKEN="$token"
            return 0
        fi
        if (( SECONDS - start >= timeout )); then
            printf 'ERROR: Timed out acquiring lock: %s\n' "$lock_dir" >&2
            return 1
        fi
        sleep 0.02
    done
}

release_file_lock() {
    [[ -n "$_LCOMMON_FILE_LOCK_DIR" ]] || return 0
    local lock_dir="$_LCOMMON_FILE_LOCK_DIR"
    local token="$_LCOMMON_FILE_LOCK_TOKEN"
    local current_token dead_dir
    # Idempotent release: another cleanup path may already have removed it.
    if [[ ! -d "$lock_dir" ]]; then
        _LCOMMON_FILE_LOCK_DIR=""
        _LCOMMON_FILE_LOCK_TOKEN=""
        return 0
    fi
    if [[ ! -f "$lock_dir/owner" ]]; then
        # Ownerless lockdir (crashed releaser or external interference): reclaim
        # it when empty so waiters are not stuck until timeout. No ownership
        # proof exists either way, so this stays an idempotent release.
        rmdir "$lock_dir" 2>/dev/null || true
        _LCOMMON_FILE_LOCK_DIR=""
        _LCOMMON_FILE_LOCK_TOKEN=""
        return 0
    fi
    if ! IFS= read -r current_token < "$lock_dir/owner" || [[ "$current_token" != "$token" ]]; then
        printf 'ERROR: Lock ownership changed before release: %s (process %s expected %s, found %s)\n' \
            "$lock_dir" "${BASHPID:-$$}" "$token" "${current_token:-UNOWNED}" >&2
        return 1
    fi
    # Atomic release: rename the lockdir out of the contested namespace in one
    # syscall. Waiters can only re-acquire after the rename, and their mkdir
    # then creates a fresh directory this releaser never touches again, so no
    # waiter can observe a half-released lock.
    dead_dir="${lock_dir}.released.${BASHPID:-$$}.$RANDOM$RANDOM"
    if mv -- "$lock_dir" "$dead_dir" 2>/dev/null; then
        rm -f -- "$dead_dir/owner" 2>/dev/null || true
        rmdir -- "$dead_dir" 2>/dev/null || rm -rf -- "$dead_dir" 2>/dev/null || true
    fi
    # A vanished lockdir between the checks and the rename stays idempotent:
    # this releaser never mutates a directory it does not own.
    _LCOMMON_FILE_LOCK_DIR=""
    _LCOMMON_FILE_LOCK_TOKEN=""
    return 0
}

# ── rules.json store_in resolution ─────────────────────────────────────────
# store_in_path DOTTED_PATH [FALLBACK] [RULES_FILE]
#
# Prints the raw `store_in` string found at DOTTED_PATH (dot-separated keys,
# e.g. "feedback.feedback_loop.store_in") inside RULES_FILE, or FALLBACK when
# the path is missing or null. The value is returned as-is — callers resolve
# relative paths against their own project/engine root.
#
# Default RULES_FILE is the engine root resolved relative to this lib file
# (works both from the repo checkout and from /opt/engine in the container).
# Dependency-light: plain jq, guarded by command -v.
store_in_path() {
    local dotted="$1"
    local fallback="${2:-}"
    local rules="${3:-$_LCOMMON_RULES_FILE}"
    local p=""
    if [[ -n "$dotted" && -f "$rules" ]] && command -v jq &>/dev/null; then
        p="$(jq -r --arg d "$dotted" 'getpath($d | split(".")) // empty' "$rules" 2>/dev/null || true)"
    fi
    if [[ -z "$p" || "$p" == "null" ]]; then
        p="$fallback"
    fi
    printf '%s\n' "$p"
}
