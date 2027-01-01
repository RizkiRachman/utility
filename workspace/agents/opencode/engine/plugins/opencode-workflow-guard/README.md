# workflow-guard engine

Small bash engine for the workflow states `INIT -> PLAN -> EXECUTE -> REVIEW -> COMPLETE`
plus `BLOCKED`. Reads and writes are gated by the state; the state can only be
left once it has a passing score.

## Layout

```
wf                          entry point (one subcommand per command/)
rules.json                  states, transitions, write states, protected paths
state.template.json         shape of session/state.json
src/enum/                   DecisionCode, WorkflowStateName
src/dto/                    CheckRequest, GuardDecision, TransitionRequest, ScoreRequest
src/model/                  Score, WorkflowState
src/data/                   StateRepository, RulesRepository, ManifestRepository, AuditRepository
src/service/                GuardService, TransitionService, ScoreService, StatusService
src/util/                   JsonUtil, PathUtil, ShellUtil
src/command/                one file per wf subcommand
action/<state>/manifest.json    the checks that score that state
action/<state>/checks/*.sh      stdin {"state":..,"data":..} -> stdout {"pass":..,"score":..,"issues":[]}
action/common/checkResult.sh    helper used by every check
test/run-tests.sh           regression suite (bash + jq only)
```

`src/` is state-agnostic. `action/` holds the per-state policy and never
touches files.

## Commands

```
wf init       --task-id ID
wf check      --tool NAME --target VALUE
wf transition --to STATE --agent NAME [--override user] [--reason TEXT]
wf score      --state STATE [--data JSON]
wf status
```

Every command prints one JSON line. `check` and `transition` print a
`GuardDecision` (`allow`, `code`, `message`, `fix`) and exit 1 on a deny.
Deny codes: `WRONG_STATE`, `PROTECTED`, `NOT_READY`, `BAD_ARG`.

## Decision rules

- Reads are always allowed.
- Writes are allowed only in the states listed in `writeStates` (default `EXECUTE`).
- Protected paths are denied in every state.
- Leaving a state needs that state's score to be `PASS` (`combined >= threshold`, default 70).
- `BLOCKED -> INIT` needs `--override user`.

## Environment

| Variable | Values | Default | Meaning |
|---|---|---|---|
| `WF_STATE_DIR` | path | `./session` | directory holding `state.json` and `audit.jsonl` |
| `WORKFLOW_MODE` | `enforce`, `shadow`, `off` | `enforce` | `shadow` allows and logs what would be denied, `off` allows everything |
| `WORKFLOW_AUDIT` | `all`, `deny`, `off` | `all` | `deny` logs only tool denials, `off` disables the log |
| `WORKFLOW_ENGINE` | `legacy`, `wf` | `legacy` | `wf` routes the plugin hook to `wf check`; anything else uses the legacy guard |

## Audit

`session/audit.jsonl` is one append-only file, one JSON object per line, with a
`type` of `workflow` or `tool`. Writing it is a side channel: when the file
cannot be written the decision is unchanged. The file is meant to be read on
the host, not by the agent.

## Test

```
bash test/run-tests.sh
```

CI runs this suite and `bash -n` over every script in the engine.
