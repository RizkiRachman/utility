#!/usr/bin/env bash
#
# lib/plugin-assets.sh — locate the workflow-guard plugin, then use its API.
#
# The plugin owns its assets (contract/*, rules.json, state.template.json) and
# resolves them itself through plugins/opencode-workflow-guard/api.sh. Engine
# scripts never build a path into the plugin: they source this lib, which
# finds the plugin by name and then calls the plugin's accessors.
#
# Plugin lookup order:
#   1. WF_PLUGIN_DIR environment override
#   2. <this lib>/../../plugins/opencode-workflow-guard  (engine layout)
#   3. <this lib>/..                                     (scripts inside plugin)
#   4. /opt/engine/plugins/opencode-workflow-guard       (deployed image)
#   5. nearest plugins/opencode-workflow-guard walking up from PWD
#
# A candidate wins only when it holds api.sh and contract/contract.schema.json.

if [[ -n "${_WFPLUGIN_Sourced:-}" ]]; then
    return 0
fi
_WFPLUGIN_Sourced=1

_WFPLUGIN_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
_WFPLUGIN_CACHE=""

# _wf_plugin_ok DIR — a real plugin dir (api.sh + contract schema present).
_wf_plugin_ok() {
    local dir="$1"
    [[ -n "$dir" && -f "$dir/api.sh" && -f "$dir/contract/contract.schema.json" ]]
}

# wf_plugin_dir — absolute plugin directory, or empty when not found.
wf_plugin_dir() {
    if [[ -n "$_WFPLUGIN_CACHE" ]]; then
        printf '%s\n' "$_WFPLUGIN_CACHE"
        return 0
    fi
    local cand d
    if [[ -n "${WF_PLUGIN_DIR:-}" ]] && _wf_plugin_ok "$WF_PLUGIN_DIR"; then
        _WFPLUGIN_CACHE="$(cd "$WF_PLUGIN_DIR" && pwd)"
        printf '%s\n' "$_WFPLUGIN_CACHE"
        return 0
    fi
    for cand in \
        "$_WFPLUGIN_LIB_DIR/../../plugins/opencode-workflow-guard" \
        "$_WFPLUGIN_LIB_DIR/.." \
        "/opt/engine/plugins/opencode-workflow-guard"
    do
        if _wf_plugin_ok "$cand"; then
            _WFPLUGIN_CACHE="$(cd "$cand" && pwd)"
            printf '%s\n' "$_WFPLUGIN_CACHE"
            return 0
        fi
    done
    d="$PWD"
    while :; do
        if _wf_plugin_ok "$d/plugins/opencode-workflow-guard"; then
            _WFPLUGIN_CACHE="$(cd "$d/plugins/opencode-workflow-guard" && pwd)"
            printf '%s\n' "$_WFPLUGIN_CACHE"
            return 0
        fi
        [[ "$d" = "/" ]] && break
        d="$(dirname "$d")"
    done
    return 1
}

# Source the plugin facade once so its accessors are available to callers.
_WFPLUGIN_DIR="$(wf_plugin_dir 2>/dev/null || true)"
if [[ -n "$_WFPLUGIN_DIR" ]]; then
    export WF_HOME="$_WFPLUGIN_DIR"
    # shellcheck disable=SC1090
    source "$_WFPLUGIN_DIR/api.sh"
fi

# No plugin found: keep every accessor callable so callers that probe for an
# asset (and source this lib under `set -u`) still get an empty answer.
if [[ -z "$_WFPLUGIN_DIR" ]]; then
    wf_plugin_asset() { printf ''; }
    wf_plugin_lib() { printf ''; }
    wf_contract_dir() { printf ''; }
    wf_contract_template() { printf ''; }
    wf_contract_schema() { printf ''; }
    wf_contract_state_template() { printf ''; }
    wf_contract_meta_template() { printf ''; }
    wf_state_template() { printf ''; }
    wf_rules_file() { printf ''; }
    wf_rules_schema() { printf ''; }
    wf_reason_codes() { printf ''; }
    wf_parent_pointer_schema() { printf ''; }
    wf_rules_dir() { printf ''; }
    wf_rules_assets() { return 0; }
fi
