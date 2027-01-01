<!-- omit from toc -->

# Orchestration Contract & Workflow

> **Contract template**: `/opt/engine/contract/contract.template.json`
> **State machine rules**: `/opt/engine/rules/rules.json`

The orchestration contract is the shared JSON envelope that tracks every task from start to finish. This directory splits the full workflow reference into 10 focused documents.

**Start with [end-to-end-workflow.md](../end-to-end-workflow.md)** for the whole task path in one page (bootstrap to COMPLETE), then read [01-fundamentals.md](./01-fundamentals.md) for the state machine, contract envelope, and the mandatory read→activity→write protocol.

## Table of Contents

1. [Quick Reference: Contract Read/Write Protocol](#quick-reference-contract-readwrite-protocol)
2. [Sanctioned Write Lanes](#sanctioned-write-lanes)
3. [Scoring Gates](#scoring-gates)
4. [File Index](#file-index)

## Quick Reference: Contract Read/Write Protocol

| Phase | Reads from Contract | Activity | Writes to Contract | Delegated To |
|---|---|---|---|---|
| INIT→PLAN | requirements.*, governance.*, retry.issues[] | Refine requirements + system design & plan | state: PLAN, session.*, scope.* | product-manager → system-analyst |
| PLAN→PLAN_SCORED | outputs.plan, scope.* | Score plan (+ SDD spec) | state: PLAN_SCORED, score.*, decisions.* | orchestrator (+ software-architect) |
| EXECUTE→EXECUTE_SCORED | outputs.code_changes[], outputs.test_results | Score implementation | state: EXECUTE_SCORED, score.* | orchestrator |
| EXECUTE_SCORED→REVIEW | score.*, outputs.* | Code quality + security review | state: REVIEW | quality-analyst + security-engineer |
| REVIEW→REVIEW_SCORED | outputs.agent_reports[] | Score review findings | state: REVIEW_SCORED, score.*, outputs.score_summary | orchestrator |
| REVIEW_SCORED→COMPLETE | score.*, outputs.* | Ship, learn, persist (scrum-master DoD gate) | state: COMPLETE, lessons_learned[], metrics.* | learner |
| At BLOCKED | retry.issues[], retry.cur_phase | Escalate, arbitrate, persist | state: BLOCKED, retry.escalation_trace[], retry.attempt+1 | scrum-master |

The table lists which fields each phase reads and owns; it does not describe the write mechanism. Every write goes through a sanctioned lane below, never a direct file edit.

## Sanctioned Write Lanes

| Change | Lane |
|---|---|
| `contract.state` | `scripts/transition.sh --to STATE --agent NAME --evidence ID`: the only sanctioned state mutation; validates the edge and evidence, writes atomically, appends the audit event |
| Other envelope fields (session, scope, decisions, outputs, score, retry, metrics) | `scripts/persist-contract.sh --from-file --validate`: validated atomic persistence under the contract lock |
| Completion evidence fields | `scripts/record-evidence.sh`: sanctioned setter, atomic and audit-chained |
| Snapshot and archival | `scripts/snapshot-contract.sh` |

Recovery when an envelope is damaged or a scored phase fails: `scripts/contract-recover.sh` (unparseable envelope), `scripts/contract-restart.sh` (schema-invalid envelope under a restart limit), `scripts/retry-step.sh` (bounded one-state rollback). The operator runbook is section E8 of [05-operations.md](./05-operations.md).

## Scoring Gates

Scores are computed **before** the corresponding `*_SCORED` state is entered, and the phase's ledger row must be PASS at or above the configured threshold. Effective pass and escalation thresholds resolve per service type at validation time via `scripts/lib/score-threshold.sh` (contract-declared service rule, else `rules.json` `scoring.thresholds`, else the 70/50 fallbacks); docs avoid pinning literal numbers. See [04-scoring.md](./04-scoring.md).

## File Index

| File | Content | When to Read |
|------|---------|-------------|
| [../end-to-end-workflow.md](../end-to-end-workflow.md) | End-to-end agent guide: bootstrap, phases, gates, guard, completion | First read of a session |
| [01-fundamentals.md](./01-fundamentals.md) | State machine, contract envelope, R/W protocol | Every session start |
| [02-lifecycle.md](./02-lifecycle.md) | Phase walkthrough, gates, BLOCKED | During planning/execution |
| [03-agents.md](./03-agents.md) | 17-agent integration matrix, tools, skills | Before delegation |
| [04-scoring.md](./04-scoring.md) | 3-tier scoring, validation gates, governance | During scoring/review |
| [05-operations.md](./05-operations.md) | Post-flight, session lifecycle, scripts | Before commit/save |
| [06-workflow-guard.md](./06-workflow-guard.md) | Guard dispatch, protected artifacts, mutating tools, audit | Before a tool or shell call |
| [07-state-machine-gates.md](./07-state-machine-gates.md) | States, transitions, evidence, scoring, agent map | Before a state transition |
| [08-enforcement-policies.md](./08-enforcement-policies.md) | C3/C4/C5/C6, cross-model review, sandbox, resilience | During orchestration design |
| [09-workflow-guard-improvement-plan.md](./09-workflow-guard-improvement-plan.md) | Findings, ideas, threat model, roadmap, test matrix | When changing guard or policy |
| [11-file-based-foundation.md](./11-file-based-foundation.md) | Revision CAS, transition journal, idempotency keys, rollout modes | Before changing transition or guard foundation code |


