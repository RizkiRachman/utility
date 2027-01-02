# Contract

Orchestration envelope definitions for the Workflow State Engine: schema, seed templates, and state log template.

<p>
  <img alt="files: 5 definitions" src="https://img.shields.io/badge/files-5%20definitions-0969DA">
  <img alt="schema: draft 2020-12" src="https://img.shields.io/badge/schema-draft%202020--12-2d3142">
  <img alt="state: version-controlled" src="https://img.shields.io/badge/state-version--controlled-1F883D">
</p>

**All files here are version-controlled definitions**: no runtime state.

## Table of Contents

1. [Files](#files)
2. [Envelope Sections](#envelope-sections)
3. [Example Envelope](#example-envelope)
4. [Validation](#validation)
5. [Sanctioned Write Lanes](#sanctioned-write-lanes)
6. [Recovery](#recovery)
7. [FAQ](#faq)
8. [Runtime Access](#runtime-access)

## Files

| File | Purpose |
|------|---------|
| `README.md` | This file: overview of the contract/ folder |
| `contract.schema.json` | JSON Schema (Draft 2020-12) validating the orchestration envelope |
| `contract.template.json` | Seed envelope with default values: agents use this as the base for new sessions via `lean-ctx ctx_knowledge` |
| `meta-contract.template.json` | Seed template for meta-contracts: tracks cross-service integration state for root-orchestrator orchestration |
| `state.template.md` | Template for session state tracking: copied to `session/state.md` on seed |

The live runtime contract lives at project-root `session/contract.json` (gitignored),
with `session/state.md` as its companion state log.
`/opt/engine/scripts/snapshot-contract.sh` seeds, validates, and archives these per session.

## Envelope Sections

The envelope (`contract.template.json`, version 0.8.0) has these sections:

| Section | Holds |
|---------|-------|
| `session` | Task id, session id, created/archived timestamps |
| `requirements` | Goal, acceptance criteria, constraints |
| `decisions` | Approved architecture, coding standard, rejected approaches, ADR log, DDD flag, confidence scores |
| `governance` | Active agent, mode, rules references, guidance, permissions (allowed/denied tools, read-only vs writeable fields) |
| `scope` | Included and excluded paths, boundary, parallel execution settings |
| `score` | Three tiers: rule checks, judge, combined verdict |
| `retry` | Attempt counter, verdict thresholds (seed values; effective thresholds resolve per service type at validation time via `scripts/lib/score-threshold.sh`), per-phase issues, escalation trace |
| `outputs` | Plan, code changes, test results, agent reports, debt ledger |
| `metrics` | Token cost, elapsed time, agents used, phases completed |
| `token_budget` | Session and phase token limits |
| `validation` | Block conditions (test failures, score drops, compile errors), phase gates |
| `lessons_learned`, `audit_log` | Cross-session learning and the append-only action history (read-only fields) |

## Example Envelope

Trimmed from `contract.template.json` (no secrets; see the template for every field):

```json
{
  "$schema": "../contract/contract.schema.json",
  "version": "0.8.0",
  "state": "INIT",
  "session": {
    "task_id": "",
    "session_id": "",
    "created_at": "",
    "archived_at": null
  },
  "requirements": {
    "goal": "",
    "acceptance_criteria": [],
    "constraints": []
  },
  "score": {
    "rules": { "pass": 0, "fail": 0, "deduction": 0, "subtotal": 0 },
    "judge": { "score": 0, "rationale": "", "missing_items": [] },
    "combined": 0,
    "verdict": "INIT"
  },
  "retry": {
    "attempt": 0,
    "max_attempts": 3,
    "score_threshold": 75,
    "escalation_threshold": 50
  },
  "lessons_learned": [],
  "audit_log": [],
  "contract_version": "0.8.0"
}
```

`retry.score_threshold` and `retry.escalation_threshold` are seed values from the template. Effective verdict thresholds resolve per service type at validation time via `scripts/lib/score-threshold.sh` (contract-declared service rule, else `rules.json` `scoring.thresholds`, else the 70/50 fallbacks).

## Validation

Validate any envelope file (run from the project root, `workspace/agents/opencode`):

```bash
bash engine/scripts/validate-contract.sh --file engine/plugins/opencode-workflow-guard/contract/contract.template.json --score
```

`--score` applies the three-tier rule checks and prints a verdict. The verdict resolves against the configured thresholds: below the escalation threshold blocks; at or above it but below the pass threshold retries; at or above the pass threshold passes. Effective values come from `scripts/lib/score-threshold.sh`.

## Sanctioned Write Lanes

State and field writes go through lanes, never through direct edits of `session/contract.json`:

| Change | Lane |
|---|---|
| `contract.state` | `scripts/transition.sh --to STATE --agent NAME --evidence ID`: the only sanctioned state mutation; validates the edge and evidence, writes atomically, appends the audit event |
| Other envelope fields | `scripts/persist-contract.sh --from-file --validate`: validated atomic persistence under the contract lock |
| Completion evidence | `scripts/record-evidence.sh`: sanctioned setter, atomic and audit-chained |
| Manual exit from `BLOCKED` | `scripts/unblock-session.sh --to STATE --reason TOKEN`: requires the host-only `WORKFLOW_OPERATOR_OVERRIDE=1` grant; the override is audited and consumed |
| Snapshot and archival | `scripts/snapshot-contract.sh` |

Scores are computed **before** the scored phase advances: the phase's ledger row must be PASS at or above the configured threshold for the `PLAN`, `EXECUTE`, and `REVIEW` transitions.

## Recovery

| Situation | Script |
|---|---|
| Envelope unparseable | `scripts/contract-recover.sh`: break-glass restore from a verified snapshot; never auto-repairs |
| Envelope schema-invalid | `scripts/contract-restart.sh`: snapshot restore or template restart under `WORKFLOW_RESTART_LIMIT` |
| Failed scored phase | `scripts/retry-step.sh`: bounded one-state rollback |
| Automatic bounded repair | `scripts/envelope-auto-repair.sh` |

The operator runbook is section E8 of `doc/workflow/05-operations.md`.

## FAQ

**Are the thresholds in the template authoritative?**
No. They are seeds; `scripts/lib/score-threshold.sh` resolves the effective values at validation time.

**Where does the live envelope live?**
Project-root `session/contract.json` (gitignored), seeded by `scripts/snapshot-contract.sh`; `session/state.md` is its companion state log.

## Runtime Access

The definitions live inside the workflow-guard plugin at
`plugins/opencode-workflow-guard/contract/` and are deployed to
`/opt/engine/plugins/opencode-workflow-guard/contract/`. Engine scripts resolve
them through the plugin facade (`api.sh` in the plugin root, wrapped by
`scripts/lib/plugin-assets.sh`) and its accessors `wf_contract_template` and
`wf_contract_schema`, not through a config symlink or a hardcoded plugin path.
