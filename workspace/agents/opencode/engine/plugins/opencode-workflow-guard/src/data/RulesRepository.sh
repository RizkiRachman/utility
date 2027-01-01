#!/usr/bin/env bash
# RulesRepository.sh - reads rules.json (states, transitions, protected paths).

RulesRepository_load() {
  cat "$WF_HOME/rules.json" 2>/dev/null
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
