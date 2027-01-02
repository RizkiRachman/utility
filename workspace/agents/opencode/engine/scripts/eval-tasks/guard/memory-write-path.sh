#!/usr/bin/env bash
# memory-write-path.sh — pins the supported memory/session write path.
# Agent shells cannot use lean-ctx CLI write verbs: lean-ctx's own subcommand
# gate denies them regardless of the baked bare "lean-ctx" allowlist entry.
# Agent docs must therefore direct MCP tools, while the CLI helper remains
# for non-agent-shell automation (hooks, CI, engine scripts).
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENGINE="$(cd "$SCRIPT_DIR/../../.." && pwd)"

pass=0; fail=0
ok() { [[ "$2" == "$3" ]] && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL $1: expected [$3], got [$2]"; }; }
has() { grep -q -- "$2" "$1" && echo yes || echo no; }
count() { grep -o -- "$2" "$1" 2>/dev/null | wc -l | tr -d ' '; }

ORCH="$ENGINE/agents/orchestrator.md"
LEAR="$ENGINE/agents/learner.md"
# Same resolution order as lean-ctx-allowlist: explicit override, baked runtime path, then
# the CI source path. First existing candidate wins.
CANDIDATES=()
[[ -n "${LEAN_CTX_CONFIG:-}" ]] && CANDIDATES+=("$LEAN_CTX_CONFIG")
HOME_CFG="${HOME:-/home/node}/.config/lean-ctx/config.toml"
BAKED_CFG="/home/node/.config/lean-ctx/config.toml"
CANDIDATES+=("$HOME_CFG")
[[ "$HOME_CFG" != "$BAKED_CFG" ]] && CANDIDATES+=("$BAKED_CFG")
CANDIDATES+=("$(cd "$ENGINE/.." && pwd)/config/lean-ctx-config.toml")
CFG=""
for candidate in "${CANDIDATES[@]}"; do
  [[ -f "$candidate" ]] && { CFG="$candidate"; break; }
done
echo "memory-write-path: config: $CFG"
source "$ENGINE/scripts/lib/plugin-assets.sh"
KB="$(wf_plugin_lib knowledge)"

ok "orchestrator uses MCP remember" "$(has "$ORCH" 'ctx_knowledge remember category=')" "yes"
ok "orchestrator drops shell remember" "$(count "$ORCH" 'lean-ctx knowledge remember')" "0"
ok "orchestrator drops shell session save" "$(count "$ORCH" 'lean-ctx session save')" "0"
ok "orchestrator keeps MCP session save" "$(has "$ORCH" 'ctx_session save')" "yes"
ok "learner MCP remember rows" "$(count "$LEAR" 'ctx_knowledge remember category=')" "3"
ok "learner drops shell remember" "$(count "$LEAR" 'lean-ctx knowledge remember')" "0"
ok "CLI helper still present" "$(has "$KB" 'kb_remember()')" "yes"
ok "CLI helper scope noted" "$(has "$KB" 'non-agent-shell automation')" "yes"
ok "allowlist config present" "$([[ -f "$CFG" ]] && echo yes || echo no)" "yes"
if [[ -f "$CFG" ]]; then
  ok "bare lean-ctx entry" "$(count "$CFG" '^[[:space:]]*"lean-ctx",')" "1"
  ok "shell_security not off" "$(count "$CFG" '^shell_security[[:space:]]*=[[:space:]]*"off"')" "0"
  for verb in allow allow-path settings; do
    ok "no $verb widening" "$(count "$CFG" "^[[:space:]]*\"$verb\"[[:space:]]*,?[[:space:]]*\$")" "0"
  done
fi

echo "memory-write-path: memory write path: $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
