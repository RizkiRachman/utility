# Scoped structural override (confirmation lane)

## Status

Host-only, default off. `WORKFLOW_CONFIRM_FEATURE=1` enables verification in
`workflow-controller.sh`; with the flag unset the protected-target deny path is
byte-identical to the prior engine. Enabling this lane changes a security
boundary and requires an independent review before a host turns it on. The
policy remains `rollout: shadow` in `rules.json`; the flag is a host decision,
not a rollout-mode flip.

## What it authorizes

Exactly three protected classes, and nothing else:

| Policy | Pattern | Target |
|--------|---------|--------|
| `structural_rules_dir` | `rules/` | engine rules directory |
| `structural_docs_adr` | `docs/adr/` | ADR documents |
| `structural_memos` | `memos/` | memo documents |

Unknown policy names fail closed. The registry lives in
`plugins/opencode-workflow-guard/lib/guard-matcher.sh` (`wf_scoped_policy_name_ok`,
`wf_scoped_policy_pattern`).

## Hard floor

The floor always beats an override. No token can authorize `.env*`,
`opencode.json`, `contract.json*`, workflow-evidence ledgers
(`workflow-audit.jsonl`, `tool-audit.jsonl`, `scores.jsonl`,
`user-confirmations.jsonl`, `loop-state.json`), session directories, manifest
scripts, the guard plugin directory, or the controller/matcher/confirm-lane
scripts itself. `wf_hard_floor_match` applies component-aware matching, so a
floor path cannot be smuggled in through a structural grant.

## Flow

1. An agent attempts a write to a structural protected target. The controller
   denies with `WF_CONFIRMATION_REQUIRED` and records the exact target, policy
   and reason in the chained `workflow-audit.jsonl`.
2. The agent asks the user with `question`. Agent-recorded confirmations are
   rejected; the ask must be the chained audit event.
3. The user, on the host, runs:

   ```
   scripts/user-confirm.sh --session <id> --target <exact-path> \
     --policy <structural_*> --agent <agent> --reason <text>
   ```

   The CLI validates the policy name, rejects floor targets, requires a prior
   ask event, and mints `WFC1_<session>_<token_id>_<nonce>`. Only the token goes
   to stdout; the ledger stores `sha256(nonce)`, never the raw nonce.
4. The agent retries the identical write with `--arg-token <token>`.
5. `confirm-lane.sh` verifies, all fail-closed: token shape, exact target and
   policy derived from the registry, agent and session match, nonce hash,
   intact ledger hash chain, a matching chained ask event, unexpired and
   unconsumed. It then consumes the token under the contract lock and emits a
   chained `WF_POLICY_SCOPED_OFF` audit event for the write.
6. Reuse, forgery, staleness, wrong target, wrong agent or a floor target are
   audited as `WF_HARD_FLOOR_DENY`; the attempt label is in the detail. The
   action re-asks without revealing which check failed.

One token authorizes one identical action. A different target, policy, agent
or session requires a fresh token and a fresh ask.

## Invariants

- Host mints; agents only present. No env var or agent shell can mint a token.
- Hard floor is never overridable.
- Unknown policies fail closed.
- Ledger and audit are hash-chained; consumption is one-shot under the shared
  contract lock.
- Flag unset means no behavior change anywhere in the runtime denial path.

## Verification

`test-enforce.sh` in the adoption workspace covers flag-off parity, missing
token, mint, valid allow, reuse denial and ledger chain. The portable harness
under `workspace/documentation/deployment/harness/` runs the same checks in CI.
