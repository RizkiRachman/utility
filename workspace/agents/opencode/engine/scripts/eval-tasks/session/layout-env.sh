#!/usr/bin/env bash
# layout-env.sh — pins the container session layout and the guard's
# strict-deny of session-artifact listings. The host mounts ./workspace/sandbox
# at /home/node/workspace, so the entrypoint must export WORKFLOW_SESSION_ROOT
# (per-session envelopes at <root>/<parent>/<child>) and must NOT export
# WORKFLOW_SESSION_DIR, which would collapse every agent onto one shared
# envelope. All three consumers resolve the explicit dir first, then the
# per-session root path.
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENGINE="$(cd "$SCRIPT_DIR/../../.." && pwd)"
source "$ENGINE/scripts/lib/plugin-assets.sh"
ROOT="$(cd "$ENGINE/.." && pwd)"

pass=0; fail=0
ok() { [[ "$2" == "$3" ]] && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL $1: expected [$3], got [$2]"; }; }
has() { grep -q -- "$2" "$1" && echo yes || echo no; }
count() { grep -o -- "$2" "$1" 2>/dev/null | wc -l | tr -d ' '; }

EP="$ROOT/entrypoint.sh"
COMPOSE="$ROOT/docker-compose.example.yaml"
GUARD="$ENGINE/plugins/opencode-workflow-guard/guard.js"
ISO="$(wf_plugin_asset scripts/session-isolation-guard.sh)"
CTRL="$(wf_plugin_asset scripts/workflow-controller.sh)"

# Source-tree deployment config is not shipped into /opt/engine. Check it only
# where it exists (CI/source tree); in the deployed engine those checks are N/A.
if [ -f "$EP" ]; then
  ok "entrypoint exports session root" "$(has "$EP" 'export WORKFLOW_SESSION_ROOT=')" "yes"
  ok "entrypoint exports mounted workspace as sandbox root" "$(has "$EP" 'export OPENCODE_WORKSPACE="$WORKSPACE"')" "yes"
  ok "entrypoint exports workflow sandbox root" "$(has "$EP" 'export WORKFLOW_SANDBOX_ROOT=')" "yes"
  ok "entrypoint drops shared dir export" "$(count "$EP" 'export WORKFLOW_SESSION_DIR=')" "0"
  ok "entrypoint root is session dir" "$(has "$EP" 'export WORKFLOW_SESSION_ROOT="$SESSION_DIR"')" "yes"
  ok "entrypoint creates session dir if missing" "$(has "$EP" 'mkdir -p "$SESSION_DIR"')" "yes"
  ok "entrypoint drops shared contract seed" "$(count "$EP" 'contract.template.json')" "0"
else
  echo "N/A: entrypoint.sh is source-only (not deployed)"
fi

if [ -f "$COMPOSE" ]; then
  ok "opencode volume is sandbox root" "$(has "$COMPOSE" './workspace/sandbox:/home/node/workspace')" "yes"
  ok "group_add docker gid" "$(has "$COMPOSE" '${DOCKER_GID:-101}')" "yes"
  ok "scheduler keeps repo-root mount" "$(grep -A3 'working_dir: /home/node/workspace/engine' "$COMPOSE" | grep -c '.:/home/node/workspace')" "2"
else
  echo "N/A: docker-compose.example.yaml is source-only (not deployed)"
fi

# All three consumers resolve WORKFLOW_SESSION_DIR first, then root/<parent>/<child>.
ok "guard uses explicit dir first" "$(has "$GUARD" 'process.env.WORKFLOW_SESSION_DIR')" "yes"
ok "guard falls back to root" "$(has "$GUARD" 'process.env.WORKFLOW_SESSION_ROOT')" "yes"
ok "isolation guard uses root" "$(has "$ISO" 'WORKFLOW_SESSION_ROOT:')" "yes"
ok "controller uses root" "$(has "$CTRL" 'WORKFLOW_SESSION_ROOT:-')" "yes"

# Guard shell strict-deny: envelope dir name is a path component, cwd checked.
ok "guard matches envelope component" "$(has "$GUARD" 'const envelopeComponent =')" "yes"
ok "guard checks shell cwd" "$(has "$GUARD" 'cwdRef')" "yes"
ok "guard resolves OPENCODE_SESSION_DIR" "$(has "$GUARD" 'process.env.OPENCODE_SESSION_DIR || join(projectRoot')" "yes"
ok "guard denies shell envelope writes" "$(has "$GUARD" 'shellEnvelopeWrite')" "yes"

# Default sandbox root when the user defined no env var and mounted no volume:
# the OpenCode data directory, never an unwritable /home/node/workspace.
SBX="$ENGINE/scripts/sandbox-guard.sh"
ok "sandbox guard defaults to opencode data dir" "$(has "$SBX" 'opencode/workspace')" "yes"
ok "sandbox guard uses XDG data home" "$(has "$SBX" 'XDG_DATA_HOME')" "yes"
ok "isolation guard defaults to opencode data dir" "$(has "$ISO" 'opencode/workspace')" "yes"
ok "guard.js defaults to opencode data dir" "$(has "$GUARD" '"opencode", "workspace"')" "yes"
if [ -f "$EP" ]; then
  ok "entrypoint falls back to data dir" "$(has "$EP" 'opencode/workspace')" "yes"
  ok "entrypoint keeps mounted workspace when present" "$(has "$EP" '/proc/mounts')" "yes"
fi

echo "layout-env: session layout env: $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
