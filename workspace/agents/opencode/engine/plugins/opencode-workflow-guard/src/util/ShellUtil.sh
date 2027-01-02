#!/usr/bin/env bash
# ShellUtil.sh - does a shell command mutate the filesystem? Writer commands,
# redirect targets and opaque interpreter calls are recognized by the
# canonical matcher (lib/guard-matcher.sh), so wf and the legacy guard agree
# on what counts as a mutation.

if ! declare -F guard_writer_cmd >/dev/null 2>&1; then
  _shellutil_home="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
  # shellcheck disable=SC1091
  source "$_shellutil_home/lib/guard-matcher.sh"
fi

ShellUtil_isMutating() { # <command> -> 0 mutating, 1 read-only
  local cmd="$1" seg tgt
  [[ -n "$cmd" ]] || return 1
  guard_is_opaque "$cmd" && return 0
  while IFS= read -r seg; do
    [[ -n "$seg" ]] || continue
    guard_writer_cmd "$seg" && return 0
    while IFS= read -r tgt; do
      [[ -n "$tgt" ]] || continue
      [[ "$tgt" == "/dev/null" || "$tgt" == */dev/null ]] && continue
      return 0
    done < <(guard_redirect_targets "$seg")
  done < <(guard_split_segments "$cmd")
  return 1
}
