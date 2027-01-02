#!/usr/bin/env bash
# knowledge.sh - thin CLI adapter for the lean-ctx knowledge store (R2-14).
# The engine historically used the MCP tool name (ctx_knowledge) as if it
# were a CLI command; the deployed binary only ships the knowledge command.
# These wrappers target the deployed CLI and fall back to the legacy
# spelling so callers keep working across lean-ctx versions. They fail
# loudly (non-zero) so existing caller error handling stays effective.
#
# Scope: these wrappers are for non-agent-shell automation (hooks, CI, engine
# scripts). Agent shells must use the MCP tools directly - lean-ctx's own
# subcommand gate denies `knowledge remember` / `session save` from an agent
# shell regardless of the baked bare "lean-ctx" allowlist entry.

# kb_remember VALUE KEY [CATEGORY] - store a fact (default: decisions)
kb_remember() {
    local value="$1" key="$2" category="${3:-decisions}"
    if lean-ctx knowledge --help >/dev/null 2>&1; then
        lean-ctx knowledge remember "$value" --category "$category" --key "$key"
    else
        lean-ctx ctx_knowledge remember --key "$key" --value "$value"
    fi
}

# kb_recall QUERY - semantic recall; the key text works well as a query
kb_recall() {
    local query="$1"
    if lean-ctx knowledge --help >/dev/null 2>&1; then
        lean-ctx knowledge recall "$query"
    else
        lean-ctx ctx_knowledge recall --query "$query"
    fi
}

# kb_recall_key KEY - exact-key recall for receipt-bound envelope reseed (R6).
# Tries the deployed CLI first, then the legacy spelling, then query recall
# with the key text. Prints the recalled text on stdout; callers treat it as
# untrusted and pass it through kb_redact before use (AC-7.4). Fails
# non-zero when no recall path answers.
kb_recall_key() {
    local key="$1"
    if lean-ctx knowledge --help >/dev/null 2>&1; then
        lean-ctx knowledge recall --key "$key" --mode exact 2>/dev/null && return 0
        lean-ctx knowledge recall "$key" 2>/dev/null && return 0
        return 1
    fi
    lean-ctx ctx_knowledge recall --key "$key" --mode exact 2>/dev/null && return 0
    lean-ctx ctx_knowledge recall --query "$key" 2>/dev/null && return 0
    return 1
}

# kb_redact TEXT - mask secret-shaped assignments so repair feedback and
# recalled snapshots never leak credentials (AC-7.4). Prints redacted text.
kb_redact() {
    printf '%s' "$1" | sed -E \
      -e 's/(api[_-]?key|apikey|token|secret|password|passwd|pwd|bearer|authorization|credentials?)([[:space:]]*[:=][[:space:]]*)[^[:space:]]+/\1\2[REDACTED]/Ig'
}
