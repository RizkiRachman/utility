#!/usr/bin/env bash
#
# lib/resolve-session.sh — single shared session/contract resolver (I0)
#
# Strict, path-agnostic resolution of the canonical workflow envelope:
#
#   workflow root   = <engine-root>/.opencode/workflow
#                     (OPENCODE_WORKFLOW_ROOT overrides for generic deployments)
#   canonical dir   = <workflow-root>/session/<slug>/
#   active pointer  = <workflow-root>/active-session.json
#
# Fallback order (wf_resolve_contract) — strict, fail closed:
#   1. explicit: a caller-provided slug (WF_SESSION, set from a --session
#      flag), OPENCODE_WORKFLOW_SESSION slug, or OPENCODE_WORKFLOW_CONTRACT
#      explicit contract path
#   2. pointer:  active-session.json — parsed and verified; the recorded
#      rules_sha256 must match sha256(rules.json) or the pointer is stale
#   3. fail closed: WF_CONTRACT_MISSING on stderr, non-zero return
#
# READ-ONLY BY DESIGN: nothing in this library creates or repairs a
# contract. Read/guard hooks must never auto-initialize an envelope —
# writers live in scripts/session-init.sh and scripts/transition.sh.
#
# Exported globals (set at source time):
#   WF_ROOT          engine root this lib was sourced from
#   WF_WORKFLOW_ROOT workflow state root
#   WF_POINTER       active-session.json path
#   WF_RULES         engine rules.json path
#   WF_SANDBOX       sandbox dir (a resolved pointer value wins)
# After wf_resolve_contract success, also:
#   WF_SLUG WF_CONTRACT WF_SESSION_DIR WF_AUDIT WF_WAL
#
# Path-agnostic: every path is derived from the sourcing script location
# or environment; no absolute deployment path is ever hardcoded.

# Re-sourcing is a no-op.
if [[ -n "${_WFRESOLVE_Sourced:-}" ]]; then
    return 0
fi
_WFRESOLVE_Sourced=1

_WFRESOLVE_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# The engine shim hands over its root; standalone use falls back to the
# plugin's own location.
_WFRESOLVE_ENGINE_ROOT="${_WF_SHIM_ENGINE_ROOT:-$(cd "$_WFRESOLVE_LIB_DIR/../../.." && pwd)}"

# Accessors: the engine locator when running under engine scripts, otherwise
# the plugin's own facade (standalone use).
if [[ -f "$_WFRESOLVE_LIB_DIR/plugin-assets.sh" ]]; then
    # shellcheck disable=SC1091
    source "$_WFRESOLVE_LIB_DIR/plugin-assets.sh"
elif [[ -f "$_WFRESOLVE_LIB_DIR/../api.sh" ]]; then
    # shellcheck disable=SC1091
    source "$_WFRESOLVE_LIB_DIR/../api.sh"
fi

WF_ROOT="${OPENCODE_ENGINE_ROOT:-$_WFRESOLVE_ENGINE_ROOT}"
export WF_ROOT

# wf_engine_root — print the engine root (BASH_SOURCE-derived or env override).
wf_engine_root() {
    printf '%s\n' "$WF_ROOT"
}

# wf_valid_slug SLUG — sanitize before any path interpolation.
wf_valid_slug() {
    local slug="$1"
    [[ -n "$slug" && "$slug" =~ ^[A-Za-z0-9_-]+$ && ${#slug} -le 128 ]]
}

# wf_rules_file — engine rules.json (static, read-only at runtime).
# Resolved through the plugin facade (the policy manifest lives in the plugin).
wf_rules_file() {
    local p
    if command -v getPolicyRules >/dev/null 2>&1; then
        p="$(getPolicyRules 2>/dev/null || true)"
        if [[ -n "$p" ]]; then printf '%s\n' "$p"; return 0; fi
    fi
    if command -v wf_plugin_asset >/dev/null 2>&1; then
        p="$(wf_plugin_asset rules/rules.json 2>/dev/null || true)"
        if [[ -n "$p" ]]; then printf '%s\n' "$p"; return 0; fi
    fi
    printf '%s\n' "${WF_RULES_FILE:-}"
}

# wf_rules_sha256 — sha256 of the live rules file; empty when unavailable.
wf_rules_sha256() {
    local rules; rules="$(wf_rules_file)"
    [[ -f "$rules" ]] || { printf ''; return 0; }
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$rules" 2>/dev/null | cut -d' ' -f1
    elif command -v shasum >/dev/null 2>&1; then
        shasum -a 256 "$rules" 2>/dev/null | cut -d' ' -f1
    else
        printf ''
    fi
}

# wf_workflow_root — <engine-root>/.opencode/workflow (env-overridable).
wf_workflow_root() {
    printf '%s\n' "${OPENCODE_WORKFLOW_ROOT:-$WF_ROOT/.opencode/workflow}"
}

# wf_session_dir SLUG — canonical per-slug envelope dir.
wf_session_dir() {
    local slug="$1"
    printf '%s\n' "$(wf_workflow_root)/session/$slug"
}

# wf_pointer_path — active-session.json location.
wf_pointer_path() {
    printf '%s\n' "$(wf_workflow_root)/active-session.json"
}

WF_WORKFLOW_ROOT="$(wf_workflow_root)"
WF_POINTER="$(wf_pointer_path)"
WF_RULES="$(wf_rules_file)"
WF_SANDBOX="${WF_SANDBOX:-}"
export WF_WORKFLOW_ROOT WF_POINTER WF_RULES

# wf_fail_missing REASON — the single fail-closed exit of the resolver.
wf_fail_missing() {
    printf 'WF_CONTRACT_MISSING: %s\n' "$*" >&2
    return 0
}

# wf_read_pointer — print the validated active-session.json, or fail.
# Verifies structure AND freshness (rules_sha256 matches the live rules
# file). A stale pointer is a missing contract for resolution purposes.
# The recorded pid is advisory: bootstrap processes legitimately exit
# after writing the pointer, so a dead pid warns but never fails.
wf_read_pointer() {
    local ptr="$WF_POINTER"
    [[ -f "$ptr" ]] || { wf_fail_missing "no active session pointer: $ptr"; return 1; }
    if ! jq -e '
        type == "object"
        and (.version | type == "number")
        and (.session_id | type == "string" and length > 0)
        and (.contract_path | type == "string" and length > 0)
        and (.rules_sha256 | type == "string" and length >= 64)
    ' "$ptr" >/dev/null 2>&1; then
        wf_fail_missing "active session pointer is corrupt or incomplete: $ptr"
        return 1
    fi
    local live recorded
    live="$(wf_rules_sha256)"
    recorded="$(jq -r '.rules_sha256' "$ptr" 2>/dev/null)"
    if [[ -n "$live" && "$recorded" != "$live" ]]; then
        wf_fail_missing "pointer stale: rules_sha256 mismatch (pointer=${recorded:0:12}… live=${live:0:12}…); re-run session-init.sh"
        return 1
    fi
    if [[ -n "${WF_POINTER_CHECK_PID:-}" && "${WF_POINTER_CHECK_PID}" == "1" ]]; then
        local pid
        pid="$(jq -r '.pid // empty' "$ptr" 2>/dev/null)"
        if [[ -n "$pid" && "$pid" =~ ^[0-9]+$ ]] && ! kill -0 "$pid" 2>/dev/null; then
            printf 'WF_POINTER: recorded pid %s is gone (advisory)\n' "$pid" >&2
        fi
    fi
    jq -c . "$ptr" 2>/dev/null
}

# _wf_bind_runtime DIR [POINTER_JSON] — fill the resolved-runtime globals.
_wf_bind_runtime() {
    local dir="$1" ptr="${2:-}"
    WF_SESSION_DIR="$dir"
    WF_AUDIT="$dir/workflow-audit.jsonl"
    WF_WAL="$dir/wal.jsonl"
    local sbx=""
    if [[ -n "$ptr" ]]; then
        sbx="$(printf '%s' "$ptr" | jq -r '.sandbox_dir // empty' 2>/dev/null || true)"
    fi
    if [[ -z "$sbx" ]]; then
        # Self-contained default: the per-slug scratchpad lives under the
        # workflow root — no paths.sh dependency, no project-root probe.
        # OPENCODE_SANDBOX_DIR wins, then the pointer's own sandbox_dir.
        sbx="${OPENCODE_SANDBOX_DIR:-$(wf_workflow_root)/sandbox/${WF_SLUG:-unknown}}"
    fi
    WF_SANDBOX="$sbx"
    export WF_SESSION_DIR WF_AUDIT WF_WAL WF_SANDBOX
}

# wf_resolve_contract — strict fallback order; never writes.
# Sets WF_SLUG, WF_CONTRACT, WF_SESSION_DIR, WF_AUDIT, WF_WAL, WF_SANDBOX.
# Returns non-zero and prints WF_CONTRACT_MISSING when nothing resolves.
wf_resolve_contract() {
    unset WF_SLUG WF_CONTRACT WF_SESSION_DIR WF_AUDIT WF_WAL 2>/dev/null || true
    local slug="${WF_SESSION:-${OPENCODE_WORKFLOW_SESSION:-}}"
    local explicit="${OPENCODE_WORKFLOW_CONTRACT:-}"

    # (1a) explicit contract path — highest precedence, must exist.
    if [[ -n "$explicit" ]]; then
        if [[ ! -f "$explicit" ]]; then
            wf_fail_missing "explicit contract not found: $explicit"
            return 1
        fi
        WF_CONTRACT="$explicit"
        WF_SESSION_DIR="$(cd "$(dirname "$explicit")" && pwd)"
        WF_SLUG="$(jq -r '.session.session_id // .session.task_id // empty' "$explicit" 2>/dev/null || true)"
        _wf_bind_runtime "$WF_SESSION_DIR"
        return 0
    fi

    # (1b) explicit slug — canonical dir must hold a contract.
    if [[ -n "$slug" ]]; then
        if ! wf_valid_slug "$slug"; then
            wf_fail_missing "invalid session slug: '$slug' (must match ^[A-Za-z0-9_-]+\$, length <= 128)"
            return 1
        fi
        local dir; dir="$(wf_session_dir "$slug")"
        if [[ ! -f "$dir/contract.json" ]]; then
            wf_fail_missing "no contract for slug '$slug' at $dir/contract.json"
            return 1
        fi
        WF_SLUG="$slug"
        WF_CONTRACT="$dir/contract.json"
        _wf_bind_runtime "$dir"
        return 0
    fi

    # (2) active pointer — validated and rules-fresh.
    local ptr=""
    if ptr="$(wf_read_pointer)"; then
        local cpath pslug
        cpath="$(printf '%s' "$ptr" | jq -r '.contract_path' 2>/dev/null)"
        pslug="$(printf '%s' "$ptr" | jq -r '.session_id' 2>/dev/null)"
        if [[ -z "$cpath" || ! -f "$cpath" ]]; then
            wf_fail_missing "pointer target missing on disk: ${cpath:-none}; run scripts/session-init.sh --recover"
            return 1
        fi
        WF_SLUG="$pslug"
        WF_CONTRACT="$cpath"
        _wf_bind_runtime "$(cd "$(dirname "$cpath")" && pwd)" "$ptr"
        return 0
    fi

    # (3) fail closed — wf_read_pointer already printed the reason.
    return 1
}

# wf_idem_key OP FROM TO REVISION — deterministic idempotency key for
# writers when no key is supplied: hash(op, from, to, revision).
wf_idem_key() {
    local op="$1" from="$2" to="$3" rev="$4"
    if command -v sha256sum >/dev/null 2>&1; then
        printf '%s|%s|%s|%s' "$op" "$from" "$to" "$rev" | sha256sum | cut -d' ' -f1
    else
        printf '%s|%s|%s|%s' "$op" "$from" "$to" "$rev" | shasum -a 256 | cut -d' ' -f1
    fi
}

# wf_push_pointer KEY VALUE — best-effort lean-ctx pointer write.
# POLICY: engine policy keeps lean-ctx state writes MCP-only for agents —
# agents push this derived view via ctx_knowledge (key: workflow-pointer:<slug>).
# This CLI path exists for non-agent contexts (cron jobs, guard daemons)
# and stays dormant unless explicitly opted in with WF_POINTER_PUSH_CLI=1.
# No retry loops: one attempt, failure is silent by contract.
wf_push_pointer() {
    local key="$1" value="$2"
    [[ "${WF_POINTER_PUSH_CLI:-0}" == "1" ]] || return 0
    command -v lean-ctx >/dev/null 2>&1 || return 0
    lean-ctx knowledge remember --category orchestration \
        --key "$key" --value "$value" >/dev/null 2>&1 || true
    return 0
}
