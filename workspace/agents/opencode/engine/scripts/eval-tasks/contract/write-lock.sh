#!/usr/bin/env bash
# write-lock.sh - concurrent writers must not tear the envelope.
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENGINE="$(cd "$SCRIPT_DIR/../../.." && pwd)"
source "$ENGINE/scripts/lib/plugin-assets.sh"
LOCK="$ENGINE/scripts/lib/contract-lock.sh"
CTRL="$(wf_plugin_asset scripts/workflow-controller.sh)"
TR="$(wf_plugin_asset scripts/transition.sh)"
CS="$(wf_plugin_asset scripts/continue-session.sh)"
pass=0; fail=0
ok() { [[ "$2" == "$3" ]] && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL $1: expected [$3], got [$2]"; }; }
has() { grep -qF -- "$2" "$1" && echo yes || echo no; }
ok "lock helper exists" "$(test -f "$LOCK" && echo yes || echo no)" "yes"
ok "controller sources lock" "$(has "$CTRL" 'lib/contract-lock.sh')" "yes"
ok "transition sources lock" "$(has "$TR" 'lib/contract-lock.sh')" "yes"
ok "continue-session sources lock" "$(has "$CS" 'lib/contract-lock.sh')" "yes"
ok "no fixed stamp temp" "$(has "$TR" '${CONTRACT}.stamp')" "no"
ok "no fixed new temp" "$(has "$TR" '${CONTRACT}.new')" "no"
ok "no fixed cont temp" "$(has "$CS" '${CONTRACT}.cont')" "no"
if command -v flock >/dev/null 2>&1; then
  D=$(mktemp -d); trap 'rm -rf "$D"' EXIT
  C="$D/contract.json"
  printf '{"revision":0,"state":"INIT"}\n' > "$C"
  N=8
  for i in $(seq 1 "$N"); do
    (
      source "$LOCK"
      contract_lock_acquire "$D" 30 || exit 1
      r=$(jq -r '.revision // 0' "$C")
      tmp=$(contract_lock_tmp "$C") || { contract_lock_release; exit 1; }
      jq --argjson r "$((r+1))" '.revision = $r' "$C" > "$tmp" && mv "$tmp" "$C"
      contract_lock_release
    ) &
  done
  wait
  ok "final parses" "$(jq -e . "$C" >/dev/null 2>&1 && echo yes || echo no)" "yes"
  ok "revision monotonic" "$(jq -r '.revision' "$C")" "$N"
  ok "no temp litter" "$(find "$D" -name 'contract.json.??????' | wc -l)" "0"
  (
    source "$LOCK"
    contract_lock_acquire "$D" 5
    contract_lock_release
    echo STDERR_ALIVE >&2
  ) 2>"$D/stderr-check"
  ok "stderr survives lock release" "$(grep -c STDERR_ALIVE "$D/stderr-check" 2>/dev/null || echo 0)" "1"
else
  echo "SKIP runtime writes (flock unavailable)"
fi
echo "write-lock: contract write lock: $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
