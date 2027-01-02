#!/usr/bin/env bash
#
# lib/plugin-root.sh — plugin home and engine root resolution.
#
# The plugin can be installed two ways:
#   engine/plugins/opencode-workflow-guard   (nested under an engine)
#   <any directory>                          (standalone)
#
# The engine shim exports _WF_SHIM_ENGINE_ROOT before calling a plugin
# script. Direct plugin invocation derives the same value from the layout.

if [[ -n "${_WFPLUGINROOT_Sourced:-}" ]]; then
    return 0
fi
_WFPLUGINROOT_Sourced=1

_WFPLUGINROOT_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# wf_plugin_home — absolute plugin directory.
wf_plugin_home() {
    local home
    home="$(cd "$_WFPLUGINROOT_LIB_DIR/.." && pwd)"
    printf '%s\n' "$home"
}

# wf_detect_engine_root — engine root: shim hint, then the nested
# plugins/<name>/ layout, then the plugin home itself (standalone).
wf_detect_engine_root() {
    if [[ -n "${_WF_SHIM_ENGINE_ROOT:-}" ]]; then
        printf '%s\n' "$_WF_SHIM_ENGINE_ROOT"
        return 0
    fi
    local home
    home="$(wf_plugin_home)"
    if [[ "$(basename "$(dirname "$home")")" == "plugins" ]]; then
        (cd "$home/../.." && pwd)
    else
        printf '%s\n' "$home"
    fi
}
