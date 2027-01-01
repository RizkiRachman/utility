<!-- omit from toc -->

# Workflow State Engine: End-to-End Agent Guide

> One session, one envelope, one state machine: everything an agent must do from the first tool call to COMPLETE.

<p>
  <img alt="rules: 0.8.2" src="https://img.shields.io/badge/rules-0.8.2-2d3142">
  <img alt="agents-17" src="https://img.shields.io/badge/agents-17-8B5CF6">
  <img alt="skills-47" src="https://img.shields.io/badge/skills-47-8B5CF6">
  <img alt="states: 9" src="https://img.shields.io/badge/states-9-0EA5E9">
</p>

This guide is the single-page operating manual for every task run through the workflow state engine. It walks one task from session bootstrap to COMPLETE, naming the exact script, state, gate, and evidence for each step. The engine is contract-driven: a shared JSON envelope (`contract.json`) holds state, decisions, scores, and evidence, and a controller plus a tool guard enforce every rule on that envelope. Nothing advances by assertion. A phase advances only when the rules file admits the edge, the scoring ledger holds a passing row, and the mutation goes through the sanctioned script.

Read this when you are starting a task, returning to a paused session, or trying to understand why the guard denied a tool call. For per-area depth, follow the links in [Related Documentation](#23-related-documentation).

## Table of Contents

1. [Quick Start](#1-quick-start)
2. [At a Glance](#2-at-a-glance)
3. [Architecture](#3-architecture)
4. [States and Transitions](#4-states-and-transitions)
5. [The Contract Envelope](#5-the-contract-envelope)
6. [Step 0: Bootstrap and Memory Receipt](#6-step-0-bootstrap-and-memory-receipt)
7. [Step 1: Plan (INIT to PLAN)](#7-step-1-plan-init-to-plan)
8. [Step 2: Score the Plan (PLAN to EXECUTE)](#8-step-2-score-the-plan-plan-to-execute)
9. [Step 3: Execute (EXECUTE)](#9-step-3-execute-execute)
10. [Step 4: Score and Review (EXECUTE to REVIEW)](#10-step-4-score-and-review-execute-to-review)
11. [Step 5: Complete (REVIEW to COMPLETE)](#11-step-5-complete-review-to-complete)
12. [Scoring Pipeline in Detail](#12-scoring-pipeline-in-detail)
13. [Phase-Exit Validation](#13-phase-exit-validation)
14. [The Workflow Guard](#14-the-workflow-guard)
15. [Denials and Recovery](#15-denials-and-recovery)
16. [BLOCKED, Escalation, and Continuation](#16-blocked-escalation-and-continuation)
17. [Agents, Models, and Task Classes](#17-agents-models-and-task-classes)
18. [Parallel Work](#18-parallel-work)
19. [Configuration Reference](#19-configuration-reference)
20. [Example: One Small Fix End to End](#20-example-one-small-fix-end-to-end)
21. [Troubleshooting and FAQ](#21-troubleshooting-and-faq)
22. [Project Structure](#22-project-structure)
23. [Related Documentation](#23-related-documentation)

## 1. Quick Start

The shortest path for a task in a fresh OpenCode session:

```bash
# 1. Identity (tool call, not shell): returns sessionID, parentID, agent, directory.
#    Use the workflow plugin tool get_session_id as the FIRST tool call.

# 2. One-call bootstrap: identity check -> sandbox + envelope -> receipts
bash scripts/bootstrap-session.sh --json --memory-bootstrap

# 3. Recall prior knowledge, then record the memory receipt (idempotent)
#    ctx_knowledge recall key="orchestration-contract:<task_id>" mode="exact"
#    ctx_knowledge recall --query "lessons" --mode semantic
#    bootstrap-session.sh --memory-bootstrap already stamped the receipt.

# 4. Do the work of the current phase (see sections 7 to 11), then score it
bash scripts/auto-score.sh --file "$CONTRACT" --rules plugins/opencode-workflow-guard/rules/rules.json --phase PLAN

# 5. Leave the phase through the only sanctioned mutation
bash scripts/phase-exit.sh --phase PLAN
bash scripts/transition.sh --to EXECUTE --agent orchestrator --evidence ledger:PASS
```

`$CONTRACT` is the `contract` field printed by `bootstrap-session.sh --json` (the resolved per-session envelope). All commands below run from the engine root (`engine/` in a source checkout, `/opt/engine` in a deployed container).

> **One rule rules them all:** never edit `contract.json`, `scores.jsonl`, the audit logs, or `rules/` directly. Every write goes through a sanctioned script. Section 14 explains the guard that enforces this and section 15 explains what to do when it denies you.

## 2. At a Glance

| Concept | Description | Source |
|---|---|---|
| Session identity | `OPENCODE_SESSION_ID` from `get_session_id`, sanitized to `^[A-Za-z0-9_-]+$` | workflow plugin |
| Sandbox | Private per-session scratch folder, reported as `sandbox_dir` | `scripts/session-isolation-guard.sh` |
| Envelope | `contract.json` in the session envelope dir, the single source of truth | `plugins/opencode-workflow-guard/contract/contract.template.json` |
| State machine | 9 states, forward edges plus BLOCKED, retry, and one audited continuation | `plugins/opencode-workflow-guard/rules/rules.json` |
| Scoring | Tier 1 rule checks, Tier 2 judge, combined verdict appended to the ledger | `scripts/auto-score.sh` |
| Ledger | `scores.jsonl` beside the contract, one JSON row per scoring run | session envelope dir |
| Phase exit | One-pass validator of everything a phase must prove before leaving it | `scripts/phase-exit.sh` |
| State mutation | Only `scripts/transition.sh`, validated through the controller | `scripts/workflow-controller.sh` |
| Enforcement | Five controller preflights plus the workflow guard hook | guard plugin |
| Agents | 17 agent instruction files under `agents/` | `agents/` |
| Skills | 47 skill directories under `skills/` | `skills/` |

## 3. Architecture

```mermaid
flowchart TB
    subgraph Host["Host (OpenCode)"]
        U["User"] --> A["Agent (orchestrator lane)"]
        A --> T["task / subagent dispatch"]
    end

    subgraph Engine["Workflow state engine (scripts/)"]
        B["bootstrap-session.sh"] --> IG["session-isolation-guard.sh"]
        B --> RE["record-evidence.sh"]
        TR["transition.sh"] --> WC["workflow-controller.sh"]
        WC --> SG["state-guard.sh"]
        AS["auto-score.sh"] --> LED[("scores.jsonl")]
        PE["phase-exit.sh"] --> LED
        WC --> AUD[("workflow-audit.jsonl")]
    end

    subgraph Guard["Workflow guard hook"]
        G["guard.js"] --> WC
    end

    A -->|"every tool call"| G
    A -->|"sanctioned scripts"| B
    A -->|"sanctioned scripts"| TR
    A -->|"sanctioned scripts"| AS
    A -->|"sanctioned scripts"| PE
    RE --> C[("contract.json")]
    TR --> C
    WC --> C
```

The controller is the single decision point. The guard hook forwards agent tool calls (`edit`, `write`, `patch`, shell, delegation) to it; the sanctioned scripts call it too (`pre_transition`, `pre_completion`). Both paths read the same envelope, the same `plugins/opencode-workflow-guard/rules/rules.json`, and write the same hash-chained audit log.

## 4. States and Transitions

### 4.1 States

| State | Meaning | Primary owner |
|---|---|---|
| `INIT` | Envelope scaffolded, nothing planned yet | product-manager |
| `PLAN` | Requirements and implementation plan being produced | system-analyst |
| `PLAN` | Legacy checkpoint after plan scoring (deprecated edge) | orchestrator |
| `EXECUTE` | Implementation in progress; the only state where file writes are allowed | developer |
| `EXECUTE` | Legacy checkpoint after implementation scoring (deprecated edge) | orchestrator |
| `REVIEW` | Independent quality and security review | quality-analyst |
| `REVIEW` | Legacy checkpoint after review scoring (deprecated edge) | orchestrator |
| `COMPLETE` | Terminal state; all gates passed, knowledge persisted | learner |
| `BLOCKED` | Escalated to the user; no forward movement until override | scrum-master |

`agent_states` in `plugins/opencode-workflow-guard/rules/rules.json` maps each agent to the states it may act in. A delegation to an agent not permitted in the current state is denied by the controller (`WF_AGENT_NOT_PERMITTED`).

### 4.2 Transitions

The canonical flow is three scored edges plus the bootstrap edge. Scoring is a gate predicate on the edge, not a separate checkpoint state; a RETRY verdict leaves the envelope in the scored phase and re-scores it.

| Edge | Score gate | Evidence kind | Additional requirement |
|---|---|---|---|
| `INIT -> PLAN` | none | `file`, `phase`, `ledger`, `manual` | memory bootstrap receipt present |
| `PLAN -> EXECUTE` | at least threshold | `ledger` | latest PLAN ledger row is PASS |
| `EXECUTE -> REVIEW` | at least threshold | `ledger` | latest EXECUTE ledger row is PASS |
| `REVIEW -> COMPLETE` | at least threshold | `ledger` | REVIEW row judge-backed, completion evidence intact |
| any state except `COMPLETE` -> `BLOCKED` | score below escalation threshold or retries exhausted | default | user intervention required |
| `BLOCKED -> INIT` / `PLAN` / `EXECUTE` / `REVIEW` | none | `manual` | `governance.user_override=true`, host wrapper only |
| `COMPLETE -> INIT` | none | `manual` | audited continuation through `scripts/continue-session.sh` |

The effective numeric thresholds resolve per service type at validation time (contract-declared service rule, then `scoring.thresholds` in `plugins/opencode-workflow-guard/rules/rules.json`, then the 70/50 fallbacks). Each scored edge carries its own `require_score`, resolved by `phase_score_threshold` in `scripts/workflow-controller.sh`.

### 4.3 Evidence IDs

`transition.sh --evidence` takes an evidence ID. The controller resolves it (`resolve_evidence` in `scripts/workflow-controller.sh`):

| Evidence ID | Meaning |
|---|---|
| `ledger:PASS` | latest `scores.jsonl` row for this task and the current phase is a PASS at or above the phase threshold and above `tier1_floor` |
| `phase:<NAME>` | a ledger row exists for this task and phase `NAME` |
| `file:<PATH>` | `<PATH>` exists on disk (relative to the caller's working directory or absolute) |
| `manual:<token>` | non-empty token, accepted only on BLOCKED edges and the `COMPLETE -> INIT` continuation |

A scored edge rejects any evidence kind other than `ledger` (`WF_EVIDENCE_INVALID`). `transition.sh` takes `--to STATE --agent NAME --evidence ID`, optional `--expect-revision N` (compare-and-swap against `contract.revision`), optional `--idempotency-key KEY`, and `--recover` to rebuild a torn envelope first.

## 5. The Contract Envelope

`contract.json` is the shared envelope created from `plugins/opencode-workflow-guard/contract/contract.template.json` and validated against `plugins/opencode-workflow-guard/contract/contract.schema.json`. It holds:

| Field | Content |
|---|---|
| `state` | current state machine state |
| `session` | `task_id`, `task_class`, `session_id`, `parent_id`, `children[]` |
| `requirements` | goal, constraints, acceptance criteria (Given-When-Then) |
| `scope` | `included`, `excluded`, `parallel_eligible`, `max_parallel_agents` |
| `governance` | `mode`, `memory_bootstrap`, `judge_coverage`, `exit_requires`, `current_guidance`, `permissions`, `permissions_violated`, `user_override`, `blast_radius_acknowledged`, `active_agent`, `delegations_used` |
| `decisions` | decision records and rationale |
| `outputs` | phase outputs: `plan`, `code_changes`, `test_results`, `agent_reports`, `review_verdict`, `score_summary` |
| `score` | rules subtotal, judge score, combined, verdict |
| `retry` | `attempt`, `issues[]`, `escalation_trace[]`, `blocked_at` |
| `validation` | validation gate results and `block_on` limits |
| `metrics` | `cost_tokens`, `elapsed_ms`, `agents_used`, `phases_completed`, `phase_durations` |
| `lessons_learned` | learner output for the completed task |
| `revision` | monotonic compare-and-swap counter |
| `audit_log` | pointer to the hash-chained audit trail |
| `lessons_learned`, `loop_guard`, `pointer`, `wal` | continuity, loop state, and audit pointers |

Writes to the envelope go through exactly one of three lanes:

| Lane | What it may change |
|---|---|
| `scripts/transition.sh` | `state` (plus revision and audit event) |
| `scripts/persist-contract.sh --file PATH --validate` | structural fields: session, scope, decisions, outputs, score, metrics, lessons |
| `scripts/record-evidence.sh` | completion evidence: memory-bootstrap receipt, judge-backed coverage |

A hand-rolled `jq` plus `mv` pipeline into a session envelope is a policy denial. It bypasses the shared lock, can tear the file, and leaves no audit record.

## 6. Step 0: Bootstrap and Memory Receipt

The bootstrap is one call. `scripts/bootstrap-session.sh` runs the only order G0 accepts (identity, isolation guard, contract parse, memory receipt) and is idempotent.

```bash
# shell: one call, prints a JSON summary including "contract" and "sandbox_dir"
bash scripts/bootstrap-session.sh --json --memory-bootstrap
```

What it does, in order:

1. **Identity** - reads `OPENCODE_SESSION_ID`, validates the characters and length, fails closed with `WF_SESSION_IDENTITY_MISSING` when missing. Never invent or borrow an id; call `get_session_id` first.
2. **Isolation guard** - runs `scripts/session-isolation-guard.sh --json`, which verifies or creates the sandbox folder and the per-session envelope (verify-then-copy from templates, never overwriting), registers child sessions under the parent, and stamps the `session_bootstrap` receipt. A child session gets its own nested folder and a parent contract with the child in `session.children`.
3. **Contract check** - the resolved contract must parse as JSON (`WF_CONTRACT_MISSING` / `WF_CONTRACT_UNPARSED` otherwise).
4. **Memory bootstrap** - with `--memory-bootstrap`, stamps `governance.memory_bootstrap` through `scripts/record-evidence.sh --memory-bootstrap` once. Perform recall first, then stamp:

```text
ctx_knowledge recall key="orchestration-contract:<task_id>" mode="exact"
ctx_knowledge recall --query "lessons" --mode semantic
```

Record the receipt in the envelope before the first delegation:

```json
"memory_bootstrap": { "at": "<ISO-8601>", "contract_recalled": true, "lessons_found": 0 }
```

If recall found lessons, copy the relevant ones into `governance.current_guidance` (dedupe against `lessons_learned[]`). The controller denies every forward transition until the receipt exists.

Verify the session at any point:

```text
workflow_session_status
```

It returns the private `sandbox_dir`, the current state, the revision, and the ledger row count.

Exit codes of `bootstrap-session.sh`: `0` bootstrapped or already bootstrapped, `1` operational failure, `2` policy refusal (missing identity, foreign envelope, unreadable template).

## 7. Step 1: Plan (INIT to PLAN)

**Reads** from the envelope: `requirements.*`, `governance.*`, `retry.issues[]`.

**Delegates to**: the product-manager lane (intent, scope, non-goals, acceptance criteria) then the system-analyst lane (impact analysis, dependency map, edge cases, implementation plan). For a task touching more than three files or crossing services, the software-architect reviews the plan on the independent reviewer model.

**Before delegating** the orchestrator runs the checkpoint guard:

```bash
bash scripts/checkpoint.sh --contract "$CONTRACT"   # 0 ok, 1 warn, 2 critical: hand off to a fresh session
bash scripts/loop-guard.sh                            # 0 ok, 2 change approach, 3 state=BLOCKED
```

**Activity**

- Refine the request into Given-When-Then acceptance criteria. Mark the task class (`session.task_class`): `trivial`, `standard`, `cross-service`, `security-critical`, or `prototype`.
- Trace impact: `ctx_impact` upstream on each symbol to change; record the blast radius in `governance.blast_radius_acknowledged` (a HIGH or CRITICAL radius must be acknowledged by the user before progress).
- Record `scope.included`, `scope.excluded`, and `scope.parallel_eligible` in the envelope.
- Produce the plan: files, tasks in dependency order, risks, rollback, edge cases.
- **SDD gate** when the task touches more than three files, crosses services, or is estimated at more than 30 minutes: the system-analyst writes a Given-When-Then spec, it is cross-examined, then checked:

```bash
bash scripts/sdd-gate.sh --file "$CONTRACT" || echo "spec gate failed: stop"
```

**Writes back** (through `scripts/persist-contract.sh --file "$CONTRACT" --validate`): `requirements.*`, `scope.*`, `outputs.plan`, `decisions.*`.

**Exit the phase**:

```bash
bash scripts/transition.sh --to PLAN --agent orchestrator --evidence "file:<path-to-plan-or-requirements-doc>"
```

On a fresh session the state is `INIT`; the FIRST transition is `INIT -> PLAN`. From `PLAN`, score before leaving (section 8).

## 8. Step 2: Score the Plan (PLAN to EXECUTE)

**Who**: the orchestrator lane runs the scoring pipeline; the judge runs as a separate subagent on the reviewer model (never on the executor model).

**Activity**

1. Tier 1 rule checks (no LLM): schema valid, no permission violation, blast radius acknowledged, writing order, over-engineering, required fields present.
2. Tier 2 judge on the reviewer model, returning `{ "score": N, "rationale": "...", "missing_items": [] }`. Run the judge as a subtask with a complete prompt and record its JSON to a file.
3. Score and append the ledger row:

```bash
bash scripts/auto-score.sh --file "$CONTRACT" --rules plugins/opencode-workflow-guard/rules/rules.json \
  --phase PLAN --judge-file /path/to/judge.json
```

Exit codes: `0` PASS, `1` RETRY, `2` BLOCKED. Omit `--judge-file` and the row is marked `tier1_only`; a tier-1-only row cannot satisfy a judge-backed gate. `--tier 2` exports the judge prompt; `--persist-score` requires `--phase`. `--judge-file -` reads the judge artifact from stdin and `--judge-file 'inline:{...}'` accepts it inline, so scoring never requires a host file write.

4. Record judge coverage and the decision:

```bash
bash scripts/judge-coverage.sh "$(dirname "$CONTRACT")/scores.jsonl"
```

Write the result to `governance.judge_coverage` and the score to `score.*` through `scripts/persist-contract.sh`.

**Verdict and next step**

| Combined score | Verdict | Action |
|---|---|---|
| at or above pass threshold | PASS | phase-exit check, then transition |
| between retry minimum and pass | RETRY | re-delegate to the system-analyst with `retry.issues[]`, increment `retry.attempt`, re-score |
| below retry minimum, or retries exhausted | BLOCKED | go to section 16 |

**Exit the phase**:

```bash
bash scripts/phase-exit.sh --phase PLAN
bash scripts/transition.sh --to EXECUTE --agent orchestrator --evidence ledger:PASS
```

If `phase-exit.sh` fails, parse its JSON (`missing[]`, `fix_command`), fix the evidence, re-run. On a RETRY verdict the targeted-fix dispatch scopes the next attempt:

```bash
bash scripts/phase-exit.sh --phase PLAN --targeted-fix
```

## 9. Step 3: Execute (EXECUTE)

`EXECUTE` is the only state where host file writes and classified mutations are allowed. Before entering it the plan score must be PASS and the transition recorded.

**Delegates to**: the developer lane for implementation; the devops-engineer lane for CI, container, migration, and observability work; the fixer lane for a bounded fix scoped by the review payload.

**Before every edit**

```text
ctx_impact({ target: "symbolName", direction: "upstream", path: PROJECT_ROOT })
```

HIGH or CRITICAL blast radius requires user acknowledgement before the edit. Load project standards first (`/skill context-standards`) when the target project defines `context/` files.

**While implementing**

- Follow the written plan task by task. Writing order: port, service, mapper, adapter, constants, events, tests.
- Write tests alongside the code (red, green, refactor). Every acceptance criterion maps to at least one test.
- Keep the change inside `scope.included`. Anything else goes to a decision note.
- For UI work, run the design pipeline (exemplar, generator, taste, gate) and the impeccable check before marking the work done.

**Verify locally**

```bash
bash scripts/loop-validate.sh            # JSON validity, bash syntax, cross-references
bash scripts/loop-validate.sh --full     # plus doc-style and conventions
bash scripts/loop-validate.sh --tests 'mvn -q test'   # plus the project test command
```

`loop-validate.sh` mirrors the CI gate so failures are caught before REVIEW.

**Writes back**: `outputs.code_changes[]`, `outputs.test_results`, `metrics` diffs.

**Exit the phase** (after the score in section 10, or score first then exit):

```bash
bash scripts/phase-exit.sh --phase EXECUTE
```

## 10. Step 4: Score and Review (EXECUTE to REVIEW)

### 10.1 Score the implementation

Same pipeline as section 8 with `--phase EXECUTE` and a judge on the reviewer model. Then leave the phase:

```bash
bash scripts/auto-score.sh --file "$CONTRACT" --rules plugins/opencode-workflow-guard/rules/rules.json \
  --phase EXECUTE --judge-file /path/to/judge.json
bash scripts/phase-exit.sh --phase EXECUTE
bash scripts/transition.sh --to REVIEW --agent orchestrator --evidence ledger:PASS
```

On RETRY, `scripts/phase-exit.sh --phase EXECUTE --targeted-fix` prints a scoped fixer dispatch (the judge's `missing_items[]` plus the missing evidence items) so the next attempt fixes the named gaps instead of redoing the phase.

### 10.2 Independent review

**Delegates to**: the quality-analyst lane (correctness, readability, architecture, security, performance) and the security-engineer lane (threat model, secrets, trust boundaries, auth). Both run on the reviewer model, never on the executor model. Security-sensitive changes (auth, secrets, credentials, config, crypto) always require the security-engineer.

- Conflicting verdicts (PASS versus BLOCK) move the session to `BLOCKED` and are arbitrated by the council lane.
- The quality review checks every abstraction is justified, no single-implementation interfaces, no unused dependency, no over-engineering; `SIMPLICITY_001` and the over-engineering deduction apply in Tier 1.
- UI diffs get the impeccable design-lens inside the readability axis.

**Writes back**: `outputs.agent_reports[]`, `outputs.review_verdict` (`PASS`, `BLOCK`, or `FLAG`).

## 11. Step 5: Complete (REVIEW to COMPLETE)

### 11.1 Score the review

```bash
bash scripts/auto-score.sh --file "$CONTRACT" --rules plugins/opencode-workflow-guard/rules/rules.json \
  --phase REVIEW --judge-file /path/to/judge.json
bash scripts/judge-coverage.sh "$(dirname "$CONTRACT")/scores.jsonl"
```

The REVIEW row must be judge-backed (`tier1_only=false`) at or above the threshold. Record the coverage in `governance.judge_coverage`.

### 11.2 Write the learning record

A verified, unexpired learning record is part of the completion evidence:

```bash
bash scripts/learning-record.sh write \
  --key "pattern-name" \
  --claim "One sentence lesson" \
  --evidence "file:<path> or test:<path>" \
  --verified-by quality-analyst \
  --ttl-days 90 \
  --source-task "$TASK_ID"
```

Evidence kinds are `file:`, `test:`, `pr:`, `commit:`, `review:`. File and test references must resolve; unknown kinds are rejected. A stable key updates the existing record. `scripts/learning-record.sh active` lists unexpired verified records; `audit` reports counts.

### 11.3 Phase exit and completion gate

```bash
bash scripts/phase-exit.sh --phase REVIEW
bash scripts/transition.sh --to COMPLETE --agent orchestrator --evidence ledger:PASS
```

`scripts/phase-exit.sh --phase REVIEW` requires `ledger:PASS` and `judge_backed`. The transition to COMPLETE calls the controller `pre_completion` gate, which refuses unless all of these are present for this task:

| Completion evidence | How to satisfy it |
|---|---|
| `scores.jsonl` exists with `task_id` | set from the session envelope |
| PASS ledger row for PLAN, EXECUTE, and REVIEW | `scripts/auto-score.sh --phase <NAME>` |
| REVIEW row judge-backed | pass `--judge-file` to `auto-score.sh` |
| `governance.memory_bootstrap.at` set | `scripts/record-evidence.sh --memory-bootstrap --file "$CONTRACT"` |
| `governance.judge_coverage.judge_backed` at least 1 | `scripts/record-evidence.sh --judge-backed N --file "$CONTRACT"` |
| verified, unexpired learning record | `scripts/learning-record.sh write ...` |
| audit hash chain intact | do not edit audit files; the chain is verified |

The controller denial lists every missing item at once (`incomplete evidence: ...`), so one read tells you what to fix.

### 11.4 Ship and learn

- **Knowledge check**: `bash scripts/verify-knowledge.sh --all` must exit 0 before COMPLETE.
- **Humanizer gate**: run the humanizer skill over every user-facing text shipped this session (README, docs, PR description, changelog). Em dashes, rule-of-three, and promotional tone are not done.
- **Learner dispatch**: the learner lane extracts `lessons_learned[]` and `knowledge_updates[]`. Persist them with the knowledge gate:

```bash
bash scripts/knowledge-gate.sh write --category lessons --key "<name>" \
  --source-task "$TASK_ID" --tag verified --rationale "<why>"
# exit 0: proceed with ctx_knowledge remember; 2: update existing; 3: compact first
```

- **Snapshot**: `bash scripts/snapshot-contract.sh --summary "State: COMPLETE - <description>"`.
- **Deploy safety**: migrations backward-compatible, env vars documented, rollback ready.

`COMPLETE` is terminal. Follow-up work opens a new session, or an explicit user-authorized continuation:

```bash
bash scripts/continue-session.sh --agent orchestrator --reason "follow-up phase"
```

The continuation is audited and requires a verified learning record, an intact audit chain, `governance.user_override=true`, and a compare-and-swap revision.

## 12. Scoring Pipeline in Detail

### 12.1 Tier 1 rule deductions

Start at 100, subtract per failed rule, floor at 0:

| Rule | Deduction |
|---|---|
| `schema_valid` | 15 |
| `permissions_violated` | 40 |
| `blast_radius_high` | 40 |
| `writing_order_wrong` | 15 |
| `over_engineering` | 15 |
| `required_fields_missing` | 15 |

### 12.2 Tier 2 judge weights

| Dimension | Weight |
|---|---|
| requirements fulfillment | 0 to 40 |
| governance compliance | 0 to 30 |
| completeness | 0 to 20 |
| edge cases | 0 to 10 |

### 12.3 Combined verdict

`combined = round((tier1_subtotal + tier2_judge.score) / 2)`.

Two caps apply:

- **F-06 tier-1 floor**: when `tier1_subtotal` is below `scoring.formula.tier1_floor` (70), the combined score is capped at `tier1_subtotal` and the verdict is capped at RETRY. A weak rule layer cannot be averaged into a PASS.
- **Judge waiver**: `scoring.judge_waiver.tier1_only` is off by default. When a run has no independent judge, the row is `tier1_only=true`; a waived PASS requires `governance.judge_waiver.tier1_only.human_override=true` and is capped at `max_combined_score`.

| Combined | Verdict |
|---|---|
| at or above pass threshold (70 default) | PASS |
| retry minimum to pass (50 to 69 default) | RETRY |
| below retry minimum | BLOCKED |

Retries are bounded: `retry_max_attempts` (3) per phase and `retry_total_attempt_cap` (6) overall. `scoring.thresholds` carries `pass`, `retry_min`, `retry_max_attempts`, and `escalation`.

### 12.4 The scores ledger

`scripts/auto-score.sh --phase <NAME>` appends one JSON object per run to `scores.jsonl` beside the contract:

```json
{"timestamp":"2026-01-01T00:00:00Z","phase":"PLAN","combined":82,"tier1":90,"verdict":"PASS","tier1_only":false,"task_id":"task-1","agent":"orchestrator","model":"...","commit":"abc1234"}
```

The controller reads the **last** row for the current `task_id` and `phase`. A scored transition is `ledger:PASS` and resolves only when that last row is PASS, at or above the phase threshold, and above `tier1_floor`; REVIEW also requires `tier1_only=false`. Rows from another task never satisfy the current task. Malformed rows are skipped, never trusted.

Every scoring phase must leave a ledger row. `scripts/judge-coverage.sh <ledger>` reports the share of judge-backed phases; a coverage of zero means no phase has independent judge evidence.

### 12.5 Hard validation blocks

Regardless of score, these force `BLOCKED`: more than three test failures, more than one compile error, a score drop greater than 30, an unacknowledged HIGH blast radius, a schema failure, or `governance.permissions_violated=true`.

### 12.6 Typed failure loop

On a RETRY verdict, do not repeat the same attempt. Select a strategy mechanically:

```bash
bash scripts/failure-loop.sh --type test --attempt 1 --max 3 \
  --hash <attempt-hash> --last-hash <previous-hash>
```

Classes: `compile`, `convention`, `malformed`, `model-drift`, `security`, `test`, `review`, `gate`, `timeout/flaky`. Exit `0` RETRY_WITH_GUIDANCE, `2` CHANGE_APPROACH, `3` ESCALATE, `4` BLOCKED. Never re-run an identical attempt hash.

## 13. Phase-Exit Validation

`scripts/phase-exit.sh` answers one question in one pass: is everything this phase must prove actually present? It reports every missing item at once instead of failing one gate at a time.

```bash
bash scripts/phase-exit.sh --phase PLAN|EXECUTE|REVIEW [--contract PATH] [--targeted-fix]
```

**Requirements resolution order**: `governance.exit_requires.<PHASE>` in the contract, then `enforcement.exit_requires.<PHASE>` in `plugins/opencode-workflow-guard/rules/rules.json`, then the built-in defaults:

| Phase | Default requirements |
|---|---|
| PLAN | `ledger:PASS` |
| EXECUTE | `ledger:PASS` |
| REVIEW | `ledger:PASS`, `judge_backed` |

**Evidence tokens understood**: `ledger:PASS`, `judge_backed`, `memory_bootstrap`, `learning_record`, `phase:<NAME>`, `file:<PATH>`.

**Output** is one JSON line on stdout:

```json
{"ok":true,"phase":"PLAN","task_id":"...","required":["ledger:PASS"],"satisfied":["ledger:PASS"],"missing":[],"fix_command":"","recoverable":true}
```

Exit `0` satisfied, `1` missing evidence, `2` usage or policy error. On failure, `missing[]` lists every unmet requirement and `fix_command` gives the next command (for REVIEW it notes that a judge-backed row is required). With `--targeted-fix`, the failure becomes a scoped fixer dispatch carrying the judge's `missing_items[]` plus the missing evidence items, so the next attempt is bounded and no full phase redo is needed.

## 14. The Workflow Guard

Two layers enforce the rules: the **controller** (`scripts/workflow-controller.sh`) and the **guard hook** (the workflow-guard plugin), which forwards agent tool calls to the controller. Both read the same envelope and rules; both append fail-closed audit events to `workflow-audit.jsonl`.

### 14.1 Controller preflights

| Preflight | When it fires | What it checks |
|---|---|---|
| `pre_tool_action` / `pre_shell` | before every mutating tool call or shell command | state, receipts, protected targets, write operators, terminal state |
| `pre_delegation` | before every subagent dispatch | agent permitted in the current state, loop guard, receipts |
| `pre_transition` | inside `transition.sh` | legal edge, evidence kind and resolution, agent identity, receipts, policy integrity |
| `pre_completion` | on the COMPLETE edge | all completion evidence listed in section 11.3 |
| `pre_maintenance` | policy and manifest updates | break-glass requirements, policy integrity |

### 14.2 Write gate

`enforcement.flow_compliance.write_allowed_states` is `["EXECUTE"]`. Host file writes and recognized shell mutations are allowed in EXECUTE only; MCP mutations follow their own explicit allowlist; terminal `COMPLETE` is read-only. Required receipts are `session_bootstrap` and `memory_bootstrap`. A denial names the required state and the transition command:

```text
run the write inside EXECUTE: bash scripts/transition.sh --to EXECUTE --agent orchestrator --evidence ledger:PASS
```

### 14.3 Protected artifacts

The guard protects these targets (`enforcement.flow_compliance.protected_patterns`): `contract.json`, `.env` (except `.env.example`), `opencode.json`, `.session/`, `session/` paths, `workflow-audit.jsonl`, `tool-audit.jsonl`, `scores.jsonl`, `loop-state.json`, `.session-owner`, `docs/adr/`, `memos/`, `rules/`, `plugins/opencode-workflow-guard/`, and the gate scripts (`transition.sh`, `unblock-session.sh`, `record-evidence.sh`, `loop-guard.sh`, `checkpoint.sh`, `knowledge-gate.sh`, `learning-record.sh`, `state-guard.sh`, `contract-enforcer.sh`, `check-plugin-registration.sh`, `auto-score.sh`, `guard-matcher.sh`, `workflow-controller.sh`). A protected-target write is `WF_PROTECTED_TARGET`.

Shell write operators (`>`, `>>`, `>|`, `&>`) and writer verbs (`mv`, `cp`, `tee`, `rm`, `chmod`, `chown`, `ln`, `dd`, `truncate`, `install`, `rsync`, `touch`, `shred`) against those targets are denied with `WF_SHELL_WRITE` or `WF_REDIRECT_PROTECTED`. Opaque shells (`bash -c`, `sh -c`, `eval`, `python3 -c`, `node -e`) are `WF_OPAQUE_SHELL`.

### 14.4 Policy integrity

`enforcement.policy_integrity` is true; the guard verifies the policy manifest before admitting a write. A tampered manifest is `WF_POLICY_TAMPER`. Policy files are never edited by an agent during a session; they change only through the host at build or deploy time.

## 15. Denials and Recovery

### 15.1 Denial format

Every controller denial prints two lines on stderr. The first line is stable:

```text
WorkflowPolicy[pre_tool_action][WF_PROTECTED_TARGET]: <message>
WF_DENIAL: {"code":"WF_PROTECTED_TARGET","missing":"...","fix_command":"...","recoverable":true}
```

The `WF_DENIAL` payload is the machine-readable recovery hint: `missing` names what is absent, `fix_command` the next command, `recoverable` whether an agent can fix it. In the guard hook the payload is forwarded inside the thrown `PolicyError`.

### 15.2 Reason codes

| Code | Meaning | Recovery |
|---|---|---|
| `WF_SHELL_WRITE`, `WF_REDIRECT_PROTECTED` | shell write operator or writer verb against a protected target | use the sanctioned script for that target |
| `WF_PROTECTED_TARGET` | direct write to a protected artifact | use the sanctioned lane; structural targets may take the confirmation lane (section 15.4) |
| `WF_OPAQUE_SHELL` | opaque shell (`bash -c`, `python3 -c`, `eval`) | run the explicit command; no wrapper shells |
| `WF_MUTATING_STATE` | mutation outside allowed states | transition to EXECUTE with `transition.sh` |
| `WF_UNCLASSIFIED_STATE` | tool or action not classified for this state | use a classified tool |
| `WF_MISSING_ARG` | controller called without required argument | fix the script invocation |
| `WF_CONTRACT_MISSING`, `WF_CONTRACT_UNPARSEABLE`, `WF_CONTRACT_UNRECOVERABLE` | envelope missing, torn, or unreadable | `scripts/bootstrap-session.sh --json`, then `scripts/contract-recover.sh` or `scripts/contract-restart.sh` |
| `WF_ILLEGAL_TRANSITION` | edge not in the state machine or not permitted | check section 4.2; use `scripts/transition.sh` with a legal edge |
| `WF_AGENT_NOT_PERMITTED` | agent not allowed in the current state | delegate to an agent whose `agent_states` includes the state |
| `WF_EVIDENCE_INVALID` | evidence kind not permitted for the edge or does not resolve | pass `ledger:PASS` for scored edges, `file:<path>` for INIT to PLAN, `manual:<token>` for BLOCKED exits |
| `WF_HEARTBEAT_MISSING` | guard plugin not armed | host restarts the plugin; agent reports the blocker |
| `WF_LOOP_REPEAT`, `WF_LOOP_LIMIT`, `WF_LOOP_UNAVAILABLE` | repeated attempt or limit reached | change approach, escalate, or report the loop guard unavailable |
| `WF_SESSION_BOOTSTRAP_MISSING`, `WF_SESSION_BOOTSTRAP_MISMATCH` | envelope receipt missing or foreign | run `scripts/bootstrap-session.sh --json`; report a foreign envelope, never reuse it |
| `WF_AUDIT_FAILURE` | audit hash chain broken | stop; host investigation |
| `WF_REPAIR_EXHAUSTED`, `WF_RESTART_LIMIT` | repair or restart budget spent | escalate with the recovery runbook (section 16.4) |
| `WF_CONFIRMATION_REQUIRED` | structural target needs a user-minted confirmation token | section 15.4 |
| `WF_POLICY_TAMPER` | policy manifest or protected policy file changed outside the lane | stop; report the tamper |
| `WF_HARD_FLOOR_DENY` | hard-floor target (credentials, session evidence, `contract.json`, manifest scripts, guard plugin dir) | no override exists; stop and report |
| `WF_MAINTENANCE_DENIED` | maintenance lane prerequisites not met | use the normal lane |
| `WF_BREAKGLASS_REQUIRED` | break-glass precondition missing | stop; host break-glass only |

### 15.3 The universal recovery sequence

1. **Read the two-line denial.** The op name and code tell you which gate fired; `missing` and `fix_command` tell you what to do next.
2. **Do not retry through another tool or shell form.** Replaying the same action through a different path is itself a violation and produces the same denial.
3. **Follow the stated prerequisite.** If it names `scripts/transition.sh`, run that; if it names a missing receipt, stamp it with the sanctioned setter; if it names a protected target, use the sanctioned lane for that target.
4. **Escalate once** if the denial is not recoverable (`recoverable: false`, or a hard-floor denial). Report the denial verbatim to the user; do not invent a workaround.

### 15.4 Scoped structural override

Protected STRUCTURAL targets (`rules/`, `docs/adr/`, `memos/` only) may be written after a one-shot user confirmation. The lane is off by default; it exists only when the host sets `WORKFLOW_CONFIRM_FEATURE=1`. The agent asks the user; the user runs on the host:

```bash
bash scripts/user-confirm.sh --session <id> --target <exact-path> \
  --policy structural_rules_dir --agent <agent> --reason "<text>"
```

and pastes the minted `WFC1_<session>_<token_id>_<nonce>` token back. The agent retries the identical write with that token; a valid token scopes exactly one target off for one action and is audited as `WF_POLICY_SCOPED_OFF`. The hard floor (credentials, `.env`, session and workflow evidence, manifest scripts, `contract.json`, the guard plugin directory) is never overridable; a forged, reused, stale, wrong-target, or wrong-agent token is audited as `WF_HARD_FLOOR_DENY`.

## 16. BLOCKED, Escalation, and Continuation

### 16.1 Entering BLOCKED

`transition.sh --to BLOCKED --agent <agent> --evidence "file:<evidence>"` is legal from any state except `COMPLETE`, on a score below the escalation threshold or exhausted retries. The transition stamps `retry.blocked_at` and appends an entry to `retry.escalation_trace[]`. On hard validation blocks (section 12.5) the state moves to `BLOCKED` regardless of score.

### 16.2 Escalation protocol

Owner: the scrum-master lane.

1. Stop execution. Discard in-flight work.
2. Persist the envelope with `state=BLOCKED`, `retry.issues[]`, and the escalation trace entry.
3. Summarize the blockers to the user: the phase, the issues, and the options (adjust guidance, override, discard).
4. Wait for the user. No polling loop.
5. Retry only after a user decision.

**SLA**: `blocked_ttl_hours` is 24. Check it with:

```bash
bash scripts/blocked-sla.sh check              # within_sla or sla_breached (exit 1)
bash scripts/blocked-sla.sh sweep --dir PATH   # health sweep over many contracts
```

A breached SLA requires user escalation and scrum-master review before any retry.

### 16.3 Retry budget

`retry_max_attempts` (3) per phase, `retry_total_attempt_cap` (6) overall. After three blocks in the same phase, a user override is required (`retry.override: true`). Every retry increments `retry.attempt` and carries the previous `retry.issues[]` as guidance.

### 16.4 Recovery scripts

| Script | Purpose |
|---|---|
| `scripts/retry-step.sh` | bounded one-state rollback to a previous phase |
| `scripts/contract-restart.sh` | bounded envelope recovery when the schema is invalid (restart limit applies) |
| `scripts/contract-recover.sh` | manual break-glass recovery of an unparseable envelope |
| `scripts/unblock-session.sh --to STATE --reason TOKEN` | host-authorized BLOCKED exit; the host sets `WORKFLOW_OPERATOR_OVERRIDE=1` |
| `scripts/continue-session.sh` | the single audited `COMPLETE -> INIT` continuation |
| `scripts/contract-migrate.sh` | migrate an older envelope to the current schema |

A BLOCKED exit is legal only with `manual` evidence and `governance.user_override=true`; the host wrapper records the override through the audited evidence setter and consumes it in the same atomic write. An agent cannot self-unblock.

### 16.5 COMPLETE continuation

`COMPLETE` is terminal: no edge leaves it except `COMPLETE -> INIT` through `scripts/continue-session.sh --agent <agent> --reason "<text>"`. The controller admits that edge only on `manual` evidence with `user_override=true`, a verified unexpired learning record, an intact audit hash chain, and a compare-and-swap revision. All other completed-session edges and all mutations in COMPLETE stay denied.

## 17. Agents, Models, and Task Classes

### 17.1 Agent roster

| Agent | State permission | Role |
|---|---|---|
| orchestrator | all states | drives the state machine, delegates, scores, persists |
| design-orchestrator | all states | UI/UX lane enforcing the four-layer design pipeline |
| product-manager | INIT, PLAN | requirements and acceptance criteria |
| system-analyst | INIT, PLAN | impact analysis, specs, implementation plans |
| software-architect | INIT, PLAN, REVIEW | architecture trade-offs, independent design review |
| developer | EXECUTE | implements the plan, writes tests alongside |
| devops-engineer | EXECUTE, REVIEW | CI, containerization, deploy, migrations, observability |
| fixer | EXECUTE | bounded scoped fixes |
| quality-analyst | REVIEW | five-axis quality review (reviewer model) |
| security-engineer | REVIEW | threat model, secrets, trust boundaries (reviewer model) |
| scrum-master | all states, BLOCKED | process owner, gates, DoD, unblocking |
| learner | REVIEW, COMPLETE | post-execution retro, lessons, knowledge updates |
| explorer | all states | fast codebase search and unknowns discovery |
| librarian | all states | external library documentation research |
| council | all states | multi-model consensus and cross-model arbitration |
| observer | all states | visual analysis of images, PDFs, diagrams |
| build | INIT | restricted entrypoint; hands tasks to the orchestrator |

### 17.2 Model tiers

Canonical node: `engine/models.json`. Mirrors must match; `scripts/check-model-config-drift.sh` enforces it.

| Tier | Model | Used by |
|---|---|---|
| `light` | `kanari/qwen4-35b-a3b` | fast lookup loops (explorer, librarian) |
| `executor` | `sumopod/glm-5.3-flash` | developer, fixer, system-analyst |
| `default` | `sumopod/glm-5.3-flash` | all other agents |
| `fallback` | `sumopod/glm-5.3-flash` | executor fallback |
| `reviewer` | `kanari/deepseek-v4.1-flash-1214` | quality-analyst, security-engineer, software-architect |
| `judge` | `kanari/deepseek-v4.1-flash-1214` | Tier 2 LLM-as-judge |

Reviewers and the judge never share the executor's model; that separation is the basis of cross-model review. If a reviewer falls back onto the executor model, set `governance.cross_model_degraded=true` and cap the verdict at RETRY.

### 17.3 Task classes

`session.task_class` scales the required evidence, never whether the workflow applies:

| Class | Evidence |
|---|---|
| `trivial` | concise Given-When-Then criteria; full state machine still enforced |
| `standard` | normal implement and review gates |
| `cross-service` | adds a spec and architecture evidence |
| `security-critical` | adds independent security review and council |
| `prototype` | may relax production-only checks only on an explicit user request |

Minimum state, scoring, review, and pre-ship gates stay mandatory for every class.

### 17.4 Skills

The 47 skill directories under `skills/` carry the deep guidance per domain. Load the matching skill before the work: `spec-driven-development` before writing a spec, `writing-plans` for a task plan, `executing-plans` for step-by-step execution, `test-driven-development` for the red/green/refactor loop, `systematic-debugging` for a failing bug, `doubt-driven-development` for adversarial review of a non-trivial decision, `humanizer` before shipping user-facing text, `tool-economy` for tool-call discipline, `verification-before-completion` before claiming done.

## 18. Parallel Work

Parallel agents are allowed only when shards share no files. `scope.parallel_eligible` and `scope.max_parallel_agents` (default 1, max 6) live in the envelope. Each agent owns a file-disjoint shard, same decisions and governance context. Before accepting parallel output:

```bash
bash scripts/detect-parallel-conflicts.sh --file1 /tmp/a.txt --file2 /tmp/b.txt
bash scripts/merge-shards.sh --manifest manifest.json --target DIR --report report.json --dry-run
```

`merge-shards.sh` aborts before touching a target file on duplicate paths, absolute or parent-relative paths, missing shard dirs, or missing sources, and rolls back applied files on failure. Two agents touching the same file means a conflict: re-delegate serially and never merge overlapping edits.

## 19. Configuration Reference

### 19.1 Environment variables

| Variable | Required | Purpose |
|---|---|---|
| `OPENCODE_SESSION_ID` | yes (from `get_session_id`) | session identity and envelope key |
| `OPENCODE_PARENT_SESSION_ID` | no | nests a child session under its parent envelope |
| `WORKFLOW_SESSION_ROOT` | no | root holding per-session envelope directories |
| `WORKFLOW_SESSION_DIR` | no | explicit session envelope directory |
| `CONTRACT_FILE` | no | explicit envelope path; wins over the chain |
| `RULES_FILE` | no | override path to `plugins/opencode-workflow-guard/rules/rules.json` |
| `LEARNING_LOG` | no | override path to `learning-records.jsonl` |
| `WORKFLOW_OPERATOR_OVERRIDE` | host only | authorizes the BLOCKED exit wrapper |
| `WORKFLOW_CONFIRM_FEATURE` | host only | enables the scoped structural override lane (`1`) |

### 19.2 Envelope resolution chain

Every script resolves the active contract through `scripts/lib/session-chain.sh`, the same chain the controller and guard use:

1. explicit `CONTRACT_FILE` (harnesses and sanctioned overrides)
2. `WORKFLOW_SESSION_DIR` -> `<dir>/contract.json`
3. `OPENCODE_SESSION_ID`, with optional `OPENCODE_PARENT_SESSION_ID`, under `WORKFLOW_SESSION_ROOT` -> `<root>/<session>/contract.json`, or `<root>/<parent>/<session>/contract.json` for a child
4. legacy `<project-root>/session/contract.json` for source checkouts and fixtures

Read-only: the resolver never creates, copies, or repairs an envelope. Bootstrap does.

### 19.3 Sandbox rules

- The sandbox is `<workspace>/<session-id>`, reported by `workflow_session_status`; never append another `sandbox/` level.
- Clones and scratch stay inside the sandbox folder; bind lean-ctx to the clone path.
- No secrets, tokens, credentials, or customer data. Bind servers to `127.0.0.1`, ports 4100 to 4999, stop them before finishing.
- Budget: 200 MB and 7 days per session folder. Sandbox contents are never committed.

### 19.4 Rules source

`plugins/opencode-workflow-guard/rules/rules.json` holds the machine: `state_machine.transitions`, `state_machine.states`, `agent_states`, `scoring` (thresholds, formula, tier rules, judge waiver), `enforcement` (flow compliance, phase evidence, exit requirements, shell policy, sandbox, loop guard, checkpoint, cross-model review, denial payload). Read it when a markdown doc and behavior disagree; the rules file is what the controller loads.

## 20. Example: One Small Fix End to End

A one-line bug fix in an existing file, run by the orchestrator lane.

```bash
# 0. identity then one-call bootstrap (fresh OpenCode session)
#    get_session_id as the first tool call
bash scripts/bootstrap-session.sh --json --memory-bootstrap
#    recall: ctx_knowledge recall key="orchestration-contract:task-7" mode="exact"

# 1. plan: refine, impact, write requirements/scope, transition INIT -> PLAN
#    ctx_impact upstream on the failing function: risk LOW
#    persist via scripts/persist-contract.sh --file "$CONTRACT" --validate
bash scripts/transition.sh --to PLAN --agent orchestrator --evidence "file:docs/fix-plan.md"

# 2. score the plan: judge on the reviewer model, ledger row PASS at 78
bash scripts/auto-score.sh --file "$CONTRACT" --rules plugins/opencode-workflow-guard/rules/rules.json \
  --phase PLAN --judge-file /tmp/judge-plan.json
bash scripts/phase-exit.sh --phase PLAN
bash scripts/transition.sh --to EXECUTE --agent orchestrator --evidence ledger:PASS

# 3. execute: developer fixes the line, adds a regression test, runs local gates
bash scripts/loop-validate.sh --tests 'npm test'
bash scripts/phase-exit.sh --phase EXECUTE

# 4. score implementation, enter REVIEW
bash scripts/auto-score.sh --file "$CONTRACT" --rules plugins/opencode-workflow-guard/rules/rules.json \
  --phase EXECUTE --judge-file /tmp/judge-exec.json
bash scripts/transition.sh --to REVIEW --agent orchestrator --evidence ledger:PASS

# 5. review: quality-analyst + security-engineer on the reviewer model
#    outputs.review_verdict = "PASS"; score REVIEW judge-backed
bash scripts/auto-score.sh --file "$CONTRACT" --rules plugins/opencode-workflow-guard/rules/rules.json \
  --phase REVIEW --judge-file /tmp/judge-review.json
bash scripts/judge-coverage.sh "$(dirname "$CONTRACT")/scores.jsonl"
bash scripts/learning-record.sh write --key fix-null-guard \
  --claim "Null guard at the parser boundary prevents the crash" \
  --evidence "test:tests/parser.test.js" --verified-by quality-analyst \
  --ttl-days 90 --source-task task-7
bash scripts/phase-exit.sh --phase REVIEW

# 6. complete: pre_completion verifies all evidence, then COMPLETE
bash scripts/transition.sh --to COMPLETE --agent orchestrator --evidence ledger:PASS

# 7. ship: verify knowledge, humanizer over user-facing text, snapshot
bash scripts/verify-knowledge.sh --all
bash scripts/snapshot-contract.sh --summary "State: COMPLETE - parser null guard"
```

If the guard denies the write in step 3 with `WF_MUTATING_STATE`, the state is not EXECUTE: read the `fix_command` (a `transition.sh` call), run the plan score and transition first, then retry the write.

## 21. Troubleshooting and FAQ

| Symptom | Cause | Fix |
|---|---|---|
| `WF_SESSION_BOOTSTRAP_MISSING` | envelope has no bootstrap receipt | `bash scripts/bootstrap-session.sh --json`; verify with `workflow_session_status` |
| `memory bootstrap receipt missing` on a transition | `governance.memory_bootstrap` empty | `bash scripts/record-evidence.sh --memory-bootstrap --file "$CONTRACT"` after recall |
| write denied outside EXECUTE | write gate allows EXECUTE only | score the current phase, then `scripts/transition.sh --to EXECUTE --agent orchestrator --evidence ledger:PASS` |
| `WF_PROTECTED_TARGET` on `contract.json` | hand edit of envelope | use `scripts/persist-contract.sh` or `scripts/transition.sh` |
| `WF_PROTECTED_TARGET` on a policy file | structural target | ask the user; section 15.4 confirmation lane, or host applies the change |
| transition denied: `illegal transition` | edge missing from rules or score unmet | check section 4.2; score the phase; verify the agent is permitted in the state |
| transition denied: `evidence ... does not resolve` | evidence ID has no artifact | use `ledger:PASS` for scored edges, `file:<existing path>` for INIT to PLAN |
| `phase-exit.sh` exit 1 | missing evidence | read `missing[]` and `fix_command` from its JSON; fix all listed items, re-run |
| `incomplete evidence: judge_backed_REVIEW` | REVIEW row missing judge | re-score with `--judge-file` on the reviewer model |
| `incomplete evidence: learning_record` | no active record | `scripts/learning-record.sh write ...` with resolving evidence |
| `judge-coverage.sh` reports 0 percent | no judge-backed rows | score with `--judge-file`; never present a `tier1_only` row as judge-backed |
| score capped at RETRY despite a good judge | tier-1 subtotal below `tier1_floor` | fix Tier 1 failures first (blast radius, permissions, schema) |
| repeated attempt denied by `WF_LOOP_REPEAT` | identical attempt hash | change approach via `scripts/failure-loop.sh`; never repeat an identical attempt |
| status shows a state you did not set | interrupted transition or stale envelope | `scripts/contract-restart.sh` (bounded) then resume from the envelope |
| audit chain broken | audit file edited or truncated | stop; host investigation; never rewrite audit files |

## 22. Project Structure

```text
engine/
├── agent.md                  orchestrator instruction file (instructions[0])
├── README.md                 project overview, quick start, architecture
├── models.json               canonical model IDs (single source of truth)
├── agents/                   17 agent instruction files
├── skills/                   47 skill directories with SKILL.md
├── commands/                 slash commands
├── rules/
│   ├── rules.json            state machine, scoring, enforcement
│   └── reason-codes.json     reason-code vocabulary and alternatives
├── doc/
│   ├── end-to-end-workflow.md      this guide
│   ├── workflow.md                 workflow index
│   └── workflow/                   per-area workflow reference
├── plugins/
│   └── opencode-workflow-guard/    guard plugin (guard.js, hook wiring, bash engine)
│       └── contract/               contract assets owned by the plugin
│           ├── contract.template.json  working envelope template
│           ├── contract.schema.json    envelope schema
│           └── state.template.md       append-only state log template
└── scripts/                  bootstrap, transition, scoring, validation, recovery
    ├── lib/                  shared libraries (session chain, paths, guard matcher)
    └── eval-tasks/           grouped regression checks (contract/, workflow/, guard/, session/, governance/, platform/, docs/)
```

## 23. Related Documentation

| Document | Content |
|---|---|
| [workflow/README.md](./workflow/README.md) | workflow directory index and contract read/write quick reference |
| [workflow/01-fundamentals.md](./workflow/01-fundamentals.md) | states, contract envelope, read/activity/write protocol |
| [workflow/02-lifecycle.md](./workflow/02-lifecycle.md) | phase-by-phase walkthrough, gates, BLOCKED |
| [workflow/03-agents.md](./workflow/03-agents.md) | agent integration matrix, tools, skills |
| [workflow/04-scoring.md](./workflow/04-scoring.md) | three-tier scoring, validation gates |
| [workflow/05-operations.md](./workflow/05-operations.md) | post-flight protocol, session lifecycle, operator runbook |
| [workflow/06-workflow-guard.md](./workflow/06-workflow-guard.md) | guard dispatch, protected artifacts, audit |
| [workflow/07-state-machine-gates.md](./workflow/07-state-machine-gates.md) | states, transitions, evidence, agent map |
| [workflow/08-enforcement-policies.md](./workflow/08-enforcement-policies.md) | C3 to C6 guards, cross-model review, sandbox |
| [workflow/11-file-based-foundation.md](./workflow/11-file-based-foundation.md) | revision CAS, transition journal, idempotency keys |
| [efficiency-limits.md](./efficiency-limits.md) | what is enforced locally, what is not |
| [GUARD-SCOPED-OVERRIDE-DESIGN.md](./GUARD-SCOPED-OVERRIDE-DESIGN.md) | scoped structural override contract |
| [health-check.md](./health-check.md) | health check dimensions and wiring |
| [project.md](./project.md) | vision, scope, constraints |
| [service-rules-thresholds.md](./service-rules-thresholds.md) | service rules and threshold resolution |
| [skill-conventions.md](./skill-conventions.md) | skill packaging conventions |
| [../agent.md](../agent.md) | orchestrator instruction file |
| [../README.md](../README.md) | project overview and quick start |
| [../plugins/opencode-workflow-guard/contract/contract.template.json](../plugins/opencode-workflow-guard/contract/contract.template.json) | envelope template |
| [../plugins/opencode-workflow-guard/contract/contract.schema.json](../plugins/opencode-workflow-guard/contract/contract.schema.json) | envelope schema |
| [../plugins/opencode-workflow-guard/rules/rules.json](../plugins/opencode-workflow-guard/rules/rules.json) | state machine, scoring, enforcement source |
| [../plugins/opencode-workflow-guard/rules/reason-codes.json](../plugins/opencode-workflow-guard/rules/reason-codes.json) | reason-code vocabulary |
| [../usage/lean-ctx.md](../usage/lean-ctx.md) | lean-ctx access layer guide |
| [../usage/opencode.md](../usage/opencode.md) | OpenCode usage guide |

