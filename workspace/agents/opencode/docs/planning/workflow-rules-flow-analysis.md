# Workflow Rules-Flow Analysis

**Scope:** `workspace/agents/opencode/engine/` · Date: 2026-12-31
Companion: [refactor-plan.md](./refactor-plan.md) · [model-tier-assignments.md](./model-tier-assignments.md) · [flexible-workflow-policy.md](./flexible-workflow-policy.md)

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

## Detailed Flows (agent-facing)

These diagrams show what an agent actually hits, in order, for the mechanics that are easy to misread in prose.

### D1. State machine — transitions, evidence, score gates

```mermaid
stateDiagram-v2
    direction LR
    [*] --> INIT
    INIT --> PLAN: evidence file|phase|ledger|manual
    PLAN --> PLAN_SCORED: transition.sh
    PLAN_SCORED --> EXECUTE: score ≥ 70 · evidence ledger:PASS
    PLAN_SCORED --> PLAN: RETRY (score < 70)
    EXECUTE --> EXECUTE_SCORED: transition.sh
    EXECUTE_SCORED --> REVIEW: score ≥ 70 · evidence ledger:PASS
    EXECUTE_SCORED --> EXECUTE: RETRY (score < 70)
    REVIEW --> REVIEW_SCORED: transition.sh
    REVIEW_SCORED --> COMPLETE: score ≥ 70 · judge-backed · evidence ledger:PASS
    REVIEW_SCORED --> REVIEW: RETRY (score < 70)
    INIT --> BLOCKED: any state — score < 50 or attempt ≥ 3
    PLAN --> BLOCKED
    EXECUTE --> BLOCKED
    REVIEW --> BLOCKED
    BLOCKED --> INIT: manual: + governance.user_override=true
    BLOCKED --> PLAN: manual: + user_override
    BLOCKED --> EXECUTE: manual: + user_override
    BLOCKED --> REVIEW: manual: + user_override
    COMPLETE --> INIT: manual: + user_override + learning record
```

`transition.sh` is the only writer of `contract.state`; it validates the edge, the evidence kind (see `phase_evidence`), and the `require_score` gate through `workflow-controller.sh`, then appends to `workflow-audit.jsonl`.

### D2. Preflight gate chain — what runs on every mutating/delivery event

```mermaid
flowchart TD
    EV[event: pre_shell · pre_tool_action · pre_delegation · pre_transition · pre_maintenance · pre_completion]
    EV --> C1[load contract.json]
    C1 -->|missing| D0[deny: contract missing — fail closed]
    C1 --> C2[schema validation]
    C2 -->|invalid| D1[deny: state UNKNOWN — all operations denied]
    C2 --> C3[state allowlist: agent_states / write_allowed_states]
    C3 -->|not allowed| D2[deny: state gate — use transition.sh]
    C3 --> C4[receipts: session_bootstrap + memory_bootstrap]
    C4 -->|missing| D3[deny: bootstrap receipt required]
    C4 --> C5[policy integrity hashes]
    C5 -->|mismatch| D4[deny: manifest tamper / stamp failure]
    C5 --> C6[protected target + shell protected patterns]
    C6 -->|match| D5[deny: protected target / shell mutation]
    C6 --> C7[terminal state check]
    C7 -->|COMPLETE| D6[deny: session terminal]
    C7 --> OK[allow]
    OK --> A[audit write — fail-closed if it fails]
```

Any single deny stops the event; that is the gate-stacking cost recorded in the heat map (#1, #2).

### D3. G0 bootstrap sequence — the order the controller expects

```mermaid
sequenceDiagram
    participant A as Agent
    participant H as Host (OpenCode)
    participant G as session-isolation-guard.sh
    participant E as Envelope session/<id>/
    A->>H: get_session_id (MUST be first tool call)
    H->>G: first-tool hook
    G->>E: scaffold parent envelope first (if child), then session envelope
    G->>E: stamp session_bootstrap receipt
    A->>E: ctx_knowledge recall (orchestration envelope + lessons)
    A->>E: record-evidence.sh --memory-bootstrap → stamps memory_bootstrap
    A->>E: validate-contract.sh --score
    A->>E: transition.sh INIT → PLAN
    Note over A,E: any write or transition before both receipts → deny
```

Known traps (still open): `record-evidence.sh` resolves `<project_root>/session/contract.json` instead of the per-session envelope; an erased envelope leaves `governance.rules_sha256` unstampable so even the repair path denies.

### D4. Scoring pipeline — where a verdict comes from

```mermaid
flowchart LR
    OUT[agent output] --> T1[tier 1: rule deductions from 100<br/>schema -15 · permissions -40 · blast radius -40<br/>writing order -15 · over-engineering -15 · required fields -15]
    T1 --> F{tier1 < floor 70?}
    F -->|yes| CAP[verdict capped — cannot average into PASS]
    F -->|no| T2[tier 2: judge 0-100<br/>requirements 40 · governance 30 · completeness 20 · edge cases 10]
    T2 --> C[combined = (tier1 + judge) / 2]
    C --> V{combined}
    V -->|≥ 70| PASS[PASS]
    V -->|50–69| RETRY[RETRY → failure-loop.sh picks strategy]
    V -->|< 50| BLK[BLOCKED]
    PASS --> L[(scores.jsonl ledger row)]
    RETRY --> L
    BLK --> L
```

A tier1-only row (`tier1_only: true`, no judge run) is capped below PASS by default; that is the observed dead end for small docs tasks.

### D5. Write path — what an edit or shell mutation passes through

```mermaid
flowchart TD
    W[agent edit / ctx_patch / shell mutation] --> P{pre_tool_action or pre_shell}
    P --> S{current state in write_allowed_states?}
    S -->|no| X1[deny: shell mutation allowed only in ...]
    S -->|yes| T{target protected?<br/>contract.json · rules/ · .env · audit logs · scores.jsonl}
    T -->|yes| X2[deny: protected target — needs pre_policy_edit / transition.sh]
    T -->|no| OK[allow]
    OK --> AU[audit event written]
```

## Coverage

- Full read: `rules.json` (967 L), `01-fundamentals.md`, `02-lifecycle.md` L1–120, controller structure + evidence/ledger functions
- Partial: lifecycle B2a+, per-agent files
- Open: guard.js↔controller parity, `04/05/07` docs + `contract.schema.json`, real-failure quantification from `workflow-audit.jsonl` / `scores.jsonl`
