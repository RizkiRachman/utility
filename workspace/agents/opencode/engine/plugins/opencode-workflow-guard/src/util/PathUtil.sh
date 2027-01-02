#!/usr/bin/env bash
# PathUtil.sh - protected path matching, delegated to the canonical matcher
# (lib/guard-matcher.sh) so the wf engine and the legacy guard agree on every
# path verdict (negations, globs, component boundaries, realpath).

if ! declare -F guard_is_protected_path >/dev/null 2>&1; then
  _pathutil_home="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
  # shellcheck disable=SC1091
  source "$_pathutil_home/lib/guard-matcher.sh"
fi

PathUtil_absolute() { # <path>
  case "$1" in
    /*) printf '%s' "$1" ;;
    *)  printf '%s/%s' "$PWD" "$1" ;;
  esac
}

PathUtil_inStateDir() { # <path> - engine state and audit live under the state dir
  declare -F StateRepository_dir >/dev/null 2>&1 || return 1
  local stateDir targetPath
  stateDir="$(realpath -m -- "$(StateRepository_dir)" 2>/dev/null || printf '%s' "$(StateRepository_dir)")"
  targetPath="$(realpath -m -- "$(PathUtil_absolute "$1")" 2>/dev/null || PathUtil_absolute "$1")"
  [[ "$targetPath" == "$stateDir" || "$targetPath" == "$stateDir/"* ]]
}

PathUtil_isProtected() { # <path> <patternsJsonArray>
  local path="$1" patterns="$2"
  local -a pats=()
  PathUtil_inStateDir "$path" && return 0
  mapfile -t pats < <(printf '%s' "$patterns" | jq -r '.[]?' 2>/dev/null)
  guard_is_protected_path "$path" ${pats[@]+"${pats[@]}"}
}
