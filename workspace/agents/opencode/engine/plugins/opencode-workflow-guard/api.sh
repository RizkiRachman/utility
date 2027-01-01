#!/usr/bin/env bash
# api.sh - workflow-guard plugin facade.
#
# Engine scripts source this file and call its accessors; they never build a
# path into the plugin by hand:
#
#   source ".../plugins/opencode-workflow-guard/api.sh"
#   schema="$(getContractSchema)"
#
# The plugin resolves every asset from its own directory, so it works nested
# under engine/plugins/ and standalone.
_WFAPI_HOME="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export WF_HOME="${WF_HOME:-$_WFAPI_HOME}"
source "$_WFAPI_HOME/src/api/PluginApi.sh"
