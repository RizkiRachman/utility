#!/usr/bin/env bash
# PluginApi.sh - plugin asset accessors (single source of truth for paths).
#
# The plugin owns its assets (contract/, rules.json, state.template.json).
# Callers never build those paths by hand: they call getContractSchema,
# getContractTemplate, ... and the plugin answers from its own location.
# This works both nested under engine/plugins/ and standalone.

PluginApi_home() {
  printf '%s\n' "${WF_HOME:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
}

getContractDir() {
  printf '%s\n' "$(PluginApi_home)/contract"
}

getLibDir() {
  printf '%s\n' "$(PluginApi_home)/lib"
}

getLibAsset() { # <name> — plugin lib file, with or without .sh
  local name="$1"
  [[ "$name" == *.sh ]] || name="$name.sh"
  PluginApi_asset "lib/$name"
}

PluginApi_asset() { # <relative path>
  local p
  p="$(PluginApi_home)/$1"
  [[ -f "$p" ]] || return 1
  printf '%s\n' "$p"
}

getContractTemplate() { PluginApi_asset contract/contract.template.json; }
getContractSchema() { PluginApi_asset contract/contract.schema.json; }
getContractStateTemplate() { PluginApi_asset contract/state.template.md; }
getContractMetaTemplate() { PluginApi_asset contract/meta-contract.template.json; }
getStateTemplate() { PluginApi_asset state.template.json; }

# Engine policy assets (the policy manifest moved into the plugin).
getPolicyRules() { PluginApi_asset rules/rules.json; }
getPolicyRulesSchema() { PluginApi_asset rules/rules.schema.json; }
getPolicyReasonCodes() { PluginApi_asset rules/reason-codes.json; }
getPolicyParentPointerSchema() { PluginApi_asset rules/parent_pointer.schema.json; }

getRulesDir() { printf '%s\n' "$(PluginApi_home)/rules"; }

# getRulesAssets — absolute paths of the rule assets, one per line.
getRulesAssets() {
  local f
  for f in "$(PluginApi_home)/rules"/*.json; do
    [[ -f "$f" ]] && printf '%s\n' "$f"
  done
}
