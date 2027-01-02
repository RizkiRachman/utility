#!/usr/bin/env bash
# lib/score-threshold.sh — engine entrypoint; the implementation lives in the
# workflow-guard plugin (lib/score-threshold.sh).
if [[ -z "${_WFPLUGIN_Sourced:-}" ]]; then
    _WF_SHIM_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
    # shellcheck disable=SC1091
    source "$_WF_SHIM_DIR/plugin-assets.sh"
fi
_WF_SHIM_ENGINE_ROOT="${_WF_SHIM_ENGINE_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
_WF_LIB_IMPL="$(wf_plugin_lib score-threshold 2>/dev/null || true)"
if [[ -z "$_WF_LIB_IMPL" ]]; then
    echo "workflow-guard plugin lib not found: lib/score-threshold.sh" >&2
    return 1 2>/dev/null || exit 1
fi
# shellcheck disable=SC1090
source "$_WF_LIB_IMPL"
