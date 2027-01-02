#!/usr/bin/env bash
# StateRepository.sh - the only code that touches state.json.

StateRepository_dir() {
  printf '%s' "${WF_STATE_DIR:-$PWD/session}"
}

StateRepository_path() {
  printf '%s/state.json' "$(StateRepository_dir)"
}

StateRepository_exists() {
  [[ -f "$(StateRepository_path)" ]]
}

StateRepository_read() {
  cat "$(StateRepository_path)" 2>/dev/null
}

StateRepository_write() { # <stateJson>
  JsonUtil_writeFile "$(StateRepository_path)" "$1"
}

StateRepository_create() { # <taskId>
  local template taskId="$1" json
  template="$(JsonUtil_readFile "$WF_HOME/state.template.json")"
  json="$(printf '%s' "$template" | jq -c --arg t "$taskId" '.taskId = $t' 2>/dev/null)" || return 1
  [[ -n "$json" ]] || return 1
  StateRepository_write "$json"
}
