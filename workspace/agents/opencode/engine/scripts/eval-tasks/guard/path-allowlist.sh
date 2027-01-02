#!/usr/bin/env bash
# path-allowlist.sh - slash-style protected patterns match at path
# segment boundaries in the opaque shell fallback, and the read-only
# judge-coverage.sh lane is invocable through the controller after leaving
# shell_policy.protected_patterns (its policy_manifest pin stays).
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENGINE="$(cd "$SCRIPT_DIR/../../.." && pwd)"
source "$ENGINE/scripts/lib/plugin-assets.sh"
C="$(wf_plugin_asset scripts/workflow-controller.sh)"
M="$(wf_plugin_asset lib/guard-matcher.sh)"
D=$(mktemp -d); trap 'rm -rf "$D"' EXIT
mkdir -p "$D/session"
cp "$ENGINE/plugins/opencode-workflow-guard/contract/contract.template.json" "$D/contract.json"
cp "$(wf_rules_file)" "$D/rules.json"
export CONTRACT_FILE="$D/contract.json" AUDIT_FILE="$D/audit.jsonl" RULES_FILE="$D/rules.json"
unset WORKFLOW_SESSION_ROOT OPENCODE_SESSION_ID OPENCODE_PARENT_SESSION_ID
pass=0; fail=0
ck() { [[ "$2" == "$3" ]] && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL $1: expected [$3], got [$2]"; }; }

# Direct matcher probe (hardening-corpus style): rc 0 = protected, rc 1 = allow.
source "$M"
PATS=()
while IFS= read -r p; do PATS+=("$p"); done < <(jq -r '.enforcement.shell_policy.protected_patterns[]?' "$RULES_FILE")
verdict() { guard_shell_verdict "$1" "${PATS[@]}" >/dev/null 2>&1 && echo deny || echo allow; }
ctl() { bash "$C" pre_shell --command "$1" >/dev/null 2>&1 && echo allow || echo deny; }

# 1. Slash-style patterns match at path-segment boundaries only: a match
#    preceded by a path character ([A-Za-z0-9._-]) is a sibling name. A
#    directory literally named session/ stays protected anywhere in the
#    path (parity with the canonical component matcher).
ck "sibling session dir"     "$(verdict "bash -c 'cat mysession/notes.md'")" allow
ck "nested sibling dir"      "$(verdict "bash -c 'head -1 amplify/mysession/state.md'")" allow
ck "nested session dir"      "$(verdict "bash -c 'head -1 amplify/session/state.md'")" deny
ck "sibling docs adr dir"    "$(verdict "bash -c 'cat mydocs/adr/design.md'")" allow
ck "sibling at text start"   "$(verdict "bash -c 'mysession/notes.md'")" allow

# 2. Real artifacts stay denied through the same fallback.
ck "contract json opaque"    "$(verdict "bash -c 'echo x > session/contract.json'")" deny
ck "scores ledger opaque"    "$(verdict "bash -c 'tail -1 session/scores.jsonl'")" deny
ck "tool audit opaque"       "$(verdict "bash -c 'cat session/tool-audit.jsonl'")" deny
ck "loop state opaque"       "$(verdict "bash -c 'rm session/loop-state.json'")" deny
ck "learning records opaque" "$(verdict "bash -c 'rm session/learning-records.jsonl'")" deny
ck "workflow audit opaque"   "$(verdict "bash -c 'truncate -s 0 session/workflow-audit.jsonl'")" deny
ck "sandbox session opaque"  "$(verdict "bash -c 'cat sandbox/session/state.md'")" deny
ck "dot session opaque"      "$(verdict "bash -c 'echo x > .session/scratch'")" deny
ck "dot-slash boundary"      "$(verdict "bash -c 'cat ./session/contract.json'")" deny
ck "bare filename opaque"    "$(verdict "sh -c 'rm contract.json'")" deny
ck "bare interpreter write"  "$(verdict "python3 -c \"open('contract.json','w')\"")" deny

# 3. judge-coverage.sh: dropped from shell_policy.protected_patterns, the
#    policy_manifest pin intact; invocable plain and opaque. An opaque
#    invocation that also names a session/ path stays conservative-deny.
ck "patterns dropped judge-coverage" "$(jq -r '.enforcement.shell_policy.protected_patterns | index("judge-coverage.sh") | if . == null then "dropped" else "present" end' "$RULES_FILE")" dropped
ck "manifest pin kept" "$(jq -r '.enforcement.policy_manifest.files | map(select(endswith("judge-coverage.sh"))) | if length > 0 then "kept" else "missing" end' "$RULES_FILE")" kept
ck "controller judge-coverage plain"  "$(ctl "bash $ENGINE/scripts/judge-coverage.sh --help")" allow
ck "controller judge-coverage opaque" "$(ctl "bash -c 'bash scripts/judge-coverage.sh --help'")" allow
ck "controller judge-coverage ledger read" "$(ctl "bash $ENGINE/scripts/judge-coverage.sh session/scores.jsonl")" allow
ck "controller opaque ledger path deny"    "$(ctl "bash -c 'bash scripts/judge-coverage.sh session/scores.jsonl'")" deny

# 4. hardening-corpus-style hardening corpus still passes end to end.
if bash "$ENGINE/scripts/eval-tasks/guard/hardening-corpus.sh" >/dev/null 2>&1; then
  pass=$((pass+1))
else
  fail=$((fail+1)); echo "FAIL path-allowlist: guard hardening corpus regressed"
fi

echo "path-allowlist: guard path allowlist: $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
