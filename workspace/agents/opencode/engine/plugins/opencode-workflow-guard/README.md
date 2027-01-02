# workflow-guard

OpenCode plugin and small bash engine that gates workflow state on every tool action.

<p>
  <img alt="engine: bash" src="https://img.shields.io/badge/engine-bash-4EAA25">
  <img alt="deps: jq only" src="https://img.shields.io/badge/deps-jq%20only-2d3142">
  <img alt="states: 5 + BLOCKED" src="https://img.shields.io/badge/states-5%20%2B%20BLOCKED-0969DA">
  <img alt="validate workflow" src="https://github.com/RizkiRachman/utility/actions/workflows/validate.yml/badge.svg">
</p>

The plugin owns the workflow gate: it decides whether a tool action is allowed in the current state, whether a state transition is legal, and whether a state has a passing score. The engine is plain bash with `jq`, one class per file, so it can be read by anyone who knows Java or shell. The plugin also owns the contract templates, schema, and state machine rules, and exposes them through accessors so engine scripts never build a path into the plugin by hand.

## Table of Contents

1. [Quick Start](#quick-start)
2. [Commands](#commands)
3. [Configuration](#configuration)
4. [Examples](#examples)
5. [Project Structure](#project-structure)
6. [Decision Rules](#decision-rules)
7. [Audit](#audit)
8. [Asset Accessors](#asset-accessors)
9. [Test](#test)

## Quick Start

```bash
# from the plugin directory
bash wf init --task-id my-task
bash wf check --tool write --target src/Main.java
bash wf score --state PLAN --data '{"tier1": {"subtotal": 85}}'
bash wf transition --to EXECUTE --agent orchestrator
bash wf status
```

Every command prints one JSON line. `check` and `transition` print a `GuardDecision` (`allow`, `code`, `message`, `fix`) and exit 1 on a deny.

The OpenCode hooks route through `index.js`; set `WORKFLOW_ENGINE=wf` to send the before-tool hook to `wf check` and leave everything else on the legacy `guard.js` path.

## Commands

| Command | Arguments | Returns |
|---|---|---|
| `wf init` | `--task-id ID` | Fresh `state.json` at the state directory |
| `wf check` | `--tool NAME --target VALUE` | `GuardDecision` for the proposed tool action |
| `wf transition` | `--to STATE --agent NAME [--override user] [--reason TEXT]` | `GuardDecision` for the requested edge |
| `wf score` | `--state STATE [--data JSON]` | Score result for that state's manifest checks |
| `wf status` | none | Current state, revision, and thresholds |

Deny codes: `WRONG_STATE`, `PROTECTED`, `NOT_READY`, `BAD_ARG`.

## Configuration

| Variable | Values | Default | Meaning |
|---|---|---|---|
| `WF_STATE_DIR` | path | `./session` | directory holding `state.json` and `audit.jsonl` |
| `WORKFLOW_MODE` | `enforce`, `shadow`, `off` | `enforce` | `shadow` allows and logs what would be denied, `off` allows everything |
| `WORKFLOW_AUDIT` | `all`, `deny`, `off` | `all` | `deny` logs only tool denials, `off` disables the log |
| `WORKFLOW_ENGINE` | `legacy`, `wf` | `legacy` | `wf` routes the plugin hook to `wf check`; anything else uses the legacy guard |

The engine switch is a host environment variable, so A/B runs use one setting rather than per-call flags or config edits.

## Examples

Gate a write while in `PLAN`:

```bash
$ bash wf check --tool write --target src/Main.java
{"allow":false,"code":"WRONG_STATE","message":"write actions are allowed only in EXECUTE (current: PLAN)","fix":"transition to EXECUTE after a PASS score"}
```

Leave a state once it scored:

```bash
$ bash wf score --state PLAN --data '{"tier1": {"subtotal": 85}}'
{"state":"PLAN","verdict":"PASS","combined":85,"threshold":70}
$ bash wf transition --to EXECUTE --agent orchestrator
{"allow":true,"code":"ALLOW","message":"PLAN -> EXECUTE accepted","fix":""}
```

Read the current state:

```bash
$ bash wf status
{"state":"EXECUTE","revision":3,"threshold":70,"blocked":false}
```

## Project Structure

```text
opencode-workflow-guard/
├── wf                          entry point (one subcommand per command/)
├── api.sh                      facade: sources src/api/PluginApi.sh and exports WF_HOME
├── guard.js, index.js          OpenCode plugin hooks (legacy path stays selectable)
├── mcp-session-status.js       workflow_session_status MCP server
├── state.template.json         shape of session/state.json
├── contract/                   seed templates, JSON Schema, state log template
├── rules/                      single policy manifest: rules.json (states, edges, protected paths), schema, reason codes
├── scripts/                    guard-owned entrypoints (workflow-controller, transition, scoring, isolation, envelopes)
├── lib/                        shared shell libraries (common, paths, plugin-root, contract-lock, guard-matcher, ...)
├── src/enum/                   DecisionCode, WorkflowStateName
├── src/dto/                    CheckRequest, GuardDecision, TransitionRequest, ScoreRequest
├── src/model/                  Score, WorkflowState
├── src/data/                   StateRepository, RulesRepository, ManifestRepository, AuditRepository
├── src/service/                GuardService, TransitionService, ScoreService, StatusService
├── src/util/                   JsonUtil, PathUtil, ShellUtil
├── src/command/                one file per wf subcommand
├── src/api/                    PluginApi.sh accessors
├── action/<state>/manifest.json    the checks that score that state
├── action/<state>/checks/*.sh      stdin {"state":..,"data":..} -> stdout {"pass":..,"score":..,"issues":[]}
├── action/common/checkResult.sh    helper used by every check
└── test/run-tests.sh           regression suite (bash + jq only)
```

`src/` is state-agnostic. `action/` holds the per-state policy and never touches files. The engine never encodes a workflow state; the `action/` manifests do. Policy (states, edges, write states, protected paths, threshold) is read from `rules/rules.json`, the same manifest the controller and `guard.js` use; path and shell verdicts delegate to `lib/guard-matcher.sh`, so both engines share one matcher.

## Decision Rules

- Reads are always allowed.
- Writes are allowed only in the states listed in `writeStates` (default `EXECUTE`).
- Protected paths are denied in every state.
- Leaving a state needs that state's score to be `PASS` (`combined >= threshold`, default 70).
- `BLOCKED -> INIT` needs `--override user`.
- An audit write failure never changes a decision.

## Audit

`session/audit.jsonl` is one append-only file, one JSON object per line. Each row carries a `type` of `workflow` or `tool`. Writing it is a side channel: when the file cannot be written the decision is unchanged. The file is meant to be read on the host, not by the agent.

## Asset Accessors

Engine scripts resolve the plugin assets through `api.sh` (wrapped by `engine/scripts/lib/plugin-assets.sh`):

| Accessor | Returns |
|---|---|
| `wf_contract_template` | path to `contract/contract.template.json` |
| `wf_contract_schema` | path to `contract/contract.schema.json` |
| `wf_contract_dir` | path to the plugin `contract/` directory |
| `wf_contract_state_template` | path to `contract/state.template.md` |
| `wf_contract_meta_template` | path to `contract/meta-contract.template.json` |
| `wf_state_template` | path to the wf engine `state.template.json` |
| `wf_rules_file` | path to `rules/rules.json` |
| `wf_rules_schema` | path to `rules/rules.schema.json` |
| `wf_reason_codes` | path to `rules/reason-codes.json` |
| `wf_parent_pointer_schema` | path to `rules/parent_pointer.schema.json` |
| `wf_rules_dir` | path to the plugin `rules/` directory |
| `wf_rules_assets` | every file under `rules/`, for layout init |
| `wf_plugin_lib` | path to a plugin `lib/` file (`common`, `paths`, `guard-matcher`, ...) |
| `wf_plugin_asset` | path to any plugin file by relative path (`scripts/auto-score.sh`, `guard.js`, ...) |
| `wf_plugin_dir` | path to the plugin directory |
| `wf_plugin_home` | same as `wf_plugin_dir`, as seen from inside the plugin |

The plugin resolves each asset from its own directory, so it works nested under `engine/plugins/` and standalone. The shared shell libraries live in `lib/`; `engine/scripts/lib/<name>.sh` is a forwarding shim that hands the engine root to the plugin implementation. Guard-owned entrypoints live in `scripts/`; the matching `engine/scripts/<name>.sh` files are thin shims that locate `scripts/<name>.sh` through `wf_plugin_asset` and exec it.

## Test

```bash
bash test/run-tests.sh
```

CI runs this suite and `bash -n` over every script in the engine.
