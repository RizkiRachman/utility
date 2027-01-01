#!/usr/bin/env bash
# PathUtil.sh - protected path matching.

PathUtil_absolute() { # <path>
  case "$1" in
    /*) printf '%s' "$1" ;;
    *)  printf '%s/%s' "$PWD" "$1" ;;
  esac
}

PathUtil_matchBlock() { # <path> <pattern ending in />
  local path="$1" block="${2%/}" root
  root="${WF_ROOT:-$PWD}"
  # Anchored at the project root (or the state dir): a user repo may well
  # contain its own unrelated src/session/ package.
  [[ "$path" == "$root/$block" || "$path" == "$root/$block/"* ]] && return 0
  local stateDir="${WF_STATE_DIR:-}"
  [[ -n "$stateDir" && ( "$path" == "$stateDir" || "$path" == "$stateDir/"* ) ]] && return 0
  return 1
}

PathUtil_matchOne() { # <path> <pattern>
  local path="$1" pat="$2" base
  if [[ "$pat" == */ ]]; then
    PathUtil_matchBlock "$path" "$pat"
    return
  fi
  if [[ "$pat" == *[\*\?]* ]]; then
    base="${path##*/}"
    [[ "$base" == $pat ]]
    return
  fi
  [[ "$path" == "$pat" || "$path" == */"$pat" || "$path" == "$pat"/* || "$path" == *"/$pat"/* ]]
}

PathUtil_isProtected() { # <path> <patternsJsonArray>
  local path pat
  path="$(PathUtil_absolute "$1")"
  while IFS= read -r pat; do
    [[ -n "$pat" ]] || continue
    PathUtil_matchOne "$path" "$pat" && return 0
  done < <(printf '%s' "$2" | jq -r '.[]?' 2>/dev/null)
  return 1
}
