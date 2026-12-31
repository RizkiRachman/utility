# Workflow Refactor Plan

**Goal:** cut mid-process failure rate and structural overhead. Every change ships in shadow/warn mode before enforcing. Baseline: [workflow-rules-flow-analysis.md](./workflow-rules-flow-analysis.md); policy disposition: [flexible-workflow-policy.md](./flexible-workflow-policy.md); model tiers: [model-tier-assignments.md](./model-tier-assignments.md).

## Target Flow (5 states, scoring as gate predicate)

```mermaid
flowchart TD
    S([Task]) --> B[Bootstrap: ONE script, ONE receipt]
    B --> P[PLAN - exit_requires declared at entry]
    P --> V1{phase-exit validator: score ≥70}
    V1 -- no, max 2 --> TF[targeted fix via missing_items] --> V1
    V1 -- yes --> BU[BUILD - only write state<br/>exit_requires: tests + ledger + spec coverage]
    BU --> V2{phase-exit validator}
    V2 -- no --> SF[scoped fixer] --> V2
    V2 -- yes --> RV[REVIEW cross-model<br/>exit_requires: verdicts agree + judge-backed]
    RV --> V3{phase-exit validator}
    V3 -- no --> FF[fix findings] --> RV
    V3 -- yes --> D[DONE: learner + humanizer + snapshot]
    V1 & V2 & V3 -- escalations --> ESC[ESCALATED: user decides]
    D --> N([→ INIT audited continuation])
```

## Changes (implementation order; R1 first — it is the observed root blocker)

### R7. Single-script bootstrap + operational fixes (FIRST — observed root cause)
One script performs identity → isolation → contract scaffold → receipts in the correct order, stamping all receipts internally. Sub-fixes, all observed live:
- `record-evidence.sh` must honor `WORKFLOW_SESSION_DIR` or the standard per-session envelope chain (currently resolves `<project_root>/session/contract.json`, i.e. `/opt/session/` inside the container) — **still open**
- All engine gate scripts (`record-evidence.sh`, `transition.sh`, …) must be in the **baked** `lean-ctx-config.toml` allowlist — agents cannot self-grant — **landed in #224** (record-evidence, unblock-session, continue-session, judge-coverage added)
- Envelope deletion must be recoverable: the controller should fail-with-message naming the bootstrap script when the scaffold is missing (currently: `unable to stamp governance.rules_sha256` — opaque, denies even the repair path) — **still open**
- Interim mitigation **landed in #224** (`rules.json flow_compliance 0.8.3`): `write_allowed_states: ["PLAN","EXECUTE","REVIEW"]` (revert to `["EXECUTE"]` after R7) and `policy_integrity: false` until the manifest-stamp catch-22 is fixed; the `interim_unblock` block records the revert condition (`R1+R7`)

### R1. Collapse checkpoint states into transition gates
Delete `PLAN_SCORED`, `EXECUTE_SCORED`, `REVIEW_SCORED`; scoring becomes a predicate on the surviving edges: `PLAN →(score≥70 + ledger:PASS)→ EXECUTE`, etc. Update `rules.json §state_machine.transitions`; reuse `phase_evidence` on surviving edges. Fixes #10; halves transitions per cycle; removes the docs-only-work-needs-scored-ledger dead end observed live.

### R2. Declare exit evidence at phase entry
Add `exit_requires: [...]` per phase in the contract; agent reads on entry; one phase-exit validator checks all evidence at once. Extend `contract.schema.json` first. Also document the `kind:value` evidence format at every `transition.sh` call site. Fixes #2.

### R3. Batch gates by phase; per-action guards only for the hard floor
Per-action preflights keep ONLY protected-path matching, audit integrity, secrets. State/receipt/evidence checks move to the phase-transition gate. Failure surface ~8 → ~3. **Size:** medium · **Risk:** medium (guard refactor).

### R4. Every denial is recoverable
All denials return `{missing, fix_command, recoverable}`. No denial may end in a retry trap. Examples observed: envelope-loss denial names no path; evidence-format denial names no format. **Size:** small · **Risk:** low. Fixes #7, #8.

### R5. Targeted score-failure handling
Tier-2 judge returns `missing_items[]` → scoped `@fixer` dispatch instead of full phase redo. Read `04-scoring.md` first. Note the observed tier1-only cap: without a judge run, a mechanically-scored 85 is verdict-capped to RETRY, blocking legitimate small tasks — consider formalizing the tier1_only human-override waiver (documented, capped at 75, coverage_pct=0). **Size:** small · **Risk:** low.

### R6. Idempotent steps
Persist deltas at phase exit, not only full snapshots; resume never redoes completed work. **Size:** small · **Risk:** low.

### R8. One channel per rule
Remove advisory text duplicating enforced behavior; each rule is instruction-only or gate-enforced, never both. **Size:** small · **Risk:** low.

## Change Dependency Graph (implementation order)

```mermaid
flowchart LR
    R7[R7 · single-script bootstrap<br/>+ record-evidence resolution<br/>+ recovery message] --> R4[R4 · recoverable denials<br/>missing · fix_command · recoverable]
    R7 --> R1[R1 · collapse *_SCORED<br/>into transition predicates]
    R1 --> R2[R2 · exit_requires at phase entry]
    R1 --> R3[R3 · batch gates by phase]
    R2 --> R4
    R2 --> R5[R5 · targeted fix via missing_items<br/>+ tier1_only waiver]
    R4 --> R5
    R1 --> R6[R6 · idempotent phase-exit steps]
    R4 --> R6
    R7 --> R8[R8 · one channel per rule]
    R3 --> R8
    R5 --> DONE([5-state target flow])

    subgraph landed[Landed in #224]
      L1[write_allowed_states widened]
      L2[policy_integrity false]
      L3[allowlist entries for gate scripts]
    end
    L3 -.-> R7
```

## Migration / Validation

1. Implement in shadow/warn mode; compare deny/allow decisions against current controller logs (`workflow-audit.jsonl`).
2. Verify guard.js ↔ controller parity at code level (currently docs-claimed only).
3. Extend `contract.schema.json` with `exit_requires` before R2 ships.
4. Mine `session/workflow-audit.jsonl`, `scores.jsonl`, post-mortems to re-rank the heat map with real frequencies.
5. Flip per-change to enforce only after a week of parity; revert `write_allowed_states` to `["EXECUTE"]` after R1+R7 land.

## Effort Sketch

| Change | Size | Risk |
|---|---|---|
| R7 bootstrap + ops fixes | Small | Low |
| R1 state collapse | Medium | Medium |
| R2 exit_requires | Small | Low |
| R3 gate batching | Medium | Medium |
| R4 recovery payloads | Small | Low |
| R5 targeted fixes + waiver | Small | Low |
| R6 idempotent steps | Small | Low |
| R8 channel dedup | Small | Low |
