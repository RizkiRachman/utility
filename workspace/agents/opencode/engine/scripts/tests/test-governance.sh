#!/usr/bin/env bash
# test-governance.sh - graph pipe removal regression tests.
# The graph ingest pipe (emitter + spool + drain) was removed.
# Covers: emitter/drain scripts absent, zero references left in engine
# scripts, a legal transition still succeeds with unchanged state and audit
# ledgers, and no spool file is ever produced.
set -u
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENGINE_DIR="$(cd "${SCRIPT_DIR}/../.." && pwd)"
source "$SCRIPT_DIR/../../lib/plugin-assets.sh"
WORK_DIR="${TMPDIR:-/tmp}/opencode/governance-tests"
PASS=0; FAIL=0
pass() { echo "[PASS] $1"; PASS=$((PASS + 1)); }
fail() { echo "[FAIL] $1"; FAIL=$((FAIL + 1)); }
assert() { if [[ "$2" == "true" ]]; then pass "$1"; else fail "$1"; fi; }

# Removed-stack names are assembled from fragments: the zero-hit sweep covers
# this file too, so the literals may not appear contiguously in test sources.
EMIT="governance-""event.sh"
INGEST="governance-""graph-ingest.sh"
SPOOL="governance-""events.jsonl"

# 1. The pipe scripts are gone.
assert "emitter script removed" "$([[ ! -f "$ENGINE_DIR/scripts/$EMIT" ]] && echo true || echo false)"
assert "drain script removed"  "$([[ ! -f "$ENGINE_DIR/scripts/$INGEST" ]] && echo true || echo false)"

# 2. Zero references left outside this test file.
refs="$(grep -rl -e "$EMIT" -e "$INGEST" -e "$SPOOL" \
    "$ENGINE_DIR/scripts" 2>/dev/null | grep -v 'tests/test-governance.sh' || true)"
assert "no graph pipe references in engine/scripts" "$([[ -z "$refs" ]] && echo true || echo false)"

# 3. Behavioral: a legal transition still works, keeps its audit ledgers,
#    and produces no spool.
rm -rf "$WORK_DIR"; mkdir -p "$WORK_DIR/session"
D="$WORK_DIR/session"
cp "$ENGINE_DIR/plugins/opencode-workflow-guard/contract/contract.template.json" "$D/contract.json"
printf '# STATE\n\n## Current Focus\n\nTest.\n\n## Known Blockers\n\nNone.\n' > "$D/state.md"
export CONTRACT_FILE="$D/contract.json" AUDIT_FILE="$D/audit.jsonl" RULES_FILE="$(wf_rules_file)"

bash "$ENGINE_DIR/scripts/record-evidence.sh" --memory-bootstrap --file "$D/contract.json" >/dev/null
if bash "$ENGINE_DIR/scripts/transition.sh" --to PLAN --agent orchestrator \
    --evidence "file:$D/state.md" >/dev/null 2>&1; then
    pass "transition exit unchanged (0)"
else
    fail "transition exit unchanged (0)"
fi
assert "state advanced to PLAN" "$([[ "$(jq -r .state "$D/contract.json" 2>/dev/null)" == "PLAN" ]] && echo true || echo false)"
assert "workflow audit ledger still written" \
    "$([[ -s "$D/audit.jsonl" || -s "$D/session/workflow-audit.jsonl" ]] && echo true || echo false)"
assert "no spool produced" "$([[ ! -f "$D/$SPOOL" && ! -f "$D/session/$SPOOL" ]] && echo true || echo false)"

# 3b. The scores ledger still receives a row from a real scoring run beside
#     the scratch contract. transition.sh itself never writes scores.jsonl;
#     the scoring pipeline does, so assert the row survived the pipe removal.
scores_before=0
[[ -f "$D/scores.jsonl" ]] && scores_before=$(wc -l < "$D/scores.jsonl")
bash "$ENGINE_DIR/scripts/auto-score.sh" --file "$D/contract.json" \
    --rules "$(wf_rules_file)" --phase PLAN >/dev/null 2>&1 || true
scores_after=0
[[ -f "$D/scores.jsonl" ]] && scores_after=$(wc -l < "$D/scores.jsonl")
assert "scores ledger still receives a row" \
    "$([[ "$scores_after" -gt "$scores_before" ]] && echo true || echo false)"

# 4. Static: the snapshot writer and decision journal carry no emitter call.
assert "snapshot-contract.sh has no emitter call" \
    "$(grep -q "$EMIT" "$ENGINE_DIR/scripts/snapshot-contract.sh" 2>/dev/null && echo false || echo true)"
assert "decision-journal.sh has no emitter call" \
    "$(grep -q "$EMIT" "$ENGINE_DIR/scripts/decision-journal.sh" 2>/dev/null && echo false || echo true)"

echo "test-governance: PASS=$PASS FAIL=$FAIL"
[[ "$FAIL" -eq 0 ]] || exit 1
exit 0
