# Flexible Workflow Policy

**Goal:** keep every rule enforced, make failures recoverable, and apply the same rules to every model.
Companion: [workflow-rules-flow-analysis.md](./workflow-rules-flow-analysis.md) · [refactor-plan.md](./refactor-plan.md) · [model-tier-assignments.md](./model-tier-assignments.md)

## Principles

1. **Enforcement is the priority.** Every rule stays enforced; no check is downgraded to advisory or soft warning.
2. **Same treatment for every model.** The ruleset is model-agnostic: identical gates, thresholds and states whether the agent runs on the executor, reviewer, judge, or lookup tier. No per-model bypass, exception, or leniency. `cross_model_review` is the only place model identity is used (separation check) and it stays a hard rule.
3. **Hard floor is never overridable.**
4. **Gates are data** (`rules.json`), not scattered across 6 preflight events.
5. **Every denial is recoverable:** `{missing, fix_command, recoverable}` (R4). The flexibility is in discoverability and repair, never in weakening the gate.
6. **Requirements are declared at entry**, not discovered at deny-time: `exit_requires` per phase (R2).
7. **Task class scales the required evidence** (never the phase order, never the rules): same workflow, different depth of proof.
8. **Skipping a gate is legal only when the task class does not require it**, and the skip is recorded with a reason.

## Hard Floor (unchanged, fail-closed)

| # | Hard block | Why |
|---|---|---|
| 1 | Secrets / credentials / `.env*` | Never negotiable |
| 2 | Protected evidence paths (`contract.json`, `rules/`, `workflow-audit.jsonl`, `scores.jsonl`, `loop-state.json`, `session/`) | The evidence chain must not be editable by what it audits; write only through sanctioned scripts |
| 3 | Contract/schema invalid → state UNKNOWN | Fail closed, otherwise every other check is meaningless |
| 4 | Terminal state (`COMPLETE`) | No silent reuse of a finished session |
| 5 | Host-minted structural confirmation (`scoped_structural_override`) | Off by default; remains a host-minted one-shot token |

## Disposition of Every Current Rule

| Rule (rules.json key) | Current behaviour | Proposed |
|---|---|---|
| `flow_compliance.write_allowed_states` | Hard deny on every edit/shell mutation outside `EXECUTE` (interim widened to `PLAN/EXECUTE/REVIEW`) | Keep enforced; evaluated at the phase gate, per-edit guard keeps hard-floor paths (R3) |
| `flow_compliance.required_receipts` (`session_bootstrap`, `memory_bootstrap`) | Hard deny past INIT | Keep enforced; auto-stamped during bootstrap (R7); missing receipt → deny with `fix_command` |
| `flow_compliance.policy_integrity` + `policy_manifest` | Hard deny on hash mismatch; manifest-stamp catch-22 deadlocked agents | Keep enforced; R7 verification stamps correctly so the check passes without deadlock |
| `flow_compliance.terminal_states` | Hard deny in `COMPLETE` | Keep (hard floor #4) |
| `flow_compliance.preflights` (6 events × 8 checks) | Every event runs the full chain; any one fails the event | Keep enforced; batch checks by phase (state / receipt / evidence / score at phase exit) and keep per-action protected-path + audit + secrets (R3) |
| `phase_evidence` | Hard evidence-kind requirement discovered at deny-time | `exit_requires` declared at phase entry (R2); validator checks all at once |
| `state_machine.transitions` `require_score` 70 | Hard at `*_SCORED` edges | Keep as predicate on the phase edge (R1); `*_SCORED` states removed |
| `agent_states` | Hard delegation allowlist | Keep enforced; denial names the permitted agents for the state |
| `agent_state_mcp` | `violation_action: BLOCKED` | Keep enforced (`BLOCKED`); unchanged |
| `shell_policy.protected_patterns` | Hard deny on match | Keep hard only for hard-floor #2 paths; the rest match by canonical component with `pre_policy_edit` recovery |
| `shell_policy` writers / opaque patterns / write operators | Hard deny | Keep (mutation safety); a denial names the sanctioned path (`transition.sh`, `pre_policy_edit`) |
| `session_isolation` (mandatory, run_before) | Hard gate at bootstrap | Keep (hard floor); fail message names the bootstrap script (R7) |
| `envelope_recovery` (`enabled: false`) | No auto-repair | Enable with R7 (bounded attempts, refuses state rewind, fails closed with registered codes) |
| `loop_guard` (max 12, same-hash → change approach) | Block / force change | Keep enforced; denial returns the required changed-approach guidance |
| `checkpoint` (before every delegation) | Warn → save protocol, critical → context reset | Keep enforced as today (warn → save protocol, critical → reset) |
| `subagent_limits` (depth 1, 40 delegations) | Hard limit | Keep enforced |
| `retrieval_and_kg_policy.mutating_allowed_states` | Hard deny mutating MCP tools outside states | Keep enforced |
| `runtime_validation` hardening levels (soft 50 / medium 70 / hard 85) | `default_hardening: medium`, `block` on timeout | Keep enforced at `default_hardening: medium` for all models |
| `runtime_timeout` (`block_on_violation`) | Block on scoring/delegation timeout | Keep enforced |
| `agent_watchdog` (delegation timeout, parallel deadlock → serial, health check) | Detection + resolution | Keep as today (timeout → fallback to serial, health check runs) |
| `memory_policy.write_gate` (`knowledge-gate.sh` required fields) | Hard gate on knowledge writes | Keep (evidence quality); denial returns the missing fields |
| `resilience` (`mcp_retry`, `circuit_breaker`, health `on_failure: log_and_proceed`) | Retries + circuit breaker | Keep |
| `cross_model_review` rule + `disagreement_policy` | Conflicting verdicts → `BLOCKED` + council | Keep enforced; disagreement → `BLOCKED` + council for all classes |
| `cross_model_review.degraded_mode` | Cap verdict at RETRY | Keep |
| `continuation_states` / `continuation_edge` (`COMPLETE->INIT`) | Hard terminal guard | Keep |
| `retry_total_attempt_cap` (6) | Hard cap | Keep; escalation returns guidance payload |
| `maintenance_lane` (index_repository, 2/session, INIT/COMPLETE/BLOCKED) | Rate-limited lane | Keep |
| `guard_heartbeat` / `require_guard_heartbeat: false` | Shadow | Keep shadow |
| `sandbox` (200 MB, 7 d, ports 4100–4999, isolation) | `warn_then_BLOCKED_on_repeat` | Keep; first violation warns with the limit and the fix command |
| `scoped_structural_override` (`enabled: false`) | Off; host-minted token lane | Keep off; unchanged |
| `scoring.thresholds` (70 / 50 / 3 attempts) | Hard verdicts | Keep on the phase edge (R1); attempt cap returns guidance payload |
| `scoring.tier1_floor` (70) + `tier1_only` | Tier1-only rows capped below PASS | Formalize the documented `tier1_only` human-override waiver (capped at 75, `coverage_pct=0` reported) (R5) |
| `rollout.default_mode` (`shadow`) | Mode label only, never disables denial | Unchanged |

## Task Classes

Declared once at PLAN in the contract (`task_class`); selects the required exit gates. Phase order never changes, and no rule is disabled for any class or model — the class only states how much evidence is required to satisfy the same gates.

| Class | Phases | `exit_requires` | Extra gates |
|---|---|---|---|
| `docs` / `trivial` | PLAN → BUILD → DONE | diff + links; judge not required (tier1_only waiver allowed) | humanizer gate when user-facing text ships |
| `standard` | PLAN → BUILD → REVIEW → DONE | tests + ledger PASS + review verdict | judge-backed review |
| `security-critical` | PLAN → BUILD → REVIEW → DONE | as standard + security-engineer verdict | cross-model + council on disagreement |
| `prototype` | PLAN → BUILD → DONE | diff; production-only checks relaxed | user must request explicitly |

Unchanged requirement: the state machine itself always applies; task class only scales evidence, never removes the phase order, a hard block, or any enforcement rule.

## Denial Payload

All denials return a machine-readable body:

```json
{"code": "WF_STATE_GATE", "missing": ["phase:EXECUTE"], "fix_command": "transition.sh --to PLAN --agent orchestrator --evidence file:...", "recoverable": true}
```

Hard-floor denials return `recoverable: false` with the same shape. No denial may end in an unexplained retry trap.

## Audit Requirements

- Every denial is appended to `workflow-audit.jsonl` with the rule key, the reason, and the agent.
- `task_class` is recorded in the contract at PLAN and repeated on every ledger row.
- A skipped gate records `skip: {gate, reason, class}` in the state log.
- Hard-floor denials keep their existing chained audit events (`WF_HARD_FLOOR_DENY`).

## Rollout Order

1. **R4 + R7** — recoverable denials + single-script bootstrap (no policy risk).
2. **R1 + R2 + R3** — state collapse, `exit_requires`, phase-level gate batching.
3. **Shadow pass** — compare the batched-gate decisions against `workflow-audit.jsonl` for a week of parity.
4. **Flip to enforce.** Revert `write_allowed_states` to `["EXECUTE"]` and `policy_integrity: true` when R1+R7 land.

## What Does Not Change

- The full state machine still runs on every task; task class never skips a phase order.
- The hard floor in the table above is never overridable by agent, task class, or model.
- Cross-model review separation and the degraded-mode cap.
- `rollout.default_mode` remains an audit label.
- Every rule in the disposition table stays enforced; no model, tier, or task class gets an exemption.
