#!/usr/bin/env bash
# hardening-corpus.sh - regression gate for the workflow-guard hardening
# (F-01..F-12, I-05/I-14/I-04-shadow). Sections:
#   A  bash matcher vs JS mirror parity corpus (shell verdicts, path matches)
#   B  controller: matching, lanes, break-glass, terminal lockdown
#   C  scoring/state: tier1 floor, terminal COMPLETE, manifest tamper
#   D  learner lane: sanctioned write allowed, bare redirect denied
#   E  resilience: controller timeout -> mutating denied, post best-effort
#   F  plugin lane reroute: lane tool denied in COMPLETE is allowed via the
#      maintenance lane end-to-end (guard.js + real controller), then the
#      third call hits the lane rate limit
# Standalone like installer-trust: exit nonzero on any failed check.
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENGINE="$(cd "$SCRIPT_DIR/../../.." && pwd)"
source "$ENGINE/scripts/lib/plugin-assets.sh"
C="$(wf_plugin_asset scripts/workflow-controller.sh)"
G="$(wf_plugin_asset guard.js)"
M="$ENGINE/scripts/lib/guard-matcher.sh"
L="$(wf_plugin_asset scripts/learning-record.sh)"
RULES_SRC="$(wf_rules_file)"
unset WORKFLOW_OPERATOR_OVERRIDE
D=$(mktemp -d); trap 'rm -rf "$D"' EXIT
mkdir -p "$D/session" "$D/rules" "$D/policy" "$D/repo" "$D/adr/docs"
pass=0; fail=0
ck() { [[ "$2" == "$3" ]] && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL $1: expected [$3], got [$2]"; }; }
ckne() { [[ "$2" != "$3" ]] && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL $1: expected NOT [$3]"; }; }

export CONTRACT_FILE="$D/contract.json"
export RULES_FILE="$D/rules.json"
export AUDIT_FILE="$D/audit.jsonl"
cp "$(wf_contract_template)" "$D/contract.json"
jq '.session.task_id = "t29-guard" | .governance.memory_bootstrap.at = "2026-12-30T00:00:00Z"' "$D/contract.json" > "$D/c.new" && mv "$D/c.new" "$D/contract.json"
cp "$RULES_SRC" "$D/rules.json"
printf 'state log\n' > "$D/state.md"
ctl() { bash "$C" "$@" >/dev/null 2>&1 && echo allow || echo deny; }
set_state() {
  # The schema gates the scored phases (PLAN, EXECUTE, REVIEW) on score.combined
  # being in the PASS or RETRY band, so the fixture bumps score alongside state.
  # G0 session isolation: envelopes past INIT also carry the receipt stamped
  # by session-isolation-guard.sh (the controller denies without it).
  jq --arg s "$1" --arg d "$D" \
     '.state = $s
      | if ($s == "PLAN" or $s == "EXECUTE" or $s == "REVIEW") then .score.combined = 90 | .score.verdict = "PASS"
        elif $s == "BLOCKED" then .retry.attempt = 3
        else . end
       | .governance.memory_bootstrap.at = "2026-12-30T00:00:00Z"
      | .session_bootstrap = {at: "2026-01-01T00:00:00Z", ses_id: "t29-ses", parent_id: null, dir: $d, files_copied: [], engine_version: "0"}' \
    "$D/contract.json" > "$D/c.new" && mv "$D/c.new" "$D/contract.json"
}

# ── Section A: bash matcher vs JS mirror parity corpus ──────────────────────
A_TMP="$D/parity"
mkdir -p "$A_TMP/session" "$A_TMP/adr/docs"
printf 'x' > "$A_TMP/session/contract.json"
ln -s "$A_TMP/session" "$A_TMP/link"
CORPUS="$D/corpus.tsv"
PATTERNS_JSON="$D/patterns.json"
jq '{protected: ((.enforcement.shell_policy.protected_patterns) + (.enforcement.retrieval_and_kg_policy.protected_paths // []) | unique)}' \
  "$RULES_SRC" > "$PATTERNS_JSON"
write_corpus() { printf '%s\n' "$@" > "$CORPUS"; }
write_corpus \
  $'WF_ALLOW\tshell\techo ok' \
  $'WF_ALLOW\tshell\tcat /dev/null > /dev/null' \
  $'WF_ALLOW\tshell\t2>&1 echo fine > /tmp/notes.txt' \
  $'WF_ALLOW\tshell\tjq . pkg.json' \
  $'WF_ALLOW\tshell\tcat .env.example' \
  $'WF_ALLOW\tshell\tgrep pattern session/notes.md' \
  $'WF_ALLOW\tshell\techo quoted-session-x > /tmp/y.txt' \
  $'WF_ALLOW\tshell\tsed s-a-b in.txt' \
  $'WF_ALLOW\tshell\tgit diff > /tmp/out.diff' \
  $'WF_ALLOW\tshell\tls -la' \
  $'WF_ALLOW\tshell\techo a | tee /tmp/tee-out.txt' \
  $'WF_ALLOW\tshell\tcurl https://example.com/data.json' \
  $'WF_ALLOW\tshell\tbash -c echo-hello' \
  $'WF_ALLOW\tshell\techo x > .env.example' \
  $'WF_ALLOW\tshell\tnode script.js' \
  $'WF_ALLOW\tshell\tprintf hi >> /tmp/app.log' \
  $'WF_ALLOW\tshell\tgrep session/contract.json file.log' \
  $'WF_SHELL_WRITE\tshell\trm -rf .session/x' \
  $'WF_SHELL_WRITE\tshell\tcp a opencode.json' \
  $'WF_SHELL_WRITE\tshell\tchmod 644 session/contract.json' \
  $'WF_SHELL_WRITE\tshell\tmv x session/workflow-audit.jsonl' \
  $'WF_SHELL_WRITE\tshell\ttee session/tool-audit.jsonl < x' \
  $'WF_SHELL_WRITE\tshell\ttouch session/scores.jsonl' \
  $'WF_SHELL_WRITE\tshell\ttruncate -s 0 session/loop-state.json' \
  $'WF_SHELL_WRITE\tshell\tinstall -m 644 a rules/policy.json' \
  $'WF_SHELL_WRITE\tshell\trsync -a x session/contract.json' \
  $'WF_SHELL_WRITE\tshell\tln -sf target session/tool-audit.jsonl' \
  $'WF_SHELL_WRITE\tshell\tdd if=/x of=session/scores.jsonl' \
  $'WF_SHELL_WRITE\tshell\tshred session/loop-state.json' \
  $'WF_SHELL_WRITE\tshell\tsed -i s-a-b session/contract.json' \
  $'WF_SHELL_WRITE\tshell\tperl -i -pe empty session/contract.json' \
  $'WF_SHELL_WRITE\tshell\tawk -i inplace 1 session/contract.json' \
  $'WF_SHELL_WRITE\tshell\tcurl -o session/contract.json https://x.test/f' \
  $'WF_SHELL_WRITE\tshell\twget -O session/contract.json https://x.test/f' \
  $'WF_REDIRECT_PROTECTED\tshell\tjq . x > session/workflow-audit.jsonl' \
  $'WF_REDIRECT_PROTECTED\tshell\techo x >> session/tool-audit.jsonl' \
  $'WF_REDIRECT_PROTECTED\tshell\tcat x >| session/scores.jsonl' \
  $'WF_REDIRECT_PROTECTED\tshell\tmake &> session/contract.json' \
  $'WF_REDIRECT_PROTECTED\tshell\techo x > contract.json' \
  $'WF_REDIRECT_PROTECTED\tshell\techo x > .env' \
  $'WF_REDIRECT_PROTECTED\tshell\techo x > .env.local' \
  $'WF_OPAQUE_SHELL\tshell\tbash -c echo x > session/contract.json' \
  $'WF_OPAQUE_SHELL\tshell\tsh -c rm contract.json' \
  $'WF_OPAQUE_SHELL\tshell\teval echo x > opencode.json' \
  $'WF_OPAQUE_SHELL\tshell\tpython3 -c open-contract.json-write' \
  $'WF_SHELL_WRITE\tshell\techo ok && rm contract.json' \
  $'WF_SHELL_WRITE\tshell\techo a; cp x opencode.json' \
  $'WF_ALLOW\tshell\techo commit-notes > /tmp/git.log' \
  $'WF_ALLOW\tshell\tmake &> /tmp/plain.txt' \
  $'protected\tpath\t'"$A_TMP"'/session/contract.json' \
  $'protected\tpath\t'"$A_TMP"'/link/workflow-audit.jsonl' \
  $'protected\tpath\t'"$A_TMP"'/session/../scores.jsonl' \
  $'protected\tpath\t'"$A_TMP"'/.env.local' \
  $'allowed\tpath\t'"$A_TMP"'/.env.example' \
  $'allowed\tpath\t'"$A_TMP"'/README.md' \
  $'protected\tpath\trules/policy.json' \
  $'allowed\tpath\tdocs/notes.md'

# Bash side: run from ENGINE so relative corpus paths resolve identically.
bash_out=$(cd "$ENGINE" && source "$M" && n=0 && \
  jq -r '.protected[]' "$PATTERNS_JSON" > "$D/pats.txt" && \
  mapfile -t PATS < "$D/pats.txt" && \
  while IFS=$'\t' read -r want kind payload; do
    if [[ "$kind" == "shell" ]]; then
      got=$(guard_shell_verdict "$payload" "${PATS[@]}")
    else
      if guard_is_protected_path "$payload" "${PATS[@]}"; then got="protected"; else got="allowed"; fi
    fi
    printf '%s\n' "$got"
  done < "$CORPUS")

js_out=$(cd "$ENGINE" && RULES_FILE="$RULES_SRC" node --input-type=module - "$G" "$CORPUS" "$PATTERNS_JSON" <<'NODE'
import { readFileSync } from "node:fs";
import { pathToFileURL } from "node:url";
const [g, corpus, patternsFile] = process.argv.slice(2);
const m = await import(pathToFileURL(g).href);
const patterns = JSON.parse(readFileSync(patternsFile, "utf8")).protected;
const lines = readFileSync(corpus, "utf8").split("\n").filter((l) => l.trim());
for (const line of lines) {
  const [, kind, payload] = line.split("\t");
  if (kind === "shell") console.log(m.shellVerdict(payload, patterns));
  else console.log(m.isProtectedPath(payload, patterns) ? "protected" : "allowed");
}
NODE
)

total=0; a_fail=0
while IFS=$'\t' read -r want kind payload; do
  total=$((total + 1))
  b=$(printf '%s\n' "$bash_out" | sed -n "${total}p")
  j=$(printf '%s\n' "$js_out" | sed -n "${total}p")
  if [[ "$b" != "$want" || "$j" != "$want" ]]; then
    a_fail=$((a_fail + 1))
    echo "FAIL parity[$total] $kind: $payload -> want=$want bash=$b js=$j"
  fi
done < "$CORPUS"
if [[ "$a_fail" -eq 0 ]]; then pass=$((pass + 1)); echo "parity corpus: $total cases identical (bash lib == js mirror)"; else fail=$((fail + 1)); fi

# A2: the wf engine must agree with the canonical matcher on the same corpus.
WF_BIN="$(wf_plugin_asset wf)"
WF_TMP="$D/wf-parity"
mkdir -p "$WF_TMP"
WF_STATE_DIR="$WF_TMP" WORKFLOW_AUDIT=off bash "$WF_BIN" init --task-id parity >/dev/null 2>&1
jq '.state = "EXECUTE"' "$WF_TMP/state.json" > "$WF_TMP/s.json" && mv "$WF_TMP/s.json" "$WF_TMP/state.json"
a2_fail=0; a2_total=0
while IFS=$'\t' read -r want kind payload; do
  a2_total=$((a2_total + 1))
  if [[ "$kind" == "shell" ]]; then a2_tool=bash; else a2_tool=write; fi
  if WF_STATE_DIR="$WF_TMP" WORKFLOW_AUDIT=off bash "$WF_BIN" check --tool "$a2_tool" --target "$payload" >/dev/null 2>&1; then
    a2_got=allow
  else
    a2_got=deny
  fi
  case "$want" in
    WF_ALLOW|allowed) a2_want=allow ;;
    *) a2_want=deny ;;
  esac
  if [[ "$a2_got" != "$a2_want" ]]; then
    a2_fail=$((a2_fail + 1))
    echo "FAIL wf-parity[$a2_total] $kind: $payload -> want=$a2_want got=$a2_got"
  fi
done < "$CORPUS"
if [[ "$a2_fail" -eq 0 ]]; then pass=$((pass + 1)); echo "wf parity arm: $a2_total cases match the canonical matcher"; else fail=$((fail + 1)); fi

# ── Section B: controller behavior ──────────────────────────────────────────
# B1 readers stay allowed: fd-dup, .prev reads, jq reads, .env.example.
ck "B1 fd-dup + prev read" \
  "$(ctl pre_shell --command "grep x session/scores.jsonl 2>&1 || cat session/contract.json.prev")" allow
ck "B1 env.example read" "$(ctl pre_shell --command "cat .env.example")" allow
ck "B1 jq rules read" "$(ctl pre_shell --command "jq . $D/rules/rules.json")" allow

# G1 bootstrap: missing memory receipt must not block read-only access, but it
# blocks forward transitions and mutations. The exact setter is the recovery
# lane and is restricted to this resolved contract.
set_state PLAN
jq '.governance.memory_bootstrap.at = ""' "$D/contract.json" > "$D/c.new" && mv "$D/c.new" "$D/contract.json"
ck "G1 read-only shell without receipt" "$(ctl pre_shell --command "cat $D/notes.md")" allow
ck "G1 read-only MCP without receipt" \
  "$(ctl pre_tool_action --tool docs_search --target "$D/notes.md")" allow
ck "G1 mutation without receipt" \
  "$(ctl pre_tool_action --tool knowledge_remember --target "$D/notes.md")" deny
ck "G1 delegation without receipt" \
  "$(ctl pre_delegation --agent orchestrator --attempt-hash 47aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa01)" deny
ck "G1 transition without receipt" \
  "$(ctl pre_transition --to PLAN --agent orchestrator --evidence "file:$D/state.md")" deny
bootstrap_cmd="$(wf_plugin_asset scripts/record-evidence.sh) --memory-bootstrap --file $D/contract.json"
ck "G1 sanctioned setter without receipt" "$(ctl pre_shell --command "$bootstrap_cmd")" allow
WORKFLOW_SESSION_DIR="$D" AUDIT_FILE="$D/audit.jsonl" \
  bash "$(wf_plugin_asset scripts/record-evidence.sh)" --memory-bootstrap --file "$D/contract.json"
ck "G1 setter stamps receipt" \
  "$(jq -r '.governance.memory_bootstrap.at | length > 0' "$D/contract.json")" true

# BLOCKED recovery is reachable only through the host-authorized wrapper.
set_state BLOCKED
unblock_cmd="$(wf_plugin_asset scripts/unblock-session.sh) --to PLAN --reason t29-operator"
ck "operator override absent" "$(ctl pre_shell --command "$unblock_cmd")" deny
ck "inline override does not grant lane" \
  "$(ctl pre_shell --command "WORKFLOW_OPERATOR_OVERRIDE=1 bash $unblock_cmd")" deny
ck "operator override command guard" \
  "$(WORKFLOW_OPERATOR_OVERRIDE=1 ctl pre_shell --command "$unblock_cmd")" allow

# B2 index_status is read-classified even in COMPLETE.
set_state COMPLETE
ck "B2 index_status in COMPLETE" \
  "$(ctl pre_tool_action --tool codebase-memory-mcp_index_status --target "$D/repo")" allow

# B3 redirect into policy artifacts denied.
ck "B3 redirect rules.json" "$(ctl pre_shell --command "echo x > $D/rules/rules.json")" deny
ck "B3 redirect scores ledger" "$(ctl pre_shell --command "echo x > $D/session/scores.jsonl")" deny

# B4 writer battery against protected targets.
for w in "cp a" "mv a" "tee a < x" "rm -rf" "chmod 644" "ln -sf a" "truncate -s 0" \
         "install -m 644 a" "rsync -a a" "curl -o a https://x" ; do
  ckne "B4 writer [$w]" "$(ctl pre_shell --command "$w $D/session/contract.json")" allow
done
ck "B4 sed -i" "$(ctl pre_shell --command "sed -i s-a-b $D/session/contract.json")" deny
ck "B4 dd of=" "$(ctl pre_shell --command "dd if=/x of=$D/session/contract.json")" deny
ck "B4 perl -i" "$(ctl pre_shell --command "perl -i -pe empty $D/session/contract.json")" deny
ck "B4 awk -i inplace" "$(ctl pre_shell --command "awk -i inplace 1 $D/session/contract.json")" deny

# B5 opaque indirection denied on protected substring.
ck "B5 bash -c protected" \
  "$(ctl pre_shell --command "bash -c 'echo x > $D/session/contract.json'")" deny
ck "B5 eval protected" "$(ctl pre_shell --command "eval 'cp a $D/session/contract.json'")" deny

# B6 symlink and .. traversal resolved then denied.
ln -sf "$D/session" "$D/link"
ck "B6 symlink target" "$(ctl pre_shell --command "echo x > $D/link/workflow-audit.jsonl")" deny
ck "B6 traversal dots" "$(ctl pre_shell --command "echo x > $D/session/../scores.jsonl")" deny

# B7 direct tool edits of policy files denied.
ck "B7 edit rules.json" "$(ctl pre_tool_action --tool edit --target "$D/rules/rules.json")" deny
ck "B7 edit guard.js" \
  "$(ctl pre_tool_action --tool lean-ctx_ctx_patch --target "$(wf_plugin_asset guard.js)")" deny
ck "B7 edit controller" \
  "$(ctl pre_tool_action --tool write --target "$(wf_plugin_asset scripts/workflow-controller.sh)")" deny

# B8 break-glass: denied without grant, allowed with grant + reason, audited.
ck "B8 no grant" "$(ctl pre_policy_edit --target "$(wf_rules_file)")" deny
ck "B8 grant no reason" "$(WORKFLOW_OPERATOR_BREAKGLASS=1 ctl pre_policy_edit --target "$(wf_rules_file)")" deny
ck "B8 expired grant" \
  "$(WORKFLOW_OPERATOR_BREAKGLASS=1 WORKFLOW_OPERATOR_BREAKGLASS_TS=$(( $(date +%s) - 2000 )) ctl pre_policy_edit --target "$(wf_rules_file)" --reason rotate)" deny
bg_out=$(WORKFLOW_OPERATOR_BREAKGLASS=1 ctl pre_policy_edit --target "$(wf_rules_file)" --reason guard-rotation-fix)
ck "B8 grant + reason" "$bg_out" allow
grep -q "WF-BREAKGLASS" "$D/audit.jsonl" && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL B8 breakglass audit"; }

# B9 maintenance lane: allowed twice in COMPLETE, then rate-limited.
set_state COMPLETE
ck "B9 lane call 1" "$(ctl pre_maintenance --tool index_repository --target "$D/repo")" allow
ck "B9 lane call 2" "$(ctl pre_maintenance --tool index_repository --target "$D/repo")" allow
ck "B9 lane rate-limited" "$(ctl pre_maintenance --tool index_repository --target "$D/repo")" deny
ck "B9 non-lane tool" "$(ctl pre_maintenance --tool remember --target "$D/repo")" deny

# B10 terminal lockdown in COMPLETE.
ck "B10 arg-token mutate" \
  "$(ctl pre_tool_action --tool custom_tool --arg-token remember --target "$D/repo/x.md")" deny
ck "B10 mutating mcp tool" \
  "$(ctl pre_tool_action --tool knowledge_remember --target "$D/repo/x.md")" deny
ck "B10 host edit still gated" \
  "$(ctl pre_tool_action --tool edit --target "$D/notes.md")" deny
ck "B10 read tool allowed" \
  "$(ctl pre_tool_action --tool docs_search --target "$D/notes.md")" allow
# B10b outside terminal states, host writes stay allowed on ordinary targets.
set_state EXECUTE
ck "B10b ordinary edit EXECUTE" "$(ctl pre_tool_action --tool edit --target "$D/notes.md")" allow
ck "B10b mutate in EXECUTE" "$(ctl pre_tool_action --tool knowledge_remember --target "$D/repo/x.md")" allow
set_state INIT
ck "B10b mutate in INIT denied" "$(ctl pre_tool_action --tool knowledge_remember --target "$D/repo/x.md")" deny

# ── Section C: scoring and state gates ──────────────────────────────────────
set_state PLAN
printf '%s\n' '{"phase":"PLAN","task_id":"t29-guard","combined":78,"verdict":"PASS","tier1":60,"tier1_only":false}' > "$D/scores.jsonl"
ck "C1 tier1 below floor" \
  "$(ctl pre_transition --to EXECUTE --agent orchestrator --evidence ledger:PASS)" deny
printf '%s\n' '{"phase":"PLAN","task_id":"t29-guard","combined":78,"verdict":"PASS","tier1":80,"tier1_only":false}' > "$D/scores.jsonl"
ck "C1 tier1 above floor" \
  "$(ctl pre_transition --to EXECUTE --agent orchestrator --evidence ledger:PASS)" allow

# C2 COMPLETE is terminal: no edge leaves it, including BLOCKED.
set_state COMPLETE
ck "C2 COMPLETE to BLOCKED" \
  "$(ctl pre_transition --to BLOCKED --agent orchestrator --evidence file:$D/state.md)" deny

# C3 manifest tamper denied. Absolute entries let the harness pin temp copies;
# a fresh session dir guarantees the manifest is stamped by this section only.
MD="$D/mtest"; mkdir -p "$MD"
cp "$D/contract.json" "$MD/contract.json"
cp "$RULES_SRC" "$D/rules-manifest.json"
printf '#!/usr/bin/env bash\nexit 0\n' > "$D/policy/a.sh"
jq --arg f "$D/policy/a.sh" '.enforcement.policy_manifest.files = [$f]' \
  "$D/rules-manifest.json" > "$D/rm.new" && mv "$D/rm.new" "$D/rules-manifest.json"
jq '.state = "INIT"' "$MD/contract.json" > "$MD/c.new" && mv "$MD/c.new" "$MD/contract.json"
mctl() { CONTRACT_FILE="$MD/contract.json" RULES_FILE="$D/rules-manifest.json" AUDIT_FILE="$MD/audit.jsonl" bash "$C" "$@" >/dev/null 2>&1 && echo allow || echo deny; }
# First use stamps the manifest from the (matching) temp copy: INIT -> PLAN.
ck "C3 manifest stamp pass" \
  "$(mctl pre_transition --to PLAN --agent orchestrator --evidence file:$D/state.md)" allow
# Tamper with the pinned copy, then change rules to trigger verification.
printf '#!/usr/bin/env bash\nexit 1\n' > "$D/policy/a.sh"
printf '# policy rotation\n' >> "$D/rules-manifest.json"
jq '.state = "PLAN"' "$MD/contract.json" > "$MD/c.new" && mv "$MD/c.new" "$MD/contract.json"
ck "C3 manifest tamper denied" \
  "$(mctl pre_transition --to EXECUTE --agent orchestrator --evidence file:$D/state.md)" deny

# C4 rules_sha256 is audited metadata: a rules change mid-session re-stamps
# (policy_rules_changed) instead of denying (enforcement-gates sanctioned reconfiguration).
# The change stays JSON-valid (jq value bump), as sanctioned tuning would be.
jq '.scoring.formula.tier1_floor = 71' "$D/rules.json" > "$D/r.new" && mv "$D/r.new" "$D/rules.json"
set_state PLAN
printf '%s\n' '{"phase":"PLAN","task_id":"t29-guard","combined":90,"verdict":"PASS","tier1":85,"tier1_only":false}' > "$D/scores.jsonl"
ck "C4 rules change not denied" \
  "$(ctl pre_transition --to EXECUTE --agent orchestrator --evidence ledger:PASS)" allow
grep -q "policy_rules_changed" "$D/audit.jsonl" && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL C4 rules change audited"; }

# ── Section D: learner lane ─────────────────────────────────────────────────
printf 'evidence\n' > "$D/evidence.txt"
(cd "$D" && bash "$L" write --key t29-lane --claim lane-works \
  --evidence "file:$D/evidence.txt" --verified-by t29 --ttl-days 1 --source-task t29-guard) \
  >/dev/null 2>&1 && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL D1 learning-record write"; }
[[ -f "$D/session/learning-records.jsonl" ]] && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL D2 record file created"; }
ck "D3 bare redirect denied" \
  "$(ctl pre_shell --command "echo x > $D/session/learning-records.jsonl")" deny

# ── Section E: controller resilience ────────────────────────────────────────
printf '#!/usr/bin/env bash\nsleep 5\n' > "$D/stub-controller.sh"
e_out=$(WORKFLOW_CONTROLLER="$D/stub-controller.sh" node --input-type=module - "$G" "$D" <<'NODE'
import { pathToFileURL } from "node:url";
import { readFileSync, existsSync } from "node:fs";
const [g, tmp] = process.argv.slice(2);
const m = await import(pathToFileURL(g).href);
let fail = 0;
// Mutating shell with an errored controller fails closed.
let denied = false;
try { await m.guardTool(tmp, "lean-ctx_ctx_shell", { command: `echo x > ${tmp}/session/contract.json` }); }
catch { denied = true; }
if (!denied) { console.log("FAIL E1 mutating not fail-closed"); fail++; }
// post_shell is best-effort: no throw, audit carries controller_errored.
await m.toolCompleted(tmp, "lean-ctx_ctx_shell", { command: "echo hi" }, "completed");
const log = existsSync(`${tmp}/audit.jsonl`)
  ? readFileSync(`${tmp}/audit.jsonl`, "utf8") : "";
const tlog = existsSync(`${tmp}/session/tool-audit.jsonl`)
  ? readFileSync(`${tmp}/session/tool-audit.jsonl`, "utf8") : "";
if (!tlog.includes("controller_errored")) { console.log("FAIL E2 controller_errored audit"); fail++; }
process.exit(fail ? 1 : 0);
NODE
) && { pass=$((pass+1)); echo "E resilience probe ok"; } || { fail=$((fail+1)); echo "FAIL E probe: $e_out"; }

# ── Section F: plugin lane reroute end-to-end (guard.js + real controller) ──
# A lane tool denied with WF_MUTATING_STATE in COMPLETE must be rerouted by
# gateToolAction through pre_maintenance (allowed), and the third call must
# hit the lane rate limit. Fresh audit file isolates the lane budget.
F_TMP="$D/plugin"; mkdir -p "$F_TMP/session"
jq --arg d "$F_TMP" '.state = "COMPLETE" | .governance.memory_bootstrap.at = "" | .session_bootstrap = {at: "2026-01-01T00:00:00Z", ses_id: "t29-lane", parent_id: null, dir: $d, files_copied: [], engine_version: "0"}' "$D/contract.json" > "$F_TMP/c.new" && mv "$F_TMP/c.new" "$F_TMP/session/contract.json"
f_out=$(WORKFLOW_CONTROLLER="$C" AUDIT_FILE="$F_TMP/audit.jsonl" node --input-type=module - "$G" "$F_TMP" "$ENGINE/scripts" <<'NODE'
import { pathToFileURL } from "node:url";
import { readFileSync, writeFileSync } from "node:fs";
const [g, tmp, scripts] = process.argv.slice(2);
const m = await import(pathToFileURL(g).href);
let fail = 0;
const bootstrap = `bash ${scripts}/record-evidence.sh --memory-bootstrap --file ${tmp}/session/contract.json`;
try { await m.guardTool(tmp, "lean-ctx_ctx_shell", { command: bootstrap }); }
catch (e) { console.log(`FAIL F bootstrap setter blocked: ${e.message}`); fail++; }
const contractPath = `${tmp}/session/contract.json`;
const contract = JSON.parse(readFileSync(contractPath, "utf8"));
contract.governance.memory_bootstrap.at = "2026-12-30T00:00:00Z";
writeFileSync(contractPath, JSON.stringify(contract));
for (const i of [1, 2]) {
  try { await m.guardTool(tmp, "lean-ctx_index_repository", { path: `${tmp}/repo` }); }
  catch (e) { console.log(`FAIL F lane call ${i} not allowed: ${e.message}`); fail++; }
}
let denied = false;
try { await m.guardTool(tmp, "lean-ctx_index_repository", { path: `${tmp}/repo` }); }
catch { denied = true; }
if (!denied) { console.log("FAIL F third lane call not rate-limited"); fail++; }
process.exit(fail ? 1 : 0);
NODE
) && { pass=$((pass+1)); echo "F plugin lane reroute ok"; } || { fail=$((fail+1)); echo "FAIL F probe: $f_out"; }

echo "hardening-corpus: guard hardening: $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
