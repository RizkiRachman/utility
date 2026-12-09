<!-- omit from toc -->

# State Machine and Gate Reference

> Source: `/opt/engine/rules/rules.json` v0.8.0.

## 1. States

`INIT`, `PLAN`, `PLAN_SCORED`, `EXECUTE`, `EXECUTE_SCORED`, `REVIEW`, `REVIEW_SCORED`, `COMPLETE`, `BLOCKED`.

## 2. Transitions and evidence

| Edge | Requirement | Evidence kind |
|---|---|---|
| `INIT` to `PLAN` | Session created | default |
| `PLAN` to `PLAN_SCORED` | Plan produced | default |
| `PLAN_SCORED` to `EXECUTE` | Score at least 70 | `ledger` |
| `EXECUTE` to `EXECUTE_SCORED` | Implementation done | default |
| `EXECUTE_SCORED` to `REVIEW` | Score at least 70 | `ledger` |
| `REVIEW` to `REVIEW_SCORED` | Review done | default |
| `REVIEW_SCORED` to `COMPLETE` | Score at least 70 plus completion checks | `ledger` |
| any except `COMPLETE` to `BLOCKED` | Score below 50 or retries exhausted | default |
| `COMPLETE` to `INIT` | User-authorized continuation via `continue-session.sh` | `manual` |
| `BLOCKED` to `INIT`, `PLAN`, `EXECUTE` or `REVIEW` | User override | `manual` |
| `*_SCORED` back to the prior phase | Retry allowed, under 3 attempts | default |

Default evidence accepts `file`, `phase`, `ledger` or `manual`. `governance.user_override` must be set for a manual exit from BLOCKED. `blocked_ttl_hours` is 24. `COMPLETE` stays in `terminal_states`: the `*` to `BLOCKED` edge still carries `except_states: ["COMPLETE"]`, and every `COMPLETE` edge is denied except one audited exit. `scripts/continue-session.sh` is its sole sanctioned caller: it archives the completed task, truncates the live ledger, stamps `governance.user_override`, and calls `transition.sh --to INIT` with a compare-and-swap revision and an idempotency key. The controller allows that edge only with `manual` evidence, `user_override=true`, a verified unexpired learning record and an intact audit hash chain. All other completed-session edges and all mutating tools in `COMPLETE` remain denied.

## 3. Scoring gates

Tier 1 starts at 100 and subtracts per failed rule:

| Rule | Deduction |
|---|---|
| Schema invalid | 15 |
| Permissions violated | 40 |
| Blast radius HIGH or CRITICAL | 40 |
| Writing order wrong | 15 |
| Over-engineering | 15 |
| Required fields missing | 15 |

Tier 2 judge weights: requirements 40, governance 30, completeness 20, edge cases 10.

Combined score is the rounded mean of tier 1 and tier 2, capped at the tier 1 subtotal when that subtotal is below `tier1_floor` (70). A phase ledger row without a numeric `tier1` keeps the combined-only check for backward compatibility. PASS at 70 or above, RETRY from 50 to 69, BLOCKED below 50. Retries max 3 attempts, with a 6 attempt total cap.

## 4. Hard validation blocks

More than 3 test failures, more than 30 score drop, more than 1 compile error, unacknowledged HIGH blast radius, schema failure, or `governance.permissions_violated=true` force `BLOCKED` regardless of score.

Confidence is scored 1 to 5 at each decision point. Minimum 3 to proceed, escalate below 2.

## 5. Agent to state map

| State | Owner |
|---|---|
| `INIT` | product-manager |
| `PLAN` | system-analyst |
| `PLAN_SCORED` | orchestrator |
| `EXECUTE` | developer |
| `EXECUTE_SCORED` | orchestrator |
| `REVIEW` | quality-analyst |
| `REVIEW_SCORED` | orchestrator |
| `COMPLETE` | learner |
| `BLOCKED` | scrum-master |

A delegation to the wrong agent for the current state is a `BLOCKED` violation.

## 6. Sanctioned evidence setter

The `pre_completion` gate requires `governance.memory_bootstrap.at` and a `governance.judge_coverage.judge_backed` count of one or more, but `transition.sh` only resets `judge_coverage` on the audited `COMPLETE` to `INIT` continuation. Nothing sanctioned wrote the fields, so `COMPLETE` was unreachable without hand-editing the envelope. The sanctioned write path is `scripts/record-evidence.sh`: it resolves the contract through `lib/paths.sh` when no explicit file is given, validates arguments and JSON, runs the read-transform-rename sequence under the shared contract lock, and appends a hash-chained record to the workflow audit log so `audit_chain_ok` keeps holding. It works in `COMPLETE` state - the learner lane stamps the receipt after the transition without touching `contract.state`.

Never stamp these fields with a hand-rolled jq-plus-move pipeline. `session/` writes are controller-protected for agents, a bare pipeline bypasses the shared lock, can tear the envelope, and leaves no audit record. The same discipline as `contract.state` applies: every mutation flows through one sanctioned script.
