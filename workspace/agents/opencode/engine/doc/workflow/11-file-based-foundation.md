<!-- omit from toc -->

# File-Based Foundation

Status: landed in shadow mode. Everything here is additive: existing gates and the PR153 behavior stay green, and no commit or PR is implied by this document.

## What Landed

| Mechanism | Where | Behavior |
|---|---|---|
| Revision + CAS | `plugins/opencode-workflow-guard/contract/contract.template.json`, `scripts/transition.sh` | The template carries `"revision": 1`. Every transition reads the stored revision under the existing lock and writes `revision + 1` in the same jq update. `--expect-revision N` exits non-zero with `STALE_REVISION` when the stored revision differs, before any write. |
| Journal | `session/journal.jsonl` | One `intent` line before the contract write, one `commit` line after, both carrying `from`, `to`, `revision`, and the idempotency key when one was supplied. Best effort: a missing journal directory never fails a transition. |
| Idempotency | `scripts/transition.sh --idempotency-key KEY` | Before applying, the journal is checked for a committed line with the same key. Found: prints `ALREADY_APPLIED`, exits 0, writes nothing. No retries are added anywhere. |
| Recovery report | `scripts/transition.sh --recover` | Read-only: prints the last journal line and whether the contract revision matches it. |
| Outcome vocabulary | `scripts/lib/guard-matcher.sh` | Constants: `ALLOWED`, `DENIED`, `STALE_REVISION`, `ALREADY_APPLIED`, `LOCK_TIMEOUT`, `CONTROLLER_ERROR`, `SHADOW_DENY`. Vocabulary only; nothing branches on them yet. |
| Rollout modes | `plugins/opencode-workflow-guard/rules/rules.json` | `rollout.default_mode` is `shadow`; modes are `shadow`, `warn`, `enforce`. The controller stamps `mode` on audit records. |

## Shadow Semantics

- `mode` travels on audit records only. No allow or deny logic reads it.
- `--expect-revision` and `--idempotency-key` are optional. Callers that omit them get exactly the previous behavior.
- The journal is a plain JSONL file next to the contract. It has no enforcement role yet.
- Deny behavior, lock semantics, and the audit hash chain are unchanged.

## Regression Gate

`scripts/eval-tasks/workflow/foundation.sh` asserts the template revision field, the rollout block, the outcome constants, that a normal transition increments the revision, `STALE_REVISION` on mismatch with no write, `ALREADY_APPLIED` on a duplicate key with exactly one commit, journal intent and commit lines, the `--recover` report, and that a session without a journal still transitions.

## Deferred

- Journal enforcement: a commit without a matching intent line is not detected yet.
- OS protection: `journal.jsonl` and the revision field have no file-level write protection beyond the controller policy.
- DB migration: deferred. This foundation keeps state in files and introduces no database.
