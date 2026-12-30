# Eval Tasks

Fixed, deterministic evaluation tasks for the workflow-state engine (R2-15): each task is a thin wrapper around an existing quality gate so the same checks that ship code also measure it.

![eval tasks](https://img.shields.io/badge/tasks-T1--T55-0969DA)

Run the full set before a release and read the results next to the month-over-month trend in `session/eval-report.md` (produced by `metrics-aggregator.sh --mode monthly` from the `auto-score.sh` JSONL ledger).

## Table of Contents

1. [Quick Start](#quick-start)
2. [Tasks](#tasks)
3. [FAQ](#faq)

## Quick Start

```bash
for t in engine/scripts/eval-tasks/T*.sh; do bash "$t"; done
```

Exit 0 = pass, non-zero = fail. Tasks are read-only over the working tree and safe to run from CI or the maintenance scheduler.

## Tasks

| Task | Verifies | Underlying gate |
|---|---|---|
| T1-validate-contract.sh | Contract template validates at threshold | `/opt/engine/scripts/validate-contract.sh --score` |
| T2-cross-refs.sh | All cross-references resolve | `/opt/engine/scripts/check-cross-references.sh` |
| T3-doc-style.sh | Docs pass the style gate | `/opt/engine/scripts/check-doc-style.sh` |
| T4-score-calibration.sh | Verdict boundaries, tier1_only cap, permission signal handling | `auto-score.sh` thresholds + score corpus and audit fixture |
| T5-controller-integration.sh | Controller policy, request-bound delegation loops, evidence, completion, concurrency | `workflow-controller.sh` + `loop-guard.sh` + `transition.sh` |
| T6-judge-coverage.sh | Malformed ledger rows never count as judge evidence | `judge-coverage.sh` |
| T7-telemetry.sh | Aggregation excludes invalid stops; CLI validates inputs and tolerates clock rollback | `phase-telemetry.sh` |
| T8-context-provenance.sh | Context records carry source, commit, timestamp, evidence status | `context-provenance.sh` |
| T9-judge-agreement.sh | Labeled aggregation corpus: verdict math, false-pass/block, jitter stability (fixtures only, not real-judge agreement) | `fixtures/judge-labels.jsonl` |
| T10-blocked-sla.sh | BLOCKED TTL stamped on transition and enforced against rules | `blocked-sla.sh` + `transition.sh` |
| T11-merge-shards.sh | Parallel shard merge: conflict abort, path safety, rollback | `merge-shards.sh` |
| T12-shell-policy.sh | Shell writes to policy artifacts denied; ordinary writes phase-gated | `workflow-controller.sh` |
| T13-prompt-budget.sh | Duplicate instruction text measured and gated; shared pointer required | `prompt-budget.sh` + `shared/protocol.md` |
| T14-plugin-registration.sh | Guard plugin registration and deployed files verified | `check-plugin-registration.sh` |
| T15-enforcement-gates.sh | Full schema gate, edge-specific evidence, BLOCKED manual exit, completion phases | `workflow-controller.sh` + `transition.sh` |
| T16-shard-recovery.sh | Interruption rollback and journal-based recovery of shard merges | `merge-shards.sh` |
| T17-telemetry-coverage.sh | Required phases instrumented per task class | `phase-telemetry.sh` |
| T18-learning-impact.sh | Learning reuse recorded and reported across tasks | `learning-record.sh` |
| T19-failure-loop.sh | Typed failure-loop strategy matrix exercised end to end | `failure-loop.sh` |
| T20-doc-hygiene.sh | No em dashes in engine markdown; advertised counts match tree/config | `grep` + `jq` |
| T21-contract-persistence.sh | Contract CLI values, lock cleanup, and validated atomic staging | `persist-contract.sh` |
| T22-state-guard-cli.sh | Missing values, unknown flags, and conflicting state selectors fail clearly | `state-guard.sh` |
| T23-portable-contract-locking.sh | Contract writers share an exclusive, bounded-wait directory lock | `common.sh` + persistence writers |
| T24-auto-persist-atomic.sh | Same-directory staging and failed-stage rollback | `auto-persist.sh` |
| T25-auto-persist-cli.sh | Missing values and unknown options fail with consistent CLI errors | `auto-persist.sh` |
| T26-auto-persist-audit-concurrency.sh | Contract audit detection and updates serialize with persistence | `auto-persist.sh` |
| T27-retrieval-kg-policy.sh | Mutating MCP tools, artifact protection, recovery | `workflow-controller.sh` + `lib/guard-matcher.sh` |
| T28-digest-repin.sh | No digest enforcement remains in the installer (trust-on-first-use) | installer + populate scripts |
| T29-guard-hardening.sh | Guard regression gate: bash/JS parity corpus, controller, scoring, lane and resilience checks | `workflow-controller.sh` + `plugins/opencode-workflow-guard/guard.js` |
| T29-mcp-boot-degrade.sh | Builtin retry and restart-loop breaker in the boot MCP check | `boot/mcp-check.sh` |
| T30-foundation.sh | File-based workflow-guard foundation: contract revision + CAS, transition journal, idempotency keys, rollout mode block, outcome vocabulary | transition/guard foundation |
| T31-audit-head-reason-codes.sh | O(1) audit head file and reason-code data file; neither gates, verdicts stay identical | audit head + reason data |
| T32-session-isolation.sh | G0 session-isolation guard: fresh init, idempotent rerun, parent/child contracts, orphan and unsanitized-id refusal | `session-isolation-guard.sh` |
| T33-lean-ctx-allowlist.sh | Structural policy of the baked lean-ctx shell allowlist at both baked paths | `config/lean-ctx-config.toml` |
| T34-controller-session-dir.sh | Hook/controller session-envelope resolution chain parity (G0) | `workflow-controller.sh` + guard hook |
| T35-memory-write-path.sh | Agent shells cannot use lean-ctx CLI write verbs; docs direct MCP tools | lean-ctx subcommand gate |
| T36-session-artifact-policy.sh | Session artifact read/write split; envelope writes denied | policy-gated tools + shell policy |
| T37-get-session-id-tool.sh | An agent resolves its own session identity via ctx.tool.transform | workflow-guard plugin tool |
| T38-session-layout-env.sh | Container session layout env; strict-deny of session-artifact listings | entrypoint env + guard |
| T39-runtime-identity-isolation.sh | Runtime identity publication and sibling-tab isolation | guard identity adoption |
| T40-envelope-autobootstrap.sh | Guard creates a missing envelope on the first tool event without replacing live contract state | guard autobootstrap |
| T41-session-resolution-parity.sh | Hook/controller parity without a runtime id; G0 task-id stamping | session resolution chain |
| T42-contract-write-lock.sh | Concurrent writers never tear the envelope | `lib/contract-lock.sh` |
| T43-contract-recovery.sh | Unparseable envelope recovery, bounded restart admission, restart cap, BLOCKED no-rewind | controller + recovery scripts |
| T44-self-heal-layout.sh | Self-heal layout and session root isolation | `validate-contract.sh` |
| T45-contract-restart.sh | Schema-invalid live-envelope recovery, snapshot restore, template restart, identity preservation, cap | `contract-restart.sh` |
| T46-score-persist-recovery.sh | Atomic score persistence and schema-valid snapshot selection | `auto-score.sh` + `contract-restart.sh` |
| T47-no-deadlock-denials.sh | Every contract failure path exposes an executable recovery command (D47) | controller failure paths |
| T48-score-threshold-single-source.sh | PASS/escalation thresholds have one resolver; verdicts are stamped from it, not a literal | `lib/score-threshold.sh` + `persist-contract.sh` |
| T49-record-evidence.sh | Sanctioned completion-evidence lane: required fields, derived coverage, atomic write, audit chain intact | `record-evidence.sh` |
| T50-guard-path-allowlist.sh | Slash-style protected patterns match at path segment boundaries; judge-coverage lane stays invocable | `lib/guard-matcher.sh` |
| T51-threshold-wording.sh | Schema score descriptions stay literal-free; recovery runbook stays documented | `contract.schema.json` + `doc/workflow/05-operations.md` |
| T52-session-continuation.sh | COMPLETE-to-INIT continuation resets task scope and preserves session identity | `transition.sh` + continuation contract state |
| T53-flow-policy.sh | Shell, tool, transition, and maintenance preflights share delivery, receipt, policy, and state gates | `workflow-controller.sh` + `plugins/opencode-workflow-guard/guard.js` |
| T54-transition-state-sync.sh | Same-state retries are idempotent and contract state stays synchronized with state.md | `transition.sh` + `snapshot-contract.sh` |
| T55-recovery-target-alignment.sh | Bounded recovery repairs the preflight-resolved PLAN_SCORED envelope, not a healthy cwd decoy | `workflow-controller.sh` + `contract-restart.sh` |

> Number collision, kept: two `T29-*` files exist (`T29-guard-hardening.sh`, `T29-mcp-boot-degrade.sh`) and both run in the glob loop; they gate different hardening work.

## FAQ

**Do tasks mutate the working tree?**
No. Tasks are read-only over the working tree; fixtures live under `fixtures/`.

**Can I run a single task?**
Yes: `bash engine/scripts/eval-tasks/T20-doc-hygiene.sh`. Exit 0 is pass.

**Why does the table list two T29 rows?**
A number collision kept deliberately: one gates workflow-guard hardening, the other gates MCP boot degrade behavior.

**Where do results land?**
Next to the monthly trend in `session/eval-report.md`, built by `metrics-aggregator.sh --mode monthly` over the `auto-score.sh` JSONL ledger.

