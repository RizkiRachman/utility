#!/bin/sh
# boot/mcp-check.sh - MCP readiness preflight gate (sourced by entrypoint.sh)
#
# Probes every enabled `local` MCP server from the OpenCode config with a
# JSON-RPC `initialize` handshake so a dead MCP is detected at boot instead
# of mid-session. Pure POSIX sh: sourced (not executed) by the /bin/sh
# entrypoint, so no bashisms.
#
# The baked surface is deny-first: the built-in servers (lean-ctx, context7,
# fetch, codebase-memory-mcp) ship with the image and must answer or the boot
# fails.
#
# Env consumed (defaults live in entrypoint.sh):
#   MCP_CHECK_ENABLED         true|false  enable the preflight (default: true)
#   MCP_CHECK_TIMEOUT         seconds     per-server timeout (default: 30)
#   MCP_CHECK_STRICT          true|false  exit 1 on ANY server failure (default: false)
#   MCP_CHECK_BUILTIN_STRICT  true|false  exit 1 when a built-in server fails (default: true)
#   MCP_CHECK_CONFIG          path        opencode config to read servers from
#   MCP_CHECK_SKILLS_MANIFEST path        baked skills manifest (default: <engine-root>/skills.json)
#   MCP_CHECK_SKILLS_DIR      dir         shipped skill directories (default: /opt/engine/skills)
#   MCP_CHECK_ENGINE_ROOT     dir         engine root (default: /opt/engine)
#
# mcp_check_servers originated in entrypoint.sh; strictness and the asset
# assertions were added with the bake manifest.

# Built-in servers ship with the image and must answer; anything else is
# optional and warn-only. Space-separated, matched exactly.
#
MCP_CHECK_BUILTIN="${MCP_CHECK_BUILTIN:-lean-ctx context7 fetch codebase-memory-mcp}"

# Defensive defaults so the module also works when sourced standalone (the
# entrypoint normally sets all of these before sourcing).
MCP_CHECK_ENABLED="${MCP_CHECK_ENABLED:-true}"
MCP_CHECK_TIMEOUT="${MCP_CHECK_TIMEOUT:-30}"
MCP_CHECK_STRICT="${MCP_CHECK_STRICT:-false}"
MCP_CHECK_CONFIG="${MCP_CHECK_CONFIG:-${HOME:-/home/node}/.config/opencode/opencode.json}"
# Built-in retry: one extra probe at twice the timeout before a builtin is
# declared failed. A stalled-but-alive server (cold SQLite cache, first
# index build right after a container recreation) answers on the second
# probe; a dead one does not, and the retry costs only bounded boot time.
MCP_CHECK_RETRY="${MCP_CHECK_RETRY:-true}"
# Restart-loop breaker: the strict builtin gate exits 1 and the container's
# restart policy re-runs the entrypoint, so a builtin that stalls on EVERY
# boot crash-loops forever (manual container recreation used to be the only
# escape). After MCP_CHECK_DEGRADE_AFTER consecutive failed boots the gate
# degrades to a loud warning and lets OpenCode start; a clean check clears
# the counter, and failures older than MCP_CHECK_FAILURE_WINDOW seconds
# reset it. Empty MCP_CHECK_FAILURE_STATE keeps the old hard-fail behavior.
MCP_CHECK_DEGRADE_AFTER="${MCP_CHECK_DEGRADE_AFTER:-3}"
MCP_CHECK_FAILURE_WINDOW="${MCP_CHECK_FAILURE_WINDOW:-3600}"
MCP_CHECK_FAILURE_STATE="${MCP_CHECK_FAILURE_STATE:-}"

mcp_is_builtin() {
  case " $MCP_CHECK_BUILTIN " in
    *" $1 "*) return 0 ;;
  esac
  return 1
}

# Cheap post-server assertions: the baked skills manifest matches the shipped
# skill directories, and the vendored firecrawl and cbmcp plugins are present.
#
# Criticality: a manifest count mismatch means the image shipped an inconsistent
# skill surface, so it counts as a boot failure. A missing manifest file and a
# missing plugin directory only warn (older images, partial dev trees).
# Failures are accumulated in ASSET_FAILURES and reported by the caller.
mcp_check_assets() {
  engine_root="${MCP_CHECK_ENGINE_ROOT:-/opt/engine}"
  manifest="${MCP_CHECK_SKILLS_MANIFEST:-$engine_root/skills.json}"
  skills_dir="${MCP_CHECK_SKILLS_DIR:-$engine_root/skills}"

  ASSET_FAILURES=0

  if [ ! -f "$manifest" ]; then
    echo "[entrypoint]   WARN  skills manifest missing ($manifest)" >&2
  else
    manifest_count=$(jq -r '.count // empty' "$manifest" 2>/dev/null || true)
    dir_count=0
    for skill_md in "$skills_dir"/*/SKILL.md; do
      if [ -f "$skill_md" ]; then
        dir_count=$((dir_count + 1))
      fi
    done
    if [ -z "$manifest_count" ]; then
      echo "[entrypoint]   WARN  skills manifest has no count ($manifest)" >&2
    elif [ "$manifest_count" != "$dir_count" ]; then
      echo "[entrypoint]   FAIL  skills manifest count $manifest_count != $dir_count skill dirs" >&2
      ASSET_FAILURES=$((ASSET_FAILURES + 1))
    else
      echo "[entrypoint]   OK    skills manifest: $manifest_count skills"
    fi
  fi

  if [ -d "$engine_root/plugins/opencode-firecrawl" ]; then
    echo "[entrypoint]   OK    firecrawl plugin present"
  else
    echo "[entrypoint]   WARN  firecrawl plugin missing ($engine_root/plugins/opencode-firecrawl)" >&2
  fi

  if [ -d "$engine_root/plugins/opencode-cbmcp" ]; then
    if [ -f "$engine_root/plugins/opencode-cbmcp/index.js" ] && [ -f "$engine_root/plugins/opencode-cbmcp/package.json" ]; then
      echo "[entrypoint]   OK    cbmcp plugin present"
    else
      echo "[entrypoint]   WARN  cbmcp plugin incomplete ($engine_root/plugins/opencode-cbmcp: index.js + package.json required)" >&2
    fi
  else
    echo "[entrypoint]   WARN  cbmcp plugin missing ($engine_root/plugins/opencode-cbmcp)" >&2
  fi
}

# Track consecutive failed boots and gate the strict builtin exit on the
# count: failures 1..N-1 keep fail-fast, failure N degrades to a loud
# warning so the restart loop terminates on its own instead of needing a
# manual container recreation. Counter format is "<count>:<epoch>".
mcp_record_failure_and_gate() {
  _critical=$1
  _state="$MCP_CHECK_FAILURE_STATE"
  _now=$(date +%s)
  _prev_count=0
  _prev_ts=0
  if [ -f "$_state" ]; then
    _line=$(cat "$_state" 2>/dev/null || true)
    _prev_count=${_line%%:*}
    _prev_ts=${_line##*:}
    case "$_prev_count" in ''|*[!0-9]*) _prev_count=0 ;; esac
    case "$_prev_ts" in ''|*[!0-9]*) _prev_ts=0 ;; esac
  fi
  if [ "$_prev_ts" -gt 0 ] && [ $((_now - _prev_ts)) -gt "$MCP_CHECK_FAILURE_WINDOW" ]; then
    _prev_count=0
  fi
  _fail_count=$((_prev_count + 1))
  if ! { mkdir -p "$(dirname "$_state")" 2>/dev/null && printf '%s:%s\n' "$_fail_count" "$_now" > "$_state" 2>/dev/null; }; then
    echo "[entrypoint] ERROR: $_critical built-in MCP server(s) not ready (MCP_CHECK_BUILTIN_STRICT; failure state unwritable at $_state)" >&2
    exit 1
  fi
  if [ "$_fail_count" -lt "$MCP_CHECK_DEGRADE_AFTER" ]; then
    echo "[entrypoint] ERROR: $_critical built-in MCP server(s) not ready (MCP_CHECK_BUILTIN_STRICT; consecutive failure $_fail_count/$MCP_CHECK_DEGRADE_AFTER)" >&2
    exit 1
  fi
  echo "[entrypoint] ERROR: $_critical built-in MCP server(s) not ready on $_fail_count consecutive boots - starting DEGRADED to break the restart loop" >&2
  echo "[entrypoint] HINT: a builtin that stalls every boot usually means a stale or wedged server cache (codebase-memory-mcp: clear ~/.cache/codebase-memory-mcp or recreate the container); failing the boot forever fixes nothing" >&2
  return 0
}

mcp_check_servers() {
  if [ "$MCP_CHECK_ENABLED" != "true" ]; then
    echo "[entrypoint] MCP readiness checks disabled"
    return 0
  fi

  if ! command -v jq >/dev/null 2>&1; then
    echo "[entrypoint] WARNING: jq not found; skipping MCP readiness checks" >&2
    return 0
  fi

  if [ ! -f "$MCP_CHECK_CONFIG" ]; then
    echo "[entrypoint] WARNING: config not found ($MCP_CHECK_CONFIG); skipping MCP readiness checks" >&2
    return 0
  fi

  init='{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05","capabilities":{},"clientInfo":{"name":"opencode-preflight","version":"1.0"}}}'

  names=$(jq -r 'def servers: ((.mcp.servers // .mcp) // {}); servers | to_entries[] | select(.value.type == "local") | select((.value.disabled // false) != true) | select((.value.enabled // true) != false) | .key' "$MCP_CHECK_CONFIG" 2>/dev/null || true)

  if [ -z "$names" ]; then
    echo "[entrypoint] no enabled local MCP servers to check"
    mcp_check_assets
    if [ "${ASSET_FAILURES:-0}" -gt 0 ]; then
      echo "[entrypoint] ERROR: baked asset check failed (skills manifest count mismatch)" >&2
      exit 1
    fi
    return 0
  fi

  echo "[entrypoint] checking MCP servers (timeout ${MCP_CHECK_TIMEOUT}s)..."

  failures=0
  critical=0
  total=0

  for name in $names; do
    total=$((total + 1))

    # Works for both V1 (.mcp.<name>) and V2 (.mcp.servers.<name>) shapes.
    cmd=$(jq -r --arg n "$name" '((.mcp.servers // .mcp) // {})[$n].command | @sh' "$MCP_CHECK_CONFIG")

    if ! eval "set -- $cmd"; then
      echo "[entrypoint]   FAIL  $name: malformed command in config" >&2
      failures=$((failures + 1))
      if mcp_is_builtin "$name"; then critical=$((critical + 1)); fi
      continue
    fi

    bin="$1"

    if ! command -v "$bin" >/dev/null 2>&1; then
      echo "[entrypoint]   FAIL  $name: executable '$bin' not found" >&2
      failures=$((failures + 1))
      if mcp_is_builtin "$name"; then critical=$((critical + 1)); fi
      continue
    fi

    response=$(printf '%s\n' "$init" | timeout -k 5 "$MCP_CHECK_TIMEOUT" "$@" 2>/dev/null || true)

    if printf '%s' "$response" | grep -q '"result"'; then
      echo "[entrypoint]   OK    $name: connected"
    elif mcp_is_builtin "$name" && [ "${MCP_CHECK_RETRY:-true}" = "true" ]; then
      retry_timeout=$((MCP_CHECK_TIMEOUT * 2))
      echo "[entrypoint]   RETRY $name: no answer in ${MCP_CHECK_TIMEOUT}s; retrying once with ${retry_timeout}s budget" >&2
      response=$(printf '%s\n' "$init" | timeout -k 5 "$retry_timeout" "$@" 2>/dev/null || true)
      if printf '%s' "$response" | grep -q '"result"'; then
        echo "[entrypoint]   OK    $name: connected (on retry)"
      else
        echo "[entrypoint]   FAIL  $name: no initialize response within ${retry_timeout}s (retry)" >&2
        failures=$((failures + 1))
        if mcp_is_builtin "$name"; then critical=$((critical + 1)); fi
      fi
    else
      echo "[entrypoint]   FAIL  $name: no initialize response within ${MCP_CHECK_TIMEOUT}s" >&2
      failures=$((failures + 1))
      if mcp_is_builtin "$name"; then critical=$((critical + 1)); fi
    fi
  done

  mcp_check_assets

  if [ "$failures" -gt 0 ]; then
    echo "[entrypoint] MCP readiness: $((total - failures))/$total ready" >&2
    if [ "$MCP_CHECK_STRICT" = "true" ]; then
      echo "[entrypoint] ERROR: $failures MCP server(s) not ready (MCP_CHECK_STRICT=true)" >&2
      exit 1
    fi
    if [ "$critical" -gt 0 ] && [ "${MCP_CHECK_BUILTIN_STRICT:-true}" != "false" ]; then
      if [ -n "${MCP_CHECK_FAILURE_STATE:-}" ]; then
        mcp_record_failure_and_gate "$critical" || return 1
      else
        echo "[entrypoint] ERROR: $critical built-in MCP server(s) not ready (MCP_CHECK_BUILTIN_STRICT)" >&2
        exit 1
      fi
    fi
    echo "[entrypoint] WARNING: continuing with $failures MCP server(s) unavailable" >&2
  else
    echo "[entrypoint] MCP readiness: $total/$total ready"
    if [ -n "${MCP_CHECK_FAILURE_STATE:-}" ] && [ -f "$MCP_CHECK_FAILURE_STATE" ]; then
      rm -f "$MCP_CHECK_FAILURE_STATE" 2>/dev/null || true
    fi
  fi

  if [ "${ASSET_FAILURES:-0}" -gt 0 ]; then
    echo "[entrypoint] ERROR: baked asset check failed (skills manifest count mismatch)" >&2
    exit 1
  fi
}
