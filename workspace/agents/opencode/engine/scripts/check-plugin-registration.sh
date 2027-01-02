#!/usr/bin/env bash
# scripts/check-plugin-registration.sh — engine entrypoint; the implementation lives in the
# workflow-guard plugin (plugins/opencode-workflow-guard/scripts/check-plugin-registration.sh).
if [[ -z "${_WFPLUGIN_Sourced:-}" ]]; then
    _WF_SHIM_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/lib" && pwd)"
    # shellcheck disable=SC1091
    source "$_WF_SHIM_LIB_DIR/plugin-assets.sh"
fi
_WF_SHIM_IMPL="$(wf_plugin_asset scripts/check-plugin-registration.sh 2>/dev/null || true)"
if [[ -z "$_WF_SHIM_IMPL" ]]; then
    echo "workflow-guard plugin script not found: scripts/check-plugin-registration.sh" >&2
    exit 1
fi
export _WF_SHIM_ENGINE_ROOT="${_WF_SHIM_ENGINE_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
exec bash "$_WF_SHIM_IMPL" "$@"
