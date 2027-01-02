#!/usr/bin/env bash
# run-tests.sh - regression suite for the workflow-guard engine.
# No framework, no network: bash + jq only. Runs in CI.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WF="$HERE/wf"
D="$(mktemp -d)"
trap 'rm -rf "$D"' EXIT
export WF_STATE_DIR="$D/session"
cd "$D" || exit 1

pass=0; fail=0
ok() { # <name> <actual> <expected>
  if [[ "$2" == "$3" ]]; then pass=$((pass + 1)); else fail=$((fail + 1)); echo "FAIL $1: expected [$3], got [$2]"; fi
}
run() { "$WF" "$@" 2>/dev/null; }

# ── init ─────────────────────────────────────────────────────────────────────
run init --task-id ses_test >/dev/null
ok "init creates state.json" "$(jq -r '.state' "$WF_STATE_DIR/state.json")" "INIT"
ok "init sets taskId" "$(jq -r '.taskId' "$WF_STATE_DIR/state.json")" "ses_test"
ok "status reports INIT" "$(run status | jq -r '.state')" "INIT"
ok "audit has workflow init event" "$(jq -r 'select(.type=="workflow") | .op' "$WF_STATE_DIR/audit.jsonl" | head -n 1)" "init"

# ── check: read is always allowed ───────────────────────────────────────────
ok "read tool allowed in INIT" "$(run check --tool read --target src/Main.java | jq -r '.allow')" "true"
ok "read shell allowed in INIT" "$(run check --tool bash --target 'cat README.md' | jq -r '.allow')" "true"

# ── check: write blocked outside EXECUTE ────────────────────────────────────
out="$(run check --tool write --target src/Main.java)"
ok "write denied in INIT" "$(printf '%s' "$out" | jq -r '.allow')" "false"
ok "write denial code" "$(printf '%s' "$out" | jq -r '.code')" "WRONG_STATE"

out="$(run check --tool bash --target 'rm -rf build')"
ok "mutating shell denied in INIT" "$(printf '%s' "$out" | jq -r '.code')" "WRONG_STATE"

# ── check: protected targets ────────────────────────────────────────────────
out="$(run check --tool write --target "$WF_STATE_DIR/state.json")"
ok "protected state.json denied" "$(printf '%s' "$out" | jq -r '.code')" "PROTECTED"
out="$(run check --tool write --target .env)"
ok "protected .env denied" "$(printf '%s' "$out" | jq -r '.code')" "PROTECTED"
out="$(run check --tool write --target opencode.json)"
ok "protected opencode.json denied" "$(printf '%s' "$out" | jq -r '.code')" "PROTECTED"
out="$(run check --tool write --target rules/policy.json)"
ok "protected rules/ dir denied" "$(printf '%s' "$out" | jq -r '.code')" "PROTECTED"
out="$(run check --tool bash --target 'cat .env.example')"
ok "shell read of .env.example allowed" "$(printf '%s' "$out" | jq -r '.allow')" "true"
out="$(run check --tool bash --target 'rm -rf session/notes.md')"
ok "shell write to session/ denied in INIT" "$(printf '%s' "$out" | jq -r '.code')" "PROTECTED"

# ── transition: score gate ──────────────────────────────────────────────────
out="$(run transition --to PLAN --agent orchestrator)"
ok "INIT -> PLAN needs a score" "$(printf '%s' "$out" | jq -r '.code')" "NOT_READY"

out="$(run score --state INIT --data '{"goal":"ship it","criteria":["works"]}')"
ok "INIT score PASS" "$(printf '%s' "$out" | jq -r '.verdict')" "PASS"
ok "INIT score combined" "$(printf '%s' "$out" | jq -r '.combined')" "100"

out="$(run transition --to PLAN --agent orchestrator)"
ok "INIT -> PLAN allowed after PASS" "$(printf '%s' "$out" | jq -r '.allow')" "true"
ok "state is PLAN" "$(run status | jq -r '.state')" "PLAN"

# ── transition: illegal edge ────────────────────────────────────────────────
out="$(run transition --to COMPLETE --agent orchestrator)"
ok "PLAN -> COMPLETE illegal" "$(printf '%s' "$out" | jq -r '.code')" "BAD_ARG"

# ── score FAIL then PASS ────────────────────────────────────────────────────
out="$(run score --state PLAN --data '{"summary":""}')"
ok "empty plan fails" "$(printf '%s' "$out" | jq -r '.verdict')" "FAIL"
out="$(run transition --to EXECUTE --agent orchestrator)"
ok "failed score keeps gate closed" "$(printf '%s' "$out" | jq -r '.code')" "NOT_READY"

out="$(run score --state PLAN --data '{"summary":"move files","files":["a.sh"]}')"
ok "plan score PASS" "$(printf '%s' "$out" | jq -r '.verdict')" "PASS"
ok "plan attempt increments" "$(printf '%s' "$out" | jq -r '.attempt')" "2"
out="$(run transition --to EXECUTE --agent orchestrator)"
ok "PLAN -> EXECUTE allowed" "$(printf '%s' "$out" | jq -r '.allow')" "true"

# ── EXECUTE allows writes ───────────────────────────────────────────────────
ok "write allowed in EXECUTE" "$(run check --tool write --target src/Main.java | jq -r '.allow')" "true"
ok "mutating shell allowed in EXECUTE" "$(run check --tool bash --target 'rm -rf build' | jq -r '.allow')" "true"
ok "protected still denied in EXECUTE" "$(run check --tool write --target .env | jq -r '.code')" "PROTECTED"
ok ".env.example allowed by negation in EXECUTE" "$(run check --tool write --target .env.example | jq -r '.allow')" "true"
ok "opencode.json still protected in EXECUTE" "$(run check --tool write --target opencode.json | jq -r '.code')" "PROTECTED"
ok "rules/ still protected in EXECUTE" "$(run check --tool write --target rules/policy.json | jq -r '.code')" "PROTECTED"
ok "shell redirection to protected denied in EXECUTE" "$(run check --tool bash --target 'echo x > opencode.json' | jq -r '.code')" "PROTECTED"
ok "shell mutation of ordinary path allowed in EXECUTE" "$(run check --tool bash --target 'rm -rf mysession' | jq -r '.allow')" "true"

# ── EXECUTE -> REVIEW -> COMPLETE ───────────────────────────────────────────
out="$(run score --state EXECUTE --data '{"filesChanged":["a.sh"],"testsPassed":true}')"
ok "execute score PASS" "$(printf '%s' "$out" | jq -r '.verdict')" "PASS"
run transition --to REVIEW --agent orchestrator >/dev/null
ok "state is REVIEW" "$(run status | jq -r '.state')" "REVIEW"

out="$(run score --state REVIEW --data '{"verdict":"FAIL","criticalIssues":2}')"
ok "review FAIL" "$(printf '%s' "$out" | jq -r '.verdict')" "FAIL"
run score --state REVIEW --data '{"verdict":"PASS","criticalIssues":0}' >/dev/null
run transition --to COMPLETE --agent orchestrator >/dev/null
ok "state is COMPLETE" "$(run status | jq -r '.state')" "COMPLETE"

# ── continuation edge: COMPLETE -> INIT needs override ─────────────────────
out="$(run transition --to INIT --agent orchestrator)"
ok "COMPLETE -> INIT needs override" "$(printf '%s' "$out" | jq -r '.code')" "NOT_READY"
out="$(run transition --to INIT --agent orchestrator --override user)"
ok "COMPLETE -> INIT allowed with override" "$(printf '%s' "$out" | jq -r '.allow')" "true"

# ── BLOCKED and override ────────────────────────────────────────────────────
WF_STATE_DIR="$D/s2" run init --task-id ses_two >/dev/null
export WF_STATE_DIR="$D/s2"
out="$(run transition --to BLOCKED --agent orchestrator --reason stuck)"
ok "any -> BLOCKED allowed" "$(printf '%s' "$out" | jq -r '.allow')" "true"
ok "blocked records from" "$(run status | jq -r '.blocked.from')" "INIT"
out="$(run transition --to INIT --agent orchestrator)"
ok "BLOCKED -> INIT needs override" "$(printf '%s' "$out" | jq -r '.code')" "NOT_READY"
out="$(run transition --to INIT --agent orchestrator --override user)"
ok "BLOCKED -> INIT allowed with override" "$(printf '%s' "$out" | jq -r '.allow')" "true"
ok "blocked cleared" "$(run status | jq -r '.blocked.from')" "null"

# ── modes: shadow and off ───────────────────────────────────────────────────
export WF_STATE_DIR="$D/s3"
run init --task-id ses_three >/dev/null
out="$(WORKFLOW_MODE=shadow run check --tool write --target src/Main.java)"
ok "shadow allows a would-deny" "$(printf '%s' "$out" | jq -r '.allow')" "true"
ok "shadow logs would_deny" "$(jq -r 'select(.status=="would_deny") | .code' "$WF_STATE_DIR/audit.jsonl" | tail -n 1)" "WRONG_STATE"

out="$(WORKFLOW_MODE=off run check --tool write --target .env)"
ok "off allows everything" "$(printf '%s' "$out" | jq -r '.allow')" "true"

# ── audit never blocks ──────────────────────────────────────────────────────
rm -f "$WF_STATE_DIR/audit.jsonl"
mkdir -p "$WF_STATE_DIR/audit.jsonl"   # a directory: every append fails
out="$(run check --tool write --target src/Main.java)"
ok "audit failure does not change the decision" "$(printf '%s' "$out" | jq -r '.code')" "WRONG_STATE"
out="$(run check --tool read --target src/Main.java)"
ok "audit failure does not block allow" "$(printf '%s' "$out" | jq -r '.allow')" "true"
ok "audit off still honours decisions" "$(WORKFLOW_AUDIT=off run check --tool write --target src/Main.java | jq -r '.code')" "WRONG_STATE"
rmdir "$WF_STATE_DIR/audit.jsonl"

# ── audit content ───────────────────────────────────────────────────────────
run check --tool write --target src/Main.java >/dev/null
ok "audit has tool event" "$(jq -r 'select(.type=="tool") | .op' "$WF_STATE_DIR/audit.jsonl" | tail -n 1)" "check"

# ── util unit tests ─────────────────────────────────────────────────────────
source "$HERE/src/util/ShellUtil.sh"
for c in 'echo hi' 'cat a.txt' 'ls -la' 'cat a.svg 2>&1' 'git status' 'grep -r foo .'; do
  ShellUtil_isMutating "$c" && { fail=$((fail + 1)); echo "FAIL mutating false-positive: $c"; } || pass=$((pass + 1))
done
for c in 'rm -rf x' 'echo hi > out.txt' 'cat a >> b' 'cp a b' 'sed -i s/a/b/ f' 'python3 -c "1"' 'mv a b' 'curl -o f http://x'; do
  ShellUtil_isMutating "$c" && pass=$((pass + 1)) || { fail=$((fail + 1)); echo "FAIL mutating false-negative: $c"; }
done

source "$HERE/src/util/PathUtil.sh"
pats='["state.json","session/",".env",".env.*",".gitignore"]'
for p in 'state.json' "$D/session/x" '.env' '.env.local' 'a/state.json'; do
  PathUtil_isProtected "$p" "$pats" && pass=$((pass + 1)) || { fail=$((fail + 1)); echo "FAIL protected missed: $p"; }
done
for p in 'src/Main.java' 'README.md' 'mysession/notes.md' '.gitignore2'; do
  PathUtil_isProtected "$p" "$pats" && { fail=$((fail + 1)); echo "FAIL protected false-positive: $p"; } || pass=$((pass + 1))
done
neg='[".env*","!.env.example"]'
PathUtil_isProtected '.env.example' "$neg" && { fail=$((fail + 1)); echo "FAIL negation ignored: .env.example"; } || pass=$((pass + 1))
PathUtil_isProtected '.env.local' "$neg" && pass=$((pass + 1)) || { fail=$((fail + 1)); echo "FAIL negation missed: .env.local"; }

# ── state.json stays valid JSON ─────────────────────────────────────────────
ok "state.json is valid json" "$(jq -e . "$WF_STATE_DIR/state.json" >/dev/null 2>&1 && echo yes || echo no)" "yes"

echo "workflow-guard engine tests: $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
