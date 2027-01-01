#!/usr/bin/env bash
# ManifestRepository.sh - reads action/<state>/manifest.json.

ManifestRepository_path() { # <stateName>
  printf '%s/action/%s/manifest.json' "$WF_HOME" "$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')"
}

ManifestRepository_load() { # <stateName>
  cat "$(ManifestRepository_path "$1")" 2>/dev/null
}

ManifestRepository_checks() { # <stateName> -> one check script name per line
  printf '%s' "$(ManifestRepository_load "$1")" | jq -r '.checks[]?' 2>/dev/null
}
