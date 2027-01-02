# Six-state migration: hard-floor patch

<p>
  <img alt="scope: workflow guard" src="https://img.shields.io/badge/scope-workflow%20guard-0969DA">
  <img alt="states: 6" src="https://img.shields.io/badge/states-6-2d3142">
  <img alt="status: historical spec" src="https://img.shields.io/badge/status-historical%20spec-f08a59">
</p>

## Table of Contents

1. [Apply on the host (unguarded shell, repo root)](#apply-on-the-host-unguarded-shell-repo-root)
2. [What the spec changes](#what-the-spec-changes)
3. [Rollback](#rollback)

The six-state machine (R1) and the three review gaps land as one patch spec
because every file they touch is on the workflow guard's hard floor
(`WF_HARD_FLOOR_PATTERNS`, never overridable from a guarded session):
`engine/plugins/opencode-workflow-guard/rules/rules.json`, `engine/scripts/workflow-controller.sh`,
`engine/scripts/auto-score.sh`, `engine/scripts/state-guard.sh`,
`engine/scripts/contract-enforcer.sh`, `engine/scripts/loop-guard.sh`,
`session/state.example.md`.

`contract.schema.json`, `agent.md` and the workflow docs already describe the
six states (`INIT, PLAN, EXECUTE, REVIEW, COMPLETE, BLOCKED`); this spec moves
the runtime rules and scripts onto the same machine.

## Apply on the host (unguarded shell, repo root)

```bash
python3 workspace/agents/opencode/engine/scripts/apply-patch.py \
  workspace/agents/opencode/docs/refactor/hard-floor-patch.spec.json --dry-run --diff
python3 workspace/agents/opencode/engine/scripts/apply-patch.py \
  workspace/agents/opencode/docs/refactor/hard-floor-patch.spec.json
```

Then verify:

```bash
cd workspace/agents/opencode
jq -e . engine/plugins/opencode-workflow-guard/rules/rules.json >/dev/null
jq -r '.state_machine.states | join(",")' engine/plugins/opencode-workflow-guard/rules/rules.json   # INIT,PLAN,EXECUTE,REVIEW,COMPLETE,BLOCKED
jq -r '.state_machine.transitions | length' engine/plugins/opencode-workflow-guard/rules/rules.json # 10
bash -n engine/scripts/workflow-controller.sh engine/scripts/auto-score.sh \
  engine/scripts/state-guard.sh engine/scripts/contract-enforcer.sh engine/scripts/loop-guard.sh
bash engine/scripts/check-cross-references.sh
bash engine/scripts/check-conventions.sh
```

## What the spec changes

### 1. Six states, ten transitions (`rules.json`)

`INIT → PLAN → EXECUTE → REVIEW → COMPLETE`, `* → BLOCKED`,
`BLOCKED → {INIT,PLAN,EXECUTE,REVIEW}`, `COMPLETE → INIT`. The three
`*_SCORED` checkpoint states are gone, together with their edges, their
`phase_evidence` rows, their `mutating_allowed_states` entries, their
`state_agent_map` / `phase_assignment` / `agent_states` entries. A RETRY now
re-scores the phase in place: the score gate lives on the exit edge
(`require_score: 70`), checked against the ledger by the controller.

Residue removed from the scripts: `phase_score_threshold` no longer prefers a
legacy `${phase}_SCORED` edge (it reads the phase's own exit edge only),
`resolve_evidence` uses `phase="$FROM"` instead of `phase="${FROM%_SCORED}"`,
`auto-score.sh validate_score_phase` derives the scoring phases from the
`require_score` edges instead of stripping `_SCORED`, and the state lists in
`state-guard.sh`, `contract-enforcer.sh` and `state.example.md` drop the
checkpoint states.

### 2. Honest `WF_POLICY_TAMPER` denial payload (`workflow-controller.sh`)

`denial_fix_command` had no `WF_POLICY_TAMPER` case, so a policy-tamper denial
advertised the generic `state-guard.sh --agent …` hint, and `denial_payload`
hardcoded `recoverable:true`. Both are now truthful: the tamper case prints a
host-action hint, and the payload carries `recoverable:false` for it.

### 3. Policy-manifest refresh on a rules change (`workflow-controller.sh`)

`policy_integrity` re-stamped `governance.rules_sha256` when `rules.json`
changed mid-session but never re-stamped `policy-manifest.json`, so a
legitimate engine update denied as `policy manifest tamper detected: <file>`
for the rest of the session. A rules-sha change now sets `refresh_manifest`,
which re-stamps the manifest through the existing first-use block and audits
`policy_manifest_refresh`.

### 4. Judge artifact without a host file write (`auto-score.sh`)

`--judge-file` required a readable regular file (`/dev/fd/*` from process
substitution was rejected), which deadlocked `PLAN → EXECUTE`: the judge
artifact could not be created in the one state where the gate needs it.
`--judge-file -` reads the artifact from stdin and `--judge-file 'inline:{...}'`
accepts it inline; both are materialized into a private temp file that is
removed on exit. A missing path still fails with a clear message.

### Test fixture

`eval-tasks/workflow/enforcement-gates.sh` no longer tunes the legacy
`PLAN_SCORED → EXECUTE` edge; it tunes `PLAN → EXECUTE` only, which is what the
six-state machine carries.

## Rollback

`git checkout -- workspace/agents/opencode/engine workspace/agents/opencode/session/state.example.md`
restores every patched file; the spec is additive and idempotent per op.
