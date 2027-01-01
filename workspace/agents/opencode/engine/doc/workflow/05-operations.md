<!-- omit from toc -->

# Part E - Operations & Reference

> See [doc/workflow/README.md](../workflow/README.md) for index.

This part covers operational procedures (post-flight protocol, session lifecycle), tooling (audit observability, conventions scripts), and reference material (lean-ctx flows, JSON Schema).

## E1. Post-Flight Protocol

This 8-step protocol runs before every commit. It verifies impact, persists knowledge, archives session state, and re-indexes code intelligence. Execute all 8 steps unless exceptions apply.

| # | Step | Tool | Exceptions |
|---|---|---|---|
| 0 | Validate contract | `bash scripts/validate-contract.sh --file session/contract.json --score` | - |
| 1 | Impact verify | `ctx_impact` | Docs-only skip |
| 2 | Change detect | `ctx_delta` | Docs-only skip |
| 3 | Knowledge persist | `lean-ctx ctx_knowledge remember` | - |
| 4 | Session archive | `bash scripts/snapshot-contract.sh --snapshot-only` | - |
| 5 | Save conversation | `lean-ctx ctx_session save` | - |
| 7 | Run metrics aggregation | `bash scripts/metrics-aggregator.sh` | Docs-only skip |

### Pre-Flight Protocol (Session Start)

Every agent runs this protocol at session start, before any work:

| # | Step | Tool |
|---|------|------|
| 1 | Load orchestration envelope | lean-ctx ctx_knowledge recall --key "orchestration-contract:<task_id>" |
| 2 | Read session state | lean-ctx ctx_read session/state.md |
| 3 | Read project vision | lean-ctx ctx_read PROJECT.md |
| 4 | Recall recent patterns | lean-ctx ctx_knowledge recall --query "architecture" |
| 7 | Load relevant skills | /skill matching domain |

**One-shot alias**: `save session` = all 8 post-flight steps. Always run the full protocol - partial saves lose audit trail, break resumption, or leave stale indexes.

## E2. Session Lifecycle

Every orchestration session persists its contract state to the `session/` directory for cross-session traceability and safe resumption.
> **LOCAL-ONLY:** `session/`, `.session/` and everything inside them are runtime state - NEVER `git add`, commit, or push them (gitignored; history grows unbounded). Archive historical state logs to `.session/` instead.


### Directory Layout

```
plugins/opencode-workflow-guard/contract/  ← Contract templates (immutable, plugin-owned)
  contract.template.json
  contract.schema.json
  state.template.md

session/                     ← Live state + historical archive
  contract.json              ← Current orchestration contract
  contract.schema.json       ← Contract schema
  state.md                   ← Append-only log of ALL state transitions (LOCAL-ONLY, gitignored)

sandbox/                     ← Session playground (project root; contents gitignored)
  <session-slug>/            ← Scratch work for one live session
```

### Lifecycle Protocol

| Event | Action |
|---|---|
| **State transition** | Update `session/contract.json` → snapshot via `scripts/snapshot-contract.sh` |
| **Session end** (COMPLETE/BLOCKED) | Final snapshot → append summary to `session/state.md` → promote durable sandbox work, then prune the session folder (7-day TTL policy) |
| **Session resume** | Load `session/contract.json` + `session/state.md`; snapshot to record the resume |
| **Post-transition** | Run `update all states`: lean-ctx re-index → snapshot → save session |

Scratch work belongs in `sandbox/<session-slug>/`, one folder per live session. Writes stay inside your own folder, other sessions' folders are read-only, and nothing in the sandbox is committed. Promote anything durable before COMPLETE; full rules live in the project-root `sandbox/README.md`, the machine-readable form in `plugins/opencode-workflow-guard/rules/rules.json` -> `enforcement.sandbox`.

The `session/state.md` is an append-only chronological log - every state transition creates a new entry with timestamp, session id, state, score, and summary. This provides a durable audit trail for every session.

### Snapshot Command

```bash
bash scripts/snapshot-contract.sh --summary "State: ${STATE} - brief description"   # Full snapshot
bash scripts/snapshot-contract.sh --snapshot-only                                      # Files-only
bash scripts/snapshot-contract.sh --dry-run --verbose                                  # Preview without changes
```

### Verification

```bash
ls -la session/                                    # contract.json, state.md
cat session/state.md                               # Chronological log
jq . session/contract.json                         # Current contract
```

### Why Session State Matters

Without a persisted session, contract state is lost between runs. The `session/` directory preserves:
- **Audit trail**: `session/state.md` grows monotonically - every state transition, every decision, every blocker
- **Safe resume**: `session/contract.json` is the exact state from the last run - no reconstruction needed
- **Discoverability**: `session/state.md` shows the full transition history at a glance

## E3. Audit-Observability

Reference: `skills/audit-observability/SKILL.md`. Load: `skill({name: "audit-observability"})`.

Three pillars of orchestration observability:

**1. State Contract Transitions** - Tracks every envelope state change: `INIT → PLAN → ... → COMPLETE` or `BLOCKED`. Records transition timestamps and duration, score at transition time, which agent triggered the transition, escalation events and retry count. Useful for detecting stalled workflows, infinite retry loops, or unexpected state regressions.

**2. Score Analytics** - Aggregates scoring pipeline results over time: Tier 1 (rule-based) subtotals per phase, Tier 2 (LLM-as-judge) scores and rationales, combined verdict distribution (PASS / RETRY / BLOCKED), score trends (improving, degrading, or oscillating), and blast radius penalty frequency. Score analytics feed into the metrics.* contract fields.

**3. Cross-Service Consistency Enforcement** - Validates that all services, agents, and components adhere to the shared contract: envelope schema compliance across all agents, uniform scoring criteria application, consistent state machine rule interpretation, and contract field naming and type consistency.

## E4. Conventions Checking

Five scripts maintain code quality, architecture conventions, and contract integrity. All are integrated into CI and should be run before commit.

**`scripts/validate-contract.sh`** - Seven-step envelope validation: JSON validity, required fields, state enum validation, nested field structure, content quality scoring, field-level ACL enforcement, and transition validation against plugins/opencode-workflow-guard/rules/rules.json. Enforces the contract envelope integrity at every state change.

```bash
bash scripts/validate-contract.sh --file session/contract.json --score
```

A validation failure triggers a Tier 1 scoring deduction of 15 points and may BLOCK the transition.

**`scripts/check-conventions.sh`** - Project-wide conventions check: JSON Schema compliance of `session/contract.json`, file and directory structure conventions, naming patterns and project layout rules, and scoring pipeline configuration consistency. Run before any PR.

```bash
scripts/check-conventions.sh
```


```bash
```

**`scripts/detect-parallel-conflicts.sh`** - Detects overlapping file modifications from parallel agents. Accepts file lists or unified diffs. Required when `scope.parallel_eligible` is true to prevent conflicting writes.

```bash
bash scripts/detect-parallel-conflicts.sh --file1 /tmp/a.txt --file2 /tmp/b.txt
```

**`scripts/persist-contract.sh`** - Stages the envelope beside its target, optionally validates before replacement, then commits with a same-filesystem rename. This keeps validation failures from replacing the current contract and avoids cross-filesystem copy behavior.

```bash
bash scripts/persist-contract.sh --file session/contract.json --inject-score 85
```

### Automation Scripts (Auto-Persist & Scoring)

**`scripts/auto-persist.sh`** - Unified contract persistence. Writes the orchestration envelope to both lean-ctx knowledge and `session/contract.json` in one atomic call. File output stages beside its target and preserves the existing contract if formatting fails. Supports `--dry-run`, `--no-knowledge`, `--no-file`, `--session`, and `--triggered-by` flags. Invalid arguments exit with status 2; persistence errors exit with status 1. It detects state transitions and appends audit entries while holding the contract lock, preventing duplicate events from concurrent calls.

```bash
bash scripts/auto-persist.sh                              # Persist current session
bash scripts/auto-persist.sh --dry-run                    # Preview without writing
bash scripts/auto-persist.sh --triggered-by developer     # Tag the source agent
```

**`scripts/auto-score.sh`** - Three-tier automated scoring pipeline. Runs Tier 1 rule-based checks (schema, permissions, blast radius, writing order, required fields), Tier 2 LLM-as-judge (when available), and computes the combined PASS/RETRY/BLOCKED verdict. Mirrors the scoring logic from the orchestration contract. Full mode writes JSON to stdout; `--score-only` writes only the numeric score. Diagnostics go to stderr. A score is emitted only after its `scores.jsonl` ledger entry is persisted; a ledger write failure exits with status 2 and no score output.

`--tier 2` exports judge-prompt JSON only; it does not calculate a score or write a ledger row. The prompt carries `requirements.goal`, `acceptance_criteria`, and `constraints` without flattening their structure. To score an external judge result, use the default tiers with `--judge-file`. The result must be a JSON object with a numeric `score` from 0 to 100; optional `rationale`, `missing_items`, and `model` fields must have the expected types. Invalid artifacts fail without emitting a score or ledger row. `--judge-file` is rejected with `--tier 1` and prompt-export mode rather than silently ignored.

`--judge-file` also accepts `-` (read the artifact from stdin) and `inline:<json>`. Both are materialized into a private temp file and removed on exit, so a scoring run never needs a host file write in a state that forbids one.

```bash
bash scripts/auto-score.sh --file session/contract.json --rules plugins/opencode-workflow-guard/rules/rules.json
bash scripts/auto-score.sh --file contract.json --rules rules.json --score-only   # Just the number
bash scripts/auto-score.sh --file session/contract.json --rules plugins/opencode-workflow-guard/rules/rules.json --judge-file session/judge-result.json
```

`--persist-score` writes the computed `score` block (combined, verdict, rules, judge, tier1_only) into the envelope under the same lock as the ledger append. It requires `--phase` and is rejected with `--tier 2`. Use it whenever a phase is scored so `score.combined` is never left at 0 when the edge gate reads it:

```bash
bash scripts/auto-score.sh --file session/contract.json --rules plugins/opencode-workflow-guard/rules/rules.json --phase PLAN --judge-file session/judge-result.json --persist-score
```

### Guard & Recovery Scripts

**`scripts/state-guard.sh`** - Agent state access verification. Checks if an agent is allowed to operate in the current contract state by reading `rules.json agent_states`. Prevents agents from being called in states they don't have access to.

```bash
bash scripts/state-guard.sh --agent system-analyst --state PLAN     # PASS
bash scripts/state-guard.sh --agent system-analyst --state EXECUTE  # BLOCKED
```

**`scripts/self-repair.sh`** - Contract corruption recovery. Validates the current contract, scans `session/` for valid snapshots when corruption is detected, and restores from the newest valid snapshot. Requires `--force` for auto-restore; prompts by default.

```bash
bash scripts/self-repair.sh                              # Check + auto-detect
bash scripts/self-repair.sh --dry-run                    # Preview restoration
bash scripts/self-repair.sh --force                      # Restore without prompt
```

**`scripts/drift-detect.sh`** - Drift detection between lean-ctx knowledge and file versions of the contract. Compares 5 key fields (`state`, `score.combined`, `score.verdict`, `session.task_id`, `retry.attempt`) and reports discrepancies.

```bash
bash scripts/drift-detect.sh                             # Auto-detect session
bash scripts/drift-detect.sh --verbose                   # Show all field values
```

### Contract Retry & Restart

`scripts/retry-step.sh` rolls a schema-invalid scored envelope back by exactly one state, increments `retry.attempt`, records the issue, and requires a changed evidence hash on the next run. It is bounded by `service_type_rules.<type>.retry_max_attempts` (Core defaults to 3); exhausting the cap transitions to BLOCKED.

`scripts/contract-restart.sh` is the last-line recovery for an envelope `transition.sh` cannot operate on. It never rewinds a parseable BLOCKED envelope. It first restores the newest snapshot that parses, carries a known state, and satisfies the schema with the effective service score threshold; snapshots that parse but carry a failing score at a scored state are skipped so recovery cannot loop on the same defect. With no usable snapshot it restarts from `contract.template.json` at INIT, preserving `session.task_id` and the session identity. `WORKFLOW_RESTART_LIMIT` (default 3) caps restarts.

`scripts/contract-recover.sh` is the no-rewind break-glass path used by the guard. `scripts/validate-contract.sh` is the Python jsonschema validator; it substitutes the service-specific score threshold from `rules.json` because the shared schema hardcodes 70 as a floor.

```bash
bash scripts/contract-restart.sh --contract session/contract.json --check   # decision only
bash scripts/contract-restart.sh --contract session/contract.json --agent guard --reason envelope-restart
bash scripts/retry-step.sh --contract session/contract.json --reason "plan rejected"
```

### Prototype Mode & Uncertainty Routing


```bash
bash scripts/prototype-mode.sh --enable             # Enable prototype mode
bash scripts/prototype-mode.sh --disable            # Disable, restore full orchestration
bash scripts/prototype-mode.sh --status             # Check if prototype mode is active
bash scripts/prototype-mode.sh --enable --verbose   # Enable with detail
```

**`scripts/uncertainty-router.sh`** - Uncertainty-Based Routing (G27). Routes decisions based on confidence/uncertainty level. Thresholds are read from `rules.json -> decisions.confidence_journal` (maps 1-5 scale to 0-100). Routing: 0-30 → ESCALATE to user (exit 2), 31-60 → COUNCIL/REVIEW (exit 1), 61-85 → PROCEED WITH NOTES (exit 0), 86-100 → AUTO-APPROVE (exit 0). Supports `--advisory-only` for non-blocking recommendation mode. Domain-specific guidance for code, architecture, security, deployment, testing, and requirements decisions.

```bash
bash scripts/uncertainty-router.sh --score 25 --domain architecture    # ESCALATE
bash scripts/uncertainty-router.sh --score 75 --domain code --advisory-only  # Advisory
bash scripts/uncertainty-router.sh --score 95 --domain deployment      # AUTO
```

### Spec Gate & Knowledge Verification

**`scripts/sdd-gate.sh`** - SDD (Spec-Driven Development) gate enforcement. Checks if a change touches >3 files, crosses service boundaries, or is estimated >30 min. If so, requires an approved spec before EXECUTE delegation. Supports trivial fix, config-only, and doc-only exemptions.

```bash
bash scripts/sdd-gate.sh --file session/contract.json
bash scripts/sdd-gate.sh --file contract.json --estimate 30
```

**`scripts/verify-knowledge.sh`** - Knowledge persistence verification. Queries lean-ctx knowledge base for expected categories (architecture, patterns, testing, lessons) and reports coverage. PASS at ≥70% coverage, FAIL below.

```bash
bash scripts/verify-knowledge.sh --phase PLAN
bash scripts/verify-knowledge.sh --all
```

### Analytics & Trend Scripts

**`scripts/trend-analyzer.sh`** - Score trend analysis over time. Reads session/contract.json and session/state.md to detect regression patterns, score trends (improving/degrading/oscillating), and produce sparkline visualizations. Supports --days N, --all-sessions, --json output modes.

```bash
bash scripts/trend-analyzer.sh                                  # Last 7 days by default
bash scripts/trend-analyzer.sh --days 30 --all-sessions         # 30 days, all sessions
bash scripts/trend-analyzer.sh --json                           # Machine-readable output
```

**`scripts/metrics-aggregator.sh`** - Cross-session quality metrics aggregation. Produces summary statistics (total sessions, avg score, pass rate), by-state breakdowns, timeline views, and quality metrics (avg issues per phase, retry rate, avg duration). Reads from session/state.md (falls back to session/contract.json).

```bash
bash scripts/metrics-aggregator.sh                              # Default summary mode
bash scripts/metrics-aggregator.sh --mode by-state              # Breakdown by state
bash scripts/metrics-aggregator.sh --mode timeline              # Timeline view
bash scripts/metrics-aggregator.sh --mode quality               # Quality metrics
```

### MCP Reliability Scripts

**`scripts/mcp-retry.sh`** - Auto-retry with configurable backoff strategies for MCP failures. Supports exponential, linear, and fibonacci backoff modes with configurable base delay (default 1s), max delay (default 30s), and max retries (default 3). Includes jitter for thundering herd prevention and circuit breaker state tracking.

```bash
bash scripts/mcp-retry.sh --cmd "codebase-memory-mcp_index_status"   # Retry a command
bash scripts/mcp-retry.sh --cmd "curl $URL" --backoff linear    # Linear backoff
bash scripts/mcp-retry.sh --cmd "mcp-health.sh" --max-retries 5 # Increase retry limit
```

**`scripts/mcp-health.sh`** - MCP server health checks. Tests connectivity to lean-ctx, codebase-memory-mcp, sumopod API, and other MCP endpoints. Supports single-check and continuous monitoring modes. Returns pass/fail with response time and error details. Results are persisted to `session/health-record.md` for historical trend analysis.

```bash
bash scripts/mcp-health.sh                                      # Single check all endpoints
bash scripts/mcp-health.sh --continuous                         # Continuous monitoring
bash scripts/mcp-health.sh --check all                       # Check everything
```

### Feedback & Learning Scripts


**`scripts/post-mortem.sh`** - BLOCKED state post-mortem analysis. Analyzes the escalation trace from BLOCKED events and produces structured findings: root cause, failure pattern, lessons learned, and recommendations. Supports quick, deep, and report output modes.

```bash
bash scripts/post-mortem.sh --contract session/contract.json  # Analyze a BLOCKED contract
bash scripts/post-mortem.sh --session session --mode deep     # Deep analysis
bash scripts/post-mortem.sh --mode report                              # Generate full report
```

### Enforcement & Monitoring Scripts

**`scripts/contract-enforcer.sh`** - Runtime contract validation enforcement. Monitors contract state in real-time, validates transitions against rules.json, enforces agent→state MCP mappings, and can trigger BLOCKED transitions on violation. Supports validate (check only), enforce (auto-block), and mcp (agent-level enforcement) modes.

```bash
bash scripts/contract-enforcer.sh --mode validate              # Check contract state
bash scripts/contract-enforcer.sh --mode enforce               # Enforce with auto-block
bash scripts/contract-enforcer.sh --mode mcp --agent developer # Agent-level enforcement
```



```bash
bash scripts/scheduled-runner.sh --task drift-detect --schedule every-30   # One task on a 30-minute cadence
bash scripts/scheduled-runner.sh --foreground --task heal --schedule daily   # Supervised in-process loop
```



```java
```



## E5. lean-ctx Execution Flows

lean-ctx indexes the codebase as a knowledge graph. Current index stats: 1675 symbols, 1666 relationships, 0 execution flows.

**0 execution flows registered**: lean-ctx auto-detects execution flows when entry points are annotated. Currently no orchestration paths are mapped as lean-ctx processes. All lifecycle paths (INIT→PLAN→…→COMPLETE) are documented in Part A but not yet machine-annotated.

**Future work** - Add lean-ctx execution flow annotations to:
- **Orchestration lifecycle**: INIT → PLAN → EXECUTE → REVIEW → COMPLETE
- **Scoring pipeline**: Delegation → Tier 1 rules → Tier 2 LLM judge → Tier 3 verdict → state transition
- **Escalation flow**: BLOCKED → persist → user intervention → resume with retry guidance

When flows are annotated, use `ctx_compose({query: "orchestration flow"})` for step-by-step traces or read `lean-ctx://repo/workflow-state-engine/process/{name}` for a specific flow.

See `skills/lean-ctx/` for the full annotation guide.

## E6. JSON Schema Reference

Full schema: `plugins/opencode-workflow-guard/contract/contract.schema.json`. Validate against any envelope:

```bash
bash scripts/validate-contract.sh --file session/contract.json --score
```

The JSON Schema defines: required envelope structure for all fields (state, session, requirements, decisions, scoring, retry, outputs, metrics), valid state values and allowed transitions, type constraints (string, number, array, object) with field descriptions, and optional/required status per field. A validation failure triggers a Tier 1 scoring deduction of 15 points.

All agents should validate their envelope mutations against the schema before persisting. The orchestrator enforces schema compliance at every transition via Tier 1 rule checks.

## E7. health-check - Daily Health Check

Run the native health-check script to get a scored baseline of the workflow architecture:

```bash
lean-ctx ctx_shell /opt/engine/scripts/health-check.sh
```

The protocol (dimensions, weights, and scoring) is documented in `doc/health-check.md`. For a deeper guided review, paste this block into any AI chat:

```
Run the health-check protocol from doc/health-check.md to evaluate the current workflow architecture.

1. Load shared envelope - check current state, score trend, and open issues
2. Run scripts/health-check.sh - get a scored baseline
3. Review doc/workflow/*.md against actual scripts/*.sh - flag docs drift
4. Check session/health-record.md for score trend (up/down/flat)
5. Check session/state.md last 5 entries - spot recurring patterns
6. Cross-reference plugins/opencode-workflow-guard/rules/rules.json agent_states with actual agents/*.md - are agents in sync with rules?
7. ctx_delta({scope: "compare", base_ref: "main"}) - any unexpected scope creep?

If health_score < 90: produce a gap analysis + fix plan (like the 15-gap campaign)
If health_score >= 90 with declining trend: flag the top 3 risk areas
If health_score >= 90 with stable/improving trend: confirm health, suggest 1 optimization
```

## Session-boundary survival

`session/` and `sandbox/` are runtime state. A session clear removes both,
including `learning-records.jsonl` and any clone made under `sandbox/`. A
lesson that only exists there is lost exactly when the next session starts.

Durable fixes therefore live in the repository: an invariant belongs in code
plus a regression test, and its rationale belongs in a committed doc. The
learning record is still written for the current session, but it is a
convenience for that run, not the source of truth. After a session clear,
re-clone from `main` rather than assuming a previous scratch path survived.

## E8. Operator Recovery Runbook

When a gate denies work or an envelope is damaged, pick the smallest recovery
tool that matches the situation. The three scripts below are the sanctioned
writers for their scenarios; run them from the repository root.

### Decision guide

| Situation | Tool |
| --- | --- |
| A scored phase failed (verdict RETRY) and the envelope is healthy | `scripts/retry-step.sh` |
| Envelope is unparseable or schema-invalid, so every gate fails closed | `scripts/contract-restart.sh` |
| Restart cap reached, no valid snapshot, or the guard is fully fail-closed | `scripts/contract-recover.sh` |
| Envelope parses and reads BLOCKED | neither script - BLOCKED never rewinds; leaving it needs a manual user override |

### scripts/retry-step.sh - guided retry for a failed scored phase

Keeps a failed scored phase (PLAN, EXECUTE or REVIEW) in place and re-scores
it: records the issue in retry.phase_issues, bumps retry.attempt, refreshes
contract.mirror.json, and lets scripts/failure-loop.sh pick the strategy. No
state change happens on this path; only a spent retry budget moves the
envelope to BLOCKED. The attempt hash (state + score + reason) must change
between attempts: an identical hash exits 2 with no write.

```bash
bash scripts/retry-step.sh --reason "integration tests failed: ..." --type test
bash scripts/retry-step.sh --reason "lint regression" --validate-only   # preview, no write
```

| Flag | Meaning |
| --- | --- |
| `--reason TEXT` | required - what failed in the current phase |
| `--contract PATH` | envelope (default: `$CONTRACT_FILE`, then `$WORKFLOW_SESSION_DIR/contract.json`, then `session/contract.json`) |
| `--agent NAME` | identity recorded on the transition (default: orchestrator) |
| `--type CLASS` | failure class: compile, convention, malformed, model-drift, security, test, review, gate, timeout, flaky (default: review) |
| `--rules PATH` | rules.json used by the post-rollback validation run |
| `--validate-only` | check rollback-ability and print the decision without writing |

Exit codes: 0 rollback applied; 1 environment or validation error after a
state change; 2 identical attempt hash (change approach); 3 escalation
required; 4 retries exhausted and the envelope moved to BLOCKED; 5 usage
error or nothing to retry.

### scripts/contract-restart.sh - bounded envelope recovery

For an envelope that no longer parses or fails schema validation. Restores
the newest snapshot that parses, carries a known state, and validates against
the schema with the effective service score threshold (candidates:
`contract.json.prev`, `contract.mirror.json`, archive snapshots), otherwise
restarts from `plugins/opencode-workflow-guard/contract/contract.template.json` at INIT while preserving
`session.task_id`, `session_bootstrap.ses_id`, and `service_type`. A
parseable BLOCKED envelope is never rewound (exit 3).

```bash
bash scripts/contract-restart.sh --check                        # preview the decision
bash scripts/contract-restart.sh --agent guard --reason "torn envelope after crash"
```

| Flag | Meaning |
| --- | --- |
| `--contract PATH` | envelope to recover (default: `$CONTRACT_FILE`, then `$WORKFLOW_SESSION_DIR/contract.json`, then `./session/contract.json`) |
| `--agent NAME` | audit identity (default: guard) |
| `--reason TEXT` | why recovery is running (default: envelope-restart) |
| `--restart-limit N` | cap before refusing (default: `$WORKFLOW_RESTART_LIMIT`, else 3) |
| `--check` | report the recovery decision without writing |

Exit codes: 0 recovery applied or envelope already healthy; 1 write error;
2 no recovery source; 3 parseable BLOCKED refused; 4 restart cap reached;
5 usage error.

**WORKFLOW_RESTART_LIMIT and restart-counter.json** - every applied recovery
bumps `restart-counter.json` in the envelope directory (count, last_at,
last_source, last_action). When count reaches the cap
(`WORKFLOW_RESTART_LIMIT`, default 3, overridable with `--restart-limit`),
the script refuses with exit 4 and reason code `WF_RESTART_LIMIT` and leaves
the envelope untouched. After fixing the root cause, clear the counter by
removing or zeroing `restart-counter.json` before relying on bounded
recovery again.

### scripts/contract-recover.sh - manual break-glass

Last resort when bounded recovery cannot run. Requires explicit `--agent` and
`--reason`, restores only from a validated snapshot (or the template),
records both SHA-256 hashes on the audit line, and never auto-repairs. A
parseable envelope short-circuits with no repair needed (exit 0); a parseable
BLOCKED envelope is refused (exit 3). It is the single sanctioned exit from a
fail-closed guard with no parseable contract, and it is not bounded by the
restart counter - treat it as break-glass, not routine.

```bash
bash scripts/contract-recover.sh --agent orchestrator --reason "envelope torn and restart cap spent" --contract session/contract.json
```

Exit codes: 0 restored or envelope already parses; 2 missing argument,
invalid agent id, no validated snapshot, lock timeout, or restore failure;
3 parseable BLOCKED refused.

### WF_ reason codes

Denial and recovery events carry a stable reason code. The authoritative list
with severities lives in `plugins/opencode-workflow-guard/rules/reason-codes.json`; the codes an operator
meets most often:

| Code | Meaning | Sanctioned alternative |
| --- | --- | --- |
| `WF_CONTRACT_MISSING` | live session has no contract.json | restore from the latest snapshot or re-scaffold from the template |
| `WF_CONTRACT_UNPARSED` | contract failed schema validation or could not be parsed | repair through the sanctioned persist path until it validates |
| `WF_CONTRACT_RESTART` | envelope recovered by restore or template restart | no action; bounded by the restart cap and audited; retry the denied operation once the gate re-evaluates |
| `WF_CONTRACT_UNRECOVERABLE` | auto-repair found no valid candidate | run the manual break-glass `scripts/contract-recover.sh`, or restore from the archive |
| `WF_RESTART_LIMIT` | restart cap (default 3) reached, envelope untouched | recover manually with `scripts/contract-recover.sh`, fix the root cause, then reset `restart-counter.json` |
| `WF_REPAIR_EXHAUSTED` | auto-repair budget spent within the attempt window | break-glass recovery, then raise max_attempts or clear the repair ledger |
| `WF_VALIDATOR_UNAVAILABLE` | python3-jsonschema unreachable; repair fails closed | bake python3-jsonschema into the image and confirm the boot validator probe, then retry |
| `WF_ILLEGAL_TRANSITION` | requested transition is not a declared edge | use a declared edge; terminal states need a new session |
| `WF_EVIDENCE_DENIED` | transition evidence missing or wrong kind for the edge | pass evidence that resolves: `file:`, `phase:`, `ledger:PASS`, or `manual:` for BLOCKED exits |
| `WF_LOOP_LIMIT` | delegation loop budget exhausted | change strategy or escalate to the user |
| `WF_PROTECTED_TARGET` | write-class tool targeted a protected artifact | use `transition.sh` for contract.json or the sanctioned policy and maintenance lanes |
| `WF_REDIRECT_PROTECTED` | shell redirect targeted a protected artifact | redirect to a non-protected path; policy artifacts are written only by sanctioned scripts |
| `WF_OPAQUE_SHELL` | opaque indirection (eval, interpreter wrappers) touched a protected artifact | run the command directly and use apply-patch.py specs for edits |
| `WF_CONFIRMATION_REQUIRED` | structural write needs a host-minted confirmation token | ask the user, have them run `scripts/user-confirm.sh`, then retry the identical write with the pasted token |

---

[workflow-shield]: https://img.shields.io/badge/Workflow-Orchestration-blue?style=for-the-badge
