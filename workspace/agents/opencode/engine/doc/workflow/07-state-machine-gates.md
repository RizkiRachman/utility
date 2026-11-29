<!-- omit from toc -->

# State Machine and Gate Reference

> Source: `rules/rules.json` v0.8.0.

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
| `BLOCKED` to `INIT`, `PLAN`, `EXECUTE` or `REVIEW` | User override | `manual` |
| `*_SCORED` back to the prior phase | Retry allowed, under 3 attempts | default |

Default evidence accepts `file`, `phase`, `ledger` or `manual`. `governance.user_override` must be set for a manual exit from BLOCKED. `blocked_ttl_hours` is 24. `COMPLETE` is terminal: the `*` to `BLOCKED` edge carries `except_states: ["COMPLETE"]` and `terminal_states: ["COMPLETE"]` is declared, so no edge leaves a completed session, including escalation. Follow-up work opens a new session.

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
