#!/usr/bin/env bash
# persistence.sh — persistence locks follow the selected contract.
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENGINE="$(cd "$SCRIPT_DIR/../../.." && pwd)"
source "$ENGINE/scripts/lib/plugin-assets.sh"
PERSIST="$(wf_plugin_asset scripts/persist-contract.sh)"
D=$(mktemp -d)
trap 'rm -rf "$D"' EXIT
mkdir -p "$D/session" "$D/custom"
cp "$ENGINE/plugins/opencode-workflow-guard/contract/contract.template.json" "$D/source.json"
export OPENCODE_PROJECT_ROOT="$D"
pass=0
fail=0

for option in --file --from-file --score; do
  if output=$(bash "$PERSIST" "$option" 2>&1); then
    fail=$((fail+1)); echo "FAIL $option accepted without a value"
  else
    rc=$?
    if [[ "$rc" -eq 2 ]] && grep -Fq -- "$option requires a value" <<< "$output"; then
      pass=$((pass+1))
    else
      fail=$((fail+1)); echo "FAIL $option returned $rc without a clear value error"
    fi
  fi
done
if output=$(bash "$PERSIST" --unknown 2>&1); then
  fail=$((fail+1)); echo "FAIL unknown persistence option returned success"
else
  rc=$?
  if [[ "$rc" -eq 2 ]] && grep -Fq "Unknown option: --unknown" <<< "$output"; then
    pass=$((pass+1))
  else
    fail=$((fail+1)); echo "FAIL unknown persistence option returned $rc"
  fi
fi
if bash "$PERSIST" --help >/dev/null 2>&1; then
  pass=$((pass+1))
else
  fail=$((fail+1)); echo "FAIL explicit persistence help was rejected"
fi

if bash "$PERSIST" --file "$D/custom/contract.json" --from-file "$D/source.json" >/dev/null 2>&1; then
  [[ ! -e "$D/custom/contract.json.lockdir" && ! -e "$D/session/contract.json.lockdir" ]] \
    && pass=$((pass+1)) \
    || { fail=$((fail+1)); echo "FAIL custom contract lock was not released"; }
else
  fail=$((fail+1)); echo "FAIL custom contract persistence failed"
fi

if bash "$PERSIST" --from-file "$D/source.json" >/dev/null 2>&1; then
  [[ ! -e "$D/session/contract.json.lockdir" ]] \
    && pass=$((pass+1)) \
    || { fail=$((fail+1)); echo "FAIL default contract lock was not released"; }
else
  fail=$((fail+1)); echo "FAIL default contract persistence failed"
fi

if bash "$PERSIST" --file "$D/custom/failure.json" --from-file "$D/missing.json" >/dev/null 2>&1; then
  fail=$((fail+1)); echo "FAIL missing source was accepted"
elif [[ ! -e "$D/custom/failure.json.lockdir" ]]; then
  pass=$((pass+1))
else
  fail=$((fail+1)); echo "FAIL lock remained after missing-source failure"
fi

if bash "$PERSIST" --file "$D/custom/contract.json" --from-file "$D/source.json" --validate >/dev/null 2>&1; then
  pass=$((pass+1))
else
  fail=$((fail+1)); echo "FAIL valid staged contract failed validation"
fi

REAL_MKTEMP=$(command -v mktemp)
mkdir -p "$D/bin"
cat > "$D/bin/mktemp" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$1" >> "\$MKTEMP_LOG"
exec "$REAL_MKTEMP" "\$@"
EOF
chmod +x "$D/bin/mktemp"
export MKTEMP_LOG="$D/mktemp-args"
export PATH="$D/bin:$PATH"
: > "$MKTEMP_LOG"
if bash "$PERSIST" --file "$D/custom/contract.json" >/dev/null 2>&1; then
  grep -Fq "$D/custom/contract.json.tmp.XXXXXX" "$MKTEMP_LOG" \
    && pass=$((pass+1)) \
    || { fail=$((fail+1)); echo "FAIL staging file was not created beside target"; }
else
  fail=$((fail+1)); echo "FAIL same-directory staging persistence failed"
fi

printf '{"invalid":"schema"}\n' > "$D/invalid.json"
if SCHEMA_FILE="$D/missing-schema.json" bash "$PERSIST" --file "$D/custom/contract.json" --from-file "$D/invalid.json" --validate >/dev/null 2>&1; then
  fail=$((fail+1)); echo "FAIL invalid staged contract passed validation"
elif cmp -s "$D/custom/contract.json" "$D/source.json"; then
  pass=$((pass+1))
else
  fail=$((fail+1)); echo "FAIL validation failure changed the existing target"
fi

echo "persistence: contract persistence: $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
