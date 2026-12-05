#!/usr/bin/env bash
# T38-session-layout-env.sh — pins the container session layout and the guard's
# strict-deny of session-artifact listings. The host mounts ./workspace/sandbox
# at /home/node/workspace, so the entrypoint must export WORKFLOW_SESSION_ROOT
# (per-session envelopes at <root>/<parent>/<child>) and must NOT export
# WORKFLOW_SESSION_DIR, which would collapse every agent onto one shared
# envelope. All three consumers resolve the explicit dir first, then the
# per-session root path.
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENGINE="$(cd "$SCRIPT_DIR/../.." && pwd)"
ROOT="$(cd "$ENGINE/.." && pwd)"

pass=0; fail=0
ok() { [[ "$2" == "$3" ]] && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL $1: expected [$3], got [$2]"; }; }
has() { grep -q -- "$2" "$1" && echo yes || echo no; }
count() { grep -o -- "$2" "$1" 2>/dev/null | wc -l | tr -d ' '; }

EP="$ROOT/entrypoint.sh"
COMPOSE="$ROOT/docker-compose.example.yaml"
GUARD="$ENGINE/plugins/opencode-workflow-guard/guard.js"
ISO="$ENGINE/scripts/session-isolation-guard.sh"
CTRL="$ENGINE/scripts/workflow-controller.sh"

# Entrypoint: root only, no shared single-envelope override.
ok "entrypoint exports session root" "$(has "$EP" 'export WORKFLOW_SESSION_ROOT=')" "yes"
ok "entrypoint drops shared dir export" "$(count "$EP" 'export WORKFLOW_SESSION_DIR=')" "0"
ok "entrypoint root is session dir" "$(has "$EP" 'export WORKFLOW_SESSION_ROOT="$SESSION_DIR"')" "yes"
ok "entrypoint creates session dir if missing" "$(has "$EP" 'mkdir -p "$SESSION_DIR"')" "yes"
ok "entrypoint drops shared contract seed" "$(count "$EP" 'contract.template.json')" "0"

# Compose: sandbox mount for the agent container, docker group_add enabled.
ok "opencode volume is sandbox root" "$(has "$COMPOSE" './workspace/sandbox:/home/node/workspace')" "yes"
ok "group_add docker gid" "$(has "$COMPOSE" '${DOCKER_GID:-101}')" "yes"
ok "scheduler keeps repo-root mount" "$(grep -A3 'working_dir: /home/node/workspace/engine' "$COMPOSE" | grep -c '.:/home/node/workspace')" "2"

# All three consumers resolve WORKFLOW_SESSION_DIR first, then root/<parent>/<child>.
ok "guard uses explicit dir first" "$(has "$GUARD" 'process.env.WORKFLOW_SESSION_DIR')" "yes"
ok "guard falls back to root" "$(has "$GUARD" 'process.env.WORKFLOW_SESSION_ROOT')" "yes"
ok "isolation guard uses root" "$(has "$ISO" 'WORKFLOW_SESSION_ROOT:')" "yes"
ok "controller uses root" "$(has "$CTRL" 'WORKFLOW_SESSION_ROOT:-')" "yes"

# Guard shell strict-deny: envelope dir name is a path component, cwd checked.
ok "guard matches envelope component" "$(has "$GUARD" 'const envelopeComponent =')" "yes"
ok "guard checks shell cwd" "$(has "$GUARD" 'cwdRef')" "yes"

echo "T38 session layout env: $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
