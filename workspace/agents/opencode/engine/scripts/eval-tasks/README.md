# Eval Tasks

Fixed, deterministic evaluation tasks for the workflow-state engine (R2-15): each task is a thin wrapper around an existing quality gate so the same checks that ship code also measure it.

<p>
  <img alt="tasks: 57" src="https://img.shields.io/badge/tasks-57-0969DA">
  <img alt="groups: 7 needs" src="https://img.shields.io/badge/groups-7%20needs-2d3142">
  <img alt="mode: read-only" src="https://img.shields.io/badge/mode-read--only-1F883D">
</p>

Run the full set before a release and read the results next to the month-over-month trend in `session/eval-report.md` (produced by `metrics-aggregator.sh --mode monthly` from the `auto-score.sh` JSONL ledger).

## Table of Contents

1. [Quick Start](#quick-start)
2. [Tasks](#tasks)
3. [Contract envelope](#contract-envelope)
4. [Workflow and transitions](#workflow-and-transitions)
5. [Guard and policy](#guard-and-policy)
6. [Session and sandbox layout](#session-and-sandbox-layout)
7. [Scoring, telemetry, and evidence](#scoring-telemetry-and-evidence)
8. [Platform and install](#platform-and-install)
9. [Documentation and cross-references](#documentation-and-cross-references)
10. [FAQ](#faq)

## Quick Start

```bash
for t in engine/scripts/eval-tasks/*/*.sh; do bash "$t"; done
```

Exit 0 = pass, non-zero = fail. Tasks are read-only over the working tree and safe to run from CI or the maintenance scheduler.

## Tasks

Each task lives in the folder for the need it guards.

### Contract envelope

| Task | Verifies | Underlying gate |
|---|---|---|
| `contract/deadlock-denials.sh` | Every contract failure path exposes an executable recovery command (D47) | controller failure paths|
| `contract/persistence.sh` | Contract CLI values, lock cleanup, and validated atomic staging | `persist-contract.sh`|
| `contract/portable-locking.sh` | Contract writers share an exclusive, bounded-wait directory lock | `common.sh` + persistence writers|
| `contract/recovery-target-alignment.sh` | Bounded recovery repairs the preflight-resolved PLAN envelope, not a healthy cwd decoy | `workflow-controller.sh` + `contract-restart.sh`|
| `contract/recovery.sh` | Unparseable envelope recovery, bounded restart admission, restart cap, BLOCKED no-rewind | controller + recovery scripts|
| `contract/restart.sh` | Schema-invalid live-envelope recovery, snapshot restore, template restart, identity preservation, cap | `contract-restart.sh`|
| `contract/score-persist-recovery.sh` | Atomic score persistence and schema-valid snapshot selection | `auto-score.sh` + `contract-restart.sh`|
| `contract/self-heal-layout.sh` | Self-heal layout and session root isolation | `validate-contract.sh`|
| `contract/threshold-wording.sh` | Schema score descriptions stay literal-free; recovery runbook stays documented | `contract.schema.json` + `doc/workflow/05-operations.md`|
| `contract/validate-contract-template.sh` | Contract template validates at threshold | `/opt/engine/scripts/validate-contract.sh --score`|
| `contract/write-lock.sh` | Concurrent writers never tear the envelope | `lib/contract-lock.sh`|

### Workflow and transitions

| Task | Verifies | Underlying gate |
|---|---|---|
| `workflow/blocked-sla.sh` | BLOCKED TTL stamped on transition and enforced against rules | `blocked-sla.sh` + `transition.sh`|
| `workflow/controller-integration.sh` | Controller policy, request-bound delegation loops, evidence, completion, concurrency | `workflow-controller.sh` + `loop-guard.sh` + `transition.sh`|
| `workflow/enforcement-gates.sh` | Full schema gate, edge-specific evidence, BLOCKED manual exit, completion phases | `workflow-controller.sh` + `transition.sh`|
| `workflow/failure-loop.sh` | Typed failure-loop strategy matrix exercised end to end | `failure-loop.sh`|
| `workflow/foundation.sh` | File-based workflow-guard foundation: contract revision + CAS, transition journal, idempotency keys, rollout mode block, outcome vocabulary | transition/guard foundation|
| `workflow/merge-shards.sh` | Parallel shard merge: conflict abort, path safety, rollback | `merge-shards.sh`|
| `workflow/session-continuation.sh` | COMPLETE-to-INIT continuation resets task scope and preserves session identity | `transition.sh` + continuation contract state|
| `workflow/shard-recovery.sh` | Interruption rollback and journal-based recovery of shard merges | `merge-shards.sh`|
| `workflow/state-guard-cli.sh` | Missing values, unknown flags, and conflicting state selectors fail clearly | `state-guard.sh`|
| `workflow/transition-state-sync.sh` | Same-state retries are idempotent and contract state stays synchronized with state.md | `transition.sh` + `snapshot-contract.sh`|

### Guard and policy

| Task | Verifies | Underlying gate |
|---|---|---|
| `guard/audit-head-reason-codes.sh` | O(1) audit head file and reason-code data file; neither gates, verdicts stay identical | audit head + reason data|
| `guard/flow-policy.sh` | Shell, tool, transition, and maintenance preflights share delivery, receipt, policy, and state gates | `workflow-controller.sh` + `plugins/opencode-workflow-guard/guard.js`|
| `guard/hardening-corpus.sh` | Guard regression gate: bash/JS parity corpus, controller, scoring, lane and resilience checks | `workflow-controller.sh` + `plugins/opencode-workflow-guard/guard.js`|
| `guard/memory-write-path.sh` | Agent shells cannot use lean-ctx CLI write verbs; docs direct MCP tools | lean-ctx subcommand gate|
| `guard/path-allowlist.sh` | Slash-style protected patterns match at path segment boundaries; judge-coverage lane stays invocable | `lib/guard-matcher.sh`|
| `guard/retrieval-policy.sh` | Mutating MCP tools, artifact protection, recovery | `workflow-controller.sh` + `lib/guard-matcher.sh`|
| `guard/session-artifact-policy.sh` | Session artifact read/write split; envelope writes denied | policy-gated tools + shell policy|
| `guard/session-identity-tool.sh` | An agent resolves its own session identity via ctx.tool.transform | workflow-guard plugin tool|
| `guard/shell-policy.sh` | Shell writes to policy artifacts denied; ordinary writes phase-gated | `workflow-controller.sh`|

### Session and sandbox layout

| Task | Verifies | Underlying gate |
|---|---|---|
| `session/controller-session-dir.sh` | Hook/controller session-envelope resolution chain parity (G0) | `workflow-controller.sh` + guard hook|
| `session/envelope-autobootstrap.sh` | Guard creates a missing envelope on the first tool event without replacing live contract state | guard autobootstrap|
| `session/isolation-guard.sh` | G0 session-isolation guard: fresh init, idempotent rerun, parent/child contracts, orphan and unsanitized-id refusal | `session-isolation-guard.sh`|
| `session/layout-env.sh` | Container session layout env; strict-deny of session-artifact listings | entrypoint env + guard|
| `session/resolution-parity.sh` | Hook/controller parity without a runtime id; G0 task-id stamping | session resolution chain|
| `session/runtime-identity-isolation.sh` | Runtime identity publication and sibling-tab isolation | guard identity adoption|
| `session/sandbox-isolation.sh` ||

### Scoring, telemetry, and evidence

| Task | Verifies | Underlying gate |
|---|---|---|
| `governance/auto-persist-atomic.sh` | Same-directory staging and failed-stage rollback | `auto-persist.sh`|
| `governance/auto-persist-audit-concurrency.sh` | Contract audit detection and updates serialize with persistence | `auto-persist.sh`|
| `governance/auto-persist-cli.sh` | Missing values and unknown options fail with consistent CLI errors | `auto-persist.sh`|
| `governance/context-provenance.sh` | Context records carry source, commit, timestamp, evidence status | `context-provenance.sh`|
| `governance/judge-agreement.sh` | Labeled aggregation corpus: verdict math, false-pass/block, jitter stability (fixtures only, not real-judge agreement) | `fixtures/judge-labels.jsonl`|
| `governance/judge-coverage.sh` | Malformed ledger rows never count as judge evidence | `judge-coverage.sh`|
| `governance/learning-impact.sh` | Learning reuse recorded and reported across tasks | `learning-record.sh`|
| `governance/phase-telemetry.sh` | Aggregation excludes invalid stops; CLI validates inputs and tolerates clock rollback | `phase-telemetry.sh`|
| `governance/record-evidence.sh` | Sanctioned completion-evidence lane: required fields, derived coverage, atomic write, audit chain intact | `record-evidence.sh`|
| `governance/score-calibration.sh` | Verdict boundaries, tier1_only cap, permission signal handling | `auto-score.sh` thresholds + score corpus and audit fixture|
| `governance/score-threshold.sh` | PASS/escalation thresholds have one resolver; verdicts are stamped from it, not a literal | `lib/score-threshold.sh` + `persist-contract.sh`|
| `governance/telemetry-coverage.sh` | Required phases instrumented per task class | `phase-telemetry.sh`|

### Platform and install

| Task | Verifies | Underlying gate |
|---|---|---|
| `platform/installer-trust.sh` | No digest enforcement remains in the installer (trust-on-first-use) | installer + populate scripts|
| `platform/lean-ctx-allowlist.sh` | Structural policy of the baked lean-ctx shell allowlist at both baked paths | `config/lean-ctx-config.toml`|
| `platform/mcp-boot-degrade.sh` | Builtin retry and restart-loop breaker in the boot MCP check | `boot/mcp-check.sh`|
| `platform/plugin-registration.sh` | Guard plugin registration and deployed files verified | `check-plugin-registration.sh`|

### Documentation and cross-references

| Task | Verifies | Underlying gate |
|---|---|---|
| `docs/cross-references.sh` | All cross-references resolve | `/opt/engine/scripts/check-cross-references.sh`|
| `docs/doc-hygiene.sh` | No em dashes in engine markdown; advertised counts match tree/config | `grep` + `jq`|
| `docs/doc-style.sh` | Docs pass the style gate | `/opt/engine/scripts/check-doc-style.sh`|
| `docs/prompt-budget.sh` | Duplicate instruction text measured and gated; shared pointer required | `prompt-budget.sh` + `shared/protocol.md`|

## FAQ

**Do tasks mutate the working tree?**
No. Tasks are read-only over the working tree; fixtures live under `governance/fixtures/`.

**Can I run a single task?**
Yes: `bash engine/scripts/eval-tasks/docs/doc-hygiene.sh`. Exit 0 is pass.

**Where do results land?**
Next to the monthly trend in `session/eval-report.md`, built by `metrics-aggregator.sh --mode monthly` over the `auto-score.sh` JSONL ledger.
