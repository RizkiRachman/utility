#!/usr/bin/env bash
# RulesRepository.sh - reads the canonical policy manifest (rules/rules.json)
# and projects the fields the wf engine consumes into one normalized document.
#
# Single source of truth: the same rules/rules.json that workflow-controller.sh
# and guard.js read. There is no second rule file.

RulesRepository_load() {
  local file="$WF_HOME/rules/rules.json"
  [[ -s "$file" ]] || return 1
  jq -c '
    (.state_machine // {}) as $sm
    | (.enforcement // {}) as $en
    | {
        version: (.version // "0"),
        threshold: (.scoring.thresholds.pass // 70),
        states: ($sm.states // []),
        transitions: [
          ($sm.transitions // [])[]
          | {
              from: .from,
              to: .to,
              except: (.except_states // []),
              requireOverride: ((.requires // "") == "user_override"),
              requireScore: (
                (.requires // "") != "user_override"
                and .from != "*" and .from != "BLOCKED" and .from != "COMPLETE"
                and .to != "BLOCKED"
              )
            }
        ],
        writeStates: ($en.flow_compliance.write_allowed_states // ["EXECUTE"]),
        protectedPaths: (
          (($en.shell_policy.protected_patterns // [])
           + ($en.retrieval_and_kg_policy.protected_paths // [])) | unique
        )
      }
  ' "$file" 2>/dev/null
}

RulesRepository_get() { # <rulesJson> <field>
  JsonUtil_getJson "$1" "$2"
}

RulesRepository_findEdge() { # <rulesJson> <from> <to>
  printf '%s' "$1" | jq -c --arg from "$2" --arg to "$3" '
    (.transitions // [])[]
    | select(.to == $to)
    | select(.from == $from or (.from == "*" and ((.except // []) | index($from) | not)))
  ' 2>/dev/null | head -n 1
}
