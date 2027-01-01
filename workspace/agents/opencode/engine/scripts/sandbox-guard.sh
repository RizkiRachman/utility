#!/usr/bin/env bash
# sandbox-guard.sh - session-scoped scratch workspace enforcement.
#
# The runtime workspace is already the sandbox root. A session gets one
# directory directly below it; child sessions nest below their parent.
# OPENCODE_WORKSPACE pins the root so a clone's own workspace/sandbox marker
# cannot create a second sandbox level.
#
# Usage:
#   sandbox-guard.sh check
#   sandbox-guard.sh session [SESSION_ID] [--json]
#   sandbox-guard.sh isolation [SESSION_ID] PATH
#   sandbox-guard.sh self-test

set -uo pipefail
umask 077

is_marker_dir() { [ -f "$1/README.md" ] || [ -f "$1/.gitignore" ]; }

canonical_dir() {
  (cd "$1" 2>/dev/null && pwd -P)
}

find_sandbox_root() {
  local d="$PWD" found=""
  while :; do
    if [ "$(basename "$d")" = "sandbox" ] && is_marker_dir "$d"; then
      found="$d"
    fi
    [ "$d" = "/" ] && break
    d="$(dirname "$d")"
  done
  [ -n "$found" ] || return 1
  printf "%s\n" "$found"
}

find_repo_root() {
  local d="$PWD"
  while :; do
    [ -e "$d/.git" ] && { printf "%s\n" "$d"; return 0; }
    [ "$d" = "/" ] && return 1
    d="$(dirname "$d")"
  done
}

sandbox_root() {
  local root repo
  root="${OPENCODE_WORKSPACE:-${OPENCODE_SANDBOX_ROOT:-${WORKFLOW_SANDBOX_ROOT:-}}}"
  if [ -z "$root" ] && [ -n "${WORKFLOW_SESSION_ROOT:-}" ]; then
    root="$(dirname "${WORKFLOW_SESSION_ROOT%/}")"
  fi
  if [ -z "$root" ] && root="$(find_sandbox_root)"; then
    :
  elif [ -z "$root" ] && repo="$(find_repo_root)"; then
    if [ -d "$repo/workspace/sandbox" ]; then
      root="$repo/workspace/sandbox"
    else
      root="$repo/sandbox"
    fi
  fi
  # Default when the user defined no env var and mounted no volume: the
  # OpenCode data directory, which always exists and is writable.
  if [ -z "$root" ]; then
    root="${XDG_DATA_HOME:-${HOME:-/home/node}/.local/share}/opencode/workspace"
  fi
  [ -n "$root" ] || return 1
  mkdir -p "$root" 2>/dev/null || return 1
  canonical_dir "$root"
}

valid_session_id() {
  [[ -n "$1" && "$1" =~ ^[A-Za-z0-9_-]{1,128}$ ]]
}

current_session_id() {
  local requested="${1:-}" active="${OPENCODE_SESSION_ID:-}"
  valid_session_id "$active" || {
    echo "FAIL: no valid OPENCODE_SESSION_ID; call get_session_id before bootstrapping" >&2
    return 1
  }
  if [ -n "$requested" ] && [ "$requested" != "$active" ]; then
    echo "FAIL: requested session '$requested' does not match active session '$active'" >&2
    return 1
  fi
  printf "%s\n" "$active"
}

session_dir_for() {
  local root="$1" id="$2" parent="${OPENCODE_PARENT_SESSION_ID:-}"
  if [ -n "$parent" ]; then
    valid_session_id "$parent" || {
      echo "FAIL: invalid OPENCODE_PARENT_SESSION_ID" >&2
      return 1
    }
    printf "%s/%s/%s\n" "$root" "$parent" "$id"
  else
    printf "%s/%s\n" "$root" "$id"
  fi
}

owner_matches() {
  local dir="$1" id="$2" parent="${3:-}" marker="$1/.session-owner"
  [ ! -L "$marker" ] || return 1
  [ -f "$marker" ] \
    && grep -Fxq "session_id=$id" "$marker" \
    && grep -Fxq "parent_id=${parent:-}" "$marker"
}

claim_session_dir() {
  local dir="$1" id="$2" parent="${3:-}" marker="$1/.session-owner" tmp
  [ ! -L "$dir" ] || { echo "FAIL: session directory is a symlink: $dir" >&2; return 1; }
  mkdir -p "$dir" || { echo "FAIL: cannot create session directory: $dir" >&2; return 1; }
  chmod 700 "$dir" 2>/dev/null || true
  if [ -e "$marker" ]; then
    owner_matches "$dir" "$id" "$parent" || {
      echo "FAIL: session directory ownership mismatch: $dir" >&2
      return 1
    }
    return 0
  fi
  tmp="$(mktemp "$dir/.session-owner.XXXXXX")" || return 1
  printf 'session_id=%s\nparent_id=%s\n' "$id" "$parent" > "$tmp" || {
    rm -f "$tmp"; return 1;
  }
  # link(2) is atomic and never replaces an existing marker. Concurrent
  # bootstraps for the same session accept the winner only if it matches.
  if ! ln "$tmp" "$marker" 2>/dev/null; then
    rm -f "$tmp"
    owner_matches "$dir" "$id" "$parent"
    return $?
  fi
  rm -f "$tmp"
  chmod 600 "$marker" 2>/dev/null || true
}

path_inside() {
  local path="$1" root="$2"
  [[ "$path" == "$root" || "$path" == "$root/"* ]]
}

cmd_check() {
  local root id own
  root="$(sandbox_root)" || {
    echo "UNKNOWN: no configured sandbox root or project root above $PWD"
    exit 3
  }
  if id="$(current_session_id 2>/dev/null)"; then
    own="$(session_dir_for "$root" "$id")" || exit 2
    if [[ "$PWD" == "$own" || "$PWD" == "$own/"* ]]; then
      echo "IN_SESSION: $own"
      return 0
    fi
  fi
  if path_inside "$PWD" "$root"; then
    echo "IN_SANDBOX: $root"
    echo "action: bootstrap the active session directly under this root; do not create another sandbox level"
    return 0
  fi
  echo "OUT_SANDBOX: configured root $root"
  echo "action: use sandbox-guard.sh session to resolve the active session directory"
}

cmd_session() {
  local requested="" json=0 id root target parent parent_dir
  while [ $# -gt 0 ]; do
    case "$1" in
      --json) json=1; shift ;;
      --help|-h) echo "usage: sandbox-guard.sh session [SESSION_ID] [--json]"; return 0 ;;
      *) [ -z "$requested" ] || { echo "usage: sandbox-guard.sh session [SESSION_ID] [--json]" >&2; return 64; }
         requested="$1"; shift ;;
    esac
  done
  id="$(current_session_id "$requested")" || return 2
  root="$(sandbox_root)" || { echo "FAIL: cannot resolve sandbox root" >&2; return 3; }
  parent="${OPENCODE_PARENT_SESSION_ID:-}"
  target="$(session_dir_for "$root" "$id")" || return 2
  if [ -n "$parent" ]; then
    parent_dir="$root/$parent"
    [ -d "$parent_dir" ] && owner_matches "$parent_dir" "$parent" "" || {
      echo "FAIL: parent session workspace is not bootstrapped: $parent_dir" >&2
      return 2
    }
  fi
  claim_session_dir "$target" "$id" "$parent" || return 2
  if [ "$json" -eq 1 ]; then
    jq -cn --arg id "$id" --arg parent "$parent" --arg root "$root" --arg dir "$target" \
      '{session_id:$id,parent_id:(if $parent == "" then null else $parent end),root:$root,dir:$dir}'
  else
    printf "%s\n" "$target"
  fi
}

cmd_isolation() {
  local requested="" path="" id root own resolved
  if [ "$#" -eq 1 ]; then
    path="$1"
  else
    requested="${1:-}"
    path="${2:-}"
  fi
  [ -n "$path" ] || { echo "usage: sandbox-guard.sh isolation [SESSION_ID] PATH" >&2; return 64; }
  id="$(current_session_id "$requested")" || return 2
  root="$(sandbox_root)" || { echo "FAIL: cannot resolve sandbox root" >&2; return 3; }
  own="$(session_dir_for "$root" "$id")" || return 2
  if [ -d "$path" ]; then
    resolved="$(canonical_dir "$path")" || return 1
  else
    resolved="$(python3 - "$path" <<'PY'
import os, sys
print(os.path.realpath(sys.argv[1]))
PY
)" || return 1
  fi
  case "$resolved" in
    "$own"|"$own"/*) echo "OK: inside own session folder ($own)"; return 0 ;;
    *) echo "FAIL: outside own session folder ($own)" >&2; return 1 ;;
  esac
}

cmd_selftest() {
  local t root repo own child out pass=0 fail=0
  t="$(mktemp -d)"
  trap "rm -rf '$t'" EXIT
  root="$(mkdir -p "$t/workspace" && canonical_dir "$t/workspace")"
  repo="$root/ses_parent/utility"
  mkdir -p "$root/ses_parent" "$repo/workspace/sandbox"
  : > "$repo/workspace/sandbox/.gitignore"
  OPENCODE_WORKSPACE="$root" OPENCODE_SESSION_ID=ses_parent bash "$GUARD" session --json >/dev/null \
    && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL: parent bootstrap"; }
  own="$root/ses_parent"
  [ -f "$own/.session-owner" ] && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL: owner marker missing"; }
  out="$(cd "$repo" && OPENCODE_WORKSPACE="$root" OPENCODE_SESSION_ID=ses_parent bash "$GUARD" session 2>&1)"
  [ "$out" = "$own" ] && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL: nested repo created wrong path: $out"; }
  [ ! -d "$repo/workspace/sandbox/ses_parent" ] && pass=$((pass+1)) \
    || { fail=$((fail+1)); echo "FAIL: nested sandbox was created"; }
  out="$(OPENCODE_WORKSPACE="$root" OPENCODE_SESSION_ID=ses_parent bash "$GUARD" isolation "$own/utility/README.md" 2>&1)"
  [[ "$out" == OK:* ]] && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL: own path rejected"; }
  if OPENCODE_WORKSPACE="$root" OPENCODE_SESSION_ID=ses_parent bash "$GUARD" isolation "$root/ses_other/file" >/dev/null 2>&1; then
    fail=$((fail+1)); echo "FAIL: foreign path accepted"
  else pass=$((pass+1)); fi
  if OPENCODE_WORKSPACE="$root" OPENCODE_SESSION_ID=ses_other bash "$GUARD" session ses_parent >/dev/null 2>&1; then
    fail=$((fail+1)); echo "FAIL: mismatched identity accepted"
  else pass=$((pass+1)); fi
  OPENCODE_WORKSPACE="$root" OPENCODE_SESSION_ID=ses_child OPENCODE_PARENT_SESSION_ID=ses_parent \
    bash "$GUARD" session --json >/dev/null \
    && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL: child bootstrap"; }
  child="$root/ses_parent/ses_child"
  [ -f "$child/.session-owner" ] && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL: child not nested under parent"; }
  if env -u OPENCODE_SESSION_ID OPENCODE_WORKSPACE="$root" bash "$GUARD" session >/dev/null 2>&1; then
    fail=$((fail+1)); echo "FAIL: anonymous session accepted"
  else pass=$((pass+1)); fi
  echo "self-test: $pass passed, $fail failed"
  [ "$fail" -eq 0 ]
}

GUARD="$(cd "$(dirname "$0")" && pwd)/$(basename "$0")"
case "${1:-check}" in
  check) cmd_check ;;
  session) shift; cmd_session "$@" ;;
  isolation) shift; cmd_isolation "$@" ;;
  self-test) cmd_selftest ;;
  *) echo "usage: sandbox-guard.sh check | session [SESSION_ID] [--json] | isolation [SESSION_ID] PATH | self-test" >&2; exit 64 ;;
esac
