#!/usr/bin/env bash
# JsonUtil.sh - small JSON helpers built on jq.

JsonUtil_valid() { # <json>
  printf '%s' "$1" | jq -e . >/dev/null 2>&1
}

JsonUtil_get() { # <json> <field> -> raw text, empty when missing
  printf '%s' "$1" | jq -r --arg f "$2" '.[$f] // empty' 2>/dev/null
}

JsonUtil_getJson() { # <json> <field> -> compact JSON value (null when missing)
  printf '%s' "$1" | jq -c --arg f "$2" '.[$f] // null' 2>/dev/null
}

JsonUtil_query() { # <json> <jq filter> -> raw text
  printf '%s' "$1" | jq -r "$2" 2>/dev/null
}

JsonUtil_queryJson() { # <json> <jq filter> -> compact JSON
  printf '%s' "$1" | jq -c "$2" 2>/dev/null
}

JsonUtil_readFile() { # <path>
  cat "$1" 2>/dev/null
}

JsonUtil_writeFile() { # <path> <content>, atomic rename
  local path="$1" content="$2" dir tmp
  dir="$(dirname "$path")"
  mkdir -p "$dir" 2>/dev/null || return 1
  tmp="$path.tmp.$$"
  printf '%s\n' "$content" > "$tmp" || { rm -f "$tmp"; return 1; }
  mv -f "$tmp" "$path"
}
