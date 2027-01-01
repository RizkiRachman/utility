<!-- omit from toc -->

# Part D - Scoring & Governance

> Source of truth: plugins/opencode-workflow-guard/rules/rules.json §scoring
> See [doc/workflow/README.md](../workflow/README.md) for index.

This part defines how every delegation is scored across 3 tiers, what validation gates can block transitions, and the governance rules that constrain all agent behavior.

## D1. Scoring Pipeline

The scoring pipeline runs after every delegation (PLAN, EXECUTE, REVIEW phases). It produces a combined verdict that determines whether the state advances, retries, or blocks. The scoring pipeline is self-scored by orchestrator - no subagent is involved.

```
Tier 1 - Rule-Based Checks (tool calls, no LLM)
  Start at 100. Deduct:
  - Schema valid?          -15  (validate-contract.sh)
  - Permissions violated?  -40  (governance check)
  - Blast radius safe?     -40  if HIGH/CRITICAL (ctx_impact)
  - Writing order correct? -15  if wrong order per AGENTS.md
  - Over-engineering?      -15  if YAGNI violated (SIMPLICITY_001 rule)
  - Required fields?       -15  (envelope completeness)

  If subtotal < 70 → still run Tier 2 (combined formula applies)

Tier 2 - LLM-as-Judge (always runs if Tier 1 completes)
  Score 0-100:
  - Fulfills requirements?  0-40  (matches acceptance criteria)
  - Follows governance?     0-30  (compliance with agent.md §6 Non-Negotiable Rules)
  - Completeness?           0-20  (all tasks done, tests written)
  - Edge cases covered?     0-10  (nulls, errors, boundaries)

Tier 3 - Combined Verdict
  combined = (tier1_subtotal + tier2_judge.score) / 2  (rounded to nearest integer)
  ≥ 70  → PASS   → advance state
  50-69 → RETRY  → re-delegate with issues; max 3 attempts
  < 50  → BLOCKED → escalate to user
```


See `plugins/opencode-workflow-guard/rules/rules.json` §scoring for threshold values and rule configuration.

**Timeout enforcement**: The `scoring.timeout_ms` field in the contract envelope is enforced at runtime. If `metrics.elapsed_ms` exceeds `scoring.timeout_ms` during any phase, the system triggers a BLOCKED transition with issue `scoring_timeout`. Enforced by `scripts/validate-contract.sh` (check_timeout_enforcement) and `scripts/contract-enforcer.sh` (runtime enforcement).

## D2. Validation Gates (block_on)

These gates are enforced by `scripts/validate-contract.sh` (check_block_on reads `validation.block_on` and fails with exit 1 when a threshold is exceeded) and by the orchestrator's Verify loop (§5 in agent.md). Enforcement points per criterion:

| Criterion | Enforced by |
|---|---|
| Test failures > max_test_failures | `validate-contract.sh` check_block_on (exit 1) |
| Score drop > max_score_drop | Orchestrator Verify loop (no contract field carries the previous score - honor-system at orchestration level) |
| Compile errors > max_compile_errors | Orchestrator Verify loop (honor-system at orchestration level) |
| Code-reviewer verdict BLOCK | Orchestrator §5 Verify loop |
| Cross-model disagreement | `rules.json` §enforcement.cross_model_review.disagreement_policy → council arbitration |

If any gate triggers, the workflow enters BLOCKED regardless of score.

| Criterion | Threshold | Action |
|---|---|---|
| Test failures | > 3 | BLOCKED |
| Score drop (between phases) | > 30 points drop | BLOCKED - regression alert |
| Compile errors | > 1 | BLOCKED |
| Code-reviewer verdict | BLOCK (from quality-analyst or security-engineer) | BLOCKED |
| Cross-model disagreement | Reviewer models disagree (PASS vs BLOCK) | BLOCKED - arbitrated by council |
| Schema validation failure | Any failure | BLOCKED - -15 Tier 1 deduction |
| Blast radius HIGH/CRITICAL | Unacknowledged | BLOCKED - -40 Tier 1 deduction |

Source of truth: `plugins/opencode-workflow-guard/rules/rules.json` §scoring.validation_gates. All threshold values are configured there; modify that file, not this document.

## D3. Governance

Reference: `agent.md §6 (Non-Negotiable Rules)`

Governance rules all agents must follow:

- **Permission boundaries** - what each agent role may and may not do (e.g., read-only agents never write code)
- **Communication rules** - token efficiency, trade-off transparency, admission of unknowns
- **Escalation rules** - when to escalate to the orchestrator or user (BLOCKED state, confidence < 3/5, uncovered risk)
- **Quality gates** - minimum scoring thresholds (≥70), validation criteria per phase
- **Safety constraints** - never push to main/master, never force push, never edit without ctx_impact

Agents source their governance rules from agent.md §6 and rules.json at session start. The orchestrator enforces governance compliance during Tier 2 scoring (0-30 points). When adding a new agent, add governance rules to the agent's instruction file.

## Single source of truth for thresholds

`scripts/lib/score-threshold.sh` resolves both gates before any verdict is
stamped or validated. Precedence: `service_type_rules.<service_type>.score_threshold`
wins when the envelope declares a service type; otherwise
`scoring.thresholds.pass` is used; otherwise the hard fallback is 70. The
escalation floor comes from `scoring.thresholds.escalation`, else 50. Corrupt
or out-of-range values are ignored so a damaged rules file cannot widen a gate.

`validate-contract.sh` and `persist-contract.sh` both source this resolver, so
a score that passes persistence also passes validation. `persist-contract.sh`
honours `PERSIST_RULES_FILE` to resolve verdicts against an alternate rules
file (used by `governance/score-threshold.sh`). score-threshold also proves the
regression this replaced: a Core envelope with `score.combined=70` used to be
stamped PASS from a hardcoded literal while validation required 75; it is now
stamped RETRY consistently.

---

[workflow-shield]: https://img.shields.io/badge/Workflow-Orchestration-blue?style=for-the-badge
