#!/usr/bin/env bash
# T30-foundation.sh — file-based workflow-guard foundation regression gate.
# Covers the additive shadow-first mechanisms: contract revision + CAS, the
# transition journal, idempotency keys, the rollout mode block, and the
# outcome vocabulary. Passes only when existing behavior is unchanged.
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENGINE="$(cd "$SCRIPT_DIR/../.." && pwd)"
T="$ENGINE/scripts/transition.sh"
M="$ENGINE/scripts/lib/guard-matcher.sh"
D=$(mktemp -d); trap 'rm -rf "$D"' EXIT
mkdir -p "$D/session"
cp "$ENGINE/contract/contract.template.json" "$D/contract.json"
printf '# STATE\n\n## Current Focus\n\nTest.\n\n## Known Blockers\n\nNone.\n' > "$D/state.md"
python3 - "$D/contract.json" <<'PY'
import json
import sys

path = sys.argv[1]
with open(path, "r", encoding="utf-8") as handle:
    contract = json.load(handle)
contract["session_bootstrap"] = {
    "at": "2026-12-30T00:00:00Z",
    "ses_id": "ses_t30",
    "parent_id": None,
    "dir": sys.argv[1].rsplit("/", 1)[0],
    "files_copied": [],
    "engine_version": "0.8.2",
}
contract["governance"]["memory_bootstrap"]["at"] = "2026-12-30T00:00:00Z"
contract["governance"]["user_override"] = True
contract["score"]["combined"] = 60
contract["score"]["verdict"] = "RETRY"
contract["retry"]["attempt"] = 3
with open(path, "w", encoding="utf-8") as handle:
    json.dump(contract, handle)
PY
export CONTRACT_FILE="$D/contract.json" AUDIT_FILE="$D/audit.jsonl" RULES_FILE="$ENGINE/rules/rules.json"
export OPENCODE_SESSION_ID="ses_t30"
printf '{"ts":"2026-12-30T00:00:00Z","op":"guard_armed","pid":1,"session_id":"ses_t30"}\n' > "$D/audit.jsonl"
JOURNAL="$D/journal.jsonl"
pass=0; fail=0
ok()  { pass=$((pass+1)); }
bad() { fail=$((fail+1)); echo "FAIL $1"; }
expect_eq() { [[ "$2" == "$3" ]] && ok || bad "$1 (expected $3, got $2)"; }

# 1. Template carries the revision field.
expect_eq "template revision" "1" "$(jq -r '.revision // empty' "$ENGINE/contract/contract.template.json")"

# 2. Rollout block in rules.json: shadow default plus the three modes.
jq -e '.rollout.default_mode == "shadow" and (.rollout.modes | sort == ["enforce", "shadow", "warn"])' \
  "$ENGINE/rules/rules.json" >/dev/null 2>&1 && ok || bad "rules rollout block"

# 3. Outcome vocabulary constants exist in the canonical matcher.
for c in WF_OUTCOME_ALLOWED WF_OUTCOME_DENIED WF_OUTCOME_STALE_REVISION \
         WF_OUTCOME_ALREADY_APPLIED WF_OUTCOME_LOCK_TIMEOUT \
         WF_OUTCOME_CONTROLLER_ERROR WF_OUTCOME_SHADOW_DENY; do
  grep -q "$c=" "$M" && ok || bad "outcome constant $c"
done

# 4. Normal transition (no new flags) behaves as today and increments revision.
bash "$T" --to PLAN --agent orchestrator --evidence "file:$D/state.md" >/dev/null 2>&1 \
  && ok || bad "baseline transition failed"
expect_eq "state after transition" "PLAN" "$(jq -r '.state' "$D/contract.json")"
expect_eq "revision incremented" "2" "$(jq -r '.revision' "$D/contract.json")"

# 5. Journal recorded intent + commit for the transition.
expect_eq "journal lines" "2" "$(wc -l < "$JOURNAL" | tr -d ' ')"
expect_eq "journal intent line" "1" \
  "$(jq -s '[.[] | select(type == "object" and .op == "intent" and .from == "INIT" and .to == "PLAN" and .revision == 2)] | length' "$JOURNAL")"
expect_eq "journal commit line" "1" \
  "$(jq -s '[.[] | select(type == "object" and .op == "commit" and .from == "INIT" and .to == "PLAN" and .revision == 2)] | length' "$JOURNAL")"

# 6. Controller audit carries the shadow rollout mode.
tail -n 1 "$D/audit.jsonl" | jq -e '.mode == "shadow"' >/dev/null 2>&1 && ok || bad "audit mode shadow"

# 7. --expect-revision mismatch: STALE_REVISION, non-zero exit, no write.
out=$(bash "$T" --to PLAN_SCORED --agent orchestrator --evidence "file:$D/state.md" --expect-revision 99 2>&1); rc=$?
[[ $rc -ne 0 ]] && ok || bad "stale revision exited zero"
printf '%s' "$out" | grep -q "STALE_REVISION" && ok || bad "STALE_REVISION not reported"
expect_eq "state unchanged after stale" "PLAN" "$(jq -r '.state' "$D/contract.json")"
expect_eq "revision unchanged after stale" "2" "$(jq -r '.revision' "$D/contract.json")"

# 8. Matching --expect-revision succeeds (CAS write).
bash "$T" --to PLAN_SCORED --agent orchestrator --evidence "file:$D/state.md" --expect-revision 2 >/dev/null 2>&1 \
  && ok || bad "matching expect-revision failed"
expect_eq "revision after CAS write" "3" "$(jq -r '.revision' "$D/contract.json")"
# The schema gates *_SCORED states on score.combined >= 70. Real flows enter
# PLAN_SCORED through persist-contract with a real score; the fixture mirrors
# that so the following pre_transition calls validate cleanly.
jq '.score.combined = 60' "$D/contract.json" > "$D/c.new" && mv "$D/c.new" "$D/contract.json"

# 9. Idempotency: a committed key blocks the second attempt with ALREADY_APPLIED.
# The escalation edge requires retries exhausted and the unblock edge requires
# governance.user_override=true (state-guard N3); the fixture sets both.
jq '.retry.attempt = 3' "$D/contract.json" > "$D/c.new" && mv "$D/c.new" "$D/contract.json"
bash "$T" --to BLOCKED --agent orchestrator --evidence "file:$D/state.md" >/dev/null 2>&1 \
  && ok || bad "transition to BLOCKED failed"
jq '.governance.user_override = true' "$D/contract.json" > "$D/c.new" && mv "$D/c.new" "$D/contract.json"
bash "$T" --to PLAN --agent orchestrator --evidence manual:operator-approved >/dev/null 2>&1 \
  && ok || bad "BLOCKED recovery failed"
out=$(bash "$T" --to PLAN_SCORED --agent orchestrator --evidence "file:$D/state.md" --idempotency-key k1 2>&1); rc=$?
[[ $rc -eq 0 ]] && ok || bad "first keyed transition failed: $out"
expect_eq "keyed commit stored" "1" \
  "$(jq -s '[.[] | select(type == "object" and .op == "commit" and .idempotency_key == "k1")] | length' "$JOURNAL")"
out=$(bash "$T" --to PLAN_SCORED --agent orchestrator --evidence "file:$D/state.md" --idempotency-key k1 2>&1); rc=$?
[[ $rc -eq 0 ]] && ok || bad "duplicate key exited non-zero: $out"
printf '%s' "$out" | grep -q "ALREADY_APPLIED" && ok || bad "ALREADY_APPLIED not reported"
expect_eq "state unchanged after duplicate" "PLAN_SCORED" "$(jq -r '.state' "$D/contract.json")"
expect_eq "one commit for key" "1" \
  "$(jq -s '[.[] | select(type == "object" and .op == "commit" and .idempotency_key == "k1")] | length' "$JOURNAL")"

# 10. Journal bookkeeping: every commit has a matching intent.
expect_eq "intents equal commits" \
  "$(jq -s '[.[] | select(type == "object" and .op == "commit")] | length' "$JOURNAL")" \
  "$(jq -s '[.[] | select(type == "object" and .op == "intent")] | length' "$JOURNAL")"

# 11. --recover reports the last journal line and the revision match.
out=$(bash "$T" --recover 2>&1)
printf '%s' "$out" | grep -q '"op":"commit"' && ok || bad "recover did not print last journal line"
printf '%s' "$out" | grep -q "revision: match" && ok || bad "recover did not report revision match"
jq '.revision = 99' "$D/contract.json" > "$D/c.new" && mv "$D/c.new" "$D/contract.json"
out=$(bash "$T" --recover 2>&1)
printf '%s' "$out" | grep -q "revision: mismatch" && ok || bad "recover did not flag mismatch"

# 12. A session without a pre-existing journal still transitions (best effort).
D2="$D/fresh"; mkdir -p "$D2"
cp "$ENGINE/contract/contract.template.json" "$D2/contract.json"
if CONTRACT_FILE="$D2/contract.json" AUDIT_FILE="$D2/audit.jsonl" \
  bash "$T" --to PLAN --agent orchestrator --evidence "file:$D/state.md" >/dev/null 2>&1; then
  ok
else
  bad "transition without pre-existing journal failed"
fi
[[ -f "$D2/journal.jsonl" ]] && ok || bad "journal not created"

# 13. Contract stays valid JSON after every writer.
jq -e . "$D/contract.json" >/dev/null 2>&1 && ok || bad "contract corrupt"

echo "T30 foundation: $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
