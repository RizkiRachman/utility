#!/bin/sh

set -eu

# Web uploads stage into /tmp/opencode/uploads. The image bakes /tmp/opencode
# node-owned; this guard re-creates it if absent (no-op if root-owned).
mkdir -p /tmp/opencode/uploads 2>/dev/null || true

# -----------------------------------------------------------------------------
# Session layout
#
# The user may mount the workspace/sandbox at /home/node/workspace. When no
# env var and no volume are defined, the workspace falls back to the OpenCode
# data directory so the per-session folder still has a durable home.
# Identify the session folder there: reuse it if present, create it if not.
# Export only WORKFLOW_SESSION_ROOT so the per-session guard can place child
# envelopes under an existing parent. WORKFLOW_SESSION_DIR is never exported:
# it would collapse every agent onto one shared contract.
#
# Per session: get the current session id; if a parent session id is present,
# continue under it; otherwise create the parent folder first. A child folder
# exists only when its parent folder exists.
# -----------------------------------------------------------------------------
WORKSPACE="${OPENCODE_WORKSPACE:-}"
if [ -z "$WORKSPACE" ]; then
  if grep -q ' /home/node/workspace ' /proc/mounts 2>/dev/null; then
    WORKSPACE=/home/node/workspace
  else
    WORKSPACE="${XDG_DATA_HOME:-${HOME:-/home/node}/.local/share}/opencode/workspace"
  fi
fi
export OPENCODE_WORKSPACE="$WORKSPACE"
export WORKFLOW_SANDBOX_ROOT="$WORKSPACE"
SESSION_DIR="${OPENCODE_SESSION_DIR:-$WORKSPACE/session}"
if [ ! -d "$SESSION_DIR" ] && ! mkdir -p "$SESSION_DIR" 2>/dev/null; then
  echo "[entrypoint] WARN: session dir not writable; per-session guard will handle it" >&2
fi
export WORKFLOW_SESSION_ROOT="$SESSION_DIR"

# -----------------------------------------------------------------------------
# lean-ctx config placement
#
# The MCP server pins LEAN_CTX_DATA_DIR to a path backed by the opencode-data
# volume. A config baked there at image build is shadowed by the mount, so the
# server would run on defaults and ignore the baked shell allowlist and
# allow_paths. Seed the config into the mounted data dir once, from the baked
# copy under ~/.config/lean-ctx. An existing file is left alone so a user's
# runtime `lean-ctx allow ...` extensions survive restarts.
# -----------------------------------------------------------------------------
LEAN_CTX_DATA_DIR="${LEAN_CTX_DATA_DIR:-/home/node/.local/share/opencode/lean-ctx}"
BAKED_LEAN_CTX_CONFIG="/home/node/.config/lean-ctx/config.toml"
if [ ! -f "$LEAN_CTX_DATA_DIR/config.toml" ] && [ -f "$BAKED_LEAN_CTX_CONFIG" ]; then
  mkdir -p "$LEAN_CTX_DATA_DIR" 2>/dev/null || true
  if cp "$BAKED_LEAN_CTX_CONFIG" "$LEAN_CTX_DATA_DIR/config.toml" 2>/dev/null; then
    echo "[entrypoint] lean-ctx config seeded into $LEAN_CTX_DATA_DIR"
  else
    echo "[entrypoint] WARN: could not seed lean-ctx config; agent sessions may run on defaults" >&2
  fi
fi

# -----------------------------------------------------------------------------
# OpenCode authentication
# -----------------------------------------------------------------------------

OPENCODE_AUTH_REQUIRED="${OPENCODE_AUTH_REQUIRED:-true}"
OPENCODE_AUTH_DIR="${OPENCODE_AUTH_DIR:-$HOME/.local/share/opencode}"
OPENCODE_AUTH_FILE="${OPENCODE_AUTH_FILE:-$OPENCODE_AUTH_DIR/auth.json}"

configure_opencode_auth() {
  if [ -z "${OPENCODE_API_KEY:-}" ]; then
    if [ "$OPENCODE_AUTH_REQUIRED" = "true" ]; then
      echo "[entrypoint] ERROR: OPENCODE_API_KEY is required" >&2
      exit 1
    fi

    echo "[entrypoint] OPENCODE_API_KEY is not set; skipping authentication"
    return
  fi

  if ! command -v node >/dev/null 2>&1; then
    echo "[entrypoint] ERROR: node executable not found" >&2
    exit 1
  fi

  mkdir -p "$OPENCODE_AUTH_DIR"
  chmod 700 "$OPENCODE_AUTH_DIR"

  export OPENCODE_AUTH_FILE

  node <<'NODE'
const fs = require("fs");
const path = require("path");

const authFile = process.env.OPENCODE_AUTH_FILE;
const apiKey = process.env.OPENCODE_API_KEY;

if (!authFile) {
  console.error("[entrypoint] ERROR: OPENCODE_AUTH_FILE is missing");
  process.exit(1);
}

if (!apiKey) {
  console.error("[entrypoint] ERROR: OPENCODE_API_KEY is missing");
  process.exit(1);
}

let auth = {};

if (fs.existsSync(authFile)) {
  try {
    const content = fs.readFileSync(authFile, "utf8").trim();

    if (content) {
      auth = JSON.parse(content);
    }
  } catch (error) {
    console.error(
      `[entrypoint] ERROR: cannot parse ${authFile}: ${error.message}`
    );
    process.exit(1);
  }
}

if (
  auth.opencode &&
  auth.opencode.type === "api" &&
  auth.opencode.key === apiKey
) {
  console.log("[entrypoint] OpenCode authentication already configured");
  process.exit(0);
}

auth.opencode = {
  type: "api",
  key: apiKey
};

fs.mkdirSync(path.dirname(authFile), {
  recursive: true,
  mode: 0o700
});

const temporaryFile = `${authFile}.tmp`;

fs.writeFileSync(
  temporaryFile,
  `${JSON.stringify(auth, null, 2)}\n`,
  {
    encoding: "utf8",
    mode: 0o600
  }
);

fs.renameSync(temporaryFile, authFile);
fs.chmodSync(authFile, 0o600);

console.log("[entrypoint] OpenCode authentication configured");
NODE
}

configure_opencode_auth

# -----------------------------------------------------------------------------
# Server exposure preflight (S5/P2-11)
#
# OPENCODE_DEPLOY_MODE:
#   dev (default): current behavior - empty OPENCODE_SERVER_PASSWORD is
#     allowed; the server accepts unauthenticated peers on its port.
#   production: require OPENCODE_SERVER_PASSWORD, or an explicit
#     OPENCODE_BIND_LOCALHOST=1 to accept the loopback-only trade-off.
#     Anything else fails fast BEFORE MCP checks and server start.
# -----------------------------------------------------------------------------
OPENCODE_DEPLOY_MODE="${OPENCODE_DEPLOY_MODE:-dev}"
# Strict validation (fail closed, sec-L3): anything outside dev|production is
# a config error, not a silent fallback to dev.
case "$OPENCODE_DEPLOY_MODE" in
  dev|production) : ;;
  *)
    echo "[entrypoint] FATAL: OPENCODE_DEPLOY_MODE must be 'dev' or 'production' (got '$OPENCODE_DEPLOY_MODE')" >&2
    exit 1
    ;;
esac
if [ "$OPENCODE_DEPLOY_MODE" = "production" ]; then
  if [ -z "${OPENCODE_SERVER_PASSWORD:-}" ] && [ "${OPENCODE_BIND_LOCALHOST:-0}" != "1" ]; then
    echo "[entrypoint] FATAL: production mode requires OPENCODE_SERVER_PASSWORD or OPENCODE_BIND_LOCALHOST=1" >&2
    exit 1
  fi
fi

# Launch binding (S5/P2-11, implements OPENCODE_BIND_LOCALHOST): production +
# OPENCODE_BIND_LOCALHOST=1 binds the server to the container loopback instead
# of all interfaces. Only meaningful if the operator ALSO publishes the host
# port on loopback - add to the compose service (default publishes host
# loopback already):
#   ports: ["[IP_ADDRESS]:4096:4096"]   # loopback-scoped publish example
BIND_HOST=0.0.0.0
if [ "$OPENCODE_DEPLOY_MODE" = "production" ] && [ "${OPENCODE_BIND_LOCALHOST:-0}" = "1" ]; then
  BIND_HOST=127.0.0.1
  echo "[entrypoint] OPENCODE_BIND_LOCALHOST=1: binding $BIND_HOST - operator must also map host ports on loopback (ports: [\"127.0.0.1:4096:4096\"])"
fi

# OpenCode reads the credential from auth.json.
# Remove the original token from the environment inherited by plugins and MCPs.
unset OPENCODE_API_KEY

# -----------------------------------------------------------------------------
# MCP readiness checks
# -----------------------------------------------------------------------------
#
# OpenCode launches every `local` MCP server from opencode.json as a stdio
# process. Before starting OpenCode, probe each enabled server with a JSON-RPC
# `initialize` handshake so a dead MCP is detected at boot instead of
# mid-session.
#
# Env:
#   MCP_CHECK_ENABLED          true|false  enable the preflight (default: true)
#   MCP_CHECK_TIMEOUT          seconds     per-server timeout (default: 30)
#   MCP_CHECK_STRICT           true|false  exit 1 if ANY server is not ready (default: false)
#   MCP_CHECK_BUILTIN_STRICT   true|false  exit 1 if a built-in server is not ready (default: true)
#   MCP_CHECK_RETRY            true|false  one escalated retry (2x timeout) for built-ins (default: true)
#   MCP_CHECK_DEGRADE_AFTER    N           consecutive failed boots before the builtin gate
#                                          degrades to a loud warning (default: 3) - breaks the
#                                          docker restart crash loop without operator action
#   MCP_CHECK_FAILURE_WINDOW   seconds     failures older than this reset the consecutive
#                                          count (default: 3600)
#   MCP_CHECK_FAILURE_STATE    path        consecutive-failure counter file
#                                          (default: $SESSION_DIR/mcp-boot-failures)
#
# All four servers (lean-ctx, context7, fetch, codebase-memory-mcp) ship
# with the image and are strict by default (MCP_CHECK_BUILTIN_STRICT=true).

# -----------------------------------------------------------------------------
# Stale CBM rendezvous cleanup (boot only)
#
# codebase-memory-mcp 0.12.1 cannot corroborate a rendezvous socket whose
# recorded device number differs from the current filesystem (upstream #2931).
# Leftover runtime state then makes every MCP client fail with a misleading
# "CBM daemon could not start within 30000 ms" timeout. Clear it once per boot
# before any client starts. Graph indexes in ~/.cache are never touched.
# -----------------------------------------------------------------------------
CBM_RUNTIME_ROOT="${CBM_RUNTIME_DIR:-/tmp}"
CBM_RT_DIR="$CBM_RUNTIME_ROOT/cbm-daemon-$(id -u)"
CBM_BOOT_ID="$(cat /proc/sys/kernel/random/boot_id 2>/dev/null || true)"
CBM_RT_MARKER="/tmp/opencode/.cbm-rendezvous-clean-${CBM_BOOT_ID:-unknown}"
if [ ! -f "$CBM_RT_MARKER" ]; then
  if command -v pgrep >/dev/null 2>&1 && pgrep -f cbm-daemon-internal >/dev/null 2>&1; then
    echo "[entrypoint] WARN: CBM daemon running; keeping $CBM_RT_DIR" >&2
  else
    if [ -d "$CBM_RT_DIR" ]; then
      rm -rf "$CBM_RT_DIR" 2>/dev/null || true
      echo "[entrypoint] cleared stale CBM rendezvous dir $CBM_RT_DIR"
    fi
  fi
  : > "$CBM_RT_MARKER" 2>/dev/null || true
fi

# Baked MCP binary assertion: the codebase-memory-mcp binary is baked at
# /usr/local/bin/codebase-memory-mcp by the Dockerfile (store-first). Warn
# here when it is missing so a broken bake is visible before OpenCode
# starts; the MCP preflight below still fails the boot for a dead built-in
# server while MCP_CHECK_BUILTIN_STRICT is enabled (the default).
if [ ! -x /usr/local/bin/codebase-memory-mcp ]; then
  echo "[entrypoint] WARN: /usr/local/bin/codebase-memory-mcp not found; the codebase-memory MCP server will fail its handshake" >&2
fi

MCP_CHECK_ENABLED="${MCP_CHECK_ENABLED:-true}"
MCP_CHECK_TIMEOUT="${MCP_CHECK_TIMEOUT:-30}"
MCP_CHECK_STRICT="${MCP_CHECK_STRICT:-false}"
MCP_CHECK_BUILTIN_STRICT="${MCP_CHECK_BUILTIN_STRICT:-true}"
MCP_CHECK_CONFIG="${OPENCODE_CONFIG:-$HOME/.config/opencode/opencode.json}"
# Consecutive-failure counter for the strict builtin gate (loop breaker).
# SESSION_DIR is ensured above, so the default lands in persisted state.
MCP_CHECK_FAILURE_STATE="${MCP_CHECK_FAILURE_STATE:-$SESSION_DIR/mcp-boot-failures}"

# Function body lives in scripts/boot/mcp-check.sh; source it conditionally so a
# missing engine degrades to a skip, matching the in-body fallback semantics
# (warn + continue, never fail the boot chain).
if [ -f /opt/engine/scripts/boot/mcp-check.sh ]; then
  . /opt/engine/scripts/boot/mcp-check.sh
  mcp_check_servers
else
  echo "[entrypoint] WARNING: /opt/engine/scripts/boot/mcp-check.sh not found; skipping MCP readiness checks" >&2
fi

# -----------------------------------------------------------------------------
# Engine boot self-check
# -----------------------------------------------------------------------------
#
# Optional preflight that validates the bundled workflow-state-engine before
# OpenCode starts, using the same scripts a developer would run by hand.
#
# Env:
#   ENGINE_BOOT_CHECK    true|false  enable the self-check (default: false)
#   ENGINE_BOOT_STRICT   true|false  exit 1 if any check fails (default: false)
#   ENGINE_BOOT_TIMEOUT  seconds     per-check timeout (default: 30)

ENGINE_BOOT_CHECK="${ENGINE_BOOT_CHECK:-false}"
ENGINE_BOOT_STRICT="${ENGINE_BOOT_STRICT:-false}"
ENGINE_BOOT_TIMEOUT="${ENGINE_BOOT_TIMEOUT:-30}"

# Function body lives in scripts/boot/engine-check.sh (moved verbatim); source
# it conditionally. The in-body /opt/engine guard is preserved; this elif only
# covers the module file itself missing (same warning text as the in-body guard).
if [ -f /opt/engine/scripts/boot/engine-check.sh ]; then
  . /opt/engine/scripts/boot/engine-check.sh
  engine_boot_checks
elif [ "$ENGINE_BOOT_CHECK" = "true" ]; then
  echo "[entrypoint] WARNING: /opt/engine not found; skipping engine boot checks" >&2
fi

# -----------------------------------------------------------------------------
# Start OpenCode
# -----------------------------------------------------------------------------
#
# v2 CLI subcommands/flags are not fully verified yet; probe each launch form
# with --help before exec so an unsupported flag set degrades gracefully
# instead of crash-looping the container.

if opencode serve --help >/dev/null 2>&1; then
  echo "[entrypoint] starting: opencode serve --hostname $BIND_HOST --port 4096"
  exec opencode serve --hostname "$BIND_HOST" --port 4096
elif opencode web --help >/dev/null 2>&1; then
  echo "[entrypoint] starting: opencode web --hostname $BIND_HOST --port 4096"
  exec opencode web --hostname "$BIND_HOST" --port 4096
else
  echo "[entrypoint] WARN: neither serve nor web accepted; falling back to bare serve" >&2
  exec opencode serve
fi
