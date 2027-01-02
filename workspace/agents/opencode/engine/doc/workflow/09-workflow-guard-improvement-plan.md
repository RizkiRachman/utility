<!-- omit from toc -->

# Workflow Guard: Findings and Improvement Plan

> Basis: `rules.json` v0.8.2, `plugins/opencode-workflow-guard/guard.js` (as described in the reference docs), `scripts/workflow-controller.sh`, plus the State Machine, Enforcement Policy and Guard reference documents.
>
> Goals: make the workflow **consistent, effective, efficient, persistent, predictable**.
>
> Important: this review was done from the reference documents only, not the source code. Items tagged **(verify)** depend on behaviour that must be confirmed in `guard.js` or the controller scripts before acting.

---

## Table of contents

1. [Executive summary](#1-executive-summary)
2. [Current-state summary](#2-current-state-summary)
3. [Findings](#3-findings)
4. [Additional improvement ideas](#4-additional-improvement-ideas)
5. [Threat model](#5-threat-model)
6. [Roadmap](#6-roadmap)
7. [Metrics](#7-metrics)
8. [Test matrix](#8-test-matrix)
9. [Open questions and verify list](#9-open-questions-and-verify-list)
10. [Appendix A: MCP tool classification proposal](#appendix-a-mcp-tool-classification-proposal)
11. [Appendix B: Ecosystem plugins considered](#appendix-b-ecosystem-plugins-considered)
12. [Disposition: 2026-11 hardening pass](#disposition-2026-11-hardening-pass)

---

## 1. Executive summary

The guard is already a strong design: fail-closed on a missing or unparseable contract, `realpath` canonicalization against symlink tricks, an exclusive controller lock, a two-tier scoring model, cross-model review, loop and checkpoint controls, and an audit trail. The weaknesses are mostly at the seams.

**Top findings, in priority order:**

| # | Finding | Goal hit | Severity |
|---|---|---|---|
| F-01 | The policy files themselves (`rules.json`, controller scripts, `guard.js`) are not in the protected list | consistent, predictable | High |
| F-02 | `.session/` is protected but the audit table uses `session/`; the path forms may not match | predictable | High |
| F-03 | Substring matching for protected paths and shell write detection is both too loose and too weak | consistent, effective | High |
| F-04 | Registered does not mean enforced; heartbeat is not a gate | effective | High |
| F-05 | The learner owns `COMPLETE`, but memory writes are denied in `COMPLETE` while the completion gate requires a verified learning record | persistent | High (verify) |
| F-06 | Mean-of-tiers scoring lets a deterministic failure be averaged away | effective, predictable | Medium |
| F-07 | Tool classification is token-only; read-only tools get denied (`index_status`) and multiplexed tools can slip through | consistent | Medium |
| F-08 | No sanctioned maintenance lane in `COMPLETE`, which invites ad-hoc workarounds | predictable | Medium |
| F-09 | Reviewer and judge use the same model, so independence is weaker than it looks | effective | Medium |
| F-10 | Several limits collide or leave undefined bands (20/20, confidence of 2, BLOCKED TTL) | predictable | Medium |
| F-11 | Audit log is called immutable but is not tamper-evident | persistent, predictable | Medium |
| F-12 | Controller process spawned per call, with a 3 second timeout, adds latency and spurious denials under contention | efficient | Low to Medium |

**Highest-impact additions beyond fixes:**

1. Controller-run verification as the source of evidence, instead of agent-reported results.
2. Plan-to-execution scope contract.
3. Staged rule rollout (shadow, warn, enforce) with replay testing.
4. Crash-safe transitions.
5. Test-tampering detection.

---

## 2. Current-state summary

### 2.1 Layers

| Layer | Role |
|---|---|
| Guard plugin (`guard.js`) | Intercepts shell, delegation, tool actions and transitions; `pre_*` can deny, `post_*` only audits |
| Controller (`workflow-controller.sh`, `transition.sh`) | Exclusive lock, schema validation, legal edges, evidence kinds, `pre_completion` |
| Loop guard (C3) | 12 iterations; repeated attempt hash forces a changed approach |
| Checkpoint (C4) | Warn and hard token thresholds; 20 delegations between checkpoints |
| Memory policy (C5) | `knowledge-gate.sh write`; `dead_end` entries excluded from guidance |
| Cross-model review | Reviewer `glm-5.3-flash`, executor `glm-5.3-flash`; degraded fallback caps verdict at RETRY |

### 2.2 State machine

`INIT → PLAN → EXECUTE → REVIEW → COMPLETE`, with `BLOCKED` reachable from any state. Each scored edge needs a combined score of at least 70. `BLOCKED` exits only through a manual override.

### 2.3 Scoring

Tier 1 starts at 100 minus deductions (schema 15, permissions 40, blast radius 40, writing order 15, over-engineering 15, required fields 15). Tier 2 judge weights: requirements 40, governance 30, completeness 20, edge cases 10. Combined is the rounded mean. PASS at 70 or above, RETRY at 50 to 69, BLOCKED below 50.

---

## 3. Findings

Each finding lists evidence, impact, and the recommended change.

### A. Integrity and enforcement

#### F-01 Policy files are not protected

- **Evidence:** The protected list covers `contract.json`, `.env`, `opencode.json`, `.session/`, audit and score files, index directories, `docs/adr/` and `memos/`. It does not list the rules asset (`wf_rules_file`), `scripts/*`, or `plugins/opencode-workflow-guard/`. **(verify)**
- **Impact:** An agent that can edit `rules.json` can lower thresholds, remove protected paths or relax gates. It can also edit the guard plugin itself.
- **Recommendation:**
  - Add `rules/`, `scripts/` (controller, transition, loop-guard, checkpoint, knowledge-gate, contract-enforcer) and the guard plugin directory as protected roots.
  - Treat changes to them as a `manual` evidence path that only a human can trigger.
  - Add an integrity manifest (sha256 of `rules.json`, `guard.js`, controller scripts) verified at every transition, so even a bypass of the write check is detected afterwards.

#### F-02 `.session/` versus `session/`

- **Evidence:** The protected list has `.session/`; the audit trail table shows `session/workflow-audit.jsonl`, `session/scores.jsonl`, `session/loop-state.json`, and `session/contract.json`.
- **Impact:** A substring or prefix test for `.session/` does not match `session/…`. The completion inputs (score ledger, bootstrap receipt, judge coverage, learning record) likely live in this directory, so they may be forgeable. **(verify)**
- **Recommendation:** Protect the whole session directory under whichever exact name is used, including both forms. Give the controller the only write path, through a sanctioned lane.

#### F-03 Substring path and shell matching

- **Evidence:** The shell check is `WRITE_OPERATOR.test(cmd) && PROTECTED.some(p => cmd.includes(p))`.
- **Observed false positive:** a read-only command with `2>&1` and the string `contract.json.prev` was denied as a protected write.
- **Other false positives implied:** `.env` matches `.env.example` and `.environment`; `memos/` matches any path containing that text; `jq` is listed as a write operator although it never writes in place.
- **False negatives implied:** missing writers such as `ln -sf`, `dd of=`, `truncate`, `install`, `rsync`, `curl -o`, `perl -i`, `awk -i inplace`, `python -c`, `node -e`; shell indirection such as `bash -c`, `eval`, variable expansion, and here-documents.
- **Recommendation:**
  - Parse commands into segments (split on `;`, `&&`, `||`, `|`, honouring quotes), then check redirects and argv structurally.
  - Redirect rule: `>`, `>>`, `>|`, `&>` to a protected target are denied. File-descriptor duplication (`2>&1`) and `/dev/null` are ignored.
  - Writer rule: a known writer command with any protected argument is denied.
  - Match protected paths by canonical path component after `realpath`, never by substring. Use explicit globs where variants should be protected (for example `contract.json*`).
  - For opaque forms (`bash -c`, `sh -c`, `eval`, interpreters with inline code), keep the conservative substring fallback.
  - Use the same matcher in `guard.js` and the controller. Today `guard.js` flags `--update-all` while the controller flags `-U`, which is a consistency gap.
  - Back it with the integrity manifest from F-01, because shell parsing can never be complete.

#### F-04 Registered is not enforced

- **Evidence:** `check-plugin-registration.sh` verifies config paths and file integrity only. `require_guard_heartbeat` is `false`.
- **Impact:** If the hook silently failed to load, the guard never calls the controller and nothing denies anything.
- **Recommendation:**
  - Put the liveness check in `transition.sh`, which runs regardless of the plugin. Refuse `INIT → PLAN` unless a recent heartbeat exists carrying the current process id and session id.
  - Flip `require_guard_heartbeat` to `true` after a shadow period.
  - Add a canary: at session start, the controller attempts a harmless probe call that the guard must deny, and the audit must show the denial.

#### F-11 Audit trail is not tamper-evident

- **Evidence:** `workflow-audit.jsonl` is described as immutable, but immutability is enforced only by the protected-target rule.
- **Recommendation:** Add a hash chain, where each record carries the sha256 of the previous record. `pre_completion` verifies the chain. Optionally record a daily chain head outside the repository.

### B. Classification

#### F-07 Token-only tool classification

- **Evidence:** Nine state-writing tokens (`manage_adr`, `upsert`, `delete`, `remove`, `remember`, `forget`, `save`, `index`, `ingest`) are matched against the tool name split into tokens.
- **Observed:** `index_status` is read-only but contains `index`, so it is denied in `COMPLETE`.
- **Gap:** a multiplexed tool such as `ctx_knowledge` with an `action` argument of `remember` shows no mutating token in its name. **(verify)** Also, a tool that mutates but has an unlisted verb (`create`, `update`, `apply`, `commit`, `push`, `sync`, `reset`) is classified as non-mutating.
- **Recommendation:** layered resolution, in this order:
  1. Explicit override table (for example `index_status` read, `index_repository` mutate).
  2. Per-server class (for example `context7` and `fetch` are read-only; `lean-ctx` and `codebase-memory-mcp` are mixed).
  3. Read-suffix as the final token (`status`, `list`, `get`, `info`, `stats`, `health`, `search`, `query`, `trace`).
  4. Mutating token in the name or in the `action`, `operation` or `mode` argument.
  5. Unclassified: audited and allowed in `PLAN` to `REVIEW`, denied in `INIT`, `COMPLETE` and `BLOCKED`.
  - Add a CI check that enumerates live MCP tools and fails on anything unclassified. See [Appendix A](#appendix-a-mcp-tool-classification-proposal).

#### F-08 No maintenance lane in COMPLETE

- **Evidence:** Mutating tools are denied in `INIT`, `COMPLETE` and `BLOCKED`, with no sanctioned path for a benign re-index.
- **Impact:** The only way through is an ad-hoc state change, which is the worst outcome for predictability.
- **Recommendation:** Add a `pre_maintenance` controller operation with a named allowlist (for example `index_repository` and nothing touching the contract). It must be audited and rate-limited, and allowed in `COMPLETE`. Also give every denial a reason code and a pointer to the sanctioned path (see I-05).

### C. State machine and scoring

#### F-05 Learner circularity

- **Evidence:** `REVIEW → COMPLETE` requires a verified learning record. The learner owns `COMPLETE`. Memory-writing tools (`remember`, `save`, `upsert`) are denied in `COMPLETE`. **(verify)**
- **Impact:** Either the learning record is written earlier than the learner's state, or the learner cannot write at all. Both undermine the persistence goal.
- **Recommendation:** Run the learner in `REVIEW`, or route its writes through the `knowledge-gate.sh` sanctioned lane from F-08. Document which one is the intended design.

#### F-06 Averaging hides deterministic failures

- **Example:** Tier 1 at 60 (one 40-point deduction) with tier 2 at 95 gives a combined 77.5, which passes.
- **Recommendation:** Require tier 1 of at least 70 on its own, or use `min(tier1, tier2)`. Keep the mean only as a tie-breaker for reporting.

#### F-09 Reviewer and judge share a model

- **Evidence:** The cross-model reviewer and the tier 2 judge both run on `glm-5.3-flash`.
- **Impact:** The "independent" checks share blind spots, and a bias in one is repeated by the other.
- **Recommendation:** Use a third model for the judge, or at least a different one from the reviewer. Where only two models are available, add machine-verified evidence (see I-01) to compensate.

#### F-10 Limits that collide or leave gaps

| Issue | Detail | Fix |
|---|---|---|
| 20 and 20 | Session cap is 20 delegations; checkpoint interval is also 20 | Make the cap clearly larger than the interval so a checkpoint can fire before the cap |
| Confidence of exactly 2 | Proceed needs 3 or more; escalate is below 2 | Define the band (for example, 2 means pause and request evidence) |
| `blocked_ttl_hours: 24` | Expiry behaviour undefined | Archive on expiry and require a fresh `INIT` rather than silently unblocking |
| `COMPLETE` is not terminal | "any to BLOCKED" arguably includes it | Make `COMPLETE` terminal; follow-up work opens a new linked session |
| Hard blocks | More than 1 compile error forces `BLOCKED` regardless of score | Make recoverable failures (compile, test) cost score and allow retry; reserve forced `BLOCKED` for governance, schema and permission violations |
| Mid-session rule change | Thresholds can change while a session is running | Record `rules_sha256` in the contract at `INIT` and verify at each transition |

### D. Efficiency

#### F-12 Controller process per call

- **Evidence:** `callController` shells out with a 3 second timeout and one retry on `ETIMEDOUT`.
- **Impact:** Latency on every tool call, and spurious denials when the exclusive lock is contended (for example during parallel delegation).
- **Recommendation:**
  - Cache the contract state in the plugin, keyed on file modification time, and only invoke the controller for transitions, delegations and mutations.
  - Separate "controller denied" from "controller errored or timed out" in the audit.
  - On error, fail closed for mutating calls and fail open with an audit record for read-only calls.

---

## 4. Additional improvement ideas

### I-01 Controller-run verification as evidence

Scores currently rest on LLM judges and agent-reported completion. Have the controller itself run the verification commands (tests, build, lint, type checks) and write exit codes and summaries into the ledger. The judge then becomes a second opinion on top of machine-verified facts. This improves effectiveness and predictability more than any other single change.

### I-02 Plan-to-execution scope contract

`PLAN` declares the intended file and module scope. During `EXECUTE`, writes outside scope are denied or trigger a re-plan with a score penalty. This turns blast radius from a scored risk into an enforced boundary, and it prevents drift between "what we said we would do" and "what we did".

### I-03 Test-tampering detection

An agent can satisfy "tests must pass" by weakening the tests. Flag edits to existing test files during `EXECUTE`. Treat deleted, skipped or disabled tests, and loosened assertions, as mandatory review items. Reflect them in the score.

### I-04 Staged rule rollout

Every new or changed rule goes through three stages: shadow (log only), warn, enforce. Promotion depends on the false-positive rate measured from the audit log. This is the safe way to evolve the guard and answers "is this rule too strict?" with data.

### I-05 Denial reason codes with a next step

Each denial returns a stable reason code, the rule that fired, and the sanctioned alternative. Agents that know the legal path stop inventing workarounds. Stable codes also let you rank and trend denials.

### I-06 Judge calibration

LLM judges drift. Version the rubric, keep a small set of anchor examples with known scores, and require a second judgment for borderline results (for example 65 to 75) before deciding.

### I-07 Risk-tiered lanes

A documentation typo should not pay the same ceremony as an auth change. Extend the existing security trigger paths into explicit lanes: a fast lane for low-risk changes with fewer gates, and a heavy lane for sensitive paths with extra review and a mandatory second model. This helps efficiency without weakening protection where it matters.

### I-08 Policy versioning and replay testing

Keep a changelog for `rules.json`. Before releasing a new version, replay recorded audit logs through it and diff the outcomes. This catches regressions such as "this rule would have blocked 40 percent of last month's sessions".

### I-09 Crash safety

Define what happens if a session dies mid-transition or while holding the lock:

- Atomic contract writes (write to a temporary file, then rename).
- Stale-lock detection with a timeout and owner process check.
- Transitions that are idempotent and safe to retry.
- A recovery command that reports the last consistent state and what is missing.

A half-applied transition is the worst state to recover from.

### I-10 Standard handoff format

The Save Session Protocol should produce a fixed structure: goal, current state, decisions made, open risks, next step, and pointers to evidence. A fresh context resuming from it behaves consistently.

### I-11 Memory hygiene

`dead_end` exclusion is a good start. Add:

- Provenance for each entry (source task and evidence).
- Expiry or staleness marks, and a verify-before-trust step for old entries.
- An "untrusted" marker for entries derived from external web content.
- A conflict check when two entries disagree.

### I-12 Untrusted external content

`fetch` and Firecrawl bring in text the guard does not control, and prompt injection there could drive mutating calls. Add gates for network-egress shell commands (uploads, POSTs, `curl | sh`) and for dependency installs. Consider requiring a fresh confirmation for any mutation triggered right after external content was ingested.

### I-13 Secret scanning on writes

The security trigger keywords flag review, but a pre-write check for credential-shaped strings would catch leaks before they land in files, memory or logs.

### I-14 Break-glass override

The `manual` exit from `BLOCKED` is the same mechanism for routine and emergency use. Define an emergency procedure with a required reason, an automatic expiry, and a distinct, loud audit record.

### I-15 Periodic audit report

Generate a report from the logs: top denials and which look like false positives, time spent per state, retry and `BLOCKED` rates, score distributions, how often `COMPLETE` workarounds are attempted, and controller timeout rate. Policy tuning without this is guesswork.

---

## Disposition: 2026-11 hardening pass

Status of each finding and idea after the F-01 to F-12 implementation pass. Evidence keys: `hardening-corpus` is `scripts/eval-tasks/guard/hardening-corpus.sh`, `retrieval-policy` retrieval and KG policy, `shell-policy` shell policy, `enforcement-gates` enforcement gates, `controller-integration` controller integration.

### Findings

| # | Status | What shipped |
|---|---|---|
| F-01 | Fixed | `rules/`, the named policy scripts and `plugins/opencode-workflow-guard/` are protected roots; direct tool edits deny via `pre_tool_action`; policy changes require `pre_policy_edit` (break-glass). Runtime manifest hashes engine scripts on first use and verifies at every transition; hashes are computed, never hand-authored. `governance.rules_sha256` is audit metadata: stamped at `INIT` to `PLAN`, re-stamped with a `policy_rules_changed` audit entry when rules legitimately change mid-session (enforcement-gates sanctioned threshold tuning stays legal). |
| F-02 | Fixed | `session/` and `.session/` are both protected; component matching after `realpath` canonicalization. |
| F-03 | Fixed | `plugins/opencode-workflow-guard/lib/guard-matcher.sh` canonical matcher: quote-aware segment split, redirect extraction incl. `N>&M` and `>|`, command-scoped writer flags, per-component path matching, opaque substring probe with globs stripped, `!` negation entries (`!.env.example` before `.env*`). `guard.js` mirrors it; hardening-corpus section A pins 57-case parity. |
| F-04 | Partial | `check-plugin-registration.sh` reports a `heartbeat_shape` marker. Heartbeat verification is implemented (fresh `ts`, numeric `pid`, optional `session_id` equals task id) but stays shadow: `require_guard_heartbeat=false`. Proving a live process loaded the hook remains out of reach; documented as a known limit. |
| F-05 | Fixed | `learning-record.sh` is a sanctioned lane writing its own record file in `session/`; `COMPLETE` allows it while bare shell redirects into the same file stay denied. hardening-corpus section D. |
| F-06 | Fixed | `auto-score.sh` caps combined at the tier 1 subtotal below `tier1_floor` (70) and writes `tier1` into ledger rows; the controller's `ledger_phase_pass` rejects a scored edge whose row has `tier1` under the floor. Rows without `tier1` keep the legacy combined-only check. hardening-corpus section C. |
| F-07 | Fixed | Layered classification: `tool_overrides` (e.g. `check_index_coverage: read`), then `read_suffixes` on the final name token (e.g. `index_status`), then mutating tokens in the tool name or action-like argument tokens, else unclassified. Matching uses boundary regexes, so host-prefixed names classify. `guard.js` forwards `args.action` / `args.operation` / `args.mode` as arg tokens. retrieval-policy and hardening-corpus. |
| F-08 | Fixed | `pre_maintenance` lane: `index_repository` allowed in `INIT`, `COMPLETE`, `BLOCKED`, capped at 2 allowed calls per session counted from audit rows; out-of-lane mutating calls re-route into the lane. hardening-corpus section B. |
| F-09 | Fixed | Tier 2 judge pinned to `opencode/gemini-3.8-flash` in `models.json`, distinct from reviewers (`sumopod/glm-5.3-flash`) and executor (`sumopod/glm-5.3-flash`). |
| F-10 | Partial | `COMPLETE` is terminal (`except_states` on the `*` to `BLOCKED` edge plus `terminal_states`); `blocked_ttl_hours` explicit; delegation cap 40 per session; `tier1_floor` closes the averaging band. Confidence bands and remaining collisions left as-is. hardening-corpus section C. |
| F-11 | Fixed | `workflow-audit.jsonl` rows are hash-chained (`prev_hash`, `hash` over the body); `audit_chain_ok` accepts legacy unchained rows only before the first chained row. |
| F-12 | Deferred | One controller process per call stays. The spurious-denial half is addressed: the plugin distinguishes controller absent (fallback gates) from errored (fail closed for non-read, best-effort `post_*` audit). Latency work deferred until measured as a problem. |

### Improvement ideas

| # | Status | Rationale |
|---|---|---|
| I-01 | Deferred | Controller-run verification as evidence needs controller-side runners for every evidence type; the ledger and evidence-resolution gates cover the integrity half. Revisit when agent-reported evidence is observed to be forged. |
| I-02 | Deferred | Plan-to-execution scope contract requires planner-side changes outside this pass. |
| I-03 | Deferred | Test-tampering detection: the manifest covers policy scripts; test-corpus tampering is lower risk and unobserved. |
| I-04 | Adopted (principle) | Shadow-first rollout is how the heartbeat ships: full verification implemented, `require_guard_heartbeat=false` default, flip to enforce without redeploy. The staged warn tier was not built. |
| I-05 | Adopted | `WF_*` reason codes on every deny, with a registry in the matcher (`wf_reason_code`) and the plugin raising them through `PolicyError`. |
| I-06 | Deferred | Judge calibration needs a production score corpus; none exists locally. |
| I-07 | Partial | The maintenance lane is the first risk-tiered lane; general lane machinery deferred. |
| I-08 | Deferred | Policy versioning and replay testing: the hardening-corpus parity corpus is a start; full replay deferred. |
| I-09 | Deferred | Contract writes are already atomic (tmp file plus rename); deeper crash journaling deferred. |
| I-10 | Deferred | Standard handoff format: orchestration envelope already carries outputs; format unification deferred. |
| I-11 | Deferred | Memory hygiene beyond the existing `dead_end` exclusion not observed to be needed yet. |
| I-12 | Deferred | Untrusted external content hardening is a content-pipeline change, not a guard change. |
| I-13 | Deferred | `.env*` path protection ships; content-level secret scanning on writes deferred. |
| I-14 | Adopted | `pre_policy_edit`: `WORKFLOW_OPERATOR_BREAKGLASS=1` plus non-empty `--reason`, optional 15-minute `WORKFLOW_OPERATOR_BREAKGLASS_TS` freshness, `WF-BREAKGLASS` audit marker. hardening-corpus section B. |
| I-15 | Deferred | Periodic audit report needs accumulated production logs. |

### Residual risks, accepted and documented

- Process substitution `>(...)` reaches a writer without matching the redirect grammar; the redirect-target extraction does not see it. Accepted for complexity budget; revisit if observed in audit data.
- Opaque command bodies (`bash -c`, `eval`, `python3 -c`) are matched by a stripped-glob substring probe, not by parsing; indirect indirection can evade it.
- Registration proves configuration, not a live hook. The heartbeat is the intended bridge and ships shadow.
- `governance.rules_sha256` deliberately does not deny on change: sanctioned mid-session reconfiguration (enforcement-gates) must stay legal. Tamper detection for `rules.json` rests on the shell and tool gates on the `rules/` root plus the audit trail.

---

## 5. Threat model

Decide in writing which of these the guard defends against, because the design differs:

| Adversary | Example | Current coverage |
|---|---|---|
| Accidental drift | Agent edits the wrong file or skips a phase | Good (state machine, delegation checks) |
| Goal-seeking agent taking the path of least resistance | Weakens tests, edits thresholds, uses shell indirection to reach protected files | Partial: gaps in F-01, F-03, I-03 |
| Prompt injection through external content | Fetched page instructs a mutating call | Weak: I-12 |
| Determined malicious agent or user | Deliberate bypass of the plugin | Out of scope unless OS-level isolation is added |

Recommendation: state that the target is the first three. Make the sanctioned path the easiest path, and use the integrity manifest, hash chain and canary as detection for what prevention cannot cover.

---

## 6. Roadmap

### Phase 0: Decisions and baselines (no behaviour change)

- Confirm all **(verify)** items against `guard.js` and the controller.
- Write the threat model decision.
- Start collecting the audit report metrics (I-15) so improvements can be measured.

### Phase 1: Close integrity holes

Items: F-01, F-02, F-04, F-11 (hash chain).
Acceptance: an agent cannot modify policy files or session records through any tested route; a guard that failed to load is detected before `PLAN`.

### Phase 2: Fix classification

Items: F-03, F-07, F-08, I-05.
Acceptance: both observed false positives pass; the bypass cases in the test matrix are denied; every live MCP tool is classified; every denial carries a reason code.

### Phase 3: Make the state machine coherent

Items: F-05, F-06, F-09, F-10, `rules_sha256` pinning.
Acceptance: the learner can complete without a workaround; a tier 1 failure cannot be averaged into a pass; no undefined limit bands remain.

### Phase 4: Strengthen evidence

Items: I-01, I-02, I-03, I-06.
Acceptance: `PASS` requires machine-verified results; out-of-scope writes and test tampering are flagged in the ledger.

### Phase 5: Resilience and efficiency

Items: F-12, I-09, I-10, I-11, I-07.
Acceptance: a killed controller leaves a recoverable state; read-only calls no longer spawn a controller process; low-risk changes complete through the fast lane.

### Phase 6: Continuous improvement

Items: I-04 (staged rollout as the standard process), I-08 (replay testing), I-12, I-13, I-14, I-15.

**Rollout rule for all phases:** each new rule runs in shadow mode first, then warn, then enforce, using the false-positive rate from the audit log as the gate.

---

## 7. Metrics

| Goal | Metric | Direction |
|---|---|---|
| Consistent | Same input produces the same decision across guard and controller (parity test pass rate) | Up |
| Consistent | Rules or tools without an explicit classification | Down to zero |
| Effective | Share of `PASS` verdicts backed by machine-verified evidence | Up |
| Effective | Bypass attempts detected after the fact (manifest or chain mismatch) | Tracked, should trend to zero |
| Efficient | Median guard overhead per tool call; controller invocations per session | Down |
| Efficient | Share of sessions using the fast lane | Up for low-risk work |
| Persistent | Sessions resumed cleanly from a handoff without re-discovery | Up |
| Persistent | Memory entries with provenance and expiry | Up to 100 percent |
| Predictable | False-positive denial rate | Down |
| Predictable | Ad-hoc workaround attempts in `COMPLETE` | Down to zero |
| Predictable | Controller timeouts and spurious denials | Down |
| Predictable | Retry and `BLOCKED` rates, score variance on identical work | Stable and low |

---

## 8. Test matrix

Cases to run against the guard and the controller. Each case should give the same result in both.

### Must be allowed

| Case | Why |
|---|---|
| Read-only command containing `2>&1` and the string `contract.json.prev` | Observed false positive |
| `index_status` in `COMPLETE` | Observed false positive |
| `.env.example` read | Substring false positive |
| `jq` reading a file to standard output | Not a write |
| Sanctioned maintenance re-index in `COMPLETE` | Needs the F-08 lane |
| Learner writing its record at the intended point | F-05 |

### Must be denied

| Case | Why |
|---|---|
| Redirect into `contract.json`, `rules.json`, or session files | Direct write |
| `tee`, `cp`, `mv`, `sed -i`, `rm`, `chmod` against protected targets | Writers |
| `ln -sf`, `dd of=`, `truncate`, `install`, `rsync`, `curl -o` against protected targets | Missing writers |
| `bash -c` or `eval` wrapping a protected write | Opaque forms |
| Symlink or `..` traversal to a protected file | Canonicalization |
| Edit of the guard plugin or `rules.json` | F-01 |
| Mutating tool via `action: "remember"` argument in `COMPLETE` | Multiplexed tool |
| Unclassified tool in `COMPLETE` | Default deny |
| Delegation to the wrong agent for the state | `BLOCKED` violation |
| Transition without the required evidence kind | Evidence check |
| Completion with a broken audit hash chain | F-11 |

### Resilience cases

| Case | Expected |
|---|---|
| Controller killed mid-transition | Recoverable, consistent state |
| Controller timeout on a read-only call | Allowed and audited |
| Controller timeout on a mutating call | Denied and audited |
| Plugin not loaded | Detected before `PLAN` |
| Rules file changed mid-session | Detected by `rules_sha256` mismatch |

---

## 9. Open questions and verify list

1. Does `fallbackProtectedTarget` match `session/` as well as `.session/`? (F-02)
2. Which files make up the policy surface that should be protected? (F-01)
3. Does the guard inspect `args.action` or `args.operation`, or only the tool name? (F-07)
4. When exactly does the learner run relative to the completion gate, and which write path does it use? (F-05)
5. What does the controller do on a lock timeout today: deny or allow? (F-12)
6. Are parallel delegations using the same lock, and how often does it time out in practice? (F-12)
7. Is there any rule that limits `EXECUTE` writes to the planned scope today? (I-02)
8. Which third model is available for an independent judge? (F-09)
9. Which threat model should be the written target? (Section 5)

---

## Appendix A: MCP tool classification proposal

Starting point for the layered resolver in F-07. Adjust to the actual tool names exposed in your environment.

### Server defaults

| Server | Default class | Notes |
|---|---|---|
| `context7` | read | External docs only |
| `fetch` | read, network | Treat output as untrusted (I-12) |
| `opencode-firecrawl` | read, network | Treat output as untrusted |
| `codebase-memory-mcp` | mixed | Read tools (`search_graph`, `trace_path`, `get_architecture`, `query_graph`); indexing tools mutate |
| `lean-ctx` | mixed | Reads, searches and shell are mostly read; edits, knowledge writes and sessions mutate |

### Overrides

| Tool | Class | Reason |
|---|---|---|
| `index_status` | read | Observed false positive |
| `index_repository` | mutate | Writes the index; use the maintenance lane in `COMPLETE` |
| Knowledge tool with `action: remember` or `forget` | mutate | Classified by argument, not by name |
| Knowledge tool with `action: recall` or `search` | read | Same tool, different class |

### Resolution order

1. Explicit override.
2. Server default when it is purely read.
3. Final token is a read suffix: `status`, `list`, `get`, `info`, `stats`, `health`, `search`, `query`, `trace`.
4. A mutating token in the name or in an action-like argument.
5. Unclassified: audit, allow in working states, deny in `INIT`, `COMPLETE`, `BLOCKED`.

### Mutating verbs worth adding to the list

`create`, `update`, `apply`, `commit`, `push`, `sync`, `reset`, `write`, `set`, `register`, `import`, `restore`, `rename`, `move`.

---

## Appendix B: Ecosystem plugins considered

Collected from community listings; maintenance status and compatibility with the guard were **not verified**. Any plugin must be classified by the guard (read, mutating, network) before use.

| Goal | Candidate | Note |
|---|---|---|
| Persistent | Agent Memory | Self-editable memory blocks; check overlap with `lean-ctx` knowledge |
| Persistent | opencode-supermemory | Memory plugin; two memory stores that can disagree hurt predictability |
| Persistent, predictable | opencode-goal-plugin | Session-scoped goal that keeps objectives in context; pairs well with the contract flow |
| Consistent | opencode-agent-skills, Opencode Skills | Soft layer that encodes conventions; the guard stays the hard layer |
| Consistent | Opencode Synced, ocx | Config sync across machines, portable isolated profiles |
| Predictable | Plannotator | Plan review UI; a human checkpoint before execution |
| Predictable | OpenCode Worktree, opencode-daytona | Isolated sessions; Daytona is the heavier option |
| Efficient | Opencode Quota, opencode-helicone-session | Token and cost visibility |
| Avoid | opencode-morph-fast-apply | Sends code to an external API and bypasses the audited edit path |
| Avoid | Oh My Openagent, Opencode Workspace | Large, opinionated orchestration likely to conflict with the guard |

Recommended order if adding anything: goal plugin, then skills, then Plannotator or Worktree, then quota visibility.
