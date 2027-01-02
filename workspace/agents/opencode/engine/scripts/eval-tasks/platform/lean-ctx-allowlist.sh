#!/usr/bin/env bash
# lean-ctx-allowlist.sh — structural policy test for the baked lean-ctx
# shell allowlist (config/lean-ctx-config.toml, baked into the image at both
# /home/node/.config/lean-ctx/config.toml and the MCP data-dir path
# /home/node/.local/share/opencode/lean-ctx/config.toml by the Dockerfile).
# The MCP server pins LEAN_CTX_DATA_DIR, so the data-dir copy is the one agent
# sessions actually load; the ~/.config copy serves the CLI.
# Resolution: $LEAN_CTX_CONFIG (explicit) -> MCP data-dir config (effective in
# the image) -> $HOME/.config/lean-ctx/config.toml -> /home/node/.config/lean-ctx/config.toml
# (image user) -> <ENGINE>/../config/lean-ctx-config.toml (CI source).
# Set LEAN_CTX_CONFIG when asserting a staged copy of the baked artifact.
#
# Pins, per the G0.5 security review:
#   - the lean-ctx memory/session CLI is reachable (bare head-token entry);
#   - shell_security is never disabled;
#   - no entry widens lean-ctx policy (allow / allow-path / settings);
#   - the baseline general + gate-script entries survive intact;
#   - the entry list stays deduplicated.
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENGINE="$(cd "$SCRIPT_DIR/../../.." && pwd)"
source "$ENGINE/scripts/lib/plugin-assets.sh"

# Resolve the allowlist config. In the CI source tree the file sits at
# <ENGINE>/../config/lean-ctx-config.toml; in the shipped image the Dockerfile
# bakes it to $HOME/.config/lean-ctx/config.toml. An explicit LEAN_CTX_CONFIG
# override lets one script assert either location, including the baked
# artifact. First existing candidate wins.
CANDIDATES=()
[[ -n "${LEAN_CTX_CONFIG:-}" ]] && CANDIDATES+=("$LEAN_CTX_CONFIG")
# The MCP server sets LEAN_CTX_DATA_DIR; its config is the effective one for
# agent sessions, so assert it first when present.
DATA_CFG="/home/node/.local/share/opencode/lean-ctx/config.toml"
CANDIDATES+=("$DATA_CFG")
HOME_CFG="${HOME:-/home/node}/.config/lean-ctx/config.toml"
BAKED_CFG="/home/node/.config/lean-ctx/config.toml"
CANDIDATES+=("$HOME_CFG")
# Keep an explicit image-user fallback so discovery does not depend on HOME.
[[ "$HOME_CFG" != "$BAKED_CFG" ]] && CANDIDATES+=("$BAKED_CFG")
CANDIDATES+=("$(cd "$ENGINE/.." && pwd)/config/lean-ctx-config.toml")

TOML=""
for candidate in "${CANDIDATES[@]}"; do
    if [[ -f "$candidate" ]]; then
        TOML="$candidate"
        break
    fi
done
if [[ -z "$TOML" ]]; then
    echo "FAIL allowlist config not found; candidates:"
    printf '  %s\n' "${CANDIDATES[@]}"
    exit 1
fi
echo "lean-ctx-allowlist: config: $TOML"

pass=0; fail=0

# The python block runs every pinned assertion and prints FAIL lines for any
# violation; bash counts it as one composite check with the detail lines
# surfaced above the summary.
PY_OUT="$(python3 - "$TOML" <<'PY'
import sys, tomllib

with open(sys.argv[1], "rb") as f:
    cfg = tomllib.load(f)

failures = []

def ok(label, got, want):
    if got != want:
        failures.append(f"FAIL {label}: expected [{want}], got [{got}]")

entries = cfg.get("shell_allowlist_extra")
ok("allowlist is a list", type(entries).__name__, "list")
if not isinstance(entries, list):
    print("\n".join(failures) or "FAIL unreachable")
    raise SystemExit(1)

ok("every entry a nonempty string",
   all(isinstance(e, str) and e.strip() for e in entries), True)

# 1. lean-ctx memory/session CLI reachable (bare head-token entry).
ok("lean-ctx entry present", "lean-ctx" in entries, True)

# 2. Shell security never disabled.
ok("shell_security not off", cfg.get("shell_security") in (None, "on"), True)
ok("no inline-script widening", cfg.get("shell_allow_inline_scripts") is not True, True)

# The session envelope is not a project root; a baked allow_paths entry keeps
# ctx_read/ctx_shell working from the session cwd without a runtime allow-path.
ok("session envelope path allowed",
   any("/session" in p for p in cfg.get("allow_paths", [])), True)

# 3. No policy-widening entries: allow / allow-path / settings must stay
#    unreachable through the baked list (lean-ctx's own subcommand gate is
#    the enforcing mechanism; this pins that the list never restates or
#    widens it).
FORBIDDEN = {"allow", "allow-path", "settings"}
ok("no allow/allow-path/settings entries",
   not (set(entries) & FORBIDDEN), True)
ok("no shell_security entry",
   not any("shell_security" in e for e in entries), True)
ok("no allowlist-escape entries",
   not any(e.strip() in {"shell_allowlist", "shell_security"} for e in entries), True)

# 4. Baseline entries survive: general commands + the original nine gate
#    scripts (path + basename forms).
for baseline in ["docker", "python3", "ast-grep", "git"]:
    ok(f"baseline {baseline}", baseline in entries, True)
orig_nine = ["validate-contract.sh", "state-guard.sh", "sdd-gate.sh",
             "snapshot-contract.sh", "persist-contract.sh", "loop-validate.sh",
             "verify-knowledge.sh", "auto-score.sh", "detect-parallel-conflicts.sh",
             "session-isolation-guard.sh"]
for g in orig_nine:
    ok(f"gate script {g}", g in entries, True)
    ok(f"gate script path {g}", f"/opt/engine/scripts/{g}" in entries, True)

# 5. Deduplicated list.
ok("no duplicate entries", len(entries) == len(set(entries)), True)

# 6. Eval-task entries that ship as basenames keep their path twins.
for t in ["contract/validate-contract-template.sh", "guard/shell-policy.sh",
          "session/isolation-guard.sh", "platform/lean-ctx-allowlist.sh"]:
    if t in entries:
        ok(f"eval task path twin {t}", f"/opt/engine/scripts/eval-tasks/{t}" in entries, True)

print("\n".join(failures))
if failures:
    raise SystemExit(1)
PY
)"
rc=$?
if [[ $rc -ne 0 ]]; then
    fail=$((fail+1))
    echo "$PY_OUT"
else
    pass=$((pass+1))
fi

echo "lean-ctx-allowlist: lean-ctx allowlist: $pass passed, $fail failed"

# Structural pin: the image must bake the config to both resolution paths.
# Without the data-dir copy the MCP server loads defaults and the baked
# allowlist / allow_paths never take effect (doctor reports config parity drift).
DOCKERFILE="$ENGINE/../Dockerfile"
if [[ -f "$DOCKERFILE" ]]; then
    bake_ok=1
    if grep -q 'config/lean-ctx-config.toml /home/node/.config/lean-ctx/config.toml' "$DOCKERFILE" \
    && grep -q 'config/lean-ctx-config.toml /home/node/.local/share/opencode/lean-ctx/config.toml' "$DOCKERFILE"; then
        pass=$((pass+1))
    else
        fail=$((fail+1)); bake_ok=0
        echo "FAIL config bake paths: Dockerfile must copy lean-ctx config to both CLI and MCP data-dir paths"
    fi
    # lean-ctx refreshes its managed skill at editor startup; a symlink from
    # the editor skills dir into the engine tree lets that write break the
    # boot em-dash gate. The image must ship a copy instead.
    if grep -q 'ln -sfn /opt/engine/skills' "$DOCKERFILE" \
    || ! grep -q 'cp -a /opt/engine/skills /home/node/.config/opencode/skills' "$DOCKERFILE"; then
        fail=$((fail+1)); bake_ok=0
        echo "FAIL skills isolation: editor skills dir must be a copy, not a symlink into /opt/engine"
    else
        pass=$((pass+1))
    fi
    [[ $bake_ok -eq 1 ]] && echo "lean-ctx-allowlist: image bake pins: 2 passed, 0 failed"
fi

# Structural pin: LEAN_CTX_DATA_DIR is volume-backed, so a build-time COPY into
# it is masked at runtime. The entrypoint must seed the baked config into the
# mounted dir after the mount exists, without overwriting an existing file.
ENTRYPOINT="$ENGINE/../entrypoint.sh"
if [[ -f "$ENTRYPOINT" ]]; then
    if grep -q 'LEAN_CTX_DATA_DIR=' "$ENTRYPOINT" \
    && grep -q 'if \[ ! -f "\$LEAN_CTX_DATA_DIR/config.toml" \]' "$ENTRYPOINT" \
    && grep -q 'BAKED_LEAN_CTX_CONFIG' "$ENTRYPOINT"; then
        pass=$((pass+1))
        echo "lean-ctx-allowlist: entrypoint config seed: 1 passed, 0 failed"
    else
        fail=$((fail+1))
        echo "FAIL entrypoint config seed: must seed baked config into the volume-backed LEAN_CTX_DATA_DIR"
        echo "lean-ctx-allowlist: entrypoint config seed: 0 passed, 1 failed"
    fi
fi

# Structural pin: the shell fallback for the redacted session status must
# delegate to the guard's own report builder so CLI, plugin and MCP tool
# cannot drift apart.
STATUS_CLI="$(wf_plugin_asset scripts/workflow-session-status.mjs)"
if [[ -f "$STATUS_CLI" ]] && grep -q 'sessionStatusReport' "$STATUS_CLI"; then
    pass=$((pass+1))
    echo "lean-ctx-allowlist: session status CLI: 1 passed, 0 failed"
else
    fail=$((fail+1))
    echo "FAIL session status CLI: engine/scripts/workflow-session-status.mjs must use sessionStatusReport"
    echo "lean-ctx-allowlist: session status CLI: 0 passed, 1 failed"
fi

# The CLI must fail closed: an empty envelope is never a healthy status, and
# the guard must fall back to the newest envelope under WORKFLOW_SESSION_ROOT
# when cwd discovery fails. Fail-closed tokens only: the CLI delegation and
# the tool names are pinned above and stay there.
GUARD_JS="$ENGINE/plugins/opencode-workflow-guard/guard.js"
for pin in 'process.exit(1)' 'Refusing to report an empty envelope as healthy.'; do
    if grep -qF -- "$pin" "$STATUS_CLI"; then pass=$((pass+1)); else
        fail=$((fail+1)); echo "FAIL session status CLI missing pin: $pin"
    fi
done
for pin in 'newestEnvelopeFromRoot' 'newestEnvelopeFromRoot(root)'; do
    if grep -qF -- "$pin" "$GUARD_JS"; then pass=$((pass+1)); else
        fail=$((fail+1)); echo "FAIL guard missing envelope-discovery pin: $pin"
    fi
done
echo "lean-ctx-allowlist: session status fail-closed pins: 4 checked"

[[ "$fail" -eq 0 ]]
