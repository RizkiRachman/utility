#!/usr/bin/env bash
# scripts/session-isolation-guard.sh — engine entrypoint; the implementation lives in the
# workflow-guard plugin (plugins/opencode-workflow-guard/scripts/session-isolation-guard.sh).
if [[ -z "${_WFPLUGIN_Sourced:-}" ]]; then
    _WF_SHIM_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/lib" && pwd)"
    # shellcheck disable=SC1091
    source "$_WF_SHIM_LIB_DIR/plugin-assets.sh"
fi
_WF_SHIM_IMPL="$(wf_plugin_asset scripts/session-isolation-guard.sh 2>/dev/null || true)"
if [[ -z "$_WF_SHIM_IMPL" ]]; then
    echo "workflow-guard plugin script not found: scripts/session-isolation-guard.sh" >&2
    exit 1
fi
export _WF_SHIM_ENGINE_ROOT="${_WF_SHIM_ENGINE_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
exec bash "$_WF_SHIM_IMPL" "$@"
