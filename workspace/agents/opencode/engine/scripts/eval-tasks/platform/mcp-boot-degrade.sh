#!/usr/bin/env bash
# mcp-boot-degrade.sh — builtin retry + restart-loop breaker in boot/mcp-check.sh
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MC="$SCRIPT_DIR/../../boot/mcp-check.sh"
D=$(mktemp -d); trap 'rm -rf "$D"' EXIT
mkdir -p "$D/engine"
pass=0; fail=0
ck() { [[ "$2" == "$3" ]] && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL $1: expected [$3], got [$2]"; }; }
contains() { grep -q "$2" "$1" && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL $3: missing pattern [$2] in $1"; }; }

# Fake MCP responders.
printf '#!/bin/sh\nprintf '"'"'{"jsonrpc":"2.0","id":1,"result":{"capabilities":{}}}'"'"'\n' > "$D/ok-mcp"
cat > "$D/flaky-mcp" <<'EOF'
#!/bin/sh
# Counter path comes from the environment so the baked script stays location-independent.
c=$(cat "${FLAKY_COUNT_FILE:-/nonexistent}" 2>/dev/null || echo 0)
c=$((c+1)); printf '%s' "$c" > "${FLAKY_COUNT_FILE:-/nonexistent}"
[ "$c" -ge 2 ] && printf '{"jsonrpc":"2.0","id":1,"result":{}}'
EOF
chmod +x "$D/ok-mcp" "$D/flaky-mcp"

cfg() {
  jq -nc --arg g "$1" --arg b "$2" \
    '{mcp:{servers:{good:{type:"local",command:($g)},bad:{type:"local",command:($b)}}}}' > "$D/cfg.json"
}

run_check() { # extra env as VAR=value args; rc on stdout, stderr in $D/err.txt
  ( export MCP_CHECK_CONFIG="$D/cfg.json" MCP_CHECK_ENGINE_ROOT="$D/engine" \
           MCP_CHECK_BUILTIN="bad" MCP_CHECK_TIMEOUT=1 \
           MCP_CHECK_SKILLS_MANIFEST="$D/none.json" FLAKY_COUNT_FILE="$D/flaky-count"
    for kv in "$@"; do export "$kv"; done
    . "$MC"; mcp_check_servers ) > "$D/out.txt" 2> "$D/err.txt"
  echo $?
}

# 1. Success clears a stale counter.
cfg "$D/ok-mcp" "$D/ok-mcp"
printf '5:1' > "$D/state"
rc=$(run_check MCP_CHECK_FAILURE_STATE="$D/state")
ck "success rc" "$rc" 0
ck "success clears counter" "$([[ -f $D/state ]] && echo present || echo cleared)" cleared

# 2. Fail-fast for the first N-1 consecutive failures, degrade on the Nth.
cfg "$D/ok-mcp" /bin/true
rm -f "$D/state"
rc=$(run_check MCP_CHECK_FAILURE_STATE="$D/state" MCP_CHECK_DEGRADE_AFTER=2)
ck "failure 1 rc" "$rc" 1
ck "failure 1 count" "$(cut -d: -f1 "$D/state")" 1
contains "$D/err.txt" "consecutive failure 1/2" "failure 1 message"
rc=$(run_check MCP_CHECK_FAILURE_STATE="$D/state" MCP_CHECK_DEGRADE_AFTER=2)
ck "degrade rc" "$rc" 0
ck "degrade count" "$(cut -d: -f1 "$D/state")" 2
contains "$D/err.txt" "starting DEGRADED" "degrade message"
contains "$D/err.txt" "stale or wedged server cache" "remediation hint"

# 3. Builtin retry: flaky server answers on the second probe.
cfg "$D/ok-mcp" "$D/flaky-mcp"
rm -f "$D/flaky-count"
rc=$(run_check MCP_CHECK_FAILURE_STATE= MCP_CHECK_RETRY=true)
ck "retry rc" "$rc" 0
contains "$D/out.txt" "connected .on retry." "retry success message"

# 4. Retry disabled: single probe fails, gate still fail-fast.
rm -f "$D/flaky-count"
rc=$(run_check MCP_CHECK_FAILURE_STATE= MCP_CHECK_RETRY=false MCP_CHECK_DEGRADE_AFTER=99)
ck "no-retry rc" "$rc" 1
contains "$D/err.txt" "no initialize response within 1s" "no-retry failure message"
if grep -q "RETRY" "$D/err.txt"; then fail=$((fail+1)); echo "FAIL no-retry: unexpected RETRY line"; else pass=$((pass+1)); fi

# 5. Stale failures reset via the window, so an old incident never degrades.
cfg "$D/ok-mcp" /bin/true
printf '9:%s' "$(( $(date +%s) - 7200 ))" > "$D/state"
rc=$(run_check MCP_CHECK_FAILURE_STATE="$D/state" MCP_CHECK_FAILURE_WINDOW=3600 MCP_CHECK_DEGRADE_AFTER=3)
ck "stale reset rc" "$rc" 1
ck "stale reset count" "$(cut -d: -f1 "$D/state")" 1
contains "$D/err.txt" "consecutive failure 1/3" "stale reset message"

# 6. Malformed counter file is tolerated as an empty count.
printf 'garbage' > "$D/state"
rc=$(run_check MCP_CHECK_FAILURE_STATE="$D/state" MCP_CHECK_DEGRADE_AFTER=3)
ck "malformed rc" "$rc" 1
ck "malformed count" "$(cut -d: -f1 "$D/state")" 1

# 7. Unwritable state path (a directory) keeps the old hard-fail behavior.
mkdir -p "$D/dir-state"
rc=$(run_check MCP_CHECK_FAILURE_STATE="$D/dir-state" MCP_CHECK_DEGRADE_AFTER=99)
ck "unwritable state rc" "$rc" 1
contains "$D/err.txt" "failure state unwritable" "unwritable message"

echo "mcp-boot-degrade: mcp boot degrade: $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
