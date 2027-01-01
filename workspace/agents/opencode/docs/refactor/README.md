# Flexible workflow refactor — remaining hard-floor patch

The refactor lands in two parts because four of the files it changes are on the
workflow guard's hard floor (`WF_HARD_FLOOR_PATTERNS`, never overridable from a
guarded session): `engine/rules/rules.json`, `engine/scripts/workflow-controller.sh`,
`engine/scripts/record-evidence.sh`, `engine/plugins/opencode-workflow-guard/guard.js`.

Everything else ships in this PR: `scripts/bootstrap-session.sh`, `scripts/lib/session-chain.sh`,
`scripts/phase-exit.sh`, `contract.schema.json` + `contract.template.json` (`governance.exit_requires`),
the lean-ctx allowlist entries, `scripts/tests/test-refactor.sh`, and the CI step that runs it.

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
jq -e . engine/rules/rules.json >/dev/null
bash -n engine/scripts/workflow-controller.sh engine/scripts/record-evidence.sh
node --check engine/plugins/opencode-workflow-guard/guard.js
bash engine/scripts/tests/test-refactor.sh   # was 2 skipped, becomes 40 passed / 0 skipped
```

## What the spec changes

- `rules.json` — R1 canonical direct edges (`PLAN->EXECUTE`, `EXECUTE->REVIEW`,
  `REVIEW->COMPLETE`, `require_score: 70`) with matching `phase_evidence`; the
  `*_SCORED` edges stayed as `"deprecated": true` compatibility paths for one
  release and are now removed (the scored phase holds its own verdict); the 0.8.3
  `interim_unblock` block is retired (`write_allowed_states: ["EXECUTE"]`,
  `policy_integrity: true`); `enforcement.denial_payload` and
  `enforcement.exit_requires` are declared.
- `workflow-controller.sh` — `phase_score_threshold` accepts the collapsed edge
  and the deprecated checkpoint edge, preferring the legacy value when a harness
  tunes only one (keeps T15 green); `deny()` prints a second stderr line
  `WF_DENIAL: {code, missing, fix_command, recoverable}` after the unchanged
  `WorkflowPolicy[OP][CODE]: ...` line.
- `record-evidence.sh` — honors `WORKFLOW_SESSION_DIR` before falling back to the
  project session dir.
- `guard.js` — forwards the `WF_DENIAL` line into `PolicyError` when present.

Verified in a scratch checkout of `b03b76e` with the spec applied: `test-refactor`
40/0/0, `test-transitions` 5/0, `test-gate9f` 4/0, `test-governance` 10/0,
T15 33/0, T53 9/0, T34 23/0, T41 12/0, T5 48/0, T44 33/0. `T31` fails the same
6 cases on the unpatched tree (pre-existing).
