# Workflow Rules-Flow Analysis

**Scope:** `workspace/agents/opencode/engine/` · Date: 2026-12-31
Companion: [refactor-plan.md](./refactor-plan.md) · [model-tier-assignments.md](./model-tier-assignments.md)

## Current Architecture

| Layer | Source | Enforced by |
|---|---|---|
| State machine | `rules/rules.json §state_machine` — INIT → PLAN → PLAN_SCORED → EXECUTE → EXECUTE_SCORED → REVIEW → REVIEW_SCORED → COMPLETE (+ BLOCKED) | `transition.sh` (sole writer of `contract.state`) |
| Phase behavior | `doc/workflow/01-02-*.md` + `agent.md` | Instructions (advisory) |
| Runtime gates | `rules.json §enforcement` | `workflow-controller.sh` + `guard.js` at 6 preflight events |
| Scoring | `rules.json §scoring` — PASS ≥70 / RETRY 50–69 / BLOCKED <50 | `auto-score.sh` + `loop-guard.sh`, ledgered in `scores.jsonl` |

Preflight events: `pre_shell`, `pre_tool_action`, `pre_delegation`, `pre_transition`, `pre_maintenance`, `pre_completion`. Each runs 8 common checks: load contract → schema validation (fail-closed) → state allowlist → receipts → policy-integrity hashes → protected-pattern match → terminal-state check → audit write (fail-closed).

## Block-Point Heat Map

| # | Block point | Failure mode | Severity |
|---|---|---|---|
| 1 | G0 bootstrap ordering | Missing receipt → all past-INIT denies | High |
| 2 | `pre_transition` evidence | Requirement discovered at deny-time; evidence kinds undocumented at call site | High |
| 3 | Score < 70 at `*_SCORED` | Retry = full phase redo | High |
| 4 | `pre_completion` checklist | Missing items found at the end | High |
| 5 | Cross-model disagreement | Auto-BLOCKED + council | Medium |
| 6 | ctx_impact HIGH | Mid-EXECUTE pause | Medium |
| 7 | Shell pattern false positives | Retry; engine gate scripts absent from shell allowlist | Low (allowlist entries landed in #224) |
| 8 | loop-guard identical hash | Retry trap | Low |
| 9 | BLOCKED 24h TTL advisory-only | Silent breach | Low |
| 10 | 3 checkpoint states | Structural overhead | Medium |

## Root Causes of Mid-Process Failure (observed live)

| Root cause | Mechanism |
|---|---|
| Gate stacking | ~8 checks × 6 events; any single failure kills the run mid-flight |
| Late evidence discovery | Exit requirements enforced at use-time, never declared at entry; `transition.sh` evidence requires `kind:value` format (default kinds `file,phase,ledger,manual`) — undocumented at the point of call |
| State over-granularity | `*_SCORED` = score, then immediately transition onward |
| Bootstrap ordering traps | `record-evidence.sh` resolves contract via `<project_root>/session/contract.json` regardless of `WORKFLOW_SESSION_DIR`; missing from shell allowlist by default (allowlist entries landed in #224); `WORKFLOW_SESSION_DIR` not honored (still open) |
| Envelope loss | Session folder deletion leaves audit chain unstampable; every write denied including repair |
| Retry loops | Denial without recovery path → variations → loop-guard → BLOCKED |

Live-reproduced in one session: bootstrap scaffold incomplete → stamp failure; manifest tamper false-positive; receipt resolved to `/opt/session/contract.json` instead of the per-session envelope; PLAN→EXECUTE denied without a scored ledger row even for docs-only work.

## Master Flow (current)

```mermaid
flowchart TD
    S([Task]) --> G1{identity?}
    G1 -- no --> X0[hard stop]
    G1 -- yes --> G2[isolation-guard + receipts]
    G2 --> G3[validate-contract]
    G3 -- fail --> X1[BLOCKED]
    G3 --> PLAN[PLAN: PM → analyst + DDD]
    PLAN --> T1[PLAN_SCORED + scoring ledger]
    T1 -- <70 --> R1[RETRY]
    T1 -- ≥70 --> SDD{spec gate}
    SDD --> T2[EXECUTE - only write state]
    T2 --> DEV[developer TDD + impact + shell gates]
    DEV --> LV[loop-validate] --> T3[EXECUTE_SCORED + scoring]
    T3 -- <70 --> R2[RETRY]
    T3 -- ≥70 --> T4[REVIEW: QA + security cross-model]
    T4 -- conflict --> ARB[BLOCKED → council]
    T4 --> T5[REVIEW_SCORED + scoring]
    T5 -- ≥70 judge-backed --> PC[pre_completion gate]
    PC --> T6[COMPLETE: learner + humanizer + snapshot]
    T1 & T3 & T5 -- <50 or 3 attempts --> BLK[ESCALATED to user]
```

## Coverage

- Full read: `rules.json` (967 L), `01-fundamentals.md`, `02-lifecycle.md` L1–120, controller structure + evidence/ledger functions
- Partial: lifecycle B2a+, per-agent files
- Open: guard.js↔controller parity, `04/05/07` docs + `contract.schema.json`, real-failure quantification from `workflow-audit.jsonl` / `scores.jsonl`
