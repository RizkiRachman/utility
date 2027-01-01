#!/usr/bin/env bash
# ShellUtil.sh - does a shell command mutate the filesystem?

ShellUtil_isMutating() { # <command> -> 0 mutating, 1 read-only
  local cmd seg first
  local reRedirect='(^|[^0-9])[0-9]?>>?[[:space:]]*[^&[:space:]]'
  cmd="$(printf '%s' "$1" | sed -E 's/[0-9]?>>?[[:space:]]*\/dev\/null//g')"
  [[ -n "$cmd" ]] || return 1
  if [[ "$cmd" =~ $reRedirect ]]; then
    return 0
  fi
  while IFS= read -r seg; do
    seg="${seg#"${seg%%[![:space:]]*}"}"
    [[ -n "$seg" ]] || continue
    first="${seg%% *}"
    first="${first##*/}"
    case "$first" in
      mv|cp|tee|rm|rmdir|mkdir|chmod|chown|ln|dd|truncate|install|rsync|touch|shred|patch)
        return 0 ;;
      sed|awk)
        [[ "$seg" == *[[:space:]]-i* ]] && return 0 ;;
      curl)
        [[ "$seg" == *" -o"* || "$seg" == *" -O"* || "$seg" == *" --output"* ]] && return 0 ;;
      wget)
        return 0 ;;
      python|python2|python3|node|nodejs|ruby|perl)
        return 0 ;;
    esac
  done < <(printf '%s\n' "$cmd" | sed -e 's/&&/\n/g' -e 's/||/\n/g' -e 's/;/\n/g' -e 's/|/\n/g')
  return 1
}

ShellUtil_referencesProtected() { # <command> <patternsJsonArray>
  local cmd="$1" pat
  while IFS= read -r pat; do
    [[ -n "$pat" ]] || continue
    [[ "$cmd" == *"${pat%/}"* ]] && return 0
  done < <(printf '%s' "$2" | jq -r '.[]?' 2>/dev/null)
  return 1
}
