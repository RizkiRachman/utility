<!-- omit from toc -->
<a id="readme-top"></a>
# Workflow State Engine

Contract-driven state machine orchestration engine for AI agent workflows: 17 agents, 47 skills, gated scoring on every delegation.

Inventory is pinned: 47 skills are the `SKILL.md` manifests under `engine/skills/` (vendored plugin skills under `engine/plugins/` are third-party content, not counted); 17 agents are the instruction files in `engine/agents/`; 5 MCP servers are the `.mcp.servers` keys in `config/opencode.json`. `docs/doc-hygiene.sh` keeps README, tree, and config in agreement.

<p>
  <img alt="states: 5 + BLOCKED" src="https://img.shields.io/badge/states-5%20%2B%20BLOCKED-0969DA">
  <img alt="agents: 17" src="https://img.shields.io/badge/agents-17-8250DF">
  <img alt="skills: 47" src="https://img.shields.io/badge/skills-47-1F883D">
  <img alt="gate: configured threshold" src="https://img.shields.io/badge/gate-configured%20threshold-BF8700">
</p>

Agent work is easy to run and hard to trust: outputs drift, decisions vanish, and a confident answer ships unchecked. The engine routes every request through a contract state machine with hard gates, keeps reasoning persistent in one task-namespaced session envelope plus a knowledge store, and stays efficient through a lean baked surface with explicit token budgets.

One container ships OpenCode, lean-ctx, five registered MCP servers (codebase-memory-mcp, context7, fetch, lean-ctx, workflow-guard), the vendored Firecrawl and cbmcp plugins, the workflow-guard plugin, 47 skills, and deny-first workflow enforcement. The workflow-guard plugin owns the contract templates, schema, state machine rules, and a small bash guard engine (`wf`) that answers `check`, `transition`, `score`, and `status`; engine scripts reach those assets through plugin accessors (`wf_contract_template`, `wf_rules_file`, `wf_rules_dir`, `wf_reason_codes`), never by hardcoded plugin paths. There is no first-boot assembly step and no runtime package fetch, so the first boot is fully operational. The codebase-memory-mcp server is a baked binary that indexes repositories into a local SQLite code graph for structural search, call tracing, and blast-radius analysis; agents get usage rules from [`config/cbmcp-usage.md`](config/cbmcp-usage.md). The canonical instruction file is [`agent.md`](agent.md), loaded as `instructions[0]` by every agent.

Storage and workflow are separate concerns. Git stores source, but the workflow assumes no VCS: services arrive with their own patterns, users prepare their own repositories, and they instruct the agent in plain terms. `sandbox/` is the user playground, and any forge works, or none. The state machine, scoring thresholds and script inventory below are the operating contract.

## Design principles

- **Predictable.** Same inputs produce the same transitions; gates fail loudly instead of degrading silently.
- **Persistent reasoning.** One task-namespaced envelope key carries decisions across sessions; a single-writer finalizer keeps it consistent.
- **Efficient.** Baked and offline-first, with budget visibility instead of hidden retries.
- **Forge-agnostic.** Runs with GitLab, GitHub, another forge, or none; with Git or without it.

<p align="right">(<a href="#readme-top">back to top</a>)</p>

## Table of Contents

1. [Design principles](#design-principles)
2. [About The Engine](#about-the-engine)
   - [Built With](#built-with)
3. [Quick Start](#quick-start)
4. [Getting Started](#getting-started)
   - [Prerequisites](#prerequisites)
   - [Build](#build)
   - [Configure](#configure)
   - [Run](#run)
   - [Verify](#verify)
5. [State Machine](#state-machine)
6. [Scoring Pipeline](#scoring-pipeline)
7. [Agents](#agents)
8. [Scripts](#scripts)
9. [Architecture](#architecture)
10. [Workflow](#workflow)
11. [Where State Lives](#where-state-lives)
12. [Roadmap](#roadmap)
13. [FAQ](#faq)
14. [Troubleshooting](#troubleshooting)
15. [Contributing](#contributing)
16. [License](#license)
17. [Acknowledgments](#acknowledgments)

<p align="right">(<a href="#readme-top">back to top</a>)</p>

## About The Engine

This is a reusable orchestration toolkit for AI coding agents. The state machine and scoring sections below are the operating contract; reference docs beyond this README:

| Resource | Content |
|---|---|
| [`/opt/engine/doc/end-to-end-workflow.md`](/opt/engine/doc/end-to-end-workflow.md) | End-to-end agent guide: bootstrap to COMPLETE, every step and gate |
| [`/opt/engine/doc/workflow.md`](/opt/engine/doc/workflow.md) + [`doc/workflow/`](/opt/engine/doc/workflow/README.md) | Canonical state machine, gates, validation rules (5 parts) |
| [`/opt/engine/doc/health-check.md`](/opt/engine/doc/health-check.md) | Health check dimensions and wiring |
| [`/opt/engine/doc/project.md`](/opt/engine/doc/project.md) | Project vision, scope, constraints |
| [`/opt/engine/doc/service-rules-thresholds.md`](/opt/engine/doc/service-rules-thresholds.md) | Service rules and thresholds |
| [`/opt/engine/doc/skill-conventions.md`](/opt/engine/doc/skill-conventions.md) | Skill packaging conventions |
| [`/opt/engine/plugins/opencode-workflow-guard/contract/README.md`](/opt/engine/plugins/opencode-workflow-guard/contract/README.md) | Envelope schema reference |
| [`/opt/engine/usage/lean-ctx.md`](/opt/engine/usage/lean-ctx.md), [`/opt/engine/usage/context7.md`](/opt/engine/usage/context7.md), [`/opt/engine/usage/opencode.md`](/opt/engine/usage/opencode.md) | Tool usage guides |
| [`/opt/engine/plugins/opencode-workflow-guard/rules/rules.json`](/opt/engine/plugins/opencode-workflow-guard/rules/rules.json) | State machine transitions, scoring thresholds, cross-model review |

### Built With

This project is a documentation and configuration toolkit for AI agents. It uses:

- [OpenCode](https://www.npmjs.com/package/@opencode/cli): AI agent platform (`@opencode/cli`, npm `anomalyco/opencode`)
- [lean-ctx](https://github.com/yvgude/lean-ctx): compressed context management + code intelligence

<p align="right">(<a href="#readme-top">back to top</a>)</p>

## Quick Start

Engine-level tasks: run the check suite from the project root (`workspace/agents/opencode`):

```bash
bash engine/scripts/health-check.sh             # full suite, 6 dimensions
bash engine/scripts/check-cross-references.sh   # link/ID integrity
bash engine/scripts/check-doc-style.sh          # doc style gate
bash engine/scripts/validate-toolkit.sh         # toolkit integrity
bash engine/scripts/validate-contract.sh --file engine/plugins/opencode-workflow-guard/contract/contract.template.json --score
```

Inside a running container the same scripts live at `/opt/engine/scripts/`. Session state is seeded with:

```bash
lean-ctx ctx_shell /opt/engine/scripts/snapshot-contract.sh   # seed/refresh session/contract.json + state.md
```

<p align="right">(<a href="#readme-top">back to top</a>)</p>

## Getting Started

The engine ships **inside the container image**: the Dockerfile copies `engine/` to `/opt/engine/` and exposes it in OpenCode's config directory (`~/.config/opencode/{agent.md,agents,commands,usage,doc}` are symlinks to `/opt/engine/*`; `~/.config/opencode/skills/` is a copy so runtime skill refreshes cannot mutate shipped docs). The contract and rules assets live with the workflow-guard plugin, which resolves them from its own directory.

### Prerequisites

- **Docker**: to build and run the image
- **OpenCode**: installed in the image (baked at build time)
- **lean-ctx**: compressed file reads, shell, knowledge persistence, session management; installed in the image

### Build

The Dockerfile bundles OpenCode, lean-ctx, and Context7, then copies the engine. It installs packages from the offline store in `pre-install/` (mounted as the `preinstall` build context), so pass that context explicitly:

```bash
docker build --build-context preinstall=./pre-install -t opencode:local .
```

`engine/` changes take effect on **rebuild**.

### Configure

Configuration is **not baked into the image**; it is bind-mounted read-only from `config/`:

```bash
# config/opencode.json is V2-native; edit in place, or start from the template:
cp engine/opencode.json.template config/opencode.json
# Edit config/opencode.json, set models/providers; API keys come from compose env
```

Mount it at `~/.config/opencode/opencode.json` when running. Config changes take effect on **restart**.

### Run

```bash
docker run --rm -it \
  -e OPENCODE_API_KEY="<key>" \
  -v "$PWD/config/opencode.json":/home/node/.config/opencode/opencode.json:ro \
  -p 4096:4096 \
  opencode:local
```

The entrypoint configures auth (writes `OPENCODE_API_KEY` to `auth.json`, then unsets it), runs an MCP readiness preflight, optionally runs engine boot checks, then probes launch forms in order: `opencode serve --hostname 0.0.0.0 --port 4096` → fallback `opencode web --hostname 0.0.0.0 --port 4096` → fallback bare `opencode serve`.

Under compose, the host binding is `127.0.0.1:4096 → container 4096` (loopback only).

### Verify

```bash
# Toolkit integrity (symlinks, contract integrity, agent consistency, cross-references)
lean-ctx ctx_shell /opt/engine/scripts/validate-toolkit.sh

# Verify MCP servers
lean-ctx ctx_shell /opt/engine/scripts/check-mcp.sh

# Load orchestration envelope
lean-ctx ctx_knowledge recall --key "orchestration-contract:<task_id>" --mode exact
```

<p align="right">(<a href="#readme-top">back to top</a>)</p>

## State Machine

Diagrams follow one standard: Mermaid blocks inside markdown, one diagram per concept, no binary images.

```mermaid
stateDiagram-v2
    [*] --> INIT
    INIT --> PLAN
    PLAN --> EXECUTE
    EXECUTE --> REVIEW
    REVIEW --> COMPLETE
    COMPLETE --> [*]
    EXECUTE --> BLOCKED
    REVIEW --> BLOCKED
    BLOCKED --> [*]
```

Any state can escalate to `BLOCKED` when a combined score lands below the configured escalation threshold or retries are exhausted (max configured attempts). `BLOCKED` exits to user intervention, then retries with guidance. Effective thresholds resolve per service type via `plugins/opencode-workflow-guard/lib/score-threshold.sh`: contract-declared service rule, else `rules.json` `scoring.thresholds`, else the 70/50 fallbacks.

| Transition | Gate | Condition |
|-----------|------|-----------|
| INIT → PLAN | Session created | Always |
| PLAN → EXECUTE | Plan accepted | Score ≥ configured pass threshold |
| EXECUTE → REVIEW | Code review | Score ≥ configured pass threshold |
| REVIEW → COMPLETE | All gates pass | Score ≥ configured pass threshold |
| Any → BLOCKED | Escalation | Score < escalation threshold or retry ≥ max attempts |

<p align="right">(<a href="#readme-top">back to top</a>)</p>

## Scoring Pipeline

Three-tier scoring runs after every delegation:

| Tier | Method | Deduction / Range |
|------|--------|-------------------|
| 1 | Rule-based checks (start 100) | Schema -15, permissions -40, blast radius -40, writing order -15, required fields -15, loop gate -15 |
| 2 | LLM-as-judge | Requirements 0-40, governance 0-30, completeness 0-20, edge cases 0-10 |
| 3 | **Combined verdict** | **score ≥ pass threshold: PASS** · below pass: RETRY (max configured attempts) · below escalation threshold: BLOCKED |

Scores are computed **before** the scored phase advances: the phase's ledger row must be PASS and meet the configured threshold for the `PLAN`, `EXECUTE`, and `REVIEW` transitions. `plugins/opencode-workflow-guard/lib/score-threshold.sh` is the single resolver for the effective values.

<p align="right">(<a href="#readme-top">back to top</a>)</p>

## Agents

17 instruction files under [`agents/`](/opt/engine/agents/orchestrator.md). The build tier plans and writes code on the executor tier (`sumopod/glm-5.3-flash`); quality and security reviews run on the light tier (`sumopod/glm-5.3-flash`), a different model than the executor; explorer and librarian also run the light tier; everything else runs the default tier (`sumopod/glm-5.3-flash`). Model IDs are pinned in [`models.json`](models.json). No agent audits its own output.

| Agent | Role | Model | Access |
|---|---|---|---|
| [`orchestrator`](/opt/engine/agents/orchestrator.md) | Scrum lead: delegates, scores, drives the state machine | sumopod/glm-5.3-flash | read/write |
| [`build`](/opt/engine/agents/build.md) | Restricted bootstrap entrypoint: no tools, hands every request to the orchestrator | sumopod/glm-5.3-flash | none (delegates) |
| [`design-orchestrator`](/opt/engine/agents/design-orchestrator.md) | UI/UX specialist orchestrator, 4-layer design pipeline | sumopod/glm-5.3-flash | read/write |
| [`product-manager`](/opt/engine/agents/product-manager.md) | Requirements + GWT acceptance criteria | sumopod/glm-5.3-flash | read-only |
| [`system-analyst`](/opt/engine/agents/system-analyst.md) | Impact analysis, specs, implementation plans | sumopod/glm-5.3-flash | read-only |
| [`software-architect`](/opt/engine/agents/software-architect.md) | Architecture trade-offs, tech-debt assessment | sumopod/glm-5.3-flash | read-only |
| [`developer`](/opt/engine/agents/developer.md) | Implements the plan, writes tests alongside code | sumopod/glm-5.3-flash | read/write |
| [`devops-engineer`](/opt/engine/agents/devops-engineer.md) | CI/CD, containerization, deploy, migrations, observability | sumopod/glm-5.3-flash | read/write |
| [`fixer`](/opt/engine/agents/fixer.md) | Bounded, scoped fixes for well-defined tasks | sumopod/glm-5.3-flash | read/write |
| [`quality-analyst`](/opt/engine/agents/quality-analyst.md) | Independent 5-axis quality review | sumopod/glm-5.3-flash | read-only |
| [`security-engineer`](/opt/engine/agents/security-engineer.md) | Security review: threat model, vulns, secrets | sumopod/glm-5.3-flash | read-only |
| [`scrum-master`](/opt/engine/agents/scrum-master.md) | Process owner: guards contract and state machine, unblocks BLOCKED | sumopod/glm-5.3-flash | read-only |
| [`learner`](/opt/engine/agents/learner.md) | Post-execution retro: extract and persist lessons | sumopod/glm-5.3-flash | read-only |
| [`explorer`](/opt/engine/agents/explorer.md) | Fast codebase search and unknown discovery | sumopod/glm-5.3-flash | read-only |
| [`librarian`](/opt/engine/agents/librarian.md) | External docs and library research | sumopod/glm-5.3-flash | read-only |
| [`council`](/opt/engine/agents/council.md) | Multi-model consensus and cross-model arbitration | sumopod/glm-5.3-flash (multi-model dispatch) | read-only |
| [`observer`](/opt/engine/agents/observer.md) | Visual analysis: images, PDFs, diagrams | sumopod/glm-5.3-flash | read-only |
**Cross-model review**: the build tier (`build`, @system-analyst, @developer, @fixer on `sumopod/glm-5.3-flash`) never shares a model with its reviewers (@quality-analyst, @security-engineer on `sumopod/glm-5.3-flash`). Conflicting verdicts escalate to `BLOCKED`, arbitrated by @council. If a reviewer falls back onto the executor model, set `governance.cross_model_degraded` and cap the verdict at RETRY (`rules.json → enforcement.cross_model_review.degraded_mode`).

<p align="right">(<a href="#readme-top">back to top</a>)</p>

## Scripts

Automation and validation under [`scripts/`](/opt/engine/scripts/), grouped by purpose. Guard-owned scripts are implemented in the workflow-guard plugin (`plugins/opencode-workflow-guard/scripts/`); the `engine/scripts/<name>.sh` files are thin shims that locate the plugin through `scripts/lib/plugin-assets.sh` and exec the implementation, so the table below stays the stable public entrypoints:

| Group | Script | Purpose |
|---|---|---|
| Contract and session | `/opt/engine/scripts/snapshot-contract.sh` | Envelope snapshot and archival |
| Contract and session | `/opt/engine/scripts/persist-contract.sh` | Atomic envelope persistence |
| Contract and session | `/opt/engine/scripts/auto-persist.sh` | Automated contract persistence |
| Contract and session | `/opt/engine/scripts/contract-migrate.sh` | Schema version migration |
| Contract and session | `/opt/engine/scripts/contract-recover.sh` | Break-glass restore of an unparseable envelope from a verified snapshot; never auto-repairs |
| Contract and session | `/opt/engine/scripts/contract-restart.sh` | Last-line recovery for a schema-invalid envelope: snapshot restore or template restart under a restart limit |
| Contract and session | `/opt/engine/scripts/envelope-auto-repair.sh` | Automatic, bounded, audited envelope repair |
| Contract and session | `/opt/engine/scripts/retry-step.sh` | Bounded one-state rollback for a failed scored phase |
| Contract and session | `/opt/engine/scripts/self-repair.sh` | Self-repair for corrupt contracts |
| Contract and session | `/opt/engine/scripts/contract-enforcer.sh` | Contract rule enforcement |
| Contract and session | `/opt/engine/scripts/state-guard.sh` | Agent state guard verification |
| Contract and session | `/opt/engine/scripts/session-lock.sh` | Session locking |
| Contract and session | `/opt/engine/scripts/archive-sessions.sh` | Days-based session cleanup (dry-run/restore) |
| Scoring and metrics | `/opt/engine/scripts/validate-contract.sh` | Contract JSON validation (+ `--score`) |
| Scoring and metrics | `/opt/engine/scripts/auto-score.sh` | Automated 3-tier scoring |
| Scoring and metrics | `/opt/engine/scripts/judge-coverage.sh` | Independent-judge coverage from the scores ledger; malformed rows are never judge-backed |
| Scoring and metrics | `/opt/engine/scripts/failure-loop.sh` | Typed failure-loop strategy selection (RETRY_WITH_GUIDANCE, CHANGE_APPROACH, ESCALATE, BLOCKED) |
| Scoring and metrics | `/opt/engine/scripts/metrics-aggregator.sh` | Score and cost metrics aggregation |
| Scoring and metrics | `/opt/engine/scripts/trend-analyzer.sh` | Score trend analysis |
| Scoring and metrics | `/opt/engine/scripts/post-mortem.sh` | Post-mortem reports |
| Scoring and metrics | `/opt/engine/scripts/decision-journal.sh` | Decision log |
| Quality gates | `/opt/engine/scripts/health-check.sh` | 6-dimension health verification |
| Quality gates | `/opt/engine/scripts/validate-toolkit.sh` | Full toolkit integrity check |
| Quality gates | `/opt/engine/scripts/check-cross-references.sh` | 10-check link/ID integrity linter |
| Quality gates | `/opt/engine/scripts/check-doc-style.sh` | Doc style gate (em/en dashes, AI vocabulary, placeholders) |
| Quality gates | `/opt/engine/scripts/check-conventions.sh` | Architecture convention checking |
| Quality gates | `/opt/engine/scripts/check-plugins.sh` | V2 plugin-path rule (rejects `file://`-to-file) |
| Quality gates | `/opt/engine/scripts/check-mcp.sh` | MCP server verification |
| Quality gates | `/opt/engine/scripts/check-writing-order.sh` | Writing order enforcement |
| Quality gates | `/opt/engine/scripts/check-architecture-drift.sh` | Architecture drift detection |
| Quality gates | `/opt/engine/scripts/detect-architecture-patterns.sh` | Architecture pattern detection |
| Quality gates | `/opt/engine/scripts/sdd-gate.sh` | SDD spec gate enforcement |
| Quality gates | `/opt/engine/scripts/loop-validate.sh` | In-loop executor done-gate: JSON parse + `bash -n` sweep + cross-refs; mirrors CI locally before REVIEW |
| Workflow guard | `/opt/engine/scripts/transition.sh` | The only sanctioned way to mutate `contract.state`: lock, validate edge and evidence, atomic write, audit |
| Workflow guard | `/opt/engine/scripts/checkpoint.sh` | C4 checkpoint protocol: emits a directive before each delegation |
| Workflow guard | `/opt/engine/scripts/record-evidence.sh` | Sanctioned setter for completion-evidence fields (atomic, lock-held, audit-chained) |
| Workflow guard | `/opt/engine/scripts/unblock-session.sh` | Host-authorized, audited recovery from `BLOCKED`; requires `WORKFLOW_OPERATOR_OVERRIDE=1` |
| Workflow guard | `/opt/engine/scripts/workflow-controller.sh` | Central WorkflowPolicy boundary: protected artifacts, state gates, lanes, break-glass, hash-chained audit |
| Workflow guard | `/opt/engine/plugins/opencode-workflow-guard/lib/guard-matcher.sh` | Canonical shell and path matcher; mirrored by `plugins/opencode-workflow-guard/guard.js` |
| Workflow guard | `/opt/engine/scripts/eval-tasks/guard/hardening-corpus.sh` | Guard regression gate: bash/JS parity corpus, controller, scoring, lane and resilience checks |
| Boot and runtime | `/opt/engine/scripts/boot/engine-check.sh` | Boot-time engine validation |
| Boot and runtime | `/opt/engine/scripts/boot/mcp-check.sh` | Boot-time MCP readiness probe |
| Boot and runtime | `/opt/engine/scripts/mcp-health.sh` | MCP health probes |
| Boot and runtime | `/opt/engine/scripts/mcp-retry.sh` | MCP retry logic |
| Boot and runtime | `/opt/engine/scripts/timeout-watchdog.sh` | Timeout watchdog |
| Boot and runtime | `/opt/engine/scripts/self-healing-retry.sh` | Self-healing retry loop |
| Boot and runtime | `/opt/engine/scripts/uncertainty-router.sh` | Uncertainty routing |
| Boot and runtime | `/opt/engine/scripts/prototype-mode.sh` | Prototype mode |
| Boot and runtime | `/opt/engine/scripts/scheduled-runner.sh` | Scheduled tasks (drift-detect daily) |
| Boot and runtime | `setup.sh` | Bootstrap: config symlinks, MCP + plugin checks (no rules symlink: the plugin owns its assets) |
| Drift and coordination | `/opt/engine/scripts/drift-detect.sh` | Knowledge vs file drift detection |
| Drift and coordination | `/opt/engine/scripts/detect-parallel-conflicts.sh` | Parallel shard conflict detection |
| Drift and coordination | `/opt/engine/scripts/verify-knowledge.sh` | Knowledge persistence verification |
| Support | `/opt/engine/scripts/gen-skills-manifest.sh` | Bakes the skills manifest at image build (name, description, path per skill) |
| Support | `/opt/engine/scripts/state-machine.ts` | TypeScript reference implementation of the state machine |
| Support | `/opt/engine/scripts/normalize-doc-paths.py` | Normalizes deployed doc paths |
| Support | `scripts/lib/` | Engine entrypoints: `plugin-assets.sh` locator plus forwarding shims; implementations live in the workflow-guard plugin `lib/` |

<p align="right">(<a href="#readme-top">back to top</a>)</p>

## Architecture

The engine source lives under `engine/` and is copied to `/opt/engine/` at container build. Edit here, then rebuild to deploy.

```text
engine/
├── agent.md               ← Orchestrator instructions (instructions[0])
├── agents/                ← 17 agent instruction files
├── skills/                ← 47 engine-owned skill directories (SKILL.md + optional package.json); plugin-bundled CLI skills register at runtime and are not counted
├── skills.json            ← build artifact: shipped-skills manifest, generated by /opt/engine/scripts/gen-skills-manifest.sh
├── commands/              ← Slash commands (impeccable)
├── usage/                 ← Tool usage guides (lean-ctx, context7, opencode)
├── doc/                   ← Workflow, project, and health-check docs
├── plugins/               ← vendored first-party plugins (firecrawl, cbmcp, workflow-guard)
│   └── opencode-workflow-guard/  ← guard engine (`wf` + `src/` + `action/`), `api.sh` accessors, `scripts/` guard entrypoints, `contract/` templates + schema, `rules/` state machine
├── scripts/               ← automation & validation scripts (see table above)
├── templates/             ← judge-prompt.md
├── .githooks/             ← pre-commit hook (bash -n sweep + cross-references + doc style)
├── opencode.json.template ← Config template (V2-native shape)
├── package.json           ← Engine metadata
└── setup.sh               ← Bootstrap (config symlinks, MCP + plugin checks)
```

<p align="right">(<a href="#readme-top">back to top</a>)</p>

## Workflow

### Orchestration Flow

Every task follows this sequence:

| Phase | Agent | Gate |
|-------|-------|------|
| **Refine** | @product-manager | Intent → GWT acceptance criteria, scope + non-goals |
| **Discuss** | Orchestrator (5-lens check) | Requirements clarified |
| **Plan** | @system-analyst (+ @software-architect review) | Impact analysis + plan produced |
| **Spec** (gate) | @system-analyst | GWT-format specs, DDD review |
| **Execute** | @developer (+ @devops-engineer, @fixer) | Implementation + tests |
| **Review** | @quality-analyst + @security-engineer (cross-model) | Code quality, security, DevOps |
| **Process** | @scrum-master | Transitions legal, DoD met, unblock BLOCKED |
| **Verify** | Quality gates | Validated JSON, conventions check |
| **Ship** | Orchestrator (+ @learner) | Post-flight protocol, lessons captured |

The definition of done for each phase is enforced by the gates in the table above and by the scoring thresholds in `/opt/engine/plugins/opencode-workflow-guard/rules/rules.json`; the full rules are documented in [`/opt/engine/doc/workflow.md`](/opt/engine/doc/workflow.md). Retrieval is advisory across these phases: agents may consult the codebase-memory-mcp graph for domain context, project conventions, and pre-implementation discovery, verifying hits against the source before relying on them; it is deliberately not a scoring gate.

```mermaid
flowchart TD
    O["orchestrator<br/>delegates, scores, owns state"]
    PL["plan: @product-manager, @system-analyst<br/>GWT criteria, impact, spec gate"]
    DEV["execute: @developer, @fixer, @devops-engineer<br/>tests + loop-validate done-gate"]
    RV{"review: @quality-analyst + @security-engineer<br/>independent model, score >= pass threshold?"}
    CO["@council<br/>verdict arbitration"]
    LR["ship: @learner lessons<br/>verify-knowledge gate"]
    BL["BLOCKED<br/>user intervention"]
    O --> PL --> DEV --> RV
    RV -->|"pass"| LR
    RV -->|"conflict"| CO
    CO -->|"arbitrated"| RV
    RV -->|"below escalation threshold<br/>or retries exhausted"| BL
```

### Frugality Ladder

Before writing **any** code, run the ladder:

```text
1. Does this need to exist?       → skip it (YAGNI)
2. Standard library does it?      → use it
3. Native platform feature?       → use it
4. Already-installed dependency?  → use it
5. Can this be one line?          → one line
6. Only then: minimum code that works
```

### Key Commands

```bash
# Load/save session state
lean-ctx ctx_session save
lean-ctx ctx_session load

# Persist decisions
lean-ctx ctx_knowledge remember key <key> value <value>

# Check blast radius before editing (see /opt/engine/usage/lean-ctx.md)
```

<p align="right">(<a href="#readme-top">back to top</a>)</p>

## Where State Lives

The engine itself is stateless. Live runtime state lives in the **project-root** `session/` directory. Compose mounts the project at `/home/node/workspace`, so that folder *is* the container's global session:

- `session/contract.json`: live orchestration envelope, seeded from [`/opt/engine/plugins/opencode-workflow-guard/contract/contract.template.json`](/opt/engine/plugins/opencode-workflow-guard/contract/contract.template.json)
- `session/state.md`: append-only state log; `state.example.md` is the tracked example
- `session/archive/`: timestamped snapshots

> **LOCAL-ONLY:** `session/`, `.session/` and everything inside them are runtime state. NEVER `git add`, commit, or push them (gitignored; history grows unbounded). Archive historical state logs to `.session/` instead.

> **Path-jail note:** `/home/node/workspace` is the mounted sandbox root, not a project to index. The entrypoint exports it as `OPENCODE_WORKSPACE`; session bootstrap creates one private folder beneath it and returns `sandbox_dir`. After a clone is selected, pass that clone's absolute path as `path` to project-scoped lean-ctx calls. Workflow envelopes remain under the per-session `session/` root.

Initialize or refresh session state with:

```bash
lean-ctx ctx_shell /opt/engine/scripts/snapshot-contract.sh          # Seed/refresh session/contract.json + state.md
```

### Sandbox (Playground)

The mounted `OPENCODE_WORKSPACE` is already the sandbox root. After `get_session_id`, the workflow hook automatically runs `session-isolation-guard.sh` to verify or create one folder per OpenCode session ID directly beneath it (`<workspace>/<session-id>`); child sessions nest below their parent. `workflow_session_status` reports the private `sandbox_dir`. Keep clones, builds, and scratch files there, separate from workflow contracts. Never add another `sandbox/` component or invoke the bootstrap script manually from a shell.

- The bootstrap records a `.session-owner` marker and refuses identity mismatches; the workflow guard blocks access to the shared root and other session folders.
- Only `README.md`, `.gitignore`, and `.gitkeep` are tracked in the mounted workspace; session folders are gitignored.
- Policy: `rules.json → enforcement.sandbox` (200 MB and 7-day TTL, ports 4100-4999 on `127.0.0.1`).
- After selecting or cloning the project, pass its absolute path as `path` to project-scoped lean-ctx tools. Do not scan `/home/node/workspace` or another shared parent; stop after a denied or unbound project call instead of retrying it.
- Promote anything durable to its project folder before COMPLETE.

<p align="right">(<a href="#readme-top">back to top</a>)</p>

## Roadmap

- [x] Core state machine (5 forward-flow states + BLOCKED)
- [x] Standalone workflow-guard plugin: bash guard engine (`wf` + `src/` + `action/`), plugin-owned contract and rules assets, accessor facade (`api.sh`) for the engine
- [x] Three-tier scoring pipeline
- [x] 17 specialized agent instructions (scrum team)
- [x] Skill packaging (47 engine-owned SKILL.md directories; `package.json` where a skill needs deps; plugin-bundled CLI skills register at runtime and are not counted)
- [x] Cross-reference linting (scripts/check-cross-references.sh: 10-check link/ID integrity + context-standards + access-policy checks, wired into health-check lens-4, validate-toolkit.sh, pre-commit hook, CI)
- [x] Doc style gate (scripts/check-doc-style.sh: mechanical em/en dash, AI vocabulary, and placeholder checks on shipped docs, wired into health-check --check docs, validate-toolkit.sh, pre-commit hook, CI)
- [x] Project-context standards layer (skills/context-standards: load target-project context/*.md rules before edits, wired into agent.md Execute step, developer.md, quality-analyst.md, cross-reference check 7)
- [x] Mandatory lean-ctx access policy (identical Access policy line in all agents/*.md, access-layer rule in agent.md, enforced by cross-reference check 8)
- [x] V2 plugin-path rule (scripts/check-plugins.sh: rejects `file://`-to-file entries, wired into setup.sh, validate-toolkit.sh, engine boot checks)
- [x] MCP verification script (scripts/check-mcp.sh)
- [x] Template configuration (opencode.json.template: V2-native shape)
- [x] Architecture convention checking (scripts/check-conventions.sh: agent paths, JSON schema, forbidden patterns, state.md sync)
- [x] Toolkit integrity validation (scripts/validate-toolkit.sh: symlinks, contract integrity, agent consistency, cross-references)
- [x] Session archival (scripts/archive-sessions.sh: days-based cleanup with dry-run/restore)
- [x] JSON Schema enforcement (plugins/opencode-workflow-guard/contract/contract.schema.json: Draft 2020-12, $defs, numeric constraints, valid states)
- [x] CI validation workflow (repository-root .github/workflows/validate.yml: JSON validity, `bash -n` sweep, cross-references, doc style gate, contract scoring, non-blocking conventions)
- [x] Multi-model council consensus for high-stakes decisions
- [x] Parallel shard execution with conflict reconciliation
- [x] Automated contract persistence (scripts/auto-persist.sh)
- [x] Automated 3-tier scoring pipeline (scripts/auto-score.sh)
- [x] Agent state guard verification (scripts/state-guard.sh)
- [x] Self-repair for corrupt contracts (scripts/self-repair.sh)
- [x] Knowledge vs file drift detection (scripts/drift-detect.sh)
- [x] SDD spec gate enforcement (scripts/sdd-gate.sh)
- [x] Knowledge persistence verification (scripts/verify-knowledge.sh)
- [x] Cross-session learning feedback loop (agents/orchestrator.md, /opt/engine/agents/learner.md)
- [x] Code graph MCP server (codebase-memory-mcp baked binary; stdio; SQLite graph; usage guide at config/cbmcp-usage.md)
- [x] Atomic file-lock release and RACE_TOLERANCE_PCT contention tolerance (plugins/opencode-workflow-guard/lib/common.sh, eval controller-integration/portable-locking)
- [x] Session-scoped sandbox (project-root `sandbox/`, one folder per session, gitignored contents, `enforcement.sandbox` policy)
- [ ] Skill registry publishing

<p align="right">(<a href="#readme-top">back to top</a>)</p>

## FAQ

**Why is the UI loopback-only?**
Compose publishes host `127.0.0.1:4096` → container 4096, so the UI never exposes beyond loopback. Inside the container OpenCode always binds 4096.

**Why were the custom plugins removed?**
They target the V1 plugin API, and V2 rejects their `file://<file>` entries (`configured plugin path must be a directory`); they never loaded. They are dropped until ported to the `@opencode/plugin` V2 API; `/opt/engine/scripts/check-plugins.sh` now enforces the no-`file`-to-`file` rule at setup, toolkit validation, and engine boot.

**How do I add a skill?**
Create a directory under `engine/skills/` containing a `SKILL.md` with frontmatter (`name`, `description`) and rebuild the image; the image copies `skills/` into the OpenCode config directory and the skill is picked up automatically. Add a `package.json` only if the skill needs dependency metadata (28 of the current 47 have one). Conventions: [`/opt/engine/doc/skill-conventions.md`](/opt/engine/doc/skill-conventions.md).

**Where do project pattern standards live?**
In the target project, not here. A `context/` directory at the project root with `*.md` files is discovered and loaded via `/skill context-standards` before edits, and review verifies the files were applied. The engine itself ships no style defaults.

**Where does the code graph fit in the engine?**
As an advisory discovery layer over indexed repositories, wired via the baked codebase-memory-mcp server and the agent-facing config instructions (`engine/config/cbmcp-usage.md`). Agents consult it for conventions and unfamiliar-area discovery, then verify hits against the source. It is deliberately not a scoring gate: forced retrieval on every step would anchor agents on possibly stale snippets.

**Why keep the fetch MCP when Firecrawl exists?**
Different tools. `fetch` is a keyless, single-page HTTP GET with no index; Firecrawl adds an indexed primary-source search (`firecrawl_developer_search`, also keyless) plus keyed scrape/crawl/map/alexandria through the vendored plugin and `firecrawl-cli`. `fetch` stays as the zero-dependency fallback for one-off pages.

**Why does `session/` live inside the project?**
Compose mounts the project at `/home/node/workspace`, making project-root `session/` the container's global session directory. `session/contract.json` is seeded from [`/opt/engine/plugins/opencode-workflow-guard/contract/contract.template.json`](/opt/engine/plugins/opencode-workflow-guard/contract/contract.template.json). See [Where State Lives](#where-state-lives).

**Where do I put scratch files?**
`sandbox/<session-slug>/` at the project root, never `/tmp` and never a repo path. The folder is tracked so the convention is visible, its contents are gitignored, and the rules live in the project-root `sandbox/README.md`. See [Sandbox (Playground)](#sandbox-playground).

**What breaks without `pre-install/`?**
The Dockerfile installs apt/pip/npm/git packages from the store mounted as the `preinstall` build context. With an empty or missing store, installs fall back to the network, which fails in offline/air-gapped environments. Run the preinstall compose service first.

<p align="right">(<a href="#readme-top">back to top</a>)</p>

## Troubleshooting

| Symptom | Cause | Fix |
|---------|-------|-----|
| Container crash-loops at boot | `OPENCODE_API_KEY` missing while `OPENCODE_AUTH_REQUIRED=true`; entrypoint exits 1 | Export a real key before `up`; or set `OPENCODE_AUTH_REQUIRED=false` for keyless testing |
| `MCP FAIL <name>` (executable `<bin>` not found) at boot | The server's `command` in `config/opencode.json` points at a binary not installed in the image | Fix the command or add the package to the Dockerfile. The four built-in servers (lean-ctx, context7, fetch, codebase-memory-mcp) exit 1 by default (`MCP_CHECK_BUILTIN_STRICT=true`); non-built-in servers, including workflow-guard, only warn unless `MCP_CHECK_STRICT=true` |
| `get_session_id` or `workflow_session_status` missing from tools | The workflow plugin or fallback MCP server was registered after the session started | Run `/reload` in the TUI (or restart the service/session) |
| `skills manifest count N != M skill dirs` at boot | `engine/skills.json` was baked from a different skill set than the one shipped in `/opt/engine/skills` | Regenerate it with `/opt/engine/scripts/gen-skills-manifest.sh` and rebuild; the image build runs the generator automatically |
| Preinstall service finishes instantly, skips everything | Store already populated; repeat runs skip anything present | Expected behavior, not a bug |
| Wrong-architecture build failures | `pre-install/` store tarballs match `OPENCODE_ARCH` (default `arm64`) | Override `OPENCODE_ARCH` (e.g. `x64`) and re-run the preinstall service for that arch |
| `firecrawl_developer_search` refused on VPN, proxy, or cloud networks | Keyless developer search can be blocked on some networks | Set `FIRECRAWL_API_KEY` in the environment, or connect a key via `/connect` in the TUI |
| Every `firecrawl_alexandria` run asks for confirmation | By design: the config permission sets `effect: ask` for alexandria | Confirm per run, or change the permission to `allow` in `config/opencode.json` if your policy allows |

<p align="right">(<a href="#readme-top">back to top</a>)</p>

## Contributing

The engine is developed in place in [The Agent Foundry](https://github.com/RizkiRachman/utility) repository; `engine/` changes deploy on image rebuild.

Gates that apply to every change:

1. The repository-root `.github/workflows/validate.yml` runs on push and pull request (JSON validity, `bash -n`, cross-references, doc style, contract score, non-blocking conventions)
2. `engine/.githooks/pre-commit` gates each commit (enable: `git config core.hooksPath engine/.githooks`)
3. The PR template structures the description

Before handing off any change, run:

```bash
bash engine/scripts/validate-toolkit.sh
```

<p align="right">(<a href="#readme-top">back to top</a>)</p>

## License

Internal workflow tooling. No license file ships with the repository; contents are proprietary and for internal use.

<p align="right">(<a href="#readme-top">back to top</a>)</p>

## Acknowledgments

- [Best-README-Template](https://github.com/othneildrew/Best-README-Template) by [@othneildrew](https://github.com/othneildrew): README structure
- [Img Shields](https://shields.io): badge generation

<p align="right">(<a href="#readme-top">back to top</a>)</p>
