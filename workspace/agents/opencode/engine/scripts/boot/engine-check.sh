#!/bin/sh
# boot/engine-check.sh — Engine boot self-check gate (sourced by entrypoint.sh)
#
# Optional preflight that validates the bundled workflow-state-engine before
# OpenCode starts, using the same scripts a developer would run by hand
# (validate-contract.sh --score, check-plugins.sh). Pure POSIX sh: sourced
# (not executed) by the /bin/sh entrypoint, so no bashisms.
#
# Env consumed (defaults live in entrypoint.sh):
#   ENGINE_BOOT_CHECK    true|false  enable the self-check (default: false)
#   ENGINE_BOOT_STRICT   true|false  exit 1 if any check fails (default: false)
#   ENGINE_BOOT_TIMEOUT  seconds     per-check timeout (default: 30)
#   MCP_CHECK_CONFIG     path        config passed to check-plugins.sh
#
# Function body moved verbatim from entrypoint.sh (engine_boot_checks).

engine_boot_checks() {
  failures=0

  # Doc hygiene runs on every boot, independent of ENGINE_BOOT_CHECK. An
  # engine update can restore an older snapshot after the build gate ran, so
  # the deployed docs must be revalidated at startup.
  failed_gates=""
  for gate in /opt/engine/scripts/eval-tasks/docs/doc-hygiene.sh \
              /opt/engine/scripts/eval-tasks/docs/doc-style.sh; do
    [ -f "$gate" ] || continue
    name=$(basename "$gate")
    echo "[entrypoint] engine boot: doc gate $name"
    # `if cmd` keeps a failing gate from aborting this sourced script under
    # the entrypoint's `set -e`; the assignment form would exit before the
    # detail below can be printed.
    if out=$(timeout "${ENGINE_BOOT_TIMEOUT:-30}" bash "$gate" 2>&1); then
      echo "[entrypoint]   OK    $name"
    else
      echo "[entrypoint]   FAIL  $name" >&2
      detail=$(printf '%s\n' "$out" | grep -E '^(FAIL|ERROR)' | head -5 || true)
      [ -n "$detail" ] || detail=$(printf '%s\n' "$out" | tail -3)
      [ -z "$detail" ] || printf '%s\n' "$detail" | sed 's/^/      /' >&2
      failed_gates="$failed_gates $name"
      failures=$((failures + 1))
    fi
  done
  if [ "$failures" -gt 0 ]; then
    failed_gates=${failed_gates# }
    echo "[entrypoint] WARNING: $failures doc gate(s) failed ($failed_gates); continuing with stale docs" >&2
  fi

  # Envelope auto-repair (R5-R7) requires a working Draft 2020-12 validator
  # (D11.7): the repair script fails closed with validator_unavailable when
  # python3-jsonschema is missing. Probe loudly on every boot so the gap is
  # visible before any repair is attempted, not only at deny time.
  probe="import jsonschema"
  if ! python3 -c "$probe" >/dev/null 2>&1; then
    echo "[entrypoint]   FAIL  validator_unavailable: python3-jsonschema not importable; envelope auto-repair will fail closed (bake python3-jsonschema into the image)" >&2
    failures=$((failures + 1))
  fi

  if [ "$ENGINE_BOOT_CHECK" != "true" ]; then
    echo "[entrypoint] engine boot checks disabled"
    return 0
  fi

  if [ ! -d /opt/engine/scripts ]; then
    echo "[entrypoint] WARNING: /opt/engine not found; skipping engine boot checks" >&2
    return 0
  fi

  echo "[entrypoint] engine boot: validating contract template (timeout ${ENGINE_BOOT_TIMEOUT}s)..."
  wf_template="$(bash -c '. /opt/engine/scripts/lib/plugin-assets.sh && wf_contract_template' 2>/dev/null || true)"
  if [ -z "$wf_template" ] || [ ! -f "$wf_template" ]; then
    echo "[entrypoint]   SKIP  contract template (workflow-guard plugin not located)" >&2
  elif timeout "$ENGINE_BOOT_TIMEOUT" bash /opt/engine/scripts/validate-contract.sh --file "$wf_template" --score; then
    echo "[entrypoint]   OK    contract template"
  else
    echo "[entrypoint]   FAIL  contract template" >&2
    failures=$((failures + 1))
  fi

  echo "[entrypoint] engine boot: checking plugins (config $MCP_CHECK_CONFIG)..."
  if timeout "$ENGINE_BOOT_TIMEOUT" bash /opt/engine/scripts/check-plugins.sh "$MCP_CHECK_CONFIG"; then
    echo "[entrypoint]   OK    plugins"
  else
    echo "[entrypoint]   FAIL  plugins" >&2
    failures=$((failures + 1))
  fi

  if [ "$failures" -gt 0 ]; then
    if [ "$ENGINE_BOOT_STRICT" = "true" ]; then
      echo "[entrypoint] ERROR: $failures engine boot check(s) failed (ENGINE_BOOT_STRICT=true)" >&2
      exit 1
    fi
    echo "[entrypoint] WARNING: continuing with $failures engine boot check(s) failed" >&2
  else
    echo "[entrypoint] engine boot: all checks passed"
  fi
}
